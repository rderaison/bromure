import Foundation
import Testing
@testable import bromure_ac

/// Regression (E2E 26.2/26.3): each tab reports through one status file,
/// collected by the host about every half second. A report written before
/// then replaced the last one unread: an agent's Notification right after a
/// `done` lost the done, and the task never left In Progress.
@Suite("A tab's turn end isn't overwritten before the host reads it", .serialized)
struct StatusHookQueueTests {
    struct Hook {
        let root: URL, hook: URL, status: URL, env: [String: String]

        /// `worktree`: the reporting window's `@worktree` tag, per the fake tmux.
        init(worktree: String = "") throws {
            let fm = FileManager.default
            root = fm.temporaryDirectory.appendingPathComponent("hookq-\(UUID().uuidString)")
            let store = ProfileStore(rootDir: root)
            let seed = root.appendingPathComponent("seed")
            try store.writeHomeSeedFiles(for: Profile(name: "ws", tool: .claude, authMode: .token),
                                         into: seed, terminalDefaults: .fallback)
            let body = try String(contentsOf: seed.appendingPathComponent("files/.bromure/agent-status.sh"),
                                  encoding: .utf8)
            let outbox = root.appendingPathComponent("outbox")
            try fm.createDirectory(at: outbox.appendingPathComponent("agent"), withIntermediateDirectories: true)
            hook = root.appendingPathComponent("agent-status.sh")
            try body.replacingOccurrences(of: "/mnt/bromure-outbox", with: outbox.path)
                .replacingOccurrences(of: "/mnt/bromure-meta", with: root.appendingPathComponent("meta").path)
                .write(to: hook, atomically: true, encoding: .utf8)
            let bin = root.appendingPathComponent("bin")
            try fm.createDirectory(at: bin, withIntermediateDirectories: true)
            try "#!/bin/sh\ncase \"$*\" in *@worktree*) printf '%s\\n' '\(worktree)' ;; *) echo 3 ;; esac\n".write(to: bin.appendingPathComponent("tmux"), atomically: true, encoding: .utf8)
            chmod(bin.appendingPathComponent("tmux").path, 0o755)
            status = outbox.appendingPathComponent("agent/agent-status-3.txt")
            env = ["HOME": root.appendingPathComponent("home").path, "TMUX_PANE": "%1",
                   "PATH": bin.path + ":/usr/bin:/bin"]
        }

        /// Runs the hook with `signal`; seconds it took.
        func run(_ signal: String) throws -> TimeInterval {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = [hook.path, signal]
            p.environment = env
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = FileHandle.nullDevice
            let t0 = Date()
            try p.run(); p.waitUntilExit()
            return Date().timeIntervalSince(t0)
        }
        func read() -> String? { try? String(contentsOf: status, encoding: .utf8) }
        func pending(_ s: String) throws { try s.write(to: status, atomically: true, encoding: .utf8) }
    }

    @Test("a done the host hasn't collected yet is delivered before the next report")
    func doneThenNotification() throws {
        let h = try Hook(); defer { try? FileManager.default.removeItem(at: h.root) }
        try h.pending("done\n")
        // The host collects it a moment later, as its poll does.
        let collected = DispatchSemaphore(value: 0)
        var seen: String?
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.4) {
            seen = h.read(); try? FileManager.default.removeItem(at: h.status); collected.signal()
        }
        let took = try h.run("needsInput")
        collected.wait()
        #expect(seen?.hasPrefix("done") == true)
        #expect(h.read()?.hasPrefix("needsInput") == true)
        #expect(took >= 0.3)
    }

    @Test("a pending working is simply replaced, without waiting")
    func workingReplaced() throws {
        let h = try Hook(); defer { try? FileManager.default.removeItem(at: h.root) }
        try h.pending("working\n")
        let took = try h.run("done")
        #expect(h.read()?.hasPrefix("done") == true)
        #expect(took < 1)
    }

    @Test("a host that never collects holds a report at most ~1.5 s")
    func bounded() throws {
        let h = try Hook(); defer { try? FileManager.default.removeItem(at: h.root) }
        try h.pending("done\n")
        let took = try h.run("working")
        #expect(h.read()?.hasPrefix("working") == true)
        #expect(took >= 1.2 && took < 3)
    }

    // Finding CWE-362: a done whose tab no roster listed yet was finished on
    // the branch read later from `bromure:<index>` -- by then possibly
    // another tab's. The hook now reads it from its own pane, at the turn end.
    @Test("a done carries its own pane's branch; other reports don't")
    func doneCarriesBranch() throws {
        let h = try Hook(worktree: "wt/fix-it-2"); defer { try? FileManager.default.removeItem(at: h.root) }
        _ = try h.run("done")
        let done = try #require(h.read())
        #expect(AgentStatus.reportedWorktree(signal: done) == "wt/fix-it-2")
        try? FileManager.default.removeItem(at: h.status)
        _ = try h.run("working")
        #expect(AgentStatus.reportedWorktree(signal: h.read() ?? "") == nil)
    }

    @Test("a tag that isn't a wt/ branch is not reported")
    func badTagDropped() throws {
        for tag in ["", "main", "wt/", "wt/a b", "wt/x;rm"] {
            let h = try Hook(worktree: tag); defer { try? FileManager.default.removeItem(at: h.root) }
            _ = try h.run("done")
            let done = try #require(h.read())
            #expect(done.hasPrefix("done"))
            #expect(!done.contains("worktree"), "\(tag)")
        }
    }

    @Test("the host's parser takes only a well-formed worktree line")
    func parser() {
        #expect(AgentStatus.reportedWorktree(signal: "done\nsid\nship\nworktree wt/a-1") == "wt/a-1")
        #expect(AgentStatus.reportedWorktree(signal: "done\n\nworktree wt/a-1") == "wt/a-1")
        #expect(AgentStatus.reportedWorktree(signal: "done\nsid") == nil)
        #expect(AgentStatus.reportedWorktree(signal: "done\nworktree main") == nil)
        #expect(AgentStatus.reportedWorktree(signal: "done\nworktree wt/$(x)") == nil)
        #expect(AgentStatus.reportedWorktree(signal: "worktree wt/a") == nil)
    }

    @Test("the host no longer asks the guest for a done's branch by window index")
    func noLateLookup() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let ac = try String(contentsOf: root.appendingPathComponent("Sources/AgentCoding/BromureAC.swift"), encoding: .utf8)
        let fn = try #require(ac.range(of: "private func finishAgentTurn("))
        let body = String(ac[fn.upperBound...].prefix(800))
        #expect(!body.contains("guestExec"))
        #expect(!ac.contains("'#{@worktree}' 2>/dev/null\",\n                timeout: 8)"))
        #expect(ac.contains("reportedBranch: w == index ? AgentStatus.reportedWorktree(signal: signal) : nil"))
        // The hook's branch wins over the roster's tab at that index.
        #expect(ac.contains("finishAgentTurn(id, index: index, branch: reportedBranch ?? tab.worktreeBranch)"))
        #expect(ac.contains("finishAgentTurn(id, index: index, branch: reportedBranch ?? tab?.worktreeBranch)"))
    }
}
