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

    @Test func aBigBodyIsReadForItsConversationOnlyWhenTheHeadDoesntSay() throws {
        let named = Data("POST /v1/messages HTTP/1.1\r\nHost: api.anthropic.com\r\nx-claude-code-session-id: aaaa-1111\r\n\r\n".utf8)
        let bare = Data("POST /v1/responses HTTP/1.1\r\nHost: api.openai.com\r\nTransfer-Encoding: chunked\r\n\r\n".utf8)
        #expect(!RequestReader.spendNeedsBody(named, host: "api.anthropic.com"))
        #expect(RequestReader.spendNeedsBody(bare, host: "api.openai.com"))
        #expect(!RequestReader.spendNeedsBody(bare, host: "registry.example.test"), "not a model provider")
        let put = Data("PUT /v2/blobs HTTP/1.1\r\nHost: api.openai.com\r\nContent-Length: 9\r\n\r\n".utf8)
        #expect(!RequestReader.spendNeedsBody(put, host: "api.openai.com"))
        // Chunked, in pieces: done at the last chunk, the data alone kept.
        let json = #"{"prompt_cache_key":"cccc-3333","input":"# + "\"" + String(repeating: "x", count: 5000) + "\"}"
        let j = Data(json.utf8)
        var wire = Data()
        for i in stride(from: 0, to: j.count, by: 1000) {
            let c = j.subdata(in: i..<min(j.count, i + 1000))
            wire += Data((String(c.count, radix: 16) + ";ext=1\r\n").utf8) + c + Data("\r\n".utf8)
        }
        wire += Data("0\r\n\r\n".utf8)
        var hold = SpendHold(head: bare, length: nil)
        #expect(hold.take(wire.prefix(2500)) == .more)
        #expect(hold.take(wire.prefix(wire.count - 3)) == .more)
        #expect(hold.take(wire) == .done)
        #expect(hold.body == j)
        #expect(RequestReader.spendConversation(head: bare, body: hold.body) == "cccc-3333")
        var broken = SpendHold(head: bare, length: nil)
        #expect(broken.take(Data("zz\r\nabc".utf8)) == .broken)
        // A declared length: what's past it isn't the body.
        var sized = SpendHold(head: bare, length: j.count)
        #expect(sized.take(j.prefix(10)) == .more)
        #expect(sized.take(j + Data("GET / HTTP/1.1\r\n".utf8)) == .done)
        #expect(sized.body == j)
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
