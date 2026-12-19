import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

/// Finding CWE-362, "Final attachment assignment can redirect a card while
/// its original worktree is starting": a client's last step after its
/// uploads is `/assign`. Another client's Start in between set `startingAt`
/// (the card still in the Backlog while the start's checks run, its
/// workspace captured); the assignment was accepted, the card renamed for
/// the session and moved to its workspace, while the worktree went on
/// starting in the old one. A start being checked refuses an assignment
/// (and a hand-over) now.
@MainActor
private final class Host: TaskDispatchHost {
    let codingTaskStore: CodingTaskStore
    let codingTaskEngine: CodingTaskEngine
    let delegationEngine: DelegationEngine
    let agentRoomStore = AgentRoomStore(mirror: true)
    var sessions: [AgentSession] = []

    init() {
        let tmp = FileManager.default.temporaryDirectory
        codingTaskStore = CodingTaskStore(fileURL: tmp.appendingPathComponent("assign-starting-\(UUID().uuidString).json"))
        codingTaskEngine = CodingTaskEngine(store: codingTaskStore, delegate: nil)
        let ss = AgentSessionStore(fileURL: tmp.appendingPathComponent("assign-starting-s-\(UUID().uuidString).json"))
        let ds = DelegationStore(fileURL: tmp.appendingPathComponent("assign-starting-d-\(UUID().uuidString).json"))
        let se = AgentSessionEngine(store: ss, delegate: nil)
        delegationEngine = DelegationEngine(store: ds, sessions: ss, sessionEngine: se, delegate: nil)
    }

    var allSessionRecords: [AgentSession] { sessions }
    var sessionListModel: SessionListModel? { nil }
    func attachedMachineName(_ id: Profile.ID) -> String? { nil }
    func ensureSwitchboard(room: AgentRoom?) -> UUID? { nil }

    func guestExec(profileID: Profile.ID, command: String, timeout: Int) async throws -> String { "" }
    func guestFileOp(profileID: Profile.ID, op: [String: Any], timeout: Int) async throws -> [String: Any] { [:] }
    func fetchSessionTranscript(_ s: AgentSession) async -> String? { nil }
    func automationWorktreeCommand(profileNameOrID: String, action: String, args: [String]) -> Bool { false }
    func pushCodexAuth(profileID: UUID) async -> Bool { true }
    func pushClaudeStandIn(profileID: UUID) async -> Bool { true }
    func profile(for id: Profile.ID) -> Profile? { nil }
    func startProfile(_ id: Profile.ID) {}
    func startProfileQuietly(_ id: Profile.ID) {}
    func workspaceUp(_ id: Profile.ID) -> Bool? { nil }
    func startProfileRemotely(_ id: Profile.ID) {}
    func unattendedLaunchRefusal(_ id: Profile.ID) -> String? { nil }
    func tabsModel(for id: Profile.ID) -> TabsModel? { nil }
    func chatIsWorking(profileID: Profile.ID, window: Int) -> Bool? { nil }
    func requestCloseTab(index: Int, profileID: Profile.ID) {}
    func isAttachedMachine(_ id: Profile.ID) -> Bool { false }
    func sessionRecord(_ id: UUID) -> AgentSession? { sessions.first { $0.id == id } }
    func attachedMachineExec(sessionID id: UUID, command: String, timeout: Int) async throws -> String? { nil }
    func codingTaskOwnsLiveTab(profileID: Profile.ID, branch: String) -> Bool { false }
    func followSucceededSession(old: UUID, new: UUID) {}
    func typeOnMachine(profileID: Profile.ID, target: PaneTarget, text: String) async -> RemoteTypeResult { .unsupported }
    func typeIntoPane(profileID: Profile.ID, target: PaneTarget, text: String, timeout: Int) async -> String? { nil }
}

@MainActor
@Suite("Tasks: a start being checked can't be queued elsewhere")
struct TaskAssignWhileStartingTests {
    private func setup() -> (Host, TaskDispatcher, AgentSession, CodingTask) {
        let host = Host()
        let worker = AgentSession(profileID: UUID(), tool: .claude, title: "Hot", cwd: "~/w", windowIndex: 4)
        host.sessions = [worker]
        let t = CodingTask(title: "Fix the login redirect", profileID: UUID())
        host.codingTaskStore.upsert(t)
        return (host, TaskDispatcher(delegate: host), worker, t)
    }

    @Test("the finding: the final /assign while a start is being checked is refused; assignee and workspace unchanged")
    func refusedWhileStarting() throws {
        let (host, dispatcher, worker, t) = setup()
        let store = host.codingTaskStore
        // Another client's Start: still in the Backlog, its checks running.
        store.mutate(t.id) { $0.startingAt = Date() }
        #expect(store.task(t.id)?.isStarting == true)

        let a = TaskAssignment(kind: .session, id: worker.id, label: "@hot")
        #expect(!dispatcher.assign(t.id, to: a))
        let after = try #require(store.task(t.id))
        #expect(after.assignment == nil)
        #expect(after.profileID == t.profileID, "the card stays on the workspace its worktree starts in")
        #expect(after.startingAt != nil)
        // Taking it off a queue is refused the same way.
        #expect(!dispatcher.assign(t.id, to: nil))
    }

    @Test("without a start under way the same assignment goes through, onto the session's workspace")
    func acceptedWhenWaiting() throws {
        let (host, dispatcher, worker, t) = setup()
        let a = TaskAssignment(kind: .session, id: worker.id, label: "@hot")
        #expect(dispatcher.assign(t.id, to: a))
        let after = try #require(host.codingTaskStore.task(t.id))
        #expect(after.assignment == a)
        #expect(after.profileID == worker.profileID)
    }

    @Test("a start that stalled past its bound no longer holds the card")
    func staleStartDoesNotHold() {
        let (host, dispatcher, worker, t) = setup()
        host.codingTaskStore.mutate(t.id) { $0.startingAt = Date().addingTimeInterval(-901) }
        #expect(dispatcher.assign(t.id, to: TaskAssignment(kind: .session, id: worker.id, label: "@hot")))
    }

    @Test("a save while a start is being checked keeps its workspace, assignee and start; edits go through")
    func saveWhileStarting() throws {
        let (host, _, worker, t) = setup()
        let store = host.codingTaskStore
        store.mutate(t.id) { $0.startingAt = Date() }
        let started = try #require(store.task(t.id))
        // The editor's snapshot, retargeted at the session.
        var draft = t
        draft.title = "Fix the login redirect (edited)"
        draft.assignment = TaskAssignment(kind: .session, id: worker.id, label: "@hot")
        draft.profileID = worker.profileID
        draft.startingAt = nil
        draft.stage = .inProgress
        draft.repoPath = "~/elsewhere"
        draft.tool = .codex
        draft.cloneURL = "https://example.invalid/x.git"
        draft.resumeBranch = "wt/other"
        store.upsert(draft)
        let after = try #require(store.task(t.id))
        #expect(after.title == "Fix the login redirect (edited)")
        #expect(after.profileID == t.profileID)
        #expect(after.assignment == nil)
        #expect(after.startingAt == started.startingAt)
        #expect(after.stage == started.stage && after.isStarting)
        #expect(after.repoPath == started.repoPath && after.tool == started.tool)
        #expect(after.cloneURL == started.cloneURL && after.resumeBranch == started.resumeBranch)

        // Nothing starting: the save takes them all.
        store.mutate(t.id) { $0.startingAt = nil }
        store.upsert(draft)
        #expect(store.task(t.id)?.profileID == worker.profileID)
        #expect(store.task(t.id)?.assignment == draft.assignment)
    }

    @Test("waiting to start: Backlog or Planning, no start being checked")
    func waitingToStart() {
        var t = CodingTask(title: "x", profileID: UUID())
        #expect(t.isWaitingToStart)
        t.stage = .planning
        #expect(t.isWaitingToStart)
        t.startingAt = Date()
        #expect(!t.isWaitingToStart)
        t.startingAt = nil
        for s in [CodingTask.Stage.inProgress, .testing, .done] {
            t.stage = s
            #expect(!t.isWaitingToStart, "\(s)")
        }
    }

    @Test("the dispatcher's hand-over and RepoWatch's re-queue go through the same check")
    func wiring() throws {
        let top = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func src(_ f: String) throws -> String { try String(contentsOf: top.appendingPathComponent(f), encoding: .utf8) }
        let dispatch = try src("Sources/AgentCoding/TaskDispatch.swift")
        #expect(dispatch.components(separatedBy: "task.isWaitingToStart else").count == 3)   // assign + dispatch
        #expect(try src("Sources/AgentCoding/RepoWatchEngine.swift")
            .contains("guard delegate.taskDispatcher.assign(tid, to: assignee) else { return tid }"))
    }
}
