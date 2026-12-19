import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

/// Board task "Coding task closed by mistake on error": a task's agent (omp)
/// lost its LLM server mid-task, its turn ended (omp's agent_end → `done`),
/// and the card moved to Review — then the agent recovered and went on
/// working. A turn's end is not the task done: a task told to hand itself in
/// (`agent-status.sh handin`, board_ready_for_review, or the user's Move to
/// Review) leaves In Progress only then.
@Suite("A task moves to Review on a hand-in, not on any turn's end")
@MainActor
struct TaskHandInTests {
    private func board() -> (CodingTaskStore, CodingTaskEngine) {
        let s = CodingTaskStore(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("handin-\(UUID().uuidString).json"))
        return (s, CodingTaskEngine(store: s, delegate: nil))
    }

    private func running(_ s: CodingTaskStore, explicit: Bool?) -> CodingTask {
        var t = CodingTask(title: "Bind conversion", profileID: UUID())
        t.stage = .inProgress
        t.branchSlug = "bind-conversion-261218-1200"
        t.startedAt = Date()
        t.explicitHandIn = explicit
        s.upsert(t)
        return t
    }

    private func settle(_ s: CodingTaskStore, _ id: UUID, until stage: CodingTask.Stage) async {
        for _ in 0..<100 where s.task(id)?.stage != stage {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    @Test("a plain turn end leaves a hand-in task In Progress, marked")
    func plainTurnEndStays() async {
        let (s, engine) = board()
        let t = running(s, explicit: true)
        engine.agentFinished(profileID: t.profileID, worktreeBranch: "wt/" + t.branchSlug!)
        try? await Task.sleep(nanoseconds: 200_000_000)
        #expect(s.task(t.id)?.stage == .inProgress)
        #expect(s.task(t.id)?.turnEndedAt != nil)
        #expect(s.task(t.id)?.testingAt == nil)
    }

    @Test("a hand-in moves it to Review and clears the mark")
    func handInMoves() async {
        let (s, engine) = board()
        let t = running(s, explicit: true)
        let branch = "wt/" + t.branchSlug! + "-2"   // the guest's uniquified one
        engine.agentFinished(profileID: t.profileID, worktreeBranch: branch)
        #expect(s.task(t.id)?.turnEndedAt != nil)
        engine.agentFinished(profileID: t.profileID, worktreeBranch: branch, handIn: true)
        await settle(s, t.id, until: .testing)
        #expect(s.task(t.id)?.stage == .testing)
        #expect(s.task(t.id)?.branch == branch)
        #expect(s.task(t.id)?.turnEndedAt == nil)
    }

    @Test("a task launched before hand-ins existed still moves on a plain turn end")
    func olderTaskMoves() async {
        let (s, engine) = board()
        let t = running(s, explicit: nil)
        engine.agentFinished(profileID: t.profileID, worktreeBranch: "wt/" + t.branchSlug!)
        await settle(s, t.id, until: .testing)
        #expect(s.task(t.id)?.stage == .testing)
        #expect(s.task(t.id)?.turnEndedAt == nil)
    }

    @Test("Move to Review and board_ready_for_review are hand-ins")
    func manualAndMCPHandIns() async {
        let (s, engine) = board()
        let a = running(s, explicit: true)
        engine.agentFinished(profileID: a.profileID, worktreeBranch: "wt/" + a.branchSlug!)
        engine.moveToTesting(a.id)
        #expect(s.task(a.id)?.stage == .testing)
        #expect(s.task(a.id)?.turnEndedAt == nil)

        let b = running(s, explicit: true)
        engine.agentFinished(profileID: b.profileID, worktreeBranch: "wt/" + b.branchSlug!)
        #expect(engine.handToReview(profileID: b.profileID, worktreeBranch: "wt/" + b.branchSlug!))
        #expect(s.task(b.id)?.stage == .testing)
        #expect(s.task(b.id)?.turnEndedAt == nil)
    }

    @Test("a planning session still ends on a plain turn end once its phases are filed")
    func planningUnchanged() async {
        let (s, engine) = board()
        var p = CodingTask(title: "Plan me", profileID: UUID())
        p.branchSlug = "plan-plan-me-261218-1200"
        p.validationRequestedAt = Date().addingTimeInterval(-60)
        p.validatedAt = Date()   // filed: no round in flight
        p.explicitHandIn = true
        s.upsert(p)
        engine.agentFinished(profileID: p.profileID, worktreeBranch: "wt/" + p.branchSlug!)
        for _ in 0..<100 where s.task(p.id)?.planCompletedAt == nil {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(s.task(p.id)?.planCompletedAt != nil)
        #expect(s.task(p.id)?.stage == .backlog)
    }

    @Test("a landing agent's plain turn end still closes the post-landing grace")
    func landingUnchanged() {
        let (s, engine) = board()
        var t = CodingTask(title: "Landed", profileID: UUID())
        t.stage = .done
        t.branchSlug = "landed-261218-1200"
        t.explicitHandIn = true
        s.upsert(t)
        engine.landingGrace.insert(t.id)
        engine.agentFinished(profileID: t.profileID, worktreeBranch: "wt/" + t.branchSlug!)
        #expect(engine.landingGraceEnded.contains(t.id))
    }

    @Test("a hand-in is a done with a handin line; nothing else is")
    func parser() {
        let handIn = "done\n\nworktree wt/fix-x\nhandin"
        #expect(AgentStatus.handsIn(signal: handIn))
        #expect(AgentStatus(signal: handIn) == .done)
        #expect(AgentStatus.endsTurn(signal: handIn))
        #expect(AgentStatus.reportedWorktree(signal: handIn) == "wt/fix-x")
        #expect(AgentStatus.handsIn(signal: "done\ns-1\nhandin"))
        #expect(!AgentStatus.handsIn(signal: "done\ns-1\nworktree wt/fix-x"))
        // An older staged reporter writes the word itself: still a hand-in.
        #expect(AgentStatus.handsIn(signal: "handin\n"))
        #expect(AgentStatus(signal: "handin\n") == .done)
        #expect(AgentStatus.endsTurn(signal: "handin\n"))
        #expect(!AgentStatus.handsIn(signal: "needsInput\n\nhandin"))
        #expect(!AgentStatus.handsIn(signal: "idle\n\nhandin"))
        #expect(!AgentStatus.handsIn(signal: "done\nhandinx"))
        #expect(!AgentStatus.handsIn(signal: ""))
    }

    @Test("the hand-in reaches the engine from the status file")
    func hostWiring() throws {
        let top = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let ac = try String(contentsOf: top.appendingPathComponent("Sources/AgentCoding/BromureAC.swift"), encoding: .utf8)
        #expect(ac.contains("handIn: AgentStatus.handsIn(signal: signal))"))
        #expect(ac.contains("codingTaskEngine.agentFinished(profileID: id, worktreeBranch: branch, handIn: handIn)"))
        #expect(ac.components(separatedBy: "routedTab: routedTab, handIn: handIn)").count - 1 == 2)
    }

    @Test("prompts that hand in say handin; the planner and no hook do")
    func directives() throws {
        #expect(CodingTaskEngine.taskDirectives.contains("`sh ~/.bromure/agent-status.sh handin`"))
        #expect(!CodingTaskEngine.taskDirectives.contains("agent-status.sh done"))
        #expect(CodingTaskEngine.nudgePrompt.contains("agent-status.sh handin"))
        #expect(CodingTaskEngine.feedbackPrompt(comments: [ReviewComment(text: "x")]).contains("agent-status.sh handin"))
        #expect(CodingTaskEngine.plannerPrompt(for: CodingTask(title: "p", profileID: UUID()))
            .contains("agent-status.sh done"))
        // Hooks report states; a hand-in is only ever the agent's own.
        let top = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for f in ["Sources/AgentCoding/Resources/vm-setup/bromure-agentd.py",
                  "Sources/AgentCoding/HermesHook.swift", "Sources/AgentCoding/GuestAgentConfigs.swift"] {
            let src = try String(contentsOf: top.appendingPathComponent(f), encoding: .utf8)
            #expect(!Self.saysHandIn(src), "\(f) sends a hand-in")
        }
        #expect(!Self.saysHandIn(SessionDisk.kimiHooksTOML))
        #expect(!Self.saysHandIn(ProfileStore.grokStatusHooksJSON))
    }

    /// The word on its own ("handing" doesn't count).
    private static func saysHandIn(_ s: String) -> Bool {
        s.range(of: #"\bhandin\b"#, options: .regularExpression) != nil
    }

    #if !canImport(ACLinux)
    /// agent-status.sh as staged, run with `arg` in a fake tab (window 3 on
    /// `wt/fix-x`); stdin stays open unless `event` is written and closed.
    /// Returns the report it wrote (the tab's status file, or a hand-in's
    /// own), or nil when the script didn't finish. `outbox`: run against
    /// that one, files left as found (a later report's).
    private func runStatus(_ arg: String, event: String?, outbox shared: URL? = nil) throws -> String? {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("handin-hook-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let seed = root.appendingPathComponent("seed")
        try ProfileStore(rootDir: root).writeHomeSeedFiles(for: Profile(name: "ws", tool: .omp, authMode: .token),
                                                           into: seed, terminalDefaults: .fallback)
        let body = try String(contentsOf: seed.appendingPathComponent("files/.bromure/agent-status.sh"), encoding: .utf8)
        let outbox = shared ?? root.appendingPathComponent("outbox")
        try fm.createDirectory(at: outbox, withIntermediateDirectories: true)
        let before = Set((try? fm.contentsOfDirectory(atPath: outbox.path)) ?? [])
        let installed = try PolicyNoteDeliveryTests.installHook(
            body.replacingOccurrences(of: "d=/mnt/bromure-outbox", with: "d=\(outbox.path)"),
            root: root, meta: root.appendingPathComponent("meta"))
        let bin = root.appendingPathComponent("bin")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        try "#!/bin/sh\ncase \"$*\" in *@worktree*) echo wt/fix-x ;; *) echo 3 ;; esac\n"
            .write(to: bin.appendingPathComponent("tmux"), atomically: true, encoding: .utf8)
        chmod(bin.appendingPathComponent("tmux").path, 0o755)
        let home = root.appendingPathComponent("home")
        try fm.createDirectory(at: home.appendingPathComponent(".bromure"), withIntermediateDirectories: true)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = [installed.hook.path, arg]
        proc.environment = ["HOME": home.path, "TMUX_PANE": "%1", "PATH": bin.path + ":/usr/bin:/bin"]
        let input = Pipe()
        proc.standardInput = input; proc.standardOutput = Pipe()
        try proc.run()
        if let event {
            input.fileHandleForWriting.write(Data(#"{"hook_event_name":"\#(event)","session_id":"s-1"}"#.utf8))
            try input.fileHandleForWriting.close()
        }
        let deadline = Date().addingTimeInterval(15)
        while proc.isRunning && Date() < deadline { usleep(50_000) }
        defer { try? input.fileHandleForWriting.close() }
        guard !proc.isRunning else { proc.terminate(); return nil }
        if arg == "handin" {
            let made = try fm.contentsOfDirectory(atPath: outbox.path).filter { !before.contains($0) }
            guard made.count == 1, let name = made.first, AgentStatus.reportWindow(fileName: name) == 3,
                  name.hasPrefix("agent-status-3-handin-") else { return nil }
            return try String(contentsOf: outbox.appendingPathComponent(name), encoding: .utf8)
        }
        return try String(contentsOf: outbox.appendingPathComponent("agent-status-3.txt"), encoding: .utf8)
    }

    /// Finding CWE-362, "A following status hook can overwrite the only task
    /// hand-in before collection".
    @Test("a hand-in is a file of its own: the next reports, the host slow, never replace it",
          .enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/python3")))
    func handInSurvivesNextReports() throws {
        let fm = FileManager.default
        let outbox = fm.temporaryDirectory.appendingPathComponent("handin-race-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: outbox) }
        // An unread done in the tab's file doesn't hold the hand-in up...
        try fm.createDirectory(at: outbox, withIntermediateDirectories: true)
        try "done\ns-0".write(to: outbox.appendingPathComponent("agent-status-3.txt"), atomically: true, encoding: .utf8)
        let started = Date()
        let handIn = try #require(try runStatus("handin", event: nil, outbox: outbox))
        #expect(Date().timeIntervalSince(started) < 1.2)
        #expect(AgentStatus.handsIn(signal: handIn))
        // ...and nothing after it -- the host collecting nothing meanwhile,
        // past the reporter's 1.5 s wait: a `working`, then the turn's end.
        _ = try #require(try runStatus("working", event: "PreToolUse", outbox: outbox))
        _ = try #require(try runStatus("done", event: "Stop", outbox: outbox))
        let names = try fm.contentsOfDirectory(atPath: outbox.path).filter { !$0.hasPrefix(".") }
        let own = try #require(names.first { $0.hasPrefix("agent-status-3-handin-") })
        #expect(AgentStatus.handsIn(signal: try String(contentsOf: outbox.appendingPathComponent(own), encoding: .utf8)))
        #expect(names.filter { AgentStatus.reportWindow(fileName: $0) == 3 }.count == 2)
    }

    @Test("a hand-in's own file: the window it names, nothing looser")
    func reportFileNames() {
        #expect(AgentStatus.reportWindow(fileName: "agent-status-3.txt") == 3)
        #expect(AgentStatus.reportWindow(fileName: "agent-status-3-handin-1797634218044-412.txt") == 3)
        #expect(AgentStatus.reportWindow(fileName: "agent-status-12-handin-17976N-9.txt") == 12)
        for bad in ["agent-status-.txt", "agent-status-3-handin-.txt", "agent-status-x-handin-1.txt",
                    "agent-status-3-handin-1/2.txt", "agent-status-3-other-1.txt", "agent-status-3.jsonl",
                    "agent-status--1.txt", "agent-tool-3.txt"] {
            #expect(AgentStatus.reportWindow(fileName: bad) == nil, "\(bad)")
        }
    }

    @Test("agent-status.sh handin: a done that says so, without waiting on stdin",
          .enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/python3")))
    func script() throws {
        // The agent's shell may hold stdin open: the hand-in never reads it.
        let handIn = try #require(try runStatus("handin", event: nil))
        #expect(handIn == "done\n\nworktree wt/fix-x\nhandin")
        #expect(AgentStatus.handsIn(signal: handIn))
        // A hook's turn end is no hand-in.
        let stop = try #require(try runStatus("stop", event: "Stop"))
        #expect(stop == "done\ns-1\nworktree wt/fix-x")
        #expect(!AgentStatus.handsIn(signal: stop))
        let done = try #require(try runStatus("done", event: "Stop"))
        #expect(!AgentStatus.handsIn(signal: done))
    }
    #endif
}
