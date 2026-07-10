import Foundation

/// 直播播放器的纯状态机，用单调代次拒绝 KVO、超时任务等迟到回调。
///
/// AVFoundation 对象留在主线程视图中；这里仅保存值类型状态，因此可以直接做并发和边界回归测试。
struct LiveStreamPlaybackState: Sendable {
    enum Transition: Sendable, Equatable {
        case candidate(index: Int, generation: UInt64)
        case exhausted(shouldNotify: Bool)
    }

    private(set) var generation: UInt64 = 0
    private(set) var candidateCount = 0
    private(set) var currentCandidateIndex = 0
    private(set) var isTransportPlaying = false
    private(set) var isFirstFrameReady = false
    private var didReportExhaustion = false

    /// 首帧未呈现或首帧后传输未推进时显示 loading；恢复 playing 后必须撤下 spinner。
    var shouldShowLoadingIndicator: Bool {
        !isFirstFrameReady || !isTransportPlaying
    }

    mutating func installCandidates(count: Int) -> Transition {
        generation &+= 1
        candidateCount = max(0, count)
        currentCandidateIndex = 0
        isTransportPlaying = false
        isFirstFrameReady = false
        didReportExhaustion = false
        guard candidateCount > 0 else {
            return claimExhaustion()
        }
        return .candidate(index: 0, generation: generation)
    }

    /// 当前线路失败后推进一次；到达末尾时，同一候选批次只允许上报一次耗尽事件。
    mutating func advanceAfterFailure() -> Transition {
        generation &+= 1
        isTransportPlaying = false
        isFirstFrameReady = false
        let nextIndex = currentCandidateIndex + 1
        guard nextIndex < candidateCount else {
            return claimExhaustion()
        }
        currentCandidateIndex = nextIndex
        return .candidate(index: nextIndex, generation: generation)
    }

    /// 切线路、离页或重载都会使旧回调失效。
    mutating func invalidate() {
        generation &+= 1
        isTransportPlaying = false
        isFirstFrameReady = false
    }

    /// timeControlStatus 只能说明传输时钟开始推进，不能证明图层已有首帧。
    @discardableResult
    mutating func markTransportPlaying(generation callbackGeneration: UInt64) -> Bool {
        guard generation == callbackGeneration else { return false }
        isTransportPlaying = true
        return true
    }

    /// 首帧后的 waiting/paused 才需要卡顿 watchdog；首帧前仍由 first-frame deadline 负责。
    @discardableResult
    mutating func markTransportWaiting(generation callbackGeneration: UInt64) -> Bool {
        guard generation == callbackGeneration else { return false }
        isTransportPlaying = false
        return isFirstFrameReady
    }

    /// 只有 AVPlayerLayer.readyForDisplay 才能完成首帧门。
    @discardableResult
    mutating func markFirstFrameReady(generation callbackGeneration: UInt64) -> Bool {
        guard generation == callbackGeneration, !isFirstFrameReady else { return false }
        isFirstFrameReady = true
        return true
    }

    func accepts(_ callbackGeneration: UInt64) -> Bool {
        generation == callbackGeneration
    }

    private mutating func claimExhaustion() -> Transition {
        let shouldNotify = !didReportExhaustion
        didReportExhaustion = true
        return .exhausted(shouldNotify: shouldNotify)
    }
}
