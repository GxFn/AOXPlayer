import Foundation

// MARK: - Preloaded Playback Source

/// 预加载阶段缓存的单次播放源。
///
/// AOXPlayer 只保存播放器需要的最小字段，不依赖业务侧的 Networking 模型。
/// videoURL 必须存在；audioURL 和 knownDuration 用于兼容 DASH 音视频分流和 fMP4 时长回退。
public struct PreloadedPlaybackSource: Sendable {
    /// 单个播放分段（durl 多段视频的一段）
    public struct Segment: Sendable {
        public let url: String
        /// 该段时长（秒），可能缺失
        public let duration: TimeInterval?

        public init(url: String, duration: TimeInterval?) {
            self.url = url
            self.duration = duration
        }
    }

    public let videoURL: String
    public let audioURL: String?
    /// true 表示视频轨本身无声；缓存消费方必须同时拿到有效 audioURL，不能静默降级。
    public let requiresSeparateAudio: Bool
    public let knownDuration: TimeInterval?
    /// 全部播放分段。durl 多段视频 >1；缺省视为单段 videoURL。
    public let segments: [Segment]

    public init(videoURL: String, audioURL: String? = nil, requiresSeparateAudio: Bool = false,
                knownDuration: TimeInterval? = nil,
                segments: [Segment] = []) {
        self.videoURL = videoURL
        self.audioURL = audioURL
        self.requiresSeparateAudio = requiresSeparateAudio
        self.knownDuration = knownDuration
        self.segments = segments.isEmpty ? [Segment(url: videoURL, duration: knownDuration)] : segments
    }
}

/// 播放 URL 获取协议，用于解耦 AOXPlayer 与具体网络层
/// 宿主 App 实现此协议注入到 VideoURLPreloader。
///
/// 这是旧的单 URL 预加载接口，保留用于兼容已有调用方；新接入优先使用 PlaybackSourceFetching。
public protocol PlayURLFetching: Sendable {
    /// 根据 bvid 和 cid 获取视频播放 URL
    func fetchPlayURL(bvid: String, cid: Int) async throws -> String?
}

/// 完整播放源获取协议，用于预加载 video/audio/knownDuration。
///
/// 由 App target 桥接 Networking 的 VideoPlayInfo，避免 AOXPlayer 反向依赖业务网络层。
public protocol PlaybackSourceFetching: Sendable {
    /// 根据 bvid 和 cid 获取完整播放源
    func fetchPlaybackSource(bvid: String, cid: Int) async throws -> PreloadedPlaybackSource?
}
