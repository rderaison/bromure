import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

/// The Checking step: a second agent looks at a finished task before the
/// user does. The guest's commands run for real here (a shell, a git
/// repository, a stand-in `claude`/`codex`), only the VM is missing.
@Suite("Task checks")
@MainActor
struct TaskCheckTests {
    /// Runs guest commands in a shell of this Mac, with a home of its own.
    @MainActor
    final class Host: CodingTaskHost {
        let ws: Profile
        let home: URL
        var steered: [String] = []
        var ready: [Profile.Tool] = [.claude]
        func readyAgents(for id: Profile.ID) -> [Profile.Tool] { ready }
        init(ws: Profile, home: URL) { self.ws = ws; self.home = home }

        /// Called before each guest command that isn't the check's own.
        var onOther: (() -> Void)?
        /// Answers guest commands instead of a shell.
        var answer: ((String) -> String)?
        func guestExec(profileID: Profile.ID, command: String, timeout: Int) async throws -> String {
            if let answer { return answer(command) }
            if !command.contains(".bromure/checks/") { onOther?() }
            let home = home
            return try await Task.detached { try TaskCheckTests.shell(command, home: home) }.value
        }
        func automationWorktreeCommand(profileNameOrID: String, action: String, args: [String]) -> Bool { true }
        func guestFileOp(profileID: Profile.ID, op: [String: Any], timeout: Int) async throws -> [String: Any] { ["ok": true] }
        func typeOnMachine(profileID: Profile.ID, target: PaneTarget, text: String) async -> RemoteTypeResult { .unsupported }
        func typeIntoPane(profileID: Profile.ID, target: PaneTarget, text: String, timeout: Int) async -> String? { nil }
        func fetchTaskTranscriptRaw(_ task: CodingTask, forArchive: Bool) async -> String? { nil }
        func pretrustGuestPath(profileID: Profile.ID, dir: String) async {}
        func waitForSessionQuiet(profileID: Profile.ID, branch: String, tool: Profile.Tool?,
                                 quiet: Int, cap: TimeInterval) async -> Bool { true }
        func profile(for id: Profile.ID) -> Profile? { id == ws.id ? ws : nil }
        func startProfileForAutomation(_ id: Profile.ID, detached: Bool) {}
        func unattendedLaunchRefusal(_ id: Profile.ID) -> String? { nil }
        func tabsModel(for id: Profile.ID) -> TabsModel? { nil }
        func archiveFinishedSession(profileID: Profile.ID, worktreeBranch: String,
                                    windowIDs: Set<String>?, strict: Bool) {}
        func planStreamLive(profileID: Profile.ID, branch: String) -> Bool { false }
        func endPlanStream(profileID: Profile.ID, branch: String) {}
        let agentSessionStore = AgentSessionStore(fileURL: testTemp
            .appendingPathComponent("check-sessions-\(UUID().uuidString).json"))
        // The tests' tasks are delegated ones: their feedback comes here.
        func dispatcherSendBack(_ taskID: UUID, feedback: String) async -> Bool { steered.append(feedback); return true }
        func dispatcherSteerLanding(_ taskID: UUID, text: String) async -> Bool { false }
        func dispatcherRecall(_ taskID: UUID) {}
    }

    struct Failed: Error { var code: Int32; var err: String }

    nonisolated static func shell(_ command: String, home: URL) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        // What the command leaves running in the background mustn't hold
        // what Foundation (on Linux) waits on to see the shell end: closed,
        // as agentd's exec closes it (no /proc on macOS: nothing to close).
        p.arguments = ["-c", #"for f in /proc/$$/fd/*; do n=${f##*/}; case $n in 0|1|2|*[!0-9]*) ;; *) eval "exec $n>&-";; esac; done 2>/dev/null; "# + command]
        p.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                         "GIT_CONFIG_NOSYSTEM": "1", "TERM": "dumb"]
        p.currentDirectoryURL = home
        let out = Pipe(), err = Pipe()
        p.standardOutput = out; p.standardError = err; p.standardInput = FileHandle.nullDevice
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let e = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw Failed(code: p.terminationStatus, err: String(decoding: e, as: UTF8.self))
        }
        return String(decoding: data, as: UTF8.self)
    }

    struct Rig { var host: Host; var store: CodingTaskStore; var engine: CodingTaskEngine; var task: CodingTask; var home: URL }

    /// A repository with a finished branch, and an agent that answers what
    /// `agent` (a shell script; `$w` is the run's word) prints.
    func rig(agent: String, on: Bool? = true, tool: Profile.Tool = .claude) throws -> Rig {
        let home = testTemp.appendingPathComponent("check-\(UUID().uuidString)")
        let bin = home.appendingPathComponent("bin"), repo = home.appendingPathComponent("it's a repo")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        // As in a workspace: the agents are found by the interactive shell's setup.
        try "export PATH=\"$HOME/bin:/usr/bin:/bin:/usr/sbin:/sbin\"\n"
            .write(to: home.appendingPathComponent(".bash_profile"), atomically: true, encoding: .utf8)
        let script = "#!/bin/bash\nfor a in \"$@\"; do p=$a; done\n"
            + "w=$(printf '%s' \"$p\" | sed -n 's/^VERDICT-\\([A-Z0-9]*\\):.*/\\1/p')\n"
            + "printf '%s' \"$p\" > \"$HOME/prompt\"\necho x >> \"$HOME/runs\"\n" + agent + "\n"
        for name in ["claude", "codex"] {
            let f = bin.appendingPathComponent(name)
            try script.write(to: f, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: f.path)
        }
        _ = try Self.shell("""
            cd "$HOME/it's a repo" && git init -q -b main && git config user.email t@example.com && git config user.name t \
            && echo a > a.txt && git add . && git commit -qm base && git checkout -qb wt/x \
            && echo b >> a.txt && git commit -qam change
            """, home: home)
        var ws = Profile(name: "ws", tool: tool, authMode: .token)
        ws.taskCheck = on
        let host = Host(ws: ws, home: home)
        let store = CodingTaskStore(fileURL: home.appendingPathComponent("tasks.json"))
        let engine = CodingTaskEngine(store: store, delegate: host)
        engine.checkPoll = 50_000_000
        var t = CodingTask(title: "Add b", details: "Line b goes in a.txt", profileID: ws.id, tool: tool)
        t.stage = .inProgress
        t.branch = "wt/x"; t.branchSlug = "x"; t.parentBranch = "main"
        t.worktreeDir = repo.path; t.rootRepo = repo.path
        t.delegationID = UUID()
        store.upsert(t)
        return Rig(host: host, store: store, engine: engine, task: t, home: home)
    }

    func handIn(_ r: Rig) { r.store.mutate(r.task.id) { $0.stage = .testing; $0.testingAt = Date() } }
    func now(_ r: Rig) -> CodingTask { r.store.task(r.task.id)! }
    func runs(_ r: Rig) -> Int {
        ((try? String(contentsOf: r.home.appendingPathComponent("runs"), encoding: .utf8)) ?? "").filter { $0 == "x" }.count
    }
    func settle(_ until: () -> Bool, seconds: Double = 30) async {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { try? await Task.sleep(nanoseconds: 20_000_000) }
    }
    let pass = "echo \"SUMMARY-$w: ran the tests, all good\"; echo \"VERDICT-$w: PASS\""
    let fail = "echo \"SUMMARY-$w: one test fails\"; echo \"ISSUE-$w: a.txt:2 | b is missing its newline\"; echo \"VERDICT-$w: FAIL\""

    // MARK: End to end

    @Test("a task that passes stays in Review, checked; its brief and diff base are in the prompt")
    func passes() async throws {
        let r = try rig(agent: pass)
        handIn(r)
        #expect(now(r).isBeingChecked)
        await settle { now(r).check?.phase != .running }
        #expect(now(r).check?.phase == .passed)
        #expect(now(r).check?.summary == "ran the tests, all good")
        #expect(now(r).stage == .testing)
        #expect(now(r).comments.isEmpty)
        let prompt = try String(contentsOf: r.home.appendingPathComponent("prompt"), encoding: .utf8)
        #expect(prompt.contains("Line b goes in a.txt"))
        #expect(prompt.contains("git diff main...HEAD"))
    }

    @Test("a task that fails goes back to its agent, twice, then waits for the user with what was found")
    func failsTwiceThenYours() async throws {
        let r = try rig(agent: fail)
        for round in 1...TaskCheck.maxSendBacks {
            handIn(r)
            await settle { now(r).stage == .inProgress && r.host.steered.count == round }
            #expect(now(r).stage == .inProgress)
            #expect(r.host.steered.count == round)
            #expect(r.host.steered.last?.contains("In a.txt, line 2: b is missing its newline") == true)
            await settle { !now(r).comments.contains { $0.sentAt == nil } }
        }
        handIn(r)
        await settle { now(r).check?.phase == .failed && now(r).stage == .testing }
        #expect(now(r).stage == .testing)
        #expect(now(r).check?.phase == .failed)
        #expect(r.host.steered.count == TaskCheck.maxSendBacks)
        #expect(now(r).comments.filter { $0.sentAt == nil && $0.fromCheck == true }.count == 1)
        // The user sends that back: the rounds start over.
        await r.engine.sendBack(r.task.id)
        #expect(now(r).check == nil)
        #expect(now(r).stage == .inProgress)
    }

    @Test("off by default: nothing runs")
    func off() async throws {
        let r = try rig(agent: pass, on: nil)
        try #require(!TaskChecking.appDefault)
        handIn(r)
        try? await Task.sleep(nanoseconds: 300_000_000)
        #expect(now(r).check == nil)
        #expect(runs(r) == 0)
    }

    @Test("a checker that changes the files it checks gives no verdict")
    func changesFiles() async throws {
        let r = try rig(agent: "echo c >> a.txt\n" + pass)
        handIn(r)
        await settle { now(r).check?.phase != .running }
        #expect(now(r).check?.phase == .unfinished)
        #expect(now(r).stage == .testing)
    }

    @Test("an agent that says nothing usable: not checked, with its words")
    func noVerdict() async throws {
        let r = try rig(agent: "echo 'Not logged in' >&2; exit 1")
        handIn(r)
        await settle { now(r).check?.phase != .running }
        #expect(now(r).check?.phase == .unfinished)
        #expect(now(r).check?.summary?.contains("Not logged in") == true)
        #expect(now(r).stage == .testing)
    }

    @Test("the preferred checker isn't on the machine: the next one checks")
    func notInstalled() async throws {
        let r = try rig(agent: pass)
        r.host.ready = [.claude, .kimi, .codex]   // written by Claude; no kimi here
        try FileManager.default.removeItem(at: r.home.appendingPathComponent("bin/codex"))
        handIn(r)
        await settle { now(r).check?.phase != .running }
        #expect(now(r).check?.phase == .passed)
        #expect(now(r).check?.checker == "claude")
    }

    @Test("another agent checks what Claude wrote")
    func otherAgent() async throws {
        let r = try rig(agent: pass)
        r.host.ready = [.claude, .codex]
        handIn(r)
        await settle { now(r).check?.phase != .running }
        #expect(now(r).check?.phase == .passed)
        #expect(now(r).check?.checker == "codex")
    }

    @Test("skipped while it runs: the checker is ended, no late verdict")
    func skipped() async throws {
        let r = try rig(agent: "echo $$ > \"$HOME/agent.pid\"\nsleep 60 & echo $! > \"$HOME/child.pid\"; wait\n" + pass)
        handIn(r)
        let child = r.home.appendingPathComponent("child.pid")
        await settle { (try? String(contentsOf: child, encoding: .utf8))?.hasSuffix("\n") == true }
        let pid = try #require(Int32(try String(contentsOf: child, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(kill(pid, 0) == 0)
        r.engine.skipCheck(r.task.id)
        await settle { kill(pid, 0) != 0 }
        #expect(kill(pid, 0) != 0)
        #expect(now(r).check == nil)
        #expect(now(r).stage == .testing)
    }

    @Test("checked again while a check runs: the first agent, deaf to a polite stop, is gone before the second starts")
    func againNeverOverlaps() async throws {
        // Holds the checkout while it runs; a second one alongside says so.
        let r = try rig(agent: """
            if [ -e "$HOME/busy" ] && kill -0 "$(cat "$HOME/busy")" 2>/dev/null; then echo x > "$HOME/overlap"; fi
            if [ "$(wc -l < "$HOME/runs")" -le 1 ]; then
              trap '' TERM HUP; echo $$ > "$HOME/busy"; while :; do sleep 0.1; done
            fi
            """ + "\n" + pass)
        r.engine.checkPoll = 60_000_000_000   // the stop doesn't wait for the next look
        handIn(r)
        let busy = r.home.appendingPathComponent("busy")
        await settle { (try? String(contentsOf: busy, encoding: .utf8))?.hasSuffix("\n") == true }
        let pid = try #require(Int32(try String(contentsOf: busy, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        let first = now(r).check?.runID
        r.engine.skipCheck(r.task.id)
        r.engine.checkPoll = 50_000_000
        r.engine.checkNow(r.task.id)
        #expect(now(r).check?.runID != first)
        await settle { now(r).check?.phase != .running }
        #expect(now(r).check?.phase == .passed)
        #expect(kill(pid, 0) != 0)
        #expect(runs(r) == 2)
        #expect(!FileManager.default.fileExists(atPath: r.home.appendingPathComponent("overlap").path))
        #expect(r.engine.checkRuns.isEmpty)
    }

    @Test("merging during a check: nothing touches the checkout until the checker is gone")
    func landingWaits() async throws {
        let r = try rig(agent: "trap '' TERM HUP; echo $$ > \"$HOME/busy\"; while :; do sleep 0.1; done")
        handIn(r)
        let busy = r.home.appendingPathComponent("busy")
        await settle { (try? String(contentsOf: busy, encoding: .utf8))?.hasSuffix("\n") == true }
        let pid = try #require(Int32(try String(contentsOf: busy, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        var aliveAtFirst: Bool?
        r.host.onOther = { if aliveAtFirst == nil { aliveAtFirst = kill(pid, 0) == 0 } }
        r.engine.land(r.task.id, mode: .merge)
        #expect(now(r).check == nil)
        await settle { aliveAtFirst != nil }
        #expect(aliveAtFirst == false)
        r.engine.cancelLanding(r.task.id)
    }

    @Test("asking twice is no error: the check under way goes on")
    func askedTwice() throws {
        let r = try rig(agent: "sleep 5")
        handIn(r)
        let run = now(r).check?.runID
        #expect(r.engine.checkRefusal(r.task.id) == nil)
        r.engine.checkNow(r.task.id)
        #expect(now(r).check?.runID == run)
        r.engine.skipCheck(r.task.id)
    }

    @Test("a checker deaf to TERM gets its 2 s under the guest's sh too, then is killed")
    func stopWaitsUnderSh() async throws {
        // Its `sleep 0.1` is gone by the time the stop looks again: a list
        // with one PID gone must not end the wait (dash's `kill -0 a b` did).
        let r = try rig(agent: "trap '' TERM; echo $$ > \"$HOME/deaf\"; while :; do sleep 0.1; done")
        let run = UUID()
        _ = try Self.shell(CodingTaskEngine.checkStartCommand(run: run, dir: r.task.worktreeDir!, tool: .claude,
                                                              prompt: "VERDICT-W: PASS or FAIL"), home: r.home)
        let deaf = r.home.appendingPathComponent("deaf")
        await settle { (try? String(contentsOf: deaf, encoding: .utf8))?.hasSuffix("\n") == true }
        let pid = try #require(Int32(try String(contentsOf: deaf, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        try? await Task.sleep(nanoseconds: 300_000_000)
        let started = Date()
        // As agentd runs it: /bin/sh -c.
        _ = try Self.shell("exec /bin/sh -c " + CodingTaskEngine.shellQuote(CodingTaskEngine.checkStopCommand(run: run)),
                           home: r.home)
        #expect(Date().timeIntervalSince(started) >= 1.5)
        await settle { kill(pid, 0) != 0 }
        #expect(kill(pid, 0) != 0)
    }

    @Test("while a check runs, Memory saver leaves its workspace up")
    func keepsTheWorkspaceUp() async throws {
        let r = try rig(agent: "echo $$ > \"$HOME/agent.pid\"; sleep 60\n" + pass)
        let ws = r.task.profileID
        #expect(!r.store.checksWork(in: ws))
        handIn(r)
        #expect(r.store.checksWork(in: ws))
        #expect(!r.store.checksWork(in: UUID()))
        #expect(MemorySaver.busyReason(MemorySaver.Snapshot(taskChecked: true)) == "a task's work is being checked")
        #expect(MemorySaver.busyReason(MemorySaver.Snapshot()) == nil)
        r.engine.skipCheck(r.task.id)
        #expect(!r.store.checksWork(in: ws))
    }

    #if os(Linux)   // the mark is found through /proc
    @Test("what left the tree and its session is stopped by the run's mark, under sh; look-alikes are not")
    func markStops() async throws {
        let r = try rig(agent: "trap '' TERM; ( setsid sleep 60 & echo $! > \"$HOME/own.pid\" ); "
                        + "echo $$ > \"$HOME/deaf\"; while :; do sleep 0.1; done")
        let run = UUID()
        func pid(_ name: String) -> Int32? {
            (try? String(contentsOf: r.home.appendingPathComponent(name), encoding: .utf8))
                .flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }
        // Another run's mark, the mark with more after it, the mark only in a command line.
        _ = try Self.shell("""
            (BROMURE_CHECK_RUN=\(UUID().uuidString) setsid sleep 60 >/dev/null 2>&1 & echo $! > "$HOME/other.pid")
            (BROMURE_CHECK_RUN=\(run.uuidString)0 setsid sleep 60 >/dev/null 2>&1 & echo $! > "$HOME/longer.pid")
            (setsid sh -c 'sleep 60; : BROMURE_CHECK_RUN=\(run.uuidString)' >/dev/null 2>&1 & echo $! > "$HOME/arg.pid")
            """, home: r.home)
        let alike = ["other.pid", "longer.pid", "arg.pid"].compactMap(pid)
        #expect(alike.count == 3)
        defer { for p in alike { kill(p, SIGKILL) } }
        _ = try Self.shell(CodingTaskEngine.checkStartCommand(run: run, dir: r.task.worktreeDir!, tool: .claude,
                                                              prompt: "VERDICT-W: PASS or FAIL"), home: r.home)
        await settle { pid("deaf") != nil && pid("own.pid") != nil }
        let deaf = try #require(pid("deaf")), own = try #require(pid("own.pid"))
        #expect(kill(own, 0) == 0)
        _ = try Self.shell("exec /bin/sh -c " + CodingTaskEngine.shellQuote(CodingTaskEngine.checkStopCommand(run: run)),
                           home: r.home)
        await settle { kill(own, 0) != 0 && kill(deaf, 0) != 0 }
        #expect(kill(own, 0) != 0, "its own session, found by the mark")
        #expect(kill(deaf, 0) != 0)
        for p in alike { #expect(kill(p, 0) == 0, "look-alike \(p) left alone") }
    }
    #endif

    @Test("a check under way when the app quit is followed again")
    func resumes() async throws {
        let r = try rig(agent: "sleep 1\n" + pass, on: nil)
        // Started by the app that quit: only its folder and the card are left.
        let run = TaskCheck(phase: .running, runID: UUID(), checker: "claude", startedAt: Date(), sentBack: 0)
        _ = try Self.shell(CodingTaskEngine.checkStartCommand(
            run: run.runID, dir: r.task.worktreeDir!, tool: .claude,
            prompt: CodingTaskEngine.checkPrompt(for: r.task, word: CodingTaskEngine.checkWord(run.runID))), home: r.home)
        r.store.mutate(r.task.id) { $0.stage = .testing; $0.check = run }
        r.engine.resumeChecks()
        await settle { now(r).check?.phase != .running }
        #expect(now(r).check?.phase == .passed)
        #expect(runs(r) == 1)
    }

    @Test("saving the task from an editor's older copy neither revives nor drops its check")
    func editorKeepsCheck() async throws {
        let r = try rig(agent: "sleep 1\n" + pass)
        var before = now(r)
        before.stage = .testing
        handIn(r)
        let run = now(r).check?.runID
        #expect(run != nil)
        before.title = "Renamed"
        r.store.upsert(before)             // from before the check began
        #expect(now(r).check?.runID == run)
        #expect(now(r).title == "Renamed")
        let during = now(r)
        await settle { now(r).check?.phase != .running }
        r.store.upsert(during)             // from while it ran
        #expect(now(r).check?.phase == .passed)
    }

    #if os(macOS)   // the fat client (RemoteHostController) is the Mac's; Linux: TaskRowFieldsLinuxTests
    @Test("a remote client learns the host's own defaults, and an older host offers no checks")
    func remoteDefaults() {
        let c = RemoteHostController(host: RemoteHost(name: "t", address: "127.0.0.1", port: 1, user: "nobody"))
        let id = UUID()
        var p = Profile(name: "W", tool: .claude, authMode: .token)
        p.taskFinish = .pullRequest
        p.taskCheck = true
        var row: [String: Any] = ["id": id.uuidString, "name": "W", "tool": "claude", "authMode": "token", "state": "running"]
        c.applyPushedSnapshot(["workspaces": [row], "vms": []])
        #expect(!c.checksTasks)
        #expect(c.profile(for: id)?.taskFinish == .merge)
        row.merge(p.taskRowFields) { _, new in new }
        c.applyPushedSnapshot(["workspaces": [row], "vms": []])
        #expect(c.checksTasks)
        #expect(c.profile(for: id)?.taskCheck == true)
        #expect(c.profile(for: id)?.taskFinish == .pullRequest)
        // Unset there: the host's app default travels, not nothing.
        #expect(Profile(name: "N", tool: .claude, authMode: .token).taskRowFields["taskCheck"] as? Bool == TaskChecking.appDefault)
    }
    #endif

    // MARK: Rules

    @Test("another agent than the writer checks, when there is one")
    func whoChecks() {
        #expect(CodingTaskEngine.checkers(writer: .claude, configured: [.claude, .codex]) == [.codex, .claude])
        #expect(CodingTaskEngine.checkers(writer: .codex, configured: [.claude, .codex]) == [.claude, .codex])
        #expect(CodingTaskEngine.checkers(writer: .grok, configured: [.grok, .kimi]) == [.kimi])
        #expect(CodingTaskEngine.checkers(writer: .claude, configured: [.claude]) == [.claude])
        #expect(CodingTaskEngine.checkers(writer: .grok, configured: [.grok]) == [])
        for t in CodingTaskEngine.checkers { #expect(CodingTaskEngine.checkerCommand(t) != nil) }
    }

    @Test("the user's own unsent comments never ride along with a check's")
    func draftsStay() {
        var t = CodingTask(title: "t", profileID: UUID())
        #expect(CodingTaskEngine.sendsBack(t, sentBack: 0))
        #expect(!CodingTaskEngine.sendsBack(t, sentBack: TaskCheck.maxSendBacks))
        t.comments = [ReviewComment(text: "my draft")]
        #expect(!CodingTaskEngine.sendsBack(t, sentBack: 0))
    }

    @Test("a task's choice wins over its workspace's, and that over the app's")
    func resolution() {
        #expect(!TaskChecking.resolve(task: nil, workspace: nil, app: false))
        #expect(TaskChecking.resolve(task: nil, workspace: true, app: false))
        #expect(!TaskChecking.resolve(task: false, workspace: true, app: true))
    }

    @Test("landing a card, or taking it out of Review, ends its running check")
    func settled() {
        var t = CodingTask(title: "t", profileID: UUID(), stage: .testing)
        t.check = TaskCheck(phase: .running, runID: UUID(), checker: "codex", startedAt: Date(), sentBack: 1)
        CodingTask.settleCheck(&t)
        #expect(t.check != nil)
        t.stage = .done
        CodingTask.settleCheck(&t)
        #expect(t.check == nil)
    }

    @Test("only lines signed with the run's word count, and the prompt's own form is no verdict")
    func parsing() throws {
        #expect(TaskCheckVerdict.parse("VERDICT-OTHER: PASS\nVERDICT: PASS", word: "W") == nil)
        #expect(TaskCheckVerdict.parse(CodingTaskEngine.checkPrompt(
            for: CodingTask(title: "t", profileID: UUID()), word: "W"), word: "W") == nil)
        let v = try #require(TaskCheckVerdict.parse(
            "**SUMMARY-W: two things**\n- ISSUE-W: src/a b.swift:3 | spaces\nISSUE-W: src/a.swift | no line\nISSUE-W: src/x.swift:12 | bad\u{1B}[31m\nVERDICT-W: FAIL", word: "W"))
        #expect(!v.passed)
        #expect(v.summary == "two things")
        #expect(v.issues.count == 3)
        #expect(v.issues[1] == .init(file: "src/a.swift", line: nil, text: "no line"))
        #expect(v.issues[2] == .init(file: "src/x.swift", line: 12, text: "bad[31m"))
        // FAIL with nothing said is no answer; with a summary, that's the issue.
        #expect(TaskCheckVerdict.parse("VERDICT-W: FAIL", word: "W") == nil)
        #expect(TaskCheckVerdict.parse("SUMMARY-W: broken\nVERDICT-W: FAIL", word: "W")?.issues.first?.text == "broken")
    }
}
