import Foundation
import OSLog
import AOXFoundationKit

// MARK: - Playback Progress Manager

/// 视频播放进度管理器，保存和恢复视频播放位置
///
/// 使用 concurrent DispatchQueue + barrier 实现读写分离:
/// - 读操作 `queue.sync {}` 可并发
/// - 写操作 `queue.sync(flags: .barrier) {}` 独占
/// - 持久化 `queue.async(flags: .barrier) {}` 异步独占
public final class PlaybackProgressManager: @unchecked Sendable {

    public static let shared = PlaybackProgressManager()

    private let progressKey = "AOXVideoPlaybackProgress"
    private let currentTimeKey = "AOXVideoPlaybackCurrentTime"
    private let durationKey = "AOXVideoPlaybackDuration"
    private let updatedAtKey = "AOXVideoPlaybackUpdatedAt"

    /// 条目上限：超过后按最后更新时间淘汰最旧的一批（防止 UserDefaults 字典无限增长）
    private let maxEntries = 300
    private let evictBatch = 60

    private let queue = DispatchQueue(label: "com.aoxkit.playback-progress", attributes: .concurrent)

    private var progressCache: [String: Double] = [:]
    private var currentTimeCache: [String: Double] = [:]
    private var durationCache: [String: Double] = [:]
    /// videoId → 最后更新的 Unix 时间戳（LRU 淘汰依据）
    private var updatedAtCache: [String: Double] = [:]

    private init() {
        loadFromDefaults()
    }

    // MARK: - Public

    /// 保存视频播放进度
    /// - Parameters:
    ///   - videoId: 视频标识（bvid 或 aid_xxx）
    ///   - progress: 播放进度 0.0~1.0
    ///   - currentTime: 当前播放秒数
    ///   - duration: 视频总时长（秒）
    public func saveProgress(videoId: String, progress: Double, currentTime: TimeInterval, duration: TimeInterval) {
        guard !videoId.isEmpty else { return }

        // 只保存有效进度
        // progress > 0 && < 0.99 && currentTime > 5s && duration > 0
        guard progress.isFinite, currentTime.isFinite, duration.isFinite else {
            PlayerLogger.player.warning("播放进度包含非有限数值，拒绝覆盖已保存进度")
            return
        }
        guard progress > 0, progress < 0.99, currentTime > 5.0, duration > 0 else { return }

        PlayerLogger.player.debug("save \(videoId): time=\(currentTime, format: .fixed(precision: 1))s, progress=\(progress, format: .fixed(precision: 2))")

        queue.async(flags: .barrier) { [weak self] in
            guard let self else { return }
            self.progressCache[videoId] = progress
            self.currentTimeCache[videoId] = currentTime
            self.durationCache[videoId] = duration
            self.updatedAtCache[videoId] = Date().timeIntervalSince1970
            self.evictIfNeeded(protecting: videoId)
            self.persistToDefaults()
        }
    }

    /// 在 barrier 块内调用：条目超上限时淘汰一批。
    /// 顺序：先淘汰无时间戳的历史遗留条目（升级前写入、最不可信），再按最后更新时间从旧到新；
    /// 永不淘汰本次刚保存的条目——否则存量老数据 ≥ 上限时，刚存的进度会被立即删掉，续播永久失效。
    private func evictIfNeeded(protecting protectedId: String) {
        guard progressCache.count > maxEntries else { return }

        let legacy = progressCache.keys.filter { updatedAtCache[$0] == nil && $0 != protectedId }
        let timestamped = updatedAtCache
            .filter { $0.key != protectedId }
            .sorted { $0.value < $1.value }
            .map(\.key)

        let needed = (progressCache.count - maxEntries) + evictBatch
        let victims = (legacy + timestamped).prefix(needed)
        for key in victims {
            progressCache.removeValue(forKey: key)
            currentTimeCache.removeValue(forKey: key)
            durationCache.removeValue(forKey: key)
            updatedAtCache.removeValue(forKey: key)
        }
    }

    /// 获取视频播放进度 (0.0~1.0)，无则返回 0
    public func progress(for videoId: String) -> Double {
        guard !videoId.isEmpty else { return 0 }
        return queue.sync { progressCache[videoId] ?? 0 }
    }

    /// 获取视频播放时间（秒），无则返回 0
    public func currentTime(for videoId: String) -> TimeInterval {
        guard !videoId.isEmpty else { return 0 }
        return queue.sync { currentTimeCache[videoId] ?? 0 }
    }

    /// 获取视频总时长（秒），无则返回 0
    public func duration(for videoId: String) -> TimeInterval {
        guard !videoId.isEmpty else { return 0 }
        return queue.sync { durationCache[videoId] ?? 0 }
    }

    /// 清除某个视频的播放进度
    public func clearProgress(for videoId: String) {
        guard !videoId.isEmpty else { return }
        queue.async(flags: .barrier) { [weak self] in
            guard let self else { return }
            self.progressCache.removeValue(forKey: videoId)
            self.currentTimeCache.removeValue(forKey: videoId)
            self.durationCache.removeValue(forKey: videoId)
            self.updatedAtCache.removeValue(forKey: videoId)
            self.persistToDefaults()
        }
    }

    /// 清除所有播放进度
    public func clearAll() {
        queue.async(flags: .barrier) { [weak self] in
            guard let self else { return }
            self.progressCache.removeAll()
            self.currentTimeCache.removeAll()
            self.durationCache.removeAll()
            self.updatedAtCache.removeAll()
            self.persistToDefaults()
        }
    }

    /// 生成视频标识：优先使用 bvid，否则用 aid
    public static func videoId(bvid: String, aid: Int = 0) -> String {
        if !bvid.isEmpty { return bvid }
        if aid > 0 { return "aid_\(aid)" }
        return ""
    }

    // MARK: - Private

    private func loadFromDefaults() {
        let defaults = UserDefaults.standard
        progressCache = (defaults.dictionary(forKey: progressKey) as? [String: Double]) ?? [:]
        currentTimeCache = (defaults.dictionary(forKey: currentTimeKey) as? [String: Double]) ?? [:]
        durationCache = (defaults.dictionary(forKey: durationKey) as? [String: Double]) ?? [:]
        updatedAtCache = (defaults.dictionary(forKey: updatedAtKey) as? [String: Double]) ?? [:]
    }

    /// 在 barrier 块内调用，无需额外同步
    private func persistToDefaults() {
        let defaults = UserDefaults.standard
        defaults.set(progressCache, forKey: progressKey)
        defaults.set(currentTimeCache, forKey: currentTimeKey)
        defaults.set(durationCache, forKey: durationKey)
        defaults.set(updatedAtCache, forKey: updatedAtKey)
    }
}
