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
        let hash = url.absoluteString.hashValue
        return cacheDirectoryURL.appendingPathComponent("\(UInt(bitPattern: hash)).mp4").path
    }
}
