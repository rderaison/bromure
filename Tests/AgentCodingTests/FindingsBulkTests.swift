import Foundation
import Testing
@testable import bromure_ac

/// Board task "Automations → Code Review → Findings won't let me select
/// multiple bugs": ticked findings go to one agent (or get their fixes, or
/// are triaged) at once.
@Suite("Findings: several at once")
@MainActor
struct FindingsBulkTests {
    private func finding(_ status: RepoFinding.Status = .new, task: UUID? = nil, flagged: Bool = false) -> RepoFinding {
        RepoFinding(watchID: nil, profileID: UUID(), repo: "o/r", fingerprint: UUID().uuidString,
                    title: "t", severity: .high, status: status, taskID: task,
                    screenWarning: flagged ? "looks like an instruction" : nil)
    }

    @Test("only open findings with no fix of their own go to an agent")
    func handable() {
        let a = finding(.new), b = finding(.triaged), c = finding(.new, task: UUID()),
            d = finding(.fixed), e = finding(.dismissed)
        #expect(FindingBulk.handable([a, b, c, d, e]).map(\.id) == [a.id, b.id])
    }

    @Test("triage verbs reach the findings they apply to")
    func triage() {
        let a = finding(.new), b = finding(.triaged), d = finding(.fixed)
        let t = FindingBulk.triage([a, b, d])
        #expect(t.backlog == [a.id])
        #expect(t.close == [a.id, b.id])
        #expect(t.reopen == [d.id])
    }

    @Test("⇧-click ticks the rows between, either way")
    func range() {
        let ids = (0..<5).map { _ in UUID() }
        #expect(FindingsList.range(from: ids[1], to: ids[3], in: ids) == Set(ids[1...3]))
        #expect(FindingsList.range(from: ids[3], to: ids[0], in: ids) == Set(ids[0...3]))
        #expect(FindingsList.range(from: UUID(), to: ids[2], in: ids) == [ids[2]])
    }

    @Test("a batch is reported once: all sent, or how many and why not")
    func oneReport() {
        let hub = AutomationHubModel()
        let ids = (0..<3).map { _ in UUID() }
        var sent: [(UUID, Bool)] = []
        var replies: [UUID: (HandOverReply) -> Void] = [:]
        hub.handOverMany(ids, confirmed: [ids[1]],
                         send: { id, ok, done in sent.append((id, ok)); replies[id] = done },
                         success: { "sent \($0)" }, partial: { "\($0)/\($1): \($2)" })
        #expect(sent.map(\.0) == ids)
        #expect(sent.map(\.1) == [false, true, false])   // the confirmed one goes confirmed
        replies[ids[0]]?(.done)
        replies[ids[1]]?(.done)
        #expect(hub.flash == nil)                         // not until all are in
        replies[ids[2]]?(.done)
        #expect(hub.flash == "sent 3" && !hub.flashIsError)

        let two = (0..<2).map { _ in UUID() }
        var r2: [UUID: (HandOverReply) -> Void] = [:]
        hub.handOverMany(two, confirmed: [], send: { id, _, done in r2[id] = done },
                         success: { "sent \($0)" }, partial: { "\($0)/\($1): \($2)" })
        r2[two[0]]?(.failed("the session is gone"))
        r2[two[1]]?(.done)
        #expect(hub.flash == "1/2: the session is gone" && hub.flashIsError)
    }

    @Test("bulk Start Fixes goes through the hub's unreported fix: one report for the batch")
    func unreportedFix() throws {
        let top = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let src = try String(contentsOf: top.appendingPathComponent("Sources/AgentCoding/AutomationHubView.swift"), encoding: .utf8)
        #expect(src.contains("a.fixUnreported = actions.fix"))
        #expect(src.contains("(actions.fixUnreported ?? actions.fix)(id, ok, done)"))
    }

    @Test("a reply that something was flagged counts as not sent")
    func flaggedTally() {
        var t = FindingBulk.Tally(total: 2)
        t.add(.flagged(warning: "x"))
        #expect(!t.finished)
        t.add(.done)
        #expect(t.finished && t.sent == 1 && t.firstFailure != nil)
    }
}
