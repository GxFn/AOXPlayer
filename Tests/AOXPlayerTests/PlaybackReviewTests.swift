import AVFoundation
import Foundation
import Testing
@testable import AOXPlayer

@MainActor
struct PlaybackReviewTests {
    @Test(arguments: [Double.nan, .infinity, -.infinity, -1])
    func unknownDurationNeverPublishesNonfiniteTime(_ invalid: Double) {
        #expect(VideoPlayerView.resolvedPlaybackDuration(
            itemDuration: invalid, knownDuration: 0, isMultiSegment: false
        ) == 0)
        #expect(VideoPlayerView.resolvedPlaybackDuration(
            itemDuration: invalid, knownDuration: 42, isMultiSegment: false
        ) == 42)
        #expect(VideoPlayerView.resolvedPlaybackDuration(
            itemDuration: 12, knownDuration: invalid, isMultiSegment: true
        ) == 0)
    }

    @Test func subsecondVideoKeepsItsValidDuration() {
        #expect(VideoPlayerView.resolvedPlaybackDuration(
            itemDuration: 0.5, knownDuration: 0, isMultiSegment: false
        ) == 0.5)
    }

    @Test(arguments: ["http://localhost:8080/video.mp4?key=A%2BB", "https://media.example.test/video.mp4?key=A%2BB"])
    func resourceURLRoundtripPreservesProtocolAndQuery(_ raw: String) throws {
        let original = try #require(URL(string: raw))
        let custom = try #require(VideoResourceLoader.customURL(from: original))
        #expect(VideoResourceLoader.originalURL(from: custom) == original)
    }

    @Test func localMediaDoesNotEnterHTTPResourceLoader() {
        #expect(VideoResourceLoader.customURL(from: URL(fileURLWithPath: "/tmp/local-video.mp4")) == nil)
    }

    @Test func expiredSourceCannotBeConsumed() async throws {
        let preloader = VideoURLPreloader()
        preloader.configure(policy: .init(sourceTTL: 0.1, maxCacheCount: 2))
        preloader.configure(sourceFetcher: ImmediateReviewSourceFetcher())
        #expect(preloader.preload(bvid: "BV-review-ttl", cid: 1))
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while preloader.snapshot().successCount == 0, ContinuousClock.now < deadline {
            await Task.yield()
        }
        #expect(preloader.snapshot().successCount == 1)
        try await Task.sleep(for: .milliseconds(150))
        #expect(preloader.consumeSource(for: "BV-review-ttl", cid: 1) == nil)
        #expect(preloader.snapshot().expirationCount == 1)
        #expect(preloader.snapshot().cachedCount == 0)
    }

    @Test func releasingViewCancelsItsPendingDASHPreparation() async throws {
        let builder = WaitingReviewDASHBuilder()
        var view: VideoPlayerView? = VideoPlayerView(frame: .zero, dashCompositionBuilder: builder)
        weak var releasedView = view
        defer { builder.finish() }
        view?.setVideoURLs(
            videoURL: try #require(URL(string: "https://media.example.test/video.m4s")),
            audioURL: try #require(URL(string: "https://media.example.test/audio.m4s"))
        )
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while builder.continuation == nil, ContinuousClock.now < deadline { await Task.yield() }
        #expect(builder.continuation != nil)
        view = nil
        // 挂起的解析任务不能保留整个视图，视图释放才能运行 stop()/cancel 兜底。
        #expect(releasedView == nil)
    }

    @Test(arguments: [false, true])
    func finishedPlaybackRestartsFromBeginning(isMultiSegment: Bool) async throws {
        let url = try makeSilentPlaybackFile()
        let view = VideoPlayerView(frame: .zero)
        var observedTimes: [TimeInterval] = []
        let observation = view.rx_currentTime.subscribe(onNext: { observedTimes.append($0) })
        defer {
            observation.dispose()
            view.stop()
            try? FileManager.default.removeItem(at: url)
        }
        let segments = Array(repeating: VideoSegment(url: url, duration: 2), count: isMultiSegment ? 2 : 1)
        view.setVideoSegments(segments, resumeFromLastPosition: true)
        try await waitForPlayback("本地媒体未能播放到结尾") {
            if case .finished = view.state { return true }
            return false
        }

        observedTimes.removeAll()
        view.play()
        view.pause()
        try await Task.sleep(for: .milliseconds(300))
        let pausedTime = observedTimes.last ?? 0
        try await Task.sleep(for: .milliseconds(650))
        #expect(!view.state.isPlaying)
        #expect(abs((observedTimes.last ?? 0) - pausedTime) < 0.1)
        view.play()
        // 观察真实 AVPlayer 的公开进度，不把同步写入 .playing 当作重播成功。
        try await waitForPlayback("片尾点击播放后未从第一个分段重新前进") {
            view.state.isPlaying && observedTimes.contains { $0 > 0.1 && $0 < 1.0 }
        }
        view.pause()
        try await Task.sleep(for: .milliseconds(200))
        #expect(isPaused(view))
    }

    @Test(arguments: [false, true])
    func seekingAfterFinishKeepsSelectedPosition(isMultiSegment: Bool) async throws {
        let url = try makeSilentPlaybackFile()
        let view = VideoPlayerView(frame: .zero)
        var latestTime: TimeInterval = 0
        let observation = view.rx_currentTime.subscribe(onNext: { latestTime = $0 })
        defer {
            observation.dispose()
            view.stop()
            try? FileManager.default.removeItem(at: url)
        }
        let segmentCount = isMultiSegment ? 2 : 1
        view.setVideoSegments(
            Array(repeating: VideoSegment(url: url, duration: 2), count: segmentCount),
            resumeFromLastPosition: true
        )
        try await waitForPlayback("本地媒体未能播放到结尾") {
            if case .finished = view.state { return true }
            return false
        }

        let target = Double(segmentCount) * 2 * 0.4
        view.seek(to: 0.4)
        // 多段时目标落回第一个分段，准备新 item 期间也必须保持暂停意图。
        try await waitForPlayback("片尾拖动后未停在所选位置") {
            isPaused(view) && abs(latestTime - target) < 0.15
        }
        view.play()
        try await waitForPlayback("片尾拖动后再次播放未从所选位置前进") {
            latestTime > target + 0.1 && latestTime < target + 0.8
        }
        #expect(view.state.isPlaying)
    }

    private func isPaused(_ view: VideoPlayerView) -> Bool {
        if case .paused = view.state { return true }
        return false
    }

    private func waitForPlayback(
        _ failure: String,
        condition: @MainActor () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        guard condition() else { throw PlaybackReviewFailure.timeout(failure) }
    }

    private func makeSilentPlaybackFile() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("aox-replay-\(UUID().uuidString).caf")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        let frameCount: AVAudioFrameCount = 88_200
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount))
        buffer.frameLength = frameCount
        let channels = try #require(buffer.floatChannelData)
        memset(channels[0], 0, Int(frameCount) * MemoryLayout<Float>.size)
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
        return url
    }
}

private enum PlaybackReviewFailure: Error {
    case timeout(String)
}

private struct ImmediateReviewSourceFetcher: PlaybackSourceFetching {
    func fetchPlaybackSource(bvid: String, cid: Int) async throws -> PreloadedPlaybackSource? {
        PreloadedPlaybackSource(videoURL: "https://media.example.test/video.mp4")
    }
}

@MainActor
private final class WaitingReviewDASHBuilder: DASHCompositionBuilding {
    var continuation: CheckedContinuation<DASHCompositionResult, any Error>?

    func build(videoAsset: AVAsset, audioAsset: AVAsset, audioOffset: TimeInterval,
               expectedVideoDuration: TimeInterval?) async throws -> DASHCompositionResult {
        try await withCheckedThrowingContinuation { continuation = $0 }
    }

    func finish() {
        continuation?.resume(throwing: CancellationError())
        continuation = nil
    }
}
