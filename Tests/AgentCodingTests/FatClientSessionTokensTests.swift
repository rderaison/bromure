import Foundation
import Testing
@testable import bromure_ac

/// The session header's token count came only from this Mac's transcript
/// index. A fat client's sessions are the host's, their transcripts never
/// copied to it: the count never showed there. The host now sends it with
/// each session (`AgentSession.tokens`), and the header falls back to it.
@Suite("Fat client: a session's token count comes from its host")
@MainActor
struct FatClientSessionTokensTests {
    private func emptyIndex() throws -> (TranscriptSearchIndex, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fcst-\(UUID().uuidString)")
        let dir = root.appendingPathComponent("transcripts")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (TranscriptSearchIndex(dir: dir, storeDir: root.appendingPathComponent("transcript-index")), root)
    }

    private func session() -> AgentSession {
        AgentSession(profileID: UUID(), tool: .claude, title: "t")
    }

    @Test("The count rides the session's wire form; an older host's record has none")
    func wire() throws {
        var s = session()
        s.tokens = SessionTokens(input: 1200, cached: 34_000, output: 560)
        let back = try JSONDecoder().decode(AgentSession.self, from: JSONEncoder().encode(s))
        #expect(back.tokens == s.tokens)
        #expect(back.tokens?.total == 35_760)

        var old = try JSONSerialization.jsonObject(with: JSONEncoder().encode(session())) as! [String: Any]
        old["tokens"] = nil
        let decoded = try JSONDecoder().decode(AgentSession.self, from: JSONSerialization.data(withJSONObject: old))
        #expect(decoded.tokens == nil)
    }

    @Test("No transcript here: the header shows the host's count, and none for zero")
    func fallsBackToTheHost() throws {
        let (index, root) = try emptyIndex(); defer { try? FileManager.default.removeItem(at: root) }
        var s = session()
        #expect(index.shownTokens(for: s) == nil)
        s.tokens = SessionTokens(input: 10, cached: 20, output: 5)
        #expect(index.shownTokens(for: s) == SessionTokens(input: 10, cached: 20, output: 5))
        s.tokens = SessionTokens()
        #expect(index.shownTokens(for: s) == nil)
    }

    @Test("This Mac's own count wins over a sent one")
    func ownCountFirst() async throws {
        let (index, root) = try emptyIndex(); defer { try? FileManager.default.removeItem(at: root) }
        var s = session()
        let usage = #"{"type":"assistant","timestamp":"2026-11-05T10:00:05.000Z","message":{"role":"assistant","#
            + #""content":[{"type":"text","text":"ok"}],"usage":{"input_tokens":7,"cache_read_input_tokens":100,"#
            + #""output_tokens":3}}}"#
        let lines = [#"{"type":"user","timestamp":"2026-11-05T10:00:00.000Z","message":{"role":"user","content":"hi"}}"#, usage]
        try Data((lines.joined(separator: "\n") + "\n").utf8)
            .write(to: root.appendingPathComponent("transcripts/\(s.id.uuidString).jsonl"), options: .atomic)
        index.refresh()
        for _ in 0..<250 where index.tokens(for: s) == nil { try await Task.sleep(nanoseconds: 20_000_000) }
        s.tokens = SessionTokens(input: 1, cached: 1, output: 1)
        #expect(index.shownTokens(for: s) == SessionTokens(input: 7, cached: 100, output: 3))
    }
}
