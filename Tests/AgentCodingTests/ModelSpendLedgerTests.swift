import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

/// Task budgets as the proxy holds them: what conversations used, and the
/// turn that no longer goes out.
@Suite("Model spend and budgets")
struct ModelSpendLedgerTests {
    private func reply(_ model: String = "claude-opus-5-6", output: Int) -> ModelUsageMeter {
        var m = ModelUsageMeter()
        m.feed(Data(#"{"model":"\#(model)","usage":{"input_tokens":0,"output_tokens":\#(output)}}"#.utf8))
        m.finish()
        return m
    }

    @Test("a budget covers all its task's conversations, and only that task's workspace")
    func budget() throws {
        let l = ModelSpendLedger(file: nil)
        let ws = UUID(), other = UUID(), task = UUID()
        l.setBudgets([task: .init(profileID: ws, conversations: ["AAAA-1", "bbbb-2"], dollars: 1)])
        l.record(reply(output: 20_000), profileID: ws, conversation: "aaaa-1")      // $0.40
        #expect(l.refusal(ws, "aaaa-1") == nil)
        l.record(reply(output: 30_000), profileID: ws, conversation: "bbbb-2")      // $0.60
        let r = try #require(l.refusal(ws, "AAAA-1"))
        #expect(r == .init(taskID: task, spent: r.spent, limit: 1))
        #expect(l.refusal(ws, "bbbb-2") != nil)
        #expect(l.refusal(ws, "cccc-3") == nil)
        #expect(l.refusal(ws, nil) == nil)
        #expect(l.refusal(other, "aaaa-1") == nil)
        // Raised: it goes on. Taken off: too.
        l.setBudgets([task: .init(profileID: ws, conversations: ["aaaa-1", "bbbb-2"], dollars: 2)])
        #expect(l.refusal(ws, "aaaa-1") == nil)
        #expect(l.hasBudgets(ws) && !l.hasBudgets(other))
    }

    @Test("tokens without a price are counted, and don't use up a budget")
    func unpriced() {
        let l = ModelSpendLedger(file: nil)
        let ws = UUID()
        l.setBudgets([UUID(): .init(profileID: ws, conversations: ["aaaa-1"], dollars: 0.01)])
        l.record(reply("kimi-k3.1-pro", output: 5_000_000), profileID: ws, conversation: "aaaa-1")
        #expect(l.spend(ws, ["aaaa-1"]).unpricedTokens == 5_000_000)
        #expect(l.refusal(ws, "aaaa-1") == nil)
    }

    @Test("the numbers survive a restart; a reply without usage or conversation leaves none")
    func persisted() {
        let f = testTemp.appendingPathComponent("spend-\(UUID().uuidString)/ledger.json")
        let ws = UUID()
        let l = ModelSpendLedger(file: f)
        l.record(reply(output: 1000), profileID: ws, conversation: "AAAA-1")
        l.record(reply(output: 1000), profileID: ws, conversation: nil)
        l.record(ModelUsageMeter(), profileID: ws, conversation: "bbbb-2")
        l.flush()
        let again = ModelSpendLedger(file: f)
        #expect(again.spend(ws, ["aaaa-1", "aaaa-1", "bbbb-2"]).usage.output == 1000)
        again.forget(ws)
        #expect(again.spend(ws, ["aaaa-1"]).isEmpty)
    }

    @Test("old conversations are let go, never one a budget covers")
    func pruned() {
        let l = ModelSpendLedger(file: nil)
        let ws = UUID()
        l.setBudgets([UUID(): .init(profileID: ws, conversations: ["old-held"], dollars: 100)])
        let t0 = Date(timeIntervalSince1970: 0)
        l.record(reply(output: 1), profileID: ws, conversation: "old-held", now: t0)
        l.record(reply(output: 1), profileID: ws, conversation: "old-loose", now: t0)
        for i in 0...(ModelSpendLedger.keep + ModelSpendLedger.keep / 10) {
            l.record(reply(output: 1), profileID: ws, conversation: "conv-\(i)", now: t0.addingTimeInterval(Double(i + 1)))
        }
        #expect(!l.spend(ws, ["old-held"]).isEmpty)
        #expect(l.spend(ws, ["old-loose"]).isEmpty)
    }

    @Test("what the agent gets back: an error its client shows and doesn't retry")
    func response() throws {
        let r = ModelSpendLedger.Refusal(taskID: UUID(), spent: 5.02, limit: 5)
        let text = String(decoding: r.httpResponse, as: UTF8.self)
        #expect(text.hasPrefix("HTTP/1.1 402 "))
        let body = try #require(text.range(of: "\r\n\r\n").map { Data(text[$0.upperBound...].utf8) })
        #expect(text.contains("Content-Length: \(body.count)\r\n"))
        let o = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(o["type"] as? String == "error")
        #expect(((o["error"] as? [String: Any])?["message"] as? String)?.contains("$5.02 of $5.00") == true)
    }

    // WSContentGuard is the Mac's: the Linux socket guard has its own test
    // (MitmSpendLinuxTests).
    #if os(macOS)
    @Test("Codex's socket: turns are counted as they end, and the one past the budget fails there",
          arguments: [true, false])
    func socket(conversationInUpgrade: Bool) async throws {
        let ws = UUID()
        let g = WSContentGuard(host: "chatgpt.com", path: "/backend-api/codex/responses", profileID: ws,
                               vault: PIIVault(secret: Data(repeating: 7, count: 32)), piiPolicy: { nil }, injectionPolicy: { nil })
        g.spendLedger = ModelSpendLedger(file: nil)
        g.conversation = conversationInUpgrade ? "aaaa-1111" : nil
        g.spendLedger.setBudgets([UUID(): .init(profileID: ws, conversations: ["aaaa-1111"], dollars: 1)])
        let turn = Data(#"{"type":"response.create","prompt_cache_key":"aaaa-1111","input":[]}"#.utf8)
        guard case .forward(nil) = await g.client(turn) else { Issue.record("the first turn must go"); return }
        _ = g.server(Data(#"{"type":"response.created","response":{"model":"gpt-6.2-sol","usage":null}}"#.utf8))
        _ = g.server(Data(#"{"type":"response.completed","response":{"model":"gpt-6.2-sol","usage":{"input_tokens":10,"input_tokens_details":{"cached_tokens":0},"output_tokens":120000}}}"#.utf8))
        #expect(g.spendLedger.spend(ws, ["aaaa-1111"]).usage.output == 120_000)
        guard case .block(let reply) = await g.client(turn) else { Issue.record("the turn past the budget went"); return }
        let o = try #require(JSONSerialization.jsonObject(with: reply) as? [String: Any])
        #expect(o["type"] as? String == "response.failed")
    }
    #endif

    @Test("a request too big for memory is told by its headers, else by the body on disk")
    func bigRequest() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("spend-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data((#"{"prompt_cache_key":"cccc-3333","input":""# + String(repeating: "x", count: 9 << 20) + #""}"#).utf8).write(to: file)
        let head = "POST /v1/responses HTTP/1.1\r\nHost: api.openai.com\r\n"
        // The request keeps only the start of the body: not JSON on its own.
        let cut = Data((head + "\r\n" + #"{"prompt_cache_key":"cccc-3333","inp"#).utf8)
        #expect(ModelSpendLedger.conversation(request: cut) == nil)
        #expect(ModelSpendLedger.conversation(request: cut, bodyFile: file) == "cccc-3333")
        let named = Data((head + "session_id: DDDD-4444\r\n\r\n{").utf8)
        #expect(ModelSpendLedger.conversation(request: named, bodyFile: file) == "dddd-4444")
    }
}
