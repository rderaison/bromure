import Foundation
import Testing
@testable import bromure_ac

@Suite("Control server: requests and guest commands")
struct AutomationServerRequestTests {
    private func pair() -> (Int32, Int32) {
        var p: [Int32] = [0, 0]
        _ = socketpair(AF_UNIX, SOCK_STREAM, 0, &p)
        return (p[0], p[1])
    }

    private func outcome(_ o: ACAutomationServer.JSONExchangeOutcome) -> String {
        switch o {
        case .success: return "success"
        case .deadConnection: return "retry"
        case .protocolFailure: return "failed"
        }
    }

    @Test("a command that takes the guest agent down isn't sent again; one to a connection already closed is")
    func execRetry() {
        let (host, guest) = pair()
        Thread.detachNewThread {
            var b = [UInt8](repeating: 0, count: 4096)
            _ = read(guest, &b, b.count)   // the command arrived, and ran
            close(guest)
        }
        #expect(outcome(ACAutomationServer.exchangeJSON(fd: host, request: ["cmd": "reboot"])) == "failed")
        close(host)

        let (stale, gone) = pair()
        close(gone)
        #expect(outcome(ACAutomationServer.exchangeJSON(fd: stale, request: ["cmd": "true"])) == "retry")
        close(stale)
    }

    @Test("an ordinary exchange still answers")
    func execAnswers() {
        let (host, guest) = pair()
        Thread.detachNewThread {
            var b = [UInt8](repeating: 0, count: 4096)
            _ = read(guest, &b, b.count)
            let r = Array(#"{"exit_code":0}"#.utf8)
            _ = write(guest, [0, 0, 0, UInt8(r.count)] + r, 4 + r.count)
        }
        #expect(outcome(ACAutomationServer.exchangeJSON(fd: host, request: ["cmd": "true"])) == "success")
        close(host); close(guest)
    }

    @Test("a request whose body is short, or isn't a JSON object, is refused rather than run without it")
    func body() {
        let b = Array(#"{"action":"suspend"}"#.utf8)
        func parse(_ bytes: [UInt8], _ n: Int) -> [String: Any]? {
            ACAutomationServer.requestBody(bytes[...], contentLength: n)
        }
        #expect(parse(b, b.count)?["action"] as? String == "suspend")
        #expect(parse([], 0)?.isEmpty == true)
        #expect(parse(Array(b.dropLast(3)), b.count) == nil)
        #expect(parse([], b.count) == nil)
        #expect(parse(Array("suspend".utf8), 7) == nil)
        #expect(parse(b + Array("next".utf8), b.count)?["action"] as? String == "suspend")
    }

    @Test("over a socket: a cut or oversized body gets an error, a whole one its answer")
    func overASocket() async throws {
        let path = testTemp.path + "/ac-req-\(UUID().uuidString.prefix(8)).sock"
        let server = ACAutomationServer(unixSocketPath: path)
        server.start()
        defer { server.stop(); unlink(path) }
        func ask(_ request: String) -> String {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            defer { close(fd) }
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            withUnsafeMutableBytes(of: &addr.sun_path) { raw in
                path.utf8CString.withUnsafeBytes { raw.copyMemory(from: $0) }
            }
            let ok = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
            guard ok == 0 else { return "no connection" }
            _ = write(fd, request, request.utf8.count)
            shutdown(fd, SHUT_WR)
            var b = [UInt8](repeating: 0, count: 65_536)
            let n = read(fd, &b, b.count)
            return String(decoding: b.prefix(max(0, n)), as: UTF8.self).components(separatedBy: "\r\n").first ?? ""
        }
        for _ in 0..<50 where ask("GET /health HTTP/1.1\r\n\r\n") == "no connection" { try await Task.sleep(for: .milliseconds(50)) }
        #expect(ask("GET /health HTTP/1.1\r\n\r\n").contains(" 200 "))
        #expect(ask("DELETE /vms/x HTTP/1.1\r\nContent-Length: 20\r\n\r\n{\"action\"").contains(" 400 "))
        #expect(ask("DELETE /vms/x HTTP/1.1\r\nContent-Length: 99999999\r\n\r\n").contains(" 413 "))
        #expect(ask("DELETE /vms/x HTTP/1.1\r\nContent-Length: -1\r\n\r\n").contains(" 400 "))
    }

    @Test("a subscriber that comes back waits for a build instead of spinning")
    func feedWaits() async throws {
        let feed = StatePushFeed()
        feed.feedSubscribe(compact: false, build: { ["vms": [String]()] })
        #expect(feed.waitForFeed(after: 0, timeout: 10) > 0)
        feed.feedUnsubscribe(compact: false)
        try await Task.sleep(for: .milliseconds(1500))   // the producer left, and its build with it
        let t = Date()
        _ = feed.waitForFeed(after: 0, timeout: 0.3)
        #expect(Date().timeIntervalSince(t) > 0.25)
    }
}
