// Xcode 16.4 的 iOS 18.5 SDK 尚未给 AVAssetTrack 补齐 Sendable 标注；本类型完整隔离在
// MainActor，轨道对象也不会跨 actor 传递。用 preconcurrency 兼容旧 SDK 的声明缺口，
// 同时保留异步 loadTracks，避免退回会阻塞主线程的同步 tracks API。
@preconcurrency import AVFoundation
import Foundation

/// DASH 音视频分离源合成失败。
///
/// 这些错误表示播放源契约或媒体容器本身不可用，不能静默退回“只有画面没有声音”；
/// 网络类错误则由 AVFoundation / ResourceLoader 原样抛出，交给播放器现有重试策略分类。
enum DASHCompositionBuilderError: LocalizedError, Sendable, Equatable {
    case missingVideoTrack
    case missingAudioTrack
    case invalidVideoTimeRange
    case invalidAudioTimeRange
    case audioOffsetOutOfRange(offset: TimeInterval, duration: TimeInterval)
    case unableToCreateVideoTrack
    case unableToCreateAudioTrack
    case unableToCreateSnapshot

    var errorDescription: String? {
        switch self {
        case .missingVideoTrack:
            return "DASH 视频源不包含视频轨"
        case .missingAudioTrack:
            return "DASH 音频源不包含音频轨"
        case .invalidVideoTimeRange:
            return "DASH 视频轨时长无效"
        case .invalidAudioTimeRange:
            return "DASH 音频轨时长无效"
        case let .audioOffsetOutOfRange(offset, duration):
            return "DASH 音频偏移超出范围（offset=\(offset), duration=\(duration)）"
        case .unableToCreateVideoTrack:
            return "无法创建 DASH 合成视频轨"
        case .unableToCreateAudioTrack:
            return "无法创建 DASH 合成音频轨"
        case .unableToCreateSnapshot:
            return "无法创建 DASH 合成资产快照"
        }
    }
}

/// DASH 合成结果。视频轨决定播放器时间轴，音频轨不足时只允许尾部静音，绝不裁掉视频内容。
struct DASHCompositionResult {
    let asset: AVComposition
    let videoDuration: TimeInterval
    let audioDuration: TimeInterval
}

/// 便于播放器测试替换合成过程；协议只存在于 AOXPlayer 内部，不把 AVFoundation 细节泄漏给业务模块。
@MainActor
protocol DASHCompositionBuilding {
    func build(
        videoAsset: AVAsset,
        audioAsset: AVAsset,
        audioOffset: TimeInterval,
        expectedVideoDuration: TimeInterval?
    ) async throws -> DASHCompositionResult
}

/// 把 Bilibili DASH 的独立视频轨、音频轨组合成同一 AVComposition，由单个 AVPlayerItem
/// 使用同一时钟播放，天然保持 play / pause / seek / rate / buffer 状态同步。
struct DASHCompositionBuilder: DASHCompositionBuilding {
    @MainActor
    func build(
        videoAsset: AVAsset,
        audioAsset: AVAsset,
        audioOffset: TimeInterval,
        expectedVideoDuration: TimeInterval?
    ) async throws -> DASHCompositionResult {
        try Task.checkCancellation()

        // 远程 fMP4 的轨道解析可能触发网络 range 请求。iOS 16+ 必须异步加载，
        // 避免同步 tracks / timeRange 属性阻塞主线程。
        // AVAsset / AVAssetTrack 不是 Sendable；Swift 6 下不能把同一个实例同时送入多个
        // async-let。顺序 await 仍不会阻塞主线程，同时保证后续 composition mutation 不与加载并发。
        let videoTracks = try await videoAsset.loadTracks(withMediaType: .video)
        try Task.checkCancellation()
        let audioTracks = try await audioAsset.loadTracks(withMediaType: .audio)
        try Task.checkCancellation()

        guard let sourceVideoTrack = videoTracks.first else {
            throw DASHCompositionBuilderError.missingVideoTrack
        }
        guard let sourceAudioTrack = audioTracks.first else {
            throw DASHCompositionBuilderError.missingAudioTrack
        }

        let videoRange = try await sourceVideoTrack.load(.timeRange)
        try Task.checkCancellation()
        let videoTransform = try await sourceVideoTrack.load(.preferredTransform)
        try Task.checkCancellation()
        let audioRange = try await sourceAudioTrack.load(.timeRange)
        try Task.checkCancellation()

        guard Self.isPlayable(videoRange) else {
            throw DASHCompositionBuilderError.invalidVideoTimeRange
        }
        guard Self.isPlayable(audioRange) else {
            throw DASHCompositionBuilderError.invalidAudioTimeRange
        }

        let expectedDuration = expectedVideoDuration.flatMap(Self.validDuration(seconds:))
        let videoDuration = expectedDuration.map { Self.minimum($0, videoRange.duration) }
            ?? videoRange.duration

        // durl 多段 + 单一音频轨虽然不是当前 API 的常规返回，但播放器仍按全局时间轴
        // 取对应音频切片，避免未来出现该组合时每段都把音频从 0 秒重新播放。
        let safeAudioOffset = max(0, audioOffset)
        let offsetTime = CMTime(seconds: safeAudioOffset, preferredTimescale: 600)
        let audioStart = CMTimeAdd(audioRange.start, offsetTime)
        let audioEnd = CMTimeRangeGetEnd(audioRange)
        guard CMTimeCompare(audioStart, audioEnd) < 0 else {
            throw DASHCompositionBuilderError.audioOffsetOutOfRange(
                offset: safeAudioOffset,
                duration: audioRange.duration.seconds
            )
        }

        let availableAudioDuration = CMTimeSubtract(audioEnd, audioStart)
        let audioDuration = Self.minimum(videoDuration, availableAudioDuration)
        guard Self.isPlayable(CMTimeRange(start: audioStart, duration: audioDuration)) else {
            throw DASHCompositionBuilderError.invalidAudioTimeRange
        }

        let mutableComposition = AVMutableComposition()
        guard let compositionVideoTrack = mutableComposition.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw DASHCompositionBuilderError.unableToCreateVideoTrack
        }
        guard let compositionAudioTrack = mutableComposition.addMutableTrack(
            withMediaType: .audio,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw DASHCompositionBuilderError.unableToCreateAudioTrack
        }

        try compositionVideoTrack.insertTimeRange(
            CMTimeRange(start: videoRange.start, duration: videoDuration),
            of: sourceVideoTrack,
            at: .zero
        )
        try compositionAudioTrack.insertTimeRange(
            CMTimeRange(start: audioStart, duration: audioDuration),
            of: sourceAudioTrack,
            at: .zero
        )
        compositionVideoTrack.preferredTransform = videoTransform

        // 播放使用不可变快照，避免 item 已读取 composition 后仍被意外修改。
        guard let snapshot = mutableComposition.copy() as? AVComposition else {
            throw DASHCompositionBuilderError.unableToCreateSnapshot
        }

        return DASHCompositionResult(
            asset: snapshot,
            videoDuration: videoDuration.seconds,
            audioDuration: audioDuration.seconds
        )
    }

    private static func validDuration(seconds: TimeInterval) -> CMTime? {
        guard seconds.isFinite, seconds > 0 else { return nil }
        return CMTime(seconds: seconds, preferredTimescale: 600)
    }

    private static func isPlayable(_ range: CMTimeRange) -> Bool {
        range.isValid
            && range.start.isNumeric
            && range.duration.isNumeric
            && !range.duration.isIndefinite
            && range.duration.seconds.isFinite
            && range.duration.seconds > 0
    }

    private static func minimum(_ lhs: CMTime, _ rhs: CMTime) -> CMTime {
        CMTimeCompare(lhs, rhs) <= 0 ? lhs : rhs
    }
}
