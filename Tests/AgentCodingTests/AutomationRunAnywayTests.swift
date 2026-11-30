import Foundation
import Testing
@testable import bromure_ac

/// A run the prompt-injection screen blocked sat in Needs Attention with
/// "Dismiss" as its only way out: its event counted as handled, so nothing
/// could make it run. "Run anyway" gives its key up and waives the screen
/// for that event -- for the prompt the screen refused, not a later edit.
@Suite("Automations: a blocked run can be run anyway")
struct AutomationRunAnywayTests {
    @MainActor private func setup(_ trigger: ScheduledAutomation.TriggerKind = .githubIssue)
        -> (ScheduledAutomationStore, ScheduledAutomationEngine, ScheduledAutomation) {
        let store = ScheduledAutomationStore(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("auto-\(UUID().uuidString).json"))
        let a = ScheduledAutomation(profileID: UUID(), trigger: trigger)
        store.upsert(a)
        return (store, ScheduledAutomationEngine(store: store, delegate: nil), a)
    }

    private func blocked(_ a: ScheduledAutomation, _ key: String, prompt: String,
                         at t: Date = Date()) -> AutomationRunRecord {
        var r = AutomationRunRecord(automationID: a.id, firedAt: t, outcome: .blocked,
                                    detail: "Issue #7 — PromptGuard flagged it", itemKey: key)
        r.screenedDigest = ScheduledAutomationEngine.promptDigest(prompt)
        return r
    }

    @Test("only a blocked event's run still in Needs Attention offers it")
    func offered() {
        let a = ScheduledAutomation(profileID: UUID(), trigger: .githubIssue)
        let r = blocked(a, "issue:7", prompt: "p")
        #expect(r.canRunAnyway)
        var dismissed = r; dismissed.acknowledgedAt = Date()
        #expect(!dismissed.canRunAnyway)
        var done = r; done.runAnywayAt = Date()
        #expect(!done.canRunAnyway)
        var noKey = r; noKey.itemKey = nil
        #expect(!noKey.canRunAnyway)
        // Blocked before the digest was kept: nothing to waive it for.
        var old = r; old.screenedDigest = nil
        #expect(!old.canRunAnyway)
        let failed = AutomationRunRecord(automationID: a.id, firedAt: Date(), outcome: .failed,
                                         detail: "x", itemKey: "issue:8")
        #expect(!failed.canRunAnyway)
    }

    @Test("run anyway: out of Needs Attention, the key no longer handled, a waiver for its prompt")
    @MainActor func waives() {
        let (store, engine, a) = setup()
        let r = blocked(a, "issue:7", prompt: "fix #7")
        store.record(r)
        #expect(store.handledItemKeys(for: a.id) == ["issue:7"])
        #expect(store.screenWaivers(for: a.id).isEmpty)

        #expect(engine.runAnyway(r.id))
        let after = store.runs.first { $0.id == r.id }
        #expect(after?.runAnywayAt != nil)
        #expect(after?.acknowledgedAt != nil)
        #expect(AutomationBoard.classify(runs: store.runs) { _ in false }.needsAttention.isEmpty)
        #expect(store.handledItemKeys(for: a.id).isEmpty)
        #expect(store.screenWaivers(for: a.id) == ["issue:7": ScheduledAutomationEngine.promptDigest("fix #7")])
        // Polled on the next tick.
        #expect(store.pollState(for: a.id)?.lastPolledAt == nil)
        // Once only.
        #expect(!engine.runAnyway(r.id))

        // Fired: handled again, and the waiver is spent.
        store.record(AutomationRunRecord(automationID: a.id, firedAt: Date(), outcome: .launched,
                                         detail: "Issue #7", branchSlug: "s", itemKey: "issue:7"))
        #expect(store.handledItemKeys(for: a.id) == ["issue:7"])
        #expect(store.screenWaivers(for: a.id).isEmpty)
    }

    @Test("a dismissed or unknown run can't be run anyway")
    @MainActor func refused() {
        let (store, engine, a) = setup()
        let r = blocked(a, "issue:7", prompt: "p")
        store.record(r)
        store.acknowledge(r.id)
        #expect(!engine.runAnyway(r.id))
        #expect(!engine.runAnyway(UUID()))
        #expect(store.handledItemKeys(for: a.id) == ["issue:7"])
    }

    @Test("an item blocked again after its text changed is a new card; the old waiver doesn't cover it")
    @MainActor func editedIsScreenedAgain() {
        let (store, _, a) = setup()
        let first = blocked(a, "issue:7", prompt: "v1")
        store.record(first)
        #expect(store.waiveScreen(first.id))
        // The poll saw a different prompt, screened it, blocked it again.
        let second = blocked(a, "issue:7", prompt: "v2")
        store.record(second)
        #expect(store.handledItemKeys(for: a.id) == ["issue:7"])
        #expect(store.screenWaivers(for: a.id).isEmpty)
        #expect(AutomationBoard.classify(runs: store.runs) { _ in false }.needsAttention.map(\.id) == [second.id])
        #expect(ScheduledAutomationEngine.promptDigest("v1") != ScheduledAutomationEngine.promptDigest("v2"))
        // The screened text counts too, even where the prompt doesn't use it.
        #expect(ScheduledAutomationEngine.promptDigest("p", screened: "a")
            != ScheduledAutomationEngine.promptDigest("p", screened: "b"))
        #expect(ScheduledAutomationEngine.promptDigest("pa", screened: "")
            != ScheduledAutomationEngine.promptDigest("p", screened: "a"))
    }

    @Test("a commit watch walks back to before a blocked commit run anyway")
    @MainActor func commitRewinds() {
        let (store, engine, a) = setup(.githubCommit)
        let r = blocked(a, "commit:bbbbbbb", prompt: "review b", at: Date(timeIntervalSince1970: 100))
        store.record(r)
        var state = ScheduledAutomationStore.PRPollState(lastPolledAt: Date(), highWater: Date(), tipSHA: "ddddddd")
        state.commitBases = ["commit:bbbbbbb": "aaaaaaa"]
        store.setPollState(state, for: a.id)

        #expect(engine.runAnyway(r.id))
        #expect(store.pollState(for: a.id)?.tipSHA == "aaaaaaa")
        #expect(store.pollState(for: a.id)?.lastPolledAt == nil)
    }

    @Test("a blocked commit's base is kept while it can still be run anyway")
    func basesKept() {
        let a = ScheduledAutomation(profileID: UUID(), trigger: .githubCommit)
        let open = blocked(a, "commit:0000001", prompt: "p")
        var dismissed = blocked(a, "commit:0000002", prompt: "p"); dismissed.acknowledgedAt = Date()
        var waived = blocked(a, "commit:0000003", prompt: "p"); waived.runAnywayAt = Date(); waived.acknowledgedAt = Date()
        var bases: [String: String] = [:]
        for i in 0..<5 { bases["commit:000000\(i)"] = "base\(i)" }
        let kept = ScheduledAutomationEngine.trimmedCommitBases(
            bases, runs: [open, dismissed, waived], handled: ["commit:0000002"],
            underWay: [], firing: "commit:0000004", limit: 1)
        #expect(Set(kept.keys) == ["commit:0000001", "commit:0000003", "commit:0000004"])
    }

    /// Finding CWE-670: "An older waiver overrides a newer Run Anyway
    /// approval for the same item". Run anyway, the item edited, blocked
    /// again, run anyway again: the second approval's digest is the one the
    /// next poll goes by. The older one won (the last visited, newest
    /// first), and the edited item was blocked again however often approved.
    @Test("the same item run anyway twice, edited in between: the latest approval's digest counts")
    @MainActor func latestWaiverWins() {
        let (store, _, a) = setup()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let first = blocked(a, "issue:7", prompt: "fix #7", at: t0)
        store.record(first)
        #expect(store.waiveScreen(first.id, at: t0.addingTimeInterval(10)))
        // Edited before the retry: screened again, blocked again -- a second card.
        let second = blocked(a, "issue:7", prompt: "fix #7, edited", at: t0.addingTimeInterval(60))
        store.record(second)
        #expect(store.screenWaivers(for: a.id).isEmpty)   // the new card holds the key
        #expect(store.waiveScreen(second.id, at: t0.addingTimeInterval(70)))
        #expect(store.screenWaivers(for: a.id)
            == ["issue:7": ScheduledAutomationEngine.promptDigest("fix #7, edited")])
        // The newest card's approval, whatever the clock said: a step back
        // between approvals mustn't bring the older digest back.
        let third = blocked(a, "issue:7", prompt: "fix #7, again", at: t0.addingTimeInterval(120))
        store.record(third)
        #expect(store.waiveScreen(third.id, at: t0.addingTimeInterval(5)))   // the clock went back
        #expect(store.screenWaivers(for: a.id)
            == ["issue:7": ScheduledAutomationEngine.promptDigest("fix #7, again")])
    }
}
