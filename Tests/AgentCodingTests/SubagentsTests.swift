import Foundation
import Testing
@testable import bromure_ac

@Suite("Subagents")
struct SubagentsTests {
    static let agents = ["claude", "codex", "grok", "kimi", "omp", "hermes", "muse"]
    static let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Fixtures/subagents")
    static let at = 1_797_760_800   // 2026-12-20T10:00:00Z, when the recorded sessions began

    /// A home holding one agent's recorded session.
    private func home(_ agent: String) throws -> (home: URL, transcript: String) {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("subagents-\(UUID().uuidString)")
        try FileManager.default.copyItem(at: Self.fixtures.appendingPathComponent(agent), to: home)
        if agent == "hermes" {
            _ = try run("cd \"$HOME/.hermes\" && /usr/bin/sqlite3 state.db < state.sql", home: home)
        }
        let when = Date(timeIntervalSince1970: TimeInterval(Self.at + 50))
        for case let f as URL in FileManager.default.enumerator(at: home, includingPropertiesForKeys: nil)! {
            try? FileManager.default.setAttributes([.modificationDate: when], ofItemAtPath: f.path)
        }
        let paths = try JSONDecoder().decode([String: String].self,
            from: Data(contentsOf: Self.fixtures.appendingPathComponent("transcripts.json")))
        return (home, home.path + "/" + paths[agent]!)
    }

    private func run(_ command: String, home: URL) throws -> String {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-c", command]
        p.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin:/usr/sbin"]
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    private func answer(_ agent: String, _ h: (home: URL, transcript: String), held: [Subagent] = []) throws -> [Subagent] {
        let now = " \((Self.at + 110) * 1000)"
        let first = try run(try #require(SubagentReader.command(
            agent: agent, transcript: h.transcript, started: Self.at, held: held, script: false)) + now, home: h.home)
        guard case .sendScript = SubagentReader.parse(first, held: held) else {
            guard case .agents(let a) = SubagentReader.parse(first, held: held) else { return [] }
            return a.agents
        }
        let second = try run(try #require(SubagentReader.command(
            agent: agent, transcript: h.transcript, started: Self.at, held: held, script: true)) + now, home: h.home)
        guard case .agents(let a) = SubagentReader.parse(second, held: held) else { return [] }
        return a.agents
    }

    @Test("Every agent's own records tell the same story", arguments: agents)
    func recorded(_ agent: String) throws {
        let h = try home(agent)
        defer { try? FileManager.default.removeItem(at: h.home) }
        let list = try answer(agent, h)

        // One done with its answer, one at work, and (all but Codex and
        // Grok's two) a third that ended otherwise.
        let mapped = try #require(list.first { $0.title.hasPrefix("Map") })
        #expect(mapped.state == .done && mapped.end != nil && mapped.parent.isEmpty)
        #expect(mapped.text.contains("wice"))
        #expect(mapped.tokens > 500)
        #expect(mapped.steps.count == 1 && mapped.steps[0].detail.contains("applyDiscount") && !mapped.steps[0].running)
        let busy = try #require(list.first { $0.state == .running })
        #expect(busy.end == nil && busy.steps.last?.running == true)
        if !["codex", "grok"].contains(agent) {
            #expect(list.contains { [.failed, .cancelled].contains($0.state) })
        }
        if agent != "claude" { #expect(list.contains { !$0.parent.isEmpty }) }

        // The Windows Sidecar's reader (Go) is held to the same answers.
        let golden = try #require(JSONSerialization.jsonObject(
            with: Data(contentsOf: Self.fixtures.appendingPathComponent("\(agent)/expected.json"))) as? [String: Any])
        let want = (golden["agents"] as? [[String: Any]] ?? []).compactMap { Subagent($0) }
        #expect(list.map { var a = $0; a.sum = ""; return a } == want)

        // Asked again, it sends only what changed, and the list is the same.
        let now = " \((Self.at + 110) * 1000)"
        let again = try run(try #require(SubagentReader.command(
            agent: agent, transcript: h.transcript, started: Self.at, held: list, script: false)) + now, home: h.home)
        #expect(again.contains("\"same\"") && !again.contains("\"title\""))
        #expect(try answer(agent, h, held: list) == list)
    }

    @Test("An agent that quit leaves none at work", arguments: agents)
    func quit(_ agent: String) throws {
        let h = try home(agent)
        defer { try? FileManager.default.removeItem(at: h.home) }
        _ = try answer(agent, h)
        let later = try run(try #require(SubagentReader.command(
            agent: agent, transcript: h.transcript, started: Self.at + 500, held: [], script: false))
            + " \((Self.at + 600) * 1000)", home: h.home)
        guard case .agents(let a) = SubagentReader.parse(later, held: []) else { Issue.record("no answer"); return }
        #expect(!a.agents.isEmpty && !a.agents.contains { $0.state == .running })
        #expect(a.agents.contains { $0.state == .stopped })
    }

    @Test("A chat follows its own transcript, not its subagent's", arguments: ["codex", "grok"])
    func ownTranscript(_ agent: String) throws {
        let h = try home(agent)
        defer { try? FileManager.default.removeItem(at: h.home) }
        // The subagents' files are the newest.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: TimeInterval(Self.at + 10))],
                                              ofItemAtPath: h.transcript)
        if agent == "codex" {
            // Another session of the same folder, older still.
            let other = URL(fileURLWithPath: h.transcript).deletingLastPathComponent()
                .appendingPathComponent("rollout-2026-12-20T10-00-30-01990000-0000-7000-8000-0000000000ff.jsonl")
            try FileManager.default.removeItem(at: other)
        }
        // A crowd of them doesn't hide it.
        let fm = FileManager.default
        let kids = (fm.enumerator(at: h.home, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []).filter {
            agent == "codex" ? $0.lastPathComponent.hasSuffix("00a.jsonl") : $0.lastPathComponent.hasSuffix("2222222a")
                && !$0.path.contains("/subagents/")
        }
        let kid = try #require(kids.first)
        for n in 0..<40 {
            let to = agent == "codex"
                ? kid.deletingLastPathComponent().appendingPathComponent("rollout-2026-12-20T11-00-\(10 + n)-x.jsonl")
                : kid.deletingLastPathComponent().appendingPathComponent("kid-\(n)")
            try fm.copyItem(at: kid, to: to)
        }
        var cmd = AgentSessionLocator.locatePrefix(path: "/w", since: 0, agent: agent, pinnedWindow: nil, pin: TranscriptPin())
        // BSD find has no `-newermt @epoch`; the floor isn't what's tested.
        cmd = cmd.replacingOccurrences(of: #"-newermt @\d+"#, with: "", options: .regularExpression)
        let got = try run("xargs() { [ \"$1\" = -r ] && shift; command xargs \"$@\"; }; " + cmd + "printf %s \"$f\"", home: h.home)
        #expect(got == h.transcript)
    }

    @Test("What the machine says is taken with care")
    func untrusted() {
        #expect(Subagent(["title": "no id"]) == nil)
        let a = Subagent(["id": "x", "state": "exploded", "start": -5, "end": 1e300, "tokens": -1, "calls": 1e300,
                          "steps": "none"])
        #expect(a?.state == .stopped && a?.start == nil && a?.end == nil && a?.tokens == 0 && a?.steps.isEmpty == true)
        var p = Subagent(id: "p", title: ""); p.parent = "q"
        var q = Subagent(id: "q", title: ""); q.parent = "p"
        #expect(Subagent.tree([p, q]).count == 2)
        guard case .nothing = SubagentReader.parse("bash: python3: not found", held: []) else { Issue.record("answer?"); return }
        #expect(SubagentReader.command(agent: "claude", transcript: "/x'; rm y", started: 0, held: [], script: false)?
            .contains("'/x'\\''; rm y'") == true)
        #expect(SubagentReader.command(agent: "other", transcript: "/x", started: 0, held: [], script: false) == nil)
    }

    @Test("Finished ones leave once the user has moved on")
    func current() {
        let t = Date(timeIntervalSince1970: 1_000_000)
        var done = Subagent(id: "d", title: "d"); done.state = .done; done.start = t; done.end = t + 10
        var busy = Subagent(id: "b", title: "b"); busy.start = t
        #expect(Subagent.current([done, busy], since: t + 5).map(\.id) == ["d", "b"])
        #expect(Subagent.current([done, busy], since: t + 50).map(\.id) == ["b"])
        #expect(Subagent.current([done], since: nil).isEmpty)
    }

    @MainActor
    @Test("The machine is asked when there can be news, and never twice at once")
    func cadence() async {
        let m = SubagentsModel()
        var asked: [String] = []
        var state = "running"
        let exec: SubagentsModel.Exec = { cmd, _ in
            asked.append(cmd)
            return "{\"v\":1,\"now\":1000,\"agents\":[{\"id\":\"a\",\"title\":\"T\",\"state\":\"\(state)\",\"sum\":\"1\"}]}"
        }
        let spawn = [TranscriptItem(id: 0, kind: .toolUse(name: "Agent", summary: "", detail: ""))]
        func poll(_ items: [TranscriptItem], at: Date = Date()) async {
            await m.poll(agent: "claude", path: "/t.jsonl", started: 0, items: items, working: false, now: at, exec: exec)
        }
        await poll([])
        #expect(asked.count == 1 && m.agents.count == 1)
        await poll([])
        #expect(asked.count == 1)
        await poll([], at: Date() + 3)          // one at work: soon again
        #expect(asked.count == 2)
        await poll(spawn)                       // a new one: at once
        #expect(asked.count == 3)
        state = "done"
        await m.poll(agent: "claude", path: "/other.jsonl", started: 0, items: [], working: false, exec: exec)
        #expect(asked.count == 4 && m.agents.first?.state == .done)
        await m.poll(agent: "gemini", path: "/t", started: 0, items: [], working: false, exec: exec)
        #expect(asked.count == 4)
    }
}
