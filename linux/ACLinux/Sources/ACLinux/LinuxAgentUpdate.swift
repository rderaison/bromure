import Foundation

/// "Update Agents…" on a Linux server (macOS: the app
/// delegate's AgentUpdateHost conformance, AgentUpdateView.swift). A
/// client's window sends POST /agent-update and polls it; the server runs
/// the update itself, with the shared AgentUpdater.
// @port-skip linux-only: AgentUpdateHost over the daemon
extension LinuxSessionHost: AgentUpdateHost {
    // @port-skip linux-only: the engine the daemon made (SessionStores)
    var agentSessionEngine: AgentSessionEngine { SessionStores.shared!.engine! }

    /// The server's own lasting workspaces.
    // partial: Linux workspaces are VM records; also leaves out managed (sign-in), rescue, and cluster/registry/connector machines
    // @port ACAppDelegate.agentUpdateTargets() h=8a8cb86c7e0dcd9a @3afbbc982
    func agentUpdateTargets() -> [Profile] {
        let store = ProfileStore()
        return Self.agentUpdateTargets(profiles: store.loadAll(), records: Daemon.records(stateDir: stateDir),
                                       isEphemeral: { store.isEphemeral($0) },
                                       attached: Set(LinuxMachines.shared?.attached.keys.map { $0 } ?? []))
    }

    /// Which of `profiles` an update goes to: each with a workspace VM of
    /// its own here (no sign-in VM, no cluster, registry or connector
    /// machine, no rescue VM), neither an automation's ephemeral clone nor
    /// an attached Mac.
    // @port-skip linux-only: agentUpdateTargets' choice, testable
    nonisolated static func agentUpdateTargets(profiles: [Profile], records: [VMRecord],
                                               isEphemeral: (Profile) -> Bool, attached: Set<UUID>) -> [Profile] {
        let workspaces = Set(records.filter { !$0.managed && $0.rescueFor == nil }.compactMap { UUID(uuidString: $0.id) })
        return profiles.filter { workspaces.contains($0.id) && !isEphemeral($0) && !attached.contains($0.id) }
    }

    /// The native machines attached to this server.
    // @port-skip linux-only: LinuxMachines holds them
    func agentUpdateMachines() -> [AttachedMachine] {
        (LinuxMachines.shared?.attached.values.map { $0 } ?? []).sorted { $0.name < $1.name }
    }

    // @port ACAppDelegate.agentUpdateIsUp(_: Profile.ID) h=bc81b85ede7cac65 @3afbbc982
    func agentUpdateIsUp(_ id: Profile.ID) -> Bool { LinuxSessionHost.running.withLockedValue { $0.contains(id) } }

    /// The agents ready there, as the server reports them to clients
    /// (Daemon.workspaceRows).
    // @port ACAppDelegate.agentUpdateReadyTools(_: Profile) h=0988d0e7df77b6a8 @3afbbc982
    func agentUpdateReadyTools(_ p: Profile) -> [Profile.Tool] {
        p.readyToolSpecs(ModelSettingsStore.shared.effective(for: p),
                         subscribed: Daemon.subscribedProviders(daemon?.mitm, for: p)).map(\.tool)
    }

    /// A workspace started for the update, put back: suspended, or shut down.
    // partial: the daemon's DELETE /vms/<id> (deleteVM), awaited
    // @port ACAppDelegate.agentUpdateStop(_: Profile.ID, suspend: Bool) h=12d6da865dae17df @3afbbc982
    func agentUpdateStop(_ id: Profile.ID, suspend: Bool) async {
        guard let daemon else { return }
        await daemon.stopForAgentUpdate(id, suspend: suspend)
    }
}

extension Daemon {
    /// Every VM record, read from the registry's file (for the main actor).
    // @port-skip linux-only: the registry, read only
    nonisolated static func records(stateDir: String) -> [VMRecord] {
        guard let data = FileManager.default.contents(atPath: stateDir + "/vms.json") else { return [] }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .secondsSince1970
        return (try? dec.decode([VMRecord].self, from: data)) ?? []
    }

    // @port-skip linux-only: AgentUpdateHost.agentUpdateStop over deleteVM
    func stopForAgentUpdate(_ id: UUID, suspend: Bool) async {
        guard let rec = registry.find(id.uuidString.lowercased()) else { return }
        _ = await deleteVM(rec, action: suspend ? "suspend" : "shutdown")
    }

    /// POST /agent-update {action: plan | start | stop | status,
    /// workspaces?: [id], tools?: [agent]}:
    /// the server's update, run here, followed from a client's window.
    // @port ACAppDelegate.wireAutomationCallbacks(into: ACAutomationServer) / server.onAgentUpdate h=da1e896bce23578a @e2cc544e8
    // partial: the control socket's trust, as /sysops/workspace (macOS's isTrustedLocal: a server's control clients are its owner's)
    // @port ACAutomationServer.route(fd: Int32, method: String, path: String, bodyJSON: [String:Any], acceptGzip: Bool, stateDelta: Bool, syncMode: String?, testLoginUser: String?) / case ("POST", "/agent-update"): h=afe22a1d93fdc2bc @e2cc544e8
    @MainActor static func agentUpdateRequest(_ body: JSONValue) async -> ControlResponse {
        guard let updater = LinuxSessionHost.shared?.agentUpdater else {
            return .error(503, "Agent updates are unavailable.")
        }
        let (status, out) = await updater.handle(body.foundationObject as? [String: Any] ?? [:])
        return ControlResponse(status, JSONValue(foundation: out) ?? .object([:]))
    }
}
