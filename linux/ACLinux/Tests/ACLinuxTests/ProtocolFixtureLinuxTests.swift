import Foundation
import Testing
@testable import ACLinux

/// The cases every host answers alike (Tests/Fixtures/protocol), for the code
/// the Linux daemon builds: AgentPhrases (menu.json), BranchMergeCommands and
/// AgentSession's slugs (branch-names.json; `runSlugs` is the Sidecar's
/// WorktreeNames, not built here), and the landed check (merge-landed.json).
/// macOS: Tests/AgentCodingTests/Sidecar/ProtocolFixtureTests.swift.
@Suite("Protocol fixtures, on Linux")
struct ProtocolFixtureLinuxTests {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func load<T: Decodable>(_ name: String, as type: T.Type) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(contentsOf: Self.root.appendingPathComponent("Tests/Fixtures/protocol/\(name)")))
    }

    @Test("menus and approvals")
    func menus() throws {
        struct Case: Decodable { var name: String, agent: String?, screen: String, open: Bool }
        let cases = try load("menu.json", as: [Case].self)
        #expect(!cases.isEmpty)
        for c in cases {
            // The caller trims a mostly blank window, as the Mac's test does.
            let end = c.screen.lastIndex { !$0.isWhitespace }.map(c.screen.index(after:)) ?? c.screen.startIndex
            #expect(AgentPhrases.menuOpen(String(c.screen[..<end]), agent: c.agent) == c.open, "\(c.name)")
        }
    }

    @Test("branch names")
    func branchNames() throws {
        struct File: Decodable {
            struct Slug: Decodable { var name: String, slug: String }
            var safe: [String], unsafe: [String], slugs: [Slug]
        }
        let f = try load("branch-names.json", as: File.self)
        for n in f.safe { #expect(BranchMergeCommands.isSafeBranchName(n), "\(n)") }
        for n in f.unsafe { #expect(!BranchMergeCommands.isSafeBranchName(n), "\(n)") }
        for s in f.slugs { #expect(AgentSession.worktreeSlug(s.name) == s.slug, "\(s.name)") }
    }

    @Test("a merge that has landed")
    func landed() throws {
        struct Case: Decodable {
            var name: String, landed: Bool, committed: Bool, merged: Bool
            var uncommitted: Bool, target: String, tipKnown: Bool
        }
        let who = ["PATH": "/usr/bin:/bin", "HOME": "/var/empty", "GIT_CONFIG_GLOBAL": "/dev/null",
                   "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t"]
        func sh(_ s: String) throws -> String {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", s]
            p.environment = who
            let out = FileManager.default.temporaryDirectory.appendingPathComponent("landed-out-\(UUID().uuidString)")
            FileManager.default.createFile(atPath: out.path, contents: nil)
            defer { try? FileManager.default.removeItem(at: out) }
            let fh = try FileHandle(forWritingTo: out)
            p.standardOutput = fh
            p.standardError = FileHandle.nullDevice
            try p.run()
            p.waitUntilExit()
            try fh.close()
            #expect(p.terminationStatus == 0, "\(s)")
            return String(decoding: try Data(contentsOf: out), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let q = BranchMergeCommands.q
        for c in try load("merge-landed.json", as: [Case].self) {
            for squash in [false, true] {
                let home = NSTemporaryDirectory() + "landed-\(UUID().uuidString)"
                defer { try? FileManager.default.removeItem(atPath: home) }
                let root = home + "/repo", wt = home + "/wt"
                _ = try sh("set -e; mkdir -p \(q(root)); cd \(q(root)); git init -q -b main; echo a > a; git add a; git commit -qm a; git worktree add -q -b wt/x \(q(wt))")
                let tip = c.tipKnown ? try sh(BranchMergeCommands.tipCommand(root: root, branch: "wt/x")) : nil
                if c.committed { _ = try sh("cd \(q(wt)) && echo work > new && git add new && git commit -qm work") }
                if c.merged {
                    _ = try sh("cd \(q(root)) && git merge -q " + (squash ? "--squash wt/x && git commit -qm squashed" : "wt/x"))
                }
                if c.uncommitted { _ = try sh("echo note > \(q(wt + "/note"))") }
                let out = try sh(BranchMergeCommands.landedCheck(root: root, branch: "wt/x", into: c.target, squash: squash,
                                                                 sourceDir: wt, startTip: tip))
                #expect((out == "merged") == c.landed, "\(c.name), squash \(squash)")
            }
        }
    }
}
