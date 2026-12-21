import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

// The branch an agent's task branch is merged back into: where the work
// forked from, not whatever the repository folder has checked out.

@Suite("Task worktree parent branch")
struct WorktreeParentTests {
    private func sh(_ script: String, in dir: URL) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-c", script]
        p.currentDirectoryURL = dir
        var env = ProcessInfo.processInfo.environment
        env["HOME"] = dir.path   // no real registry
        env["GIT_CONFIG_NOSYSTEM"] = "1"
        p.environment = env
        let out = Pipe(); p.standardOutput = out; p.standardError = Pipe()
        try p.run(); p.waitUntilExit()
        return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }

    @Test("the fork point wins over the folder's checkout")
    func forkPoint() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wtparent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        _ = try sh("""
            set -e
            git init -q -b main repo && cd repo
            git -c user.name=t -c user.email=t@t commit -q --allow-empty -m root
            git branch older
            git checkout -q -b dev
            git -c user.name=t -c user.email=t@t commit -q --allow-empty -m dev1
            git -c user.name=t -c user.email=t@t commit -q --allow-empty -m dev2
            git worktree add -q -b wt/task ../task dev
            git -C ../task -c user.name=t -c user.email=t@t commit -q --allow-empty -m work
            git checkout -q older      # the folder sits on an unrelated branch
            """, in: dir)
        let repo = dir.appendingPathComponent("repo").path
        let out = try sh(CodingTaskEngine.worktreeMetadataCommand(repoPath: repo, branch: "wt/task"), in: dir)
            .split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        #expect(out.count >= 3)
        #expect(out[0].hasSuffix("/task"))            // the worktree
        #expect(out[1] == "dev")                      // where it forked from, not "older"
        // The folder on a task branch (here the task's own): never the parent.
        _ = try sh("cd repo && git checkout -q --detach && git branch -f wt/other wt/task", in: dir)
        let detached = try sh(CodingTaskEngine.worktreeMetadataCommand(repoPath: repo, branch: "wt/task"), in: dir)
            .split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        #expect(detached[1] == "dev")
    }

    /// Finding (CWE-78): the branch, a name git accepts with `'`, `"`, `;`
    /// or `$(` in it, was spliced into quoted strings of this command.
    @Test("a branch name holding shell syntax is a name, never a command")
    func shellSyntaxInBranch() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wtparent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let marker = dir.appendingPathComponent("pwned").path
        let branch = "wt/x';touch${IFS}\(marker);'\";touch${IFS}\(marker);\""
        #expect(CodingTaskEngine.isSafeBranchName(branch))
        _ = try sh("""
            set -e
            git init -q -b main repo && cd repo
            git -c user.name=t -c user.email=t@t commit -q --allow-empty -m root
            git checkout -q -b dev
            git -c user.name=t -c user.email=t@t commit -q --allow-empty -m dev1
            git worktree add -q -b \(CodingTaskEngine.shellQuote(branch)) ../task dev
            git checkout -q main
            """, in: dir)
        let repo = dir.appendingPathComponent("repo").path
        let out = try sh(CodingTaskEngine.worktreeMetadataCommand(repoPath: repo, branch: branch), in: dir)
            .split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        #expect(!FileManager.default.fileExists(atPath: marker))
        #expect(out.count >= 2 && out[0].hasSuffix("/task") && out[1] == "dev")
    }

    /// "Coding tasks with a sub-worktree show up as errors": a delivery made
    /// as the brief said -- its worktree in ~/.bromure/worktrees/<repo>/<folder>
    /// on the task's branch, here stacked on another task's branch -- read
    /// as "no worktree found": the lookup asked only the session's folder,
    /// the agent's home, which is no repository.
    @Test("found in the brief's folder when the session's own folder isn't the repository; stacked, its parent is still the trunk")
    func foundOutsideSessionFolder() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wtparent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = "git -c user.name=t -c user.email=t@t commit -q --allow-empty -m"
        _ = try sh("""
            set -e
            mkdir -p work && git init -q -b main work/repo && cd work/repo
            \(c) root
            git worktree add -q -b wt/first-task "$HOME/.bromure/worktrees/repo-main/first-task" main
            git -C "$HOME/.bromure/worktrees/repo-main/first-task" \(c.replacingOccurrences(of: "git ", with: "")) first
            git worktree add -q -b wt/second-task "$HOME/.bromure/worktrees/repo-main/second-task" wt/first-task
            git -C "$HOME/.bromure/worktrees/repo-main/second-task" \(c.replacingOccurrences(of: "git ", with: "")) second
            git worktree add -q -b wt/elsewhere "$HOME/.bromure/worktrees/repo-main/third-task" main
            """, in: dir)
        let home = dir.path   // the session's folder: no repository
        let out = try sh(CodingTaskEngine.worktreeMetadataCommand(repoPath: home, branch: "wt/second-task"), in: dir)
            .split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        #expect(out.count >= 3, "\(out)")
        #expect(out.first?.hasSuffix("/.bromure/worktrees/repo-main/second-task") == true, "\(out)")
        #expect(out.count >= 3 && out[1] == "main")   // a task branch is never the parent
        #expect(out.count >= 3 && out[2].hasSuffix("/work/repo"))
        // A folder of that name on another branch isn't the task's.
        let other = try sh(CodingTaskEngine.worktreeMetadataCommand(repoPath: home, branch: "wt/third-task"), in: dir)
        #expect(other.isEmpty)
        // No such folder anywhere: nothing.
        #expect(try sh(CodingTaskEngine.worktreeMetadataCommand(repoPath: home, branch: "wt/none"), in: dir).isEmpty)
    }

    /// Two repositories, each with a board worktree in the folder `same`
    /// on its own branch `wt/same`; `a`'s optionally gone.
    static func twoRepos(_ dir: URL, aGone: Bool, run: (String) throws -> String) throws {
        let c = "-c user.name=t -c user.email=t@t commit -q --allow-empty -m"
        _ = try run("""
            set -e
            for r in a b; do
              mkdir -p work && git init -q -b main work/$r && git -C work/$r \(c) root
              git -C work/$r worktree add -q -b wt/same "$HOME/.bromure/worktrees/$r/same" main
            done
            \(aGone ? "git -C work/a worktree remove --force \"$HOME/.bromure/worktrees/a/same\"" : "true")
            """)
    }

    /// Finding: "Destroying a board task can force-remove another
    /// repository's matching worktree". Branch names are each repository's
    /// own: a folder of the task's name on the same branch in another
    /// repository isn't the task's.
    @Test("the finding: the brief's folder in another repository is never the task's repository's")
    func otherRepositoryNotTaken() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wtparent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Self.twoRepos(dir, aGone: true) { try sh($0, in: dir) }
        let a = dir.appendingPathComponent("work/a").path
        func lines(_ repo: String, others: Bool = true) throws -> [String] {
            try sh(CodingTaskEngine.worktreeMetadataCommand(repoPath: repo, branch: "wt/same", searchOthers: others), in: dir)
                .split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        }
        // The session in `a`, whose checkout is gone: `a`, never `b`.
        let fromA = try lines(a)
        #expect(fromA.count >= 3 && fromA[0].isEmpty, "\(fromA)")
        #expect(fromA.count >= 3 && fromA[2].hasSuffix("/work/a"), "\(fromA)")
        #expect(!fromA.joined().contains("/work/b") && !fromA.joined().contains("worktrees/b"))
        // From the home folder only `b` has it: found (a delivery), unless
        // the caller asks for the session's repository alone.
        let fromHome = try lines(dir.path)
        #expect(fromHome.first?.hasSuffix("/.bromure/worktrees/b/same") == true, "\(fromHome)")
        #expect(try lines(dir.path, others: false).joined().isEmpty)
    }

    /// Finding: "Board misses a delivered worktree when the session starts
    /// in a different Git repository". The assignee started in repository
    /// `a` and made the brief's worktree in `b`, as the brief said: `a`'s
    /// own-checkouts rule turned the only match away, and the card sat in
    /// Review with no diff. A session's folder isn't the task's repository.
    @Test("the finding: a session started in one repository delivers the only matching checkout of another")
    func sessionInOtherRepo() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wtparent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Self.twoRepos(dir, aGone: true) { try sh($0, in: dir) }
        let a = dir.appendingPathComponent("work/a").path
        func lines(_ repo: String, session: Bool) throws -> [String] {
            try sh(CodingTaskEngine.worktreeMetadataCommand(repoPath: repo, branch: "wt/same", sessionFolder: session), in: dir)
                .split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        }
        let delivered = try lines(a, session: true)
        #expect(delivered.first?.hasSuffix("/.bromure/worktrees/b/same") == true, "\(delivered)")
        #expect(delivered.count >= 3 && delivered[2].hasSuffix("/work/b"), "\(delivered)")
        // The task's own repository `a`: still only its checkouts.
        #expect(!(try lines(a, session: false)).joined().contains("worktrees/b"))
        // The board's delivery lookup asks with the session's folder as such.
        let top = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let dispatch = try String(contentsOf: top.appendingPathComponent("Sources/AgentCoding/TaskDispatch.swift"), encoding: .utf8)
        #expect(dispatch.contains("repoPath: s.cwd, sessionFolder: true)"))
        // Found in two repositories from a third one's session: neither.
        let both = dir.appendingPathComponent("both")
        try FileManager.default.createDirectory(at: both, withIntermediateDirectories: true)
        try Self.twoRepos(both, aGone: false) { try sh($0, in: both) }
        let c = both.appendingPathComponent("work/c").path
        _ = try sh("git init -q -b main '\(c)'", in: both)
        let neither = try sh(CodingTaskEngine.worktreeMetadataCommand(repoPath: c, branch: "wt/same", sessionFolder: true), in: both)
        #expect(neither.split(separator: "\n", omittingEmptySubsequences: false).first?.isEmpty == true, "\(neither)")
        #expect(!neither.contains("/.bromure/worktrees/"), "\(neither)")
    }

    @Test("the same folder and branch in two repositories, the session outside both: neither")
    func ambiguousNeither() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wtparent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Self.twoRepos(dir, aGone: false) { try sh($0, in: dir) }
        #expect(try sh(CodingTaskEngine.worktreeMetadataCommand(repoPath: dir.path, branch: "wt/same"), in: dir).isEmpty)
    }

    /// Finding: "Board delivery lookup skips repositories whose names start
    /// with a dot". The brief names ~/.bromure/worktrees/<repo>/<folder>
    /// with the repository's name as is; for `.dotfiles` the lookup's `*`
    /// skipped it, and the delivery read as "no worktree found".
    @Test("the finding: a .dotfiles repository's delivery is found with the session outside it, and listed")
    func dotRepoFound() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wtparent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = "git -c user.name=t -c user.email=t@t commit -q --allow-empty -m"
        _ = try sh("""
            set -e
            mkdir -p work && git init -q -b main work/.dotfiles && cd work/.dotfiles
            \(c) root
            git worktree add -q -b wt/dot-task "$HOME/.bromure/worktrees/.dotfiles/dot-task" main
            """, in: dir)
        let out = try sh(CodingTaskEngine.worktreeMetadataCommand(repoPath: dir.path, branch: "wt/dot-task"), in: dir)
            .split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        #expect(out.count >= 3, "\(out)")
        #expect(out.first?.hasSuffix("/.bromure/worktrees/.dotfiles/dot-task") == true, "\(out)")
        #expect(out.count >= 3 && out[1] == "main")
        #expect(out.count >= 3 && out[2].hasSuffix("/work/.dotfiles"))
        // The worktree list has it too.
        #expect(try sh(WorktreeEntry.guestCommand, in: dir).contains("/.bromure/worktrees/.dotfiles/dot-task\t"))
        // Nothing of that name: nothing, and no `.`/`..` walked into.
        #expect(try sh(CodingTaskEngine.worktreeMetadataCommand(repoPath: dir.path, branch: "wt/none"), in: dir).isEmpty)
    }
}

