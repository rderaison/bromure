import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

/// Board task "Automations assigned to an agent should be transferable to
/// another": a task handed to the wrong agent is cancelled from its card --
/// the agent told to stop and disregard its work, the card back in the
/// Backlog marked Interrupted, unassigned, ready for someone else.
@Suite("Cancelling an assigned task takes it back, to assign again")
@MainActor
struct TaskCancelAssignedTests {
    private func store() -> (CodingTaskStore, URL) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("cancel-assigned-\(UUID().uuidString).json")
        return (CodingTaskStore(fileURL: url), url)
    }

    private func handedOut(_ s: CodingTaskStore) -> CodingTask {
        var t = CodingTask(title: "Fix the login redirect", profileID: UUID())
        t.stage = .inProgress
        t.startedAt = Date()
        t.branchSlug = "fix-the-login-redirect-261219-0100"
        t.assignment = TaskAssignment(kind: .session, id: UUID(), label: "@wrong-one")
        t.delegationID = UUID()
        t.pendingQuestion = "Which branch?"
        t.pendingAskID = UUID()
        t.assigneeNote = "Looking at the router"
        t.turnEndedAt = Date()
        s.upsert(t)
        return t
    }

    @Test("taken back: in the Backlog, unassigned, nothing of the run left, marked Interrupted from whom")
    func takeBack() throws {
        let (s, url) = store()
        defer { try? FileManager.default.removeItem(at: url) }
        let t = handedOut(s)
        let now = Date()
        s.mutate(t.id) { TaskDispatcher.takeBack(&$0, now: now) }
        let back = try #require(s.task(t.id))
        #expect(back.stage == .backlog)
        #expect(back.assignment == nil && back.delegationID == nil)
        #expect(back.startedAt == nil && back.branchSlug == nil)
        #expect(back.pendingQuestion == nil && back.pendingAskID == nil && back.assigneeNote == nil)
        #expect(back.turnEndedAt == nil)
        #expect(back.interruptedAt == now && back.interruptedFrom == "@wrong-one")
        // The brief itself is kept, for the next one.
        #expect(back.title == "Fix the login redirect")
        // Kept across a relaunch.
        let reloaded = CodingTaskStore(fileURL: url)
        #expect(reloaded.task(t.id)?.interruptedFrom == "@wrong-one")
        #expect(reloaded.task(t.id)?.interruptedAt != nil)
    }

    @Test("handed out or started again, it's no longer Interrupted; edits in the Backlog keep the mark")
    func markClears() throws {
        let (s, url) = store()
        defer { try? FileManager.default.removeItem(at: url) }
        let t = handedOut(s)
        s.mutate(t.id) { TaskDispatcher.takeBack(&$0) }
        // Reassigned (still in the Backlog until it's handed out).
        s.mutate(t.id) {
            $0.assignment = TaskAssignment(kind: .session, id: UUID(), label: "@right-one")
            $0.details = "More detail."
        }
        #expect(s.task(t.id)?.interruptedAt != nil)
        s.mutate(t.id) { $0.stage = .inProgress }
        #expect(s.task(t.id)?.interruptedAt == nil && s.task(t.id)?.interruptedFrom == nil)
    }

    @Test("a take-back confirmed for one run never cancels the next assignee's (CWE-367)")
    func staleRun() throws {
        let (s, url) = store()
        defer { try? FileManager.default.removeItem(at: url) }
        let a = handedOut(s)
        let runA = try #require(a.branchSlug)
        #expect(TaskDispatcher.recallRefusal(a, run: runA) == nil)
        #expect(TaskDispatcher.recallRefusal(a, run: nil) == nil)   // an older client
        // Taken back from another client and handed to B while A's dialog was up.
        s.mutate(a.id) { TaskDispatcher.takeBack(&$0) }
        s.mutate(a.id) {
            $0.stage = .inProgress
            $0.branchSlug = "fix-the-login-redirect-261219-0102"
            $0.assignment = TaskAssignment(kind: .session, id: UUID(), label: "@right-one")
            $0.delegationID = nil   // still being handed over
        }
        let b = try #require(s.task(a.id))
        #expect(TaskDispatcher.recallRefusal(b, run: runA) == TaskDispatcher.recallRunChanged)
        #expect(TaskDispatcher.recallRefusal(b, run: b.branchSlug) == nil)
        // Back in the Backlog meanwhile: refused as before, whatever the run.
        s.mutate(a.id) { TaskDispatcher.takeBack(&$0) }
        #expect(TaskDispatcher.recallRefusal(try #require(s.task(a.id)), run: runA) != nil)
        // A worktree run is still refused.
        s.mutate(a.id) { $0.stage = .inProgress; $0.assignment = .newAgent; $0.branchSlug = runA }
        #expect(TaskDispatcher.recallRefusal(try #require(s.task(a.id)), run: runA) != nil)
    }

    @Test("the assignee is told to stop and to disregard its work")
    func reason() {
        let r = TaskDispatcher.takenBackReason
        #expect(r.contains("Stop working on it now"))
        #expect(r.contains("disregard the work"))
        #expect(r.contains("don't commit, push, merge or deliver"))
    }

    @Test("Cancel is on the assigned card, confirmed; both hosts report a refusal")
    func wiring() throws {
        let top = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func src(_ f: String) throws -> String { try String(contentsOf: top.appendingPathComponent(f), encoding: .utf8) }
        let kanban = try src("Sources/AgentCoding/CodingKanbanView.swift")
        #expect(kanban.contains("Button(role: .destructive) { askCancel() }"))
        #expect(kanban.contains("role: .destructive, action: confirmCancel)"))
        #expect(try src("Sources/AgentCoding/BromureAC.swift")
            .contains("if let why = self.taskDispatcher.recall(id, run: body[\"run\"] as? String) { return [\"ok\": false, \"error\": why] }"))
        #expect(try src("linux/ACLinux/Sources/ACLinux/DaemonTasks.swift")
            .contains("if let why = taskDispatcher?.recall(id, run: body[\"run\"] as? String) { return [\"ok\": false, \"error\": why] }"))
        #expect(try src("web-client/src/features/boards/TaskBoard.tsx").contains("onRecall={() => confirmCancel(t)}"))
        // Every client sends the run its confirmation named.
        #expect(try src("Sources/AgentCoding/FatClientController.swift")
            .contains("recall: { c.taskCommand($0, \"recall\", body: $1.map { [\"run\": $0] }) },"))
        #expect(try src("ios/BromureRemote/Sources/BromureRemote/HostMirrorScreen.swift")
            .contains("recall: { controller.taskCommand($0, \"recall\", body: $1.map { [\"run\": $0] }) },"))
        // Taken back while the request went out: the new delegation is
        // cancelled, never tied to the Interrupted card.
        let dispatch = try src("Sources/AgentCoding/TaskDispatch.swift")
        let handed = try #require(dispatch.range(of: "stillWanted: { engine.stillRun(taskID, run) })"))
        let tied = try #require(dispatch.range(of: "store.mutate(taskID) { $0.delegationID = d.id }"))
        let between = dispatch[handed.upperBound..<tied.lowerBound]
        #expect(between.contains("guard engine.stillRun(taskID, run) else"))
        #expect(between.contains("reason: Self.takenBackReason"))
    }
}
