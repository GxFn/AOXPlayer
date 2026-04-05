import AVFoundation
import UniformTypeIdentifiers
import OSLog
import AOXFoundationKit

// MARK: - Video Resource Loader

/// 视频资源加载器，通过自定义 URL Scheme 拦截 AVPlayer 请求并注入 HTTP Header
/// 对应 BiliDemo 的 BDVideoResourceLoader：
/// - B站 CDN 要求 Referer: https://www.bilibili.com/ 否则返回 403
/// - AVPlayer 不原生支持自定义 HTTP Header
/// - 通过 AVAssetResourceLoaderDelegate 代理请求，注入 Referer 和 User-Agent
final class VideoResourceLoader: NSObject {

    // MARK: - Types

    /// URLSession 工厂闭包，允许外部注入（如通过 SessionPool）
    typealias SessionFactory = (_ delegate: URLSessionDelegate, _ queue: OperationQueue) -> URLSession

    // MARK: - Constants

    static let customScheme = "bdvideo"

    static let bilibiliHeaders: [String: String] = [
        "Referer": "https://www.bilibili.com/",
        "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
    ]

    /// 默认媒体 Session 配置（匹配原 SessionPool.media 参数）
    private static func makeDefaultSession(delegate: URLSessionDelegate, queue: OperationQueue) -> URLSession {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 1800
        config.httpMaximumConnectionsPerHost = 2
        config.networkServiceType = .responsiveAV
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        return URLSession(configuration: config, delegate: delegate, delegateQueue: queue)
    }

    // MARK: - Properties

    private let headers: [String: String]
    private var session: URLSession!
    private var pendingRequests: [Int: AVAssetResourceLoadingRequest] = [:]

    /// 请求合并：相同 URL 的并发请求共享同一个 URLSessionDataTask
    /// 对应 BiliDemo 的 BDVideoResourceRequestManager 请求合并逻辑
    private var requestGroups: [String: RequestGroup] = [:]

    /// 保护 pendingRequests 和 requestGroups 的锁，防止 invalidate/cancel/data 回调间的数据竞争
    private let requestsLock = NSLock()

    /// 专用串行队列：处理 AVAssetResourceLoader 回调 + URLSession 回调
    /// 避免主线程被数据回调阻塞，提升首帧渲染速度
    let delegateQueue = DispatchQueue(label: "com.bilidili.resourceloader")

    private struct RequestGroup {
        let taskId: Int
        var loadingRequests: [AVAssetResourceLoadingRequest]
    }

    // MARK: - Init

    init(headers: [String: String] = VideoResourceLoader.bilibiliHeaders,
         sessionFactory: SessionFactory? = nil) {
        self.headers = headers
        super.init()

        let opQueue = OperationQueue()
        opQueue.underlyingQueue = delegateQueue
        opQueue.maxConcurrentOperationCount = 1
        let factory = sessionFactory ?? Self.makeDefaultSession
        session = factory(self, opQueue)
    }

    // MARK: - URL Conversion

    /// 将真实 URL 转为自定义 Scheme URL（触发 AVAssetResourceLoaderDelegate）
    /// https://cdn.bilivideo.com/v.mp4 → bdvideo://cdn.bilivideo.com/v.mp4
    static func customURL(from originalURL: URL) -> URL? {
        guard let scheme = originalURL.scheme else { return nil }
        let str = originalURL.absoluteString
        let idx = str.index(str.startIndex, offsetBy: scheme.count)
        return URL(string: customScheme + str[idx...])
    }

    /// 将自定义 Scheme URL 还原为真实 URL
    /// bdvideo://cdn.bilivideo.com/v.mp4 → https://cdn.bilivideo.com/v.mp4
    static func originalURL(from customURL: URL) -> URL? {
        let str = customURL.absoluteString
        let prefix = customScheme + "://"
        guard str.hasPrefix(prefix) else { return nil }
        let rest = String(str.dropFirst(prefix.count))
        // 保留原始协议（BiliDemo 可能返回 http:// 的视频 URL）
        if rest.hasPrefix("http://") || rest.hasPrefix("https://") {
            return URL(string: rest)
        }
        return URL(string: "https://" + rest)
    }

    // MARK: - Lifecycle

    func invalidate() {
        session.invalidateAndCancel()
        requestsLock.withLock {
            pendingRequests.removeAll()
            requestGroups.removeAll()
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
            PlayerLogger.resourceLoader.warning("无法解析 URL")
            return false
        }

        var request = URLRequest(url: originalURL)
        request.cachePolicy = .reloadIgnoringLocalCacheData

        // 注入 B站 Header
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        // 处理 AVPlayer 的 Range 请求
        var rangeKey = originalURL.absoluteString
        if let dataRequest = loadingRequest.dataRequest {
            let offset = dataRequest.requestedOffset
            if dataRequest.requestsAllDataToEndOfResource {
                request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
                rangeKey += "_\(offset)-"
            } else {
                let end = offset + Int64(dataRequest.requestedLength) - 1
                request.setValue("bytes=\(offset)-\(end)", forHTTPHeaderField: "Range")
                rangeKey += "_\(offset)-\(end)"
            }
        }

        // 请求合并：如果已有相同 range 的请求在飞，合并到同一 group
        let mergedCount: Int? = requestsLock.withLock {
            if var group = requestGroups[rangeKey] {
                group.loadingRequests.append(loadingRequest)
                requestGroups[rangeKey] = group
                return group.loadingRequests.count
            }
            return nil
        }

        if let count = mergedCount {
            PlayerLogger.resourceLoader.debug("合并请求: \(rangeKey.suffix(40)), 当前组内 \(count) 个")
            return true
        }

        let task = session.dataTask(with: request)
        requestsLock.withLock {
            pendingRequests[task.taskIdentifier] = loadingRequest
            requestGroups[rangeKey] = RequestGroup(taskId: task.taskIdentifier, loadingRequests: [loadingRequest])
        }
        task.resume()

        return true
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        requestsLock.withLock {
            for (taskId, request) in pendingRequests where request === loadingRequest {
                pendingRequests.removeValue(forKey: taskId)
                break
            }
            // 同时从请求组中移除已取消的 loadingRequest
            for (key, var group) in requestGroups {
                group.loadingRequests.removeAll { $0 === loadingRequest }
                if group.loadingRequests.isEmpty {
                    requestGroups.removeValue(forKey: key)
                } else {
                    requestGroups[key] = group
                }
            }
        }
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
        let loadingRequest = requestsLock.withLock { pendingRequests[dataTask.taskIdentifier] }

        guard let loadingRequest else {
            completionHandler(.cancel)
            return
        }

        if let httpResponse = response as? HTTPURLResponse,
           let contentInfo = loadingRequest.contentInformationRequest {
            // MIME → UTType
            let mimeType = httpResponse.mimeType ?? "video/mp4"
            if let utType = UTType(mimeType: mimeType) {
                contentInfo.contentType = utType.identifier
            } else {
                contentInfo.contentType = UTType.mpeg4Movie.identifier
            }
            contentInfo.isByteRangeAccessSupported = true

            // 解析总长度
            if let contentRange = httpResponse.value(forHTTPHeaderField: "Content-Range"),
               let totalStr = contentRange.split(separator: "/").last,
               let total = Int64(totalStr) {
                contentInfo.contentLength = total
            } else if response.expectedContentLength != NSURLSessionTransferSizeUnknown {
                contentInfo.contentLength = response.expectedContentLength
            }
        }

        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let (mainRequest, groupRequests) = requestsLock.withLock { () -> (AVAssetResourceLoadingRequest?, [AVAssetResourceLoadingRequest]) in
            let main = pendingRequests[dataTask.taskIdentifier]
            var others: [AVAssetResourceLoadingRequest] = []
            for (_, group) in requestGroups where group.taskId == dataTask.taskIdentifier {
                for lr in group.loadingRequests where lr !== main {
                    others.append(lr)
                }
            }
            return (main, others)
        }

        // 分发数据给主 loadingRequest
        mainRequest?.dataRequest?.respond(with: data)
        // 分发数据给合并组内所有 loadingRequest
        for lr in groupRequests {
            lr.dataRequest?.respond(with: data)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let taskId = task.taskIdentifier

        let allRequests: [AVAssetResourceLoadingRequest] = requestsLock.withLock {
            let mainRequest = pendingRequests.removeValue(forKey: taskId)

            // 找到并移除对应的请求组
            var groupKey: String?
            for (key, group) in requestGroups where group.taskId == taskId {
                groupKey = key
                break
            }

            if let key = groupKey, let group = requestGroups.removeValue(forKey: key) {
                return group.loadingRequests
            } else if let main = mainRequest {
                return [main]
            }
            return []
        }

        // 完成所有 loadingRequest
        for lr in allRequests {
            if let error {
                lr.finishLoading(with: error)
            } else {
                lr.finishLoading()
            }
        }

        if let error {
            PlayerLogger.resourceLoader.error("请求失败: \(error.localizedDescription)")
        }
    }
}
