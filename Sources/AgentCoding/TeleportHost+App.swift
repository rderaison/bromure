#if os(macOS)
import Foundation

extension ACAppDelegate: TeleportHost {
    var teleportSessions: AgentSessionEngine? { agentSessionEngine }
    func teleportUp(_ id: Profile.ID) -> Bool? { workspaceUp(id) }
    func tabAgentStatus(profileID: Profile.ID, window: Int) -> AgentStatus? { runningSessions[profileID]?.agentStatus[window] }

    func showTeleport(from id: UUID) {
        guard let s = sessionRecord(id) else { return }
        TeleportWindow.show(s, request: { [weak self] in await self?.teleportEngine.command(id, $0, remotely: false) },
                            open: { [weak self] in self?.ensureUnifiedWindow().selectSession($0) },
                            settings: { [weak self] pid, fix in
            guard let self, let p = self.profiles.first(where: { $0.id == pid }) else { return }
            self.openEditorWindow(editing: p, category: fix == .models ? .localModels : .credentials)
        })
    }
}
#endif
