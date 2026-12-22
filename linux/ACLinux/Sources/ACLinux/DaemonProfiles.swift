import Foundation
import SandboxEngine

/// Workspaces as Profiles. macOS: a workspace is a Profile that owns its VM.
/// Here the daemon's VM records are the workspaces, and each has the Profile
/// with its id in ProfileStore (`<state>/profiles/<ID>/`): the shared
/// session, task and policy code reads that Profile. A VM made before
/// profiles gets one from the preferences template, named like the VM.
extension Daemon {
    // @port-skip linux-only: the daemon's ProfileStore (ProfileStore.defaultRootDir is the state dir's)
    var profileStore: ProfileStore { ProfileStore() }

    /// The Profile of the workspace VM `rec`, made and saved if it has none.
    // @port-skip linux-only: Linux workspaces are VM records with a Profile each
    func profile(for rec: VMRecord) -> Profile? {
        guard let uuid = UUID(uuidString: rec.id) else { return nil }
        if let p = existingProfile(for: rec) { return p }
        if rec.registration == true || rec.kube != nil { return nil }
        let store = profileStore
        var p = store.newProfileFromTemplate(name: rec.name)
        p.id = uuid
        p.createdAt = rec.createdAt
        return try? ProfileWrites.write { try store.save(p) }
    }

    /// The Profile `rec` has, never one made for it: a sign-in VM's (the
    /// daemon's alone, never saved), a workspace's from the store; a
    /// cluster's machine has none.
    // @port-skip linux-only: Linux workspaces are VM records with a Profile each
    func existingProfile(for rec: VMRecord) -> Profile? {
        guard let uuid = UUID(uuidString: rec.id) else { return nil }
        if rec.registration == true { return registrationProfiles[rec.id] }
        if rec.kube != nil { return nil }
        return profileStore.loadAll().first(where: { $0.id == uuid })
    }

    /// The Profile and VM record for `key`: a profile id (any case), its
    /// short id, or its name.
    // @port-skip linux-only: a Linux workspace is a Profile and its VM record
    func workspace(_ key: String) -> (Profile, VMRecord)? {
        guard let rec = registry.find(key) ?? registry.records.first(where: {
            $0.id.caseInsensitiveCompare(key) == .orderedSame || $0.name.lowercased() == key.lowercased()
        }), !rec.managed, let p = profile(for: rec) else { return nil }
        return (p, rec)
    }

    /// GET /profiles: every workspace, as macOS lists them (ACAutomationProfileInfo).
    // @port ACAppDelegate.wireAutomationCallbacks(into: ACAutomationServer) / server.onListProfiles h=328eda9e2a033d62 @7dd92fdf
    // @port ACAutomationServer.route(fd: Int32, method: String, path: String, bodyJSON: [String:Any], acceptGzip: Bool, stateDelta: Bool, testLoginUser: String?) / case ("GET", "/profiles"): h=5741f93279fa34e4 @f127f8ab
    func listProfiles() -> ControlResponse {
        let rows: [JSONValue] = registry.records.compactMap { rec in
            guard !rec.managed, let p = profile(for: rec) else { return nil }
            let state: String
            switch rec.state {
            case .running: state = "running"
            case .starting: state = "booting"
            case .suspended: state = "suspended"
            case .stopped: state = "off"
            }
            return .object([
                "id": .string(p.id.uuidString), "shortId": .string(rec.shortId), "name": .string(p.name),
                "color": .string(p.color.rawValue), "tool": .string(p.tool.rawValue),
                "authMode": .string(p.authMode.rawValue),
                "mcpServerCount": .number(Double(p.mcpServers.count)), "state": .string(state),
            ])
        }
        return ControlResponse(200, ["profiles": .array(rows)])
    }

    /// `POST /profiles`: a workspace from the template, overlaid with the
    /// document (the shared save: ProfileEditHost.automationUpsertProfile),
    /// and its VM registered (stopped) with the same id. 201 with its id.
    // @port ACAutomationServer.route(fd: Int32, method: String, path: String, bodyJSON: [String:Any], acceptGzip: Bool, stateDelta: Bool, testLoginUser: String?) / case ("POST", "/profiles"): h=ea29b136cb0d8add @f127f8ab
    // partial: also creates the VM record
    // @port ACAppDelegate.wireAutomationCallbacks(into: ACAutomationServer) / server.onCreateProfile h=293032f4590b42eb @d3ebbda2
    func createProfile(_ body: JSONValue) async -> ControlResponse {
        guard case .object = body, let doc = body.foundationObject as? [String: Any] else {
            return .error(400, "Expected a JSON object")
        }
        let name = (doc["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !name.isEmpty else { return .error(400, "A workspace name is required.") }
        if registry.records.contains(where: { $0.name == name }) {
            return .error(409, "A workspace is already named '\(name)'")
        }
        let r: [String: Any] = await MainActor.run {
            ProfileWrites.locked { LinuxSessionHost.shared?.automationUpsertProfile(idOrName: nil, doc: doc) ?? ["ok": false, "error": "no host"] }
        }
        guard r["ok"] as? Bool == true, let id = r["id"] as? String else {
            return ControlResponse(400, JSONValue(foundation: r) ?? .object([:]))
        }
        let vm = await createVM(.object(["name": .string(name)]), id: id, boot: false)
        guard vm.status == 201 else {
            if let p = Daemon.workspace(id) { try? FileManager.default.removeItem(at: profileStore.profileDirectory(for: p)) }
            return vm
        }
        Self.refreshSquelchSettings()
        var out = r
        out["name"] = name
        out["shortId"] = String(id.lowercased().prefix(8))
        let notes = Self.shareNotices(r)
        if !notes.isEmpty { out["notices"] = notes }
        return ControlResponse(201, JSONValue(foundation: out) ?? .object([:]))
    }

    /// A new user's first workspace (macOS: made silently at the end of
    /// onboarding), once per state directory, only for a new one
    /// (`freshState`: no registry or workspaces before this start):
    /// its agent is the first the Models settings can start (Claude Code,
    /// Codex, Grok, Kimi, omp); with nothing configured, Claude Code, whose
    /// in-session sign-in covers the first start. Tried again at the next
    /// start if it couldn't be made.
    // partial: at the daemon's first start (onboarding is the client's)
    // @port ACAppDelegate.ensureFirstWorkspace(created: UUID?) h=3c3a528d27316f52 @d7bd69f51
    func ensureFirstWorkspace(freshState: Bool) async {
        let marker = config.stateDir + "/first-workspace"
        guard !FileManager.default.fileExists(atPath: marker) else { return }
        guard freshState, profileStore.loadAll().isEmpty, !records.contains(where: { !$0.managed }) else {
            try? Data().write(to: URL(fileURLWithPath: marker))
            return
        }
        let store = profileStore
        let draft = store.newProfileFromTemplate(name: Self.nextDefaultProfileName(existing: []))
        let subscribed = subscribedProviders(for: draft)
        let (tool, authMode) = await MainActor.run { () -> (Profile.Tool, Profile.AuthMode) in
            let ready = draft.agentsReadyToStart(ModelSettingsStore.shared.effective(for: draft), subscribed: subscribed)
            return Self.firstWorkspaceAgent(draft, ready: ready)
        }
        let r = await createProfile(["name": .string(draft.name), "tool": .string(tool.rawValue),
                                     "authMode": .string(authMode.rawValue)])
        guard r.status == 201 else {
            FileHandle.standardError.write(Data("[onboarding] couldn't create the first workspace: \(r.body["error"]?.stringValue ?? "\(r.status)")\n".utf8))
            return
        }
        try? Data().write(to: URL(fileURLWithPath: marker))
        FileHandle.standardError.write(Data("bromure-ac daemon: created the first workspace, '\(draft.name)' (\(tool.rawValue))\n".utf8))
    }

    /// The first workspace's agent: its own if it can start, else the first
    /// of Claude Code, Codex, Grok, Kimi, omp that can (omp has no subscription).
    // @port-skip linux-only: the agent pick of ensureFirstWorkspace
    static func firstWorkspaceAgent(_ p: Profile, ready: Set<Profile.Tool>) -> (Profile.Tool, Profile.AuthMode) {
        var (tool, auth) = (p.tool, p.authMode)
        let preference: [Profile.Tool] = [.claude, .codex, .grok, .kimi, .omp]
        if !ready.contains(tool), let pick = preference.first(where: ready.contains) {
            tool = pick
            if tool.switchesProvider, auth == .subscription { auth = .token }
        }
        return (tool, auth)
    }

    /// "Default workspace", or "Default workspace 2", 3… past the names taken.
    // @port ACAppDelegate.nextDefaultProfileName() h=f451a027c6618d41 @d3ebbda2
    static func nextDefaultProfileName(existing names: [String]) -> String {
        let base = NSLocalizedString("Default workspace", comment: "Placeholder name for a new profile")
        let existing = Set(names.map { $0.lowercased() })
        if !existing.contains(base.lowercased()) { return base }
        var n = 2
        while existing.contains("\(base) \(n)".lowercased()) { n += 1 }
        return "\(base) \(n)"
    }

    /// `PUT|PATCH /profiles/<id>`: the shared save (a full document replaces,
    /// a partial one overlays; blank secrets keep the stored ones). 404 for
    /// a missing workspace, 400 for a bad document.
    // @port ACAppDelegate.wireAutomationCallbacks(into: ACAutomationServer) / server.onUpdateProfile h=674105853f179a6b @d3ebbda2
    // partial: re-arms scheduleNextFirewallExpiry after a profile save; no policy-changed notification (no timeline view on a server)
    // @port ACAppDelegate.firewallProfilesChanged(from: [Profile]) h=1ff5e0865a14e1e2 @f127f8ab
    func updateProfile(_ key: String, _ body: JSONValue) async -> ControlResponse {
        guard var doc = body.foundationObject as? [String: Any] else { return .error(400, "Expected a JSON object") }
        // `_clearApiKey`: a blank key that clears the stored one (`bromure-ac
        // mcp`'s `set profile setting apiKey ""`, as macOS's AppleScript
        // command), where a blank key in a document keeps it.
        let clearKey = doc.removeValue(forKey: "_clearApiKey") as? Bool == true
        // Alone: a document that also changes other fields isn't half-applied.
        if clearKey, !doc.isEmpty { return .error(400, "_clearApiKey goes alone, not with other fields") }
        let r: [String: Any] = await MainActor.run {
            ProfileWrites.locked {
                guard let host = LinuxSessionHost.shared else { return ["ok": false, "error": "no host"] }
                return clearKey ? Self.clearApiKey(host, key) : host.automationUpsertProfile(idOrName: key, doc: doc)
            }
        }
        let ok = r["ok"] as? Bool == true
        var r2 = r
        if ok, doc["folderPaths"] != nil {
            let notes = Self.shareNotices(r)
            if !notes.isEmpty { r2["notices"] = notes }
        }
        if ok { Self.refreshSquelchSettings() }
        // A timed rule saved here gets its instant switch-off too (macOS:
        // firewallProfilesChanged re-arms the expiry timer).
        if ok { scheduleNextFirewallExpiry() }
        let status = ok ? 200 : ((r["error"] as? String)?.contains("not found") == true ? 404 : 400)
        return ControlResponse(status, JSONValue(foundation: r2) ?? .object([:]))
    }

    /// The workspace's API key cleared and saved, applied to its running
    /// session (macOS: `set profile setting … key "apiKey" to value ""`).
    // @port-skip linux-only: see updateProfile (macOS: BromureACSetProfileSettingCommand's apiKey case, AppleScript)
    @MainActor
    static func clearApiKey(_ host: LinuxSessionHost, _ key: String) -> [String: Any] {
        guard var p = host.profileByNameOrID(key) else { return ["ok": false, "error": "Workspace not found: \(key)"] }
        p.apiKey = nil
        do {
            _ = try host.store.update(p)
            host.profiles = host.store.loadAll()
            host.applyLiveEditToRunningSession(p)
            return ["ok": true]
        } catch {
            return ["ok": false, "error": error.localizedDescription]
        }
    }

    /// POST /sessions/<workspace>/tab {"action": new|select|close, "index"}:
    /// a command file in the workspace's outbox, which agentd acts on (as
    /// macOS does). 400 for an unknown or stopped workspace, or a bad action.
    // @port ACAppDelegate.automationTabCommand(profileNameOrID: String, action: String, index: Int) h=c2e37c629f0f1cea @7dd92fdf
    // @port ACAppDelegate.wireAutomationCallbacks(into: ACAutomationServer) / server.onTabCommand h=af7adda434f980a0 @d3ebbda2
    // partial: action "new" (POST /sessions/<ws>/tab)
    // @port ACAppDelegate.spawnNewTab(in: SessionPane) h=c0b621b0e8284f49 @d3ebbda2
    // partial: action "select"
    // @port ACAppDelegate.requestSelectTab(index: Int, in: SessionPane) h=dc6a2cc2f54d61ee @d3ebbda2
    // partial: action "close"
    // @port ACAppDelegate.requestCloseTab(index: Int, in: SessionPane) h=dd5e62edbdd96f98 @d3ebbda2
    func tabCommand(_ key: String, _ body: JSONValue) -> ControlResponse {
        let action = body["action"]?.stringValue ?? "new"
        let index = body["index"]?.intValue(in: -1_000_000...1_000_000) ?? body["index"]?.stringValue.flatMap { Int($0) } ?? 0
        let line: String
        switch action {
        case "new": line = "new-tab"
        case "select": line = "select-tab \(index)"
        case "close": line = "close-tab \(index)"
        default: return ControlResponse(400, ["ok": false, "error": "unknown session or bad action"])
        }
        guard let rec = registry.find(key) ?? registry.records.first(where: { $0.id.caseInsensitiveCompare(key) == .orderedSame }),
              live[rec.id] != nil else {
            return ControlResponse(400, ["ok": false, "error": "unknown session or bad action"])
        }
        let file = vmDir(rec.id) + "/outbox/cmd-\(UUID().uuidString).txt"
        guard (try? (line + "\n").write(toFile: file, atomically: true, encoding: .utf8)) != nil else {
            return ControlResponse(500, ["ok": false, "error": "couldn't write to the workspace's outbox"])
        }
        return ControlResponse(200, ["ok": true])
    }

    /// POST /sessions/<workspace>/worktree {"action", "args"}: a worktree
    /// command queued for the guest (LinuxSessionHost.automationWorktreeCommand,
    /// as macOS's onWorktreeCommand). The remote menu's worktree actions use it.
    /// 400 for an unknown or stopped workspace, or a bad action.
    // @port ACAppDelegate.wireAutomationCallbacks(into: ACAutomationServer) / server.onWorktreeCommand h=089ca5a7839722a2 @d3ebbda2
    func worktreeCommand(_ key: String, _ body: JSONValue) async -> ControlResponse {
        let action = body["action"]?.stringValue ?? ""
        var args: [String] = []
        if case .array(let a)? = body["args"] { args = a.compactMap(\.stringValue) }
        let ok = await MainActor.run {
            LinuxSessionHost.shared?.automationWorktreeCommand(profileNameOrID: key, action: action, args: args) ?? false
        }
        return ok ? ControlResponse(200, ["ok": true])
            : ControlResponse(400, ["ok": false, "error": "unknown session or bad action"])
    }
}
