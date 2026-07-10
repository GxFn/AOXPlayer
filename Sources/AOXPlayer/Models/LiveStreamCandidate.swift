import Foundation

/// AOXPlayer 可直接消费的直播线路描述。
///
/// 该模型刻意不引用 App 的 Networking 类型：业务层负责把接口模型映射为播放器输入，
/// AOXPlayer 只处理 URL、线路诊断信息和播放生命周期。
public struct LiveStreamCandidate: Sendable, Equatable {
    public let url: URL
    public let protocolName: String
    public let formatName: String
    public let codecName: String
    public let quality: Int?
    public let mirrorIndex: Int

    public init(
        url: URL,
        protocolName: String,
        formatName: String,
        codecName: String,
        quality: Int?,
        mirrorIndex: Int
    ) {
        self.url = url
        self.protocolName = protocolName
        self.formatName = formatName
        self.codecName = codecName
        self.quality = quality
        self.mirrorIndex = mirrorIndex
    }

    public var host: String { url.host ?? "unknown" }
}
