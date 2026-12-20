import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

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

    @Test("the seeded hook snapshots only turn boundaries in its Git checkout")
    func turnCheckpoints() throws {
        let h = try Hook()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: h.root) }
        let meta = h.root.appendingPathComponent("meta")
        let repo = h.root.appendingPathComponent("project")
        try fm.createDirectory(at: repo, withIntermediateDirectories: true)
        try fm.createDirectory(at: meta, withIntermediateDirectories: true)
        try SessionDisk.writeBuiltInMCPServers(into: meta)
        // Linux ships timeout. The macOS harness only needs to forward its command.
        let timeout = h.root.appendingPathComponent("bin/timeout")
        try "#!/bin/sh\nshift 3\nexec \"$@\"\n".write(to: timeout, atomically: true, encoding: .utf8)
        chmod(timeout.path, 0o755)
        func execute(_ argv: [String], event: String = "") throws -> String {
            let p = Process(), input = Pipe(), output = Pipe()
            p.executableURL = URL(fileURLWithPath: argv[0])
            p.arguments = Array(argv.dropFirst())
            p.environment = h.env
            p.currentDirectoryURL = repo
            p.standardInput = input
            p.standardOutput = output
            try p.run()
            input.fileHandleForWriting.write(Data("{\"hook_event_name\":\"\(event)\"}".utf8))
            input.fileHandleForWriting.closeFile()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            #expect(p.terminationStatus == 0)
            return String(decoding: data, as: UTF8.self)
        }
        _ = try execute(["/usr/bin/git", "init", "-q"])
        _ = try execute(["/bin/sh", h.hook.path, "working"], event: "UserPromptSubmit")
        _ = try execute(["/bin/sh", h.hook.path, "working"], event: "PreToolUse")
        try "edit".write(to: repo.appendingPathComponent("file"), atomically: true, encoding: .utf8)
        _ = try execute(["/bin/sh", h.hook.path, "stop"], event: "Stop")
        let refs = try execute(["/usr/bin/git", "for-each-ref", "--sort=refname", "--format=%(subject)", "refs/bromure/turns"])
        #expect(refs == "Before turn\nAfter turn\n")
    }

    /// What the stand-in host collected (set on its queue, read after the
    /// semaphore: a class, as Swift 6 wants for a capture that's mutated).
    final class Seen: @unchecked Sendable { var value: String? }

    @Test("a done the host hasn't collected yet is delivered before the next report")
    func doneThenNotification() throws {
        let h = try Hook(); defer { try? FileManager.default.removeItem(at: h.root) }
        try h.pending("done\n")
        // The host collects it a moment later, as its poll does.
        let collected = DispatchSemaphore(value: 0)
        let seen = Seen()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.4) {
            seen.value = h.read(); try? FileManager.default.removeItem(at: h.status); collected.signal()
        }
        let took = try h.run("needsInput")
        collected.wait()
        #expect(seen.value?.hasPrefix("done") == true)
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
        let root = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let ac = try String(contentsOf: root.appendingPathComponent("Sources/AgentCoding/BromureAC.swift"), encoding: .utf8)
        let fn = try #require(ac.range(of: "private func finishAgentTurn("))
        let body = String(ac[fn.upperBound...].prefix(2000))
        // The only guest call left asks by window id (TabIdentity), never
        // by `bromure:<index>`.
        #expect(body.components(separatedBy: "guestExec(").count - 1 == 1)
        #expect(body.contains("command: tab.lookup"))
        #expect(!body.contains("bromure:"))
        #expect(!ac.contains("'#{@worktree}' 2>/dev/null\",\n                timeout: 8)"))
        #expect(ac.contains("let branch = Self.turnBranch(signal: signal, filedUnder: index, route: route)"))
        #expect(ac.contains("routedTab: branch == nil && w != index ? route.owner.flatMap(TabIdentity.init) : nil,"))
        // The hook's branch wins over the roster's tab at that index.
        #expect(ac.contains("finishAgentTurn(id, index: index, branch: reportedBranch ?? tab.worktreeBranch,"))
        #expect(ac.contains("finishAgentTurn(id, index: index, branch: reportedBranch ?? tab?.worktreeBranch,"))
    }

    // Finding: "Rerouted Codex turn end loses branch before roster catches
    // up". A report Codex's shared server filed under tab 1 for the session
    // in tab 2: tab 1's pane branch is not tab 2's.
    private static let ws = UUID()
    private static let convA = "0199aaaa-0000-7000-8000-00000000000a"
    private static let convB = "0199bbbb-0000-7000-8000-00000000000b"
    private static let boot = "3f2504e0-4f89-11d3-9a0c-0305e82c3301"

    private static func sessions(fresh windowID: String? = "@7", boot: String? = boot,
                                 branch: String? = nil) -> [AgentSession] {
        var idle = AgentSession(profileID: ws, tool: .codex, title: "first", cwd: "~/a", windowIndex: 1)
        idle.agentTranscriptID = convA
        var fresh = AgentSession(profileID: ws, tool: .codex, title: "second", cwd: "~/b", windowIndex: 2)
        fresh.windowID = windowID; fresh.bootID = boot; fresh.worktreeBranch = branch
        return [idle, fresh]
    }

    @Test("a re-routed turn end never takes the pane's branch; it takes the routed session's")
    func reroutedBranch() throws {
        let signal = "done\n\(Self.convB)\nworktree wt/first-tab"
        let route = try #require(AgentSessionStore.statusRoute(index: 1, conversation: Self.convB,
                                                               profileID: Self.ws, sessions: Self.sessions()))
        #expect(route.window == 2 && route.owner?.title == "second")
        // No branch on the session yet: none (the guest is asked by id instead).
        #expect(ACAppDelegate.turnBranch(signal: signal, filedUnder: 1, route: route) == nil)
        let known = try #require(AgentSessionStore.statusRoute(index: 1, conversation: Self.convB, profileID: Self.ws,
                                                               sessions: Self.sessions(branch: "wt/second-tab")))
        #expect(ACAppDelegate.turnBranch(signal: signal, filedUnder: 1, route: known) == "wt/second-tab")
        // Not re-routed: the hook's own pane's.
        let own = try #require(AgentSessionStore.statusRoute(index: 1, conversation: Self.convA,
                                                             profileID: Self.ws, sessions: Self.sessions()))
        #expect(own.window == 1)
        #expect(ACAppDelegate.turnBranch(signal: "done\n\(Self.convA)\nworktree wt/first-tab", filedUnder: 1,
                                         route: own) == "wt/first-tab")
        // statusWindow still answers as before.
        #expect(AgentSessionStore.statusWindow(index: 1, conversation: Self.convB, profileID: Self.ws,
                                               sessions: Self.sessions()) == 2)
    }

    @Test("the routed tab is asked for by window id, in its boot, and only while still at its index")
    func routedLookup() throws {
        let s = Self.sessions()[1]
        let tab = try #require(ACAppDelegate.TabIdentity(s))
        #expect(tab.lookup.contains("-t '@7'") && tab.lookup.contains("= '\(Self.boot)'"))
        #expect(!tab.lookup.contains("bromure:"))
        #expect(ACAppDelegate.TabIdentity.branch(in: "2 wt/second-tab\n", index: 2) == "wt/second-tab")
        #expect(ACAppDelegate.TabIdentity.branch(in: "3 wt/second-tab", index: 2) == nil)   // moved
        #expect(ACAppDelegate.TabIdentity.branch(in: "", index: 2) == nil)                  // gone, other boot
        #expect(ACAppDelegate.TabIdentity.branch(in: "2 main", index: 2) == nil)
        #expect(ACAppDelegate.TabIdentity.branch(in: "2 wt/$(x)", index: 2) == nil)
        // Guest-sourced ids outside their shapes never reach a command.
        for (w, b) in [("@7;x", Self.boot), ("7", Self.boot), ("@7", "x' ; rm"), ("@7", nil), (nil, Self.boot)] as [(String?, String?)] {
            var bad = s; bad.windowID = w; bad.bootID = b
            #expect(ACAppDelegate.TabIdentity(bad) == nil)
        }
    }
}
