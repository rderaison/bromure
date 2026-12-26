#if os(macOS)
import Foundation

extension ACAppDelegate: TeleportHost {
    var teleportSessions: AgentSessionEngine? { agentSessionEngine }
    func teleportUp(_ id: Profile.ID) -> Bool? { workspaceUp(id) }
    func tabAgentStatus(profileID: Profile.ID, window: Int) -> AgentStatus? {
        if let m = attachedMachines[profileID] { return m.hostTabStatus(window: window) }
        return runningSessions[profileID]?.agentStatus[window]
    }
    func teleportMachine(_ id: Profile.ID) -> TeleportMachine? {
        attachedMachines[id].map { .init(name: $0.name, connected: $0.connected) }
    }

    /// Whether `s`, one of this Mac's or of a machine attached to it, can go.
    func canTeleport(_ s: AgentSession) -> Bool {
        !s.isArchived && !s.isSwitchboard && (workspaceUp(s.profileID) != nil || attachedMachines[s.profileID] != nil)
    }

    /// This Mac, and the servers whose windows are open here, but `besides`
    /// (nil: this Mac).
    func teleportServers(besides: UUID?) -> [TeleportServer] {
        var out = connectedRemoteHostWindows().filter { $0.controller.host.id != besides && $0.controller.hostTeleportsAcross
            && !$0.controller.cloudAtRest }
            .map(\.teleportServer)
        if besides != nil {
            out.append(TeleportServer(id: Self.thisMac, name: NSLocalizedString("This Mac", comment: "the local Mac as a machine"),
                                      request: { [weak self] run, body in await self?.teleportEngine.command(run, body, remotely: false) },
                                      open: { [weak self] in self?.ensureUnifiedWindow().selectSession($0) },
                                      settings: { [weak self] in self?.openTeleportSettings($0, $1) }))
        }
        return out
    }

    private static let thisMac = UUID()

    private func openTeleportSettings(_ id: UUID, _ fix: TeleportFix) {
        guard let p = profiles.first(where: { $0.id == id }) else { return }
        openEditorWindow(editing: p, category: fix == .models ? .localModels : .credentials)
    }

    func showTeleport(from id: UUID) {
        guard let s = sessionRecord(id) else { return }
        TeleportWindow.show(s, others: { [weak self] in self?.teleportServers(besides: nil) ?? [] }, request: { [weak self] in await self?.teleportEngine.command(id, $0, remotely: false) },
                            open: { [weak self] in self?.ensureUnifiedWindow().selectSession($0) },
                            settings: { [weak self] in self?.openTeleportSettings($0, $1) })
    }
}
#endif
