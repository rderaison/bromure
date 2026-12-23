import Foundation

extension LinuxSessionHost: TeleportHost {
    // @port ACAppDelegate.var teleportSessions h=295cc9a5efdc6330 @2057f574e
    var teleportSessions: AgentSessionEngine? { SessionStores.shared?.engine }

    /// Its own workspaces only, never an attached machine.
    // partial: the daemon's running set (macOS: workspaceUp)
    // @port ACAppDelegate.teleportUp(_: Profile.ID) h=3922d92dcc60c0d2 @2057f574e
    func teleportUp(_ id: Profile.ID) -> Bool? {
        guard !isAttachedMachine(id), ProfileStore().hasDirectory(id) else { return nil }
        return Self.running.withLockedValue { $0.contains(id) } && !workspaceStopping(id)
    }

    // @port ACAppDelegate.teleportMachine(_: Profile.ID)
    func teleportMachine(_ id: Profile.ID) -> TeleportMachine? {
        LinuxMachines.shared?.attached[id].map { .init(name: $0.name, connected: $0.connected) }
    }

    // @port-skip linux-only: Daemon.subscribedProviders over the proxy's stores
    func subscribedProviders(for profile: Profile) -> Set<ModelProvider> {
        Daemon.subscribedProviders(daemon?.mitm, for: profile)
    }

    // partial: from the roster's tab
    // @port ACAppDelegate.tabAgentStatus(profileID: Profile.ID, window: Int) h=1ddba26895bbf0a9 @2057f574e
    func tabAgentStatus(profileID: Profile.ID, window: Int) -> AgentStatus? {
        if let m = LinuxMachines.shared?.attached[profileID] { return m.hostTabStatus(window: window) }
        return tabsModel(for: profileID)?.tabs.first { $0.index == window }?.agentStatus
    }
}
