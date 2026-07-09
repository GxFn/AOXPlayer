import UIKit
import AVFoundation
import RxSwift
import RxCocoa
import Combine
import OSLog
import AOXFoundationKit

// MARK: - Video Player View

/// 视频播放器视图，封装 AVPlayer
/// 特性：自动播放、缓冲优化、Referer/UA Header 注入、重试逻辑
public final class VideoPlayerView: UIView {

    // MARK: - Configuration

    /// 自定义 HTTP Header，宿主 App 可在启动时设置（如 CDN 所需的 Referer / User-Agent）
    public nonisolated(unsafe) static var customHeaders: [String: String] = [:]

    // MARK: - Properties

    private var player: AVPlayer?
    private var playerLayer: AVPlayerLayer?
    private var playerItemObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private var timeObserverToken: Any?
    private var resourceLoaders: [VideoResourceLoader] = []
    private var cancellables = Set<AnyCancellable>()
    /// AVPlayerItemDidPlayToEndTime 订阅（每个 item 独立）
    private var endOfItemCancellable: AnyCancellable?

    /// 当前视频标识，用于续播
    private var currentVideoId: String?
    /// 当前视频 URL（用于重试）
    private var currentVideoURL: URL?
    /// API 提供的已知时长（秒），用于 fMP4 时长不可靠时的回退
    private var knownDuration: TimeInterval = 0
    /// 待恢复的播放时间（秒）
    private var pendingSeekTime: TimeInterval = 0
    /// 是否从上次位置续播（详情页 true；竖滑 Feed false，每条从头播）
    private var resumeFromLastPosition = true
    /// 上次落盘续播进度的 systemUptime，用于播放中节流保存（防止前台崩溃丢进度）
    private var lastProgressSaveTime: TimeInterval = 0
    /// 播放中续播进度落盘间隔（秒）
    private static let progressSaveInterval: TimeInterval = 5.0

    // MARK: - Retry State

    /// 当前重试次数
    private var retryCount = 0
    /// 最大重试次数
    private static let maxRetryCount = 3
    /// 上次错误时间（防止频繁重试，5秒冷却）
    private var lastErrorTime: TimeInterval = 0
    /// 重试冷却时间（秒）
    private static let retryCooldown: TimeInterval = 5.0

    private let stateRelay = BehaviorRelay<PlaybackState>(value: .idle)
    private let progressRelay = BehaviorRelay<Float>(value: 0)
    private let currentTimeRelay = BehaviorRelay<TimeInterval>(value: 0)
    private let durationRelay = BehaviorRelay<TimeInterval>(value: 0)

    /// 播放状态
    public var rx_state: Observable<PlaybackState> { stateRelay.asObservable() }
    /// 播放进度 (0~1)
    public var rx_progress: Observable<Float> { progressRelay.asObservable() }
    /// 当前播放时间
    public var rx_currentTime: Observable<TimeInterval> { currentTimeRelay.asObservable() }
    /// 视频总时长
    public var rx_duration: Observable<TimeInterval> { durationRelay.asObservable() }

    public var state: PlaybackState { stateRelay.value }

    /// 自动播放开关（setVideoURL 后自动播放）
    private var shouldAutoPlay = true

    /// loading indicator
    private let loadingIndicator: UIActivityIndicatorView = {
        let indicator = UIActivityIndicatorView(style: .large)
        indicator.color = .white
        indicator.hidesWhenStopped = true
        return indicator
    }()

    // MARK: - Init

    public override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        addSubview(loadingIndicator)
        setupNotifications()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        stop()
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        playerLayer?.frame = bounds
        loadingIndicator.center = CGPoint(x: bounds.midX, y: bounds.midY)
    }

    // MARK: - Public Methods

    public func setVideoURLs(videoURL: URL, audioURL: URL?, videoId: String? = nil, knownDuration: TimeInterval? = nil, resumeFromLastPosition: Bool = true) {
        setVideoURL(videoURL, videoId: videoId, knownDuration: knownDuration, resumeFromLastPosition: resumeFromLastPosition)
    }

    public func setVideoURL(_ url: URL, videoId: String? = nil, knownDuration: TimeInterval? = nil, resumeFromLastPosition: Bool = true) {
        // 保存上一个视频的进度
        saveCurrentProgress()

        // 轻量清理观察者，但不置空 currentItem（避免 double replaceItem 的 pipeline 重置开销）
        removePeriodicTimeObserver()
        endOfItemCancellable?.cancel()
        endOfItemCancellable = nil
        playerItemObservation?.invalidate()
        playerItemObservation = nil
        timeControlObservation?.invalidate()
        timeControlObservation = nil
        player?.pause()
        for loader in resourceLoaders {
            loader.invalidate()
        }
        resourceLoaders.removeAll()

        stateRelay.accept(.loading)
        loadingIndicator.startAnimating()

        // 记录当前视频标识和 URL
        self.currentVideoId = videoId
        self.currentVideoURL = url
        self.knownDuration = knownDuration ?? 0
        self.pendingSeekTime = 0
        self.resumeFromLastPosition = resumeFromLastPosition
        self.lastProgressSaveTime = 0
        // 切换新视频时重置重试计数
        self.retryCount = 0

        //  恢复播放进度（仅在允许续播时；Feed 关闭续播则每条从头播，但仍会保存进度供详情页共享）
        if resumeFromLastPosition, let vid = videoId, !vid.isEmpty {
            let savedTime = PlaybackProgressManager.shared.currentTime(for: vid)
            if savedTime > 1.0 {
                self.pendingSeekTime = savedTime
            }
        }

        // 自定义 scheme + resource loader 注入 CDN Header（Referer/UA）
        let loader = VideoResourceLoader(headers: Self.customHeaders)
        let asset = makeAsset(from: url, loader: loader)
        self.resourceLoaders = [loader]

        let item = AVPlayerItem(asset: asset)
        applyPlayerItem(item)
    }

    public func play() {
        // item 未 ready 时不真正播放，仅标记自动播放——readyToPlay 后由 observer 接管
        guard player?.currentItem?.status == .readyToPlay else {
            shouldAutoPlay = true
            return
        }
        player?.play()
        stateRelay.accept(.playing)
    }

    public func pause() {
        player?.pause()
        if stateRelay.value.isPlaying {
            stateRelay.accept(.paused)
        }
        saveCurrentProgress()
    }

    public func stop() {
        saveCurrentProgress()
        cleanupCurrentItem()
        // 完全销毁 player 和 layer（仅在 deinit 或真正停止时调用）
        player = nil
        playerLayer?.removeFromSuperlayer()
        playerLayer = nil
        stateRelay.accept(.idle)
    }

    /// 清理当前 item 的观察和资源，但保留 player/layer 供下一个视频复用
    private func cleanupCurrentItem() {
        removePeriodicTimeObserver()
        endOfItemCancellable?.cancel()
        endOfItemCancellable = nil
        playerItemObservation?.invalidate()
        playerItemObservation = nil
        timeControlObservation?.invalidate()
        timeControlObservation = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        for loader in resourceLoaders {
            loader.invalidate()
        }
        resourceLoaders.removeAll()
        currentVideoId = nil
        currentVideoURL = nil
        knownDuration = 0
        pendingSeekTime = 0
        progressRelay.accept(0)
        currentTimeRelay.accept(0)
        loadingIndicator.stopAnimating()
    }

    public func seek(to progress: Float) {
        guard let duration = player?.currentItem?.duration,
              duration.isNumeric else { return }
        let time = CMTime(seconds: Double(progress) * duration.seconds, preferredTimescale: 600)
        let tolerance = CMTime(seconds: 0.1, preferredTimescale: 600)
        player?.seek(to: time, toleranceBefore: tolerance, toleranceAfter: tolerance)
    }

    // MARK: - Private

    private func makeAsset(from url: URL, loader: VideoResourceLoader) -> AVURLAsset {
        // 与 BiliDemo 一致：durl 模式下不需要精确时长解析
        let options: [String: Any] = [AVURLAssetPreferPreciseDurationAndTimingKey: false]
        if let customURL = VideoResourceLoader.customURL(from: url) {
            let asset = AVURLAsset(url: customURL, options: options)
            asset.resourceLoader.setDelegate(loader, queue: loader.delegateQueue)
            return asset
        }
        return AVURLAsset(url: url, options: options)
    }

    private func applyPlayerItem(_ item: AVPlayerItem) {
        // 与 BiliDemo 一致：30s 前向缓冲
        item.preferredForwardBufferDuration = 30.0
        item.audioTimePitchAlgorithm = .lowQualityZeroLatency

        // 先注册 KVO，再设置 item——避免 readyToPlay 在 KVO 注册前发生
        observePlayerItem(item)

        // 复用 AVPlayer/AVPlayerLayer，直接替换 item（不先置 nil）
        if let player = self.player {
            player.replaceCurrentItem(with: item)
        } else {
            let p = AVPlayer(playerItem: item)
            self.player = p
            let layer = AVPlayerLayer(player: p)
            layer.videoGravity = .resizeAspect
            layer.frame = bounds
            self.layer.insertSublayer(layer, at: 0)
            self.playerLayer = layer
        }
        // 让系统管理缓冲和 stall，避免纯视频流反复卡顿
        player?.automaticallyWaitsToMinimizeStalling = true

        // 观察 player 的 timeControlStatus 来精确检测播放/缓冲/暂停状态
        observeTimeControlStatus()

        addPeriodicTimeObserver()
    }

    private func setupNotifications() {
        //  前后台切换处理
        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in
                self?.appDidEnterBackground()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)
            .sink { [weak self] _ in
                self?.appWillEnterForeground()
            }
            .store(in: &cancellables)
    }

    private func playerDidFinish(_ notification: Notification) {
        stateRelay.accept(.finished)
        // 播放完成时清除续播记录（已看完）
        if let videoId = currentVideoId, !videoId.isEmpty {
            PlaybackProgressManager.shared.clearProgress(for: videoId)
            PlayerLogger.player.info("播放完成，清除续播记录: \(videoId)")
        }
    }

    private var wasPlayingBeforeBackground = false

    private func appDidEnterBackground() {
        wasPlayingBeforeBackground = stateRelay.value.isPlaying
        if wasPlayingBeforeBackground {
            pause() // pause() 内会保存进度
        }
    }

    private func appWillEnterForeground() {
        if wasPlayingBeforeBackground { play() }
    }

    // MARK: - Error Retry (指数退避，参考 BiliDemo)

    /// 尝试重试，返回 true 表示已安排重试，false 表示放弃
    private func attemptRetry(for error: Error) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime

        // 距上次错误超过冷却期，视为新一轮播放失败，重置重试计数。
        // 旧逻辑在冷却期(5s)内直接 return false，与 1s/2s/4s 指数退避冲突：
        // 第 2、3 次重试都落在 5s 冷却窗内被跳过，maxRetryCount=3 实际只会重试 1 次。
        // 改为"冷却窗外重置计数"，让退避与最大次数都按预期生效。
        if now - lastErrorTime > Self.retryCooldown {
            retryCount = 0
        }
        lastErrorTime = now

        guard retryCount < Self.maxRetryCount else {
            PlayerLogger.player.error("已达最大重试次数(\(Self.maxRetryCount))，放弃")
            retryCount = 0
            return false
        }

        // 判断是否为可重试错误
        guard Self.isRetryableError(error) else {
            PlayerLogger.player.error("不可重试的错误: \(error.localizedDescription)")
            return false
        }

        retryCount += 1
        // 指数退避：1s / 2s / 4s
        let delay = pow(2.0, Double(retryCount - 1))
        PlayerLogger.player.info("准备重试 \(self.retryCount)/\(Self.maxRetryCount)，延迟 \(delay, format: .fixed(precision: 0))s")

        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, let url = self.currentVideoURL else { return }
            let wasPlaying = self.shouldAutoPlay || self.stateRelay.value.isPlaying
            let videoId = self.currentVideoId
            // 保留 retryCount 与 knownDuration（setVideoURL 会重置二者，需要恢复）。
            // 不恢复 knownDuration 会导致 DASH/fMP4 重试后 durationRelay=0，进度条与续播失效。
            let savedRetryCount = self.retryCount
            let savedKnownDuration = self.knownDuration
            self.setVideoURL(url, videoId: videoId, knownDuration: savedKnownDuration > 0 ? savedKnownDuration : nil)
            self.retryCount = savedRetryCount
            if wasPlaying {
                self.shouldAutoPlay = true
            }
        }
        return true
    }

    /// 判断错误是否可重试（网络类 + 部分 AVFoundation 临时错误）
    private static func isRetryableError(_ error: Error) -> Bool {
        let nsError = error as NSError
        let code = nsError.code
        let domain = nsError.domain

        // NSURLErrorDomain 网络错误
        if domain == NSURLErrorDomain {
            switch code {
            case NSURLErrorTimedOut,
                 NSURLErrorNetworkConnectionLost,
                 NSURLErrorNotConnectedToInternet,
                 NSURLErrorCannotConnectToHost,
                 NSURLErrorDNSLookupFailed:
                return true
            default:
                return false
            }
        }

        // AVFoundation 临时错误
        if domain == AVFoundationErrorDomain {
            // AVErrorUnknown(-11800) / AVErrorMediaServicesWereReset(-11819)
            return code == -11800 || code == -11819 || code == -11839
        }

        return false
    }

    // MARK: - Progress Save/Restore

    /// 保存当前播放进度到 PlaybackProgressManager
    /// 保存当前播放进度
    private func saveCurrentProgress() {
        guard let videoId = currentVideoId, !videoId.isEmpty,
              let item = player?.currentItem else { return }

        // fMP4 / DASH 场景下 AVPlayerItem.duration 可能为 nan 或极短值，
        // 续播保存要复用 readyToPlay 阶段已经校正过的 API 时长。
        let itemDuration = item.duration.seconds
        let effectiveDuration: TimeInterval
        if itemDuration.isFinite, itemDuration > 1.0 {
            effectiveDuration = itemDuration
        } else if durationRelay.value.isFinite, durationRelay.value > 1.0 {
            effectiveDuration = durationRelay.value
        } else if knownDuration > 1.0 {
            effectiveDuration = knownDuration
        } else {
            return
        }

        let current = item.currentTime().seconds
        guard current.isFinite, current > 0 else { return }

        let prog = current / effectiveDuration
        PlaybackProgressManager.shared.saveProgress(
            videoId: videoId,
            progress: prog,
            currentTime: current,
            duration: effectiveDuration
        )
    }

    private func observePlayerItem(_ item: AVPlayerItem) {
        // 按 item 订阅 didPlayToEndTime（不会收到其他 VideoPlayerView 的 item 通知）
        endOfItemCancellable = NotificationCenter.default
            .publisher(for: .AVPlayerItemDidPlayToEndTime, object: item)
            .sink { [weak self] notification in
                self?.playerDidFinish(notification)
            }

        playerItemObservation = item.observe(\.status) { [weak self] item, _ in
            guard let self else { return }
            DispatchQueue.main.async {
                switch item.status {
                case .readyToPlay:
                    // fMP4 的 item.duration 可能为 nan/0/极短值，优先使用 API 提供的时长
                    let itemDur = item.duration.seconds
                    let effectiveDuration: TimeInterval
                    if itemDur.isFinite, itemDur > 1.0 {
                        effectiveDuration = itemDur
                    } else if self.knownDuration > 0 {
                        effectiveDuration = self.knownDuration
                    } else {
                        effectiveDuration = itemDur
                    }
                    self.durationRelay.accept(effectiveDuration)
                    self.loadingIndicator.stopAnimating()
                    // 成功加载后，重置重试计数
                    self.retryCount = 0
                    // 恢复播放进度（seekToTime 续播）
                    if self.pendingSeekTime > 0 {
                        let seekTime = CMTime(seconds: self.pendingSeekTime, preferredTimescale: 600)
                        let tolerance = CMTime(seconds: 0.5, preferredTimescale: 600)
                        self.player?.seek(to: seekTime, toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] _ in
                            guard let self, self.shouldAutoPlay else { return }
                            self.play()
                        }
                        self.pendingSeekTime = 0
                    } else if self.shouldAutoPlay {
                        self.play()
                    }
                case .failed:
                    self.loadingIndicator.stopAnimating()
                    if let error = item.error {
                        // 尝试智能重试（指数退避）
                        if !self.attemptRetry(for: error) {
                            self.stateRelay.accept(.failed(error.localizedDescription))
                        }
                    }
                default:
                    break
                }
            }
        }
    }

    /// 观察 AVPlayer.timeControlStatus 精确检测播放/缓冲/暂停状态
    private func observeTimeControlStatus() {
        timeControlObservation = player?.observe(\.timeControlStatus) { [weak self] player, _ in
            guard let self else { return }
            DispatchQueue.main.async {
                switch player.timeControlStatus {
                case .playing:
                    self.loadingIndicator.stopAnimating()
                    self.stateRelay.accept(.playing)
                case .waitingToPlayAtSpecifiedRate:
                    self.loadingIndicator.startAnimating()
                case .paused:
                    self.loadingIndicator.stopAnimating()
                @unknown default:
                    break
                }
            }
        }
    }

    private func addPeriodicTimeObserver() {
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserverToken = player?.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            guard let self else { return }
            let current = time.seconds
            // 优先使用 durationRelay（已包含 API 修正时长）
            let duration = self.durationRelay.value
            guard duration.isFinite, duration > 0 else { return }
            self.currentTimeRelay.accept(current)
            self.progressRelay.accept(Float(current / duration))

            // 播放中每 5s 节流落盘一次续播进度：原本只在暂停/切视频/切后台时保存，
            // 前台播放中崩溃会丢当次进度，周期性保存后续播对崩溃也可靠。
            if self.stateRelay.value.isPlaying {
                let now = ProcessInfo.processInfo.systemUptime
                if now - self.lastProgressSaveTime >= Self.progressSaveInterval {
                    self.lastProgressSaveTime = now
                    self.saveCurrentProgress()
                }
            }
        }
    }

    private func removePeriodicTimeObserver() {
        if let token = timeObserverToken {
            player?.removeTimeObserver(token)
            timeObserverToken = nil
        }
    }
}
