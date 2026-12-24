import Foundation
import Testing
@testable import ACLinux

/// Each session's token use, sent to the fat clients with it
/// (`AgentSession.tokens`): macOS counts it in its transcript index, a server
/// from the ends of the copies the session engine keeps.
@Suite("Session token counts")
@MainActor
struct TranscriptTokenIndexTests {
    private func usage(_ input: Int, cached: Int = 0, output: Int = 1) -> String {
        #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"ok"}],"usage":{"input_tokens":\#(input),"cache_read_input_tokens":\#(cached),"output_tokens":\#(output)}}}"# + "\n"
    }
    private func said(_ text: String) -> String {
        #"{"type":"user","message":{"role":"user","content":"\#(text)"}}"# + "\n"
    }

    private func index() throws -> (TranscriptSearchIndex, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("acl-tokens-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (TranscriptSearchIndex(dir: dir), dir)
    }
    private func write(_ s: AgentSession, _ text: String, in dir: URL) throws {
        try Data(text.utf8).write(to: dir.appendingPathComponent(s.id.uuidString + ".jsonl"), options: .atomic)
    }

    @Test("The latest model call's use, as each agent logs it")
    func formats() {
        func count(_ s: String) -> SessionTokens { TranscriptTokenSniff.tokens(in: Data(s.utf8)) }
        #expect(count(usage(10, cached: 100) + usage(20, cached: 110, output: 7)) == SessionTokens(input: 20, cached: 110, output: 7))
        #expect(count(#"{"info":{"total_token_usage":{"input_tokens":500},"last_token_usage":{"input_tokens":80,"cached_input_tokens":30,"output_tokens":15}}}"#)
            == SessionTokens(input: 50, cached: 30, output: 15))
        #expect(count(#"{"type":"usage","usage":{"inputOther":4,"output":6,"inputCacheRead":90,"inputCacheCreation":1}}"#)
            == SessionTokens(input: 5, cached: 90, output: 6))
        #expect(count(#"{"update":{"sessionUpdate":"turn_completed","usage":{"inputTokens":100,"outputTokens":10,"cachedReadTokens":80,"modelCalls":2}}}"#)
            == SessionTokens(input: 10, cached: 40, output: 5))
        #expect(count(said("hello")) == SessionTokens())
    }

    @Test("Read back from the end by windows: the same count as the whole file")
    func windows() {
        func last(_ text: String, window: Int = 512, longestLine: Int = 4_096) -> (SessionTokens, Int) {
            let data = Data(text.utf8)
            var reads = 0
            let t = TranscriptSearchIndex.lastTokens(size: UInt64(data.count), window: window, longestLine: longestLine) { at, n in
                reads += 1
                return Data(data.dropFirst(Int(at)).prefix(n))
            }
            return (t, reads)
        }
        let chatter = String(repeating: said("some words that say nothing of tokens"), count: 100)
        let want = SessionTokens(input: 7, cached: 70, output: 3)
        // At the end: one read, however long the file.
        #expect(last(chatter + usage(1) + usage(7, cached: 70, output: 3)) == (want, 1))
        // Far from the end, and at the very start.
        #expect(last(chatter + usage(1) + usage(7, cached: 70, output: 3) + chatter).0 == want)
        #expect(last(usage(7, cached: 70, output: 3) + chatter).0 == want)
        // Behind a line longer than the window, and one longer than any read whole.
        #expect(last(usage(7, cached: 70, output: 3) + said(String(repeating: "x", count: 3_000))).0 == want)
        #expect(last(usage(7, cached: 70, output: 3) + said(String(repeating: "x", count: 50_000))).0 == want)
        // Without its last newline; and nothing to find.
        #expect(last(chatter + String(usage(7, cached: 70, output: 3).dropLast())).0 == want)
        #expect(last(chatter).0 == SessionTokens())
        #expect(last("").0 == SessionTokens())
    }

    @Test("Follows the copies as they grow, and lets go of a removed session's")
    func follows() async throws {
        let (index, dir) = try index(); defer { try? FileManager.default.removeItem(at: dir) }
        let s = AgentSession(profileID: UUID(), tool: .claude, title: "t")
        await index.refresh()?.value
        #expect(index.tokens(for: s) == nil)
        try write(s, said("hi"), in: dir)
        await index.refresh()?.value
        #expect(index.tokens(for: s) == nil, "nothing counted yet")
        try write(s, said("hi") + usage(5), in: dir)
        await index.refresh()?.value
        #expect(index.tokens(for: s) == SessionTokens(input: 5, cached: 0, output: 1))
        try write(s, said("hi") + usage(5) + usage(9, cached: 5), in: dir)
        await index.refresh()?.value
        #expect(index.tokens(for: s) == SessionTokens(input: 9, cached: 5, output: 1))

        // Removed while its copy is still there, a pass under way.
        let pass = index.refresh()
        index.forget(s.id)
        await pass?.value
        #expect(index.tokens(for: s) == nil)
        await index.refresh()?.value
        #expect(index.tokens(for: s) == nil, "not back from a copy about to be deleted")
        try FileManager.default.removeItem(at: dir.appendingPathComponent(s.id.uuidString + ".jsonl"))
        await index.refresh()?.value
        #expect(index.tokens(for: s) == nil)
    }

    @Test("A copy of another conversation isn't counted as the session's")
    func anotherConversation() async throws {
        let (index, dir) = try index(); defer { try? FileManager.default.removeItem(at: dir) }
        let own = UUID().uuidString, other = UUID().uuidString
        var s = AgentSession(profileID: UUID(), tool: .codex, title: "t")
        s.agentTranscriptID = own
        let count = #"{"type":"event_msg","payload":{"info":{"last_token_usage":{"input_tokens":8,"cached_input_tokens":2,"output_tokens":1}}}}"# + "\n"
        func meta(_ id: String) -> String { #"{"type":"session_meta","payload":{"id":"\#(id)"}}"# + "\n" }
        try write(s, meta(other) + count, in: dir)
        await index.refresh()?.value
        #expect(index.tokens(for: s) == nil)
        try write(s, meta(own) + count + count, in: dir)
        await index.refresh()?.value
        #expect(index.tokens(for: s) == SessionTokens(input: 6, cached: 2, output: 1))
    }
}

extension DaemonGlobalSuites {
    /// The count reaches a fat client: `/state`'s row has it, the stored
    /// session doesn't.
    @Suite("Session tokens in /state", .serialized)
    @MainActor
    struct SessionTokensStateTests {
        @Test func aSessionsRowCarriesItsTokens() async throws {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("acl-tokstate-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: dir) }
            let stores = SessionStores(stateDir: dir.path)
            let s = AgentSession(profileID: UUID(), tool: .claude, title: "t")
            stores.sessions.upsert(s)
            func row() -> JSONValue? {
                guard case .array(let rows)? = stores.stateEntries()["agentSessions"] else { return nil }
                return rows.first
            }
            #expect(row() != nil && row()?["tokens"] == nil)
            SessionTranscriptCache.shared.save(s.id, Data((#"{"type":"assistant","uuid":"a","message":{"role":"assistant","content":[],"usage":{"input_tokens":12,"cache_read_input_tokens":30,"output_tokens":4}}}"# + "\n").utf8))
            defer { SessionTranscriptCache.shared.remove(s.id); TranscriptSearchIndex.shared.forget(s.id) }
            SessionTranscriptCache.shared.flush()
            // Another suite's daemon may have a pass under way, from before
            // the copy was there.
            for _ in 0..<200 where TranscriptSearchIndex.shared.tokens(for: s) == nil {
                await TranscriptSearchIndex.shared.refresh()?.value
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(row()?["tokens"]?["input"]?.numberValue == 12)
            #expect(row()?["tokens"]?["cached"]?.numberValue == 30)
            #expect(row()?["tokens"]?["output"]?.numberValue == 4)
            #expect(stores.sessions.session(s.id)?.tokens == nil, "only on the wire")
        }
    }
}
