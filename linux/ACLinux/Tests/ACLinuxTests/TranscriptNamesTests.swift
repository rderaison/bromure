import Foundation
import Testing
@testable import ACLinux

/// Sessions still called "<Agent> in <folder>" take their conversation's own
/// name from the server's transcript copies, as macOS's index names them.
@Suite("Session names from the conversation")
@MainActor
struct TranscriptNamesTests {
    private func said(_ text: String) -> String {
        #"{"type":"user","message":{"role":"user","content":"\#(text)"}}"# + "\n"
    }
    private func titled(_ t: String) -> String { #"{"type":"ai-title","aiTitle":"\#(t)","sessionId":"x"}"# + "\n" }
    private func renamed(_ t: String) -> String { #"{"type":"custom-title","customTitle":"\#(t)","sessionId":"x"}"# + "\n" }
    private let clear = #"{"type":"user","message":{"role":"user","content":"<command-name>/clear</command-name>"}}"# + "\n"

    /// What macOS's index says: the whole file parsed.
    private func whole(_ data: Data) -> String? {
        for case .userText(let t) in AgentTranscript.parse(data).map(\.kind) where TranscriptTitleSniff.isOwnWords(t) { return t }
        return nil
    }

    @Test("The agent's title: the latest generated one, a /rename over any")
    func agentTitle() {
        func title(_ s: String) -> String? { TranscriptNames.read(Data(s.utf8)).agentTitle }
        #expect(title(titled("Early guess") + said("fix the login loop") + titled("Login loop fix")) == "Login loop fix")
        #expect(title(said("x") + renamed("Auth work") + titled("Login loop fix")) == "Auth work")
        #expect(title(said("fix the login loop")) == nil)
        #expect(title("") == nil)
    }

    @Test("The first request, read by windows: the same as from the whole file")
    func firstRequest() {
        let notices = String(repeating: said("[Delegation notice] @x asks: hi") + said("<system>padding</system>"), count: 60)
        let cases: [(String, String?)] = [
            (said("fix the login loop") + said("and the tests"), "fix the login loop"),
            (notices + said("fix the login loop é") + said("more"), "fix the login loop é"),
            (notices, nil), ("", nil),
            // Started over: what came before isn't this conversation.
            (said("old topic") + clear + said("new topic") + notices, "new topic"),
            (said("old") + clear + said("newer") + clear + said("newest"), "newest"),
            (said("old topic") + clear, nil),
            // Only quoted by the agent: no clear.
            (said("first topic") + #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"that's <command-name>/clear</command-name>"}]}}"# + "\n", "first topic"),
            // A line longer than a window; no last newline.
            (said("<x>" + String(repeating: "é", count: 5_000)) + String(said("after it").dropLast()), "after it"),
        ]
        for (text, want) in cases {
            let data = Data(text.utf8)
            for window in [1, 100, 1_000, 256 * 1024] {
                #expect(TranscriptNames.read(data, window: window).firstPrompt == want, "window \(window): \(text.prefix(60))")
            }
            #expect(whole(data) == want)
        }
    }

    @Test("Other agents' formats: their first request, no title")
    func otherAgents() {
        let codex = #"{"timestamp":"2026-12-25T10:00:00.000Z","type":"session_meta","payload":{"id":"\#(UUID().uuidString)"}}"# + "\n"
            + #"{"timestamp":"2026-12-25T10:00:01.000Z","type":"event_msg","payload":{"type":"user_message","message":"port the parser"}}"# + "\n"
        let r = TranscriptNames.read(Data(codex.utf8), window: 64)
        #expect(r.firstPrompt == "port the parser" && r.firstPrompt == whole(Data(codex.utf8)))
        #expect(r.agentTitle == nil)
    }

    @Test("A stand-in name gives way to the first request, then the agent's title; the user's and the agent's never")
    func adopts() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("acl-names-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let index = TranscriptSearchIndex(dir: dir)
        let store = AgentSessionStore(fileURL: dir.appendingPathComponent("sessions.json"))
        func write(_ s: AgentSession, _ text: String) throws {
            try Data(text.utf8).write(to: dir.appendingPathComponent(s.id.uuidString + ".jsonl"), options: .atomic)
        }
        func session(_ title: String? = nil, tool: Profile.Tool = .claude) -> AgentSession {
            AgentSession(profileID: UUID(), tool: tool,
                         title: title ?? AgentSession.defaultTitle(tool: tool, cwd: "/home/ubuntu/app"), cwd: "/home/ubuntu/app")
        }
        let generic = session(), topic = session("Terminal topic")
        var mine = session(); mine.userTitled = true
        var stray = session(tool: .codex); stray.agentTranscriptID = UUID().uuidString
        let all = [generic, topic, mine, stray]
        for s in all { store.upsert(s) }
        let ask = said("please fix the flaky retry test")
        for s in [generic, topic, mine] { try write(s, ask) }
        try write(stray, #"{"type":"session_meta","payload":{"id":"\#(UUID().uuidString)"}}"# + "\n"
            + #"{"type":"event_msg","payload":{"type":"user_message","message":"another session's request"}}"# + "\n")

        await index.refresh(naming: store)?.value
        #expect(store.session(generic.id)?.title == "Fix the flaky retry test")
        #expect(store.session(topic.id)?.title == "Terminal topic")
        #expect(store.session(mine.id)?.title == mine.title)
        #expect(store.session(stray.id)?.title == stray.title, "its copy holds another conversation")

        for s in [generic, topic, mine] { try write(s, ask + titled("Flaky retry test fix")) }
        await index.refresh(naming: store)?.value
        #expect(store.session(generic.id)?.title == "Flaky retry test fix")
        #expect(store.session(topic.id)?.title == "Terminal topic")
        #expect(store.session(mine.id)?.title == mine.title)

        // The agent's title stays, even over a later one (as on macOS).
        try write(generic, ask + titled("Flaky retry test fix") + titled("Something else"))
        await index.refresh(naming: store)?.value
        #expect(store.session(generic.id)?.title == "Flaky retry test fix")
    }
}
