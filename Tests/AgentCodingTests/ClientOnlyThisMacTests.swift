import Foundation
import Testing
@testable import bromure_ac

/// Finding CWE-693: "Client-only transition leaves This Mac Sidecar
/// running". The wizard turns This Mac on when "Directly on this Mac" is
/// chosen; going Back and choosing "Only as a client" set client only and
/// nothing else -- the embedded Sidecar kept running while the app said
/// nothing runs here, and the flag started it again at every launch.
@Suite("Client only: This Mac never runs")
@MainActor
struct ClientOnlyThisMacTests {
    @Test("launching in client only clears a This Mac left on, and starts nothing")
    func launchClears() {
        let d = UserDefaults.standard
        let savedClient = d.object(forKey: ClientOnlyMode.key)
        let savedLocal = d.object(forKey: LocalMachineHost.enabledKey)
        defer {
            d.set(savedClient, forKey: ClientOnlyMode.key)
            d.set(savedLocal, forKey: LocalMachineHost.enabledKey)
        }
        ClientOnlyMode.isOn = true
        d.set(true, forKey: LocalMachineHost.enabledKey)
        LocalMachineHost.shared.startIfEnabled()
        #expect(!LocalMachineHost.shared.enabled)
        #expect(LocalMachineHost.shared.state == .off)
    }

    private func src(_ path: String) throws -> String {
        try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(path), encoding: .utf8)
    }

    @Test("choosing client only, or leaving its This Mac set-up unfinished, turns This Mac off")
    func entryPoints() throws {
        let app = try src("Sources/AgentCoding/BromureAC.swift")
        let enter = try #require(app.range(of: "@MainActor func enterClientOnlyMode() {"))
        #expect(app[enter.upperBound...].prefix(700).contains("LocalMachineHost.shared.endForClientOnly()"))
        #expect(app.contains("""
                    if ClientOnlyMode.isOn, onboarding != nil {
                        onboarding?.agentsModel?.stopPolling()
                        onboarding = nil
                        LocalMachineHost.shared.endForClientOnly()
                    }
        """))
        // Its set-up cancelled mid-install: the window closes (and goes
        // through that same path), never the unified home.
        #expect(app.contains("if ClientOnlyMode.isOn, onboarding != nil { return true }"))
        // Settings offers no This Mac switch in client only.
        #expect(try src("Sources/AgentCoding/ProfileViews.swift")
            .contains("if c == .thisMac && ClientOnlyMode.isOn { return false }"))
    }
}
