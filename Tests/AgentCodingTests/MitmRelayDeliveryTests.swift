import Foundation
import Testing
@testable import bromure_ac

/// What the proxy does between the upstream's answer and the guest.
@Suite("MITM relay delivery", .serialized)
struct MitmRelayDeliveryTests {
    @Test("Each cookie gets its own Set-Cookie line back")
    func cookies() {
        let joined = "a=1; Expires=Wed, 21 Oct 2026 07:28:00 GMT; Path=/, b=2; HttpOnly,c=x=y"
        #expect(mitmHeaderLines("Set-Cookie", joined)
            == "Set-Cookie: a=1; Expires=Wed, 21 Oct 2026 07:28:00 GMT; Path=/\r\nSet-Cookie: b=2; HttpOnly\r\nSet-Cookie: c=x=y\r\n")
        #expect(mitmHeaderLines("set-cookie", "a=1") == "set-cookie: a=1\r\n")
        #expect(mitmHeaderLines("Vary", "a=1, b=2") == "Vary: a=1, b=2\r\n")
    }

    @Test("A followed redirect never drops to http nor carries credentials to another host")
    func redirects() {
        let origin = URL(string: "https://registry.example.com/a")
        func next(_ url: String) -> URLRequest {
            var r = URLRequest(url: URL(string: url)!)
            r.setValue("secret", forHTTPHeaderField: "X-Api-Key")
            r.setValue("*/*", forHTTPHeaderField: "Accept")
            return r
        }
        #expect(ClientCertChallengeDelegate.followable(next("http://registry.example.com/b"), from: origin) == nil)
        let same = ClientCertChallengeDelegate.followable(next("https://registry.example.com/b"), from: origin)
        #expect(same?.value(forHTTPHeaderField: "X-Api-Key") == "secret")
        let other = ClientCertChallengeDelegate.followable(next("https://cdn.example.net/b"), from: origin)
        #expect(other?.value(forHTTPHeaderField: "X-Api-Key") == nil)
        #expect(other?.value(forHTTPHeaderField: "Accept") == "*/*")
    }

    /// A server on loopback that answers one request with `total` bytes, as
    /// fast as they're taken; `sent` is how many were.
    private final class Firehose: @unchecked Sendable {
        let port: UInt16
        private let fd: Int32
        private let lock = NSLock()
        private var _sent = 0
        var sent: Int { lock.lock(); defer { lock.unlock() }; return _sent }

        init(total: Int) {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_addr.s_addr = UInt32(INADDR_LOOPBACK).bigEndian
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            withUnsafeMutablePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    precondition(bind(fd, $0, len) == 0 && listen(fd, 1) == 0)
                    getsockname(fd, $0, &len)
                }
            }
            self.fd = fd
            port = UInt16(bigEndian: addr.sin_port)
            Thread.detachNewThread { [self] in
                let c = accept(fd, nil, nil)
                guard c >= 0 else { return }
                var one: Int32 = 1
                setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                var buf = [UInt8](repeating: 0x61, count: 65536)
                _ = read(c, &buf, buf.count)
                buf = [UInt8](repeating: 0x61, count: 65536)
                let head = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: \(total)\r\n\r\n"
                _ = write(c, head, head.utf8.count)
                var left = total
                while left > 0 {
                    let n = write(c, buf, min(left, buf.count))
                    if n <= 0 { break }
                    left -= n
                    lock.lock(); _sent += n; lock.unlock()
                }
                close(c)
            }
        }
        func stop() { close(fd) }
    }

    private final class Receiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        let flow: RelayFlowControl
        private let lock = NSLock()
        private var _held = 0, _total = 0, _done = false
        var held: Int { lock.lock(); defer { lock.unlock() }; return _held }
        var total: Int { lock.lock(); defer { lock.unlock() }; return _total }
        var done: Bool { lock.lock(); defer { lock.unlock() }; return _done }
        init(_ f: RelayFlowControl) { flow = f }
        func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            lock.lock(); _held += data.count; _total += data.count; lock.unlock()
            flow.received(data.count)
        }
        func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            lock.lock(); _done = true; lock.unlock()
        }
        func drain() { lock.lock(); let n = _held; _held = 0; lock.unlock(); flow.forwarded(n) }
    }

    @Test("A guest that stops reading stops the upstream, and gets everything once it resumes")
    func backpressure() async throws {
        let total = 256 * 1024 * 1024
        let server = Firehose(total: total)
        defer { server.stop() }
        let session = URLSession(configuration: .ephemeral)
        let flow = RelayFlowControl()
        defer { flow.end(); session.invalidateAndCancel() }
        let receiver = Receiver(flow)
        let task = session.dataTask(with: URL(string: "http://127.0.0.1:\(server.port)/")!)
        task.delegate = receiver
        task.resume()
        // Nothing is forwarded: it must settle far short of the whole.
        var last = -1
        for _ in 0..<100 {
            try await Task.sleep(for: .milliseconds(200))
            if receiver.total > RelayFlowControl.high, receiver.total == last { break }
            last = receiver.total
        }
        #expect(receiver.held < 64 * 1024 * 1024, "held \(receiver.held)")
        #expect(server.sent < 96 * 1024 * 1024, "sent \(server.sent)")
        for _ in 0..<3000 where !receiver.done {
            receiver.drain()
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(receiver.total == total)
    }

    @Test("A response held in memory has a limit")
    func collectingLimit() async throws {
        for (limit, fits) in [(1_000_000, false), (4_000_000, true)] {
            let server = Firehose(total: 3_000_000)
            defer { server.stop() }
            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }
            let request = URLRequest(url: URL(string: "http://127.0.0.1:\(server.port)/")!)
            let result = try? await CollectingRelayDelegate.fetch(request, session: session, limit: limit)
            #expect((result?.0.count == 3_000_000) == fits)
            #expect((result?.1?.statusCode == 200) == fits)
        }
    }

    @Test("A TLS peer that says nothing is given up on")
    func silentHandshake() throws {
        var fds: [Int32] = [0, 0]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        defer { close(fds[0]); close(fds[1]) }
        var tv = timeval(tv_sec: 0, tv_usec: 100_000)
        setsockopt(fds[0], SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let stream = try TLSClientStream(fd: fds[0], peerName: "example.com")
        let start = Date()
        #expect(throws: (any Error).self) { try stream.handshake(timeout: 0.5) }
        #expect(Date().timeIntervalSince(start) < 5)
    }
}
