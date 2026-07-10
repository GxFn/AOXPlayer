import Foundation
import OSLog
import AOXFoundationKit

// MARK: - Video Cache Manager

/// 视频磁盘缓存管理器：按稳定 key 分文件、支持任意字节偏移的稀疏写入。
///
/// ## 设计要点
/// - **稳定 key**：调用方传入业务身份（如 `bvid#s0`）作为 key；URL 兜底路径只哈希
///   `url.path`（B 站 CDN 直链带时效签名 query、且多镜像 host 不同，用完整 URL 做 key
///   会导致跨会话/跨镜像永远命中不了）。
/// - **稀疏区间索引**：不再要求连续写入。每个 key 维护已缓存的字节区间列表
///   （半开区间，排序+合并），持久化为 `<stem>.json` 边车；数据文件 `<stem>.mp4`
///   按真实偏移写入（APFS 稀疏文件）。seek 后的中段/尾段（moov）也能落盘复用。
/// - **meta 元信息**：边车同时记录 totalLength/contentType，命中完整缓存时可直接
///   填充 contentInformationRequest 实现离线起播；totalLength 变化视为内容已变，整体作废。
/// - **线程模型**：索引与文件读写在串行 `cacheQueue`；容量淘汰在独立 `evictionQueue`，
///   不阻塞喂给 AVPlayer 的 readData。
public final class VideoCacheManager: @unchecked Sendable {

    public static let shared = VideoCacheManager()

    // MARK: - Types

    /// 单个 key 的缓存条目（区间索引 + 元信息），JSON 持久化到边车文件
    private struct Entry: Codable {
        /// 已缓存区间，半开 [start, end)，按 start 排序且互不相交
        var ranges: [[Int64]] = []
        /// 资源总长度（来自 Content-Range），用于内容变化检测与离线起播
        var totalLength: Int64?
        /// MIME 类型（离线起播时填 contentInformationRequest）
        var contentType: String?
    }

    // MARK: - Properties

    private let cacheDirectoryURL: URL
    private let fileManager = FileManager.default
    private let cacheQueue = DispatchQueue(label: "com.aoxkit.video.cache")
    /// 淘汰专用队列：目录扫描+删除不在 cacheQueue 上，避免阻塞 readData
    private let evictionQueue = DispatchQueue(label: "com.aoxkit.video.cache.evict", qos: .utility)

    /// key → Entry 内存索引（cacheQueue 保护），懒加载自边车文件
    private var entries: [String: Entry] = [:]
    /// 边车持久化节流（key → 上次落盘 uptime；崩溃最多丢 ~1s 的区间记录，只影响命中率）
    private var lastPersist: [String: TimeInterval] = [:]
    private let persistThrottle: TimeInterval = 1.0

    /// 磁盘缓存总量上限（超过则按 mtime LRU 淘汰最旧的 数据+边车 文件对）
    private let maxTotalBytes: Int64 = 300 * 1024 * 1024  // 300MB
    /// 淘汰节流：上次执行 enforceBudget 的 systemUptime
    private var lastEvictionUptime: TimeInterval = 0
    private let evictionThrottle: TimeInterval = 20.0
    /// 当前活跃（在写）的文件 stem，淘汰时跳过，避免删掉在播视频自己的缓存
    private let activeLock = NSLock()
    private var _activeStem: String?

    private init() {
        let cachesURL = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first!
        cacheDirectoryURL = cachesURL.appendingPathComponent("AOXVideoPlaybackCache")

        if !fileManager.fileExists(atPath: cacheDirectoryURL.path) {
            try? fileManager.createDirectory(at: cacheDirectoryURL, withIntermediateDirectories: true)
        }
    }

    // MARK: - Key

    /// URL 兜底 key：只哈希 path（含唯一资源 id），对签名 query/镜像 host 不敏感
    public static func stableKey(for url: URL) -> String {
        let path = url.path
        return path.isEmpty ? url.absoluteString : path
    }

    // MARK: - Query

    /// 指定区间是否已完整缓存
    public func hasCachedData(key: String, offset: Int64, length: Int) -> Bool {
        guard length > 0 else { return false }
        return cacheQueue.sync {
            let entry = loadEntry(for: key)
            return Self.isCovered(offset: offset, length: Int64(length), by: entry.ranges)
        }
    }

    /// 缓存的元信息（totalLength/contentType），可用于离线填充 contentInformationRequest
    public func contentInfo(forKey key: String) -> (totalLength: Int64, contentType: String?)? {
        cacheQueue.sync {
            let entry = loadEntry(for: key)
            guard let total = entry.totalLength, total > 0 else { return nil }
            return (total, entry.contentType)
        }
    }

    /// 记录资源元信息。totalLength 与已记录值不一致视为内容已变（重编码/换清晰度），
    /// 作废旧缓存后重建，防止把旧内容的字节喂给新资源。
    public func storeContentInfo(totalLength: Int64, contentType: String?, forKey key: String) {
        guard totalLength > 0 else { return }
        cacheQueue.async { [self] in
            var entry = loadEntry(for: key)
            if let existing = entry.totalLength, existing != totalLength {
                PlayerLogger.videoCache.warning("缓存内容长度变化(\(existing)→\(totalLength))，作废旧缓存: \(key)")
                try? fileManager.removeItem(atPath: dataPath(stem: stem(for: key)))
                entry = Entry()
            }
            entry.totalLength = totalLength
            if let contentType { entry.contentType = contentType }
            entries[key] = entry
            persistEntry(key, force: true)
        }
    }

    // MARK: - Read

    public func readData(key: String, offset: Int64, length: Int) -> Data? {
        guard length > 0 else { return nil }
        var result: Data?
        cacheQueue.sync {
            let entry = loadEntry(for: key)
            guard Self.isCovered(offset: offset, length: Int64(length), by: entry.ranges) else { return }

            let path = dataPath(stem: stem(for: key))
            guard let handle = FileHandle(forReadingAtPath: path) else {
                // 索引说有但文件没了（被系统/淘汰清掉）→ 丢弃失效索引（含持久化节流记录），回源
                entries[key] = nil
                lastPersist[key] = nil
                try? fileManager.removeItem(atPath: sidecarPath(stem: stem(for: key)))
                return
            }
            defer { try? handle.close() }
            do {
                try handle.seek(toOffset: UInt64(offset))
                let data = handle.readData(ofLength: length)
                if data.count == length { result = data }
            } catch {
                PlayerLogger.videoCache.error("读取缓存失败: \(error.localizedDescription)")
            }
        }
        return result
    }

    // MARK: - Write

    /// 按真实偏移稀疏写入（不再要求连续），并合并进区间索引
    public func writeData(_ data: Data, key: String, offset: Int64) {
        guard !data.isEmpty, offset >= 0 else { return }
        cacheQueue.async { [self] in
            let fileStem = stem(for: key)
            activeLock.withLock { _activeStem = fileStem }

            let path = dataPath(stem: fileStem)
            let fileExisted = fileManager.fileExists(atPath: path)
            if !fileExisted {
                fileManager.createFile(atPath: path, contents: nil)
            }
            guard let handle = FileHandle(forWritingAtPath: path) else { return }
            do {
                try handle.seek(toOffset: UInt64(offset))
                handle.write(data)
                try handle.synchronize()
            } catch {
                PlayerLogger.videoCache.error("写入缓存失败: \(error.localizedDescription)")
                try? handle.close()
                return
            }
            try? handle.close()

            var entry = loadEntry(for: key)
            // 数据文件写前不存在（被淘汰/系统清理删掉后重建）：磁盘字节已不在，
            // 内存/边车里的旧区间不可信，必须清空再记录本次写入——否则稀疏空洞会被
            // 旧区间判成"已缓存"，读出全零字节喂给 AVPlayer，且污染索引会被持久化。
            if !fileExisted, !entry.ranges.isEmpty {
                PlayerLogger.videoCache.warning("缓存文件被外部删除后重建，丢弃旧区间索引: \(key)")
                entry.ranges = []
            }
            entry.ranges = Self.merge(entry.ranges, adding: [offset, offset + Int64(data.count)])
            entries[key] = entry
            persistEntry(key, force: !fileExisted)

            // 节流触发容量淘汰
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastEvictionUptime >= evictionThrottle {
                lastEvictionUptime = now
                persistEntry(key, force: true)  // 淘汰扫描前把最新索引落盘
                enforceBudget()
            }
        }
    }

    // MARK: - Eviction

    /// 若缓存总量超上限，按 mtime 从旧到新删除 数据+边车 文件对，跳过当前活跃文件。
    /// 在独立 evictionQueue 执行，不阻塞 readData。
    public func enforceBudget() {
        evictionQueue.async { [self] in
            guard let urls = try? fileManager.contentsOfDirectory(
                at: cacheDirectoryURL,
                includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { return }

            // 按 stem 配对（<stem>.mp4 + <stem>.json）
            struct Group { var size: Int64 = 0; var mtime = Date.distantPast; var urls: [URL] = [] }
            var groups: [String: Group] = [:]
            var total: Int64 = 0
            for u in urls {
                let vals = try? u.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                let size = Int64(vals?.fileSize ?? 0)
                let mtime = vals?.contentModificationDate ?? .distantPast
                let s = u.deletingPathExtension().lastPathComponent
                var g = groups[s] ?? Group()
                g.size += size
                g.mtime = max(g.mtime, mtime)
                g.urls.append(u)
                groups[s] = g
                total += size
            }
            guard total > maxTotalBytes else { return }

            let now = Date()
            var evictedStems: Set<String> = []
            for (s, g) in groups.sorted(by: { $0.value.mtime < $1.value.mtime }) {
                guard total > maxTotalBytes else { break }
                // 每轮循环实时读取活跃 stem（不是一次性快照）：删除过程中用户切回某视频时能及时豁免
                let currentActive = activeLock.withLock { _activeStem }
                if s == currentActive { continue }  // 不删在播视频
                // 最近 120s 内还在写的文件给宽限期：避免删掉刚切换/并发写入中的缓存
                if now.timeIntervalSince(g.mtime) < 120 { continue }
                for u in g.urls { try? fileManager.removeItem(at: u) }
                evictedStems.insert(s)
                total -= g.size
            }
            PlayerLogger.videoCache.info("缓存淘汰完成，剩余约 \(total / (1024 * 1024))MB，删除 \(evictedStems.count) 组")

            // 同步失效内存索引：文件已删但 entries/lastPersist 仍按 key 缓存旧区间，
            // 不清掉的话后续 writeData 重建文件时会把旧区间当真（配合 writeData 的
            // fileExisted 防线双保险），读到稀疏空洞的全零字节。
            guard !evictedStems.isEmpty else { return }
            // 跨到 cacheQueue 前冻结值快照，不能捕获仍被 evictionQueue 视为可变的局部 var。
            let evictedStemSnapshot = evictedStems
            cacheQueue.async { [self] in
                for key in Array(entries.keys) where evictedStemSnapshot.contains(stem(for: key)) {
                    entries[key] = nil
                    lastPersist[key] = nil
                }
            }
        }
    }

    // MARK: - Cleanup

    public func clearCache(key: String) {
        cacheQueue.async { [self] in
            let s = stem(for: key)
            try? fileManager.removeItem(atPath: dataPath(stem: s))
            try? fileManager.removeItem(atPath: sidecarPath(stem: s))
            entries[key] = nil
            lastPersist[key] = nil
        }
    }

    public func clearAllCache() {
        cacheQueue.async { [self] in
            if let files = try? fileManager.contentsOfDirectory(atPath: cacheDirectoryURL.path) {
                for file in files {
                    try? fileManager.removeItem(at: cacheDirectoryURL.appendingPathComponent(file))
                }
            }
            entries.removeAll()
            lastPersist.removeAll()
        }
    }

    public func totalCacheSize() -> UInt64 {
        var total: UInt64 = 0
        cacheQueue.sync {
            if let files = try? fileManager.contentsOfDirectory(atPath: cacheDirectoryURL.path) {
                for file in files {
                    let path = cacheDirectoryURL.appendingPathComponent(file).path
                    if let attrs = try? fileManager.attributesOfItem(atPath: path),
                       let size = attrs[.size] as? UInt64 {
                        total += size
                    }
                }
            }
        }
        return total
    }

    public var cacheDirectoryPath: String { cacheDirectoryURL.path }

    // MARK: - URL 兼容包装（旧调用方；key = stableKey(url)）

    public func hasCachedData(for url: URL, offset: Int64, length: Int) -> Bool {
        hasCachedData(key: Self.stableKey(for: url), offset: offset, length: length)
    }

    public func readData(for url: URL, offset: Int64, length: Int) -> Data? {
        readData(key: Self.stableKey(for: url), offset: offset, length: length)
    }

    public func writeData(_ data: Data, for url: URL, offset: Int64) {
        writeData(data, key: Self.stableKey(for: url), offset: offset)
    }

    public func clearCache(for url: URL) {
        clearCache(key: Self.stableKey(for: url))
    }

    // MARK: - Entry Load / Persist（cacheQueue 内调用）

    private func loadEntry(for key: String) -> Entry {
        if let cached = entries[key] { return cached }

        let s = stem(for: key)
        // 1) 边车存在 → 读入
        if let data = try? Data(contentsOf: URL(fileURLWithPath: sidecarPath(stem: s))),
           let entry = try? JSONDecoder().decode(Entry.self, from: data) {
            entries[key] = entry
            return entry
        }
        // 2) 只有数据文件、无边车（旧版连续写入产物）→ 仅当文件是"密集"的才可信迁移为
        //    [0, fileSize) 连续区间。新版稀疏文件若边车丢失（崩溃窗口），逻辑长度会包含
        //    空洞，直接按 [0, size) 迁移会把全零空洞当缓存字节；用分配大小 < 逻辑大小
        //    识别稀疏文件，稀疏则整体作废重新回源。
        let dataURL = URL(fileURLWithPath: dataPath(stem: s))
        if let vals = try? dataURL.resourceValues(forKeys: [.fileSizeKey, .totalFileAllocatedSizeKey]),
           let logical = vals.fileSize, logical > 0 {
            let allocated = vals.totalFileAllocatedSize ?? 0
            if allocated >= logical {
                let entry = Entry(ranges: [[0, Int64(logical)]])
                entries[key] = entry
                return entry
            }
            PlayerLogger.videoCache.warning("发现无边车的稀疏缓存文件，作废: \(key)")
            try? fileManager.removeItem(at: dataURL)
        }
        let empty = Entry()
        entries[key] = empty
        return empty
    }

    private func persistEntry(_ key: String, force: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        if !force, let last = lastPersist[key], now - last < persistThrottle { return }
        lastPersist[key] = now
        guard let entry = entries[key],
              let data = try? JSONEncoder().encode(entry) else { return }
        try? data.write(to: URL(fileURLWithPath: sidecarPath(stem: stem(for: key))), options: .atomic)
    }

    // MARK: - Paths

    private func stem(for key: String) -> String {
        String(format: "%016llx", Self.stableHash(key))
    }

    private func dataPath(stem: String) -> String {
        cacheDirectoryURL.appendingPathComponent("\(stem).mp4").path
    }

    private func sidecarPath(stem: String) -> String {
        cacheDirectoryURL.appendingPathComponent("\(stem).json").path
    }

    /// 稳定的 64-bit FNV-1a 哈希（进程无关，跨启动一致；String.hashValue 每次启动随机不可用）
    private static func stableHash(_ string: String) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325  // FNV offset basis
        let prime: UInt64 = 0x0000_0100_0000_01b3  // FNV prime
        for byte in string.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* prime
        }
        return hash
    }

    // MARK: - Range Math

    /// [offset, offset+length) 是否被 ranges 完整覆盖
    static func isCovered(offset: Int64, length: Int64, by ranges: [[Int64]]) -> Bool {
        var cursor = offset
        let end = offset + length
        for r in ranges where r.count == 2 {
            if r[1] <= cursor { continue }       // 整段在 cursor 之前
            if r[0] > cursor { return false }    // 出现空洞
            cursor = max(cursor, r[1])
            if cursor >= end { return true }
        }
        return cursor >= end
    }

    /// 合并新区间，保持排序 + 互不相交
    static func merge(_ ranges: [[Int64]], adding newRange: [Int64]) -> [[Int64]] {
        guard newRange.count == 2, newRange[0] < newRange[1] else { return ranges }
        var all = ranges.filter { $0.count == 2 && $0[0] < $0[1] }
        all.append(newRange)
        all.sort { $0[0] < $1[0] }

        var merged: [[Int64]] = []
        for r in all {
            if var last = merged.last, r[0] <= last[1] {
                last[1] = max(last[1], r[1])
                merged[merged.count - 1] = last
            } else {
                merged.append(r)
            }
        }
        return merged
    }
}
