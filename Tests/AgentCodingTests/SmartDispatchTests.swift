import Foundation
import Testing
@testable import bromure_ac

struct SmartDispatchTests {
    @Test func eligibilityBeforeRanking() {
        func target(_ running: Bool, _ busy: Int, _ ram: Int, _ agent: Profile.Tool = .claude) -> DispatchTarget {
            .init(id: UUID(), name: "VM", tools: [agent], memory: ram, running: running,
                  busy: busy, open: busy, familiar: false)
        }
        let busy = target(true, 2, 8), cold = target(false, 0, 8), warm = target(true, 0, 8)
        let pool = [busy, cold, warm, target(true, 0, 1), target(true, 0, 16, .codex)]
        let all = pool + [target(true, 0, 32)]
        let result = DispatchTarget.rank(all, allowed: Set(pool.map(\.id)), tool: .claude, minimum: 4)
        #expect(result.map(\.id) == [warm.id, cold.id, busy.id])
        #expect(DispatchTarget.rank(all, allowed: [], tool: .claude, minimum: 1).isEmpty)
    }
}
