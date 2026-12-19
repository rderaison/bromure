import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

/// Finding CWE-362, "Stopping a resumed task during file transfer still
/// launches the agent": the resume of a stopped task went In Progress, then
/// copied the task's attached files; Stop & Return to Backlog during the
/// copy put it back, yet the copy's end still launched the agent with the
/// old branch. A run's steps now check it's still their run.
@Suite("Task resume: a stop during the file copy wins")
@MainActor
struct TaskResumeStopRaceTests {
    /// A workspace that's up, holds the task's checkout, and copies files
    /// only when the test lets it.
    @MainActor
    final class Host: CodingTaskHost {
        let ws: Profile
        var actions: [String] = []
        var typed: [String] = []
        var fileOpStarted = false
        private var held: [CheckedContinuation<Void, Never>] = []
        init(ws: Profile) { self.ws = ws }
        func release() { let h = held; held = []; h.forEach { $0.resume() } }

        func guestExec(profileID: Profile.ID, command: String, timeout: Int) async throws -> String {
            if command.contains("show-ref --verify") { return "ok /home/ubuntu/repo /home/ubuntu/wt/x\n" }
            return ""
        }
        func automationWorktreeCommand(profileNameOrID: String, action: String, args: [String]) -> Bool {
            actions.append(action); return true
        }
        func guestFileOp(profileID: Profile.ID, op: [String: Any], timeout: Int) async throws -> [String: Any] {
            if !fileOpStarted {
                fileOpStarted = true
                await withCheckedContinuation { held.append($0) }
            }
            return ["ok": true]
        }
        func typeOnMachine(profileID: Profile.ID, target: PaneTarget, text: String) async -> RemoteTypeResult {
            typed.append(text); return .unsupported
        }
        func typeIntoPane(profileID: Profile.ID, target: PaneTarget, text: String, timeout: Int) async -> String? {
            typed.append(text); return nil
        }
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
        let agentSessionStore = AgentSessionStore(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("race-sessions-\(UUID().uuidString).json"))
        func dispatcherSendBack(_ taskID: UUID, feedback: String) async -> Bool { false }
        func dispatcherSteerLanding(_ taskID: UUID, text: String) async -> Bool { false }
        func dispatcherRecall(_ taskID: UUID) {}
    }

    static func settle(_ until: () -> Bool, seconds: Double = 10) async {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { try? await Task.sleep(nanoseconds: 20_000_000) }
    }

    @Test("Stop & Return to Backlog while a resume copies the files: nothing is launched")
    func stopDuringCopy() async throws {
        let ws = Profile(name: "ws", tool: .claude, authMode: .token)
        let host = Host(ws: ws)
        let store = CodingTaskStore(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("race-\(UUID().uuidString).json"))
        let engine = CodingTaskEngine(store: store, delegate: host)
        var t = CodingTask(title: "Resume me", profileID: ws.id)
        t.repoPath = "~/repo"
        t.resumeBranch = "wt/resume-me"
        store.upsert(t)
        _ = try store.addAttachment(to: t.id, name: "notes.txt", data: Data("hi".utf8), isImage: false)

        engine.start(t.id)
        await Self.settle { host.fileOpStarted }
        #expect(host.fileOpStarted)
        #expect(store.task(t.id)?.stage == .inProgress)

        // The user stops it while the copy runs.
        #expect(engine.stopToBacklog(t.id) == nil)
        #expect(store.task(t.id)?.stage == .backlog)
        host.release()
        // Let the resume's task run to its end.
        try? await Task.sleep(nanoseconds: 500_000_000)

        #expect(!host.actions.contains("task-resume"))
        #expect(host.typed.isEmpty)
        #expect(store.task(t.id)?.stage == .backlog)
        #expect(store.task(t.id)?.resumeBranch == "wt/resume-me")
    }

    @Test("without a stop, the same resume launches the agent")
    func resumeLaunches() async throws {
        let ws = Profile(name: "ws", tool: .claude, authMode: .token)
        let host = Host(ws: ws)
        let store = CodingTaskStore(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("race-\(UUID().uuidString).json"))
        let engine = CodingTaskEngine(store: store, delegate: host)
        var t = CodingTask(title: "Resume me", profileID: ws.id)
        t.repoPath = "~/repo"
        t.resumeBranch = "wt/resume-me"
        store.upsert(t)
        _ = try store.addAttachment(to: t.id, name: "notes.txt", data: Data("hi".utf8), isImage: false)

        engine.start(t.id)
        await Self.settle { host.fileOpStarted }
        host.release()
        await Self.settle { host.actions.contains("task-resume") }
        #expect(host.actions.contains("task-resume"))
        #expect(store.task(t.id)?.stage == .inProgress)
    }

    @Test("a run mark changes with a stop, a restart or a discard, not with unrelated edits")
    func runMark() {
        var t = CodingTask(title: "x", profileID: UUID())
        t.stage = .inProgress; t.startedAt = Date(); t.branch = "wt/x"
        let m = CodingTaskEngine.runMark(t)
        var u = t; u.lastError = "e"; u.parentBranch = "main"; u.worktreeDir = "/d"
        #expect(CodingTaskEngine.runMark(u) == m)
        u = t; u.stage = .backlog; u.startedAt = nil; u.branch = nil
        #expect(CodingTaskEngine.runMark(u) != m)
        u = t; u.startedAt = Date().addingTimeInterval(5)
        #expect(CodingTaskEngine.runMark(u) != m)
        u = t; u.stage = .done
        #expect(CodingTaskEngine.runMark(u) != m)
    }
}
