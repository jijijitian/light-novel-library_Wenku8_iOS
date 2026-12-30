import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import Wenku8Core

/// Deterministic URLProtocol stub for unit-testing `Wenku8Client` and `NovelService`
/// without touching the real network.
private final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
    private static let lock = NSLock()
    private static var _requests: [URLRequest] = []

    static var requests: [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return _requests
    }

    static func reset() {
        lock.lock()
        _requests.removeAll()
        lock.unlock()
        handler = nil
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self._requests.append(request)
        Self.lock.unlock()

        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class NetworkMockTests: XCTestCase {
    override func tearDown() {
        MockURLProtocol.reset()
        super.tearDown()
    }

    private func makeMockClient() -> Wenku8Client {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        return Wenku8Client(configuration: config)
    }

    func testLongTimeoutSessionConfiguration() {
        let client = makeMockClient()
        XCTAssertEqual(client.session.configuration.timeoutIntervalForResource, 45)
        XCTAssertGreaterThanOrEqual(
            client.longTimeoutSession.configuration.timeoutIntervalForResource,
            180
        )
    }

    func testImageDataRejectsErrorStatusAndHTMLPayload() async {
        let client = makeMockClient()
        let url = URL(string: "https://img.wenku8.com/image/1/1614/test.jpg")!

        // HTTP 403 must be rejected even if body is non-empty.
        MockURLProtocol.handler = { req in
            let resp = HTTPURLResponse(
                url: req.url!,
                statusCode: 403,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "image/jpeg"]
            )!
            return (resp, Data([0xFF, 0xD8, 0xFF, 0xE0]))
        }
        do {
            _ = try await client.imageData(url)
            XCTFail("Expected HTTP 403 image fetch to throw")
        } catch {}

        // HTTP 200 with HTML error page must be rejected.
        MockURLProtocol.handler = { req in
            let resp = HTTPURLResponse(
                url: req.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/html; charset=utf-8"]
            )!
            return (resp, Data("<html><body>403 Forbidden</body></html>".utf8))
        }
        do {
            _ = try await client.imageData(url)
            XCTFail("Expected HTML payload to be rejected by imageData")
        } catch {}

        // HTTP 200 with valid JPEG magic bytes must succeed.
        let validJPEG = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46])
        MockURLProtocol.handler = { req in
            let resp = HTTPURLResponse(
                url: req.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "image/jpeg"]
            )!
            return (resp, validJPEG)
        }
        let fetched = try? await client.imageData(url)
        XCTAssertEqual(fetched, validJPEG)
    }

    func testSendThrowsOnHTTP404AndCFChallengeHeader() async {
        let client = makeMockClient()
        let url = URL(string: "https://www.wenku8.net/book/999999.htm")!

        MockURLProtocol.handler = { req in
            let resp = HTTPURLResponse(
                url: req.url!,
                statusCode: 404,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/html"]
            )!
            return (resp, Data("<html>Not Found</html>".utf8))
        }
        do {
            _ = try await client.get(url)
            XCTFail("Expected HTTP 404 to throw")
        } catch {}

        MockURLProtocol.handler = { req in
            let resp = HTTPURLResponse(
                url: req.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["cf-mitigated": "challenge"]
            )!
            return (resp, Data("<html>ok</html>".utf8))
        }
        do {
            _ = try await client.get(url)
            XCTFail("Expected cf-mitigated challenge header to throw")
        } catch let error as Wenku8Error {
            if case .unavailable(let message) = error, message.contains("人机校验") {
                // expected
            } else {
                XCTFail("Expected .unavailable challenge error, got \(error)")
            }
        } catch {
            XCTFail("Unexpected error \(error)")
        }
    }

    func testCancellationAbortsMirrorFallback() async {
        let client = makeMockClient()
        client.endpoints = SiteEndpoints(
            hosts: ["https://www.wenku8.net", "https://www.wenku8.cc", "https://www.wenku8.com"],
            wapHosts: ["https://www.wenku8.net/wap", "https://www.wenku8.cc/wap", "https://www.wenku8.com/wap"]
        )
        MockURLProtocol.handler = { _ in
            throw URLError(.cancelled)
        }

        do {
            _ = try await client.desktop("/book/1614.htm")
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            XCTAssertEqual(MockURLProtocol.requests.count, 1)
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
    }

    func testConcurrentTextPackFetchDeduplicatesToSingleRequest() async throws {
        let client = makeMockClient()
        let service = NovelService(client: client, offline: OfflineStore(root: FileManager.default.temporaryDirectory.appendingPathComponent("wk8-pack-test-\(UUID().uuidString)")))
        let payload = Data(repeating: 0x41, count: 1024)

        MockURLProtocol.handler = { req in
            Thread.sleep(forTimeInterval: 0.15)
            let resp = HTTPURLResponse(
                url: req.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/plain"]
            )!
            return (resp, payload)
        }

        async let first = service.fetchTextPackData(aid: 1614, vid: 54755)
        async let second = service.fetchTextPackData(aid: 1614, vid: 54755)
        let (a, b) = try await (first, second)

        XCTAssertEqual(a, payload)
        XCTAssertEqual(b, payload)
        XCTAssertEqual(MockURLProtocol.requests.count, 1)
    }

    func testRedirectKeeperPreservesPostOnlyFor301OnWenku8Host() {
        let keeper = RedirectKeeper()
        let session = URLSession(configuration: .ephemeral)
        let body = Data("username=a&password=b".utf8)

        var original = URLRequest(url: URL(string: "https://www.wenku8.cc/login.php")!)
        original.httpMethod = "POST"
        original.httpBody = body
        let task = session.dataTask(with: original)

        // 301 to wenku8.net -> preserve POST + body
        let resp301 = HTTPURLResponse(
            url: original.url!, statusCode: 301, httpVersion: "HTTP/1.1", headerFields: nil
        )!
        var reqToNet = URLRequest(url: URL(string: "https://www.wenku8.net/login.php")!)
        reqToNet.httpMethod = "GET"
        let exp301 = expectation(description: "301 redirect")
        keeper.urlSession(session, task: task, willPerformHTTPRedirection: resp301, newRequest: reqToNet) { result in
            XCTAssertEqual(result?.httpMethod, "POST")
            XCTAssertEqual(result?.httpBody, body)
            exp301.fulfill()
        }

        // 302 to wenku8.net -> follow standard PRG (GET, no body)
        let resp302 = HTTPURLResponse(
            url: original.url!, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: nil
        )!
        let exp302 = expectation(description: "302 redirect")
        keeper.urlSession(session, task: task, willPerformHTTPRedirection: resp302, newRequest: reqToNet) { result in
            XCTAssertEqual(result?.httpMethod, "GET")
            XCTAssertNil(result?.httpBody)
            exp302.fulfill()
        }

        // 301 to external host -> do NOT replay credentials
        var reqExternal = URLRequest(url: URL(string: "https://evil.example.com/steal")!)
        reqExternal.httpMethod = "GET"
        let expExt = expectation(description: "external redirect")
        keeper.urlSession(session, task: task, willPerformHTTPRedirection: resp301, newRequest: reqExternal) { result in
            XCTAssertEqual(result?.httpMethod, "GET")
            XCTAssertNil(result?.httpBody)
            expExt.fulfill()
        }

        wait(for: [exp301, exp302, expExt], timeout: 2)
    }
}
