import Foundation
import OSLog
import AOXFoundationKit

// MARK: - Video URL Preloader

/// 视频播放地址预加载器
/// 提前获取视频播放 URL，减少播放等待时间
public final class VideoURLPreloader: @unchecked Sendable {

    public static let shared = VideoURLPreloader()

    /// 缓存：videoId → 完整播放源
    private var sourceCache: [String: PreloadedPlaybackSource] = [:]
    /// 插入顺序（LRU 淘汰依据：最早写入的先淘汰；旧实现按字典无序 keys 淘汰，
    /// 可能把刚写入待消费的源删掉）
    private var orderKeys: [String] = []
    /// 写入时刻（systemUptime），配合 TTL 使用
    private var storedAt: [String: TimeInterval] = [:]
    /// 预加载源存活时长：B 站直链带时效签名（约 2h），读取改为 peek（不消费）后，
    /// 若无 TTL，过期直链会在长会话内永久黏住该视频，播放失败也无法自愈。
    private let sourceTTL: TimeInterval = 30 * 60
    private let cacheQueue = DispatchQueue(label: "com.aoxkit.video.preloader")
    /// 正在预加载的 videoId 集合（防止重复请求）
    private var loadingSet: Set<String> = []
    /// 最大缓存条数
    private let maxCacheCount = 50

    /// 完整播放源获取实现，由宿主 App 注入（读写统一走 cacheQueue，消除 configure 与预加载 Task 的竞态）
    private var sourceFetcher: PlaybackSourceFetching?
    /// 旧的单 URL 获取实现，保留用于兼容旧接入方
    private var legacyFetcher: PlayURLFetching?

    private init() {}

    // MARK: - Configuration

    /// 注入播放 URL 获取实现
    public func configure(fetcher: PlayURLFetching) {
        cacheQueue.sync { self.legacyFetcher = fetcher }
    }

    /// 注入完整播放源获取实现
    public func configure(sourceFetcher: PlaybackSourceFetching) {
        cacheQueue.sync { self.sourceFetcher = sourceFetcher }
    }

    // MARK: - Public

    /// 获取已缓存的播放 URL
    public func cachedURL(for bvid: String, aid: Int = 0) -> String? {
        cachedSource(for: bvid, aid: aid)?.videoURL
    }

    /// 获取已缓存的完整播放源（peek 不消费；过期条目就地失效并返回 nil，触发实时请求）
    public func cachedSource(for bvid: String, aid: Int = 0) -> PreloadedPlaybackSource? {
        let videoId = PlaybackProgressManager.videoId(bvid: bvid, aid: aid)
        var result: PreloadedPlaybackSource?
        cacheQueue.sync {
            guard let source = sourceCache[videoId] else { return }
            if let ts = storedAt[videoId], ProcessInfo.processInfo.systemUptime - ts > sourceTTL {
                // 过期：清除，让调用方走实时请求拿新签名直链
                sourceCache[videoId] = nil
                storedAt[videoId] = nil
                orderKeys.removeAll { $0 == videoId }
                PlayerLogger.preloader.info("预加载源已过期，失效: \(videoId)")
                return
            }
            result = source
        }
        return result
    }

    /// 预加载视频播放 URL（异步，优先使用 bvid+cid）
    public func preload(bvid: String, cid: Int, aid: Int = 0) {
        let videoId = PlaybackProgressManager.videoId(bvid: bvid, aid: aid)

        // 检查是否已缓存或正在加载（过期条目视为不存在：清掉并重新预加载新签名直链）
        var shouldLoad = false
        cacheQueue.sync {
            if let ts = storedAt[videoId], sourceCache[videoId] != nil,
               ProcessInfo.processInfo.systemUptime - ts > sourceTTL {
                sourceCache[videoId] = nil
                storedAt[videoId] = nil
                orderKeys.removeAll { $0 == videoId }
            }
            if sourceCache[videoId] != nil || loadingSet.contains(videoId) {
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

        // 在 cacheQueue 上快照 fetcher（configure 的写入也在 cacheQueue，消除数据竞争）
        let (fetcher, legacy) = cacheQueue.sync { (sourceFetcher, legacyFetcher) }
        guard fetcher != nil || legacy != nil else {
            PlayerLogger.preloader.warning("播放源 fetcher 未注入，跳过预加载: \(videoId)")
            cacheQueue.async { [weak self] in self?.loadingSet.remove(videoId) }
            return
        }

        Task { @Sendable [weak self] in
            guard let self else { return }
            do {
                let source: PreloadedPlaybackSource?
                if let fetcher {
                    source = try await fetcher.fetchPlaybackSource(bvid: bvid, cid: cid)
                } else if let legacy,
                          let url = try await legacy.fetchPlayURL(bvid: bvid, cid: cid),
                          !url.isEmpty {
                    // 兼容旧的单 URL 预加载；不携带 audioURL/knownDuration。
                    source = PreloadedPlaybackSource(videoURL: url)
                } else {
                    source = nil
                }

                if let source, !source.videoURL.isEmpty {
                    self.cacheQueue.async {
                        self.sourceCache[videoId] = source
                        self.storedAt[videoId] = ProcessInfo.processInfo.systemUptime
                        self.orderKeys.removeAll { $0 == videoId }
                        self.orderKeys.append(videoId)
                        self.loadingSet.remove(videoId)
                        self.evictIfNeeded()
                    }
                    PlayerLogger.preloader.debug("预加载成功: \(videoId), audio=\(source.audioURL == nil ? "none" : "present"), knownDuration=\(source.knownDuration ?? 0)")
                } else {
                    self.cacheQueue.async { self.loadingSet.remove(videoId) }
                    PlayerLogger.preloader.warning("预加载未得到可用播放源: \(videoId)")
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
        consumeSource(for: bvid, aid: aid)?.videoURL
    }

    /// 从缓存中移除并返回完整播放源（取出后删除，节省内存）
    public func consumeSource(for bvid: String, aid: Int = 0) -> PreloadedPlaybackSource? {
        let videoId = PlaybackProgressManager.videoId(bvid: bvid, aid: aid)
        var result: PreloadedPlaybackSource?
        cacheQueue.sync {
            result = sourceCache.removeValue(forKey: videoId)
            storedAt[videoId] = nil
            orderKeys.removeAll { $0 == videoId }
        }
        return result
    }

    /// 清除所有缓存
    public func clearAll() {
        cacheQueue.async { [weak self] in
            self?.sourceCache.removeAll()
            self?.storedAt.removeAll()
            self?.orderKeys.removeAll()
            self?.loadingSet.removeAll()
        }
    }

    // MARK: - Private

    /// 超出最大条数时按插入顺序淘汰最旧的（cacheQueue 内调用）
    private func evictIfNeeded() {
        guard sourceCache.count > maxCacheCount else { return }
        let overflow = sourceCache.count - maxCacheCount
        let victims = orderKeys.prefix(overflow)
        for key in victims {
            sourceCache.removeValue(forKey: key)
            storedAt.removeValue(forKey: key)
        }
        orderKeys.removeFirst(min(overflow, orderKeys.count))
    }
}
