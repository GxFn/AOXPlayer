import Foundation

/// 播放 URL 获取协议，用于解耦 AOXPlayer 与具体网络层
/// 宿主 App 实现此协议注入到 VideoURLPreloader
public protocol PlayURLFetching: Sendable {
    /// 根据 bvid 和 cid 获取视频播放 URL
    func fetchPlayURL(bvid: String, cid: Int) async throws -> String?
}
