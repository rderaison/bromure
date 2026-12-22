import Foundation
import Testing
import SandboxEngine
@testable import bromure_ac

@Suite("Waiting in line for a guest connection")
@MainActor
struct GuestConnectionQueueTests {
    private func settle(_ q: ConnectionQueue<Int>, waiting n: Int) async {
        for _ in 0..<2000 where q.waitingCount != n { try? await Task.sleep(for: .milliseconds(2)) }
        #expect(q.waitingCount == n)
    }

    @Test("a message being typed goes before the background reads that came first")
    func priority() async {
        let q = ConnectionQueue<Int>()
        var order: [String] = []
        var tasks: [Task<Void, Never>] = []
        for (i, (name, p)) in [("read1", GuestPriority.background), ("read2", .background), ("type", .user), ("exec", .normal)].enumerated() {
            tasks.append(Task { if await q.take(priority: p.rawValue, within: 60) != nil { order.append(name) } })
            await settle(q, waiting: i + 1)
        }
        for i in 0..<4 {
            q.offer(i)
            for _ in 0..<2000 where order.count != i + 1 { try? await Task.sleep(for: .milliseconds(2)) }
        }
        #expect(order == ["type", "exec", "read1", "read2"])
    }

    @Test("a dead connection is passed over; the wait goes on for a live one")
    func dead() async {
        let q = ConnectionQueue<Int> { $0 >= 0 }
        q.offer(-1); q.offer(-2)
        let t = Task { await q.take(priority: 0, within: 60) }
        await settle(q, waiting: 1)
        q.offer(7)
        #expect(await t.value == 7)
        #expect(q.take() == nil)
    }

    @Test("nobody waits forever: time out, cancel, close")
    func ends() async {
        let q = ConnectionQueue<Int>()
        #expect(await q.take(priority: 0, within: 0.05) == nil)
        let a = Task { await q.take(priority: 0, within: 60) }
        await settle(q, waiting: 1)
        a.cancel()
        #expect(await a.value == nil)
        let b = Task { await q.take(priority: 0, within: 60) }
        await settle(q, waiting: 1)
        q.close()
        #expect(await b.value == nil)
        // One that arrives with nobody waiting is kept for the next.
        q.offer(3)
        #expect(await q.take(priority: 0, within: 60) == 3)
    }

    @Test("every step of typing a message has the user's priority")
    func typing() async {
        var seen: [GuestPriority] = []
        let long = String(repeating: "a long message ", count: 2000)   // staged first
        _ = await PaneTypeGuard.runType(target: .index(1), text: long) { _ in
            seen.append(GuestPriority.current); return ""
        }
        #expect(seen.count > 1 && seen.allSatisfy { $0 == .user })
        #expect(GuestPriority.current == .normal)
    }

    @Test("busy is said as busy")
    func words() {
        #expect(GuestExecError.busy.errorDescription?.contains("up but busy") == true)
        #expect(GuestExecError.connectionFailed.errorDescription?.contains("reach") == false)
    }
}

@Suite("What an agent hears about a peer")
struct DelegationPeerStateTests {
    @Test("busy, free, waiting for its user, ended and asleep are told apart")
    func states() {
        var s = AgentSession(profileID: UUID(), tool: .claude, title: "t", cwd: "~/x")
        #expect(DelegationPeerState.of(s, tab: nil) == .asleep)
        s.windowIndex = 1
        #expect(DelegationPeerState.of(s, tab: .working) == .working)
        #expect(DelegationPeerState.of(s, tab: .needsInput) == .asking)
        #expect(DelegationPeerState.of(s, tab: .done) == .free)
        s.transcriptWorking = true
        #expect(DelegationPeerState.of(s, tab: nil) == .working)
        s.agentAlive = false
        #expect(DelegationPeerState.of(s, tab: .working) == .ended)
        #expect(DelegationPeerState.working.whileWaiting.contains("not unreachable"))
    }
}
