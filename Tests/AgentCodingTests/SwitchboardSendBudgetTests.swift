import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

/// Finding CWE-400: "Long session sends can outlast the control client's
/// response timeout". POST /agent-sessions/{id}/send waited for the whole
/// send: a long message's inbox write (up to 20 s over a slow link) and then
/// the typing's settle -- past the clients' 12 s receive timeout. The client
/// reported a failure while the send went on, and a retry delivered it
/// twice. Now the reply comes within `endpointSendBudget`: the outcome, or
/// "pending" with an id that `send-status` answers for.
@Suite("Switchboard: the send endpoint answers within its clients' timeout")
@MainActor
struct SwitchboardSendBudgetTests {
    @Test("the endpoint's budget, inbox write and typing settle together, is inside the client's 12 s")
    func budget() {
        #expect(SwitchboardEngine.endpointSendBudget < 12)
        #expect(SwitchboardEngine.endpointSendSettle < SwitchboardEngine.endpointSendBudget)
    }

    @Test("work past the budget: nil at the budget, and its result goes to `late`, once")
    func slowWorkGoesLate() async {
        final class Got: @unchecked Sendable { var late: [Int] = [] }
        let got = Got()
        let started = Date()
        let r = await SwitchboardEngine.bounded(within: 0.05, work: { () -> Int in
            try? await Task.sleep(nanoseconds: 300_000_000)   // the 20 s inbox write, in small
            return 7
        }, late: { got.late.append($0) })
        #expect(r == nil)
        #expect(Date().timeIntervalSince(started) < 0.25, "the reply waited for the work")
        try? await Task.sleep(nanoseconds: 500_000_000)
        #expect(got.late == [7])
    }

    @Test("work within the budget: its result, and `late` never called")
    func quickWorkAnswers() async {
        final class Got: @unchecked Sendable { var late: [Int] = [] }
        let got = Got()
        let r = await SwitchboardEngine.bounded(within: 2, work: { () -> Int in 3 }, late: { got.late.append($0) })
        #expect(r == 3)
        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(got.late.isEmpty)
    }

    @Test("work that ends right at the budget is answered or handed to `late`, never lost",
          arguments: [0.0, 0.01, 0.02, 0.03])
    func edge(_ budget: Double) async {
        final class Got: @unchecked Sendable { var late: [Int] = [] }
        for _ in 0..<20 {
            let got = Got()
            let r = await SwitchboardEngine.bounded(within: budget, work: { () -> Int in
                try? await Task.sleep(nanoseconds: 20_000_000)
                return 5
            }, late: { got.late.append($0) })
            try? await Task.sleep(nanoseconds: 60_000_000)
            #expect((r == 5) != (got.late == [5]), "answered \(String(describing: r)), late \(got.late)")
        }
    }

    @Test("the replies: an outcome, pending with its id, or why not")
    func replies() {
        let op = UUID()
        #expect(SwitchboardEngine.endpointReply(.done(.typed), op: op)["delivery"] as? String == "typed")
        let pending = SwitchboardEngine.endpointReply(.pending, op: op)
        // Not "ok": a pending send can still fail (see SessionSendFollowTests).
        #expect(pending["ok"] as? Bool == false)
        #expect(pending["delivery"] as? String == "pending")
        #expect(pending["op"] as? String == op.uuidString)
        #expect(SwitchboardEngine.endpointReply(.failed("tab gone"), op: op)["error"] as? String == "tab gone")
    }

    private func src(_ path: String) throws -> String {
        try String(contentsOf: URL(fileURLWithPath: #filePath).resolvingSymlinksInPath().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(path), encoding: .utf8)
    }

    @Test("the endpoint uses the budget, and `send-status` answers for a pending send")
    func wired() throws {
        let app = try src("Sources/AgentCoding/BromureAC.swift")
        #expect(app.contains("await self.switchboardEngine.send(s, text, within: SwitchboardEngine.endpointSendBudget)"))
        #expect(app.contains("case (_?, \"send-status\"):"))
        #expect(app.contains("let status = self.switchboardEngine.sendStatus(op)"))
    }
}
