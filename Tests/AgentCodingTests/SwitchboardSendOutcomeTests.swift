import Foundation
import Testing
@testable import bromure_ac

/// Finding: "Failed session handoffs are recorded as sent" (the Switchboard
/// half: the finding → session half is a board task on main already). The
/// Switchboard's send typed in an unobserved Task: a refused or timed-out
/// typing was still "Sent to …", and the control endpoint answered ok.
/// Now the typing is waited on: typed, queued for a busy prompt, or a
/// refusal that's an error.
@Suite("Switchboard: a send says whether it got there")
struct SwitchboardSendOutcomeTests {
    @Test("a result that comes in time is returned; one that doesn't is nil, and the task runs on")
    func resultWithin() async {
        let quick = Task { () -> Int in 7 }
        #expect(await SwitchboardEngine.result(of: quick, within: 5) == 7)

        let slow = Task { () -> Int in
            try? await Task.sleep(nanoseconds: 400_000_000)
            return 9
        }
        let started = Date()
        #expect(await SwitchboardEngine.result(of: slow, within: 0.05) == nil)
        #expect(Date().timeIntervalSince(started) < 0.35, "the wait didn't stop at its bound")
        // Not cancelled by the wait: it still finishes with its value.
        #expect(await slow.value == 9)
    }

    @Test("every refusal and give-up says nothing was typed, in words")
    func texts() {
        for r in [PaneRefusal.gone, .identity, .shell, .agent] {
            #expect(SwitchboardEngine.refusalText(r, "@x").contains("nothing was typed"))
        }
        #expect(SwitchboardEngine.typeFailureText(.menuOpen).contains("menu"))
        #expect(SwitchboardEngine.typeFailureText(.draftInBox).contains("input box"))
    }

    private func src(_ path: String) throws -> String {
        try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(path), encoding: .utf8)
    }

    @Test("no send is fired and forgotten: the tool and the control endpoint report the outcome")
    func wired() throws {
        let sb = try src("Sources/AgentCoding/Switchboard.swift")
        #expect(!sb.contains("Task { _ = await CodingTaskEngine.typeWhenFreeResult"))
        #expect(sb.contains("switch await Self.result(of: typing, within: settle) {"))
        // The endpoint answers well inside its clients' 12 s receive timeout.
        #expect(SwitchboardEngine.endpointSendSettle < 12)
        let app = try src("Sources/AgentCoding/BromureAC.swift")
        #expect(!app.contains("Task { try? await engine.send(s, text) }"))
        #expect(app.contains("let (op, status) = await self.switchboardEngine.send(s, text, within: SwitchboardEngine.endpointSendBudget)"))
        let mcp = try src("Sources/AgentCoding/SwitchboardMCPServer.swift")
        #expect(mcp.contains("switch try await engine.send(s, text) {"))
        #expect(mcp.contains("case .queued:"))
    }
}
