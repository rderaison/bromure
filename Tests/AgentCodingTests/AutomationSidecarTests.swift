import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

/// Board: "Automations don't work with sidecar workspaces". An automation
/// aimed at a Bromure Sidecar Mac (an attached machine, not one of this app's
/// VM workspaces) failed every fire with "The workspace no longer exists":
/// the engine only looked among the VM workspaces. It now starts the run
/// through the Sidecar's `/agent-sessions/run`.
@Suite("Automations on a Bromure Sidecar Mac")
struct AutomationSidecarTests {
    private static func src(_ p: String) throws -> String {
        // Resolved: linux/ACLinux's test target reaches this file by a symlink.
        let top = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: top.appendingPathComponent(p), encoding: .utf8)
    }

    private func automation() -> ScheduledAutomation {
        var a = ScheduledAutomation(profileID: UUID())
        a.name = "Nightly deps"
        a.prompt = "Update the dependencies"
        a.repoPath = " ~/src/app "
        return a
    }

    @Test("a fire on a connected Mac asks for a run in the folder, on the fire's branch, with the unattended directives")
    func request() throws {
        let a = automation()
        let body = try ScheduledAutomationEngine.machineRun(a, connected: true, slug: "nightly-deps-261203-0900-abcd",
                                                            prompt: a.prompt).get()
        #expect(body["tool"] as? String == a.tool.rawValue)
        #expect(body["cwd"] as? String == "~/src/app")
        #expect(body["slug"] as? String == "nightly-deps-261203-0900-abcd")
        #expect(body["name"] as? String == "Nightly deps")
        let message = try #require(body["message"] as? String)
        #expect(message.hasPrefix("Update the dependencies"))
        #expect(message.contains(ScheduledAutomationEngine.automationDirectives))
    }

    @Test("a Mac that isn't connected skips the fire; what needs a VM fails it")
    func refused() {
        var a = automation()
        guard case .failure(let off) = ScheduledAutomationEngine.machineRun(a, connected: false, slug: "s", prompt: "p")
        else { Issue.record("an unconnected Mac ran it"); return }
        #expect(off.outcome == .skipped)
        for change in [{ (x: inout ScheduledAutomation) in x.cloneWorkspaceFirst = true },
                       { $0.cloneURL = "https://github.com/o/r.git" },
                       { $0.watchID = UUID() }] {
            a = automation()
            change(&a)
            guard case .failure(let r) = ScheduledAutomationEngine.machineRun(a, connected: true, slug: "s", prompt: "p")
            else { Issue.record("a VM-only automation was sent to a Mac"); continue }
            #expect(r.outcome == .failed)
        }
        a = automation()
        a.cloneURL = "  "
        #expect((try? ScheduledAutomationEngine.machineRun(a, connected: true, slug: "s", prompt: "p").get()) != nil)
    }

    @Test("the Mac's answer becomes the run record: its branch, an old Sidecar, a refusal, silence")
    func answers() {
        typealias E = ScheduledAutomationEngine
        let made = E.machineRunResult(status: 200, json: ["ok": true, "branch": "wt/nightly-2"], machine: "Studio", detail: "d")
        #expect(made == .init(outcome: .launched, detail: "d", branchSlug: "nightly-2"))
        let plain = E.machineRunResult(status: 200, json: ["ok": true], machine: "Studio", detail: "d")
        #expect(plain == .init(outcome: .launched, detail: "d", branchSlug: nil))
        let old = E.machineRunResult(status: 404, json: ["error": "Not available on a native machine"], machine: "Studio", detail: "d")
        #expect(old.outcome == .failed && old.detail.contains("Studio") && old.detail.contains("Sidecar"))
        let bad = E.machineRunResult(status: 400, json: ["error": "No folder /Users/x/src on this Mac"], machine: "Studio", detail: "d")
        #expect(bad == .init(outcome: .failed, detail: "No folder /Users/x/src on this Mac"))
        #expect(E.machineRunResult(status: 500, json: [:], machine: "Studio", detail: "d").outcome == .failed)
        #expect(E.machineRunResult(status: nil, json: [:], machine: "Studio", detail: "d").outcome == .failed)
    }

    @Test("the slug sent is one the Sidecar takes: no empty suffix dash, no doubled dash, bounded")
    func slug() {
        typealias E = ScheduledAutomationEngine
        let base = E.branchSlug(for: "Nightly deps", at: Date())
        #expect(E.machineSlug(base, suffix: nil) == base)
        #expect(E.machineSlug(base, suffix: "") == base)   // a chain fire's empty suffix
        #expect(E.machineSlug("abc--261203-0900-abcd", suffix: "ENG-12") == "abc-261203-0900-abcd-eng-12")
        let long = E.machineSlug(base, suffix: "commit-" + String(repeating: "f", count: 200))
        #expect(long.count <= 128 && !long.hasSuffix("-"))
        #expect(E.machineSlug("--", suffix: "é") == "automation")
        for s in [base, long, E.machineSlug("x", suffix: "pr12")] {
            #expect(s.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" })
            #expect(!s.contains("--") && !s.hasPrefix("-") && !s.hasSuffix("-"))
        }
    }

    @Test("the engine finds a Sidecar Mac before calling the workspace gone, and the Sidecar routes /run ahead of its per-session calls")
    func wiring() throws {
        let engine = try Self.src("Sources/AgentCoding/ScheduledAutomations.swift")
        let dispatch = try #require(engine.range(of: "let machine = delegate.attachedMachines[a.profileID]"))
        let gone = try #require(engine.range(of: "guard delegate.profile(for: a.profileID) != nil else {"))
        #expect(dispatch.lowerBound < gone.lowerBound)
        let server = try Self.src("Sources/AgentHost/ControlServer.swift")
        let run = try #require(server.range(of: "case (\"POST\", \"/agent-sessions/run\"):"))
        let perSession = try #require(server.range(of: "case (\"POST\", let p) where p.hasPrefix(\"/agent-sessions/\"):"))
        #expect(run.lowerBound < perSession.lowerBound)
        // The Mac's own approval setting applies: the run adds no flags.
        let sessions = try Self.src("Sources/AgentHost/SessionBranchCommands.swift")
        let startRun = try #require(sessions.range(of: "func startRun("))
        let body = sessions[startRun.lowerBound...].prefix(1500)
        #expect(!body.contains("extraArgs"))
    }

    // Finding: "Sidecar automation runs never complete or fire downstream
    // automations". A Sidecar run was recorded launched and nothing followed
    // its session there: no completedAt, no chain, no transcript, no close.

    @Test("a Sidecar session's status: done only after working, a question isn't an end, an ended session is")
    func runState() {
        typealias E = ScheduledAutomationEngine
        // Claude: the Sidecar's hooks report working/done.
        #expect(E.machineRunState(sawWorking: false, status: .done, alive: true, ended: false, hooked: true) == .waiting)
        #expect(E.machineRunState(sawWorking: false, status: .working, alive: true, ended: false, hooked: true) == .working)
        #expect(E.machineRunState(sawWorking: true, status: .done, alive: true, ended: false, hooked: true) == .finished)
        #expect(E.machineRunState(sawWorking: true, status: .needsInput, alive: true, ended: false, hooked: true) == .waiting)
        #expect(E.machineRunState(sawWorking: true, status: .working, alive: false, ended: false, hooked: true) == .exited)   // crashed, no Stop
        // Others: the Sidecar shows them "done" throughout; their process is the signal.
        #expect(E.machineRunState(sawWorking: true, status: .done, alive: true, ended: false, hooked: false) == .working)
        #expect(E.machineRunState(sawWorking: false, status: .done, alive: false, ended: false, hooked: false) == .waiting)
        #expect(E.machineRunState(sawWorking: true, status: .done, alive: false, ended: false, hooked: false) == .exited)
        #expect(E.machineRunState(sawWorking: false, status: nil, alive: nil, ended: true, hooked: false) == .finished)
        #expect(E.hasSidecarHooks(.claude) && !E.hasSidecarHooks(.codex) && !E.hasSidecarHooks(.kimi))
        let sid = UUID()
        let r = E.machineRunResult(status: 200, json: ["ok": true, "id": sid.uuidString, "branch": "wt/x"],
                                   machine: "Studio", detail: "d")
        #expect(r.sessionID == sid)
    }

    @Test("a Sidecar run is followed to its end across polls and a restart, and stamped done once")
    @MainActor func followed() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("auto-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let machine = UUID(), sid = UUID()
        var store = ScheduledAutomationStore(fileURL: file)
        let a = ScheduledAutomation(profileID: machine)
        store.upsert(a)
        var run = AutomationRunRecord(automationID: a.id, firedAt: Date(), outcome: .launched,
                                      detail: "d", branchSlug: "nightly-261203-0900-abcd", tool: .claude)
        run.machineSessionID = sid
        store.record(run)
        var engine = ScheduledAutomationEngine(store: store, delegate: nil)
        var completed: [UUID] = []
        engine.onRunCompleted = { completed.append($0.id) }
        func poll(_ status: AgentStatus?, ended: Bool = false, on m: UUID? = nil) {
            engine.machinePolled(m ?? machine) { $0 == sid ? (status, true, ended, true) : nil }
        }
        func unlisted() { engine.machinePolled(machine) { _ in nil } }
        poll(.done)                     // the agent starting
        #expect(store.runs.first?.completedAt == nil)
        poll(.working, on: UUID())      // another Mac's report: not this run's
        #expect(store.runs.first?.machineSawWorking == nil)
        poll(.working)
        #expect(store.runs.first?.machineSawWorking == true)
        poll(.needsInput)
        #expect(store.runs.first?.completedAt == nil)

        // A restart: the run and what was seen of it come back from disk.
        store = ScheduledAutomationStore(fileURL: file)
        engine = ScheduledAutomationEngine(store: store, delegate: nil)
        engine.onRunCompleted = { completed.append($0.id) }
        #expect(store.runs.first?.machineSessionID == sid)
        unlisted()                      // not listed this time: waited on
        #expect(store.runs.first?.completedAt == nil)
        poll(.done)
        #expect(store.runs.first?.completedAt != nil)
        poll(.done, ended: true)
        #expect(completed == [run.id])
    }

    @Test("an agent without Sidecar hooks finishes when its process exits, or its session ends")
    @MainActor func unhooked() {
        func setup(_ tool: Profile.Tool) -> (ScheduledAutomationStore, ScheduledAutomationEngine, UUID) {
            let store = ScheduledAutomationStore(fileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("auto-\(UUID().uuidString).json"))
            let machine = UUID()
            let a = ScheduledAutomation(profileID: machine)
            store.upsert(a)
            var run = AutomationRunRecord(automationID: a.id, firedAt: Date(), outcome: .launched,
                                          detail: "d", tool: tool)
            run.machineSessionID = UUID()
            store.record(run)
            return (store, ScheduledAutomationEngine(store: store, delegate: nil), machine)
        }
        let (store, engine, machine) = setup(.codex)
        engine.machinePolled(machine) { _ in (.done, nil, false, false) }    // not up yet
        engine.machinePolled(machine) { _ in (.done, false, false, false) }  // not seen alive: not an exit
        #expect(store.runs.first?.completedAt == nil)
        engine.machinePolled(machine) { _ in (.done, true, false, true) }   // its "done" isn't a turn's end
        #expect(store.runs.first?.completedAt == nil)
        engine.machinePolled(machine) { _ in (.done, false, false, true) }  // gone once: a failed scan looks the same
        #expect(store.runs.first?.completedAt == nil)
        engine.machinePolled(machine) { _ in (.done, true, false, true) }   // it was there after all
        engine.machinePolled(machine) { _ in (.done, false, false, true) }
        #expect(store.runs.first?.completedAt == nil)
        engine.machinePolled(machine) { _ in (.done, false, false, true) }  // gone twice in a row: exited
        #expect(store.runs.first?.completedAt != nil)

        let (s2, e2, m2) = setup(.omp)
        e2.machinePolled(m2) { _ in (nil, nil, true, false) }
        #expect(s2.runs.first?.completedAt != nil)
    }

    @Test("the app hands every Sidecar poll to the engine")
    func pollWiring() throws {
        let app = try Self.src("Sources/AgentCoding/BromureAC.swift")
        #expect(app.contains("self.scheduledAutomationEngine.machinePolled(m.id)"))
        // The Linux server's attached machines too (LinuxMachines).
        let linux = try Self.src("linux/ACLinux/Sources/ACLinux/DaemonMachines.swift")
        #expect(linux.contains("engine.machinePolled(m.id)"))
        // The launch grace counts from the Mac's answer (queuedAt).
        let engine = try Self.src("Sources/AgentCoding/ScheduledAutomations.swift")
        #expect(engine.contains("if r.outcome == .launched { run.queuedAt = Date() }"))
        let links = try Self.src("Sources/AgentCoding/MachineLinks.swift")
        #expect(links.contains("onPolled?()"))
    }

    /// Finding: "Sidecar event triggers cannot obtain their polling
    /// credentials". The poller fell back to the Mac's stand-in workspace,
    /// which holds no GitHub token or Linear key, so every event automation
    /// there failed "No usable github.com token"; the editor offered "Add
    /// one…" for a token that can't be added. Event triggers are now refused
    /// on a Sidecar Mac, with the reason, wherever an automation is saved or
    /// polled.
    @Test("only schedule and chained triggers run on a Sidecar Mac; the others say why")
    func triggerKinds() {
        for k in ScheduledAutomation.TriggerKind.allCases {
            let ok = k == .schedule || k == .afterAutomation
            #expect(k.runsOnSidecar == ok)
            #expect((k.sidecarRefusal == nil) == ok)
        }
        #expect(ScheduledAutomation.TriggerKind.linearIssue.sidecarRefusal?.contains("Sidecar") == true)
    }

    @Test("the poller, the editor and the remote save all apply the Sidecar rule, not the stand-in's empty tokens")
    func eventWiring() throws {
        let engine = try Self.src("Sources/AgentCoding/ScheduledAutomations.swift")
        #expect(!engine.contains("attachedMachines[a.profileID]?.profile"))
        let refuse = try #require(engine.range(of: "next.lastError = a.trigger.sidecarRefusal"))
        let tokens = try #require(engine.range(of: "profile.gitHTTPSCredentials.first(where:"))
        #expect(refuse.lowerBound < tokens.lowerBound)
        let app = try Self.src("Sources/AgentCoding/BromureAC.swift")
        let upsert = try #require(app.range(of: "func automationUpsertScheduled("))
        #expect(app[upsert.lowerBound...].prefix(900).contains("automation.trigger.sidecarRefusal != nil"))
        // The Linux server's remote save (a fat client's upsert) too.
        let linux = try Self.src("linux/ACLinux/Sources/ACLinux/DaemonTasks.swift")
        let linuxUpsert = try #require(linux.range(of: "func upsertAutomation("))
        #expect(linux[linuxUpsert.lowerBound...].prefix(900).contains("automation.trigger.sidecarRefusal != nil"))
        let editor = try Self.src("Sources/AgentCoding/ScheduledAutomationViews.swift")
        #expect(editor.contains("guard let p = selectedProfile, !onSidecar else { return false }"))
        #expect(editor.contains("if onSidecar, !draft.trigger.runsOnSidecar {"))
        for caller in ["Sources/AgentCoding/UnifiedSessionWindow.swift", "Sources/AgentCoding/FatClientController.swift",
                       "ios/BromureRemote/Sources/BromureRemote/HostMirrorScreen.swift"] {
            #expect(try Self.src(caller).contains("sidecarIDs:"), "\(caller) doesn't tell the editor which workspaces are Sidecar Macs")
        }
    }

    // Finding: "Short Sidecar runs can remain launched forever when no poll
    // sees them working". An agent gone before any poll here saw it working
    // was `waiting` for good: no completedAt, its slot held, no chain.

    @Test("an agent gone before any poll saw it working exits once the Sidecar saw it run, or the launch grace is over")
    func unseenExit() {
        typealias E = ScheduledAutomationEngine
        for hooked in [true, false] {
            #expect(E.machineRunState(sawWorking: false, status: .done, alive: false, ended: false, hooked: hooked,
                                      agentSeen: true, launchedFor: 5) == .exited)
            #expect(E.machineRunState(sawWorking: false, status: .done, alive: false, ended: false, hooked: hooked,
                                      agentSeen: false, launchedFor: 5) == .waiting)
            #expect(E.machineRunState(sawWorking: false, status: .done, alive: false, ended: false, hooked: hooked,
                                      agentSeen: false, launchedFor: E.machineLaunchGrace) == .exited)
        }
    }

    @Test("a short run that no poll saw working finishes after two polls with its agent gone, and only then")
    @MainActor func shortRun() {
        let store = ScheduledAutomationStore(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("auto-\(UUID().uuidString).json"))
        let machine = UUID()
        let a = ScheduledAutomation(profileID: machine)
        store.upsert(a)
        var run = AutomationRunRecord(automationID: a.id, firedAt: Date(), outcome: .launched, detail: "d", tool: .codex)
        run.machineSessionID = UUID()
        store.record(run)
        let engine = ScheduledAutomationEngine(store: store, delegate: nil)
        // The Sidecar saw it run; this app never did.
        engine.machinePolled(machine) { _ in (.done, false, false, true) }
        #expect(store.runs.first?.completedAt == nil)          // one scan isn't enough
        engine.machinePolled(machine) { _ in (.done, false, false, true) }
        #expect(store.runs.first?.completedAt != nil)

        // Never seen running at all: held through the launch grace, then settled.
        var r2 = AutomationRunRecord(automationID: a.id, firedAt: Date(), outcome: .launched, detail: "d2", tool: .codex)
        r2.machineSessionID = UUID()
        store.record(r2)
        let later = Date().addingTimeInterval(ScheduledAutomationEngine.machineLaunchGrace + 1)
        engine.machinePolled(machine) { _ in (.done, false, false, false) }
        engine.machinePolled(machine) { _ in (.done, false, false, false) }
        #expect(store.runs.first { $0.id == r2.id }?.completedAt == nil)
        engine.machinePolled(machine, now: later) { _ in (.done, false, false, false) }
        engine.machinePolled(machine, now: later) { _ in (.done, false, false, false) }
        #expect(store.runs.first { $0.id == r2.id }?.completedAt != nil)
    }

    // Finding: "Sidecar completion archives non-Claude tabs without
    // preserving their output". A finished run's session was archived (its
    // window killed) even when no transcript was kept -- every non-Claude
    // Sidecar run, whose /transcript is a 404 -- so its output was gone.

    @Test("a finished run's session is put away only when asked to and its output was kept")
    func closeOnlyWhenKept() {
        typealias E = ScheduledAutomationEngine
        #expect(E.closesFinishedRun(closeWhenDone: true, transcriptKept: true))
        #expect(!E.closesFinishedRun(closeWhenDone: true, transcriptKept: false))
        #expect(!E.closesFinishedRun(closeWhenDone: false, transcriptKept: true))
    }

    @Test("both finish paths check what was kept before closing; a disposable clone still goes")
    func closeWiring() throws {
        let engine = try Self.src("Sources/AgentCoding/ScheduledAutomations.swift")
        let sidecarGate = try #require(engine.range(of: "closesFinishedRun(closeWhenDone: closeWhenDone, transcriptKept: kept)"))
        let archive = try #require(engine.range(of: "/archive\", [:])"))
        #expect(sidecarGate.lowerBound < archive.lowerBound)
        #expect(engine.contains("kept = (try? AutomationRunArchive.saveTranscript(data, runID: runID)) != nil"))
        #expect(engine.contains("let data = Self.exactMachineTranscript(status: r.status, json: r.json), !data.isEmpty {"))   // an empty one isn't output kept
        let vmGate = try #require(engine.range(of: "transcriptKept: kept || cloneID != nil"))
        let vmClose = try #require(engine.range(of: "delegate.archiveFinishedSession(profileID: profileID, worktreeBranch: branch)"))
        #expect(vmGate.lowerBound < vmClose.lowerBound)
        let app = try Self.src("Sources/AgentCoding/BromureAC.swift")
        #expect(app.contains("tool: Profile.Tool = .claude) async -> Bool {"))
    }

    // Finding: "Sidecar run archive can attach a different Claude
    // conversation to a run". The archive took the Sidecar's /transcript,
    // which falls back to the folder's newest conversation file.

    @Test("a run's archived transcript is only one the Sidecar says is the session's own")
    func exactTranscript() {
        typealias E = ScheduledAutomationEngine
        let b64 = Data("{}\n".utf8).base64EncodedString()
        #expect(E.exactMachineTranscript(status: 200, json: ["transcript": b64, "exact": true]) == Data("{}\n".utf8))
        // An older Sidecar's answer (no "exact"), a refusal, junk: nothing archived.
        #expect(E.exactMachineTranscript(status: 200, json: ["transcript": b64]) == nil)
        #expect(E.exactMachineTranscript(status: 404, json: ["error": "No transcript"]) == nil)
        #expect(E.exactMachineTranscript(status: 200, json: ["transcript": "%%%", "exact": true]) == nil)
    }

    @Test("the archive asks for the exact transcript, for Claude only, and the Sidecar's exact read has no newest-file fallback")
    func exactWiring() throws {
        let engine = try Self.src("Sources/AgentCoding/ScheduledAutomations.swift")
        #expect(!engine.contains("/transcript\", nil)"))
        let ask = try #require(engine.range(of: "/transcript-exact\", nil)"))
        let gate = try #require(engine.range(of: "if Self.hasSidecarHooks(tool),"))
        #expect(gate.lowerBound < ask.lowerBound)
        let pick = try Self.src("Sources/AgentHost/TranscriptFile.swift")
        let stop = try #require(pick.range(of: "guard !exact else { return nil }"))
        let newest = try #require(pick.range(of: "files.max"))
        #expect(stop.lowerBound < newest.lowerBound)
        let server = try Self.src("Sources/AgentHost/ControlServer.swift")
        #expect(server.contains("engine.transcript(id, exact: true)"))
    }

    @Test("the Windows Sidecar answers /transcript-exact too, with no newest-file fallback, and both Sidecars resolve symlinks")
    func exactOnBothSidecars() throws {
        let routes = try Self.src("sidecar/internal/control/routes.go")
        #expect(routes.contains("e.TranscriptExact(id)"))
        #expect(routes.contains("\"exact\": true"))
        let go = try Self.src("sidecar/internal/sessions/transcript.go")
        let pick = try #require(go.range(of: "func PickTranscript("))
        let body = go[pick.lowerBound...].prefix(900)
        let stop = try #require(body.range(of: "if exact {\n\t\treturn \"\"\n\t}"))
        let newest = try #require(body.range(of: "newest(dir, \".jsonl\")"))
        #expect(stop.lowerBound < newest.lowerBound)
        #expect(go.contains("filepath.EvalSymlinks(p)"))
        let mac = try Self.src("Sources/AgentHost/TranscriptFile.swift")
        #expect(mac.contains("resolvingSymlinksInPath()"))
    }
}
