import AVFoundation
import Foundation
import Testing
@testable import AOXPlayer

struct VideoResourceResponseTests {
    @Test func responseStartControlsDeliveredAndCachedByteOffset() throws {
        let (manager, recorder, session, url) = try fixture()
        defer { session.invalidateAndCancel() }
        let response = try #require(HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil,
            headerFields: ["Content-Range": "bytes 100-103/1000", "Content-Length": "4"]))
        #expect(manager.handleResponse(response))
        manager.handleData(Data([1, 2, 3, 4]))
        manager.handleCompletion(error: nil)
        #expect(recorder.offsets == [100])
        #expect(recorder.data == Data([1, 2, 3, 4]))
        #expect(recorder.errors.isEmpty)
        #expect(manager.totalContentLength == 1000)
    }

    @Test func partialLengthDoesNotBecomeUnknownResourceTotal() throws {
        let (manager, _, session, url) = try fixture()
        defer { session.invalidateAndCancel() }
        let response = try #require(HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil,
            headerFields: ["Content-Range": "bytes 42-1233/*", "Content-Length": "1192"]))
        #expect(manager.handleResponse(response))
        manager.handleData(Data(repeating: 1, count: 1192))
        manager.handleCompletion(error: nil)
        #expect(manager.totalContentLength == nil)
    }

    @Test(arguments: ["invalid", "bytes 0-3/3", "bytes 9-3/10", "bytes 0-9223372036854775807/*"])
    func malformedRangesAreRejectedBeforeData(_ header: String) throws {
        let (manager, recorder, session, url) = try fixture()
        defer { session.invalidateAndCancel() }
        let response = try #require(HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil,
            headerFields: ["Content-Range": header]))
        #expect(!manager.handleResponse(response))
        #expect(recorder.responseCount == 0)
        #expect(recorder.errors.count == 1)
    }

    @Test func inconsistentLengthAndMultipartAreRejected() throws {
        for headers in [
            ["Content-Range": "bytes 0-3/10", "Content-Length": "99"],
            ["Content-Type": "multipart/byteranges; boundary=fixture"]
        ] {
            let (manager, recorder, session, url) = try fixture()
            defer { session.invalidateAndCancel() }
            let response = try #require(HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil, headerFields: headers))
            #expect(!manager.handleResponse(response))
            #expect(recorder.responseCount == 0)
        }
    }

    @Test func overlongBodyIsNotForwardedToCache() throws {
        let (manager, recorder, session, url) = try fixture()
        defer { session.invalidateAndCancel() }
        let response = try #require(HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil,
            headerFields: ["Content-Range": "bytes 0-3/10"]))
        #expect(manager.handleResponse(response))
        manager.handleData(Data(repeating: 1, count: 5))
        #expect(recorder.data.isEmpty)
        #expect(recorder.errors.count == 1)
    }

    @Test func truncatedBodyReportsAnErrorInsteadOfSuccessfulCompletion() throws {
        let (manager, recorder, session, url) = try fixture()
        defer { session.invalidateAndCancel() }
        let response = try #require(HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil,
            headerFields: ["Content-Range": "bytes 0-3/10"]))
        #expect(manager.handleResponse(response))
        manager.handleData(Data([1, 2]))
        manager.handleCompletion(error: nil)
        #expect((recorder.errors.first as? URLError)?.code == .networkConnectionLost)
    }

    private func fixture() throws -> (VideoResourceRequestManager, ResponseRecorder, URLSession, URL) {
        let url = try #require(URL(string: "https://media.example.test/fixture.mp4"))
        let session = URLSession(configuration: .ephemeral)
        let manager = VideoResourceRequestManager(url: url, session: session, headers: [:])
        let recorder = ResponseRecorder()
        manager.delegate = recorder
        return (manager, recorder, session, url)
    }
}

private final class ResponseRecorder: VideoResourceRequestManagerDelegate {
    var offsets: [Int64] = []
    var data = Data()
    var errors: [any Error] = []
    var responseCount = 0
    func requestManager(_ manager: VideoResourceRequestManager, didCreateTaskWithId taskId: Int) {}
    func requestManager(_ manager: VideoResourceRequestManager, didReceive response: URLResponse) { responseCount += 1 }
    func requestManager(_ manager: VideoResourceRequestManager, didReceive data: Data, at offset: Int64) {
        offsets.append(offset)
        self.data.append(data)
    }
    func requestManager(_ manager: VideoResourceRequestManager, didCompleteWithError error: Error?) {
        if let error { errors.append(error) }
    }
}
