import UIKit
import AVFoundation
import RxSwift
import RxCocoa
import Combine
import OSLog
import AOXFoundationKit

// MARK: - Video Player View

/// 视频播放器视图，封装 AVPlayer（对应 BiliDemo 的 BDVideoPlayerView + BDVideoPlayerController）
/// 特性：自动播放、缓冲优化、Referer/UA Header 注入、重试逻辑
public final class VideoPlayerView: UIView {

    // MARK: - Properties

    private var player: AVPlayer?
    private var playerLayer: AVPlayerLayer?
    private var playerItemObservation: NSKeyValueObservation?
    private var bufferEmptyObservation: NSKeyValueObservation?
    private var keepUpObservation: NSKeyValueObservation?
    private var timeObserverToken: Any?
    private var resourceLoader: VideoResourceLoader?
    private var cancellables = Set<AnyCancellable>()

    /// 当前视频标识，用于续播
    private var currentVideoId: String?
    /// 待恢复的播放时间（秒）
    private var pendingSeekTime: TimeInterval = 0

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

    /// loading indicator（对应 BiliDemo 的 BDVideoPlayerUI 的 loadingIndicator）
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

    public func setVideoURL(_ url: URL, videoId: String? = nil) {
        // 保存上一个视频的进度
        saveCurrentProgress()

        // 轻量清理观察者，但不置空 currentItem（避免 double replaceItem 的 pipeline 重置开销）
        removePeriodicTimeObserver()
        playerItemObservation?.invalidate()
        playerItemObservation = nil
        bufferEmptyObservation?.invalidate()
        bufferEmptyObservation = nil
        keepUpObservation?.invalidate()
        keepUpObservation = nil
        player?.pause()
        resourceLoader?.invalidate()
        resourceLoader = nil

        stateRelay.accept(.loading)
        loadingIndicator.startAnimating()

        // 记录当前视频标识
        self.currentVideoId = videoId
        self.pendingSeekTime = 0

        // 恢复播放进度（对应 BiliDemo 的 savedCurrentTime 逻辑）
        if let vid = videoId, !vid.isEmpty {
            let savedTime = PlaybackProgressManager.shared.currentTime(for: vid)
            if savedTime > 1.0 {
                self.pendingSeekTime = savedTime
            }
        }

        // 通过 AVAssetResourceLoaderDelegate 注入 Referer/UA Header
        let loader = VideoResourceLoader()
        self.resourceLoader = loader

        let asset: AVURLAsset
        if let customURL = VideoResourceLoader.customURL(from: url) {
            asset = AVURLAsset(url: customURL)
            asset.resourceLoader.setDelegate(loader, queue: loader.delegateQueue)
        } else {
            asset = AVURLAsset(url: url)
        }

        let item = AVPlayerItem(asset: asset)
        // 极小初始缓冲（2s），获取少量数据就开播；readyToPlay 后逐步提升
        item.preferredForwardBufferDuration = 2.0
        item.audioTimePitchAlgorithm = .lowQualityZeroLatency

        // 复用 AVPlayer/AVPlayerLayer，直接替换 item（不先置 nil）
        if let player = self.player {
            player.replaceCurrentItem(with: item)
            player.automaticallyWaitsToMinimizeStalling = false
        } else {
            let p = AVPlayer(playerItem: item)
            p.automaticallyWaitsToMinimizeStalling = false
            self.player = p
            let layer = AVPlayerLayer(player: p)
            layer.videoGravity = .resizeAspect
            layer.frame = bounds
            self.layer.insertSublayer(layer, at: 0)
            self.playerLayer = layer
        }

        observePlayerItem(item)
        addPeriodicTimeObserver()

        // 续播预 seek：在 readyToPlay 之前告知 AVPlayer 目标位置
        if pendingSeekTime > 0 {
            let seekTime = CMTime(seconds: pendingSeekTime, preferredTimescale: 600)
            let tolerance = CMTime(seconds: 1.0, preferredTimescale: 600)
            player?.seek(to: seekTime, toleranceBefore: tolerance, toleranceAfter: tolerance)
        }
    }

    public func play() {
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
        playerItemObservation?.invalidate()
        playerItemObservation = nil
        bufferEmptyObservation?.invalidate()
        bufferEmptyObservation = nil
        keepUpObservation?.invalidate()
        keepUpObservation = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        resourceLoader?.invalidate()
        resourceLoader = nil
        currentVideoId = nil
        pendingSeekTime = 0
        progressRelay.accept(0)
        currentTimeRelay.accept(0)
        loadingIndicator.stopAnimating()
    }

    public func seek(to progress: Float) {
        guard let duration = player?.currentItem?.duration,
              duration.isNumeric else { return }
        let time = CMTime(seconds: Double(progress) * duration.seconds, preferredTimescale: 600)
        // 对应 BiliDemo 使用宽松容差 seek
        player?.seek(to: time, toleranceBefore: CMTime(seconds: 0.1, preferredTimescale: 600),
                     toleranceAfter: CMTime(seconds: 0.1, preferredTimescale: 600))
    }

    // MARK: - Private

    private func setupNotifications() {
        NotificationCenter.default.publisher(for: .AVPlayerItemDidPlayToEndTime)
            .sink { [weak self] notification in
                self?.playerDidFinish(notification)
            }
            .store(in: &cancellables)

        // 对应 BiliDemo 的前后台切换处理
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
        guard notification.object as? AVPlayerItem === player?.currentItem else { return }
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

    // MARK: - Progress Save/Restore

    /// 保存当前播放进度到 PlaybackProgressManager
    /// 对应 BiliDemo 的 saveCurrentProgress
    private func saveCurrentProgress() {
        guard let videoId = currentVideoId, !videoId.isEmpty,
              let item = player?.currentItem,
              item.duration.isNumeric, item.duration.seconds > 0 else { return }
        let current = item.currentTime().seconds
        let dur = item.duration.seconds
        let prog = current / dur
        PlaybackProgressManager.shared.saveProgress(
            videoId: videoId,
            progress: prog,
            currentTime: current,
            duration: dur
        )
    }

    private func observePlayerItem(_ item: AVPlayerItem) {
        playerItemObservation = item.observe(\.status) { [weak self] item, _ in
            guard let self else { return }
            DispatchQueue.main.async {
                switch item.status {
                case .readyToPlay:
                    self.durationRelay.accept(item.duration.seconds)
                    self.loadingIndicator.stopAnimating()
                    // ready 后第一阶段：提升到 8s，保证初始播放流畅
                    item.preferredForwardBufferDuration = 8.0
                    // 3 秒后第二阶段：提升到 20s，确保长期流畅
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                        item.preferredForwardBufferDuration = 20.0
                    }
                    // 恢复播放进度（对应 BiliDemo 的 seekToTime 续播）
                    if self.pendingSeekTime > 0 {
                        let seekTime = CMTime(seconds: self.pendingSeekTime, preferredTimescale: 600)
                        // 宽松容差（±0.5s）加速关键帧定位
                        let tolerance = CMTime(seconds: 0.5, preferredTimescale: 600)
                        PlayerLogger.player.debug("续播 seek to \(self.pendingSeekTime, format: .fixed(precision: 1))s")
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
                        self.stateRelay.accept(.failed(error.localizedDescription))
                    }
                default:
                    break
                }
            }
        }

        // 对应 BiliDemo 的 playbackBufferEmpty KVO
        bufferEmptyObservation = item.observe(\.isPlaybackBufferEmpty) { [weak self] _, _ in
            guard let self else { return }
            DispatchQueue.main.async {
                if item.isPlaybackBufferEmpty {
                    self.loadingIndicator.startAnimating()
                }
            }
        }

        // 对应 BiliDemo 的 playbackLikelyToKeepUp KVO
        keepUpObservation = item.observe(\.isPlaybackLikelyToKeepUp) { [weak self] _, _ in
            guard let self else { return }
            DispatchQueue.main.async {
                if item.isPlaybackLikelyToKeepUp {
                    self.loadingIndicator.stopAnimating()
                }
            }
        }
    }

    private func addPeriodicTimeObserver() {
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserverToken = player?.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            guard let self,
                  let duration = self.player?.currentItem?.duration,
                  duration.isNumeric, duration.seconds > 0 else { return }
            let current = time.seconds
            self.currentTimeRelay.accept(current)
            self.progressRelay.accept(Float(current / duration.seconds))
        }
    }

    private func removePeriodicTimeObserver() {
        if let token = timeObserverToken {
            player?.removeTimeObserver(token)
            timeObserverToken = nil
        }
    }
}
