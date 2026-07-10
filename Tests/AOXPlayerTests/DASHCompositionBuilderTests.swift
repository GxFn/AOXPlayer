import AVFoundation
import CoreVideo
import XCTest
@testable import AOXPlayer

@MainActor
final class DASHCompositionBuilderTests: XCTestCase {
    func testBuildCombinesRealVideoAndAudioTracksOnOneTimeline() async throws {
        let videoURL = try await makeVideoFile(duration: 1.0)
        let audioURL = try makeAudioFile(duration: 1.0)
        defer {
            try? FileManager.default.removeItem(at: videoURL)
            try? FileManager.default.removeItem(at: audioURL)
        }

        let result = try await DASHCompositionBuilder().build(
            videoAsset: AVURLAsset(url: videoURL),
            audioAsset: AVURLAsset(url: audioURL),
            audioOffset: 0,
            expectedVideoDuration: 1.0
        )

        // 测试与 builder 同在 MainActor；这里同步读取已经完成构造的本地 composition，
        // 不触发远程媒体加载，也避免把 AVComposition（非 Sendable）送出 actor。
        XCTAssertEqual(result.asset.tracks(withMediaType: .video).count, 1)
        XCTAssertEqual(result.asset.tracks(withMediaType: .audio).count, 1)
        XCTAssertGreaterThan(result.videoDuration, 0.8)
        XCTAssertEqual(result.audioDuration, result.videoDuration, accuracy: 0.05)
    }

    func testMissingAudioTrackFailsInsteadOfReturningSilentVideo() async throws {
        let videoURL = try await makeVideoFile(duration: 0.5)
        defer { try? FileManager.default.removeItem(at: videoURL) }

        do {
            _ = try await DASHCompositionBuilder().build(
                videoAsset: AVURLAsset(url: videoURL),
                audioAsset: AVMutableComposition(),
                audioOffset: 0,
                expectedVideoDuration: 0.5
            )
            XCTFail("音频轨缺失时不得静默返回只有视频的 composition")
        } catch let error as DASHCompositionBuilderError {
            XCTAssertEqual(error, .missingAudioTrack)
        }
    }

    func testAudioOffsetPastTrackEndIsRejected() async throws {
        let videoURL = try await makeVideoFile(duration: 0.5)
        let audioURL = try makeAudioFile(duration: 0.5)
        defer {
            try? FileManager.default.removeItem(at: videoURL)
            try? FileManager.default.removeItem(at: audioURL)
        }

        do {
            _ = try await DASHCompositionBuilder().build(
                videoAsset: AVURLAsset(url: videoURL),
                audioAsset: AVURLAsset(url: audioURL),
                audioOffset: 2,
                expectedVideoDuration: 0.5
            )
            XCTFail("跨段音频偏移超出音轨时应显式失败")
        } catch let error as DASHCompositionBuilderError {
            guard case .audioOffsetOutOfRange = error else {
                return XCTFail("收到非预期错误: \(error)")
            }
        }
    }

    func testShortAudioKeepsFullVideoTimelineAndOnlyLeavesTailSilent() async throws {
        let videoURL = try await makeVideoFile(duration: 1.0)
        let audioURL = try makeAudioFile(duration: 0.45)
        defer {
            try? FileManager.default.removeItem(at: videoURL)
            try? FileManager.default.removeItem(at: audioURL)
        }

        let result = try await DASHCompositionBuilder().build(
            videoAsset: AVURLAsset(url: videoURL),
            audioAsset: AVURLAsset(url: audioURL),
            audioOffset: 0,
            expectedVideoDuration: 1.0
        )

        XCTAssertGreaterThan(result.videoDuration, 0.8)
        XCTAssertGreaterThan(result.audioDuration, 0.35)
        XCTAssertLessThan(result.audioDuration, result.videoDuration)
    }

    func testNoAudioURLKeepsDirectPlaybackPath() async {
        let builder = ScriptedDASHBuilder()
        let view = VideoPlayerView(frame: .zero, dashCompositionBuilder: builder)

        view.setVideoURLs(
            videoURL: URL(fileURLWithPath: "/tmp/aoxplayer-missing-video.mp4"),
            audioURL: nil,
            resumeFromLastPosition: false
        )
        await Task.yield()

        XCTAssertEqual(builder.invocationCount, 0)
        view.stop()
    }

    func testAudioPreparationFailureIsVisibleAndDoesNotFallbackToSilentVideo() async {
        let builder = ScriptedDASHBuilder(
            scripts: ["audio-failure.test": .failure(message: "测试音轨加载失败", delay: .zero)]
        )
        let view = VideoPlayerView(frame: .zero, dashCompositionBuilder: builder)

        view.setVideoURLs(
            videoURL: URL(string: "https://audio-failure.test/video.m4s")!,
            audioURL: URL(string: "https://audio-failure.test/audio.m4s")!,
            resumeFromLastPosition: false
        )

        await waitUntil { self.failureMessage(of: view) == "测试音轨加载失败" }
        XCTAssertEqual(builder.invocationCount, 1)
        XCTAssertEqual(failureMessage(of: view), "测试音轨加载失败")
        view.stop()
    }

    func testRapidSourceSwitchRejectsLateFailureFromPreviousDASHBuild() async {
        let builder = ScriptedDASHBuilder(
            scripts: [
                "first.test": .failure(message: "旧播放源失败", delay: .milliseconds(180)),
                "second.test": .failure(message: "当前播放源失败", delay: .milliseconds(20)),
            ]
        )
        let view = VideoPlayerView(frame: .zero, dashCompositionBuilder: builder)

        view.setVideoURLs(
            videoURL: URL(string: "https://first.test/video.m4s")!,
            audioURL: URL(string: "https://first.test/audio.m4s")!,
            resumeFromLastPosition: false
        )
        await waitUntil { builder.invocationCount == 1 }

        view.setVideoURLs(
            videoURL: URL(string: "https://second.test/video.m4s")!,
            audioURL: URL(string: "https://second.test/audio.m4s")!,
            resumeFromLastPosition: false
        )
        await waitUntil { self.failureMessage(of: view) == "当前播放源失败" }

        // 第一条脚本故意忽略 Task 取消并迟到，generation 门必须拒绝它覆盖当前状态。
        try? await Task.sleep(for: .milliseconds(230))
        XCTAssertEqual(failureMessage(of: view), "当前播放源失败")
        XCTAssertEqual(builder.invocationCount, 2)
        view.stop()
    }

    func testStopCancelsPreparationAndRejectsLateFailure() async {
        let builder = ScriptedDASHBuilder(
            scripts: ["cancel.test": .failure(message: "停止后不应出现", delay: .milliseconds(120))]
        )
        let view = VideoPlayerView(frame: .zero, dashCompositionBuilder: builder)

        view.setVideoURLs(
            videoURL: URL(string: "https://cancel.test/video.m4s")!,
            audioURL: URL(string: "https://cancel.test/audio.m4s")!,
            resumeFromLastPosition: false
        )
        await waitUntil { builder.invocationCount == 1 }
        view.stop()

        try? await Task.sleep(for: .milliseconds(170))
        guard case .idle = view.state else {
            return XCTFail("stop 后迟到的 DASH 结果不应改变 idle 状态: \(view.state)")
        }
    }

    private func failureMessage(of view: VideoPlayerView) -> String? {
        guard case let .failed(message) = view.state else { return nil }
        return message
    }

    private func waitUntil(
        timeout: Duration = .seconds(2),
        condition: @escaping @MainActor () -> Bool
    ) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !condition(), clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), "等待 DASH 播放器状态超时")
    }

    private func makeVideoFile(duration: TimeInterval) async throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("aox-dash-video-\(UUID().uuidString)")
            .appendingPathExtension("mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: 64,
                AVVideoHeightKey: 64,
            ]
        )
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
                kCVPixelBufferWidthKey as String: 64,
                kCVPixelBufferHeightKey as String: 64,
            ]
        )
        guard writer.canAdd(input) else { throw TestMediaError.cannotAddVideoInput }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? TestMediaError.cannotStartWriter }
        writer.startSession(atSourceTime: .zero)

        guard let pool = adaptor.pixelBufferPool else { throw TestMediaError.missingPixelBufferPool }
        var pixelBuffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBuffer) == kCVReturnSuccess,
              let pixelBuffer else {
            throw TestMediaError.cannotCreatePixelBuffer
        }
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        if let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) {
            memset(baseAddress, 0, CVPixelBufferGetDataSize(pixelBuffer))
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

        try await waitUntilReady(input)
        guard adaptor.append(pixelBuffer, withPresentationTime: .zero) else {
            throw writer.error ?? TestMediaError.cannotAppendVideoFrame
        }
        try await waitUntilReady(input)
        let finalFrameTime = CMTime(seconds: max(0.1, duration), preferredTimescale: 600)
        guard adaptor.append(pixelBuffer, withPresentationTime: finalFrameTime) else {
            throw writer.error ?? TestMediaError.cannotAppendVideoFrame
        }

        writer.endSession(atSourceTime: CMTime(seconds: duration + 0.05, preferredTimescale: 600))
        input.markAsFinished()
        await withCheckedContinuation { continuation in
            writer.finishWriting { continuation.resume() }
        }
        guard writer.status == .completed else {
            throw writer.error ?? TestMediaError.writerDidNotComplete
        }
        return url
    }

    private func waitUntilReady(_ input: AVAssetWriterInput) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while !input.isReadyForMoreMediaData, clock.now < deadline {
            await Task.yield()
        }
        guard input.isReadyForMoreMediaData else {
            throw TestMediaError.videoInputReadinessTimedOut
        }
    }

    private func makeAudioFile(duration: TimeInterval) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("aox-dash-audio-\(UUID().uuidString)")
            .appendingPathExtension("caf")
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1) else {
            throw TestMediaError.cannotCreateAudioFormat
        }

        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            let frameCount = AVAudioFrameCount(max(1, duration * format.sampleRate))
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
                throw TestMediaError.cannotCreateAudioBuffer
            }
            buffer.frameLength = frameCount
            if let channels = buffer.floatChannelData {
                memset(channels[0], 0, Int(frameCount) * MemoryLayout<Float>.size)
            }
            try file.write(from: buffer)
        }
        return url
    }
}

@MainActor
private final class ScriptedDASHBuilder: DASHCompositionBuilding {
    enum Script {
        case failure(message: String, delay: Duration)
    }

    private let scripts: [String: Script]
    private(set) var invocationCount = 0

    init(scripts: [String: Script] = [:]) {
        self.scripts = scripts
    }

    func build(
        videoAsset: AVAsset,
        audioAsset: AVAsset,
        audioOffset: TimeInterval,
        expectedVideoDuration: TimeInterval?
    ) async throws -> DASHCompositionResult {
        invocationCount += 1
        let host = (videoAsset as? AVURLAsset)?.url.host ?? "unknown"
        guard let script = scripts[host] else {
            throw NSError(
                domain: "DASHCompositionBuilderTests",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "未配置测试脚本"]
            )
        }

        switch script {
        case let .failure(message, delay):
            // detached 子任务故意不继承播放器 Task 的取消，用于模拟 AVFoundation/网络层
            // 在切源或 stop 后仍迟到的回调，验证 generation 门而非“碰巧能取消”。
            await Task.detached {
                try? await Task.sleep(for: delay)
            }.value
            throw NSError(
                domain: "DASHCompositionBuilderTests",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: message]
            )
        }
    }
}

private enum TestMediaError: Error {
    case cannotAddVideoInput
    case cannotStartWriter
    case missingPixelBufferPool
    case cannotCreatePixelBuffer
    case cannotAppendVideoFrame
    case videoInputReadinessTimedOut
    case writerDidNotComplete
    case cannotCreateAudioFormat
    case cannotCreateAudioBuffer
}
