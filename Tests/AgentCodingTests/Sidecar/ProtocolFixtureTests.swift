import Foundation
import Testing
@testable import bromure_ac

/// The cases every host answers alike (Tests/Fixtures/protocol): the Mac
/// Sidecar's code, and Bromure AC's that it shares. The Windows Sidecar's
/// Go tests read the same files.
@Suite("Protocol fixtures")
struct ProtocolFixtureTests {
    private func load<T: Decodable>(_ name: String, as type: T.Type) throws -> T {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Fixtures/protocol/\(name)")
        return try JSONDecoder().decode(T.self, from: Data(contentsOf: url))
    }

    @Test("menus and approvals")
    func menus() throws {
        struct Case: Decodable { var name: String, agent: String?, screen: String, open: Bool }
        for c in try load("menu.json", as: [Case].self) {
            // The caller trims a mostly blank window (the Mac Sidecar's
            // Tmux.menuOpen does); AgentPhrases itself doesn't yet.
            let end = c.screen.lastIndex { !$0.isWhitespace }.map(c.screen.index(after:)) ?? c.screen.startIndex
            #expect(AgentPhrases.menuOpen(String(c.screen[..<end]), agent: c.agent) == c.open, "\(c.name)")
        }
    }

    @Test("the agent in front")
    func foreground() throws {
        struct File: Decodable {
            struct Command: Decodable { var command: String, agent: String?, windows: Bool? }
            struct Terminal: Decodable {
                struct Process: Decodable { var command: String, foreground: Bool }
                var name: String, agent: String?, processes: [Process]
            }
            var commands: [Command], terminals: [Terminal]
        }
        let f = try load("foreground-agent.json", as: File.self)
        for c in f.commands where c.windows != true {
            #expect(AgentProgram.tool(c.command) == c.agent, "\(c.command)")
        }
        for t in f.terminals {
            let ps = t.processes.enumerated()
                .map { "ttys003  100 \($1.foreground ? 100 : 200 + $0) \($1.command)" }.joined(separator: "\n")
            #expect(ForegroundGroup.agent(ps: ps, tty: "ttys003") == t.agent, "\(t.name)")
        }
    }

    @Test("branch names")
    func branchNames() throws {
        struct File: Decodable {
            struct Slug: Decodable { var name: String, slug: String }
            struct Run: Decodable { var valid: [String], invalid: [String] }
            var safe: [String], unsafe: [String], slugs: [Slug], runSlugs: Run
        }
        let f = try load("branch-names.json", as: File.self)
        for n in f.safe { #expect(BranchMergeCommands.isSafeBranchName(n), "\(n)") }
        for n in f.unsafe { #expect(!BranchMergeCommands.isSafeBranchName(n), "\(n)") }
        for n in f.runSlugs.valid { #expect(WorktreeNames.isBranchSlug(n), "\(n)") }
        for n in f.runSlugs.invalid { #expect(!WorktreeNames.isBranchSlug(n), "\(n)") }
        for s in f.slugs {
            #expect(WorktreeNames.slug(s.name) == s.slug, "\(s.name)")
            #expect(AgentSession.worktreeSlug(s.name) == s.slug, "\(s.name)")
        }
    }

    @Test("a merge that has landed")
    func landed() throws {
        struct Case: Decodable {
            var name: String, landed: Bool, committed: Bool, merged: Bool
            var uncommitted: Bool, target: String, tipKnown: Bool
        }
        let who = ["PATH": "/usr/bin:/bin", "HOME": "/var/empty", "GIT_CONFIG_GLOBAL": "/dev/null",
                   "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t"]
        func sh(_ s: String) -> String {
            let r = HostProcess.run(executable: "/bin/sh", args: ["-c", s], env: who, timeout: 60)
            #expect(r.status == 0, "\(s): \(r.stderr)")
            return r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let q = BranchMergeCommands.q
        for c in try load("merge-landed.json", as: [Case].self) {
            for squash in [false, true] {
                let home = NSTemporaryDirectory() + "landed-\(UUID().uuidString)"
                defer { try? FileManager.default.removeItem(atPath: home) }
                let root = home + "/repo", wt = home + "/wt"
                _ = sh("set -e; mkdir -p \(q(root)); cd \(q(root)); git init -q -b main; echo a > a; git add a; git commit -qm a; git worktree add -q -b wt/x \(q(wt))")
                let tip = c.tipKnown ? sh(BranchMergeCommands.tipCommand(root: root, branch: "wt/x")) : nil
                if c.committed { _ = sh("cd \(q(wt)) && echo work > new && git add new && git commit -qm work") }
                if c.merged {
                    _ = sh("cd \(q(root)) && git merge -q " + (squash ? "--squash wt/x && git commit -qm squashed" : "wt/x"))
                }
                if c.uncommitted { _ = sh("echo note > \(q(wt + "/note"))") }
                let out = sh(BranchMergeCommands.landedCheck(root: root, branch: "wt/x", into: c.target, squash: squash,
                                                             sourceDir: wt, startTip: tip))
                #expect((out == "merged") == c.landed, "\(c.name), squash \(squash)")
            }
        }
    }
}
