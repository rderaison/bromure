import Foundation
import Testing
@testable import bromure_ac

@Suite("Updating every workspace's agents")
struct AgentUpdateTests {
    private func sh(_ cmd: String, path: String, home: String) throws -> (out: String, err: String, code: Int32) {
        let p = Process(), o = Pipe(), e = Pipe()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", cmd]
        p.environment = ["PATH": path, "HOME": home]
        p.standardOutput = o; p.standardError = e
        try p.run()
        let out = o.fileHandleForReading.readDataToEndOfFile(), err = e.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (String(decoding: out, as: UTF8.self), String(decoding: err, as: UTF8.self), p.terminationStatus)
    }

    /// A home whose stand-in tools log what they're asked, and whose
    /// installers change the version file the agent answers from.
    private func fakeHome(npmFails: Bool = false) throws -> (home: String, path: String) {
        let home = testTemp.path + "/agent-update-\(UUID().uuidString)"
        let bin = home + "/.local/bin"
        try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
        func tool(_ name: String, _ body: String) throws {
            try ("#!/bin/bash\n" + body).write(toFile: "\(bin)/\(name)", atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: "\(bin)/\(name)")
        }
        try "1.0.0".write(toFile: home + "/version", atomically: true, encoding: .utf8)
        // macOS has neither GNU date nor timeout.
        try tool("date", "echo 2026-12-21T00:00:00Z\n")
        try tool("timeout", "shift; exec \"$@\"\n")
        let agent = """
        echo "$(basename "$0") $*" >> "$HOME/calls"
        case "$1" in
            --version) echo "$(cat "$HOME/version") (agent)" ;;
            install) echo "$2" > "$HOME/version" ;;
        esac
        """
        try tool("claude", agent); try tool("codex", agent)
        try tool("node", "cat >/dev/null; echo 2.1.353\n")
        try tool("npm", npmFails ? "echo 'npm error E403 blocked by policy' >&2; exit 1\n"
                 : "echo \"npm $*\" >> \"$HOME/calls\"; [ \"$1\" = install ] && echo 1.2.3 > \"$HOME/version\"; exit 0\n")
        return (home, bin + ":/usr/bin:/bin")
    }

    @Test("Claude Code is installed by version, not from the trailing stable channel")
    func claude() throws {
        let f = try fakeHome(); defer { try? FileManager.default.removeItem(atPath: f.home) }
        let r = try sh(AgentUpdate.command(for: .claude), path: f.path, home: f.home)
        #expect(r.code == 0, "\(r.err)")
        let v = try #require(AgentUpdate.versions(in: r.out))
        #expect(v.before == "1.0.0"); #expect(v.after == "2.1.353")
        let calls = try String(contentsOfFile: f.home + "/calls", encoding: .utf8)
        #expect(calls.contains("claude install 2.1.353"))
        #expect(!calls.contains("npm install"))
    }

    @Test("A release newer than the cutoff that is already installed stays")
    func noDowngrade() throws {
        let f = try fakeHome(); defer { try? FileManager.default.removeItem(atPath: f.home) }
        try "2.1.354".write(toFile: f.home + "/version", atomically: true, encoding: .utf8)
        let r = try sh(AgentUpdate.command(for: .claude), path: f.path, home: f.home)
        let v = try #require(AgentUpdate.versions(in: r.out), "\(r.err)")
        #expect(v.before == "2.1.354"); #expect(v.after == "2.1.354")
        #expect(try !String(contentsOfFile: f.home + "/calls", encoding: .utf8).contains("claude install"))
    }

    @Test("Codex installs from npm with the release-age cutoff")
    func codex() throws {
        let f = try fakeHome(); defer { try? FileManager.default.removeItem(atPath: f.home) }
        let r = try sh(AgentUpdate.command(for: .codex), path: f.path, home: f.home)
        #expect(AgentUpdate.versions(in: r.out)?.after == "1.2.3", "\(r.err)")
        #expect(try String(contentsOfFile: f.home + "/calls", encoding: .utf8)
            .contains("npm install -g --before=2026-12-21T00:00:00Z @openai/codex"))
    }

    @Test("A failed install says why, and reports no version")
    func failure() throws {
        let f = try fakeHome(npmFails: true); defer { try? FileManager.default.removeItem(atPath: f.home) }
        let r = try sh(AgentUpdate.command(for: .codex), path: f.path, home: f.home)
        #expect(r.code != 0)
        #expect(r.err.contains("E403 blocked by policy"))
        #expect(AgentUpdate.versions(in: r.out) == nil)
    }

    @Test("A new version that doesn't start is replaced by the one before it")
    func rollback() throws {
        let f = try fakeHome(); defer { try? FileManager.default.removeItem(atPath: f.home) }
        let bin = f.home + "/.local/bin/"
        // The newest breaks the agent; asking for a version by name mends it.
        try """
        #!/bin/bash
        echo "npm $*" >> "$HOME/calls"
        case "$*" in *codex@1.0.0) echo 1.0.0 > "$HOME/version" ;; *) echo broken > "$HOME/version" ;; esac
        """.write(toFile: bin + "npm", atomically: true, encoding: .utf8)
        try """
        #!/bin/bash
        v=$(cat "$HOME/version"); [ "$v" = broken ] && { echo "error: Bun runtime must be >= 1.4.4" >&2; exit 1; }
        echo "$v"
        """.write(toFile: bin + "codex", atomically: true, encoding: .utf8)
        let r = try sh(AgentUpdate.command(for: .codex), path: f.path, home: f.home)
        #expect(r.code != 0)
        #expect(r.err.contains("Bun runtime must be >= 1.4.4"))
        #expect(try String(contentsOfFile: f.home + "/version", encoding: .utf8).contains("1.0.0"))
    }

    @Test("A version that doesn't start isn't called a workspace that stopped answering") @MainActor
    func reasons() {
        #expect(AgentUpdater.reason(GuestExecError.commandFailed(exitCode: 1, stderr: "\n")) == NSLocalizedString("The installed version doesn’t start.", comment: ""))
        #expect(AgentUpdater.reason(GuestExecError.commandFailed(exitCode: 1, stderr: "a\nE403\n")) == "E403")
        #expect(AgentUpdater.reason(GuestExecError.connectionFailed) == NSLocalizedString("The workspace stopped answering.", comment: ""))
    }

    @Test("Every agent's script parses", arguments: Profile.Tool.allCases)
    func parses(_ tool: Profile.Tool) throws {
        let inner = AgentUpdate.command(for: tool).replacingOccurrences(of: "bash -c ", with: "bash -n -c ")
        #expect(try sh(inner, path: "/usr/bin:/bin", home: "/tmp").code == 0)
    }

    @Test("Only an idle agent is restarted")
    func readiness() {
        var s = AgentSession(profileID: UUID(), tool: .claude, title: "t")
        #expect(AgentUpdate.readiness(s, workspaceUp: true, status: .done) == .gone)   // no tab
        s.windowIndex = 2
        #expect(AgentUpdate.readiness(s, workspaceUp: true, status: .done) == .ready)
        #expect(AgentUpdate.readiness(s, workspaceUp: true, status: .working) == .working)
        #expect(AgentUpdate.readiness(s, workspaceUp: true, status: .needsInput) == .asking)
        #expect(AgentUpdate.readiness(s, workspaceUp: true, status: nil) == .unreachable)
        #expect(AgentUpdate.readiness(s, workspaceUp: false, status: .done) == .unreachable)
        s.launchingSince = Date()
        #expect(AgentUpdate.readiness(s, workspaceUp: true, status: .done) == .working)
        s.launchingSince = nil; s.agentAlive = false
        #expect(AgentUpdate.readiness(s, workspaceUp: true, status: .done) == .gone)
        #expect(AgentUpdate.readiness(nil, workspaceUp: true, status: .done) == .gone)
    }

    /// Over the wire and back, as JSON.
    private func wire(_ o: [String: Any]) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: o)) as? [String: Any])
    }

    @MainActor private func sample() -> AgentUpdateModel {
        let m = AgentUpdateModel()
        m.running = true; m.cancelled = true
        let phases: [AgentUpdateModel.Row.Phase] = [.queued, .starting, .updating, .restarting, .finished, .skipped, .failed("no space")]
        m.rows = phases.map { .init(id: UUID(), name: "w", accentHex: "#10B981", phase: $0, restarted: 1, pending: 2) }
        m.rows[2].agents = [.init(tool: .claude, phase: .done(before: nil, after: "2.1.353")), .init(tool: .codex, phase: .done(before: "1", after: "2")),
                            .init(tool: .kimi, phase: .failed("E403")), .init(tool: .omp, phase: .updating), .init(tool: .grok)]
        return m
    }

    @Test("A client's window shows exactly what its server's would")
    @MainActor func overTheWire() throws {
        let server = sample(), client = AgentUpdateModel()
        #expect(client.apply(try wire(server.snapshot)))
        #expect(client.rows == server.rows && client.running && client.cancelled)
        #expect(!client.apply(["error": "Not found"]) && client.rows == server.rows)
        // An agent this build doesn't know is left out, not the whole answer.
        #expect(client.apply(["running": false, "rows": [["id": UUID().uuidString, "agents": [["tool": "from-the-future"], ["tool": "claude"]]]]]))
        #expect(client.rows.first?.agents.map(\.tool) == [.claude])
    }

    @MainActor private final class FakeServer {
        var answers: [(status: Int, json: [String: Any])?] = []
        var asked: [[String: Any]] = []
        func answer(_ body: [String: Any]) -> (status: Int, json: [String: Any])? {
            asked.append(body)
            return answers.count > 1 ? answers.removeFirst() : answers.first ?? nil
        }
    }

    @MainActor private func remote(_ s: FakeServer) -> RemoteAgentUpdate {
        RemoteAgentUpdate(name: "rack", every: 0.01) { body in await s.answer(body) }
    }

    @MainActor private func until(_ done: () -> Bool) async throws {
        for _ in 0..<500 where !done() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(done())
    }

    @Test("A server's update is started there, followed to its end, then left alone")
    @MainActor func remoteFollows() async throws {
        let server = FakeServer(), live = sample(), over = sample()
        live.cancelled = false
        over.running = false
        for i in over.rows.indices { over.rows[i].pending = 0 }
        // One status goes unanswered: it's said, and asked again.
        server.answers = [(200, try wire(live.snapshot)), nil, (200, try wire(live.snapshot)), (200, try wire(over.snapshot))]
        let r = remote(server)
        r.start()
        try await until { r.model.rows == over.rows && !r.model.running }
        #expect(r.model.note == nil)
        #expect(server.asked.first?["action"] as? String == "start" && server.asked.first?["workspaces"] == nil)
        let count = server.asked.count
        try await Task.sleep(for: .milliseconds(80))
        #expect(server.asked.count == count)
        r.start([over.rows[0].id])
        try await until { server.asked.count > count }
        #expect(server.asked.last?["workspaces"] as? [String] == [over.rows[0].id.uuidString])
    }

    @Test("A server that can't, or doesn't answer, is said so; nothing runs here instead")
    @MainActor func remoteRefusals() async throws {
        for answer: (status: Int, json: [String: Any])? in [nil, (404, ["error": "Not found"]), (503, ["error": "The host is closing."])] {
            let server = FakeServer()
            server.answers = [answer]
            let r = remote(server)
            r.start()
            try await until { r.model.note != nil }
            #expect(!r.model.running && r.model.rows.isEmpty)
            #expect(answer?.status == 503 ? r.model.note == "The host is closing." : r.model.note?.contains("rack") == true)
            #expect(server.asked.count == 1)
        }
    }

    @Test("The route is the owner socket's, and takes start, stop and status")
    @MainActor func route() async throws {
        let path = NSTemporaryDirectory() + "au-\(UUID().uuidString.prefix(6)).sock"
        let server = ACAutomationServer(unixSocketPath: path)
        let snapshot = sample()
        var got: [String] = []
        server.onAgentUpdate = { body in got.append(body["action"] as? String ?? ""); return (200, snapshot.snapshot) }
        server.start()
        defer { server.stop(); unlink(path) }
        try await Task.sleep(for: .milliseconds(100))
        let r = try await Task.detached {
            let r = try ControlClient(socketPath: path).request("POST", "/agent-update", body: ["action": "status"])
            return (r.status, try JSONSerialization.data(withJSONObject: r.json))
        }.value
        let client = AgentUpdateModel()
        #expect(r.0 == 200 && got == ["status"])
        #expect(!ACAutomationServer.isMutating("POST", path: "/agent-update"))
        #expect(client.apply(try #require(JSONSerialization.jsonObject(with: r.1) as? [String: Any])) && client.rows == snapshot.rows)
    }
}

/// A Sidecar as its /agents routes answer: installs move on at each look.
@MainActor private final class FakeSidecar {
    var agents: [[String: Any]]
    var busyFor = 0
    var silent = false
    var fails: Set<String> = []
    private(set) var installed: [String] = []
    private var installing: String?

    init(_ agents: [[String: Any]]) { self.agents = agents }

    func call(_ method: String, _ path: String, _ body: [String: Any]?) -> (status: Int, json: [String: Any])? {
        if silent { return nil }
        if path == "/agents" {
            if let id = installing, let i = agents.firstIndex(where: { $0["id"] as? String == id }) {
                agents[i]["phase"] = "installed"
                if fails.contains(id) { agents[i]["error"] = "no network" } else { agents[i]["version"] = "2.0" }
                installing = nil
                var now = agents; now[i]["phase"] = "installing"
                return (200, ["agents": now, "busy": true, "scanning": false])
            }
            return (200, ["agents": agents, "busy": false, "scanning": false])
        }
        if busyFor > 0 { busyFor -= 1; return (409, ["error": "busy"]) }
        guard path == "/agents/install", let id = (body?["ids"] as? [String])?.first else { return (404, [:]) }
        installed.append(id); installing = id
        return (200, ["ok": true])
    }
}

@Suite("Updating a native machine's agents") @MainActor
struct MachineAgentUpdateTests {
    private func run(_ s: FakeSidecar, cancelled: @escaping () -> Bool = { false })
        async -> (result: Result<Set<Profile.Tool>, MachineAgentUpdate.Failure>, shown: [Profile.Tool: AgentUpdateModel.AgentRow.Phase]) {
        var shown: [Profile.Tool: AgentUpdateModel.AgentRow.Phase] = [:]
        let r = await MachineAgentUpdate.run(call: { s.call($0, $1, $2) }, begin: { _ in }, show: { shown[$0] = $1 },
                                             cancelled: cancelled, every: 0.001, patience: 3)
        return (r, shown)
    }

    @Test("Only what's installed is updated, after an install already running there")
    func installs() async {
        let s = FakeSidecar([["id": "claude", "phase": "installed", "version": "1.0"], ["id": "codex", "phase": "missing"],
                             ["id": "somethingnew", "phase": "installed", "version": "1"]])
        s.busyFor = 2
        let r = await run(s)
        #expect(r.result == .success([.claude]))
        #expect(s.installed == ["claude"])
        #expect(r.shown[.claude] == .done(before: "1.0", after: "2.0"))
    }

    @Test("A failed installer is a failure though the old copy is still there, and restarts nothing")
    func failure() async {
        let s = FakeSidecar([["id": "claude", "phase": "installed", "version": "1.0"], ["id": "codex", "phase": "installed", "version": "1.0"]])
        s.fails = ["claude"]
        let r = await run(s)
        #expect(r.result == .success([.codex]))
        #expect(r.shown[.claude] == .failed("no network"))
    }

    @Test("A machine that's silent, or whose Sidecar is too old, says so")
    func unreachable() async {
        let s = FakeSidecar([]); s.silent = true
        guard case .failure = await run(s).result else { Issue.record("a silent machine passed"); return }
        let old = await MachineAgentUpdate.run(call: { _, _, _ in (404, ["error": "Not available"]) }, begin: { _ in }, show: { _, _ in },
                                               cancelled: { false }, every: 0.001, patience: 3)
        #expect(old == .failure(.init(message: NSLocalizedString("Update Bromure Sidecar on this machine first.", comment: ""))))
    }

    @Test("Stop installs nothing more")
    func stop() async {
        let s = FakeSidecar([["id": "claude", "phase": "installed", "version": "1.0"]])
        #expect(await run(s, cancelled: { true }).result == .success([]))
        #expect(s.installed.isEmpty)
    }

    @Test("Stop doesn't wait for someone else's install to end")
    func stopWhileBusy() async {
        let s = FakeSidecar([["id": "claude", "phase": "installed", "version": "1.0"]])
        s.busyFor = .max
        var looks = 0
        #expect(await run(s, cancelled: { looks += 1; return looks > 4 }).result == .success([]))
        #expect(s.installed.isEmpty)
    }

    /// The attached list is empty just after a server starts.
    @Test("What a machine is owed outlives its absence for a day, then goes")
    func absence() {
        let m = UUID(), t = Date()
        var a = MachineAbsences()
        #expect(a.left(of: [m], attached: [], now: t).isEmpty)
        #expect(a.left(of: [m], attached: [], now: t + 23 * 3600).isEmpty)
        #expect(a.left(of: [m], attached: [m], now: t + 23.5 * 3600).isEmpty)   // back: counted anew
        #expect(a.left(of: [m], attached: [], now: t + 24 * 3600).isEmpty)
        #expect(a.left(of: [m], attached: [], now: t + 48 * 3600) == [m])
    }

    /// Restarting one without its conversation sends its first message again.
    @Test("Only an agent whose hooks report is restarted")
    func canRestart() {
        var s = AgentSession(profileID: UUID(), tool: .codex, title: "t", cwd: "/")
        #expect(!MachineAgentUpdate.canRestart(s))
        s.agentTranscriptID = "abc"; s.replies = 0
        #expect(!MachineAgentUpdate.canRestart(s))
        s.replies = 1
        #expect(MachineAgentUpdate.canRestart(s))
        s.replies = nil   // an older Sidecar doesn't count them
        #expect(MachineAgentUpdate.canRestart(s))
    }

    @Test("A row's agents to restart by hand cross the wire")
    func manual() {
        let row = AgentUpdateModel.Row(id: UUID(), name: "pc", accentHex: "#fff", phase: .finished, manual: 2)
        #expect(AgentUpdateModel.Row(wire: row.wire)?.manual == 2)
    }
}
