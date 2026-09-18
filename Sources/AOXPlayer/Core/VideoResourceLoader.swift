import AVFoundation
import UniformTypeIdentifiers
import OSLog
import AOXFoundationKit

// MARK: - HTTP Status Error

/// CDN 返回非 2xx 状态时用于让 AVAssetResourceLoadingRequest 以错误结束
struct HTTPStatusError: Error, LocalizedError {
    let statusCode: Int
    var errorDescription: String? { "HTTP \(statusCode)" }
}

// MARK: - Video Resource Loader

/// 视频资源加载器，通过自定义 URL Scheme 拦截 AVPlayer 请求并注入 HTTP Header
///
/// 线程模型（零锁设计）：
/// - `delegateQueue` 是唯一的同步域（串行队列）
/// - AVAssetResourceLoaderDelegate 回调 → delegateQueue
/// - URLSessionDataDelegate 回调 → delegateQueue（共享 OperationQueue）
/// - 所有状态（managers / taskToManager）只在 delegateQueue 上访问，不需要锁
final class VideoResourceLoader: NSObject, @unchecked Sendable {

    // MARK: - Types

    typealias SessionFactory = (_ delegate: URLSessionDelegate, _ queue: OperationQueue) -> URLSession

    // MARK: - Constants

    static let customScheme = "aoxvideo"
    static let defaultHeaders: [String: String] = [:]

    private static func makeDefaultSession(delegate: URLSessionDelegate, queue: OperationQueue) -> URLSession {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 1800
        config.httpMaximumConnectionsPerHost = 2
        config.networkServiceType = .responsiveAV
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        return URLSession(configuration: config, delegate: delegate, delegateQueue: queue)
    }

    // MARK: - Properties (delegateQueue-only)

    private let headers: [String: String]
    /// 业务侧稳定缓存 key（如 `bvid#s0`）。CDN 直链带时效签名，用 URL 做 key 跨会话
    /// 永远命中不了；稳定 key 让磁盘缓存真正可跨启动复用。nil 时回退 URL.path 哈希。
    private let cacheKey: String?
    /// 首个使用 cacheKey 的 URL（防御：同一 loader 出现第二个不同 URL 时不得共用 key，
    /// 否则两个资源的字节会写进同一缓存文件造成串号）
    private var primaryURLString: String?
    private var session: URLSession!
    private var managers: [String: VideoResourceRequestManager] = [:]
    private var taskToManager: [Int: VideoResourceRequestManager] = [:]
    private let cacheManager = VideoCacheManager.shared

    let delegateQueue = DispatchQueue(label: "com.aoxkit.resourceloader")

    // MARK: - Init

    init(headers: [String: String] = VideoResourceLoader.defaultHeaders,
         cacheKey: String? = nil,
         sessionFactory: SessionFactory? = nil) {
        self.headers = headers
        self.cacheKey = cacheKey
        super.init()

        let opQueue = OperationQueue()
        opQueue.underlyingQueue = delegateQueue
        opQueue.maxConcurrentOperationCount = 1
        session = (sessionFactory ?? Self.makeDefaultSession)(self, opQueue)
    }

    // MARK: - Cache Key (delegateQueue-only)

    /// 该 URL 使用的缓存 key：首个 URL 用业务 cacheKey，其余（防御分支）退回 URL 稳定哈希
    private func storageKey(for url: URL) -> String {
        guard let cacheKey else { return VideoCacheManager.stableKey(for: url) }
        let urlString = url.absoluteString
        if primaryURLString == nil { primaryURLString = urlString }
        return primaryURLString == urlString ? cacheKey : VideoCacheManager.stableKey(for: url)
    }

    // MARK: - URL Conversion

    static func customURL(from originalURL: URL) -> URL? {
        guard let scheme = originalURL.scheme,
              ["http", "https"].contains(scheme.lowercased()) else { return nil }
        let str = originalURL.absoluteString
        let idx = str.index(str.startIndex, offsetBy: scheme.count)
        // 保留原始传输协议。file 等本地资源由 AVURLAsset 自身读取，不进入 HTTP 加载器。
        let transportScheme = scheme.lowercased() == "http" ? customScheme + "-http" : customScheme
        return URL(string: transportScheme + str[idx...])
    }

    static func originalURL(from customURL: URL) -> URL? {
        let str = customURL.absoluteString
        let httpPrefix = customScheme + "-http://"
        if str.hasPrefix(httpPrefix) {
            return URL(string: "http://" + str.dropFirst(httpPrefix.count))
        }
        let prefix = customScheme + "://"
        guard str.hasPrefix(prefix) else { return nil }
        let rest = String(str.dropFirst(prefix.count))
        if rest.hasPrefix("http://") || rest.hasPrefix("https://") {
            return URL(string: rest)
        }
        return URL(string: "https://" + rest)
    }

    /// respond(with:) 没有显式偏移参数，收到的首字节必须恰好对应 currentOffset。
    /// 并发的尾部 metadata/seek 请求可以先下载未来区间，但不能把该区间塞进另一个请求的缺口。
    static func contiguousDataRange(dataOffset: Int64, dataCount: Int,
                                    currentOffset: Int64, requestEnd: Int64) -> Range<Int>? {
        guard dataOffset >= 0, dataCount > 0, currentOffset >= dataOffset,
              currentOffset < requestEnd else { return nil }
        let (dataEnd, overflow) = dataOffset.addingReportingOverflow(Int64(dataCount))
        guard !overflow, currentOffset < dataEnd else { return nil }
        return Int(currentOffset - dataOffset)..<Int(min(dataEnd, requestEnd) - dataOffset)
    }

    // MARK: - Lifecycle

    func invalidate() {
        session.invalidateAndCancel()
        delegateQueue.async { [self] in
            for (_, mgr) in managers { mgr.cancelAll() }
            managers.removeAll()
            taskToManager.removeAll()
        }
    }

    // MARK: - Manager Access (delegateQueue-only)

    private func getOrCreateManager(for url: URL) -> VideoResourceRequestManager {
        let key = url.absoluteString
        if let existing = managers[key] { return existing }
        let mgr = VideoResourceRequestManager(url: url, session: session, headers: headers)
        mgr.delegate = self
        managers[key] = mgr
        return mgr
    }

    private func cleanupManagerIfEmpty(for url: URL) {
        let key = url.absoluteString
        if let mgr = managers[key], mgr.loadingRequests.isEmpty {
            managers.removeValue(forKey: key)
        }
    }

    // MARK: - Cache Check

    private func serveCacheHit(
        _ loadingRequest: AVAssetResourceLoadingRequest,
        key: String,
        offset: Int64,
        length: Int64
    ) -> Bool {
        // 首个请求带 contentInformationRequest：只有边车 meta 记录了权威 totalLength
        // （来自此前 206 的 Content-Range）时才可离线填充；否则必须走 HTTP 获取。
        var metaForInfo: (totalLength: Int64, contentType: String?)?
        if loadingRequest.contentInformationRequest != nil {
            guard let meta = cacheManager.contentInfo(forKey: key) else { return false }
            metaForInfo = meta
        }

        guard length > 0, let dataRequest = loadingRequest.dataRequest,
              cacheManager.hasCachedData(key: key, offset: offset, length: Int(length)) else { return false }
        if let info = loadingRequest.contentInformationRequest, let meta = metaForInfo {
            let mime = meta.contentType ?? "video/mp4"
            if let utType = UTType(mimeType: mime), utType.conforms(to: .audiovisualContent) {
                info.contentType = utType.identifier
            } else {
                info.contentType = UTType.mpeg4Movie.identifier
            }
            info.contentLength = meta.totalLength
            info.isByteRangeAccessSupported = true
            PlayerLogger.resourceLoader.info("离线起播：contentInfo 由缓存 meta 填充, key=\(key)")
        }

        var cursor = offset
        let end = offset + length
        // 全缓存的大文件也按有界块喂给 AVFoundation，避免一次性分配整部视频的内存。
        while cursor < end {
            let chunkLength = Int(min(end - cursor, VideoResourceRequestManager.continuationSegmentSize))
            guard let cached = cacheManager.readData(key: key, offset: cursor, length: chunkLength),
                  cached.count == chunkLength else {
                guard cursor > offset else { return false }
                // 已交付前缀后遇到缓存淘汰/读失败，不能再拼接可能属于新版本的网络后缀。
                PlayerLogger.resourceLoader.warning("缓存读取中断，结束本次请求并让播放器完整重试: offset=\(cursor)")
                loadingRequest.finishLoading(with: URLError(.cannotOpenFile))
                return true
            }
            dataRequest.respond(with: cached)
            cursor += Int64(cached.count)
        }



        loadingRequest.finishLoading()
        return true
    }

    // MARK: - Content Info

    /// 从 HTTP 响应设置 contentInformationRequest（仅首次设置，后续跳过）
    private func fillContentInfo(_ lr: AVAssetResourceLoadingRequest, from response: HTTPURLResponse) {
        guard let info = lr.contentInformationRequest else { return }

        // contentType：UTType identifier（CDN 返回 octet-stream 时回退 MP4）
        let mimeType = response.mimeType ?? "video/mp4"
        if let utType = UTType(mimeType: mimeType), utType.conforms(to: .audiovisualContent) {
            info.contentType = utType.identifier
        } else {
            info.contentType = UTType.mpeg4Movie.identifier
        }

        // 206 的 Content-Length 只是切片大小；只有完整 200 才能以它推断资源总长。
        if response.statusCode == 206,
           let header = response.value(forHTTPHeaderField: "Content-Range"),
           let range = VideoResourceContentRange(header), let total = range.totalLength {
            info.contentLength = total
            info.isByteRangeAccessSupported = true
        } else if response.statusCode == 200 {
            if response.expectedContentLength != NSURLSessionTransferSizeUnknown {
                info.contentLength = response.expectedContentLength
            }
            info.isByteRangeAccessSupported = false
        } else {
            info.isByteRangeAccessSupported = response.statusCode == 206
        }
    }
}

// MARK: - AVAssetResourceLoaderDelegate

extension VideoResourceLoader: AVAssetResourceLoaderDelegate {

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        guard let requestURL = loadingRequest.request.url,
              let originalURL = Self.originalURL(from: requestURL) else {
            return false
        }

        // 缓存优先
        if let dr = loadingRequest.dataRequest {
            let offset = max(dr.requestedOffset, dr.currentOffset)
            let key = storageKey(for: originalURL)
            let total = cacheManager.contentInfo(forKey: key)?.totalLength
            // 未知 EOF 的全量请求先回源获取长度，不能把缓存窗口末尾当成资源末尾。
            if !dr.requestsAllDataToEndOfResource || total != nil {
                let end = VideoResourceRequestManager.actualRequestEnd(for: dr, contentLength: total)
                if end > offset,
                   serveCacheHit(loadingRequest, key: key, offset: offset, length: end - offset) {
                    return true
                }
            }
        }

        getOrCreateManager(for: originalURL).addRequest(loadingRequest)
        return true
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        guard let url = loadingRequest.request.url,
              let originalURL = Self.originalURL(from: url) else { return }
        managers[originalURL.absoluteString]?.removeRequest(loadingRequest)
        cleanupManagerIfEmpty(for: originalURL)
    }
}

// MARK: - URLSessionDataDelegate

extension VideoResourceLoader: URLSessionDataDelegate {

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let mgr = resolveManager(for: dataTask),
              mgr.isCurrentTask(dataTask.taskIdentifier) else {
            completionHandler(.cancel)
            return
        }
        // 校验 HTTP 状态：403/404/416 等错误页绝不能被当作视频字节分发给 AVPlayer 或写入缓存。
        // 取消该 task 并显式让 loadingRequest 以错误结束（否则 AVPlayer 会一直等），触发上层重试。
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            PlayerLogger.resourceLoader.error("HTTP \(http.statusCode)，拒绝作为视频数据: \(mgr.url.lastPathComponent)")
            // 416（Range 越界）说明缓存 meta 里的 totalLength 已过期（内容变短/换码）。
            // 若不修复，离线填充会一直用旧 total → 越界请求 → 416 → 失败，跨重试跨启动死循环。
            // 用 416 响应的 "Content-Range: bytes */T_new" 修正 total（storeContentInfo 的
            // 长度不一致分支会顺带作废旧数据），拿不到就整体清掉该缓存。
            if http.statusCode == 416 {
                let key = storageKey(for: mgr.url)
                if let range = http.value(forHTTPHeaderField: "Content-Range"),
                   let totalStr = range.split(separator: "/").last,
                   let total = Int64(totalStr), total > 0 {
                    cacheManager.storeContentInfo(totalLength: total, contentType: nil, forKey: key)
                } else {
                    cacheManager.clearCache(key: key)
                }
            }
            completionHandler(.cancel)
            mgr.handleCompletion(error: HTTPStatusError(statusCode: http.statusCode))
            return
        }
        completionHandler(mgr.handleResponse(response) ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let mgr = taskToManager[dataTask.taskIdentifier],
              mgr.isCurrentTask(dataTask.taskIdentifier) else { return }
        mgr.handleData(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let taskId = task.taskIdentifier
        guard let mgr = taskToManager.removeValue(forKey: taskId) else { return }
        guard mgr.isCurrentTask(taskId) else { return }
        mgr.handleCompletion(error: error)
    }

    private func resolveManager(for dataTask: URLSessionDataTask) -> VideoResourceRequestManager? {
        if let mgr = taskToManager[dataTask.taskIdentifier] { return mgr }
        guard let url = dataTask.originalRequest?.url else { return nil }
        return managers[url.absoluteString]
    }
}

// MARK: - VideoResourceRequestManagerDelegate

extension VideoResourceLoader: VideoResourceRequestManagerDelegate {

    func requestManager(_ manager: VideoResourceRequestManager, didCreateTaskWithId taskId: Int) {
        taskToManager[taskId] = manager
    }

    func requestManager(_ manager: VideoResourceRequestManager, didReceive response: URLResponse) {
        guard let http = response as? HTTPURLResponse else { return }
        // 记录权威 totalLength/mime 到缓存 meta：下次同视频全缓存时可离线起播；
        // total 变化时 storeContentInfo 内部会作废旧缓存（内容已变）。
        if let total = manager.totalContentLength, total > 0 {
            cacheManager.storeContentInfo(totalLength: total, contentType: http.mimeType, forKey: storageKey(for: manager.url))
        }
        for lr in manager.loadingRequests where !lr.isFinished && !lr.isCancelled {
            fillContentInfo(lr, from: http)
            if lr.dataRequest == nil, manager.totalContentLength != nil {
                lr.finishLoading()
                manager.removeRequest(lr)
            }
        }
    }

    func requestManager(_ manager: VideoResourceRequestManager, didReceive data: Data, at offset: Int64) {
        var finished: [AVAssetResourceLoadingRequest] = []

        for lr in manager.loadingRequests {
            guard !lr.isFinished, !lr.isCancelled, let dr = lr.dataRequest else { continue }

            let reqStart = max(dr.requestedOffset, dr.currentOffset)
            let reqEnd = VideoResourceRequestManager.actualRequestEnd(for: dr, contentLength: manager.totalContentLength)
            guard let range = Self.contiguousDataRange(
                dataOffset: offset, dataCount: data.count, currentOffset: reqStart, requestEnd: reqEnd
            ) else {
                if offset > reqStart, reqStart < reqEnd {
                    PlayerLogger.resourceLoader.debug(
                        "未来字节块暂不交付此请求，等待补齐前缀: receivedOffset=\(offset), requiredOffset=\(reqStart)"
                    )
                }
                continue
            }

            // 探测和正文都按 currentOffset 连续交付；两字节探测也不能在只收到一字节时结束。
            dr.respond(with: data.subdata(in: range))

            if dr.currentOffset >= reqEnd {
                lr.finishLoading()
                finished.append(lr)
            }
        }

        for lr in finished { manager.removeRequest(lr) }
        // 稳定 key 稀疏写入：seek 后的中段/尾段也能落盘，跨会话可复用
        cacheManager.writeData(data, key: storageKey(for: manager.url), offset: offset)
    }

    func requestManager(_ manager: VideoResourceRequestManager, didCompleteWithError error: Error?) {
        // 内部 task 替换产生的取消，忽略
        if let nsErr = error as? NSError,
           nsErr.domain == NSURLErrorDomain,
           nsErr.code == NSURLErrorCancelled {
            return
        }

        if error == nil, manager.httpResponse?.statusCode == 200,
           let total = manager.totalContentLength, total > 0 {
            cacheManager.storeContentInfo(totalLength: total, contentType: manager.httpResponse?.mimeType,
                                          forKey: storageKey(for: manager.url))
        }

        for lr in manager.loadingRequests where !lr.isFinished && !lr.isCancelled {
            // chunked 200 直到成功 EOF 才知道长度；此时补齐资源信息，再完成 info-only / 全量请求。
            if let total = manager.totalContentLength {
                lr.contentInformationRequest?.contentLength = total
            }
            if let error {
                lr.finishLoading(with: error)
            } else if let dr = lr.dataRequest {
                if dr.currentOffset >= VideoResourceRequestManager.actualRequestEnd(for: dr, contentLength: manager.totalContentLength) {
                    lr.finishLoading()
                }
            } else {
                lr.finishLoading()
            }
        }

        if let error {
            PlayerLogger.resourceLoader.error("下载失败: \(error.localizedDescription), file=\(manager.url.lastPathComponent)")
        }

        for lr in manager.loadingRequests where lr.isFinished || lr.isCancelled {
            manager.removeRequest(lr)
        }
        cleanupManagerIfEmpty(for: manager.url)
    }
}
