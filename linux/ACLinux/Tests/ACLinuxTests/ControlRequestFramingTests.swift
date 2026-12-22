import Foundation
import Testing
@testable import ACLinux

/// A control request whose body didn't come whole, or can't be framed, isn't
/// run without it (macOS 2b826d701): a `suspend` cut short would shut the VM
/// down. And a state subscriber coming back while no build is held waits
/// for one instead of spinning.
@Suite("Control requests: framing and body")
struct ControlRequestFramingTests {
    @Test func theBodyIsAJSONObjectOrNothing() {
        #expect(ControlConnection.requestBody([], contentLength: 0) == .object([:]))
        #expect(ControlConnection.requestBody(Array(#"{"a":1}"#.utf8), contentLength: 7) != nil)
        #expect(ControlConnection.requestBody(Array(#"{"a":1"#.utf8), contentLength: 7) == nil, "short")
        #expect(ControlConnection.requestBody(Array("[1]".utf8), contentLength: 3) == nil, "not an object")
        #expect(ControlConnection.requestBody(Array("nope".utf8), contentLength: 4) == nil)
        #expect(ControlServer.httpStatusText(413) == "Content Too Large")
    }

    /// Raw bytes to the socket, the reply's status line back.
    static func status(_ path: String, _ raw: String) throws -> String {
        let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        defer { close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { p in
            for (i, b) in path.utf8.enumerated() { p[i] = b }
        }
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        try #require(ok == 0)
        #expect(ControlClient.writeAll(fd, Data(raw.utf8)))
        shutdown(fd, Int32(SHUT_WR))
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true { let n = read(fd, &buf, buf.count); if n <= 0 { break }; out.append(contentsOf: buf[0..<n]) }
        return String(decoding: out, as: UTF8.self).components(separatedBy: "\r\n").first ?? ""
    }

    @Test func aRequestThatCantBeFramedIsNotRun() async throws {
        let path = NSTemporaryDirectory() + "acl-cf-\(UInt32.random(in: 0...UInt32.max)).sock"
        let ran = RanBox()
        let server = try await ControlServer.start(path: path) { req in
            ran.add(req.path)
            return ControlResponse(200, .object([:]))
        }
        defer { Task { await server.close() } }
        #expect(try Self.status(path, "POST /a HTTP/1.1\r\nContent-Length: x\r\n\r\n{}").hasPrefix("HTTP/1.1 400"))
        #expect(try Self.status(path, "POST /b HTTP/1.1\r\nContent-Length: -2\r\n\r\n").hasPrefix("HTTP/1.1 400"))
        #expect(try Self.status(path, "POST /c HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n2\r\n{}\r\n0\r\n\r\n").hasPrefix("HTTP/1.1 400"))
        #expect(try Self.status(path, "POST /d HTTP/1.1\r\nContent-Length: \(32 << 20)\r\n\r\n").hasPrefix("HTTP/1.1 413"))
        #expect(try Self.status(path, "POST /e HTTP/1.1\r\nContent-Length: 3\r\n\r\n[1]").hasPrefix("HTTP/1.1 400"))
        // Cut short: the client's EOF ends it, unanswered and not run.
        #expect(try Self.status(path, "POST /f HTTP/1.1\r\nContent-Length: 20\r\n\r\n{\"a\":").isEmpty)
        #expect(try Self.status(path, "POST /ok HTTP/1.1\r\nContent-Length: 2\r\n\r\n{}").hasPrefix("HTTP/1.1 200"))
        #expect(try Self.status(path, "GET /ok2 HTTP/1.1\r\n\r\n").hasPrefix("HTTP/1.1 200"))
        #expect(ran.paths == ["/ok", "/ok2"])
    }

    @Test func aSubscriberWaitsForABuildWhenNoneIsHeld() async {
        let feed = StateFeed()
        // A first subscriber's build, then it goes: the change count stays, the build doesn't.
        feed.subscribe { .object(["a": .number(1)]) }
        let first = await feed.wait(after: 0, timeout: .seconds(5))
        #expect(first >= 1)
        feed.unsubscribe()
        try? await Task.sleep(for: .milliseconds(700))   // the producer sees no one and drops its build
        #expect(feed.wholeFrame() == nil)
        // Nothing held and no producer: waiting for "past 0" isn't answered at once.
        let started = ContinuousClock.now
        _ = await feed.wait(after: 0, timeout: .milliseconds(300))
        #expect(ContinuousClock.now - started >= .milliseconds(250))
    }
}

final class RanBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _paths: [String] = []
    func add(_ p: String) { lock.lock(); _paths.append(p); lock.unlock() }
    var paths: [String] { lock.lock(); defer { lock.unlock() }; return _paths }
}
