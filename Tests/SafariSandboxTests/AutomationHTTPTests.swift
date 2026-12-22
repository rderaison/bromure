import Foundation
import Testing
@testable import SandboxEngine
@testable import BrowserBridges

@Suite("Automation HTTP")
struct AutomationHTTPTests {
    private func head(_ lines: String...) -> AutomationHTTP.Head? {
        AutomationHTTP.Head(Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8))
    }

    @Test("A port setting that isn't a port is none, not a crash")
    func ports() {
        for bad in [Int.min, -1, 0, 65536, 70000, .max] { #expect(AutomationHTTP.port(bad) == nil) }
        #expect(AutomationHTTP.port(9222) == 9222)
        #expect(AutomationHTTP.port(65535) == 65535)
    }

    @Test("A head is complete at its blank line, whatever follows and however it was split")
    func parse() throws {
        let bytes = Data("POST /sessions HTTP/1.1\r\nhost: localhost\r\nCONTENT-length:  9\r\nX-Note: é\r\n\r\n{\"é\":1}".utf8)
        let length = bytes.count - 8
        for end in 0..<length { #expect(AutomationHTTP.Head(bytes.prefix(end)) == nil) }
        let head = try #require(AutomationHTTP.Head(bytes))
        #expect(head.length == length)
        #expect(head.startLine == "POST /sessions HTTP/1.1")
        #expect(head["Host"] == "localhost")
        #expect(head.contentLength == 9)
        // A slice's indices don't start at zero.
        #expect(AutomationHTTP.Head((Data([1, 2]) + bytes).dropFirst(2))?.length == length)
    }

    @Test("Content-Length is a length or refused")
    func contentLength() {
        #expect(head("GET / HTTP/1.1")?.contentLength == 0)
        #expect(head("GET / HTTP/1.1", "Content-Length: -5")?.contentLength == nil)
        #expect(head("GET / HTTP/1.1", "Content-Length: many")?.contentLength == nil)
    }

    @Test("Programs may use the API, web pages may not")
    func whoMayAsk() throws {
        func allowed(host: String?, origin: String? = nil) -> Bool {
            var text = "POST /sessions HTTP/1.1\r\n"
            if let host { text += "Host: \(host)\r\n" }
            if let origin { text += "Origin: \(origin)\r\n" }
            return AutomationHTTP.Head(Data((text + "\r\n").utf8))?.isAllowed(ownName: "mac.corp.example") ?? false
        }
        for host in ["127.0.0.1:9222", "localhost:9222", "[::1]:9222", "192.168.1.4:9222", "my-mac.local:9222",
                     "my-mac", "host.docker.internal:9222", "Mac.corp.example:9222", nil] {
            #expect(allowed(host: host), "\(host ?? "none")")
        }
        #expect(!allowed(host: "127.0.0.1:9222", origin: "https://evil.example"))
        #expect(!allowed(host: "127.0.0.1:9222", origin: "null"))
        #expect(!allowed(host: "127.0.0.1:9222", origin: "http://127.0.0.1:8000"))
        // DNS rebinding: the page's origin is this very server, by its own name.
        #expect(!allowed(host: "rebind.evil.example:9222", origin: "http://rebind.evil.example:9222"))
        #expect(!allowed(host: "rebind.evil.example:9222"))
        #expect(!allowed(host: "127.0.0.1.evil.example"))
        // WebSocket clients that name the address they connect to.
        #expect(allowed(host: "192.168.1.4:9222", origin: "http://192.168.1.4:9222"))
        #expect(allowed(host: "127.0.0.1:9222", origin: "devtools://devtools"))
    }

    @Test("A request for Chromium keeps everything but its target, Host and Origin")
    func forwarded() throws {
        let request = try #require(head("GET /cdp/ID/devtools/page/1?x=1 HTTP/1.1", "HOST: 192.168.1.4:9222",
                                        "origin: http://192.168.1.4:9222", "upgrade: WebSocket", "Sec-WebSocket-Key: abc"))
        #expect(request.isWebSocketUpgrade)
        #expect(String(decoding: request.forwarded(to: "/devtools/page/1?x=1"), as: UTF8.self) ==
            "GET /devtools/page/1?x=1 HTTP/1.1\r\nHost: 127.0.0.1:9222\r\nupgrade: WebSocket\r\nSec-WebSocket-Key: abc\r\n\r\n")
    }

    @Test("A query value can't end early")
    func query() {
        #expect(AutomationHTTP.queryValue("a&b=c+d é/?") == "a%26b%3Dc%2Bd%20%C3%A9%2F%3F")
    }
}

@Suite("WebSocket frames")
struct WebSocketFrameTests {
    @Test("Frames of every length form survive a round trip", arguments: [0, 1, 125, 126, 65535, 65536, 200_000])
    func roundTrip(size: Int) throws {
        let payload = Data((0..<size).map { UInt8(truncatingIfNeeded: $0) })
        let bytes = WebSocketFrame(payload: payload).masked()
        let parsed = try #require(try WebSocketFrame.parse(bytes + Data([0x81])))
        #expect(parsed.frame.payload == payload)
        #expect(parsed.frame.opcode == 1)
        #expect(parsed.consumed == bytes.count)
        for part in [bytes.dropLast(), bytes.prefix(1)] {
            let partial = try WebSocketFrame.parse(part)
            #expect(partial == nil)
        }
    }

    @Test("A length the guest made up is refused before anything is read or kept")
    func badLengths() {
        func frame(_ length: UInt64) -> Data {
            Data([0x81, 127]) + withUnsafeBytes(of: length.bigEndian) { Data($0) }
        }
        for length in [UInt64.max, 1 << 63, UInt64(Int.max), UInt64(WebSocketFrame.maxPayload) + 1] {
            #expect(throws: WebSocketFrame.Malformed.self) { try WebSocketFrame.parse(frame(length)) }
        }
    }
}
