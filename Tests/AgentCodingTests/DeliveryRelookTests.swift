import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

/// A delivered card whose worktree lookup failed once (the assignee's
/// machine — a Bromure Sidecar — didn't answer that one call) said "no
/// worktree on branch … was found" for good, with no Merge, though the
/// worktree was there: the only other look was the review window's.
@MainActor
@Suite("Coding tasks: a delivery's worktree is looked for again")
struct DeliveryRelookTests {
    func stuck(deliveredAgo: TimeInterval = 60, now: Date) -> CodingTask {
        var t = CodingTask(title: "x", profileID: UUID(), tool: .claude)
        t.delegationID = UUID()
        t.stage = .testing
        t.testingAt = now.addingTimeInterval(-deliveredAgo)
        t.branch = "wt/x"
        t.lastError = TaskDispatcher.noWorktreeText("wt/x")
        return t
    }

    @Test("a machine that didn't answer is told apart from one that has no such worktree")
    func lookupOutcomes() {
        #expect(CodingTaskEngine.parseWorktreeMetadata("/w\nmain\n/r\n")
                == .answered(dir: "/w", parent: "main", root: "/r"))
        // The command ran and printed nothing for the dir: no worktree.
        #expect(CodingTaskEngine.parseWorktreeMetadata("\nmain\n/r\n")
                == .answered(dir: nil, parent: "main", root: "/r"))
        let none = CodingTaskEngine.WorktreeLookup.unreachable.metadata
        #expect(none.dir == nil && none.parent == nil && none.root == nil)
    }

    @Test("a stuck card is looked for at once, then at a pause doubling from 30 s to 10 minutes")
    func backoff() {
        #expect(TaskDispatcher.relookPause(after: 1) == 30)
        #expect(TaskDispatcher.relookPause(after: 2) == 60)
        #expect(TaskDispatcher.relookPause(after: 3) == 120)
        #expect(TaskDispatcher.relookPause(after: 6) == 600)
        #expect(TaskDispatcher.relookPause(after: 1000) == 600)

        let now = Date()
        let t = stuck(now: now)
        #expect(TaskDispatcher.relookDue(t, count: 0, last: nil, now: now))
        #expect(!TaskDispatcher.relookDue(t, count: 1, last: now.addingTimeInterval(-20), now: now))
        #expect(TaskDispatcher.relookDue(t, count: 1, last: now.addingTimeInterval(-31), now: now))
        #expect(!TaskDispatcher.relookDue(t, count: 3, last: now.addingTimeInterval(-100), now: now))
    }

    @Test("only a card still without its worktree, not being looked for, recently delivered")
    func whichCards() {
        let now = Date()
        var found = stuck(now: now); found.worktreeDir = "/w"
        #expect(!TaskDispatcher.relookDue(found, count: 0, last: nil, now: now))
        var looking = stuck(now: now); looking.locatingSince = now
        #expect(!TaskDispatcher.relookDue(looking, count: 0, last: nil, now: now))
        var done = stuck(now: now); done.stage = .done
        #expect(!TaskDispatcher.relookDue(done, count: 0, last: nil, now: now))
        var noDelegation = stuck(now: now); noDelegation.delegationID = nil
        #expect(!TaskDispatcher.relookDue(noDelegation, count: 0, last: nil, now: now))
        let old = stuck(deliveredAgo: TaskDispatcher.relookFor + 60, now: now)
        #expect(!TaskDispatcher.relookDue(old, count: 0, last: nil, now: now))
    }

    @Test("wiring: delivery asks again while the machine doesn't answer; the timer re-looks stuck cards")
    func wiring() throws {
        let top = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let src = try String(contentsOf: top.appendingPathComponent("Sources/AgentCoding/TaskDispatch.swift"),
                             encoding: .utf8)
        #expect(src.contains("for pause in Self.deliveryRetryPauses where look == .unreachable {"))
        #expect(src.contains("pump()\n        relookStuckDeliveries()"))
        #expect(src.contains("await self?.relocateDelivery(id, quiet: true)"))
        #expect(src.contains("if look == .unreachable { unanswered = true; continue }"))
        #expect(!TaskDispatcher.deliveryRetryPauses.isEmpty)
    }
}
