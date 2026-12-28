import Foundation
import NIOCore
import NIOEmbedded
import Testing
@testable import ACLinux

/// Task budgets on the Linux proxy (macOS: driveTLS's spend steps,
/// relayUpstream's spendTap, WSContentGuard's counting): the turn past a
/// budget gets the 402 and isn't forwarded, a reply is counted off the raw
/// bytes as they go by, a big body is read for its conversation, and Codex's
/// socket is counted and held the same way.
@Suite("Budgets on the Linux proxy", .serialized)
struct MitmSpendLinuxTests {
    static let budgetTask = UUID()

    /// $15 a million output tokens (Opus): 100 000 of them spend $1.50.
    static func reply(output: Int) -> ModelUsageMeter {
        var m = ModelUsageMeter()
        m.feed(Data(#"{"model":"claude-opus-5-6","usage":{"input_tokens":0,"output_tokens":\#(output)}}"#.utf8))
        m.finish()
        return m
    }

    static func proxy(_ dir: String) throws -> MitmProxy {
        let p = try MitmProxy(caDirectory: URL(fileURLWithPath: dir + "/mitm", isDirectory: true))
        p.spendLedger = ModelSpendLedger(file: nil)
        return p
    }

    static func turn(_ session: String?, body: String = #"{"model":"claude-opus-5-6","messages":[]}"#) -> Data {
        let id = session.map { "x-claude-code-session-id: \($0)\r\n" } ?? ""
        return Data("POST /v1/messages HTTP/1.1\r\nHost: api.anthropic.com\r\n\(id)Content-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)".utf8)
    }

    @Test func theTurnPastItsBudgetIsAnsweredHereAndAnotherGoesCounted() async throws {
        let dir = try shortTempDir(); defer { try? FileManager.default.removeItem(atPath: dir) }
        let proxy = try Self.proxy(dir)
        let pid = UUID()
        proxy.spendLedger.setBudgets([Self.budgetTask: .init(profileID: pid, conversations: ["aaaa-1111"], dollars: 1)])
        var trace: RequestReader.Trace?
        // Under the budget: forwarded, counted, its reply asked for plain.
        let first = await RequestReader.rewrite(Self.turn("AAAA-1111"), proxy: proxy, profileID: pid, host: "api.anthropic.com",
                                                port: 443, tls: true, session: proxy.strictSession(of: pid), trace: &trace)
        guard case .forward(let out, _, _, _, _, _, _, _, _, _, _, _, _, let spend) = first else { Issue.record("\(first)"); return }
        #expect(spend == "aaaa-1111")
        #expect(String(decoding: out, as: UTF8.self).lowercased().contains("accept-encoding: identity"))
        proxy.spendLedger.record(Self.reply(output: 100_000), profileID: pid, conversation: spend)
        // Past it: the 402, never forwarded.
        let second = await RequestReader.rewrite(Self.turn("aaaa-1111"), proxy: proxy, profileID: pid, host: "api.anthropic.com",
                                                 port: 443, tls: true, session: proxy.strictSession(of: pid), trace: &trace)
        guard case .answer(let refusal) = second else { Issue.record("went: \(second)"); return }
        let text = String(decoding: refusal, as: UTF8.self)
        #expect(text.hasPrefix("HTTP/1.1 402 ") && text.contains("bromure_budget_used_up"), "\(text)")
        // Another conversation, the same workspace: not this task's.
        let other = await RequestReader.rewrite(Self.turn("bbbb-2222"), proxy: proxy, profileID: pid, host: "api.anthropic.com",
                                                port: 443, tls: true, session: proxy.strictSession(of: pid), trace: &trace)
        guard case .forward = other else { Issue.record("\(other)"); return }
        // A streamed body's head, its conversation read from the held body.
        let head = Data("POST /v1/messages HTTP/1.1\r\nHost: api.anthropic.com\r\nContent-Length: 99999999\r\n\r\n".utf8)
        let streamed = await RequestReader.rewrite(head, proxy: proxy, profileID: pid, host: "api.anthropic.com", port: 443,
                                                   tls: true, session: proxy.strictSession(of: pid), trace: &trace,
                                                   spooled: true, spendConversation: "aaaa-1111")
        guard case .answer = streamed else { Issue.record("a held body went past its budget: \(streamed)"); return }
        // Not a model provider, or not a POST: never counted.
        let elsewhere = await RequestReader.rewrite(Self.turn("aaaa-1111"), proxy: proxy, profileID: pid, host: "api.example.test",
                                                    port: 443, tls: true, session: proxy.strictSession(of: pid), trace: &trace)
        guard case .forward(_, _, _, _, _, _, _, _, _, _, _, _, _, nil) = elsewhere else { Issue.record("\(elsewhere)"); return }
    }

    @Test func onlyWhatCanBeAModelTurnIsHeld() {
        func head(_ extra: String, path: String = "/v1/responses") -> Data {
            Data("POST \(path) HTTP/1.1\r\nHost: api.openai.com\r\n\(extra)\r\n".utf8)
        }
        let json = head("Content-Type: application/json\r\nTransfer-Encoding: chunked\r\n")
        #expect(RequestReader.spendNeedsBody(json, host: "api.openai.com", length: nil))
        #expect(RequestReader.spendNeedsBody(head("Content-Type: application/json; charset=utf-8\r\n"), host: "api.openai.com", length: 9 << 20))
        #expect(!RequestReader.spendNeedsBody(json, host: "registry.example.test", length: nil), "not a model provider")
        #expect(!RequestReader.spendNeedsBody(head("x-claude-code-session-id: aaaa-1111\r\nContent-Type: application/json\r\n"),
                                              host: "api.openai.com", length: 9 << 20), "the head names it")
        // An upload is never a turn: it streams at once.
        #expect(!RequestReader.spendNeedsBody(head("Content-Type: multipart/form-data; boundary=x\r\n", path: "/v1/files"),
                                              host: "api.openai.com", length: 9 << 20))
        #expect(!RequestReader.spendNeedsBody(head("Content-Type: application/octet-stream\r\n"), host: "api.openai.com", length: 9 << 20))
        #expect(!RequestReader.spendNeedsBody(head(""), host: "api.openai.com", length: 9 << 20), "no type")
        #expect(!RequestReader.spendNeedsBody(head("Content-Type: application/json\r\nContent-Encoding: zstd\r\n"),
                                              host: "api.openai.com", length: 9 << 20), "encoded: nothing here reads it")
        #expect(!RequestReader.spendNeedsBody(head("Content-Type: application/json\r\n"), host: "api.openai.com",
                                              length: SpendHold.maxRead + 1), "past what the conversation is read from")
        let put = Data("PUT /v1/x HTTP/1.1\r\nHost: api.openai.com\r\nContent-Type: application/json\r\n\r\n".utf8)
        #expect(!RequestReader.spendNeedsBody(put, host: "api.openai.com", length: 9 << 20))
    }

    @Test func theScanFindsWhatTheParserWouldAndNothingElse() throws {
        let dir = try shortTempDir(); defer { try? FileManager.default.removeItem(atPath: dir) }
        let head = Data("POST /v1/messages HTTP/1.1\r\nHost: api.anthropic.com\r\nContent-Type: application/json\r\n\r\n".utf8)
        let id = "0b9e2c55-6a1f-4d8e-9c3b-7f2a1e4d5c6b"
        let bodies: [String] = [
            #"{"model":"m","metadata":{"user_id":"user_abc_account__session_\#(id)"},"messages":[]}"#,
            // Claude's JSON user_id: escaped quotes in the value.
            #"{"metadata":{"user_id":"{\"device_id\":\"d\",\"session_id\":\"\#(id)\"}"},"x":1}"#,
            #"{"input":[{"prompt_cache_key":"decoy-key-111"}],"prompt_cache_key":"cccc-3333-4444"}"#,
            // Decoys only: nested deeper, inside a string, in an array.
            #"{"messages":[{"metadata":{"user_id":"user_a_account__session_\#(id)"}}],"t":"\"prompt_cache_key\":\"zzzz-9999-0000\""}"#,
            #"{"a":{"b":{"metadata":{"user_id":"user_a_account__session_\#(id)"}}}}"#,
            #"[{"prompt_cache_key":"cccc-3333-4444"}]"#,
            #"not json"#,
            #"{"prompt_cache_key":"has space"}"#,
            #"{"metadata":{"user_id":"user_a_account__session_\#(id)","prompt_cache_key":"nested-not-top"}}"#,
        ]
        for (i, json) in bodies.enumerated() {
            let body = Data(json.utf8)
            let hold = SpendHold(head: head, length: body.count, spool: try #require(SpendSpool(directory: dir + "/spool")))
            #expect(hold.take(body) == .done)
            let parsed = SquelchRewriter.sessionKey(headers: "", body: body)
            #expect(hold.conversation() == parsed, "body \(i): \(json)")
            let names = [0, 1, 2, 8].contains(i)   // 8: its user_id (the nested cache key is the decoy)
            #expect((parsed != nil) == names, "body \(i) is \(names ? "one that names" : "a decoy for") a conversation")
        }
        // Split anywhere: the same answer.
        let body = Data(bodies[1].utf8)
        var scan = TurnKeyScan()
        for i in 0..<body.count { body.withUnsafeBytes { scan.feed(UnsafeRawBufferPointer(rebasing: $0[i..<i + 1])) } }
        #expect(scan.root.flatMap(SquelchRewriter.sessionKey(root:)) == id)
    }

    @Test func aHeldBodyIsOnDiskDeChunkedAndGoneWithItsHold() throws {
        let dir = try shortTempDir(); defer { try? FileManager.default.removeItem(atPath: dir) }
        let head = Data("POST /v1/responses HTTP/1.1\r\nHost: api.openai.com\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n".utf8)
        let json = #"{"prompt_cache_key":"cccc-3333","input":"# + "\"" + String(repeating: "x", count: 5000) + "\"}"
        let j = Data(json.utf8)
        var wire = Data()
        for i in stride(from: 0, to: j.count, by: 1000) {
            let c = j.subdata(in: i..<min(j.count, i + 1000))
            wire += Data((String(c.count, radix: 16) + ";ext=1\r\n").utf8) + c + Data("\r\n".utf8)
        }
        wire += Data("0\r\n\r\n".utf8)
        let before = SpendSpool.openCount(in: dir + "/spool")
        do {
            let hold = SpendHold(head: head, length: nil, spool: try #require(SpendSpool(directory: dir + "/spool")))
            #expect(SpendSpool.openCount(in: dir + "/spool") == before + 1)
            #expect(try FileManager.default.contentsOfDirectory(atPath: dir + "/spool").isEmpty, "nameless: nothing to leave behind")
            #expect(hold.take(wire.prefix(2500)) == .more)
            #expect(hold.take(wire.dropFirst(2500).dropLast(3)) == .more)
            #expect(hold.take(wire.suffix(3)) == .done)
            var back = Data()
            while let d = hold.spool.next(700) { back += d }
            #expect(back == j, "the data alone")
            #expect(hold.conversation() == "cccc-3333")
            let broken = SpendHold(head: head, length: nil, spool: try #require(SpendSpool(directory: dir + "/spool")))
            #expect(broken.take(Data("zz\r\nabc".utf8)) == .broken)
            // A declared length: what's past it isn't the body.
            let sized = SpendHold(head: head, length: j.count, spool: try #require(SpendSpool(directory: dir + "/spool")))
            #expect(sized.take(j.prefix(10)) == .more)
            #expect(sized.take(j.dropFirst(10) + Data("GET / HTTP/1.1\r\n".utf8)) == .done)
            #expect(sized.spool.size == j.count)
        }
        #expect(SpendSpool.openCount(in: dir + "/spool") == before, "closed with their holds")
    }

    static let sse = """
        event: message_start\r
        data: {"type":"message_start","message":{"model":"claude-opus-5-6","usage":{"input_tokens":10,"output_tokens":1}}}\r
        \r
        event: message_delta\r
        data: {"type":"message_delta","usage":{"output_tokens":4000}}\r
        \r

        """

    static func chunked(_ s: String) -> Data {
        let d = Data(s.utf8)
        var out = Data()
        for i in stride(from: 0, to: d.count, by: 37) {
            let c = d.subdata(in: i..<min(d.count, i + 37))
            out += Data((String(c.count, radix: 16) + "\r\n").utf8) + c + Data("\r\n".utf8)
        }
        return out + Data("0\r\n\r\n".utf8)
    }

    @Test(arguments: [false, true])
    func aRepliesSpendIsReadOffTheWireAndRecordedWhenItEnds(brokenOff: Bool) async throws {
        let dir = try shortTempDir(); defer { try? FileManager.default.removeItem(atPath: dir) }
        let proxy = try Self.proxy(dir)
        let pid = UUID()
        let heads = Data("HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n".utf8)
        let raw = heads + Self.chunked(Self.sse)
        // Broken off: the reply stops after its first event, mid-stream (no
        // last chunk); what it said counts.
        let firstEvent = String(Self.sse[..<Self.sse.range(of: "event: message_delta")!.lowerBound])
        let cut = heads + Self.chunked(firstEvent).dropLast(5)
        let loop = NIOAsyncTestingEventLoop()
        let guest = NIOAsyncTestingChannel(loop: loop)
        let relay = ResponseRelay(guest: guest, profileID: pid, injected: .init(), capture: nil, upgrade: false, proxy: proxy,
                                  host: "api.anthropic.com", spendConversation: "dddd-4444")
        let up = try await NIOAsyncTestingChannel(handler: relay, loop: loop)
        try await up.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1))
        try await guest.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 2))
        let sent = brokenOff ? Data(cut) : raw
        for i in stride(from: 0, to: sent.count, by: 11) {
            try await up.writeInbound(up.allocator.buffer(bytes: sent.subdata(in: sent.startIndex + i..<min(sent.endIndex, sent.startIndex + i + 11))))
        }
        #expect(proxy.spendLedger.spend(pid, ["dddd-4444"]).usage.input == 0, "recorded at the end, not before")
        try await up.close()
        let usage = proxy.spendLedger.spend(pid, ["dddd-4444"]).usage
        #expect(usage.input == 10)
        #expect(usage.output == (brokenOff ? 1 : 4000))
    }

    @Test func anEncodedReplyIsntRead() {
        var feed = SpendReplyFeed(conversation: "eeee-5555")
        feed.feed(Data("HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: 20\r\n\r\n".utf8) + Data(Self.sse.utf8))
        #expect(!feed.tap.finish().sawUsage)
        var plain = SpendReplyFeed(conversation: "eeee-5555")
        let body = Data(#"{"model":"claude-opus-5-6","usage":{"input_tokens":3,"output_tokens":7}}"#.utf8)
        plain.feed(Data("HTTP/1.1 200 OK\r\nContent-Length: \(body.count)\r\n\r\n".utf8) + body + Data("trailing junk".utf8))
        let m = plain.tap.finish()
        #expect(m.usage.output == 7 && m.usage.input == 3)
    }

    @Test(arguments: [true, false])
    func codexsSocketIsCountedAndHeld(conversationInUpgrade: Bool) async throws {
        let dir = try shortTempDir(); defer { try? FileManager.default.removeItem(atPath: dir) }
        let proxy = try Self.proxy(dir)
        let pid = UUID()
        #expect(WSPromptGuard.make(proxy: proxy, profileID: pid, host: "chatgpt.com", local: false) == nil,
                "no budget, nothing else on: an opaque pipe")
        proxy.spendLedger.setBudgets([Self.budgetTask: .init(profileID: pid, conversations: ["aaaa-1111"], dollars: 1)])
        #expect(WSPromptGuard.make(proxy: proxy, profileID: pid, host: InferenceService.localMitmHost, local: true) == nil,
                "the on-host engine's socket isn't counted")
        let g = try #require(WSPromptGuard.make(proxy: proxy, profileID: pid, host: "chatgpt.com", path: "/backend-api/codex/responses",
                                                local: false, conversation: conversationInUpgrade ? "aaaa-1111" : nil))
        let turn = Data(#"{"type":"response.create","prompt_cache_key":"aaaa-1111","input":[]}"#.utf8)
        guard case .forward(nil) = await g.client(turn) else { Issue.record("the first turn must go"); return }
        g.serverMessage(Data(#"{"type":"response.created","response":{"model":"gpt-6.2-sol","usage":null}}"#.utf8))
        g.serverMessage(Data(#"{"type":"response.completed","response":{"model":"gpt-6.2-sol","usage":{"input_tokens":10,"input_tokens_details":{"cached_tokens":0},"output_tokens":120000}}}"#.utf8))
        #expect(proxy.spendLedger.spend(pid, ["aaaa-1111"]).usage.output == 120_000)
        guard case .block(let reply) = await g.client(turn) else { Issue.record("the turn past the budget went"); return }
        let o = try #require(JSONSerialization.jsonObject(with: reply) as? [String: Any])
        #expect(o["type"] as? String == "response.failed")
        // A turn that names no conversation is the last named one's.
        guard case .block = await g.client(Data(#"{"type":"response.create","input":[]}"#.utf8)) else {
            Issue.record("an unnamed turn went past the budget"); return
        }
    }
}
