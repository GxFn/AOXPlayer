import XCTest
@testable import AOXPlayer

final class LiveStreamPlaybackStateTests: XCTestCase {
    func testRouteSwitchAndCleanupInvalidateOldCallbacks() {
        var state = LiveStreamPlaybackState()
        guard case let .candidate(index, firstGeneration) = state.installCandidates(count: 2) else {
            return XCTFail("应开始第一条线路")
        }
        XCTAssertEqual(index, 0)

        state.invalidate()
        guard case let .candidate(nextIndex, secondGeneration) = state.advanceAfterFailure() else {
            return XCTFail("应切换到第二条线路")
        }

        XCTAssertEqual(nextIndex, 1)
        XCTAssertFalse(state.accepts(firstGeneration))
        XCTAssertTrue(state.accepts(secondGeneration))

        state.invalidate()
        XCTAssertFalse(state.accepts(secondGeneration))
    }

    func testTransportPlayingDoesNotOpenFirstFrameGate() {
        var state = LiveStreamPlaybackState()
        guard case let .candidate(_, generation) = state.installCandidates(count: 1) else {
            return XCTFail("应安装候选线路")
        }

        XCTAssertTrue(state.markTransportPlaying(generation: generation))
        XCTAssertTrue(state.isTransportPlaying)
        XCTAssertFalse(state.isFirstFrameReady, "playing 不能替代 AVPlayerLayer.readyForDisplay")
        XCTAssertTrue(state.shouldShowLoadingIndicator)

        XCTAssertTrue(state.markFirstFrameReady(generation: generation))
        XCTAssertTrue(state.isFirstFrameReady)
        XCTAssertFalse(state.shouldShowLoadingIndicator)
        XCTAssertFalse(state.markFirstFrameReady(generation: generation), "同一首帧只能完成一次")
    }

    func testCandidateExhaustionIsReportedOnlyOncePerBatch() {
        var state = LiveStreamPlaybackState()
        _ = state.installCandidates(count: 1)

        XCTAssertEqual(state.advanceAfterFailure(), .exhausted(shouldNotify: true))
        XCTAssertEqual(state.advanceAfterFailure(), .exhausted(shouldNotify: false))

        _ = state.installCandidates(count: 1)
        XCTAssertEqual(state.advanceAfterFailure(), .exhausted(shouldNotify: true))
    }

    func testStaleReadinessCallbackCannotCompleteNewCandidate() {
        var state = LiveStreamPlaybackState()
        guard case let .candidate(_, oldGeneration) = state.installCandidates(count: 2) else {
            return XCTFail("应安装候选线路")
        }
        state.invalidate()
        guard case let .candidate(_, currentGeneration) = state.advanceAfterFailure() else {
            return XCTFail("应切换候选线路")
        }

        XCTAssertFalse(state.markFirstFrameReady(generation: oldGeneration))
        XCTAssertFalse(state.isFirstFrameReady)
        XCTAssertTrue(state.markFirstFrameReady(generation: currentGeneration))
    }

    func testOnlyPostFirstFrameWaitingNeedsStallRecoveryAndPlayingClearsIt() {
        var state = LiveStreamPlaybackState()
        guard case let .candidate(_, generation) = state.installCandidates(count: 1) else {
            return XCTFail("应安装候选线路")
        }

        XCTAssertFalse(state.markTransportWaiting(generation: generation))
        XCTAssertTrue(state.markFirstFrameReady(generation: generation))
        XCTAssertTrue(state.markTransportWaiting(generation: generation))
        XCTAssertFalse(state.isTransportPlaying)
        XCTAssertTrue(state.shouldShowLoadingIndicator)

        XCTAssertTrue(state.markTransportPlaying(generation: generation))
        XCTAssertTrue(state.isTransportPlaying, "恢复播放后 stall watchdog 应可被取消")
        XCTAssertFalse(state.shouldShowLoadingIndicator, "恢复播放后必须撤下 loading spinner")
    }

    func testForegroundWithContinuouslyPlayingTransportDoesNotCreateFalseStall() {
        var state = LiveStreamPlaybackState()
        guard case let .candidate(_, generation) = state.installCandidates(count: 1) else {
            return XCTFail("应安装候选线路")
        }
        XCTAssertTrue(state.markFirstFrameReady(generation: generation))
        XCTAssertTrue(state.markTransportPlaying(generation: generation))

        // 模拟 inactive 前后 AVPlayer 都保持 playing：恢复逻辑应再次确认 playing，
        // 而不是先伪造 waiting 导致 spinner 常驻并在 15 秒后误切线路。
        XCTAssertTrue(state.markTransportPlaying(generation: generation))
        XCTAssertTrue(state.isTransportPlaying)
        XCTAssertFalse(state.shouldShowLoadingIndicator)
    }
}
