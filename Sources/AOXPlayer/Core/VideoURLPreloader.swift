import Foundation
import OSLog
import AOXFoundationKit

// MARK: - Video URL Preloader

/// 视频播放地址预加载器
/// 提前获取视频播放 URL，减少播放等待时间
/// 对应 BiliDemo 中视频列表预加载播放地址的逻辑
public final class VideoURLPreloader: @unchecked Sendable {

    public static let shared = VideoURLPreloader()

    /// 缓存：videoId → playURL
    private var urlCache: [String: String] = [:]
    private let cacheQueue = DispatchQueue(label: "com.bilidili.video.preloader")
    /// 正在预加载的 videoId 集合（防止重复请求）
    private var loadingSet: Set<String> = []
    /// 最大缓存条数
    private let maxCacheCount = 50

    /// 播放 URL 获取实现，由宿主 App 注入
    private var fetcher: PlayURLFetching?

    private init() {}

    // MARK: - Configuration

    /// 注入播放 URL 获取实现
    public func configure(fetcher: PlayURLFetching) {
        self.fetcher = fetcher
    }

    // MARK: - Public

    /// 获取已缓存的播放 URL
    public func cachedURL(for bvid: String, aid: Int = 0) -> String? {
        let videoId = PlaybackProgressManager.videoId(bvid: bvid, aid: aid)
        var result: String?
        cacheQueue.sync { result = urlCache[videoId] }
        return result
    }

    /// 预加载视频播放 URL（异步，优先使用 bvid+cid）
    public func preload(bvid: String, cid: Int, aid: Int = 0) {
        let videoId = PlaybackProgressManager.videoId(bvid: bvid, aid: aid)

        // 检查是否已缓存或正在加载
        var shouldLoad = false
        cacheQueue.sync {
            if urlCache[videoId] != nil || loadingSet.contains(videoId) {
                shouldLoad = false
            } else {
                loadingSet.insert(videoId)
                shouldLoad = true
            }
        }
        guard shouldLoad else { return }

        guard !bvid.isEmpty, cid > 0 else {
            cacheQueue.async { [weak self] in self?.loadingSet.remove(videoId) }
            return
        }

        guard let fetcher else {
            PlayerLogger.preloader.warning("PlayURLFetching 未注入，跳过预加载")
            cacheQueue.async { [weak self] in self?.loadingSet.remove(videoId) }
            return
        }

        Task { @Sendable [weak self] in
            guard let self else { return }
            do {
                if let url = try await fetcher.fetchPlayURL(bvid: bvid, cid: cid), !url.isEmpty {
                    self.cacheQueue.async {
                        self.urlCache[videoId] = url
                        self.loadingSet.remove(videoId)
                        self.evictIfNeeded()
                    }
                    PlayerLogger.preloader.debug("预加载成功: \(videoId)")
                } else {
                    self.cacheQueue.async { self.loadingSet.remove(videoId) }
                }
            } catch {
                self.cacheQueue.async { self.loadingSet.remove(videoId) }
                PlayerLogger.preloader.error("预加载失败: \(videoId) - \(error.localizedDescription)")
            }
        }
    }

    /// 批量预加载（传入 (bvid, cid, aid) 元组数组）
    public func preloadBatch(_ videos: [(bvid: String, cid: Int, aid: Int)]) {
        for v in videos {
            preload(bvid: v.bvid, cid: v.cid, aid: v.aid)
        }
    }

    /// 从缓存中移除并返回 URL（取出后删除，节省内存）
    public func consumeURL(for bvid: String, aid: Int = 0) -> String? {
        let videoId = PlaybackProgressManager.videoId(bvid: bvid, aid: aid)
        var result: String?
        cacheQueue.sync {
            result = urlCache.removeValue(forKey: videoId)
        }
        return result
    }

    /// 清除所有缓存
    public func clearAll() {
        cacheQueue.async { [weak self] in
            self?.urlCache.removeAll()
            self?.loadingSet.removeAll()
        }
    }

    // MARK: - Private

    /// 超出最大条数时淘汰最早的
    private func evictIfNeeded() {
        guard urlCache.count > maxCacheCount else { return }
        // 简单策略：移除一半
        let keysToRemove = Array(urlCache.keys.prefix(urlCache.count - maxCacheCount))
        for key in keysToRemove {
            urlCache.removeValue(forKey: key)
        }
    }
}
