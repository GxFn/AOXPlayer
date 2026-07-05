import AVFoundation
import UniformTypeIdentifiers
import OSLog
import AOXFoundationKit

// MARK: - Video Resource Loader

/// 视频资源加载器，通过自定义 URL Scheme 拦截 AVPlayer 请求并注入 HTTP Header
///
/// 线程模型（零锁设计）：
/// - `delegateQueue` 是唯一的同步域（串行队列）
/// - AVAssetResourceLoaderDelegate 回调 → delegateQueue
/// - URLSessionDataDelegate 回调 → delegateQueue（共享 OperationQueue）
/// - 所有状态（managers / taskToManager）只在 delegateQueue 上访问，不需要锁
final class VideoResourceLoader: NSObject {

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
    private var session: URLSession!
    private var managers: [String: VideoResourceRequestManager] = [:]
    private var taskToManager: [Int: VideoResourceRequestManager] = [:]
    private let cacheManager = VideoCacheManager.shared

    let delegateQueue = DispatchQueue(label: "com.aoxkit.resourceloader")

    // MARK: - Init

    init(headers: [String: String] = VideoResourceLoader.defaultHeaders,
         sessionFactory: SessionFactory? = nil) {
        self.headers = headers
        super.init()

        let opQueue = OperationQueue()
        opQueue.underlyingQueue = delegateQueue
        opQueue.maxConcurrentOperationCount = 1
        session = (sessionFactory ?? Self.makeDefaultSession)(self, opQueue)
    }

    // MARK: - URL Conversion

    static func customURL(from originalURL: URL) -> URL? {
        guard let scheme = originalURL.scheme else { return nil }
        let str = originalURL.absoluteString
        let idx = str.index(str.startIndex, offsetBy: scheme.count)
        return URL(string: customScheme + str[idx...])
    }

    static func originalURL(from customURL: URL) -> URL? {
        let str = customURL.absoluteString
        let prefix = customScheme + "://"
        guard str.hasPrefix(prefix) else { return nil }
        let rest = String(str.dropFirst(prefix.count))
        if rest.hasPrefix("http://") || rest.hasPrefix("https://") {
            return URL(string: rest)
        }
        return URL(string: "https://" + rest)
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
        originalURL: URL,
        offset: Int64,
        length: Int64
    ) -> Bool {
        // 首次请求（带 contentInformationRequest）必须走 HTTP 获取准确的 contentLength
        guard loadingRequest.contentInformationRequest == nil else { return false }

        guard length > 0,
              cacheManager.hasCachedData(for: originalURL, offset: offset, length: Int(length)),
              let cached = cacheManager.readData(for: originalURL, offset: offset, length: Int(length)),
              !cached.isEmpty else { return false }

        loadingRequest.dataRequest?.respond(with: cached)
        loadingRequest.finishLoading()
        return true
    }

    // MARK: - Content Info

    /// 从 HTTP 响应设置 contentInformationRequest（仅首次设置，后续跳过）
    private func fillContentInfo(_ lr: AVAssetResourceLoadingRequest, from response: HTTPURLResponse) {
        guard let info = lr.contentInformationRequest, info.contentType == nil else { return }

        // contentType：UTType identifier（CDN 返回 octet-stream 时回退 MP4）
        let mimeType = response.mimeType ?? "video/mp4"
        if let utType = UTType(mimeType: mimeType), utType.conforms(to: .audiovisualContent) {
            info.contentType = utType.identifier
        } else {
            info.contentType = UTType.mpeg4Movie.identifier
        }

        // contentLength：优先 Content-Range，回退 Content-Length
        if let range = response.value(forHTTPHeaderField: "Content-Range"),
           let totalStr = range.split(separator: "/").last,
           let total = Int64(totalStr) {
            info.contentLength = total
            info.isByteRangeAccessSupported = true
        } else {
            if response.expectedContentLength != NSURLSessionTransferSizeUnknown {
                info.contentLength = response.expectedContentLength
            }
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
            let offset = dr.currentOffset
            let length: Int64
            if dr.requestsAllDataToEndOfResource {
                length = VideoResourceRequestManager.actualRequestEnd(for: dr) - offset
            } else {
                length = Int64(dr.requestedLength)
            }
            if serveCacheHit(loadingRequest, originalURL: originalURL, offset: offset, length: length) {
                return true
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
        mgr.handleResponse(response)
        completionHandler(.allow)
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
        for lr in manager.loadingRequests where !lr.isFinished && !lr.isCancelled {
            fillContentInfo(lr, from: http)
        }
    }

    func requestManager(_ manager: VideoResourceRequestManager, didReceive data: Data, at offset: Int64) {
        let dataEnd = offset + Int64(data.count)
        var finished: [AVAssetResourceLoadingRequest] = []

        for lr in manager.loadingRequests {
            guard !lr.isFinished, !lr.isCancelled, let dr = lr.dataRequest else { continue }

            let reqStart = dr.currentOffset
            let reqEnd = VideoResourceRequestManager.actualRequestEnd(for: dr)
            guard offset < reqEnd, dataEnd > reqStart else { continue }

            // 探测请求：仅回传 AVPlayer 请求的字节数
            if dr.requestedLength <= VideoResourceRequestManager.probeThreshold,
               dr.requestedOffset == 0 {
                if let http = manager.httpResponse { fillContentInfo(lr, from: http) }
                let sendLen = min(dr.requestedLength, data.count)
                if sendLen > 0 { dr.respond(with: data.subdata(in: 0 ..< sendLen)) }
                lr.finishLoading()
                finished.append(lr)
                continue
            }

            // 精确交集分发
            let sendStart = max(offset, reqStart)
            let sendEnd = min(dataEnd, reqEnd)
            guard sendEnd > sendStart else { continue }

            let chunkStart = Int(sendStart - offset)
            let chunkEnd = chunkStart + Int(sendEnd - sendStart)
            guard chunkEnd <= data.count else { continue }

            dr.respond(with: data.subdata(in: chunkStart ..< chunkEnd))

            if dr.currentOffset >= reqEnd {
                lr.finishLoading()
                finished.append(lr)
            }
        }

        for lr in finished { manager.removeRequest(lr) }
        cacheManager.writeData(data, for: manager.url, offset: offset)
    }

    func requestManager(_ manager: VideoResourceRequestManager, didCompleteWithError error: Error?) {
        // 内部 task 替换产生的取消，忽略
        if let nsErr = error as? NSError,
           nsErr.domain == NSURLErrorDomain,
           nsErr.code == NSURLErrorCancelled {
            return
        }

        for lr in manager.loadingRequests where !lr.isFinished && !lr.isCancelled {
            if let error {
                lr.finishLoading(with: error)
            } else if let dr = lr.dataRequest {
                if dr.currentOffset >= VideoResourceRequestManager.actualRequestEnd(for: dr) {
                    lr.finishLoading()
                }
            } else {
                lr.finishLoading()
            }
        }

        if let error {
            PlayerLogger.resourceLoader.error("下载失败: \(error.localizedDescription), file=\(manager.url.lastPathComponent)")
        }

        cleanupManagerIfEmpty(for: manager.url)
    }
}
