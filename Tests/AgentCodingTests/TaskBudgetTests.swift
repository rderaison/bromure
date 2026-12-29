import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

/// A task's budget from the board's side: what it counts, when it stops, and
/// how it goes on. The proxy's side is ModelSpendLedgerTests.
@Suite("Task budgets")
@MainActor
struct TaskBudgetTests {
    struct Rig { var host: TaskCheckTests.Host; var store: CodingTaskStore; var engine: CodingTaskEngine; var id: UUID; var ws: UUID; var session: AgentSession }

    func rig(_ dollars: Double? = 1) -> Rig {
        let home = testTemp.appendingPathComponent("budget-\(UUID().uuidString)")
        let ws = Profile(name: "ws", tool: .claude, authMode: .token)
        let host = TaskCheckTests.Host(ws: ws, home: home)
        let store = CodingTaskStore(fileURL: home.appendingPathComponent("tasks.json"))
        let engine = CodingTaskEngine(store: store, delegate: host)
        engine.spendLedger = ModelSpendLedger(file: nil)
        var s = AgentSession(profileID: ws.id, tool: .claude, title: "t")
        s.agentTranscriptID = "AAAA-1111"
        host.agentSessionStore.upsert(s)
        var t = CodingTask(title: "t", profileID: ws.id)
        t.stage = .inProgress; t.sessionID = s.id
        t.budget = dollars.map { TaskBudget(dollars: $0) }
        store.upsert(t)
        engine.syncBudgets()
        return Rig(host: host, store: store, engine: engine, id: t.id, ws: ws.id, session: s)
    }
    /// $0.02 per thousand tokens out.
    func spend(_ r: Rig, _ output: Int, on conversation: String = "aaaa-1111") {
        var m = ModelUsageMeter()
        m.read(["model": "claude-opus-5-6", "usage": ["output_tokens": output]])
        r.engine.spendLedger.record(m, profileID: r.ws, conversation: conversation)
        r.engine.syncBudgets()
    }
    func budget(_ r: Rig) -> TaskBudget? { r.store.task(r.id)?.budget }

    @Test("counts its session, warns near the end, stops at the limit, and goes on when raised")
    func stops() throws {
        let r = rig()
        spend(r, 39_000)
        #expect(budget(r)?.text == "$0.78 of $1.00 (39k tokens)")
        #expect(budget(r)?.isNearlyUsed == false)
        spend(r, 2_000)
        #expect(budget(r)?.isNearlyUsed == true && budget(r)?.isStopped == false)
        #expect(r.engine.spendLedger.refusal(r.ws, "aaaa-1111") == nil)
        spend(r, 10_000)
        #expect(budget(r)?.isStopped == true)
        #expect(r.engine.spendLedger.refusal(r.ws, "aaaa-1111")?.taskID == r.id)
        #expect(r.engine.setBudget(r.id, dollars: 2))
        #expect(budget(r)?.isStopped == false)
        #expect(budget(r)?.spend.usage.output == 51_000)
        #expect(r.engine.spendLedger.refusal(r.ws, "aaaa-1111") == nil)
        // No limit at all: nothing is held any more.
        #expect(r.engine.setBudget(r.id, dollars: nil))
        #expect(budget(r) == nil)
        #expect(!r.engine.spendLedger.hasBudgets(r.ws))
    }

    @Test("a new conversation of the same task doesn't start afresh, and its check counts too")
    func conversations() {
        let r = rig()
        spend(r, 30_000)
        r.host.agentSessionStore.mutate(r.session.id) { $0.agentTranscriptID = "bbbb-2222" }
        r.engine.syncBudgets()
        spend(r, 10_000, on: "bbbb-2222")
        let run = UUID()
        r.store.mutate(r.id) {
            $0.stage = .testing
            $0.check = TaskCheck(phase: .passed, runID: run, checker: "claude", startedAt: Date(), sentBack: 0)
        }
        spend(r, 1_000, on: run.uuidString)
        #expect(budget(r)?.spend.usage.output == 41_000)
        #expect(CodingTaskEngine.checkerCommand(.claude, run: run)?.contains("--session-id \(run.uuidString.lowercased())") == true)
    }

    @Test("a save leaves a saved task's budget alone, also one that doesn't know it; a nonsense limit is refused")
    func edited() throws {
        let r = rig()
        spend(r, 60_000)
        var copy = try #require(r.store.task(r.id))
        for edited in [nil, TaskBudget(dollars: 5)] {
            copy.budget = edited
            copy.title += "!"
            r.store.upsert(copy)
            #expect(r.store.task(r.id)?.title == copy.title)
            #expect(budget(r)?.dollars == 1)
            #expect(budget(r)?.isStopped == true)
        }
        for bad in [0, -1, Double.nan, .infinity, 1e9] {
            #expect(!r.engine.setBudget(r.id, dollars: bad))
        }
        #expect(budget(r)?.dollars == 1)
        // A new task's save carries it, without figures of its own.
        var new = CodingTask(title: "n", profileID: r.ws)
        new.budget = TaskBudget(dollars: 5)
        new.budget?.stoppedAt = Date()
        r.store.upsert(new)
        #expect(r.store.task(new.id)?.budget == TaskBudget(dollars: 5))
    }

    @Test("handed to a session with other work, it says it can't count, and holds nothing")
    func uncounted() {
        let r = rig()
        r.store.mutate(r.id) { $0.delegationID = UUID() }
        spend(r, 90_000)
        #expect(budget(r)?.uncounted == true)
        #expect(budget(r)?.isStopped == false)
        #expect(r.engine.spendLedger.refusal(r.ws, "aaaa-1111") == nil)
    }

    @Test("Add goes past what was spent, by the same step each time")
    func step() {
        var b = TaskBudget(dollars: 5)
        b.spend.dollars = 5.12
        #expect(b.step == 5)
        b.dollars = 12
        #expect(b.step == 10)
        b.dollars = 0.5
        #expect(b.step == 0.5)
    }
}
