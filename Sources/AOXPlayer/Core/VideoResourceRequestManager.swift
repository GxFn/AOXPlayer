import AVFoundation
import Foundation
import OSLog

/// 单区间 206 响应描述；正文实际位置由响应决定，不能沿用请求起点。
struct VideoResourceContentRange: Equatable {
    let start: Int64
    let endExclusive: Int64
    let totalLength: Int64?

    init?(_ header: String) {
        let fields = header.split(whereSeparator: { $0.isWhitespace })
        guard fields.count == 2, fields[0].lowercased() == "bytes" else { return nil }
        let parts = fields[1].split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let bounds = parts[0].split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2,
              let start = Int64(bounds[0]), let end = Int64(bounds[1]),
              start >= 0, end >= start, end < Int64.max else { return nil }
        if parts[1] == "*" {
            totalLength = nil
        } else {
            guard let total = Int64(parts[1]), total > end else { return nil }
            totalLength = total
        }
        self.start = start
        endExclusive = end + 1
    }
}

// MARK: - VideoResourceRequestManagerDelegate

protocol VideoResourceRequestManagerDelegate: AnyObject {
    func requestManager(_ manager: VideoResourceRequestManager, didCreateTaskWithId taskId: Int)
    func requestManager(_ manager: VideoResourceRequestManager, didReceive response: URLResponse)
    func requestManager(_ manager: VideoResourceRequestManager, didReceive data: Data, at offset: Int64)
    func requestManager(_ manager: VideoResourceRequestManager, didCompleteWithError error: Error?)
}

// MARK: - VideoResourceRequestManager

/// 每个 URL 对应一个 RequestManager，管理分段下载 + 请求合并 + 过期 task 过滤
///
/// 线程安全：所有属性和方法必须从 ResourceLoader 的 delegateQueue 调用（零锁设计）。
final class VideoResourceRequestManager {

    // MARK: - Constants

    static let initialSegmentSize: Int64 = 1 * 1024 * 1024       // 1MB
    static let continuationSegmentSize: Int64 = 2 * 1024 * 1024   // 2MB
    static let probeThreshold: Int = 2
    static let probeDownloadSize: Int64 = 1024

    // MARK: - Properties

    let url: URL
    weak var delegate: VideoResourceRequestManagerDelegate?
    private(set) var loadingRequests: [AVAssetResourceLoadingRequest] = []
    private(set) var httpResponse: HTTPURLResponse?
    /// HTTP 资源总长度与单次 Range 响应长度不同，用它裁剪文件尾部的请求。
    private(set) var totalContentLength: Int64?

    private var currentTask: URLSessionDataTask?
    private var currentTaskId: Int = -1
    private var isDownloading = false
    private var receivedOffset: Int64 = 0
    private var responseEnd: Int64?
    private let session: URLSession
    private let headers: [String: String]

    // MARK: - Init

    init(url: URL, session: URLSession, headers: [String: String]) {
        self.url = url
        self.session = session
        self.headers = headers
    }

    // MARK: - Request Management

    func addRequest(_ request: AVAssetResourceLoadingRequest) {
        guard !loadingRequests.contains(where: { $0 === request }) else { return }
        loadingRequests.append(request)
        startDownloadIfNeeded()
    }

    func removeRequest(_ request: AVAssetResourceLoadingRequest) {
        loadingRequests.removeAll { $0 === request }
        if loadingRequests.isEmpty {
            cancelCurrentDownload()
        }
    }

    func cancelAll() {
        cancelCurrentDownload()
        loadingRequests.removeAll()
    }

    // MARK: - Download Control

    /// 优先级：探测 > 固定范围（moov/metadata）> 渐进式
    func startDownloadIfNeeded() {
        guard !isDownloading else { return }

        loadingRequests.removeAll { $0.isFinished || $0.isCancelled }
        guard !loadingRequests.isEmpty else { return }

        var hasProbe = false
        var fixedRangeOffset: Int64 = .max
        var fixedRangeEnd: Int64 = 0
        var progressiveOffset: Int64 = .max
        var progressiveEnd: Int64 = 0

        for req in loadingRequests {
            guard let dr = req.dataRequest else {
                // AVFoundation 也会单独请求资源信息；用探测请求取得响应头，不能一直等待数据请求。
                if req.contentInformationRequest != nil { hasProbe = true }
                continue
            }

            if !dr.requestsAllDataToEndOfResource,
               dr.requestedLength <= Self.probeThreshold, dr.requestedOffset == 0 {
                hasProbe = true
                continue
            }

            let offset = max(dr.requestedOffset, dr.currentOffset)
            let requestEnd = Self.actualRequestEnd(for: dr, contentLength: totalContentLength)
            guard offset < requestEnd else {
                req.finishLoading()
                continue
            }
            if dr.requestsAllDataToEndOfResource {
                let segment = offset == 0 ? Self.initialSegmentSize : Self.continuationSegmentSize
                progressiveOffset = min(progressiveOffset, offset)
                progressiveEnd = max(progressiveEnd, offset + min(segment, requestEnd - offset))
            } else {
                fixedRangeOffset = min(fixedRangeOffset, offset)
                fixedRangeEnd = max(fixedRangeEnd, requestEnd)
            }
        }

        if hasProbe {
            startDownload(offset: 0, length: Self.probeDownloadSize)
        } else if fixedRangeOffset < .max {
            let length = min(fixedRangeEnd - fixedRangeOffset, Self.continuationSegmentSize)
            startDownload(offset: fixedRangeOffset, length: length)
        } else if progressiveOffset < .max {
            let length = min(progressiveEnd - progressiveOffset, Self.continuationSegmentSize)
            startDownload(offset: progressiveOffset, length: length)
        }
    }

    // MARK: - URLSession Event Routing

    func isCurrentTask(_ taskId: Int) -> Bool { taskId == currentTaskId }

    @discardableResult
    func handleResponse(_ response: URLResponse) -> Bool {
        guard let http = response as? HTTPURLResponse, [200, 206].contains(http.statusCode),
              http.mimeType?.lowercased().hasPrefix("multipart/") != true else {
            PlayerLogger.resourceLoader.warning("媒体响应不支持完整/单区间读取，拒绝缓存")
            handleCompletion(error: URLError(.badServerResponse))
            return false
        }
        httpResponse = http
        if http.statusCode == 206 {
            guard let header = http.value(forHTTPHeaderField: "Content-Range"),
                  let range = VideoResourceContentRange(header),
                  http.expectedContentLength < 0 || http.expectedContentLength == range.endExclusive - range.start else {
                PlayerLogger.resourceLoader.warning("206 响应缺少合法且长度一致的 Content-Range，拒绝媒体数据")
                handleCompletion(error: URLError(.badServerResponse))
                return false
            }
            if receivedOffset != range.start {
                PlayerLogger.resourceLoader.notice("服务器返回子范围，按响应定位字节: requestedStart=\(self.receivedOffset), responseStart=\(range.start)")
            }
            receivedOffset = range.start
            responseEnd = range.endExclusive
            if let total = range.totalLength { totalContentLength = total }
        } else {
            // 忽略 Range 的 200 正文从 0 开始；未知长度等成功 EOF 后确认。
            receivedOffset = 0
            responseEnd = http.expectedContentLength >= 0 ? http.expectedContentLength : nil
            totalContentLength = responseEnd
        }
        delegate?.requestManager(self, didReceive: response)
        return true
    }

    func handleData(_ data: Data) {
        let offset = receivedOffset
        let (end, overflow) = offset.addingReportingOverflow(Int64(data.count))
        guard !overflow, responseEnd.map({ end <= $0 }) ?? true else {
            PlayerLogger.resourceLoader.warning("响应正文超过声明字节范围，取消下载且不写入越界数据")
            currentTask?.cancel()
            handleCompletion(error: URLError(.badServerResponse))
            return
        }
        receivedOffset = end
        delegate?.requestManager(self, didReceive: data, at: offset)
    }

    func handleCompletion(error: Error?) {
        var completionError = error
        if completionError == nil, let responseEnd, receivedOffset != responseEnd {
            completionError = URLError(.networkConnectionLost)
            PlayerLogger.resourceLoader.warning("媒体正文未达到声明终点，报告传输中断: received=\(self.receivedOffset), expected=\(responseEnd)")
        }
        if completionError == nil, httpResponse?.statusCode == 200 {
            // chunked 200 的成功 EOF 确认真实总长，避免 all-to-end 反复回源。
            totalContentLength = receivedOffset
            PlayerLogger.resourceLoader.debug("完整 HTTP 响应结束，确认资源长度: bytes=\(self.receivedOffset)")
        }
        isDownloading = false
        currentTask = nil
        currentTaskId = -1
        responseEnd = nil

        delegate?.requestManager(self, didCompleteWithError: completionError)

        if completionError == nil {
            loadingRequests.removeAll { $0.isFinished || $0.isCancelled }
            startDownloadIfNeeded()
        }
    }

    // MARK: - Segment Calculation

    /// 内部下载可以分段，但 AVFoundation 的请求只有满足原范围或真正到 EOF 才能结束。
    /// requestsAllDataToEndOfResource 为 true 时，按 Apple 契约忽略 requestedLength。
    static func actualRequestEnd(for dr: AVAssetResourceLoadingDataRequest, contentLength: Int64? = nil) -> Int64 {
        actualRequestEnd(requestedOffset: dr.requestedOffset, requestedLength: dr.requestedLength,
                         requestsAllDataToEnd: dr.requestsAllDataToEndOfResource, contentLength: contentLength)
    }

    static func actualRequestEnd(requestedOffset: Int64, requestedLength: Int,
                                 requestsAllDataToEnd: Bool, contentLength: Int64?) -> Int64 {
        let (end, overflow) = requestedOffset.addingReportingOverflow(Int64(requestedLength))
        let requestedEnd = requestsAllDataToEnd || overflow ? Int64.max : end
        guard let contentLength, contentLength >= 0 else { return requestedEnd }
        return min(requestedEnd, contentLength)
    }

    // MARK: - Private

    private func startDownload(offset: Int64, length: Int64) {
        guard offset >= 0, length > 0 else {
            PlayerLogger.resourceLoader.error("拒绝无效下载范围: offset=\(offset), length=\(length)")
            return
        }
        isDownloading = true
        receivedOffset = offset
        responseEnd = nil

        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let end = offset + length - 1
        request.setValue("bytes=\(offset)-\(end)", forHTTPHeaderField: "Range")

        let task = session.dataTask(with: request)
        currentTask = task
        currentTaskId = task.taskIdentifier
        delegate?.requestManager(self, didCreateTaskWithId: task.taskIdentifier)
        task.resume()
    }

    private func cancelCurrentDownload() {
        currentTask?.cancel()
        currentTask = nil
        currentTaskId = -1
        isDownloading = false
        responseEnd = nil
    }
}
