@testable import ACLinux

/// The shared tests (symlinked from Tests/AgentCodingTests) name macOS's app
/// delegate for the turn-end helpers; on a server they're the session host's.
typealias ACAppDelegate = LinuxSessionHost

/// macOS parses the guest's tabs.txt in UbuntuSandboxVM.parseRoster; a server
/// in GuestOutbox.parseRoster (AgentSessionStoreTests).
typealias UbuntuSandboxVM = GuestOutbox

/// macOS's app-delegate statics the shared tests name, at their Linux homes.
extension LinuxSessionHost {
    static func makeGuardrailsConfig(for profile: Profile) -> GuardrailsConfig { GuardrailsConfig.make(for: profile) }
    static func guardrailsRestrict(_ p: Profile) -> Bool { GuardrailsConfig.restricts(p) }
    nonisolated static func machineTypeResult(status: Int, json: [String: Any]) -> RemoteTypeResult {
        LinuxMachines.machineTypeResult(status: status, json: json)
    }
    nonisolated static func confirmMachineType(_ result: RemoteTypeResult, target: PaneTarget, text: String? = nil,
                                               alreadyConfirmed: Bool = false, pause: UInt64 = 700_000_000,
                                               exec: (String) async -> String?) async -> RemoteTypeResult {
        await LinuxMachines.confirmMachineType(result, target: target, text: text, alreadyConfirmed: alreadyConfirmed,
                                               pause: pause, exec: exec)
    }
}
