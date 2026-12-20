import Foundation
import Testing
@testable import bromure_ac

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
        func guestExec(profileID: Profile.ID, command: String, timeout: Int) async throws -> String {
            if command.contains("tail -c \(ScheduledAutomationEngine.stopTailBytes)") {
                reads += 1; return "AGE \(age)\n" + transcript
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

    private func setup(_ host: Host) -> (ScheduledAutomationStore, ScheduledAutomationEngine, AutomationRunRecord, UUID) {
        let store = ScheduledAutomationStore(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("stopped-\(UUID().uuidString).json"))
        let pid = UUID()
        var a = ScheduledAutomation(profileID: pid, trigger: .githubCommit)
        a.tool = .codex
        store.upsert(a)
        let started = Date().addingTimeInterval(-900)
        let run = AutomationRunRecord(automationID: a.id, firedAt: started, outcome: .launched,
                                      detail: "Commit 5428937", branchSlug: "bromure-commits-261219-0924-hphu-commit-5428937",
                                      itemKey: "commit:5428937", tool: .codex, queuedAt: started)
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
        env["HOME"] = home.path; env["TMUX_TMPDIR"] = home.path   // never the Sidecar's tmux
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
            p.arguments = ["-c", cmd]
            var e = ProcessInfo.processInfo.environment
            e.removeValue(forKey: "TMUX")   // never the tmux these tests run in
            e["HOME"] = home.path; e["TMUX_TMPDIR"] = home.path
            e["PATH"] = "\((tmux as NSString).deletingLastPathComponent):/usr/bin:/bin"
            p.environment = e
            let out = Pipe(); p.standardOutput = out; p.standardError = Pipe()
            try p.run(); p.waitUntilExit()
            return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        }
        defer { _ = try? run("tmux kill-server") }
        let slug = "notes-digest-261220-1000-abcd"
        _ = try run("tmux new-session -d -s bromure -c '\(folder.path)' && tmux set-option -w -t bromure:0 @worktree wt/\(slug)")
        let cwd = try run("cd '\(folder.path)' && pwd -P").trimmingCharacters(in: .whitespacesAndNewlines)
        let fired = ISO8601DateFormatter().date(from: "2026-12-20T15:00:00Z")!
        // Three Codex sessions in that folder: an interactive one from
        // before the run, the run's own, and one begun after it.
        func rollout(_ name: String, start: String, refused: Bool, age: TimeInterval) throws {
            let meta = #"{"timestamp":"\#(start)","type":"session_meta","payload":{"id":"x","timestamp":"\#(start)","cwd":"\#(cwd)"}}"#
            let file = day.appendingPathComponent("rollout-2026-12-20T\(name).jsonl")
            try (meta + "\n" + Self.codex(refused: refused)).write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: file.path)
        }
        func probe() throws -> SessionFailure? {
            let cmd = try #require(ScheduledAutomationEngine.stopProbeCommand(branch: "wt/" + slug, tool: .codex, startedAt: fired))
            let p = try #require(ScheduledAutomationEngine.parseStopProbe(try run(cmd)), "no transcript found")
            return ScheduledAutomationEngine.stopFailure(transcript: p.transcript, tool: .codex)
        }
        try rollout("14-50-00-before", start: "2026-12-20T14:50:00.000Z", refused: false, age: 900)
        try rollout("15-00-04-mine", start: "2026-12-20T15:00:04.000Z", refused: true, age: 600)
        try rollout("15-05-00-after", start: "2026-12-20T15:05:00.000Z", refused: false, age: 300)
        #expect(try probe()?.detail.contains("flagged for possible cybersecurity risk") == true)
        // The run answered; the sessions around it were refused: no failure.
        try rollout("14-50-00-before", start: "2026-12-20T14:50:00.000Z", refused: true, age: 900)
        try rollout("15-00-04-mine", start: "2026-12-20T15:00:04.000Z", refused: false, age: 600)
        try rollout("15-05-00-after", start: "2026-12-20T15:05:00.000Z", refused: true, age: 300)
        #expect(try probe() == nil)
    }
}
