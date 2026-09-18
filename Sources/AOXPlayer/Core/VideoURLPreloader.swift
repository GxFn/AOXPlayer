import Foundation
import OSLog
import AOXFoundationKit

// MARK: - Video URL Preloader

/// 视频播放地址预加载器
/// 提前获取视频播放 URL，减少播放等待时间
public final class VideoURLPreloader: @unchecked Sendable {

    /// 宿主可配置的有界缓存策略。播放直链带签名，TTL 不能无限延长。
    public struct Policy: Sendable, Equatable {
        public var sourceTTL: TimeInterval
        public var maxCacheCount: Int

        public init(sourceTTL: TimeInterval = 30 * 60, maxCacheCount: Int = 12) {
            self.sourceTTL = max(0.1, sourceTTL)
            self.maxCacheCount = max(1, maxCacheCount)
        }
    }

    /// 只读诊断快照，用于测试和性能面板；不暴露播放签名 URL。
    public struct Snapshot: Sendable, Equatable {
        public let cachedCount: Int
        public let loadingCount: Int
        public let hitCount: Int
        public let missCount: Int
        public let successCount: Int
        public let failureCount: Int
        public let cancellationCount: Int
        public let evictionCount: Int
        public let expirationCount: Int
    }

    public static let shared = VideoURLPreloader()

    /// 缓存：videoId + cid → 完整播放源。同一 BV 的不同分 P 共用 bvid/aid，cid 才是
    /// 实际播放页身份；缺少 cid 会导致预取第二个分 P 时被错误去重或命中上一 P。
    private var sourceCache: [String: PreloadedPlaybackSource] = [:]
    /// 插入顺序（LRU 淘汰依据：最早写入的先淘汰；旧实现按字典无序 keys 淘汰，
    /// 可能把刚写入待消费的源删掉）
    private var orderKeys: [String] = []
    /// 写入时刻（systemUptime），配合 TTL 使用
    private var storedAt: [String: TimeInterval] = [:]
    private let cacheQueue = DispatchQueue(label: "com.aoxkit.video.preloader")
    /// 正在预加载的 videoId 集合（防止重复请求）
    private var loadingSet: Set<String> = []
    /// 在途 Task 与逐视频代次。取消后即使底层请求不响应 cancellation，迟到结果也不能写缓存。
    private var loadingTasks: [String: Task<Void, Never>] = [:]
    private var requestGenerations: [String: UInt64] = [:]
    private var nextRequestGeneration: UInt64 = 0
    private var policy = Policy()

    private var hitCount = 0
    private var missCount = 0
    private var successCount = 0
    private var failureCount = 0
    private var cancellationCount = 0
    private var evictionCount = 0
    private var expirationCount = 0

    /// 完整播放源获取实现，由宿主 App 注入（读写统一走 cacheQueue，消除 configure 与预加载 Task 的竞态）
    private var sourceFetcher: PlaybackSourceFetching?
    /// 旧的单 URL 获取实现，保留用于兼容旧接入方
    private var legacyFetcher: PlayURLFetching?

    /// 保留内部实例化入口，测试使用独立缓存，避免与共享预取窗口相互取消。
    init() {}

    // MARK: - Configuration

    /// 注入播放 URL 获取实现
    public func configure(fetcher: PlayURLFetching) {
        cacheQueue.sync { self.legacyFetcher = fetcher }
    }

    /// 注入完整播放源获取实现
    public func configure(sourceFetcher: PlaybackSourceFetching) {
        cacheQueue.sync { self.sourceFetcher = sourceFetcher }
    }

    /// 更新缓存预算。收缩上限会立即按 LRU 淘汰，扩大上限不会主动发起请求。
    public func configure(policy: Policy) {
        cacheQueue.sync {
            self.policy = policy
            self.evictIfNeeded()
        }
        PlayerLogger.preloader.info("预加载策略已更新: ttl=\(policy.sourceTTL)s, maxCache=\(policy.maxCacheCount)")
    }

    // MARK: - Public

    /// 生成预取/缓存的精确身份。调用方维护窗口时必须使用同一身份，不能只保留 bvid/aid。
    public static func cacheIdentity(bvid: String, cid: Int, aid: Int = 0) -> String {
        let videoId = PlaybackProgressManager.videoId(bvid: bvid, aid: aid)
        return "\(videoId)|cid:\(cid)"
    }

    /// 获取已缓存的播放 URL（旧 API）。单 P 视频保持兼容；多 P 歧义时返回最近使用的一项。
    public func cachedURL(for bvid: String, aid: Int = 0) -> String? {
        cachedSource(for: bvid, aid: aid)?.videoURL
    }

    /// 精确获取指定分 P 的播放 URL。
    public func cachedURL(for bvid: String, cid: Int, aid: Int = 0) -> String? {
        cachedSource(for: bvid, cid: cid, aid: aid)?.videoURL
    }

    /// 获取已缓存的完整播放源（旧 API）。新调用方应传 cid，避免多 P 歧义。
    public func cachedSource(for bvid: String, aid: Int = 0) -> PreloadedPlaybackSource? {
        let videoId = PlaybackProgressManager.videoId(bvid: bvid, aid: aid)
        let cacheKey: String? = cacheQueue.sync {
            orderKeys.last(where: { key in
                key == videoId || key.hasPrefix("\(videoId)|cid:")
            })
        }
        guard let cacheKey else {
            cacheQueue.sync { missCount += 1 }
            return nil
        }
        return cachedSource(forCacheKey: cacheKey)
    }

    /// 精确获取指定分 P 的完整播放源（peek 不消费；过期条目就地失效并返回 nil）。
    public func cachedSource(for bvid: String, cid: Int, aid: Int = 0) -> PreloadedPlaybackSource? {
        cachedSource(forCacheKey: Self.cacheIdentity(bvid: bvid, cid: cid, aid: aid))
    }

    private func cachedSource(forCacheKey cacheKey: String) -> PreloadedPlaybackSource? {
        var result: PreloadedPlaybackSource?
        cacheQueue.sync {
            guard let source = sourceCache[cacheKey] else {
                missCount += 1
                return
            }
            if let ts = storedAt[cacheKey], ProcessInfo.processInfo.systemUptime - ts > policy.sourceTTL {
                // 过期：清除，让调用方走实时请求拿新签名直链
                sourceCache[cacheKey] = nil
                storedAt[cacheKey] = nil
                orderKeys.removeAll { $0 == cacheKey }
                expirationCount += 1
                missCount += 1
                PlayerLogger.preloader.info("预加载源已过期，失效: \(cacheKey)")
                return
            }
            // 命中即提升到 LRU 尾部，避免高频使用的视频仍按首次插入顺序被淘汰。
            orderKeys.removeAll { $0 == cacheKey }
            orderKeys.append(cacheKey)
            hitCount += 1
            result = source
        }
        return result
    }

    /// 预加载视频播放 URL（异步，优先使用 bvid+cid）
    @discardableResult
    public func preload(bvid: String, cid: Int, aid: Int = 0) -> Bool {
        let videoId = Self.cacheIdentity(bvid: bvid, cid: cid, aid: aid)

        // 检查是否已缓存或正在加载（过期条目视为不存在：清掉并重新预加载新签名直链）
        let requestGeneration: UInt64? = cacheQueue.sync {
            if let ts = storedAt[videoId], sourceCache[videoId] != nil,
               ProcessInfo.processInfo.systemUptime - ts > policy.sourceTTL {
                sourceCache[videoId] = nil
                storedAt[videoId] = nil
                orderKeys.removeAll { $0 == videoId }
                expirationCount += 1
            }
            if sourceCache[videoId] != nil || loadingSet.contains(videoId) {
                return nil
            }
            loadingSet.insert(videoId)
            nextRequestGeneration &+= 1
            requestGenerations[videoId] = nextRequestGeneration
            return nextRequestGeneration
        }
        guard let requestGeneration else { return false }

        guard !bvid.isEmpty, cid > 0 else {
            finishRequest(videoId: videoId, generation: requestGeneration, outcome: .invalidInput)
            return false
        }

        // 在 cacheQueue 上快照 fetcher（configure 的写入也在 cacheQueue，消除数据竞争）
        let (fetcher, legacy) = cacheQueue.sync { (sourceFetcher, legacyFetcher) }
        guard fetcher != nil || legacy != nil else {
            PlayerLogger.preloader.warning("播放源 fetcher 未注入，跳过预加载: \(videoId)")
            finishRequest(videoId: videoId, generation: requestGeneration, outcome: .failure)
            return false
        }

        let task = Task { @Sendable [weak self] in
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

                guard !Task.isCancelled else {
                    self.finishRequest(videoId: videoId, generation: requestGeneration, outcome: .cancelled)
                    return
                }

                if let source,
                   !source.videoURL.isEmpty,
                   (!source.requiresSeparateAudio || source.audioURL?.isEmpty == false),
                   source.audioURL?.isEmpty != true,
                   source.segments.allSatisfy({ !$0.url.isEmpty }) {
                    let stored = self.store(
                        source,
                        videoId: videoId,
                        generation: requestGeneration
                    )
                    if stored {
                        PlayerLogger.preloader.debug("预加载成功: \(videoId), audio=\(source.audioURL == nil ? "none" : "present"), knownDuration=\(source.knownDuration ?? 0)")
                    } else {
                        PlayerLogger.preloader.debug("预加载结果已过期或取消，忽略写入: \(videoId)")
                    }
                } else {
                    self.finishRequest(videoId: videoId, generation: requestGeneration, outcome: .failure)
                    PlayerLogger.preloader.warning("预加载未得到可用播放源: \(videoId)")
                }
            } catch is CancellationError {
                self.finishRequest(videoId: videoId, generation: requestGeneration, outcome: .cancelled)
                PlayerLogger.preloader.debug("预加载任务已取消: \(videoId)")
            } catch {
                // 部分网络栈会把显式 cancel 包装成自己的 transport error。Task 代次已经取消时，
                // 业务语义仍是窗口收缩而不是请求故障，不能污染 failure 指标或错误日志。
                guard !Task.isCancelled else {
                    self.finishRequest(videoId: videoId, generation: requestGeneration, outcome: .cancelled)
                    PlayerLogger.preloader.debug("预加载 transport 在取消后返回错误，按取消收口: \(videoId)")
                    return
                }
                self.finishRequest(videoId: videoId, generation: requestGeneration, outcome: .failure)
                PlayerLogger.preloader.error("预加载失败: \(videoId) - \(error.localizedDescription)")
            }
        }

        cacheQueue.sync {
            // cancelPreloads 可能发生在 Task 建立与登记之间；代次不匹配时立即取消，不能复活旧请求。
            guard requestGenerations[videoId] == requestGeneration else {
                task.cancel()
                return
            }
            loadingTasks[videoId] = task
        }
        return true
    }

    /// 批量预加载（传入 (bvid, cid, aid) 元组数组）
    public func preloadBatch(_ videos: [(bvid: String, cid: Int, aid: Int)]) {
        for v in videos {
            preload(bvid: v.bvid, cid: v.cid, aid: v.aid)
        }
    }

    /// 取消不在新窗口中的在途请求；已完成缓存继续由 TTL/LRU 管理。
    public func cancelPreloads(except videoIds: Set<String>, reason: String) {
        let cancelled: Int = cacheQueue.sync {
            let victims = loadingSet.subtracting(videoIds)
            for videoId in victims {
                cancelLocked(videoId: videoId)
            }
            return victims.count
        }
        guard cancelled > 0 else { return }
        PlayerLogger.preloader.info("预加载窗口收缩: cancelled=\(cancelled), kept=\(videoIds.count), reason=\(reason)")
    }

    /// 取消所有在途预加载，但保留已完成缓存。
    public func cancelAllPreloads(reason: String) {
        cancelPreloads(except: [], reason: reason)
    }

    /// 按 LRU 收缩已完成缓存，用于内存警告降级。
    public func trimCache(to count: Int) {
        let targetCount = max(0, count)
        let removed: Int = cacheQueue.sync {
            let overflow = max(0, sourceCache.count - targetCount)
            removeOldestLocked(count: overflow)
            return overflow
        }
        if removed > 0 {
            PlayerLogger.preloader.info("预加载缓存已收缩: removed=\(removed), target=\(targetCount)")
        }
    }

    public func snapshot() -> Snapshot {
        cacheQueue.sync {
            Snapshot(
                cachedCount: sourceCache.count,
                loadingCount: loadingSet.count,
                hitCount: hitCount,
                missCount: missCount,
                successCount: successCount,
                failureCount: failureCount,
                cancellationCount: cancellationCount,
                evictionCount: evictionCount,
                expirationCount: expirationCount
            )
        }
    }

    /// 清零累计诊断计数，不改变缓存、在途任务或策略。
    /// 性能测试和会话级指标可以用它建立独立基线。
    public func resetDiagnostics() {
        cacheQueue.sync {
            hitCount = 0
            missCount = 0
            successCount = 0
            failureCount = 0
            cancellationCount = 0
            evictionCount = 0
            expirationCount = 0
        }
    }

    /// 从缓存中移除并返回 URL（取出后删除，节省内存）
    public func consumeURL(for bvid: String, aid: Int = 0) -> String? {
        consumeSource(for: bvid, aid: aid)?.videoURL
    }

    public func consumeURL(for bvid: String, cid: Int, aid: Int = 0) -> String? {
        consumeSource(for: bvid, cid: cid, aid: aid)?.videoURL
    }

    /// 从缓存中移除并返回完整播放源（取出后删除，节省内存）
    public func consumeSource(for bvid: String, aid: Int = 0) -> PreloadedPlaybackSource? {
        let videoId = PlaybackProgressManager.videoId(bvid: bvid, aid: aid)
        let cacheKey: String? = cacheQueue.sync {
            orderKeys.last(where: { key in
                key == videoId || key.hasPrefix("\(videoId)|cid:")
            })
        }
        guard let cacheKey else { return nil }
        return consumeSource(forCacheKey: cacheKey)
    }

    public func consumeSource(for bvid: String, cid: Int, aid: Int = 0) -> PreloadedPlaybackSource? {
        consumeSource(forCacheKey: Self.cacheIdentity(bvid: bvid, cid: cid, aid: aid))
    }

    private func consumeSource(forCacheKey cacheKey: String) -> PreloadedPlaybackSource? {
        var result: PreloadedPlaybackSource?
        cacheQueue.sync {
            // consume 与 peek 必须遵守同一个签名 URL TTL；取出并删除也不能把过期源交给播放器。
            if let timestamp = storedAt[cacheKey],
               ProcessInfo.processInfo.systemUptime - timestamp > policy.sourceTTL {
                sourceCache[cacheKey] = nil
                storedAt[cacheKey] = nil
                orderKeys.removeAll { $0 == cacheKey }
                expirationCount += 1
                missCount += 1
                PlayerLogger.preloader.info("消费预加载源时发现过期，已失效并交回实时请求: \(cacheKey)")
                return
            }
            result = sourceCache.removeValue(forKey: cacheKey)
            storedAt[cacheKey] = nil
            orderKeys.removeAll { $0 == cacheKey }
        }
        return result
    }

    /// 清除所有缓存
    public func clearAll() {
        cacheQueue.sync {
            for task in loadingTasks.values {
                task.cancel()
            }
            cancellationCount += loadingTasks.count
            sourceCache.removeAll()
            storedAt.removeAll()
            orderKeys.removeAll()
            loadingSet.removeAll()
            loadingTasks.removeAll()
            requestGenerations.removeAll()
        }
    }

    // MARK: - Private

    private enum RequestOutcome {
        case invalidInput
        case failure
        case cancelled
    }

    /// 只有当前代次能写入缓存；取消后迟到完成会在此被拒绝。
    private func store(
        _ source: PreloadedPlaybackSource,
        videoId: String,
        generation: UInt64
    ) -> Bool {
        cacheQueue.sync {
            guard requestGenerations[videoId] == generation else { return false }
            sourceCache[videoId] = source
            storedAt[videoId] = ProcessInfo.processInfo.systemUptime
            orderKeys.removeAll { $0 == videoId }
            orderKeys.append(videoId)
            loadingSet.remove(videoId)
            loadingTasks.removeValue(forKey: videoId)
            requestGenerations.removeValue(forKey: videoId)
            successCount += 1
            evictIfNeeded()
            return true
        }
    }

    private func finishRequest(videoId: String, generation: UInt64, outcome: RequestOutcome) {
        cacheQueue.sync {
            guard requestGenerations[videoId] == generation else { return }
            loadingSet.remove(videoId)
            loadingTasks.removeValue(forKey: videoId)
            requestGenerations.removeValue(forKey: videoId)
            switch outcome {
            case .invalidInput, .failure:
                failureCount += 1
            case .cancelled:
                cancellationCount += 1
            }
        }
    }

    private func cancelLocked(videoId: String) {
        guard loadingSet.remove(videoId) != nil else { return }
        requestGenerations.removeValue(forKey: videoId)
        loadingTasks.removeValue(forKey: videoId)?.cancel()
        cancellationCount += 1
    }

    /// 超出最大条数时按 LRU 淘汰最旧的（cacheQueue 内调用）
    private func evictIfNeeded() {
        let overflow = max(0, sourceCache.count - policy.maxCacheCount)
        removeOldestLocked(count: overflow)
    }

    private func removeOldestLocked(count: Int) {
        guard count > 0 else { return }
        let victims = Array(orderKeys.prefix(count))
        for key in victims {
            sourceCache.removeValue(forKey: key)
            storedAt.removeValue(forKey: key)
        }
        orderKeys.removeFirst(min(count, orderKeys.count))
        evictionCount += victims.count
    }
}
