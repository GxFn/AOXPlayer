import Foundation
import AVFoundation
import Testing
@testable import AOXPlayer

struct VideoResourceRangeTests {
    @Test func seekBlockCannotFillAnotherRequestsEarlierGap() {
        #expect(VideoResourceLoader.contiguousDataRange(
            dataOffset: 4_000_000, dataCount: 1024, currentOffset: 1_000_000, requestEnd: 5_000_000
        ) == nil)
    }

    @Test func overlappingChunkOnlySuppliesBytesFromCurrentOffset() {
        #expect(VideoResourceLoader.contiguousDataRange(
            dataOffset: 1000, dataCount: 500, currentOffset: 1200, requestEnd: 1400
        ) == 200..<400)
    }

    @Test func exhaustedOrOverflowingChunksDoNotProduceInvalidRanges() {
        #expect(VideoResourceLoader.contiguousDataRange(
            dataOffset: 0, dataCount: 2, currentOffset: 2, requestEnd: 100
        ) == nil)
        #expect(VideoResourceLoader.contiguousDataRange(
            dataOffset: Int64.max - 1, dataCount: 4, currentOffset: Int64.max - 1, requestEnd: Int64.max
        ) == nil)
    }

    @Test func chunkedFullResponseUsesSuccessfulEOFAsResourceLength() throws {
        let url = try #require(URL(string: "https://media.example.test/chunked.mp4"))
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let manager = VideoResourceRequestManager(url: url, session: session, headers: [:])
        let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
            headerFields: ["Transfer-Encoding": "chunked"]))
        manager.handleResponse(response)
        #expect(manager.totalContentLength == nil)
        manager.handleData(Data(repeating: 1, count: 17))
        manager.handleCompletion(error: nil)
        #expect(manager.totalContentLength == 17)
    }

    @Test func allDataRequestIgnoresRequestedLengthAndDownloadWindow() {
        // 全量请求不能在内部 1 MB 下载窗口处完成，即使 requestedLength 只是探测大小。
        #expect(VideoResourceRequestManager.actualRequestEnd(
            requestedOffset: 0, requestedLength: 2,
            requestsAllDataToEnd: true, contentLength: 5_000_000
        ) == 5_000_000)
    }

    @Test func unknownResourceEndStaysOpen() {
        #expect(VideoResourceRequestManager.actualRequestEnd(
            requestedOffset: 1_048_576, requestedLength: 2,
            requestsAllDataToEnd: true, contentLength: nil
        ) == Int64.max)
    }

    @Test func finalRequestStopsAtActualEOF() {
        // 最后一段不足 2 MB，正常 EOF 不能触发下一次越界 Range 请求。
        #expect(VideoResourceRequestManager.actualRequestEnd(
            requestedOffset: 4_900_000, requestedLength: 2_097_152,
            requestsAllDataToEnd: false, contentLength: 5_000_000
        ) == 5_000_000)
    }

    @Test func boundedRequestKeepsItsRequestedEnd() {
        #expect(VideoResourceRequestManager.actualRequestEnd(
            requestedOffset: 100, requestedLength: 2,
            requestsAllDataToEnd: false, contentLength: 5_000_000
        ) == 102)
    }

    @Test func unknownLengthDoesNotOverflowOffsetArithmetic() {
        #expect(VideoResourceRequestManager.actualRequestEnd(
            requestedOffset: Int64.max - 1, requestedLength: 10,
            requestsAllDataToEnd: false, contentLength: nil
        ) == Int64.max)
    }

    @Test func rangedResponseUsesResourceLengthAndRefreshesMetadata() throws {
        let url = try #require(URL(string: "https://media.example.test/video.mp4"))
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let manager = VideoResourceRequestManager(url: url, session: session, headers: [:])
        let first = try #require(HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil,
            headerFields: ["Content-Range": "bytes 0-1023/5000000", "Content-Length": "1024"]))
        manager.handleResponse(first)
        #expect(manager.totalContentLength == 5_000_000)
        let updated = try #require(HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil,
            headerFields: ["Content-Range": "bytes 0-1023/4000000"]))
        manager.handleResponse(updated)
        #expect(manager.totalContentLength == 4_000_000)
        #expect(manager.httpResponse === updated)
    }
}
