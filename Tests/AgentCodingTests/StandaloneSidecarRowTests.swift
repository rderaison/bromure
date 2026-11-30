import Foundation
import Testing
@testable import bromure_ac

/// Finding: "Standalone Sidecar is treated as disabled This Mac". The
/// host-id is shared with a standalone Bromure Sidecar; with This Mac off,
/// one that attached was still classified as This Mac -- its row got This
/// Mac's actions, Manage Agents asked to turn This Mac on instead of opening
/// its agents, and Turn Off left it attached. Now it's This Mac only while
/// the feature is on.
@Suite("This Mac: a standalone Sidecar is This Mac only while the feature is on")
struct StandaloneSidecarRowTests {
    let id = UUID()

    @Test("off: the standalone Sidecar sharing the host-id is just another machine")
    func offIsAnotherMachine() {
        #expect(!LocalMachineHost.isThisMac(id, machineID: id, enabled: false))
    }

    @Test("on: the host-id's machine is This Mac (embedded, or a standalone one serving it)")
    func onIsThisMac() {
        #expect(LocalMachineHost.isThisMac(id, machineID: id, enabled: true))
        #expect(!LocalMachineHost.isThisMac(UUID(), machineID: id, enabled: true))
        #expect(!LocalMachineHost.isThisMac(id, machineID: nil, enabled: true))
    }

    @Test("every This Mac decision goes through isThisMac (row, sort, name, Manage Agents)")
    func routed() throws {
        let src = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/AgentCoding/LocalMachine.swift"), encoding: .utf8)
        #expect(src.contains("func isThisMac(_ id: UUID) -> Bool { Self.isThisMac(id, machineID: machineID, enabled: enabled) }"))
        #expect(src.contains("if id.map(local.isThisMac) ?? true {"))
    }
}
