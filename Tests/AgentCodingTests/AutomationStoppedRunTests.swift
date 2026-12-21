import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

/// Board: "'In progress' has a stalled job". A commit-review run's Codex
/// turn was refused by the provider ("This content was flagged for possible
/// cybersecurity risk") five seconds in. That turn sends no Stop hook, so
/// the tab read "done" while the run stayed In Progress for eleven hours.
/// A run whose agent's last word is a recorded error now fails, with the
/// agent's line, to Needs attention -- and so does one whose done hook comes
/// after such a turn.
@Suite("Automations: a run the provider stopped needs attention")
@MainActor
struct AutomationStoppedRunTests {
    /// A workspace whose guest answers the run's transcript and its age.
    @MainActor
    final class Host: AutomationHost {
        var transcript = ""
        var age = 600
        var reads = 0
        var probes: [String] = []
        func guestExec(profileID: Profile.ID, command: String, timeout: Int) async throws -> String {
            if command.contains("tail -c \(ScheduledAutomationEngine.stopTailBytes)") {
                reads += 1; probes.append(command); return "AGE \(age)\n" + transcript
            }
            return ""
        }
        func automationWorktreeCommand(profileNameOrID: String, action: String, args: [String]) -> Bool { true }
        func pullAutomationTranscript(profileID: Profile.ID, branch: String, runID: UUID, tool: Profile.Tool) async -> Bool { false }
        func waitForSessionQuiet(profileID: Profile.ID, branch: String, tool: Profile.Tool?,
                                 quiet: Int, cap: TimeInterval) async -> Bool { true }
        func profile(for id: Profile.ID) -> Profile? { nil }
        func startProfileForAutomation(_ id: Profile.ID, detached: Bool) {}
        func unattendedLaunchRefusal(_ id: Profile.ID) -> String? { nil }
        func workspaceOpenElsewhere(_ id: Profile.ID) -> Bool { false }
        func cloneWorkspaceForAutomation(_ baseID: Profile.ID, runSlug: String) async -> Profile? { nil }
        func destroyAutomationClone(_ id: Profile.ID) {}
        func openWorktreeBranches(profileID: UUID) -> [String] { [] }
        func liveWorktreeBranches(profileID: UUID) -> [String]? { nil }
        func archiveFinishedSession(profileID: Profile.ID, worktreeBranch: String,
                                    windowIDs: Set<String>?, strict: Bool) {}
        var attachedMachines: [UUID: AttachedMachine] { [:] }
        func settleCodingTaskRefusals(now: Date, liveBranches: (UUID) -> [String]) {}
    }

    /// A Codex rollout: the prompt, then the turn's end -- refused, or answered.
    static func codex(refused: Bool) -> String {
        let user = #"{"timestamp":"2026-12-19T14:24:40.941Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Review a new commit"}]}}"#
        let end = refused
            ? #"{"timestamp":"2026-12-19T14:24:45.470Z","type":"event_msg","payload":{"type":"task_complete","last_agent_message":null,"error":{"message":"This content was flagged for possible cybersecurity risk. If this seems wrong, try rephrasing your request."}}}"#
            : #"{"timestamp":"2026-12-19T14:30:00.000Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"No findings."}]}}"#
        return user + "\n" + end + "\n"
    }

    private func setup(_ host: Host, queuedAfter: TimeInterval = 0) -> (ScheduledAutomationStore, ScheduledAutomationEngine, AutomationRunRecord, UUID) {
        let store = ScheduledAutomationStore(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("stopped-\(UUID().uuidString).json"))
        let pid = UUID()
        var a = ScheduledAutomation(profileID: pid, trigger: .githubCommit)
        a.tool = .codex
        store.upsert(a)
        let started = Date().addingTimeInterval(-900 - queuedAfter)
        let run = AutomationRunRecord(automationID: a.id, firedAt: started, outcome: .launched,
                                      detail: "Commit 5428937", branchSlug: "bromure-commits-261219-0924-hphu-commit-5428937",
                                      itemKey: "commit:5428937", tool: .codex, queuedAt: started.addingTimeInterval(queuedAfter))
        store.record(run)
        return (store, ScheduledAutomationEngine(store: store, delegate: host), run, pid)
    }

    static func settle(_ until: () -> Bool) async {
        let end = Date().addingTimeInterval(5)
        while !until(), Date() < end { try? await Task.sleep(nanoseconds: 20_000_000) }
    }

    @Test("the board's case: a refused turn and no done hook -- the run needs attention, with the agent's words")
    func refusedNeedsAttention() async {
        let host = Host(); host.transcript = Self.codex(refused: true)
        let (store, engine, run, _) = setup(host)
        engine.checkStoppedRuns(now: Date())
        await Self.settle { store.runs.first { $0.id == run.id }?.outcome == .failed }
        let r = store.runs.first { $0.id == run.id }
        #expect(r?.outcome == .failed && r?.completedAt == nil)
        #expect(r?.detail.contains("flagged for possible cybersecurity risk") == true, "\(r?.detail ?? "")")
        let cols = AutomationBoard.classify(runs: store.runs) { _ in true }
        #expect(cols.needsAttention.map(\.id) == [run.id] && cols.inProgress.isEmpty)
        // Its commit isn't fired again by itself.
        #expect(store.handledItemKeys(for: run.automationID).contains("commit:5428937"))
    }

    @Test("an answered turn, a run still writing, or one just started: left in progress, read no more than its pace")
    func othersLeftAlone() async {
        let host = Host(); host.transcript = Self.codex(refused: false)
        let (store, engine, run, _) = setup(host)
        engine.checkStoppedRuns(now: Date())
        await Self.settle { host.reads == 1 }
        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(store.runs.first { $0.id == run.id }?.outcome == .launched)
        engine.checkStoppedRuns(now: Date())     // too soon to read again
        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(host.reads == 1)
        // Refused, but its transcript still being written: not yet.
        let busy = Host(); busy.transcript = Self.codex(refused: true); busy.age = 10
        let (store2, engine2, run2, _) = setup(busy)
        engine2.checkStoppedRuns(now: Date())
        await Self.settle { busy.reads == 1 }
        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(store2.runs.first { $0.id == run2.id }?.outcome == .launched)
        // A run just started isn't read.
        let fresh = Host(); fresh.transcript = Self.codex(refused: true)
        let (store3, engine3, run3, _) = setup(fresh)
        engine3.checkStoppedRuns(now: run3.firedAt.addingTimeInterval(30))
        try? await Task.sleep(nanoseconds: 200_000_000)
        #expect(fresh.reads == 0 && store3.runs.first { $0.id == run3.id }?.outcome == .launched)
    }

    @Test("a done hook after a refused turn fails the run; after an answer it completes")
    func doneHookAfterRefusal() async {
        let host = Host(); host.transcript = Self.codex(refused: true)
        let (store, engine, run, pid) = setup(host)
        engine.agentFinished(profileID: pid, worktreeBranch: "wt/" + run.branchSlug!)
        await Self.settle { store.runs.first { $0.id == run.id }?.outcome == .failed }
        #expect(store.runs.first { $0.id == run.id }?.outcome == .failed)
        #expect(store.runs.first { $0.id == run.id }?.completedAt == nil)

        let ok = Host(); ok.transcript = Self.codex(refused: false)
        let (store2, engine2, run2, pid2) = setup(ok)
        engine2.agentFinished(profileID: pid2, worktreeBranch: "wt/" + run2.branchSlug!)
        await Self.settle { store2.runs.first { $0.id == run2.id }?.completedAt != nil }
        #expect(store2.runs.first { $0.id == run2.id }?.outcome == .launched)
        #expect(store2.runs.first { $0.id == run2.id }?.completedAt != nil)
    }

    private func bash(_ cmd: String, home: URL, check: Bool = false) throws -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = check ? ["-n", "-c", cmd] : ["-c", cmd]
        var env = ProcessInfo.processInfo.environment
        // Never the Sidecar's tmux, nor the one these tests run in ($TMUX
        // names a server before TMUX_TMPDIR does).
        env["HOME"] = home.path; env["TMUX_TMPDIR"] = home.path; env.removeValue(forKey: "TMUX")
        p.environment = env
        let out = Pipe(); p.standardOutput = out; p.standardError = Pipe()
        try p.run(); p.waitUntilExit()
        return (p.terminationStatus, String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
    }

    @Test("the probe is valid shell for every agent; it reads a real file's age and tail")
    func probeRuns() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("stopped-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        for tool in Profile.Tool.allCases {
            for started in [nil, Date()] {
                let cmd = try #require(ScheduledAutomationEngine.stopProbeCommand(branch: "wt/run-x", tool: tool, startedAt: started))
                #expect(try bash(cmd, home: home, check: true).0 == 0, "\(tool): \(cmd)")
            }
        }
        // A Claude project named after the slug, as the shared lookup globs it.
        let proj = home.appendingPathComponent(".claude/projects/-home-ubuntu-wt-run-x")
        try FileManager.default.createDirectory(at: proj, withIntermediateDirectories: true)
        try Self.codex(refused: true).write(to: proj.appendingPathComponent("a.jsonl"), atomically: true, encoding: .utf8)
        let out = try bash(try #require(ScheduledAutomationEngine.stopProbeCommand(branch: "wt/run-x", tool: .claude, startedAt: nil)), home: home).1
        let probe = try #require(ScheduledAutomationEngine.parseStopProbe(out), "\(out)")
        #expect(probe.age >= 0 && probe.age < 60)
        #expect(String(decoding: probe.transcript, as: UTF8.self) == Self.codex(refused: true))
        #expect(ScheduledAutomationEngine.parseStopProbe("") == nil)
        #expect(ScheduledAutomationEngine.parseStopProbe("AGE 5\n") == nil)
    }

    /// Finding: "Codex stop checks miss non-Git runs queued over ten
    /// minutes after firing". A workspace that booted across a Mac's sleep
    /// queued the run 15 min after it fired; its rollout, begun just after,
    /// was past the launch window counted from the fire, and its refusal
    /// was never read. Both stop checks count from the queueing.
    @Test("the finding: a run queued 15 min after it fired: both stop checks look for a rollout begun as it was queued")
    func windowFromQueueing() async throws {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func floor(_ d: Date) -> String { iso.string(from: d.addingTimeInterval(-ScheduledAutomationEngine.codexRunSlack)) }
        let host = Host(); host.transcript = Self.codex(refused: true)
        let (store, engine, run, _) = setup(host, queuedAfter: 900)
        #expect(run.launchedAt == run.queuedAt && run.launchedAt.timeIntervalSince(run.firedAt) == 900)
        engine.checkStoppedRuns(now: Date())
        await Self.settle { store.runs.first { $0.id == run.id }?.outcome == .failed }
        let quiet = try #require(host.probes.first)
        #expect(quiet.contains(floor(run.launchedAt)) && !quiet.contains(floor(run.firedAt)))
        #expect(store.runs.first { $0.id == run.id }?.outcome == .failed)
        // The done hook's check too.
        let done = Host(); done.transcript = Self.codex(refused: true)
        let (store2, engine2, run2, pid2) = setup(done, queuedAfter: 900)
        engine2.agentFinished(profileID: pid2, worktreeBranch: "wt/" + run2.branchSlug!)
        await Self.settle { store2.runs.first { $0.id == run2.id }?.outcome == .failed }
        let hooked = try #require(done.probes.first)
        #expect(hooked.contains(floor(run2.launchedAt)) && !hooked.contains(floor(run2.firedAt)))
        // A run with no queueing on record counts from its fire.
        var old = run; old.queuedAt = nil
        #expect(old.launchedAt == old.firedAt)
    }

    /// The board's run sat hours behind newer Codex runs in the same home:
    /// the shared lookup reads the 48 newest rollouts only.
    @Test("a Codex run is found among its own day's rollouts, however many came after")
    func codexByDay() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("stopped-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let slug = "bromure-commits-261219-0924-hphu-commit-5428937"
        let day = home.appendingPathComponent(".codex/sessions/2026/12/19")
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        let meta = { (cwd: String) in #"{"type":"session_meta","payload":{"cwd":"\#(cwd)"}}"# + "\n" }
        let mine = day.appendingPathComponent("rollout-2026-12-19T09-24-39-01a28eb0.jsonl")
        try (meta("/home/ubuntu/.bromure/worktrees/bromure/" + slug) + Self.codex(refused: true))
            .write(to: mine, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-36_000)], ofItemAtPath: mine.path)
        for i in 0..<60 {
            try meta("/home/ubuntu/.bromure/worktrees/bromure/other-\(i)")
                .write(to: day.appendingPathComponent("rollout-2026-12-19T2\(i % 10)-00-00-\(i).jsonl"), atomically: true, encoding: .utf8)
        }
        let started = ISO8601DateFormatter().date(from: "2026-12-19T14:24:38Z")!
        let cmd = try #require(ScheduledAutomationEngine.stopProbeCommand(branch: "wt/" + slug, tool: .codex, startedAt: started))
        let probe = try #require(ScheduledAutomationEngine.parseStopProbe(try bash(cmd, home: home).1))
        #expect(probe.age >= 36_000)
        #expect(ScheduledAutomationEngine.stopFailure(transcript: probe.transcript, tool: .codex)?.detail
                    .contains("flagged for possible cybersecurity risk") == true)
    }

    // MARK: Whose transcript

    private static let claudeUser = #"{"type":"user","message":{"role":"user","content":"Summarize the inbox"},"timestamp":"2026-12-20T10:00:00.000Z"}"#
    private static let claudeRefused = #"{"type":"assistant","message":{"model":"<synthetic>","role":"assistant","content":[{"type":"text","text":"Please run /login · API Error: 401 API key is invalid."}]},"error":"authentication_failed","isApiErrorMessage":true,"apiErrorStatus":401,"timestamp":"2026-12-20T10:00:01.000Z"}"#
    private static let claudeWorking = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"make test"}}]},"timestamp":"2026-12-20T10:00:02.000Z"}"#

    /// On Linux a tmux server keeps the descriptors Process hands its child,
    /// and waitUntilExit then never returns: closed before the command. (And
    /// it is stopped by its last session, as in GuardedTypeTests.stopTmux.)
#if os(Linux)
    private static let closeInherited = "for f in /proc/$$/fd/*; do n=${f##*/}; [ \"$n\" -gt 2 ] && eval \"exec $n>&-\"; done 2>/dev/null; "
#else
    private static let closeInherited = ""
#endif

    private static func tmuxPath() -> String? {
        ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux",
         NSHomeDirectory() + "/Library/Application Support/BromureSidecar/bin/tmux",
         NSHomeDirectory() + "/Library/Application Support/BromureNative/bin/tmux"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Finding: "Codex stop checks miss automations outside Git
    /// repositories". A run whose folder isn't a repository opens its tab
    /// in that folder (`_automation_tab`); the slug is only on the tab's
    /// marker. The dated lookup wanted a cwd ending in the slug, found
    /// nothing, and a refused run sat In Progress.
    @Test("a run in a plain folder: its own rollout is found by its tab's folder, not another session's there")
    func codexPlainFolder() throws {
        guard let tmux = Self.tmuxPath() else { return }
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("stopped-\(UUID().uuidString.prefix(8))")
        let folder = home.appendingPathComponent("notes")
        let day = home.appendingPathComponent(".codex/sessions/2026/12/20")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        func run(_ cmd: String) throws -> String {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/bash")
            p.arguments = ["-c", Self.closeInherited + cmd]
            var e = ProcessInfo.processInfo.environment
            e.removeValue(forKey: "TMUX")   // never the tmux these tests run in
            e["HOME"] = home.path; e["TMUX_TMPDIR"] = home.path
            e["PATH"] = "\((tmux as NSString).deletingLastPathComponent):/usr/bin:/bin"
            p.environment = e
            let out = Pipe(); p.standardOutput = out; p.standardError = Pipe()
            try p.run(); p.waitUntilExit()
            return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        }
        defer { _ = try? run("tmux kill-session -t bromure; tmux kill-server") }
        let slug = "notes-digest-261220-1000-abcd"
        _ = try run("tmux new-session -d -s bromure -c '\(folder.path)' && tmux set-option -w -t bromure:0 @worktree wt/\(slug)")
        let cwd = try run("cd '\(folder.path)' && pwd -P").trimmingCharacters(in: .whitespacesAndNewlines)
        let fired = ISO8601DateFormatter().date(from: "2026-12-20T15:00:00Z")!
        // Three Codex sessions in that folder: an interactive one from
        // before the run, the run's own, and one begun well after it.
        func rollout(_ name: String, start: String, refused: Bool, age: TimeInterval) throws {
            let meta = #"{"timestamp":"\#(start)","type":"session_meta","payload":{"id":"x","timestamp":"\#(start)","cwd":"\#(cwd)"}}"#
            let file = day.appendingPathComponent("rollout-2026-12-20T\(name).jsonl")
            try (meta + "\n" + Self.codex(refused: refused)).write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: file.path)
        }
        func read() throws -> String {
            try run(try #require(ScheduledAutomationEngine.stopProbeCommand(branch: "wt/" + slug, tool: .codex, startedAt: fired)))
        }
        func probe() throws -> SessionFailure? {
            let p = try #require(ScheduledAutomationEngine.parseStopProbe(try read()), "no transcript found")
            return ScheduledAutomationEngine.stopFailure(transcript: p.transcript, tool: .codex)
        }
        try rollout("14-50-00-before", start: "2026-12-20T14:50:00.000Z", refused: false, age: 900)
        try rollout("15-00-04-mine", start: "2026-12-20T15:00:04.000Z", refused: true, age: 600)
        try rollout("15-20-00-after", start: "2026-12-20T15:20:00.000Z", refused: false, age: 300)
        #expect(try probe()?.detail.contains("flagged for possible cybersecurity risk") == true)
        // The run answered; the sessions around it were refused: no failure.
        try rollout("14-50-00-before", start: "2026-12-20T14:50:00.000Z", refused: true, age: 900)
        try rollout("15-00-04-mine", start: "2026-12-20T15:00:04.000Z", refused: false, age: 600)
        try rollout("15-20-00-after", start: "2026-12-20T15:20:00.000Z", refused: true, age: 300)
        #expect(try probe() == nil)
        // Finding: "Codex stop checks can fail an active automation using
        // another session's transcript". An interactive session begun a
        // minute before the run fired, refused, beside the run still at
        // work: the earliest was taken, and failed the run. Two begun as
        // the run launched can't be told apart: nothing is read.
        try rollout("14-59-00-close", start: "2026-12-20T14:59:00.000Z", refused: true, age: 400)
        #expect(try read().isEmpty)
        // ... nor with one begun just after it instead.
        try FileManager.default.removeItem(at: day.appendingPathComponent("rollout-2026-12-20T14-59-00-close.jsonl"))
        try rollout("15-03-00-close", start: "2026-12-20T15:03:00.000Z", refused: true, age: 400)
        #expect(try read().isEmpty)
    }

    /// Finding: "A different Claude session's error can fail a healthy
    /// automation in a shared folder". A plain-tab run (no worktree: its
    /// folder is the automation's own) ran a long tool while an interactive
    /// Claude in the same folder hit an error: the probe took the folder's
    /// newest transcript -- the other session's -- and failed the run.
    @Test("a plain tab's folder shared with another session: only the run's own transcript fails it")
    func sharedFolder() throws {
        guard let tmux = Self.tmuxPath() else { return }
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("stopped-\(UUID().uuidString.prefix(8))")
        let folder = home.appendingPathComponent("inbox")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let env = ["HOME": home.path, "TMUX_TMPDIR": home.path,
                   "PATH": "\((tmux as NSString).deletingLastPathComponent):/usr/bin:/bin"]
        func run(_ cmd: String) throws -> String {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/bash")
            p.arguments = ["-c", Self.closeInherited + cmd]
            var e = ProcessInfo.processInfo.environment
            e.removeValue(forKey: "TMUX")
            for (k, v) in env { e[k] = v }
            p.environment = e
            let out = Pipe(); p.standardOutput = out; p.standardError = Pipe()
            try p.run(); p.waitUntilExit()
            return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        }
        defer { _ = try? run("tmux kill-session -t bromure; tmux kill-server") }
        // The run's plain tab, marked with its branch, in the shared folder.
        let branch = "wt/inbox-digest-261220-1000-abcd"
        _ = try run("tmux new-session -d -s bromure -c '\(folder.path)' && tmux set-option -w -t bromure:0 @worktree \(branch)")
        // Claude's project dir for that folder (the physical path, every
        // non-alphanumeric a dash) holds two sessions: the run's, working,
        // and an interactive one's newer error.
        let real = try run("cd '\(folder.path)' && pwd -P").trimmingCharacters(in: .whitespacesAndNewlines)
        let proj = home.appendingPathComponent(".claude/projects/" + String(real.map { $0.isLetter || $0.isNumber ? $0 : "-" }))
        try FileManager.default.createDirectory(at: proj, withIntermediateDirectories: true)
        let mine = proj.appendingPathComponent("run.jsonl"), other = proj.appendingPathComponent("other.jsonl")
        try (Self.claudeUser + "\n" + Self.claudeWorking + "\n").write(to: mine, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-600)], ofItemAtPath: mine.path)
        try (Self.claudeUser + "\n" + Self.claudeRefused + "\n").write(to: other, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-300)], ofItemAtPath: other.path)
        // The folder lookup does take the other session's (what the probe read).
        let shared = try #require(CodingTaskEngine.taskTranscriptLocate(branch: branch, agent: .claude))
        #expect(try run(shared + "printf %s \"$f\"").hasSuffix("/other.jsonl"))

        func probe() throws -> String {
            try run(try #require(ScheduledAutomationEngine.stopProbeCommand(branch: branch, tool: .claude, startedAt: Date().addingTimeInterval(-900))))
        }
        // No pin for the tab: ambiguous, nothing read, the run left alone.
        #expect(try probe().isEmpty)
        // The tab's agent pinned its own transcript (agent-status.sh): that
        // one is read -- working, so no failure, the other's error ignored.
        let pane = try run("tmux display-message -p -t bromure:0 '#{pane_id}'").trimmingCharacters(in: .whitespacesAndNewlines)
        let boot = try run("cat /proc/sys/kernel/random/boot_id 2>/dev/null").trimmingCharacters(in: .whitespacesAndNewlines)
        try "\(mine.path)\n\(pane) \(boot)\n".write(to: home.appendingPathComponent(".bromure/transcript-0.path").creatingDir(), atomically: true, encoding: .utf8)
        let own = try #require(ScheduledAutomationEngine.parseStopProbe(try probe()))
        #expect(own.age >= 600 && ScheduledAutomationEngine.stopFailure(transcript: own.transcript, tool: .claude) == nil)
        // Its own error, though, does fail it.
        try (Self.claudeUser + "\n" + Self.claudeRefused + "\n").write(to: mine, atomically: true, encoding: .utf8)
        let failed = try #require(ScheduledAutomationEngine.parseStopProbe(try probe()))
        #expect(ScheduledAutomationEngine.stopFailure(transcript: failed.transcript, tool: .claude) != nil)
        // A pin whose file isn't written yet: nothing, never the folder's newest.
        try "\(proj.path)/fresh.jsonl\n\(pane) \(boot)\n".write(to: home.appendingPathComponent(".bromure/transcript-0.path"), atomically: true, encoding: .utf8)
        #expect(try probe().isEmpty)
    }

    /// Finding: "Stop probe can pair a previous tab's transcript with the
    /// current pane's identity". The pin was opened twice (path, then
    /// pane): a SessionStart replacing it in between paired the old path
    /// with the new pane. And a file the run's agent never wrote -- older
    /// than its launch -- was read, quiet and failed, for a working run.
    @Test("the pin is read in one go, whole records only, for the branch's own pane; never a file older than the run")
    func pinWholeAndFresh() throws {
        let block = AgentSessionLocator.pinnedTranscriptBlock(window: "$w", into: "c")
        #expect(!block.contains("sed -n") && block.components(separatedBy: "< \"$pp\"").count == 2)
        guard let tmux = Self.tmuxPath() else { return }
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("stopped-\(UUID().uuidString.prefix(8))")
        let folder = home.appendingPathComponent("inbox")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        func run(_ cmd: String) throws -> String {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/bash")
            p.arguments = ["-c", Self.closeInherited + cmd]
            var e = ProcessInfo.processInfo.environment
            e.removeValue(forKey: "TMUX")
            e["HOME"] = home.path; e["TMUX_TMPDIR"] = home.path
            e["PATH"] = "\((tmux as NSString).deletingLastPathComponent):/usr/bin:/bin"
            p.environment = e
            let out = Pipe(); p.standardOutput = out; p.standardError = Pipe()
            try p.run(); p.waitUntilExit()
            return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        }
        defer { _ = try? run("tmux kill-session -t bromure; tmux kill-server") }
        // Another tab first, then the run's, marked with its branch.
        let branch = "wt/inbox-digest-261220-1000-wxyz"
        _ = try run("tmux new-session -d -s bromure -c '\(folder.path)' && tmux new-window -t bromure:1 -c '\(folder.path)' "
                    + "&& tmux set-option -w -t bromure:1 @worktree \(branch)")
        let pane = { (w: Int) in try run("tmux display-message -p -t bromure:\(w) '#{pane_id}'").trimmingCharacters(in: .whitespacesAndNewlines) }
        let boot = try run("cat /proc/sys/kernel/random/boot_id 2>/dev/null").trimmingCharacters(in: .whitespacesAndNewlines)
        let file = home.appendingPathComponent("run.jsonl")
        try Self.codex(refused: true).write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3600)], ofItemAtPath: file.path)
        let pin = home.appendingPathComponent(".bromure/transcript-1.path")
        func probe(_ started: Date) throws -> String {
            try run(try #require(ScheduledAutomationEngine.stopProbeCommand(branch: branch, tool: .claude, startedAt: started)))
        }
        // The branch's own pane: read (a run launched before it was written).
        try "\(file.path)\n\(try pane(1)) \(boot)\n".write(to: pin.creatingDir(), atomically: true, encoding: .utf8)
        // Its age is the file's (not 1970: a Sidecar's `stat` shim prints
        // nothing for GNU's `%Y`).
        let own = try #require(ScheduledAutomationEngine.parseStopProbe(try probe(Date().addingTimeInterval(-7200))))
        #expect(own.age >= 3590 && own.age < 3700)
        // Through a `stat` that, like the shim, answers `-c` with nothing.
        let shim = home.appendingPathComponent("shim")
        try FileManager.default.createDirectory(at: shim, withIntermediateDirectories: true)
        // (`-f %m` through GNU's own spelling where /usr/bin/stat is GNU's.)
        try "#!/bin/bash\ncase \"$1\" in -c) exit 0;; esac\n/usr/bin/stat -c %Y \"$3\" 2>/dev/null || exec /usr/bin/stat \"$@\"\n"
            .write(to: shim.appendingPathComponent("stat"), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shim.appendingPathComponent("stat").path)
        let viaShim = try run("PATH='\(shim.path)':$PATH; " + (try #require(ScheduledAutomationEngine.stopProbeCommand(
            branch: branch, tool: .claude, startedAt: Date().addingTimeInterval(-7200)))))
        #expect(try #require(ScheduledAutomationEngine.parseStopProbe(viaShim)).age >= 3590)
        // Launched after the file was last written: it isn't this run's.
        #expect(try probe(Date().addingTimeInterval(-60)).isEmpty)
        // A record naming another tab's pane, or cut short: nothing read.
        try "\(file.path)\n\(try pane(0)) \(boot)\n".write(to: pin, atomically: true, encoding: .utf8)
        #expect(try probe(Date().addingTimeInterval(-7200)).isEmpty)
        try "\(file.path)\n".write(to: pin, atomically: true, encoding: .utf8)
        #expect(try probe(Date().addingTimeInterval(-7200)).isEmpty)
        try "\n\(try pane(1)) \(boot)\n".write(to: pin, atomically: true, encoding: .utf8)
        #expect(try probe(Date().addingTimeInterval(-7200)).isEmpty)
    }
}

private extension URL {
    func creatingDir() throws -> URL {
        try FileManager.default.createDirectory(at: deletingLastPathComponent(), withIntermediateDirectories: true)
        return self
    }
}
