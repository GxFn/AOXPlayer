import AVFoundation
import Foundation
import OSLog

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

    private var currentTask: URLSessionDataTask?
    private var currentTaskId: Int = -1
    private var isDownloading = false
    private var receivedOffset: Int64 = 0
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
            guard let dr = req.dataRequest else { continue }

            if dr.requestedLength <= Self.probeThreshold, dr.requestedOffset == 0 {
                hasProbe = true
                continue
            }

            let offset = dr.currentOffset
            if dr.requestsAllDataToEndOfResource {
                let segment = offset == 0 ? Self.initialSegmentSize : Self.continuationSegmentSize
                progressiveOffset = min(progressiveOffset, offset)
                progressiveEnd = max(progressiveEnd, offset + segment)
            } else {
                let end = dr.requestedOffset + Int64(dr.requestedLength)
                fixedRangeOffset = min(fixedRangeOffset, offset)
                fixedRangeEnd = max(fixedRangeEnd, end)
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

    func handleResponse(_ response: URLResponse) {
        if let http = response as? HTTPURLResponse {
            if httpResponse == nil { httpResponse = http }
            // 我们总是带 Range 请求；若服务器忽略 Range 返回 200（而非 206），
            // body 是从 0 开始的完整资源，需把 receivedOffset 校正为 0，
            // 否则后续字节会按错误偏移分发/写缓存，造成 seek 数据错位与缓存污染。
            if http.statusCode == 200 {
                receivedOffset = 0
            }
        }
        delegate?.requestManager(self, didReceive: response)
    }

    func handleData(_ data: Data) {
        let offset = receivedOffset
        receivedOffset += Int64(data.count)
        delegate?.requestManager(self, didReceive: data, at: offset)
    }

    func handleCompletion(error: Error?) {
        isDownloading = false
        currentTask = nil
        currentTaskId = -1

        delegate?.requestManager(self, didCompleteWithError: error)

        if error == nil {
            loadingRequests.removeAll { $0.isFinished || $0.isCancelled }
            startDownloadIfNeeded()
        }
    }

    // MARK: - Segment Calculation

    /// 计算 loadingRequest 的实际结束偏移（progressive 请求按分段截断）
    static func actualRequestEnd(for dr: AVAssetResourceLoadingDataRequest) -> Int64 {
        let offset = dr.requestedOffset
        let end = offset + Int64(dr.requestedLength)
        guard dr.requestsAllDataToEndOfResource else { return end }
        let segment = offset == 0 ? initialSegmentSize : continuationSegmentSize
        return min(end, offset + segment)
    }

    // MARK: - Private

    private func startDownload(offset: Int64, length: Int64) {
        isDownloading = true
        receivedOffset = offset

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
    }
}
