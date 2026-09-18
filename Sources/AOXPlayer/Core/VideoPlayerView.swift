import UIKit
import AVFoundation
import RxSwift
import RxCocoa
import Combine
import OSLog
import AOXFoundationKit

// MARK: - Video Segment

/// 单个播放分段（durl 多段视频的一段）。单段视频就是只有一个 Segment。
public struct VideoSegment: Sendable {
    public let url: URL
    /// 该段时长（秒）。多段播放需要它计算全局时间轴；缺失时多段会降级为只播第一段。
    public let duration: TimeInterval?

    public init(url: URL, duration: TimeInterval? = nil) {
        self.url = url
        self.duration = duration
    }
}

/// 播放 item 的单调代次门。
///
/// KVO、seek completion 和延迟重试都可能在 item 已切换后才回到主线程；每次拆除或装载 item
/// 都推进代次，旧闭包只能携带旧值，因此可以在不持有 AVFoundation 非 Sendable 对象的前提下拒绝迟到结果。
struct PlayerLoadGenerationState: Sendable {
    private(set) var current: UInt64 = 0

    @discardableResult
    mutating func advance() -> UInt64 {
        current &+= 1
        return current
    }

    func accepts(_ generation: UInt64) -> Bool {
        current == generation
    }
}

// MARK: - Video Player View

/// 视频播放器视图，封装 AVPlayer
/// 特性：自动播放、缓冲优化、Referer/UA Header 注入、重试逻辑、DASH 双轨合成、durl 多段顺序衔接
public final class VideoPlayerView: UIView {

    // MARK: - Configuration

    /// 自定义 HTTP Header，宿主 App 可在启动时设置（如 CDN 所需的 Referer / User-Agent）
    /// 所有播放器装载入口均在主线程，启动配置也由 AppDelegate 主线程执行。
    @MainActor public static var customHeaders: [String: String] = [:]

    /// 前向缓冲时长（秒）。详情页默认 30s 更抗卡；竖滑 Feed 可调小加快首帧、少浪费被划走视频的流量。
    public var preferredForwardBufferSeconds: Double = 30.0

    // MARK: - Properties

    private var player: AVPlayer?
    private var playerLayer: AVPlayerLayer?
    private var playerItemObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    /// 观察 AVPlayerLayer.isReadyForDisplay，用于首帧就绪时隐藏封面海报
    private var layerReadyObservation: NSKeyValueObservation?
    private var timeObserverToken: Any?
    private var resourceLoaders: [VideoResourceLoader] = []
    /// Composition 的轨段引用来自这些 AVURLAsset。显式保留到 item 拆除，确保自定义
    /// resourceLoader delegate 在远程 DASH 播放全程都有对应源资产承载。
    private var sourceAssets: [AVURLAsset] = []
    private var cancellables = Set<AnyCancellable>()
    /// AVPlayerItemDidPlayToEndTime 订阅（每个 item 独立）
    private var endOfItemCancellable: AnyCancellable?
    /// 已排期的重试（可取消，防止切走视频后仍重载共享播放器）
    private var retryWorkItem: DispatchWorkItem?
    /// DASH 双轨的异步解析 / 合成任务。切源、停止和重试都会先取消它。
    private var mediaPreparationTask: Task<Void, Never>?
    private let dashCompositionBuilder: any DASHCompositionBuilding

    /// 当前 item/load 代次。只在主线程推进；异步回调携带值副本回来校验。
    private var loadGeneration = PlayerLoadGenerationState()

    /// 当前视频标识，用于续播
    private var currentVideoId: String?
    /// 媒体缓存身份与续播身份分离：同一 BV 的不同 cid 可以共用用户进度语义，
    /// 但绝不能复用视频/音频字节缓存，否则多 P 视频会串轨。
    private var currentMediaCacheKey: String?
    /// 当前分段 URL（用于重试身份校验）
    private var currentVideoURL: URL?
    /// 当前 DASH 音频 URL。nil 表示 durl/普通合流视频，继续走原有直接 AVURLAsset 路径。
    private var currentAudioURL: URL?
    /// API 提供的已知时长（秒，全片总长），用于 fMP4 时长不可靠时的回退
    private var knownDuration: TimeInterval = 0

    // MARK: - Segments（durl 多段）

    /// 当前视频的全部分段（单段视频恒为 1 个）
    private var segments: [VideoSegment] = []
    /// 当前播放到第几段
    private var currentSegmentIndex = 0
    /// 每段在全局时间轴上的起始秒（累计前缀和），与 segments 等长
    private var segmentStartOffsets: [TimeInterval] = []
    private var isMultiSegment: Bool { segments.count > 1 }
    /// 当前段的全局起始秒
    private var currentSegmentStart: TimeInterval {
        currentSegmentIndex < segmentStartOffsets.count ? segmentStartOffsets[currentSegmentIndex] : 0
    }
    /// 待恢复的播放时间（秒）
    private var pendingSeekTime: TimeInterval = 0
    /// 是否从上次位置续播（详情页 true；竖滑 Feed false，每条从头播）
    private var resumeFromLastPosition = true
    /// 抑制 Feed 循环重播：pause()（用户暂停/切走）置位，play()/setVideoURL 清除，
    /// 防止播完的异步循环闭包在用户已暂停或已滑走后仍恢复播放。
    private var suppressAutoLoop = false
    /// 上次落盘续播进度的 systemUptime，用于播放中节流保存（防止前台崩溃丢进度）
    private var lastProgressSaveTime: TimeInterval = 0
    /// 播放中续播进度落盘间隔（秒）
    private static let progressSaveInterval: TimeInterval = 5.0

    // MARK: - Retry State

    /// 当前重试次数
    private var retryCount = 0
    /// 最大重试次数
    private static let maxRetryCount = 3

    /// 从 KVO 回调线程提取出的 Sendable 快照，避免把 AVPlayerItem / Error 跨队列捕获。
    private enum PlayerItemStatusSnapshot: Sendable {
        case ready(duration: TimeInterval)
        case failed(PlayerItemFailure?)
    }

    /// AVPlayer KVO 线程只生成值快照，避免把 AVPlayer 本体带进主线程闭包。
    private enum PlayerTimeControlSnapshot: Sendable {
        case playing
        case waiting
        case paused
        case unknown
    }

    private struct PlayerItemFailure: Sendable {
        let domain: String
        let code: Int
        let message: String

        init(error: any Error) {
            let nsError = error as NSError
            domain = nsError.domain
            code = nsError.code
            message = error.localizedDescription
        }
    }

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

    /// 封面海报：起播/缓冲阶段显示，首帧就绪（AVPlayerLayer.isReadyForDisplay）后隐藏，
    /// 避免不透明黑色 playerLayer 在加载期把封面完全遮成黑屏。宿主用 Kingfisher 给它设图。
    public let posterImageView: UIImageView = {
        let iv = UIImageView()
        iv.contentMode = .scaleAspectFit
        iv.clipsToBounds = true
        iv.backgroundColor = .clear
        iv.isHidden = true
        return iv
    }()

    // MARK: - Init

    public override init(frame: CGRect) {
        self.dashCompositionBuilder = DASHCompositionBuilder()
        super.init(frame: frame)
        backgroundColor = .black
        addSubview(posterImageView)
        addSubview(loadingIndicator)
        setupNotifications()
    }

    /// 仅供 AOXPlayer 单元测试替换耗时的远程媒体解析，不对业务模块暴露 AVFoundation 组装细节。
    init(frame: CGRect, dashCompositionBuilder: any DASHCompositionBuilding) {
        self.dashCompositionBuilder = dashCompositionBuilder
        super.init(frame: frame)
        backgroundColor = .black
        addSubview(posterImageView)
        addSubview(loadingIndicator)
        setupNotifications()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        // UIView 按 UIKit 契约在主线程销毁；显式声明这一事实，避免 Swift 6 把 deinit
        // 视为 nonisolated 后对 stop() 产生跨 actor 警告。
        MainActor.assumeIsolated {
            stop()
        }
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        playerLayer?.frame = bounds
        posterImageView.frame = bounds
        loadingIndicator.center = CGPoint(x: bounds.midX, y: bounds.midY)
    }

    // MARK: - Poster

    /// 海报是否应处于显示态（意图标记，避免淡出动画的异步 completion 抢占随后的 showPoster）
    private var posterShouldBeVisible = false

    /// 显示封面海报（起播/缓冲期），首帧就绪后自动隐藏
    public func showPoster() {
        posterShouldBeVisible = true
        posterImageView.layer.removeAllAnimations()
        posterImageView.alpha = 1
        posterImageView.isHidden = false
        bringSubviewToFront(posterImageView)
        bringSubviewToFront(loadingIndicator)
    }

    /// 隐藏封面海报（首帧已就绪）
    private func hidePoster() {
        guard !posterImageView.isHidden, posterShouldBeVisible else { return }
        posterShouldBeVisible = false
        UIView.animate(withDuration: 0.2, animations: {
            self.posterImageView.alpha = 0
        }, completion: { _ in
            // 若淡出期间又 showPoster（切到新视频），意图已变为显示，不能再隐藏
            guard !self.posterShouldBeVisible else {
                self.posterImageView.alpha = 1
                return
            }
            self.posterImageView.isHidden = true
            self.posterImageView.alpha = 1
        })
    }

    // MARK: - Public Methods

    public func setVideoURLs(videoURL: URL, audioURL: URL?, videoId: String? = nil, mediaCacheKey: String? = nil, knownDuration: TimeInterval? = nil, resumeFromLastPosition: Bool = true) {
        setVideoSegments([VideoSegment(url: videoURL, duration: knownDuration)],
                         audioURL: audioURL, videoId: videoId, mediaCacheKey: mediaCacheKey,
                         knownDuration: knownDuration,
                         resumeFromLastPosition: resumeFromLastPosition)
    }

    public func setVideoURL(_ url: URL, videoId: String? = nil, knownDuration: TimeInterval? = nil, resumeFromLastPosition: Bool = true) {
        setVideoSegments([VideoSegment(url: url, duration: knownDuration)],
                         videoId: videoId, knownDuration: knownDuration, resumeFromLastPosition: resumeFromLastPosition)
    }

    /// 设置播放分段（durl 多段视频传全部分段，播放器按全局时间轴顺序衔接；单段就传一个）
    /// - Parameter audioURL: DASH 独立音频轨。nil 时维持 durl / 合流视频的原路径。
    public func setVideoSegments(_ newSegments: [VideoSegment], audioURL: URL? = nil, videoId: String? = nil,
                                 mediaCacheKey: String? = nil,
                                 knownDuration: TimeInterval? = nil, resumeFromLastPosition: Bool = true) {
        guard !newSegments.isEmpty else { return }

        // 保存上一个视频的进度
        saveCurrentProgress()

        // 取消尚未触发的重试，避免切走视频后重试闭包仍重载共享播放器
        retryWorkItem?.cancel()
        retryWorkItem = nil

        // 起播/缓冲期显示封面海报（覆盖上一条视频的末帧与黑色 layer），首帧就绪后自动隐藏
        showPoster()

        // 轻量清理观察者，但不置空 currentItem（避免 double replaceItem 的 pipeline 重置开销）
        teardownItemObservers()
        player?.pause()

        stateRelay.accept(.loading)
        loadingIndicator.startAnimating()

        // 多段但缺失分段时长时无法建立全局时间轴，降级为只播第一段（与旧行为一致），打日志暴露
        var effectiveSegments = newSegments
        if newSegments.count > 1, newSegments.contains(where: { ($0.duration ?? 0) <= 0 }) {
            PlayerLogger.player.warning("多段视频缺失分段时长，降级为仅播第一段: segments=\(newSegments.count)")
            effectiveSegments = [newSegments[0]]
        }

        // 记录当前视频标识与分段信息
        self.segments = effectiveSegments
        self.segmentStartOffsets = Self.startOffsets(for: effectiveSegments)
        self.currentVideoId = videoId
        self.currentMediaCacheKey = mediaCacheKey ?? videoId
        self.currentAudioURL = audioURL
        // 全片总长：优先 API 的 knownDuration（显式 0 视为缺失，如 timelength=0），
        // 缺失时用分段时长之和兜底，避免 durationRelay=0 导致进度/seek/续播整体失效
        let segmentSum = effectiveSegments.compactMap(\.duration).reduce(0, +)
        let providedDuration = knownDuration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        self.knownDuration = providedDuration ?? (segmentSum.isFinite && segmentSum > 0 ? segmentSum : 0)
        // 复位上一条视频的时间/进度残留：重试逻辑会读 currentTimeRelay 反推断点，
        // 若不复位，新视频初载失败重试时会拿到上一条视频的时间
        self.currentTimeRelay.accept(0)
        self.progressRelay.accept(0)
        self.durationRelay.accept(0)
        self.pendingSeekTime = 0
        self.resumeFromLastPosition = resumeFromLastPosition
        self.lastProgressSaveTime = 0
        self.suppressAutoLoop = false
        // 新视频默认自动起播（与历史行为一致；此前依赖 shouldAutoPlay 从不被清除的粘性 true）
        self.shouldAutoPlay = true
        // 切换新视频时重置重试计数
        self.retryCount = 0

        // 恢复播放进度（仅在允许续播时；Feed 关闭续播则每条从头播，但仍会保存进度供详情页共享）。
        // 续播时间是全局秒，需映射到对应分段 + 段内偏移。
        var startIndex = 0
        if resumeFromLastPosition, let vid = videoId, !vid.isEmpty {
            let savedTime = PlaybackProgressManager.shared.currentTime(for: vid)
            if savedTime > 1.0 {
                let (idx, inner) = mapGlobalTime(savedTime)
                startIndex = idx
                self.pendingSeekTime = inner
            }
        }

        loadSegment(at: startIndex)
    }

    /// 拆除当前 item 的观察者与 loader（不动 player/layer）
    private func teardownItemObservers() {
        // 先使当前代次失效，再拆观察者。已经进入 main queue 的旧 KVO / seek / layer 回调
        // 即使无法被 observation.invalidate() 撤回，也会在执行时被 generation 拒绝。
        let invalidatedGeneration = loadGeneration.advance()
        retryWorkItem?.cancel()
        retryWorkItem = nil
        mediaPreparationTask?.cancel()
        mediaPreparationTask = nil
        removePeriodicTimeObserver()
        endOfItemCancellable?.cancel()
        endOfItemCancellable = nil
        playerItemObservation?.invalidate()
        playerItemObservation = nil
        timeControlObservation?.invalidate()
        timeControlObservation = nil
        layerReadyObservation?.invalidate()
        layerReadyObservation = nil
        for loader in resourceLoaders {
            loader.invalidate()
        }
        resourceLoaders.removeAll()
        sourceAssets.removeAll()
        PlayerLogger.player.debug("当前播放 item 已失效: generation=\(invalidatedGeneration)")
    }

    /// 装载指定分段并应用到播放器。段内起播位置由 pendingSeekTime（段内秒）控制。
    private func loadSegment(at index: Int) {
        guard index >= 0, index < segments.count else { return }
        let generation = loadGeneration.advance()
        currentSegmentIndex = index
        let segment = segments[index]
        currentVideoURL = segment.url

        // 稳定缓存 key：业务身份 + 段号（同一 loader 只服务一个分段 URL，段间互不串写）
        let cacheKey = (currentMediaCacheKey?.isEmpty == false) ? "\(currentMediaCacheKey!)#s\(index)" : nil

        // 自定义 scheme + resource loader 注入 CDN Header（Referer/UA）。视频、音频必须使用
        // 独立 loader 与缓存 key，否则两个 fMP4 的 range 请求会污染同一缓存文件。
        let videoLoader = VideoResourceLoader(headers: Self.customHeaders, cacheKey: cacheKey)
        let videoAsset = makeAsset(from: segment.url, loader: videoLoader)

        guard let audioURL = currentAudioURL else {
            resourceLoaders = [videoLoader]
            sourceAssets = [videoAsset]
            let item = AVPlayerItem(asset: videoAsset)
            applyPlayerItem(item, generation: generation)
            PlayerLogger.player.debug("开始装载合流播放 item: generation=\(generation), segment=\(index)")
            return
        }

        let audioCacheKey = (currentMediaCacheKey?.isEmpty == false) ? "\(currentMediaCacheKey!)#dash-audio" : nil
        let audioLoader = VideoResourceLoader(headers: Self.customHeaders, cacheKey: audioCacheKey)
        let audioAsset = makeAsset(from: audioURL, loader: audioLoader)
        resourceLoaders = [videoLoader, audioLoader]
        sourceAssets = [videoAsset, audioAsset]

        let expectedSegmentDuration = segment.duration ?? (isMultiSegment ? nil : (knownDuration > 0 ? knownDuration : nil))
        let audioOffset = currentSegmentStart
        PlayerLogger.player.info(
            "开始准备 DASH 双轨: generation=\(generation), segment=\(index), audioOffset=\(audioOffset, format: .fixed(precision: 3)), videoHost=\(segment.url.host ?? "unknown"), audioHost=\(audioURL.host ?? "unknown")"
        )

        // 解析可能长时间等待网络，只持有 builder 和资产；不能让 view→task→view 阻止 deinit 取消。
        let builder = dashCompositionBuilder
        mediaPreparationTask = Task { @MainActor [weak self, videoAsset, audioAsset] in
            do {
                let result = try await builder.build(
                    videoAsset: videoAsset,
                    audioAsset: audioAsset,
                    audioOffset: audioOffset,
                    expectedVideoDuration: expectedSegmentDuration
                )
                try Task.checkCancellation()
                guard let self else { return }
                guard loadGeneration.accepts(generation),
                      currentSegmentIndex == index,
                      currentVideoURL == segment.url,
                      currentAudioURL == audioURL else {
                    PlayerLogger.player.info(
                        "忽略旧 DASH 合成结果: callbackGeneration=\(generation), activeGeneration=\(self.loadGeneration.current)"
                    )
                    return
                }

                if result.audioDuration + 0.1 < result.videoDuration {
                    PlayerLogger.player.warning(
                        "DASH 音轨短于视频轨，尾部将静音: video=\(result.videoDuration, format: .fixed(precision: 3)), audio=\(result.audioDuration, format: .fixed(precision: 3)), generation=\(generation)"
                    )
                }

                mediaPreparationTask = nil
                let item = AVPlayerItem(asset: result.asset)
                applyPlayerItem(item, generation: generation)
                PlayerLogger.player.info(
                    "DASH 双轨合成完成: generation=\(generation), segment=\(index), video=\(result.videoDuration, format: .fixed(precision: 3)), audio=\(result.audioDuration, format: .fixed(precision: 3))"
                )
            } catch is CancellationError {
                PlayerLogger.player.info("DASH 双轨准备已取消: generation=\(generation), segment=\(index)")
            } catch {
                guard let self else { return }
                guard loadGeneration.accepts(generation),
                      currentSegmentIndex == index,
                      currentVideoURL == segment.url,
                      currentAudioURL == audioURL else {
                    PlayerLogger.player.info(
                        "忽略旧 DASH 准备失败: callbackGeneration=\(generation), activeGeneration=\(self.loadGeneration.current), error=\(error.localizedDescription)"
                    )
                    return
                }
                mediaPreparationTask = nil
                loadingIndicator.stopAnimating()
                let failure = PlayerItemFailure(error: error)
                PlayerLogger.player.error(
                    "DASH 双轨准备失败: generation=\(generation), segment=\(index), domain=\(failure.domain), code=\(failure.code), error=\(failure.message)"
                )
                if !attemptRetry(for: failure, generation: generation, itemID: nil) {
                    stateRelay.accept(.failed(failure.message))
                }
            }
        }
    }

    /// 切换到指定分段（段间衔接 / 跨段 seek / 当前段重试），innerSeek 为段内起播秒
    private func advanceToSegment(_ index: Int, innerSeek: TimeInterval, autoplay: Bool) {
        guard index >= 0, index < segments.count else { return }
        teardownItemObservers()
        player?.pause()
        pendingSeekTime = innerSeek
        shouldAutoPlay = autoplay
        loadingIndicator.startAnimating()
        loadSegment(at: index)
    }

    /// 全局秒 → (分段下标, 段内秒)
    private func mapGlobalTime(_ globalTime: TimeInterval) -> (index: Int, inner: TimeInterval) {
        guard isMultiSegment else { return (0, globalTime) }
        var idx = 0
        for (i, start) in segmentStartOffsets.enumerated() where start <= globalTime {
            idx = i
        }
        return (idx, max(0, globalTime - segmentStartOffsets[idx]))
    }

    /// 分段起始偏移（前缀和）
    private static func startOffsets(for segments: [VideoSegment]) -> [TimeInterval] {
        var offsets: [TimeInterval] = []
        var acc: TimeInterval = 0
        for seg in segments {
            offsets.append(acc)
            acc += seg.duration ?? 0
        }
        return offsets
    }

    public func play() {
        suppressAutoLoop = false
        shouldAutoPlay = true
        // item 未 ready 时不真正播放，仅标记自动播放——readyToPlay 后由 observer 接管
        guard player?.currentItem?.status == .readyToPlay else {
            shouldAutoPlay = true
            return
        }
        if case .finished = stateRelay.value {
            PlayerLogger.player.info("用户在片尾重新播放，回到全片起点: segments=\(self.segments.count)")
            if isMultiSegment {
                // 必须回到第 0 段，并先离开 finished；否则新 item 就绪时 play() 会重复重建。
                stateRelay.accept(.loading)
                currentTimeRelay.accept(0)
                progressRelay.accept(0)
                advanceToSegment(0, innerSeek: 0, autoplay: true)
                return
            }
            // 保留已加载的单段 asset。seek 和播放意图一起提交，不用迟到 completion 恢复播放，
            // 后续 pause()/seek()/换源可以直接覆盖意图，也不必重新请求可能已过期的 CDN 地址。
            player?.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
        }
        player?.play()
        stateRelay.accept(.playing)
    }

    public func pause() {
        // 用户暂停/切走：抑制随后可能到达的 Feed 循环重播，并清除自动起播意图。
        // 多段衔接/循环会重载 item，若不清 shouldAutoPlay，新段 readyToPlay 会自动 play()
        // 把用户在加载窗口内的暂停无声覆盖（甚至在 Feed 切条后于新封面下播出旧视频声音）。
        // 新视频起播不受影响：setVideoSegments 显式置回 true，play() 也会置回 true。
        suppressAutoLoop = true
        shouldAutoPlay = false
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
        retryWorkItem?.cancel()
        retryWorkItem = nil
        teardownItemObservers()
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        currentVideoId = nil
        currentMediaCacheKey = nil
        currentVideoURL = nil
        currentAudioURL = nil
        knownDuration = 0
        pendingSeekTime = 0
        segments = []
        segmentStartOffsets = []
        currentSegmentIndex = 0
        progressRelay.accept(0)
        currentTimeRelay.accept(0)
        durationRelay.accept(0)
        wasPlayingBeforeBackground = false
        loadingIndicator.stopAnimating()
    }

    public func seek(to progress: Float) {
        guard progress.isFinite else {
            PlayerLogger.player.warning("忽略非有限 seek 进度，保留当前播放位置")
            return
        }
        // 与显示/保存一致，用校正后的有效时长而非原始 item.duration。
        // fMP4/DASH 下 item.duration 可能是 nan（isNumeric=false），旧实现直接 return，
        // 导致进度条“能看不能拖”——显示走 durationRelay 正常、seek 却失效。
        guard let item = player?.currentItem, let duration = effectiveDuration(), duration > 1.0 else { return }
        let globalTarget = Double(min(1, max(0, progress))) * duration
        PlayerLogger.player.debug("用户请求定位: target=\(globalTarget, format: .fixed(precision: 2))s, duration=\(duration, format: .fixed(precision: 2))s")
        if case .finished = stateRelay.value, globalTarget < duration {
            // 已看完后拖离片尾只是选定位置，不能自动播放，也不能让下一次 play() 再回到零点。
            shouldAutoPlay = false
            suppressAutoLoop = true
            stateRelay.accept(.paused)
            PlayerLogger.player.debug("片尾定位已撤销结束状态，等待用户继续播放")
        }

        // 多段：目标落在其它段时需切段再段内 seek。
        // autoplay 取意图（pause() 已会清 shouldAutoPlay）：初始加载中跨段拖动不丢起播意图，
        // 暂停中拖动跨段后保持暂停（与单段 seek 行为一致）。
        if isMultiSegment {
            let (idx, inner) = mapGlobalTime(globalTarget)
            if idx != currentSegmentIndex {
                advanceToSegment(idx, innerSeek: inner, autoplay: shouldAutoPlay || stateRelay.value.isPlaying)
                return
            }
            // 当前段还在加载（跨段切换/初载中）：不能直接 seek，改写 pendingSeekTime，
            // 否则 readyToPlay 时残留的旧 pending 目标会把这次拖动回跳覆盖
            if item.status != .readyToPlay {
                pendingSeekTime = inner
                return
            }
            let time = CMTime(seconds: inner, preferredTimescale: 600)
            let tolerance = CMTime(seconds: 0.1, preferredTimescale: 600)
            player?.seek(to: time, toleranceBefore: tolerance, toleranceAfter: tolerance)
            return
        }

        // 单段：item 未就绪时同样改写 pendingSeekTime（避免与续播 pending 目标互相覆盖）
        if item.status != .readyToPlay {
            pendingSeekTime = globalTarget
            return
        }
        let time = CMTime(seconds: globalTarget, preferredTimescale: 600)
        let tolerance = CMTime(seconds: 0.1, preferredTimescale: 600)
        player?.seek(to: time, toleranceBefore: tolerance, toleranceAfter: tolerance)
    }

    // MARK: - Private

    /// 对外的时间流始终为有限非负秒数，未知时长用 0，避免 UI 格式化 NaN/∞ 时崩溃。
    static func resolvedPlaybackDuration(itemDuration: TimeInterval, knownDuration: TimeInterval,
                                         isMultiSegment: Bool) -> TimeInterval {
        if isMultiSegment { return knownDuration.isFinite && knownDuration > 0 ? knownDuration : 0 }
        if itemDuration.isFinite, itemDuration > 1 { return itemDuration }
        if knownDuration.isFinite, knownDuration > 0 { return knownDuration }
        return itemDuration.isFinite && itemDuration > 0 ? itemDuration : 0
    }

    /// 统一的有效时长解析：item.duration（可信时）→ durationRelay（API 修正）→ knownDuration。
    /// fMP4/DASH 的 item.duration 常为 nan，seek/保存/显示都必须走同一套回退，避免不一致。
    /// 多段视频的 item.duration 只是当前段时长，必须用全片总长（knownDuration/durationRelay）。
    private func effectiveDuration() -> TimeInterval? {
        if isMultiSegment {
            if knownDuration.isFinite, knownDuration > 1.0 { return knownDuration }
            if durationRelay.value.isFinite, durationRelay.value > 1.0 { return durationRelay.value }
            return nil
        }
        if let itemDur = player?.currentItem?.duration.seconds, itemDur.isFinite, itemDur > 1.0 {
            return itemDur
        }
        if durationRelay.value.isFinite, durationRelay.value > 1.0 {
            return durationRelay.value
        }
        if knownDuration.isFinite, knownDuration > 1.0 {
            return knownDuration
        }
        return nil
    }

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

    private func applyPlayerItem(_ item: AVPlayerItem, generation: UInt64) {
        let itemID = ObjectIdentifier(item)

        // 前向缓冲：详情页 30s 抗卡，Feed 可调小加快首帧、少浪费流量
        item.preferredForwardBufferDuration = preferredForwardBufferSeconds
        item.audioTimePitchAlgorithm = .timeDomain

        // 先注册 KVO，再设置 item——避免 readyToPlay 在 KVO 注册前发生
        observePlayerItem(item, generation: generation)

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
        if let playerLayer {
            // layer observer 也按 item 重建，避免它永久携带首个 item 的 generation。
            observeLayerReadyForDisplay(
                playerLayer,
                generation: generation,
                itemID: itemID
            )
        }
        // 让系统管理缓冲和 stall，避免纯视频流反复卡顿
        player?.automaticallyWaitsToMinimizeStalling = true

        // 观察 player 的 timeControlStatus 来精确检测播放/缓冲/暂停状态
        observeTimeControlStatus(generation: generation, itemID: itemID)

        addPeriodicTimeObserver(generation: generation, itemID: itemID)
    }

    /// generation 与 AVPlayer 当前 item 身份必须同时匹配；只校验 URL/videoId 无法区分
    /// “同一视频同一分段重载后”的新旧 AVPlayerItem。
    private func isCurrentLoad(generation: UInt64, itemID: ObjectIdentifier?) -> Bool {
        guard loadGeneration.accepts(generation) else { return false }
        guard let itemID else { return true }
        return player?.currentItem.map(ObjectIdentifier.init) == itemID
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
        // 用 ObjectIdentifier（Sendable）而非直接捕获 AVPlayerItem（非 Sendable）跨越 async
        guard let finishedItemID = (notification.object as? AVPlayerItem).map({ ObjectIdentifier($0) }) else {
            PlayerLogger.player.warning("收到缺少 AVPlayerItem 身份的播放结束通知，已忽略")
            return
        }
        // AVPlayerItemDidPlayToEndTime 可能在非主线程投递，UI/relay 更新与 seek 统一切回主线程
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // 只处理仍是当前 item 的完成事件（切走/换视频后旧 item 的完成事件忽略）
            guard self.player?.currentItem.map({ ObjectIdentifier($0) }) == finishedItemID else { return }

            // 多段视频：当前段播完且还有后续段 → 顺序衔接下一段（这是片中，不是片尾）
            if self.isMultiSegment, self.currentSegmentIndex + 1 < self.segments.count {
                PlayerLogger.player.info("分段播完，衔接下一段: \(self.currentSegmentIndex + 1)/\(self.segments.count)")
                // 结束通知可能排在用户暂停/租约转移之后；保留分段衔接但不复活已取消的起播意图。
                self.advanceToSegment(self.currentSegmentIndex + 1, innerSeek: 0,
                                      autoplay: self.shouldAutoPlay && !self.suppressAutoLoop)
                return
            }

            // 竖滑 Feed（不续播场景）：播完自动循环重播，符合抖音式体验；
            // 但若用户已暂停或已切走（suppressAutoLoop），则不恢复播放。
            if !self.resumeFromLastPosition {
                guard !self.suppressAutoLoop else { return }
                // 多段视频循环要回到第 0 段（seek(.zero) 只会回到最后一段的开头）
                if self.isMultiSegment {
                    self.advanceToSegment(0, innerSeek: 0, autoplay: true)
                    return
                }
                let generation = self.loadGeneration.current
                self.player?.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                    DispatchQueue.main.async { [weak self] in
                        guard let self,
                              !self.suppressAutoLoop,
                              self.isCurrentLoad(generation: generation, itemID: finishedItemID) else {
                            return
                        }
                        self.player?.play()
                    }
                }
                self.stateRelay.accept(.playing)
                return
            }
            // 详情页：一次性播放完成，清除续播记录（已看完）
            self.stateRelay.accept(.finished)
            if let videoId = self.currentVideoId, !videoId.isEmpty {
                PlaybackProgressManager.shared.clearProgress(for: videoId)
                PlayerLogger.player.info("播放完成，清除续播记录: \(videoId)")
            }
        }
    }

    private var wasPlayingBeforeBackground = false

    private func appDidEnterBackground() {
        // 加载中（尤其 DASH 双轨异步合成中）也可能带有自动起播意图。若只判断
        // isPlaying，item 会在 App 已进入后台后 ready 并自行播放音频。
        let isLoading: Bool
        if case .loading = stateRelay.value {
            isLoading = true
        } else {
            isLoading = false
        }
        wasPlayingBeforeBackground = stateRelay.value.isPlaying
            || (isLoading && shouldAutoPlay)
        if wasPlayingBeforeBackground {
            pause() // pause() 内会保存进度
        }
    }

    private func appWillEnterForeground() {
        if wasPlayingBeforeBackground { play() }
    }

    // MARK: - Error Retry (指数退避，参考 BiliDemo)

    /// 尝试重试，返回 true 表示已安排重试，false 表示放弃
    private func attemptRetry(
        for failure: PlayerItemFailure,
        generation: UInt64,
        itemID: ObjectIdentifier?
    ) -> Bool {
        guard isCurrentLoad(generation: generation, itemID: itemID) else {
            PlayerLogger.player.info("旧 item 错误回调已失效，不安排重试: callbackGeneration=\(generation), activeGeneration=\(self.loadGeneration.current)")
            return false
        }

        // 预算由换源或成功 readyToPlay 重置；慢超时也消耗次数，不能每过 5 秒就无限重试。
        guard retryCount < Self.maxRetryCount else {
            PlayerLogger.player.error("已达最大重试次数(\(Self.maxRetryCount))，放弃")
            return false
        }

        // 判断是否为可重试错误
        guard Self.isRetryableError(failure) else {
            PlayerLogger.player.error("不可重试的错误: \(failure.message)")
            return false
        }

        retryCount += 1
        // 指数退避：1s / 2s / 4s
        let delay = pow(2.0, Double(retryCount - 1))
        PlayerLogger.player.info("准备重试 \(self.retryCount)/\(Self.maxRetryCount)，延迟 \(delay, format: .fixed(precision: 0))s")

        // 捕获排期时的视频身份；触发时若共享播放器已切到别的视频/别的分段则丢弃本次重试。
        let scheduledURL = currentVideoURL
        let scheduledVideoId = currentVideoId
        let scheduledSegmentIndex = currentSegmentIndex
        retryWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  self.isCurrentLoad(generation: generation, itemID: itemID),
                  self.currentVideoURL == scheduledURL,
                  self.currentVideoId == scheduledVideoId,
                  self.currentSegmentIndex == scheduledSegmentIndex else {
                PlayerLogger.player.info("重试触发时 item/generation 已切换，丢弃: callbackGeneration=\(generation)")
                return
            }
            let wasPlaying = self.shouldAutoPlay || self.stateRelay.value.isPlaying
            // 重载当前分段（不走 setVideoSegments 全量入口：保留 segments/knownDuration/retryCount）。
            // 断点优先级：未消费的 pendingSeekTime（初载失败时续播/seek 目标还没生效）
            // > 最近播放时间反推（已播过一段时间后失败）。
            let inner: TimeInterval
            if self.pendingSeekTime > 0 {
                inner = self.pendingSeekTime
            } else {
                inner = max(0, self.currentTimeRelay.value - self.currentSegmentStart)
            }
            self.showPoster()
            self.stateRelay.accept(.loading)
            self.advanceToSegment(scheduledSegmentIndex, innerSeek: inner, autoplay: wasPlaying)
        }
        retryWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        return true
    }

    /// 判断错误是否可重试（网络类 + 部分 AVFoundation 临时错误）
    private static func isRetryableError(_ failure: PlayerItemFailure) -> Bool {
        let code = failure.code
        let domain = failure.domain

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
        // fMP4 / DASH 场景下 AVPlayerItem.duration 可能为 nan 或极短值，
        // 续播保存复用统一的 effectiveDuration()（readyToPlay 阶段已校正的 API 时长）。
        guard let videoId = currentVideoId, !videoId.isEmpty,
              let item = player?.currentItem,
              let dur = effectiveDuration() else { return }

        // 多段视频：保存全局时间（段全局起点 + 段内时间），恢复时再映射回段+段内偏移
        let inner = item.currentTime().seconds
        guard inner.isFinite else { return }
        let current = currentSegmentStart + inner
        guard current > 0 else { return }

        let prog = current / dur
        PlaybackProgressManager.shared.saveProgress(
            videoId: videoId,
            progress: prog,
            currentTime: current,
            duration: dur
        )
    }
}

// MARK: - Item / Player Observation

/// 观察器回调具有独立的异步生命周期，集中在同文件扩展中，避免播放器核心命令与
/// KVO/定时回调门控继续堆叠在主类体内。private 成员在同文件扩展中仍保持封装边界。
private extension VideoPlayerView {
    private func observePlayerItem(_ item: AVPlayerItem, generation: UInt64) {
        let itemID = ObjectIdentifier(item)

        // 按 item 订阅 didPlayToEndTime（不会收到其他 VideoPlayerView 的 item 通知）
        endOfItemCancellable = NotificationCenter.default
            .publisher(for: .AVPlayerItemDidPlayToEndTime, object: item)
            .sink { [weak self] notification in
                self?.playerDidFinish(notification)
            }

        playerItemObservation = item.observe(\.status) { [weak self] item, _ in
            guard self != nil else { return }

            // KVO 可能由 AVFoundation 内部线程调用；在这里立刻提取值快照，主线程闭包不捕获
            // AVPlayerItem / Error 等非 Sendable 对象。
            let snapshot: PlayerItemStatusSnapshot
            switch item.status {
            case .readyToPlay:
                snapshot = .ready(duration: item.duration.seconds)
            case .failed:
                snapshot = .failed(item.error.map { PlayerItemFailure(error: $0) })
            default:
                return
            }

            DispatchQueue.main.async { [weak self] in
                self?.handlePlayerItemStatus(
                    snapshot,
                    generation: generation,
                    itemID: itemID
                )
            }
        }
    }

    private func handlePlayerItemStatus(
        _ snapshot: PlayerItemStatusSnapshot,
        generation: UInt64,
        itemID: ObjectIdentifier
    ) {
        guard isCurrentLoad(generation: generation, itemID: itemID) else {
            PlayerLogger.player.info("忽略旧 item KVO 回调: callbackGeneration=\(generation), activeGeneration=\(self.loadGeneration.current)")
            return
        }

        switch snapshot {
        case .ready(let itemDuration):
            // fMP4 的 item.duration 可能为 nan/0/极短值，优先使用 API 提供的时长；
            // 多段视频的 item.duration 只是当前段长，durationRelay 必须是全片总长。
            let resolvedDuration = Self.resolvedPlaybackDuration(
                itemDuration: itemDuration, knownDuration: knownDuration, isMultiSegment: isMultiSegment
            )
            if resolvedDuration == 0 {
                PlayerLogger.player.notice("媒体时长尚不可用，展示未知时长并等待有效媒体信息: generation=\(generation)")
            }
            durationRelay.accept(resolvedDuration)
            loadingIndicator.stopAnimating()
            retryCount = 0

            // 恢复播放进度（seekToTime 续播）。seek completion 可能晚于下一次切 item，
            // 因此完成时再次校验同一 generation + item 身份。
            if pendingSeekTime > 0 {
                let seekTime = CMTime(seconds: pendingSeekTime, preferredTimescale: 600)
                let tolerance = CMTime(seconds: 0.5, preferredTimescale: 600)
                pendingSeekTime = 0
                player?.seek(
                    to: seekTime,
                    toleranceBefore: tolerance,
                    toleranceAfter: tolerance
                ) { [weak self] _ in
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        guard self.isCurrentLoad(generation: generation, itemID: itemID) else {
                            PlayerLogger.player.info("忽略旧 item seek 完成回调: callbackGeneration=\(generation), activeGeneration=\(self.loadGeneration.current)")
                            return
                        }
                        guard self.shouldAutoPlay else { return }
                        self.play()
                    }
                }
            } else if shouldAutoPlay {
                play()
            }

        case .failed(let failure):
            loadingIndicator.stopAnimating()
            guard let failure else {
                PlayerLogger.player.error("播放器 item 失败但没有提供底层错误: generation=\(generation)")
                stateRelay.accept(.failed("视频加载失败"))
                return
            }

            if !attemptRetry(for: failure, generation: generation, itemID: itemID) {
                stateRelay.accept(.failed(failure.message))
            }
        }
    }

    /// 观察 AVPlayer.timeControlStatus 精确检测播放/缓冲/暂停状态
    private func observeTimeControlStatus(generation: UInt64, itemID: ObjectIdentifier) {
        timeControlObservation = player?.observe(\.timeControlStatus) { [weak self] player, _ in
            guard self != nil else { return }

            let snapshot: PlayerTimeControlSnapshot
            switch player.timeControlStatus {
            case .playing:
                snapshot = .playing
            case .waitingToPlayAtSpecifiedRate:
                snapshot = .waiting
            case .paused:
                snapshot = .paused
            @unknown default:
                snapshot = .unknown
            }

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard self.isCurrentLoad(generation: generation, itemID: itemID) else {
                    PlayerLogger.player.info("忽略旧 item 播放状态回调: callbackGeneration=\(generation), activeGeneration=\(self.loadGeneration.current)")
                    return
                }

                switch snapshot {
                case .playing:
                    // 同一 item 的 KVO 快照也会排队迟到；用户已 pause 后，不能再把 UI 改回播放中。
                    guard self.shouldAutoPlay else {
                        PlayerLogger.player.debug("丢弃与当前暂停意图冲突的 playing 快照: generation=\(generation)")
                        return
                    }
                    self.loadingIndicator.stopAnimating()
                    self.hidePoster() // 兜底：真正开始播放即隐藏封面海报
                    self.stateRelay.accept(.playing)
                case .waiting:
                    self.loadingIndicator.startAnimating()
                case .paused:
                    self.loadingIndicator.stopAnimating()
                case .unknown:
                    break
                }
            }
        }
    }

    /// 观察首帧是否就绪，就绪后隐藏封面海报（避免加载期不透明黑色 layer 造成黑屏）
    private func observeLayerReadyForDisplay(
        _ layer: AVPlayerLayer,
        generation: UInt64,
        itemID: ObjectIdentifier
    ) {
        layerReadyObservation?.invalidate()
        // 只捕获 Sendable 的 Bool（change.newValue），不要把 AVPlayerLayer 送进 main.async（Swift6 数据竞争）
        layerReadyObservation = layer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] _, change in
            let ready = change.newValue ?? false
            guard ready else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard self.isCurrentLoad(generation: generation, itemID: itemID),
                      self.player?.currentItem?.status == .readyToPlay else {
                    PlayerLogger.player.info("忽略旧 item 首帧回调: callbackGeneration=\(generation), activeGeneration=\(self.loadGeneration.current)")
                    return
                }
                self.hidePoster()
            }
        }
    }

    private func addPeriodicTimeObserver(generation: UInt64, itemID: ObjectIdentifier) {
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserverToken = player?.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            let itemTime = time.seconds
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard self.isCurrentLoad(generation: generation, itemID: itemID) else {
                    PlayerLogger.player.debug("忽略旧 item 进度回调: callbackGeneration=\(generation), activeGeneration=\(self.loadGeneration.current)")
                    return
                }
                // 多段视频：全局时间 = 当前段全局起点 + 段内时间
                let current = self.currentSegmentStart + itemTime
                guard current.isFinite, current >= 0 else {
                    PlayerLogger.player.debug("忽略无效媒体时间，等待下一次有效进度回调")
                    return
                }
                // 某些媒体在 readyToPlay 时仍未知时长，后续才解析出有效值；持续复核，
                // 不能因为首个快照是 NaN 就让时间/进度永久停在 0。
                let duration = Self.resolvedPlaybackDuration(
                    itemDuration: self.player?.currentItem?.duration.seconds ?? 0,
                    knownDuration: self.knownDuration, isMultiSegment: self.isMultiSegment
                )
                if duration != self.durationRelay.value { self.durationRelay.accept(duration) }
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
    }

    private func removePeriodicTimeObserver() {
        if let token = timeObserverToken {
            player?.removeTimeObserver(token)
            timeObserverToken = nil
        }
    }
}
