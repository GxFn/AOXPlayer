import Foundation
import OSLog
import AOXFoundationKit

// MARK: - Video Cache Manager

/// 视频缓存管理器：按 URL hash 分文件、按字节偏移读写，仅允许连续写入（无稀疏文件）
public final class VideoCacheManager: @unchecked Sendable {

    public static let shared = VideoCacheManager()

    private let cacheDirectoryURL: URL
    private let fileManager = FileManager.default
    private let cacheQueue = DispatchQueue(label: "com.aoxkit.video.cache")

    private init() {
        let cachesURL = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first!
        cacheDirectoryURL = cachesURL.appendingPathComponent("AOXVideoPlaybackCache")

        if !fileManager.fileExists(atPath: cacheDirectoryURL.path) {
            try? fileManager.createDirectory(at: cacheDirectoryURL, withIntermediateDirectories: true)
        }
    }

    // MARK: - Read

    public func readData(for url: URL, offset: Int64, length: Int) -> Data? {
        var result: Data?
        cacheQueue.sync {
            let path = cacheFilePath(for: url)
            guard let handle = FileHandle(forReadingAtPath: path) else { return }
            defer { try? handle.close() }
            do {
                try handle.seek(toOffset: UInt64(offset))
                let data = handle.readData(ofLength: length)
                if !data.isEmpty { result = data }
            } catch {
                PlayerLogger.videoCache.error("读取缓存失败: \(error.localizedDescription)")
            }
        }
        return result
    }

    // MARK: - Write

    /// 仅当 offset 与已有数据连续时才写入，防止稀疏文件空洞
    public func writeData(_ data: Data, for url: URL, offset: Int64) {
        guard !data.isEmpty else { return }
        cacheQueue.async { [self] in
            let path = cacheFilePath(for: url)

            let currentSize: Int64
            if let attrs = try? fileManager.attributesOfItem(atPath: path),
               let size = attrs[.size] as? UInt64 {
                currentSize = Int64(size)
            } else {
                currentSize = 0
            }

            // 仅允许连续写入（offset <= currentSize）
            guard offset <= currentSize else { return }

            if !fileManager.fileExists(atPath: path) {
                fileManager.createFile(atPath: path, contents: nil)
            }
            guard let handle = FileHandle(forWritingAtPath: path) else { return }
            defer { try? handle.close() }
            do {
                try handle.seek(toOffset: UInt64(offset))
                handle.write(data)
                try handle.synchronize()
            } catch {
                PlayerLogger.videoCache.error("写入缓存失败: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Query

    public func hasCachedData(for url: URL, offset: Int64, length: Int) -> Bool {
        var result = false
        cacheQueue.sync {
            let path = cacheFilePath(for: url)
            if let attrs = try? fileManager.attributesOfItem(atPath: path),
               let fileSize = attrs[.size] as? UInt64 {
                result = UInt64(offset) + UInt64(length) <= fileSize
            }
        }
        return result
    }

    public func fileSize(for url: URL) -> Int64 {
        var size: Int64 = 0
        cacheQueue.sync {
            let path = cacheFilePath(for: url)
            if let attrs = try? fileManager.attributesOfItem(atPath: path),
               let s = attrs[.size] as? UInt64 {
                size = Int64(s)
            }
        }
        return size
    }

    // MARK: - Cleanup

    public func clearCache(for url: URL) {
        cacheQueue.async { [self] in
            try? fileManager.removeItem(atPath: cacheFilePath(for: url))
        }
    }

    public func clearAllCache() {
        cacheQueue.async { [self] in
            if let files = try? fileManager.contentsOfDirectory(atPath: cacheDirectoryURL.path) {
                for file in files {
                    try? fileManager.removeItem(at: cacheDirectoryURL.appendingPathComponent(file))
                }
            }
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

    // MARK: - Private

    private func cacheFilePath(for url: URL) -> String {
        // 使用稳定哈希（FNV-1a）而非 String.hashValue：
        // Swift 的 String.hashValue 自 4.2 起每次进程启动使用随机种子(SipHash)，
        // 同一 URL 在两次启动间会算出不同文件名 → 磁盘缓存跨启动永远命中不了，
        // 只会不断堆积无法复用的文件。FNV-1a 结果稳定，跨启动可复用。
        let hash = Self.stableHash(url.absoluteString)
        return cacheDirectoryURL.appendingPathComponent("\(hash).mp4").path
    }

    /// 稳定的 64-bit FNV-1a 哈希（进程无关，跨启动一致）
    private static func stableHash(_ string: String) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325  // FNV offset basis
        let prime: UInt64 = 0x0000_0100_0000_01b3  // FNV prime
        for byte in string.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* prime
        }
        return hash
    }
}
