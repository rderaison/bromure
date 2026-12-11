import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

/// Finding (CWE-362): "Second Sidecar confirmation can submit a newly typed
/// draft". Confirming a type by the input box pressed Enter on whatever the
/// box held after a pause -- by then possibly the user's next draft. And a
/// /type answer the server had confirmed already was confirmed again.
@Suite("Confirming a typed message never sends someone else's draft")
struct SecondConfirmationTests {
    private static let rule = String(repeating: "─", count: 40)
    private static func box(_ s: String) -> String { "\(rule)\n❯ \(s)\n\(rule)\n  ? for shortcuts" }
    private static let empty = "\(rule)\n❯ \n\(rule)\n  ? for shortcuts"

    private final class Guest: @unchecked Sendable {
        var screens: [String]; var enters = 0; var probes = 0
        init(_ s: [String]) { screens = s }
        func exec(_ cmd: String) -> String? {
            if cmd.contains("capture-pane -p -e") {
                probes += 1
                return screens.count > 1 ? screens.removeFirst() : screens.first
            }
            if cmd.contains("send-keys") { enters += 1; return PaneTypeGuard.typedMarker }
            return ""
        }
    }

    private static let ours = "Please continue with this task from where you left off"

    @Test("the user's new draft in the box gets no Enter; the verdict stands")
    func userDraftLeftAlone() async {
        let g = Guest([Self.box("rm -rf build and then")])
        let out = await PaneTypeGuard.confirmTaken(target: .index(0), out: PaneTypeGuard.typedMarker,
                                                   text: Self.ours, exec: { g.exec($0) }, pause: 0)
        #expect(g.enters == 0)
        #expect(ChatQueueStore.Outcome.of(out) == .typed)
    }

    @Test("our own text still in the box gets its Enter")
    func ownTextPressed() async {
        let g = Guest([Self.box("Please continue with this task"), Self.empty])
        let out = await PaneTypeGuard.confirmTaken(target: .index(0), out: PaneTypeGuard.typedMarker,
                                                   text: Self.ours, exec: { g.exec($0) }, pause: 0)
        #expect(g.enters == 1)
        #expect(ChatQueueStore.Outcome.of(out) == .typed)
    }

    @Test("a long paste's stand-in is ours while the screen never moved")
    func pastePlaceholderPressed() async {
        let g = Guest([Self.box("[Pasted text #1 +40 lines]"), Self.empty])
        _ = await PaneTypeGuard.confirmTaken(target: .index(0), out: PaneTypeGuard.unconfirmedMarker,
                                             text: String(repeating: "line\n", count: 41), exec: { g.exec($0) }, pause: 0)
        #expect(g.enters == 1)
    }

    @Test("a /type answer already confirmed by the server is not checked again")
    func noSecondConfirmation() async {
        let g = Guest([Self.box("rm -rf build and then")])
        let r = await ACAppDelegate.confirmMachineType(.output(PaneTypeGuard.typedMarker), target: .index(0),
                                                       text: Self.ours, alreadyConfirmed: true, pause: 0) { g.exec($0) }
        #expect(g.probes == 0 && g.enters == 0)
        if case .output(let o) = r { #expect(o == PaneTypeGuard.typedMarker) } else { Issue.record("answer lost") }
    }

    @Test("typeWhenFree: after an unconfirmed round, a user's draft is held, not Entered")
    func typeWhenFreeHoldsUserDraft() async {
        // The type goes in but its Enter is unconfirmed; then the box shows
        // the user's own next question. Only the one typing send-keys runs.
        let g = Guest([Self.empty, Self.box("my own next question")])
        let typing = Guest([])
        let r = await CodingTaskEngine.typeWhenFreeResult(exec: { cmd in
            if cmd.contains("capture-pane -p -e") { return g.exec(cmd) ?? "" }
            if cmd.contains("send-keys") { typing.enters += 1; return PaneTypeGuard.unconfirmedMarker }
            return ""
        }, target: .index(0), text: Self.ours, patience: 2)
        #expect(typing.enters == 1)
        #expect(r == .draftInBox)
    }

    @Test("wiring: typeOnMachine passes its text and the server's flag; the server's route says it confirmed")
    func wiring() throws {
        let top = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let ac = try String(contentsOf: top.appendingPathComponent("Sources/AgentCoding/BromureAC.swift"), encoding: .utf8)
        #expect(ac.contains("target: target, text: text,\n                                             alreadyConfirmed: r.json[\"confirmed\"] as? Bool == true)"))
        let server = try String(contentsOf: top.appendingPathComponent("Sources/AgentCoding/AutomationServer.swift"), encoding: .utf8)
        #expect(server.contains("[\"typeRoute\": true, \"confirmed\": true]"))
        let tasks = try String(contentsOf: top.appendingPathComponent("Sources/AgentCoding/CodingTasks.swift"), encoding: .utf8)
        #expect(tasks.contains("confirmTaken(target: target, out: out, text: text, exec: exec)"))
        // The Linux server: its typeOnMachine takes the flag, its route sends it.
        let linux = try String(contentsOf: top.appendingPathComponent("linux/ACLinux/Sources/ACLinux/DaemonMachines.swift"), encoding: .utf8)
        #expect(linux.contains("alreadyConfirmed: r.json[\"confirmed\"] as? Bool == true)"))
        let route = try String(contentsOf: top.appendingPathComponent("linux/ACLinux/Sources/ACLinux/DaemonVMRoutes.swift"), encoding: .utf8)
        #expect(route.contains("[\"typeRoute\": true, \"confirmed\": true]"))
    }
}
