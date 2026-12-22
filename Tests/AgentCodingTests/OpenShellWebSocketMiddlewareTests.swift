import Foundation
import Testing
import SandboxEngine
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

@Suite("OpenShell WebSocket text gating + middleware")
struct OpenShellWebSocketMiddlewareTests {
    /// A masked client frame.
    private func frame(opcode: UInt8, _ payload: String, fin: Bool = true) -> Data {
        let p = Array(payload.utf8)
        var f: [UInt8] = [(fin ? 0x80 : 0) | opcode]
        if p.count < 126 { f.append(0x80 | UInt8(p.count)) }
        else { f.append(0x80 | 126); f.append(UInt8(p.count >> 8)); f.append(UInt8(p.count & 0xFF)) }
        let mask: [UInt8] = [1, 2, 3, 4]
        f += mask
        f += p.enumerated().map { $0.element ^ mask[$0.offset % 4] }
        return Data(f)
    }

    /// Feed `stream` in awkward 7-byte slices (headers and payloads straddle chunks).
    private func run(_ inspector: OpenShellWebSocket.ClientStream, _ stream: Data) -> (Data, Bool) {
        var forwarded = Data(), stopped = false
        var i = stream.startIndex
        while i < stream.endIndex, !stopped {
            let end = min(i + 7, stream.endIndex)
            let (fwd, stop) = inspector.feed(stream.subdata(in: i..<end))
            forwarded.append(fwd); stopped = stop; i = end
        }
        return (forwarded, stopped)
    }

    @Test("The inspector forwards binary (no verdict asked) / control frames, judges each text message, cuts at a denied one")
    func inspector() {
        let ping = frame(opcode: 0x9, "hi")
        let bin = frame(opcode: 0x2, String(repeating: "b", count: 300))
        let ok = frame(opcode: 0x1, "hello")
        // A fragmented text message with a ping between its fragments.
        let frag = frame(opcode: 0x1, "sec", fin: false) + frame(opcode: 0x9, "p") + frame(opcode: 0x0, "ret")
        let i = OpenShellWebSocket.ClientStream(compression: false) { $0 == "secret" ? .deny("nope") : .allow }
        let (forwarded, stopped) = run(i, ping + bin + ok + frag + frame(opcode: 0x2, "after"))
        #expect(stopped)
        #expect(i.closeReason == "nope")
        #expect(forwarded.starts(with: ping + bin + ok))
        #expect(forwarded.range(of: frame(opcode: 0x1, "sec", fin: false)) == nil)   // held, never forwarded
    }

    @Test("A binary message is judged once, at its first frame: a denial cuts before any of it goes, an allowed or audited one streams")
    func binaryJudged() {
        let ok = frame(opcode: 0x1, "hello")
        let bin = frame(opcode: 0x2, String(repeating: "b", count: 300))
        // A fragmented binary message with a ping between its fragments.
        let fragBin = frame(opcode: 0x2, "ab", fin: false) + frame(opcode: 0x9, "p") + frame(opcode: 0x0, "cd")
        var asked = 0
        let allow = OpenShellWebSocket.ClientStream(compression: false, decide: { _ in .allow },
                                                    decideBinary: { asked += 1; return .allow })
        let (fwd, stop) = run(allow, ok + bin + fragBin)
        #expect(!stop && fwd == ok + bin + fragBin)
        #expect(asked == 2, "once per message, not per frame")

        let audit = OpenShellWebSocket.ClientStream(compression: false, decide: { _ in .allow },
                                                    decideBinary: { .audit("logged") })
        let (afwd, astop) = run(audit, bin)
        #expect(!astop && afwd == bin, "an audit forwards")

        let deny = OpenShellWebSocket.ClientStream(compression: false, decide: { _ in .allow },
                                                   decideBinary: { .deny("binary_denied") })
        let (dfwd, dstop) = run(deny, ok + bin + ok)
        #expect(dstop && deny.closeReason == "binary_denied" && deny.closeCode == 1008)
        #expect(dfwd == ok, "nothing of the binary message, nor after it, went")

        // A gate without a binary verdict passes them (no OpenShell route).
        let plain = OpenShellWebSocket.ClientStream(compression: false) { _ in .allow }
        #expect(run(plain, bin + fragBin) == (bin + fragBin, false))
    }

    static func wsPolicy(_ endpoint: String, host: String = "ws.example") throws -> OpenShellPolicy {
        try OpenShellPolicy.parse("""
        version: 1
        network_policies:
          ws:
            endpoints:
              - host: \(host)
                port: 443
                protocol: websocket
        """ + endpoint.split(separator: "\n").map { "\n        " + $0 }.joined())
    }

    @Test("WEBSOCKET_BINARY: the read-write preset takes it, read-only and a text-only rule don't, a GraphQL route never, audit audits")
    func binaryPolicy() throws {
        func binary(_ p: OpenShellPolicy, host: String = "ws.example") -> OpenShellWebSocket.MessageVerdict {
            p.websocketBinaryDecision(host: host, port: 443, target: "/socket")
        }
        let rw = try Self.wsPolicy("enforcement: enforce\naccess: read-write")
        #expect(binary(rw) == .allow)
        guard case .deny = binary(try Self.wsPolicy("enforcement: enforce\naccess: read-only")) else {
            Issue.record("read-only took a binary message"); return
        }
        let textOnly = try Self.wsPolicy("""
        enforcement: enforce
        rules:
          - allow: { method: GET, path: "/socket" }
          - allow: { method: WEBSOCKET_TEXT, path: "/socket" }
        """)
        guard case .deny(let why) = binary(textOnly) else { Issue.record("a text-only route took a binary message"); return }
        #expect(why.contains("WEBSOCKET_BINARY"), "\(why)")
        #expect(textOnly.websocketMessageDecision(host: "ws.example", port: 443, target: "/socket", text: "hi") == .allow)
        let both = try Self.wsPolicy("""
        enforcement: enforce
        rules:
          - allow: { method: GET, path: "/socket" }
          - allow: { method: WEBSOCKET_BINARY, path: "/socket" }
        """)
        #expect(binary(both) == .allow)
        let audited = try Self.wsPolicy("""
        enforcement: audit
        rules:
          - allow: { method: GET, path: "/socket" }
        """)
        guard case .audit = binary(audited) else { Issue.record("audit enforcement didn't audit"); return }
        let gql = try Self.wsPolicy("""
        enforcement: audit
        rules:
          - allow: { method: GET, path: "/socket" }
          - allow: { operation_type: query }
        """)
        guard case .deny(let gwhy) = binary(gql) else { Issue.record("a GraphQL route took a binary message"); return }
        #expect(gwhy.contains("graphql_ws"), "even under audit: \(gwhy)")
        #expect(binary(textOnly, host: "elsewhere.example") == .allow, "no route: not judged")
    }

    @Test("Protocol violations end the session: unmasked frames, fragmented control, stray continuation")
    func protocolViolations() {
        let unmasked = Data([0x81, 0x02]) + Data("hi".utf8)
        for bad in [unmasked, frame(opcode: 0x9, "x", fin: false), frame(opcode: 0x0, "x"), frame(opcode: 0x3, "x")] {
            let i = OpenShellWebSocket.ClientStream(compression: false) { _ in .allow }
            #expect(run(i, bad).1)
        }
    }

    @Test("A compressed text message is inflated before it's judged")
    func compressed() throws {
        let text = Data("please inflate me please inflate me".utf8)
        // Raw DEFLATE, the platform's codec (Compression.framework / zlib).
        let deflated = try #require(NPMRegistryTransforms.deflateRaw(text))
        // A masked text frame with RSV1 set.
        let mask: [UInt8] = [9, 8, 7, 6]
        var f = Data([0xC1, 0x80 | UInt8(deflated.count)]) + Data(mask)
        f += Data(deflated.enumerated().map { $0.element ^ mask[$0.offset % 4] })
        var seen: String?
        let i = OpenShellWebSocket.ClientStream(compression: true) { seen = $0; return .allow }
        let (fwd, stop) = run(i, f)
        #expect(!stop)
        #expect(fwd == f)
        #expect(seen == String(data: text, encoding: .utf8))
        // Without negotiated compression, RSV1 is a protocol error.
        #expect(run(OpenShellWebSocket.ClientStream(compression: false) { _ in .allow }, f).1)
    }

    /// A masked frame of any size, RSV1 as given.
    private func bigFrame(opcode: UInt8, _ p: Data, fin: Bool, rsv1: Bool = false) -> Data {
        var f: [UInt8] = [(fin ? 0x80 : 0) | (rsv1 ? 0x40 : 0) | opcode]
        if p.count < 126 { f.append(0x80 | UInt8(p.count)) }
        else if p.count <= 0xFFFF { f += [0x80 | 126, UInt8(p.count >> 8), UInt8(p.count & 0xFF)] }
        else { f.append(0x80 | 127); for k in (0..<8).reversed() { f.append(UInt8((UInt64(p.count) >> (8 * UInt64(k))) & 0xFF)) } }
        let mask: [UInt8] = [5, 6, 7, 8]
        f += mask
        var body = [UInt8](p)
        for i in body.indices { body[i] ^= mask[i & 3] }
        return Data(f) + Data(body)
    }

    @Test("A compressed fragmented message is bounded while it's assembled (1009)")
    func compressedAccumulationIsCapped() {
        var judged = false
        let i = OpenShellWebSocket.ClientStream(compression: true) { _ in judged = true; return .allow }
        let piece = Data(repeating: 0x41, count: OpenShellWebSocket.maxTextMessageBytes)
        var stopped = false
        var frames = 0
        // A compressed start, then continuations, none final.
        var (fwd, stop) = i.feed(bigFrame(opcode: 0x1, piece, fin: false, rsv1: true))
        frames += 1
        while !stop, frames < 10 {
            (fwd, stop) = i.feed(bigFrame(opcode: 0x0, piece, fin: false))
            frames += 1
        }
        stopped = stop
        #expect(stopped, "refused before the 10th frame")
        #expect(frames * piece.count > OpenShellWebSocket.maxRawFramePayloadBytes)
        #expect(frames * piece.count <= OpenShellWebSocket.maxRawFramePayloadBytes + piece.count, "at the cap, not later")
        #expect(fwd.isEmpty && !judged, "nothing of it went on")
        #expect(i.closeCode == 1009 && i.closeReason?.contains("compressed text message exceeds") == true)
        let close = OpenShellWebSocket.policyCloseFrame(reason: i.closeReason ?? "", code: i.closeCode)
        #expect(close[close.startIndex + 2] == 0x03 && close[close.startIndex + 3] == 0xF1, "1009 on the wire")
    }

    @Test("Endless empty continuations are stopped: their frames are held too")
    func emptyFragmentsAreCapped() {
        let i = OpenShellWebSocket.ClientStream(compression: false) { _ in .allow }
        _ = i.feed(bigFrame(opcode: 0x1, Data("a".utf8), fin: false))
        // 6 bytes each, in pieces of 1 MB.
        let one = bigFrame(opcode: 0x0, Data(), fin: false)
        let piece = Data(repeatElement([UInt8](one), count: (1 << 20) / one.count).joined())
        var stop = false, fed = 0
        while !stop, fed < 40 { stop = i.feed(piece).1; fed += 1 }
        #expect(stop && i.closeCode == 1009)
    }

    @Test("permessage-deflate: a final block may end a message; data after it, or a corrupt stream, is refused")
    func deflateEndsAndLeftovers() throws {
        let text = Data("judge me".utf8)
        func judge(_ payload: Data) -> (stop: Bool, seen: String?) {
            var seen: String?
            let i = OpenShellWebSocket.ClientStream(compression: true) { seen = $0; return .allow }
            return (i.feed(bigFrame(opcode: 0x1, payload, fin: true, rsv1: true)).stop, seen)
        }
        // The usual form: a non-final stored block, then the sync flush (an
        // empty stored block) with its LEN/NLEN (00 00 ff ff) stripped, which
        // leaves that block's header byte.
        let n = UInt16(text.count)
        let stored = Data([0x00, UInt8(n & 0xFF), UInt8(n >> 8), UInt8(~n & 0xFF), UInt8(~n >> 8)]) + text + Data([0x00])
        #expect(judge(stored) == (false, "judge me"))
        // Ending with its own final block (RFC 7692 7.2.3.4).
        let final = try #require(NPMRegistryTransforms.deflateRaw(text))
        #expect(judge(final) == (false, "judge me"))
        // Bytes after that final block: not part of the message.
        #expect(judge(final + Data([0x41, 0x42])).stop)
        // A stream that breaks mid-way: nothing partial is judged or passed.
        #expect(judge(Data([0x07, 0xff, 0xff, 0x00])).stop)
    }

    @Test("A middleware rewrite is re-judged and forwarded as a fresh uncompressed frame")
    func middlewareRewrite() {
        let msg = frame(opcode: 0x1, #"{"k":"sk-abcdefghijklmnop1234"}"#)
        var judged: [String] = []
        let i = OpenShellWebSocket.ClientStream(compression: false, decide: { judged.append($0); return .allow },
            transform: { t in
                guard let (d, _) = OpenShellPolicy.regexRedact(Data(t.utf8)) else { return .unchanged }
                return .replaced(String(decoding: d, as: UTF8.self))
            })
        let (fwd, stop) = run(i, msg)
        #expect(!stop)
        #expect(judged == [#"{"k":"sk-abcdefghijklmnop1234"}"#, #"{"k":"[REDACTED]"}"#])
        // Unmask what was forwarded.
        let b = [UInt8](fwd)
        #expect(b[0] == 0x81)                                   // FIN text, no RSV1
        let key = Array(b[2..<6])                               // short frame: 2-byte header + mask
        let text = String(decoding: b[6...].enumerated().map { $0.element ^ key[$0.offset & 3] }, as: UTF8.self)
        #expect(text == #"{"k":"[REDACTED]"}"#)
    }

    @Test("A failing middleware: fail-open forwards unchanged, fail-closed ends the session")
    func middlewareFailure() {
        let msg = frame(opcode: 0x1, "hello")
        let open = OpenShellWebSocket.ClientStream(compression: false, decide: { _ in .allow },
                                                   transform: { _ in .failed("boom", failOpen: true) })
        #expect(run(open, msg) == (msg, false))
        let closed = OpenShellWebSocket.ClientStream(compression: false, decide: { _ in .allow },
                                                     transform: { _ in .failed("boom", failOpen: false) })
        #expect(run(closed, msg).1)
        #expect(closed.closeReason == "middleware_failed: boom")
    }

    @Test("openshell/regex as a chain entry: capacity and UTF-8 are middleware failures")
    func regexMiddlewareOutcomes() {
        #expect(OpenShellPolicy.regexMiddleware(Data("no secrets".utf8)) == .unchanged)
        #expect(OpenShellPolicy.regexMiddleware(Data([0xff, 0xfe])) == .failed("openshell/regex requires UTF-8 request bodies"))
        #expect(OpenShellPolicy.regexMiddleware(Data(count: 256 * 1024 + 1)) == .failed("request_body_over_capacity"))
        if case .rewritten(let d, let n) = OpenShellPolicy.regexMiddleware(Data("a sk-abcdefghijklmnopq b sk-0123456789abcdefXY".utf8)) {
            #expect(n == 2)
            #expect(String(decoding: d, as: UTF8.self) == "a [REDACTED] b [REDACTED]")
        } else { Issue.record("expected a rewrite") }
    }

    @Test("permessage-deflate: only offered without client context takeover")
    func extensionOffer() throws {
        let r = OpenShellWebSocket.rewrittenExtensionOffer
        #expect(try r(["permessage-deflate; client_max_window_bits"]).get() == nil)
        #expect(try r(["permessage-deflate; client_no_context_takeover"]).get() == "permessage-deflate; client_no_context_takeover")
        #expect(try r(["x-foo, permessage-deflate; client_no_context_takeover; server_no_context_takeover"]).get()
                == "permessage-deflate; client_no_context_takeover; server_no_context_takeover")
        #expect(throws: OpenShellHTTP.Rejection.self) { try r(["permessage-deflate; ;"]).get() }
    }

    @Test("WebSocket presets and WEBSOCKET_TEXT rules decide each client text message")
    func textDecision() throws {
        let p = try OpenShellPolicy.parse("""
        version: 1
        network_policies:
          rt:
            endpoints:
              - { host: ro.example.com, port: 443, protocol: websocket, enforcement: enforce, access: read-only }
              - { host: rw.example.com, port: 443, protocol: websocket, enforcement: enforce, access: read-write }
              - host: rules.example.com
                port: 443
                protocol: websocket
                enforcement: enforce
                rules:
                  - allow: { method: GET, path: "/v1/**" }
                  - allow: { method: WEBSOCKET_TEXT, path: /v1/realtime }
          plain:
            endpoints: [{ host: rest.example.com, port: 443, protocol: rest, access: full }]
        """)
        let d = { (h: String, t: String) in p.websocketMessageDecision(host: h, port: 443, target: t, text: "{}") }
        #expect(p.evaluateRequest(host: "ro.example.com", port: 443, method: "GET", target: "/ws") == .allow)
        if case .allow = d("ro.example.com", "/ws") { Issue.record("read-only must not allow client text") }
        #expect(d("rw.example.com", "/ws") == .allow)
        #expect(d("rules.example.com", "/v1/realtime") == .allow)
        if case .allow = d("rules.example.com", "/v1/other") { Issue.record("text outside the WEBSOCKET_TEXT path must be blocked") }
        #expect(d("rest.example.com", "/x") == .allow)        // not a WebSocket route: not inspected
    }

    @Test("openshell/regex redacts sk- tokens but keeps Bromure placeholders")
    func regex() throws {
        let body = Data(#"{"a":"sk-abcdefghijklmnop1234","b":"sk-ant-api03-brm-KEEPKEEPKEEPKEEP"}"#.utf8)
        let (out, n) = try #require(OpenShellPolicy.regexRedact(body, keep: { $0.contains("-brm-") }))
        #expect(n == 1)
        let s = String(decoding: out, as: UTF8.self)
        #expect(s.contains("[REDACTED]"))
        #expect(s.contains("sk-ant-api03-brm-KEEPKEEPKEEPKEEP"))
        #expect(OpenShellPolicy.regexRedact(Data("nothing here".utf8)) == nil)
    }

    @Test("Middleware selection, validation, and body replacement")
    func middlewareConfig() throws {
        let p = try OpenShellPolicy.parse("""
        version: 1
        network_middlewares:
          redact:
            middleware: openshell/regex
            order: 10
            endpoints: { include: ["*.example.com"], exclude: [trusted.example.com] }
          guard:
            middleware: content-guard
            order: 20
            on_error: fail_open
            endpoints: { include: [api.example.com] }
        """)
        #expect(p.middlewares(for: "api.example.com").map(\.key) == ["redact", "guard"])
        #expect(p.middlewares(for: "trusted.example.com").isEmpty)
        #expect(p.warnings.contains { $0.contains("content-guard") })
        #expect(throws: OpenShellPolicy.ParseError.self) {
            try OpenShellPolicy.parse("""
            version: 1
            network_policies:
              s:
                endpoints: [{ host: smtp.example.com, port: 465, tls: skip }]
            network_middlewares:
              g:
                middleware: content-guard
                endpoints: { include: [smtp.example.com] }
            """)
        }
        let req = Data("POST /x HTTP/1.1\r\nHost: a\r\nContent-Length: 3\r\n\r\nabc".utf8)
        let out = String(decoding: ProxyPolicy.replacingBody(of: req, with: Data("hello".utf8)), as: UTF8.self)
        #expect(out.hasSuffix("Content-Length: 5\r\n\r\nhello"))
        #expect(!out.contains("Content-Length: 3"))
    }
}
