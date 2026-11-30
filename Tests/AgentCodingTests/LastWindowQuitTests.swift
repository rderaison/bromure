import Foundation
import Testing
@testable import bromure_ac

/// Finding: "Closing the last remote mirror quits while This Mac is serving
/// agents". The last-window quit looked at VMs, browser VMs and schedules
/// only: with agents running on This Mac (the app's embedded Sidecar) and
/// no VM, closing the last remote mirror quit, and the quit stopped the
/// Sidecar, cutting those sessions off.
@Suite("Last window closed: quits only with nothing running here")
struct LastWindowQuitTests {
    private func quits(clientOnly: Bool = false, vms: Bool = false, browser: Bool = false,
                       automations: Bool = false, thisMac: Bool = false) -> Bool {
        ACAppDelegate.lastWindowCloseQuits(clientOnly: clientOnly, vmsRunning: vms, browserVMsRunning: browser,
                                           automationsEnabled: automations, thisMacServing: thisMac)
    }

    @Test("This Mac serving keeps the app up, full or client-only")
    func thisMacKeepsItUp() {
        #expect(!quits(thisMac: true))
        #expect(!quits(clientOnly: true, thisMac: true))
    }

    @Test("nothing running: it quits; a VM, a browser VM or a schedule keeps it up")
    func otherWork() {
        #expect(quits())
        #expect(quits(clientOnly: true))
        #expect(!quits(vms: true))
        #expect(!quits(browser: true))
        #expect(!quits(automations: true))
        // Client-only runs none of those here.
        #expect(quits(clientOnly: true, vms: true))
    }

    @Test("only the app's own Sidecar counts: a standalone one carries on without it")
    @MainActor func servingStates() throws {
        let src = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/AgentCoding/LocalMachine.swift"), encoding: .utf8)
        #expect(src.contains("case .starting, .running: return true"))
        #expect(src.contains("case .off, .external, .unavailable: return false"))
        let app = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/AgentCoding/BromureAC.swift"), encoding: .utf8)
        #expect(app.contains("thisMacServing: LocalMachineHost.shared.servesFromThisApp)"))
    }
}
