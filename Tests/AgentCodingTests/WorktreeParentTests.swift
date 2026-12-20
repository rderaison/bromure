import Foundation
import Testing
@testable import bromure_ac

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
