import Foundation

extension LinuxSessionHost: TeleportHost {
    // @port ACAppDelegate.var teleportSessions h=0 @0
    var teleportSessions: AgentSessionEngine? { SessionStores.shared?.engine }

    /// Its own workspaces only, never an attached machine.
    // partial: the daemon's running set (macOS: workspaceUp)
    // @port ACAppDelegate.teleportUp(_: Profile.ID) h=0 @0
    func teleportUp(_ id: Profile.ID) -> Bool? {
        guard !isAttachedMachine(id), ProfileStore().hasDirectory(id) else { return nil }
        return Self.running.withLockedValue { $0.contains(id) } && !workspaceStopping(id)
    }

    // @port-skip linux-only: Daemon.subscribedProviders over the proxy's stores
    func subscribedProviders(for profile: Profile) -> Set<ModelProvider> {
        Daemon.subscribedProviders(daemon?.mitm, for: profile)
    }

    // partial: from the roster's tab
    // @port ACAppDelegate.tabAgentStatus(profileID: Profile.ID, window: Int) h=0 @0
    func tabAgentStatus(profileID: Profile.ID, window: Int) -> AgentStatus? {
        tabsModel(for: profileID)?.tabs.first { $0.index == window }?.agentStatus
    }
}
