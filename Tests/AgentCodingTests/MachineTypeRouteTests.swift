import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

/// Board: "windows sidecar" -- a message typed from the Mac's chat view into
/// a Windows Sidecar session showed in Claude Code's input box but was never
/// submitted. The Mac typed it step by step over the machine's /exec: dozens
/// of tmux calls, each a process start under Git Bash, inside a 20 s exec --
/// cut after the paste and before the Enter. A Sidecar types it itself now
/// (POST /vms/<id>/type, its TypeRoute), as the fat client already had it.
@Suite("Typing into a Bromure Sidecar's session")
struct MachineTypeRouteTests {
    private static func src(_ p: String) throws -> String {
        let top = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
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
        // The Linux server: one helper, the machine's route first there too,
        // for its host and its /type route.
        let linux = try Self.src("linux/ACLinux/Sources/ACLinux/DaemonMachines.swift")
        let linuxHelper = try #require(linux.range(of: "static func typeIntoPane(profileID: UUID"))
        let linuxBody = linux[linuxHelper.lowerBound...].prefix(900)
        let linuxFirst = try #require(linuxBody.range(of: "typeOnMachine("))
        let linuxFallback = try #require(linuxBody.range(of: "PaneTypeGuard.runType("))
        #expect(linuxFirst.lowerBound < linuxFallback.lowerBound)
        for caller in ["LinuxTaskHost", "DaemonVMRoutes"] {
            #expect(try Self.src("linux/ACLinux/Sources/ACLinux/\(caller).swift")
                .contains("await LinuxMachines.typeIntoPane(profileID: "), "\(caller)")
        }
        let view = try Self.src("Sources/AgentCoding/BeautifiedSessionView.swift")
        #expect(view.contains("return await delegate.typeOnMachine(profileID: pane.profile.id, target: target, text: text)"))
        // Both chat paths (send, held messages) type through `typeTraced`,
        // which tries the machine's route first.
        let queued = try #require(view.range(of: "func deliverQueued("))
        #expect(view[queued.lowerBound...].prefix(500).contains("await typeTraced(t, text, trace: trace)"))
        let traced = try #require(view.range(of: "func typeTraced("))
        let tracedBody = view[traced.lowerBound...].prefix(700)
        let route = try #require(tracedBody.range(of: "await typeRemotely(target, text)"))
        let steps = try #require(tracedBody.range(of: "PaneTypeGuard.runType("))
        #expect(route.lowerBound < steps.lowerBound)
        #expect(try Self.src("Sources/AgentCoding/AgentSessionEngine.swift").contains("delegate.typeIntoPane(profileID: profileID"))
        #expect(try Self.src("Sources/AgentCoding/CodingTasks.swift").contains("delegate.typeIntoPane(profileID: profileID, target: .task(branch: branch)"))
        // The Sidecar's route answers as the client expects.
        let routes = try Self.src("sidecar/internal/control/routes.go")
        #expect(routes.contains("out, confirmed := e.TypeRouteConfirmed(target, text)"))
        #expect(routes.contains("\"typeRoute\": true, \"output\": out, \"confirmed\": confirmed"))
    }
}

/// Finding: "Sidecar typing can mark an unsent chat message as delivered".
/// The Sidecar's /type answered OK once its screen moved at all after the
/// Enter, and the Mac took that as sent; the message could still sit in the
/// agent's input box. The box decides now, as on the step-by-step path.
@Suite("A Sidecar's typed message is confirmed by the input box")
struct MachineTypeConfirmTests {
    // An input box still holding the paste (omp's chip), and one emptied.
    private let stuck = """
     π > ⬢ model > 📁 ~/x > ⑂ main ▶──────────15%─────────────────╎──────┃─────────128K─
    ╰─ 📄 #1
    """
    private let empty = """
     π > ⬢ model > 📁 ~/x > ⑂ main ▶──────────22%─────────────────╎──────┃─────────128K─
    ╰─
    """

    private final class Probe {
        var screens: [String]; var enters = 0
        init(_ s: [String]) { screens = s }
        func exec(_ cmd: String) -> String? {
            if cmd.contains("capture-pane -p -e") { return screens.count > 1 ? screens.removeFirst() : screens.first }
            if cmd.contains("send-keys") { enters += 1; return PaneTypeGuard.typedMarker }
            return ""
        }
    }

    private func outcome(_ r: RemoteTypeResult) -> ChatQueueStore.Outcome? {
        if case .output(let o) = r { return ChatQueueStore.Outcome.of(o) }
        return nil
    }

    @Test("the Sidecar's OK with the message still in the box: Enter again, then unconfirmed, never sent")
    func stillInTheBox() async {
        #expect(PaneTypeGuard.boxHolds(stuck) && !PaneTypeGuard.boxHolds(empty))
        let p = Probe([stuck])
        let r = await ACAppDelegate.confirmMachineType(.output(PaneTypeGuard.typedMarker), target: .index(3), pause: 0) { p.exec($0) }
        #expect(outcome(r) == .unconfirmed)
        #expect(p.enters == 2)
    }

    @Test("an emptied box confirms it; a second Enter that empties it does too")
    func taken() async {
        let p = Probe([empty])
        #expect(outcome(await ACAppDelegate.confirmMachineType(.output(PaneTypeGuard.typedMarker), target: .index(3), pause: 0) { p.exec($0) }) == .typed)
        #expect(p.enters == 0)
        let q = Probe([stuck, empty])
        #expect(outcome(await ACAppDelegate.confirmMachineType(.output(PaneTypeGuard.typedMarker), target: .index(3), pause: 0) { q.exec($0) }) == .typed)
        #expect(q.enters == 1)
    }

    @Test("a refusal, a hold, an older Sidecar, and a shell target pass through unprobed")
    func passThrough() async {
        let p = Probe([stuck])
        let held = await ACAppDelegate.confirmMachineType(.output(PaneTypeGuard.heldMarker), target: .index(3), pause: 0) { p.exec($0) }
        #expect(outcome(held) == .held)
        if case .output = await ACAppDelegate.confirmMachineType(.unsupported, target: .index(3), pause: 0, exec: { p.exec($0) }) {
            Issue.record("an older Sidecar's answer was taken as typed")
        }
        var shell = PaneTarget.index(3)
        shell.foreground = .shell
        let cmd = await ACAppDelegate.confirmMachineType(.output(PaneTypeGuard.typedMarker), target: shell, pause: 0) { p.exec($0) }
        #expect(outcome(cmd) == .typed)
        #expect(p.enters == 0)
    }
}

/// Finding (CWE-863): "Machine typing can submit chat text to a foreground
/// shell". A Sidecar typed a session's message (and its Enter) when an agent
/// was anywhere in the window -- a suspended or backgrounded one left the
/// shell reading, which runs what it gets. Only an agent in the window's
/// foreground takes a message now, checked before the paste and the Enter.
@Suite("Sidecar typing reaches only an agent in front")
struct SidecarForegroundTypingTests {
    private static func src(_ p: String) throws -> String {
        let top = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: top.appendingPathComponent(p), encoding: .utf8)
    }

    @Test("the Windows Sidecar's guard has no any-process fallback, and send/resume typing checks it twice")
    func goSidecar() throws {
        let route = try Self.src("sidecar/internal/sessions/typeroute.go")
        let fn = try #require(route.range(of: "func ForegroundAgent("))
        let body = route[fn.lowerBound...].prefix(400)
        #expect(body.contains("p.Window == idx && p.Foreground"))
        #expect(!route.contains("any agent in the\n\t// window's tree counts"))
        let typing = try Self.src("sidecar/internal/sessions/typing.go")
        let type = try #require(typing.range(of: "func (e *Engine) Type("))
        #expect(typing[type.lowerBound...].prefix(300).contains("e.foregroundAgent(idx) == \"\""))
        #expect(typing.contains("if agentOnly && e.foregroundAgent(idx) == \"\" {"))
    }

    @Test("the macOS Sidecar's send/resume typing checks the tty's foreground group before the paste and the Enter")
    func macSidecar() throws {
        let tmux = try Self.src("Sources/AgentHost/Tmux.swift")
        let type = try #require(tmux.range(of: "static func type("))
        let body = String(tmux[type.lowerBound...].prefix(3000))
        let checks = body.components(separatedBy: "guard agentInFront() else").count - 1
        #expect(checks == 2)
        let paste = try #require(body.range(of: "\"paste-buffer\""))
        let first = try #require(body.range(of: "guard agentInFront() else"))
        let enter = try #require(body.range(of: "\"Enter\"]"))
        #expect(first.lowerBound < paste.lowerBound)
        #expect(body.range(of: "guard agentInFront() else", range: paste.upperBound..<enter.lowerBound) != nil)
        let sessions = try Self.src("Sources/AgentHost/Sessions.swift")
        #expect(sessions.components(separatedBy: "{ Self.agentInForeground(live) }").count - 1 == 2)
        let group = try Self.src("Sources/AgentHost/ForegroundGroup.swift")
        #expect(group.contains("tpgid == pgid"))
    }
}

/// The other typing paths -- delegation and Switchboard messages, steering,
/// delegation notices, the Files pane's review, the fat client's task send
/// and the iOS composer -- typed step by step over /exec too, so on a
/// Windows Sidecar they hit the same cut. They try the machine's (or the
/// server's) own /type first now.
@Suite("Every typing path tries the machine's own /type first")
struct MachineTypeEverywhereTests {
    private static func src(_ p: String) throws -> String {
        let top = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: top.appendingPathComponent(p), encoding: .utf8)
    }

    private final class Calls: @unchecked Sendable {
        var execs: [String] = []
        var types = 0
    }

    @Test("typeWhenFree takes the machine's answer and doesn't paste over exec")
    func typeWhenFreeUsesRoute() async {
        let c = Calls()
        let r = await CodingTaskEngine.typeWhenFreeResult(exec: { cmd in c.execs.append(cmd); return "" },
                                                          type: { t, _ in
            c.types += 1
            #expect(t.foreground == .agent)
            return .output(PaneTypeGuard.typedMarker)
        }, target: .index(2), text: "hello", patience: 0)
        #expect(r == .typed)
        #expect(c.types == 1)
        #expect(!c.execs.contains { $0.contains("paste-buffer") })
    }

    @Test("a machine without the route: typed step by step, as before")
    func typeWhenFreeFallsBack() async {
        let c = Calls()
        _ = await CodingTaskEngine.typeWhenFreeResult(exec: { cmd in c.execs.append(cmd); return "" },
                                                      type: { _, _ in c.types += 1; return .unsupported },
                                                      target: .index(2), text: "hello", patience: 0)
        #expect(c.types == 1)
        #expect(c.execs.contains { $0.contains("paste-buffer") || $0.contains("load-buffer") || $0.contains("send-keys") })
    }

    @Test("a held answer from the route is held, not retyped step by step")
    func typeWhenFreeHeld() async {
        let c = Calls()
        let r = await CodingTaskEngine.typeWhenFreeResult(exec: { cmd in c.execs.append(cmd); return "" },
                                                          type: { _, _ in c.types += 1; return .output(PaneTypeGuard.heldMarker) },
                                                          target: .index(2), text: "hello", patience: 0)
        #expect(r == .menuOpen)
        #expect(!c.execs.contains { $0.contains("paste-buffer") })
    }

    @Test("callers hand the route in")
    func wiring() throws {
        let tasks = try Self.src("Sources/AgentCoding/CodingTasks.swift")
        #expect(tasks.contains("type: { t, line in await delegate.typeOnMachine(profileID: profileID, target: t, text: line) }"))
        #expect(try Self.src("Sources/AgentCoding/Switchboard.swift").contains("await delegate?.typeOnMachine(profileID: s.profileID, target: t, text: text)"))
        #expect(try Self.src("Sources/AgentCoding/DelegationEngine.swift").contains("await delegate.typeOnMachine(profileID: s.profileID, target: agentTarget, text: line)"))
        #expect(try Self.src("Sources/AgentCoding/FileExplorer.swift").contains("case .output(let o) = await typeProvider(profileID, target, msg)"))
        #expect(try Self.src("Sources/AgentCoding/UnifiedSessionWindow.swift").contains("acDelegate?.typeOnMachine(profileID: id, target: target, text: text)"))
        let fat = try Self.src("Sources/AgentCoding/FatClientController.swift")
        #expect(fat.contains("self?.controller.typeIntoPane(id, target: target, text: text)"))
        #expect(fat.contains("await self.controller.typeIntoPane(profileID, target: target, text: text)"))
        #expect(try Self.src("ios/BromureRemote/Sources/BromureRemote/WorkspaceScreen.swift")
            .contains("await controller.typeIntoPane(profileID, target: target, text: text)"))
        #expect(try Self.src("ios/BromureRemote/Sources/BromureRemote/WorkspaceScreen.swift")
            .components(separatedBy: "await controller?.typeIntoPane(id, target: target, text: text)").count - 1 == 2)
    }
}
