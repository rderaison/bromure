@testable import ACLinux
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing

/// URLSession.dataResendingBody: libcurl's "client read function EOF fail"
/// (a reused connection the server had closed, whose retry couldn't rewind
/// the body; seen against a load balancer with a short idle timeout) sends
/// the request once more; nothing else does.
@Suite("A request body libcurl couldn't resend", .serialized)
struct ResendBodyTests {
    /// Fails the first `failures` requests with `error`, then answers 200.
    final class Flaky: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) static var failures = 0
        nonisolated(unsafe) static var error: Error = URLError(.unknown)
        nonisolated(unsafe) static var seen = 0
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            Self.seen += 1
            if Self.seen <= Self.failures {
                client?.urlProtocol(self, didFailWithError: Self.error)
                return
            }
            let r = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!
            client?.urlProtocol(self, didReceive: r, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("{}".utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    static let eof = NSError(domain: NSURLErrorDomain, code: -1, userInfo: [
        NSLocalizedDescriptionKey: "client read function EOF fail, only 0/61 of needed bytes read"])

    func session(failures: Int, error: Error) -> URLSession {
        Flaky.failures = failures; Flaky.error = error; Flaky.seen = 0
        let c = URLSessionConfiguration.ephemeral
        c.protocolClasses = [Flaky.self]
        return URLSession(configuration: c)
    }

    func post() -> URLRequest {
        var r = URLRequest(url: URL(string: "https://bromure.io/api/v1/device-grants/token")!)
        r.httpMethod = "POST"; r.httpBody = Data(#"{"deviceCode":"dc"}"#.utf8)
        return r
    }

    @Test func theUnresentBodyIsSentOnceMore() async throws {
        let (_, resp) = try await session(failures: 1, error: Self.eof).dataResendingBody(for: post())
        #expect((resp as? HTTPURLResponse)?.statusCode == 200)
        #expect(Flaky.seen == 2)
    }

    @Test func onlyOnce() async throws {
        await #expect(throws: (any Error).self) { try await session(failures: 2, error: Self.eof).dataResendingBody(for: post()) }
        #expect(Flaky.seen == 2)
    }

    @Test func otherFailuresAndBodilessRequestsAreNotResent() async throws {
        await #expect(throws: (any Error).self) {
            try await session(failures: 1, error: URLError(.timedOut)).dataResendingBody(for: post())
        }
        #expect(Flaky.seen == 1)
        var get = post(); get.httpMethod = "GET"; get.httpBody = nil
        await #expect(throws: (any Error).self) { try await session(failures: 1, error: Self.eof).dataResendingBody(for: get) }
        #expect(Flaky.seen == 1)
    }
}
