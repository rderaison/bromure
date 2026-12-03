import Foundation
import Testing
@testable import bromure_ac

/// Board: "windows sidecar" -- a message typed from the Mac's chat view into
/// a Windows Sidecar session showed in Claude Code's input box but was never
/// submitted. The Mac typed it step by step over the machine's /exec: dozens
/// of tmux calls, each a process start under Git Bash, inside a 20 s exec --
/// cut after the paste and before the Enter. A Sidecar types it itself now
/// (POST /vms/<id>/type, its TypeRoute), as the fat client already had it.
@Suite("Typing into a Bromure Sidecar's session")
struct MachineTypeRouteTests {
    private static func src(_ p: String) throws -> String {
        let top = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: top.appendingPathComponent(p), encoding: .utf8)
    }

    @Test("the Sidecar's /type answer: its markers; an older Sidecar's reply means type it step by step")
    func answer() {
        typealias A = ACAppDelegate
        guard case .output(let ok) = A.machineTypeResult(status: 200, json: ["typeRoute": true, "output": "BROMURE_TYPE_OK"])
        else { Issue.record("the route's answer was not taken"); return }
        #expect(ok == "BROMURE_TYPE_OK")
        guard case .output(let held) = A.machineTypeResult(status: 200, json: ["typeRoute": true, "output": "BROMURE_TYPE_HELD"])
        else { Issue.record("a held answer was not taken"); return }
        #expect(held == "BROMURE_TYPE_HELD")
        // A bad request still came from the route: no marker, nothing typed.
        guard case .output(let bad) = A.machineTypeResult(status: 400, json: ["typeRoute": true, "error": "target and text required"])
        else { Issue.record("the route's refusal was retried step by step"); return }
        #expect(bad == nil)
        // Not the route (an older Sidecar, or the macOS one): step by step.
        if case .output = A.machineTypeResult(status: 404, json: ["error": "Not available on a native machine"]) {
            Issue.record("an older Sidecar's 404 was taken as typed")
        }
        if case .output = A.machineTypeResult(status: 501, json: ["typeRoute": true, "error": "not available"]) {
            Issue.record("a 501 was taken as typed")
        }
    }

    @Test("every chat path into a session tries the machine's own route first")
    func wiring() throws {
        let app = try Self.src("Sources/AgentCoding/BromureAC.swift")
        let helper = try #require(app.range(of: "func typeIntoPane(profileID: Profile.ID"))
        let body = app[helper.lowerBound...].prefix(600)
        let first = try #require(body.range(of: "typeOnMachine("))
        let fallback = try #require(body.range(of: "PaneTypeGuard.runType("))
        #expect(first.lowerBound < fallback.lowerBound)
        #expect(app.contains("return await self.typeIntoPane(profileID: id, target: target, text: text)"))
        let view = try Self.src("Sources/AgentCoding/BeautifiedSessionView.swift")
        #expect(view.contains("return await delegate.typeOnMachine(profileID: pane.profile.id, target: target, text: text)"))
        let queued = try #require(view.range(of: "func deliverQueued("))
        #expect(view[queued.lowerBound...].prefix(500).contains("await typeRemotely(t, text)"))
        #expect(try Self.src("Sources/AgentCoding/AgentSessionEngine.swift").contains("delegate.typeIntoPane(profileID: profileID"))
        #expect(try Self.src("Sources/AgentCoding/CodingTasks.swift").contains("delegate.typeIntoPane(profileID: profileID, target: .task(branch: branch)"))
        // The Sidecar's route answers as the client expects.
        let routes = try Self.src("sidecar/internal/control/routes.go")
        #expect(routes.contains("\"typeRoute\": true, \"output\": e.TypeRoute(target, text)"))
    }
}
