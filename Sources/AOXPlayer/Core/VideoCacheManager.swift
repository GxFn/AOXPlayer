import Foundation
import OSLog
import AOXFoundationKit

// MARK: - Video Cache Manager

/// 视频缓存管理器（对应 BiliDemo 的 BDVideoCacheManager）
/// 管理视频数据的本地文件缓存：按 URL hash 分文件、按字节偏移读写
/// 线程安全：所有文件操作在串行队列上执行
public final class VideoCacheManager: @unchecked Sendable {

    public static let shared = VideoCacheManager()

    private let cacheDirectoryURL: URL
    private let fileManager = FileManager.default
    private let cacheQueue = DispatchQueue(label: "com.bilidili.video.cache")

    private init() {
        let cachesURL = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first!
        cacheDirectoryURL = cachesURL.appendingPathComponent("BDVideoPlaybackCache")

        if !fileManager.fileExists(atPath: cacheDirectoryURL.path) {
            try? fileManager.createDirectory(at: cacheDirectoryURL, withIntermediateDirectories: true)
        }
    }

    // MARK: - Public

    /// 读取缓存数据
    public func readData(for url: URL, offset: Int64, length: Int) -> Data? {
        var result: Data?
        cacheQueue.sync {
            let path = cacheFilePath(for: url)
            guard fileManager.fileExists(atPath: path),
                  let handle = FileHandle(forReadingAtPath: path) else { return }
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

    /// 写入缓存数据
    public func writeData(_ data: Data, for url: URL, offset: Int64) {
        guard !data.isEmpty else { return }
        cacheQueue.async { [self] in
            let path = cacheFilePath(for: url)
            if !fileManager.fileExists(atPath: path) {
                fileManager.createFile(atPath: path, contents: nil)
            }
            guard let handle = FileHandle(forWritingAtPath: path) else {
                PlayerLogger.videoCache.warning("无法打开文件句柄: \(path)")
                return
            }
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

    /// 检查是否有缓存数据
    public func hasCachedData(for url: URL, offset: Int64, length: Int) -> Bool {
        var result = false
        cacheQueue.sync {
            let path = cacheFilePath(for: url)
            guard fileManager.fileExists(atPath: path),
                  let attrs = try? fileManager.attributesOfItem(atPath: path),
                  let fileSize = attrs[.size] as? UInt64 else { return }
            result = UInt64(offset) < fileSize && UInt64(offset) + UInt64(length) <= fileSize
        }
        return result
    }

    /// 获取缓存文件大小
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

    /// 清除指定 URL 的缓存
    public func clearCache(for url: URL) {
        cacheQueue.async { [self] in
            let path = cacheFilePath(for: url)
            try? fileManager.removeItem(atPath: path)
        }
    }

    /// 清除所有缓存
    public func clearAllCache() {
        cacheQueue.async { [self] in
            if let files = try? fileManager.contentsOfDirectory(atPath: cacheDirectoryURL.path) {
                for file in files {
                    let fileURL = cacheDirectoryURL.appendingPathComponent(file)
                    try? fileManager.removeItem(at: fileURL)
                }
            }
            PlayerLogger.videoCache.info("已清除所有缓存")
        }
    }

    /// 获取缓存总大小（字节）
    public func totalCacheSize() -> UInt64 {
        var total: UInt64 = 0
        cacheQueue.sync {
            if let files = try? fileManager.contentsOfDirectory(atPath: cacheDirectoryURL.path) {
                for file in files {
                    let fileURL = cacheDirectoryURL.appendingPathComponent(file)
                    if let attrs = try? fileManager.attributesOfItem(atPath: fileURL.path),
                       let size = attrs[.size] as? UInt64 {
                        total += size
                    }
                }
            }
        }
        return total
    }

    /// 缓存目录路径
    public var cacheDirectoryPath: String { cacheDirectoryURL.path }

    // MARK: - Private

    private func cacheFilePath(for url: URL) -> String {
        let hash = url.absoluteString.hashValue
        return cacheDirectoryURL.appendingPathComponent("\(UInt(bitPattern: hash)).mp4").path
    }
}
