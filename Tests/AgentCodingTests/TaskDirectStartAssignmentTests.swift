import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

/// Finding: "Stop leaves a manually started worktree running when the card
/// still has a session assignment". A card queued for a busy session,
/// started directly (the `start` command), ran in its own worktree with the
/// assignment still on it. Stop read that as a hand-over: it only reset the
/// card -- the agent's session wasn't put away, its branch wasn't kept, and
/// a second start cut another branch. A direct start drops the queued
/// assignment now.
@Suite("Tasks: a card started directly is no longer queued for a session")
@MainActor
struct TaskDirectStartAssignmentTests {
    @MainActor
    final class Host: CodingTaskHost {
        let ws: Profile
        var actions: [String] = []
        var recalled: [UUID] = []
        var execs: [String] = []
        var launches = true
        init(ws: Profile) { self.ws = ws }

        func guestExec(profileID: Profile.ID, command: String, timeout: Int) async throws -> String {
            execs.append(command)
            if command.contains("show-ref --verify") { return "ok /home/ubuntu/repo /home/ubuntu/wt/x\n" }
            return ""
        }
        func automationWorktreeCommand(profileNameOrID: String, action: String, args: [String]) -> Bool {
            actions.append(action); return launches
        }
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
        let agentSessionStore = AgentSessionStore(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("direct-start-sessions-\(UUID().uuidString).json"))
        func dispatcherSendBack(_ taskID: UUID, feedback: String) async -> Bool { false }
        func dispatcherSteerLanding(_ taskID: UUID, text: String) async -> Bool { false }
        func dispatcherRecall(_ taskID: UUID) { recalled.append(taskID) }
    }

    private static func settle(_ until: () -> Bool, seconds: Double = 10) async {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { try? await Task.sleep(nanoseconds: 20_000_000) }
    }

    private static let busy = TaskAssignment(kind: .session, id: UUID(), label: "@hotfixes")

    private func setup(resumeBranch: String? = nil) -> (Host, CodingTaskStore, CodingTaskEngine, CodingTask) {
        let ws = Profile(name: "ws", tool: .claude, authMode: .token)
        let host = Host(ws: ws)
        let store = CodingTaskStore(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("direct-start-\(UUID().uuidString).json"))
        let engine = CodingTaskEngine(store: store, delegate: host)
        var t = CodingTask(title: "Fix the thing", profileID: ws.id)
        t.repoPath = "~/repo"
        t.assignment = Self.busy          // queued for a session that's busy
        t.resumeBranch = resumeBranch
        store.upsert(t)
        return (host, store, engine, t)
    }

    @Test("the finding: Start on a queued card, then Stop: its session is put away and its branch kept")
    func startThenStop() async throws {
        let (host, store, engine, t) = setup()
        engine.start(t.id)
        await Self.settle { host.actions.contains("run") }
        let started = try #require(store.task(t.id))
        #expect(started.stage == .inProgress)
        #expect(started.assignment == nil, "a card run in its own worktree is no longer queued for the session")
        let slug = try #require(started.branchSlug)

        #expect(engine.stopToBacklog(t.id) == nil)
        #expect(host.recalled.isEmpty, "not a hand-over: nothing to recall")
        let stopped = try #require(store.task(t.id))
        #expect(stopped.stage == .backlog)
        #expect(stopped.resumeBranch == "wt/" + slug, "the branch is kept for the next start")
        // Its session's tab is put away (closed by branch in the guest).
        await Self.settle { host.execs.contains { $0.contains(slug) } }
        #expect(host.execs.contains { $0.contains(slug) })
    }

    @Test("a resume of a stopped card started directly drops the queued assignment too")
    func resumeDropsAssignment() async throws {
        let (host, store, engine, t) = setup(resumeBranch: "wt/fix-the-thing")
        engine.start(t.id)
        await Self.settle { host.actions.contains("task-resume") }
        #expect(store.task(t.id)?.stage == .inProgress)
        #expect(store.task(t.id)?.assignment == nil)
    }

    @Test("a refused start keeps the card queued for its session")
    func refusedKeepsAssignment() async throws {
        let (_, store, engine, t) = setup()
        store.mutate(t.id) { $0.profileID = UUID() }   // its workspace is gone
        engine.start(t.id)
        #expect(store.task(t.id)?.stage == .backlog)
        #expect(store.task(t.id)?.assignment == Self.busy)
    }

    @Test("a launch that couldn't go out reverts the card, still queued for its session")
    func failedLaunchKeepsAssignment() async throws {
        let (host, store, engine, t) = setup()
        host.launches = false
        engine.start(t.id)
        await Self.settle { host.actions.contains("run") && store.task(t.id)?.lastError != nil }
        #expect(store.task(t.id)?.stage == .backlog)
        #expect(store.task(t.id)?.assignment == Self.busy)
    }

    @Test("new agents' own assignment stays: it is a worktree run")
    func newAgentKept() {
        var t = CodingTask(title: "x", profileID: UUID())
        t.assignment = .newAgent
        CodingTaskEngine.runsInOwnWorktree(&t)
        #expect(t.assignment == .newAgent)
        for kind in [TaskAssignment.Kind.session, .room, .switchboard] {
            t.assignment = TaskAssignment(kind: kind, id: UUID(), label: "x")
            CodingTaskEngine.runsInOwnWorktree(&t)
            #expect(t.assignment == nil, "\(kind)")
        }
    }
}
