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
        let home = NSTemporaryDirectory() + "agent-update-\(UUID().uuidString)"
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
}
