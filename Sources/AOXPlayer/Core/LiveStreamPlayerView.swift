import AVFoundation
import OSLog
import UIKit

/// AOXPlayer 统一持有直播 AVPlayer、AVPlayerLayer、KVO、超时和线路切换生命周期。
///
/// Feature 只需要传入与 Networking 解耦的 `LiveStreamCandidate`，并响应候选耗尽/手动重试事件。
@MainActor
public final class LiveStreamPlayerView: UIView {
    private static let firstFrameTimeout: Duration = .seconds(15)
    private static let playbackStallTimeout: Duration = .seconds(15)
    private static let defaultHeaders = [
        "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148 Safari/604.1",
        "Referer": "https://live.bilibili.com/",
    ]

    private let playerSurface = LiveStreamLayerView()
    private let loadingIndicator = UIActivityIndicatorView(style: .large)
    private let retryButton = UIButton(type: .system)
    private var player: AVPlayer?
    private var itemStatusObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private var layerReadyObservation: NSKeyValueObservation?
    private var firstFrameTimeoutTask: Task<Void, Never>?
    private var playbackStallTimeoutTask: Task<Void, Never>?
    private var itemFailedToEndObserver: NSObjectProtocol?
    private var itemPlaybackStalledObserver: NSObjectProtocol?
    private var applicationWillResignActiveObserver: NSObjectProtocol?
    private var applicationDidBecomeActiveObserver: NSObjectProtocol?
    private var isApplicationActive = true
    private var candidates: [LiveStreamCandidate] = []
    private var playbackState = LiveStreamPlaybackState()
    private var onCandidatesExhausted: (@MainActor @Sendable () -> Void)?
    private var onRetry: (@MainActor @Sendable () -> Void)?

    public override init(frame: CGRect) {
        super.init(frame: frame)
        setupUI()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("LiveStreamPlayerView 不支持 Storyboard 初始化")
    }

    deinit {
        // UIView 按 UIKit 契约在主线程释放；兜底移除 block-based Notification observer，
        // 即使宿主遗漏显式 cleanup 也不在 NotificationCenter 留下无效注册。
        MainActor.assumeIsolated {
            if let applicationWillResignActiveObserver {
                NotificationCenter.default.removeObserver(applicationWillResignActiveObserver)
            }
            if let applicationDidBecomeActiveObserver {
                NotificationCenter.default.removeObserver(applicationDidBecomeActiveObserver)
            }
            cleanup(resetCallbacks: true)
        }
    }

    /// 安装一批线路。空数组表示上层正在刷新签名 URL，会撤下旧流并回到 loading。
    public func configure(
        candidates: [LiveStreamCandidate],
        onCandidatesExhausted: @escaping @MainActor @Sendable () -> Void,
        onRetry: @escaping @MainActor @Sendable () -> Void
    ) {
        self.onCandidatesExhausted = onCandidatesExhausted
        self.onRetry = onRetry

        guard !candidates.isEmpty else {
            if !self.candidates.isEmpty {
                prepareForReload()
            }
            return
        }
        guard candidates != self.candidates else { return }
        startPlayback(candidates: candidates)
    }

    /// 上层开始刷新签名 URL 时立即失效旧线路，避免刷新失败后继续播放过期资源。
    public func prepareForReload() {
        cleanup(resetCallbacks: false)
        retryButton.isHidden = true
        loadingIndicator.startAnimating()
    }

    /// 页面离开时取消超时/KVO、推进代次并释放 AVPlayer。
    public func cleanup() {
        cleanup(resetCallbacks: true)
    }

    private func cleanup(resetCallbacks: Bool) {
        teardownCurrentPlayer()
        candidates.removeAll()
        _ = playbackState.installCandidates(count: 0)
        if resetCallbacks {
            onCandidatesExhausted = nil
            onRetry = nil
        }
    }

    private func setupUI() {
        backgroundColor = .black
        playerSurface.translatesAutoresizingMaskIntoConstraints = false
        loadingIndicator.translatesAutoresizingMaskIntoConstraints = false
        retryButton.translatesAutoresizingMaskIntoConstraints = false
        addSubview(playerSurface)
        addSubview(loadingIndicator)
        addSubview(retryButton)
        NSLayoutConstraint.activate([
            playerSurface.topAnchor.constraint(equalTo: topAnchor),
            playerSurface.bottomAnchor.constraint(equalTo: bottomAnchor),
            playerSurface.leadingAnchor.constraint(equalTo: leadingAnchor),
            playerSurface.trailingAnchor.constraint(equalTo: trailingAnchor),
            loadingIndicator.centerXAnchor.constraint(equalTo: centerXAnchor),
            loadingIndicator.centerYAnchor.constraint(equalTo: centerYAnchor),
            retryButton.centerXAnchor.constraint(equalTo: centerXAnchor),
            retryButton.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        loadingIndicator.color = .white
        loadingIndicator.startAnimating()
        retryButton.setTitle("播放失败，点击重试", for: .normal)
        retryButton.setTitleColor(UIColor.white.withAlphaComponent(0.75), for: .normal)
        retryButton.isHidden = true
        retryButton.addAction(
            UIAction { @MainActor [weak self] _ in
                guard let self else { return }
                PlayerLogger.player.info("用户手动重试直播播放，将由业务层从最高画质重新拉流")
                self.prepareForReload()
                self.onRetry?()
            },
            for: .touchUpInside
        )
        isApplicationActive = UIApplication.shared.applicationState == .active
        applicationWillResignActiveObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.applicationWillResignActive() }
        }
        applicationDidBecomeActiveObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.applicationDidBecomeActive() }
        }
    }

    private func startPlayback(candidates: [LiveStreamCandidate]) {
        teardownCurrentPlayer()
        self.candidates = candidates
        retryButton.isHidden = true
        loadingIndicator.startAnimating()
        Task {
            await PlaybackAudioSessionCoordinator.shared.activate(reason: "直播首批候选开始播放")
        }
        handle(playbackState.installCandidates(count: candidates.count), reason: "初始线路")
    }

    private func handle(_ transition: LiveStreamPlaybackState.Transition, reason: String) {
        switch transition {
        case let .candidate(index, generation):
            playCandidate(at: index, generation: generation, reason: reason)
        case let .exhausted(shouldNotify):
            finishPlaybackFailure(reason: reason, shouldNotify: shouldNotify)
        }
    }

    private func playCandidate(at index: Int, generation: UInt64, reason: String) {
        guard candidates.indices.contains(index) else {
            handle(playbackState.advanceAfterFailure(), reason: "候选线路索引越界")
            return
        }
        let candidate = candidates[index]
        retryButton.isHidden = true
        loadingIndicator.startAnimating()

        let asset = AVURLAsset(
            url: candidate.url,
            options: ["AVURLAssetHTTPHeaderFieldsKey": Self.defaultHeaders]
        )
        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        self.player = player
        playerSurface.playerLayer.player = player

        itemStatusObservation = item.observe(\.status, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.handleItemStatus(generation: generation, candidate: candidate)
            }
        }

        timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.handleTimeControlStatus(generation: generation, candidate: candidate)
            }
        }

        layerReadyObservation = playerSurface.playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.handleLayerReadiness(generation: generation, candidate: candidate)
            }
        }


        itemFailedToEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] notification in
            let error = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError
            Task { @MainActor [weak self] in
                self?.handleFailedToPlayToEnd(
                    generation: generation,
                    candidate: candidate,
                    errorDomain: error?.domain,
                    errorCode: error?.code
                )
            }
        }
        itemPlaybackStalledObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemPlaybackStalled,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handlePlaybackStalled(generation: generation, candidate: candidate)
            }
        }

        player.play()
        PlayerLogger.player.info(
            "尝试直播线路: reason=\(reason), generation=\(generation), index=\(index + 1)/\(self.candidates.count), host=\(candidate.host), quality=\(candidate.quality ?? 0)"
        )
        scheduleFirstFrameTimeout(generation: generation, candidate: candidate)
    }

    private func handleItemStatus(generation: UInt64, candidate: LiveStreamCandidate) {
        guard playbackState.accepts(generation), let item = player?.currentItem else { return }
        switch item.status {
        case .failed:
            let nsError = item.error as NSError?
            PlayerLogger.player.error(
                "直播线路失败: host=\(candidate.host), quality=\(candidate.quality ?? 0), errorDomain=\(nsError?.domain ?? "unknown"), errorCode=\(nsError?.code ?? 0)"
            )
            switchToNextCandidate(reason: "当前线路加载失败")
        case .readyToPlay:
            PlayerLogger.player.info(
                "直播线路资源已就绪，继续等待图层首帧: protocol=\(candidate.protocolName), format=\(candidate.formatName), mirror=\(candidate.mirrorIndex + 1), host=\(candidate.host)"
            )
        default:
            break
        }
    }

    private func handleTimeControlStatus(generation: UInt64, candidate: LiveStreamCandidate) {
        guard playbackState.accepts(generation), let status = player?.timeControlStatus else { return }
        switch status {
        case .playing:
            _ = playbackState.markTransportPlaying(generation: generation)
            cancelPlaybackStallTimeout()
            if playbackState.shouldShowLoadingIndicator {
                // playing 可能发生在视频图层真正呈现前，不能在这里关闭首帧超时。
                loadingIndicator.startAnimating()
                PlayerLogger.player.debug("直播传输时钟已推进，等待 readyForDisplay: host=\(candidate.host)")
            } else {
                loadingIndicator.stopAnimating()
                PlayerLogger.player.info("直播从卡顿恢复播放: generation=\(generation), host=\(candidate.host)")
            }
        case .waitingToPlayAtSpecifiedRate:
            loadingIndicator.startAnimating()
            if isApplicationActive, playbackState.markTransportWaiting(generation: generation) {
                schedulePlaybackStallTimeout(generation: generation, candidate: candidate, reason: "timeControl waiting")
            }
        case .paused:
            if isApplicationActive, playbackState.markTransportWaiting(generation: generation) {
                loadingIndicator.startAnimating()
                schedulePlaybackStallTimeout(generation: generation, candidate: candidate, reason: "unexpected pause")
            }
        default:
            break
        }
    }

    private func handleLayerReadiness(generation: UInt64, candidate: LiveStreamCandidate) {
        guard playerSurface.playerLayer.isReadyForDisplay,
              playbackState.markFirstFrameReady(generation: generation) else { return }
        firstFrameTimeoutTask?.cancel()
        firstFrameTimeoutTask = nil
        if player?.timeControlStatus == .playing {
            _ = playbackState.markTransportPlaying(generation: generation)
            loadingIndicator.stopAnimating()
        } else if isApplicationActive {
            // readyForDisplay 可能在 transport 已进入 waiting 后才到达，而 waiting KVO
            // 当时因“尚无首帧”不会建 watchdog；这里补上首帧后的恢复期限。
            _ = playbackState.markTransportWaiting(generation: generation)
            loadingIndicator.startAnimating()
            schedulePlaybackStallTimeout(
                generation: generation,
                candidate: candidate,
                reason: "first frame ready while transport not playing"
            )
        }
        PlayerLogger.player.info(
            "直播首帧已呈现: host=\(candidate.host), quality=\(candidate.quality ?? 0), mirror=\(candidate.mirrorIndex + 1)"
        )
    }

    private func teardownCurrentPlayer() {
        playbackState.invalidate()
        firstFrameTimeoutTask?.cancel()
        firstFrameTimeoutTask = nil
        cancelPlaybackStallTimeout()
        if let itemFailedToEndObserver {
            NotificationCenter.default.removeObserver(itemFailedToEndObserver)
            self.itemFailedToEndObserver = nil
        }
        if let itemPlaybackStalledObserver {
            NotificationCenter.default.removeObserver(itemPlaybackStalledObserver)
            self.itemPlaybackStalledObserver = nil
        }
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
        timeControlObservation?.invalidate()
        timeControlObservation = nil
        layerReadyObservation?.invalidate()
        layerReadyObservation = nil
        player?.pause()
        playerSurface.playerLayer.player = nil
        player = nil
    }

    private func scheduleFirstFrameTimeout(generation: UInt64, candidate: LiveStreamCandidate) {
        firstFrameTimeoutTask?.cancel()
        firstFrameTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.firstFrameTimeout)
            guard !Task.isCancelled,
                  let self,
                  self.isApplicationActive,
                  self.playbackState.accepts(generation),
                  !self.playbackState.isFirstFrameReady else { return }
            PlayerLogger.player.warning(
                "直播首帧超时: generation=\(generation), host=\(candidate.host), mirror=\(candidate.mirrorIndex + 1), transportPlaying=\(self.playbackState.isTransportPlaying)"
            )
            self.switchToNextCandidate(reason: "首帧等待超过15秒")
        }
    }

    private func handlePlaybackStalled(generation: UInt64, candidate: LiveStreamCandidate) {
        guard playbackState.accepts(generation), playbackState.isFirstFrameReady else { return }
        _ = playbackState.markTransportWaiting(generation: generation)
        loadingIndicator.startAnimating()
        PlayerLogger.player.warning(
            "直播播放发生 stall，启动恢复期限: generation=\(generation), host=\(candidate.host)"
        )
        if isApplicationActive {
            schedulePlaybackStallTimeout(generation: generation, candidate: candidate, reason: "playback stalled")
        }
    }

    private func handleFailedToPlayToEnd(
        generation: UInt64,
        candidate: LiveStreamCandidate,
        errorDomain: String?,
        errorCode: Int?
    ) {
        guard playbackState.accepts(generation) else { return }
        PlayerLogger.player.error(
            "直播播放中途失败: generation=\(generation), host=\(candidate.host), errorDomain=\(errorDomain ?? "unknown"), errorCode=\(errorCode ?? 0)"
        )
        switchToNextCandidate(reason: "播放中途失败")
    }

    private func schedulePlaybackStallTimeout(
        generation: UInt64,
        candidate: LiveStreamCandidate,
        reason: String
    ) {
        playbackStallTimeoutTask?.cancel()
        playbackStallTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.playbackStallTimeout)
            guard !Task.isCancelled,
                  let self,
                  self.isApplicationActive,
                  self.playbackState.accepts(generation),
                  self.playbackState.isFirstFrameReady,
                  !self.playbackState.isTransportPlaying else { return }
            PlayerLogger.player.warning(
                "直播首帧后恢复超时: reason=\(reason), generation=\(generation), host=\(candidate.host)"
            )
            self.switchToNextCandidate(reason: "首帧后连续卡顿超过15秒")
        }
    }

    private func cancelPlaybackStallTimeout() {
        playbackStallTimeoutTask?.cancel()
        playbackStallTimeoutTask = nil
    }

    private func applicationWillResignActive() {
        isApplicationActive = false
        firstFrameTimeoutTask?.cancel()
        firstFrameTimeoutTask = nil
        cancelPlaybackStallTimeout()
        PlayerLogger.player.info("App 进入非活动态，暂停直播首帧/卡顿恢复计时")
    }

    private func applicationDidBecomeActive() {
        guard !isApplicationActive else { return }
        isApplicationActive = true
        guard player != nil,
              candidates.indices.contains(playbackState.currentCandidateIndex) else { return }
        let generation = playbackState.generation
        let candidate = candidates[playbackState.currentCandidateIndex]
        player?.play()
        if playbackState.isFirstFrameReady {
            if player?.timeControlStatus == .playing {
                _ = playbackState.markTransportPlaying(generation: generation)
                cancelPlaybackStallTimeout()
                loadingIndicator.stopAnimating()
            } else {
                _ = playbackState.markTransportWaiting(generation: generation)
                loadingIndicator.startAnimating()
                schedulePlaybackStallTimeout(
                    generation: generation,
                    candidate: candidate,
                    reason: "foreground resume"
                )
            }
        } else {
            scheduleFirstFrameTimeout(generation: generation, candidate: candidate)
        }
        PlayerLogger.player.info(
            "App 回到前台，重新启动直播恢复预算: generation=\(generation), host=\(candidate.host)"
        )
    }

    private func switchToNextCandidate(reason: String) {
        let previousIndex = playbackState.currentCandidateIndex
        let previousHost = candidates.indices.contains(previousIndex) ? candidates[previousIndex].host : "unknown"
        teardownCurrentPlayer()
        let transition = playbackState.advanceAfterFailure()
        if case let .candidate(nextIndex, _) = transition, candidates.indices.contains(nextIndex) {
            PlayerLogger.player.warning(
                "切换直播线路: reason=\(reason), fromHost=\(previousHost), toHost=\(self.candidates[nextIndex].host), toMirror=\(self.candidates[nextIndex].mirrorIndex + 1)"
            )
        }
        handle(transition, reason: reason)
    }

    private func finishPlaybackFailure(reason: String, shouldNotify: Bool) {
        loadingIndicator.stopAnimating()
        retryButton.isHidden = false
        PlayerLogger.player.error(
            "直播候选线路已耗尽: reason=\(reason), candidates=\(self.candidates.count), notifyBusiness=\(shouldNotify)"
        )
        guard shouldNotify else { return }
        onCandidatesExhausted?()
    }
}

@MainActor
private final class LiveStreamLayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }

    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        playerLayer.videoGravity = .resizeAspect
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("LiveStreamLayerView 不支持 Storyboard 初始化")
    }
}
