import Foundation

/// The AppleScript verbs (macOS: BromureAC.sdef, ScriptCommands.swift's
/// ScriptCall) over the owner's control socket: `POST /scripting {command,
/// direct, args}` → `{result}`, as macOS answers it. The fat-client E2E
/// suite (Tests/ac-fatclient-e2e.mjs) drives a remote server's scripting
/// surface this way through the SSH tunnel. Debug runs only. A server has
/// no windows: the window verbs answer as a Mac with none open would, and
/// the editor's are the client's (the suite drives the mirror's).
extension Daemon {
    // partial: the control socket is the owner's (and a fat client's tunnel, as on macOS)
    // @port ACAutomationServer.route(fd: Int32, method: String, path: String, bodyJSON: [String:Any], acceptGzip: Bool, stateDelta: Bool, testLoginUser: String?) / case ("POST", "/scripting"): h=0c37d40eeac1afe3 @419a8ef59
    func scripting(_ body: JSONValue) async -> ControlResponse {
        guard ProcessInfo.processInfo.environment["BROMURE_DEBUG_CLAUDE"] != nil else {
            return .error(403, "Scripting needs BROMURE_DEBUG_CLAUDE and the local control socket")
        }
        guard let command = body["command"]?.stringValue, !command.isEmpty else {
            return .error(400, "command required")
        }
        let doc = body.foundationObject as? [String: Any] ?? [:]
        let call = ScriptCall(directParameter: doc["direct"], evaluatedArguments: doc["args"] as? [String: Any])
        let result = await call.run(command, on: self)
        return ControlResponse(200, ["result": .string(result)])
    }
}

/// A verb's arguments, as NSScriptCommand carries them on macOS.
struct ScriptCall {
    let directParameter: Any?
    let evaluatedArguments: [String: Any]?

    // @port ScriptCall.init(directParameter: Any?, evaluatedArguments: [String:Any]?) h=552cba4ea50b54e0 @55cabf8c3
    init(directParameter: Any?, evaluatedArguments: [String: Any]?) {
        self.directParameter = directParameter
        self.evaluatedArguments = evaluatedArguments
    }

    // @port-skip linux-only: see ScriptCall
    var direct: String { directParameter as? String ?? "" }
    // @port-skip linux-only: see ScriptCall
    func arg(_ k: String) -> String { evaluatedArguments?[k] as? String ?? "" }

    /// Run the verb named as in BromureAC.sdef ("get profile json", …).
    // @port ScriptCall.run(_: String) h=838944c24a3225f0 @55cabf8c3
    func run(_ verb: String, on d: isolated Daemon) async -> String {
        switch verb {
        case "get app state": return getAppState(d)
        case "list profiles": return listProfiles(d)
        case "create ac profile": return await createProfile(d)
        case "delete ac profile": return await deleteProfile(d)
        case "open profile manager": return openProfileManager()
        case "open ac profile editor": return openProfileEditor()
        case "close ac profile editor": return closeProfileEditor()
        case "select editor category": return selectEditorCategory()
        case "get editor window id": return getEditorWindowID()
        case "get main window id": return getMainWindowID()
        case "get profile json": return getProfileJSON()
        case "set profile json": return await setProfileJSON(d)
        case "get profile setting": return getProfileSetting()
        case "set profile setting": return await setProfileSetting(d)
        case "open ac session": return await openSession(d)
        case "close ac session": return await closeSession(d)
        case "list ac sessions": return listSessions(d)
        case "get ac app setting": return ScriptAppSettings.get(direct, d)
        case "set ac app setting": return await ScriptAppSettings.set(direct, arg("toValue"), d)
        default: return unknown(verb)
        }
    }

    // partial: no windows on a server (all false); locale from LANG, as GET /app/state
    // @port ScriptCall.run(_: String) / case "get app state": h=e6e4187049b483d9 @55cabf8c3
    func getAppState(_ d: isolated Daemon) -> String {
        let locale = ProcessInfo.processInfo.environment["LANG"].map { String($0.prefix { $0 != "." }) } ?? "system"
        return scriptJSON(["locale": locale, "mainWindowOpen": false, "setupWindowOpen": false,
                           "editorOpen": false, "profileCount": ProfileStore().loadAll().count])
    }

    // partial: the workspaces (VM records with a Profile each), as GET /profiles lists them
    // @port ScriptCall.run(_: String) / case "list profiles": h=c3e4296462d90abb @55cabf8c3
    func listProfiles(_ d: isolated Daemon) -> String {
        let arr: [[String: Any]] = d.registry.records.compactMap { rec in
            guard !rec.managed, let p = d.profile(for: rec) else { return nil }
            return ["id": p.id.uuidString, "name": p.name, "color": p.color.rawValue]
        }
        return scriptJSON(arr)
    }

    // partial: through POST /profiles (the template overlaid, its VM registered)
    // @port ScriptCall.run(_: String) / case "create ac profile": h=e3b6978994469fbe @55cabf8c3
    func createProfile(_ d: isolated Daemon) async -> String {
        let name = direct
        guard !name.isEmpty else { return "error: name required" }
        let color = ProfileColor(rawValue: arg("color")) ?? .blue
        let r = await d.createProfile(.object(["name": .string(name), "color": .string(color.rawValue),
                                               "tool": .string(Profile.Tool.claude.rawValue),
                                               "authMode": .string(Profile.AuthMode.token.rawValue)]))
        guard r.status == 201, let id = r.body["id"]?.stringValue else {
            return "error: " + (r.body["error"]?.stringValue ?? "HTTP \(r.status)")
        }
        return UUID(uuidString: id)?.uuidString ?? id
    }

    // partial: through Daemon.deleteWorkspace (its VM record too)
    // @port ScriptCall.run(_: String) / case "delete ac profile": h=7c3c2105737bbc14 @55cabf8c3
    func deleteProfile(_ d: isolated Daemon) async -> String {
        guard let p = findScriptProfile(direct) else { return "error: profile not found" }
        let key = p.id.uuidString.lowercased()
        guard d.live[key] == nil, !d.starting.contains(key) else { return "error: the workspace is running — stop it first" }
        let r = await d.deleteWorkspace(p.id.uuidString)
        return r["ok"] as? Bool == true ? "ok" : "error: " + (r["error"] as? String ?? "delete failed")
    }

    // partial: no window on a server (a fat client's settings are its own)
    // @port ScriptCall.run(_: String) / case "open profile manager": h=dc98d4ad87edad32 @55cabf8c3
    func openProfileManager() -> String { Self.noWindow }

    // partial: no window on a server (a fat client opens the editor: its mirror's)
    // @port ScriptCall.run(_: String) / case "open ac profile editor": h=f7efed6279a86c59 @55cabf8c3
    func openProfileEditor() -> String {
        guard findScriptProfile(direct) != nil else { return "error: profile not found" }
        return Self.noWindow
    }

    // partial: no editor on a server: nothing to close
    // @port ScriptCall.run(_: String) / case "close ac profile editor": h=8c62549906f6911b @55cabf8c3
    func closeProfileEditor() -> String { "ok" }

    // partial: no editor on a server
    // @port ScriptCall.run(_: String) / case "select editor category": h=f4143b0cd9f3a3d8 @55cabf8c3
    func selectEditorCategory() -> String {
        guard !direct.isEmpty else { return "error: category required" }
        return Self.noWindow
    }

    // partial: no editor on a server: 0, as a Mac with none open
    // @port ScriptCall.run(_: String) / case "get editor window id": h=22d1bc11db155091 @55cabf8c3
    func getEditorWindowID() -> String { "0" }

    // partial: no window on a server: 0, as a Mac with none open
    // @port ScriptCall.run(_: String) / case "get main window id": h=a314cd4b8a893a9d @55cabf8c3
    func getMainWindowID() -> String { "0" }

    // @port ScriptCall.run(_: String) / case "get profile json": h=5ce45ed699739311 @55cabf8c3
    func getProfileJSON() -> String {
        guard !direct.isEmpty else { return "error: profile name or UUID required" }
        guard var profile = findScriptProfile(direct) else { return "error: profile not found" }
        if ProcessInfo.processInfo.environment["BROMURE_DEBUG_CLAUDE"] == nil {
            _ = ProfileSecrets.extract(stripping: &profile)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(profile), let str = String(data: data, encoding: .utf8) else {
            return "error: encode failed"
        }
        return str
    }

    // partial: saved under ProfileWrites' lock, then the daemon's after-save (squelch, firewall expiry) as PUT /profiles
    // @port ScriptCall.run(_: String) / case "set profile json": h=fde700937a08d6ca @55cabf8c3
    func setProfileJSON(_ d: isolated Daemon) async -> String {
        guard !direct.isEmpty else { return "error: profile name or UUID required" }
        let json = arg("toValue")
        guard !json.isEmpty else { return "error: JSON body required (… to value \"…\")" }
        guard let existing = findScriptProfile(direct) else { return "error: profile not found" }
        guard let bytes = json.data(using: .utf8) else { return "error: invalid UTF-8" }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            var incoming = try decoder.decode(Profile.self, from: bytes)
            // The original id: a caller can't rebind the profile to another
            // identity (orphaning its disks).
            incoming.id = existing.id
            // Blank-keep: a blob round-tripped through the (scrubbed) get
            // carries empty secrets — the stored ones go underneath, the
            // caller's still win.
            var existingCopy = existing
            var merged = ProfileSecrets.extract(stripping: &existingCopy)
            var incomingCopy = incoming
            merged.overlay(with: ProfileSecrets.extract(stripping: &incomingCopy))
            merged.apply(to: &incoming)
            // Minted credentials are the VM's, not the blob's.
            incoming.mintedCredentials = existing.mintedCredentials
            let saved = incoming
            let err: String? = await MainActor.run {
                ProfileWrites.locked {
                    guard let host = LinuxSessionHost.shared else { return "no host" }
                    do {
                        _ = try host.store.update(saved)
                        host.applyLiveEditToRunningSession(saved)
                        return nil
                    } catch {
                        return error.localizedDescription
                    }
                }
            }
            if let err { return "error: \(err)" }
            Daemon.refreshSquelchSettings()
            d.scheduleNextFirewallExpiry()
            return "ok"
        } catch {
            return "error: \(error.localizedDescription)"
        }
    }

    // @port ScriptCall.run(_: String) / case "get profile setting": h=bd95b2a1fb2faaf9 @55cabf8c3
    func getProfileSetting() -> String {
        guard let p = findScriptProfile(direct) else { return "error: profile not found" }
        let k = arg("key")
        switch k {
        case "name": return p.name
        case "color": return p.color.rawValue
        case "comments": return p.comments
        case "tool": return p.tool.rawValue
        case "authMode": return p.authMode.rawValue
        case "apiKey": return p.apiKey ?? ""
        case "closeAction": return p.closeAction.rawValue
        case "memoryGB": return String(p.memoryGB)
        case "folderPathsCount": return String(p.folderPaths.count)
        case "mcpServerCount": return String(p.mcpServers.count)
        case "keyboardLayoutOverride": return p.keyboardLayoutOverride ?? ""
        case "keyRepeatDelayMs": return p.keyRepeatDelayMs.map { String($0) } ?? ""
        case "keyRepeatRateHz": return p.keyRepeatRateHz.map { String($0) } ?? ""
        default: return "error: unknown key '\(k)'"
        }
    }

    // partial: saved under ProfileWrites' lock, then the daemon's after-save, as PUT /profiles
    // @port ScriptCall.run(_: String) / case "set profile setting": h=d909a71840785086 @55cabf8c3
    func setProfileSetting(_ d: isolated Daemon) async -> String {
        guard var p = findScriptProfile(direct) else { return "error: profile not found" }
        let k = arg("key"), v = arg("toValue")
        switch k {
        case "name": p.name = v
        case "color":
            guard let c = ProfileColor(rawValue: v) else { return "error: invalid color '\(v)'" }
            p.color = c
        case "comments": p.comments = v
        case "tool":
            guard let t = Profile.Tool(rawValue: v) else { return "error: invalid tool '\(v)'" }
            p.tool = t
        case "authMode":
            guard let m = Profile.AuthMode(rawValue: v) else { return "error: invalid authMode '\(v)'" }
            p.authMode = m
        case "apiKey": p.apiKey = v.isEmpty ? nil : v
        case "closeAction":
            guard let a = Profile.CloseAction(rawValue: v) else { return "error: invalid closeAction '\(v)'" }
            p.closeAction = a
        case "memoryGB":
            guard let n = Int(v), n >= 1 else { return "error: memoryGB must be a positive integer" }
            p.memoryGB = n
        case "keyboardLayoutOverride": p.keyboardLayoutOverride = v.isEmpty ? nil : v
        case "keyRepeatDelayMs": p.keyRepeatDelayMs = Int(v)
        case "keyRepeatRateHz": p.keyRepeatRateHz = Int(v)
        default: return "error: unknown key '\(k)'"
        }
        let saved = p
        let err: String? = await MainActor.run {
            ProfileWrites.locked {
                guard let host = LinuxSessionHost.shared else { return "no host" }
                do {
                    _ = try host.store.update(saved)
                    host.applyLiveEditToRunningSession(saved)   // live-apply (no reboot)
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }
        }
        if let err { return "error: \(err)" }
        Daemon.refreshSquelchSettings()
        d.scheduleNextFirewallExpiry()
        return "ok"
    }

    // partial: starts the workspace's VM (no window); returns at once, as macOS's launch
    // @port ScriptCall.run(_: String) / case "open ac session": h=695edcfd9a39572b @55cabf8c3
    func openSession(_ d: isolated Daemon) async -> String {
        guard let p = findScriptProfile(direct),
              let rec = d.registry.find(p.id.uuidString.lowercased()) else { return "error: profile not found" }
        if d.live[rec.id] == nil, !d.starting.contains(rec.id) {
            let r = await d.start(rec)
            guard r.status < 300 else { return "error: " + (r.body["error"]?.stringValue ?? "start failed") }
        }
        return p.id.uuidString
    }

    // partial: through Daemon.automationDestroySession (its close action)
    // @port ScriptCall.run(_: String) / case "close ac session": h=6f8d05f51167bfe2 @55cabf8c3
    func closeSession(_ d: isolated Daemon) async -> String {
        guard let p = findScriptProfile(direct) else { return "error: profile not found" }
        return await d.automationDestroySession(p.id.uuidString) ? "ok" : "error: no active session for profile"
    }

    // partial: the running workspaces (no window: windowId 0, never visible), as GET /sessions
    // @port ScriptCall.run(_: String) / case "list ac sessions": h=284bb43a9bc544f7 @55cabf8c3
    func listSessions(_ d: isolated Daemon) -> String {
        let arr: [[String: Any]] = d.runningWorkspaces().map {
            ["profileId": $0.id.uuidString, "profileName": $0.name, "windowId": 0, "visible": false]
        }
        return scriptJSON(arr)
    }

    // @port ScriptCall.run(_: String) / default: h=22fcaa9461d943d1 @55cabf8c3
    func unknown(_ verb: String) -> String { "error: unknown command '\(verb)'" }

    // @port-skip linux-only: see ScriptCall
    static let noWindow = "error: a Linux server has no windows (a fat client's are its own)"
}

/// A workspace by its id or name (any case), as the scripting verbs find it.
// partial: the daemon's ProfileStore, not an app's profiles array
// @port findProfile(_: String) h=c88f0b3121413439 @55cabf8c3
func findScriptProfile(_ nameOrID: String) -> Profile? {
    let all = ProfileStore().loadAll()
    if let uuid = UUID(uuidString: nameOrID) {
        return all.first { $0.id == uuid }
    }
    return all.first { $0.name.lowercased() == nameOrID.lowercased() }
}

// @port encodeJSON(_: Any) h=1f7081fd678776ae @55cabf8c3
func scriptJSON(_ value: Any) -> String {
    guard JSONSerialization.isValidJSONObject(value),
          let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
          let s = String(data: data, encoding: .utf8) else { return "{}" }
    return s
}

/// macOS's app-wide settings the verbs reach (UserDefaults there): the
/// remote-access ones are the daemon's front door (remote.json, applied
/// through POST /remote); the rest are kept in `<state>/app-settings.json`
/// (a server has no automation HTTP port or managed-server pairing of its
/// own to apply them to).
// @port-skip linux-only: macOS's UserDefaults keys, as a file in the state dir
enum ScriptAppSettings {
    static let defaults: [String: String] = [
        "automation.enabled": "false", "automation.port": "0", "automation.bindAddress": "127.0.0.1",
        "managed.serverURL": "", "managed.acIngestURL": "",
    ]

    // @port-skip linux-only: see ScriptAppSettings
    static func path(_ d: isolated Daemon) -> String { d.config.stateDir + "/app-settings.json" }

    // @port-skip linux-only: see ScriptAppSettings
    static func load(_ d: isolated Daemon) -> [String: String] {
        guard let data = FileManager.default.contents(atPath: path(d)),
              let m = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return m
    }

    // @port-skip linux-only: see ScriptAppSettings
    static func store(_ d: isolated Daemon, _ key: String, _ value: String) -> Bool {
        var m = load(d)
        m[key] = value
        guard let data = try? JSONEncoder().encode(m) else { return false }
        return FileManager.default.createFile(atPath: path(d), contents: data, attributes: [.posixPermissions: 0o600])
    }

    // partial: remoteAccess.* from the daemon's front door; the rest from app-settings.json
    // @port ScriptCall.run(_: String) / case "get ac app setting": h=13b2ede24df8b8ce @55cabf8c3
    static func get(_ key: String, _ d: isolated Daemon) -> String {
        let remote = RemoteSettings.load(d.config.stateDir + "/remote.json")
        switch key {
        case "remoteAccess.enabled": return String(remote.enabled)
        case "remoteAccess.port": return String(remote.port)
        case "remoteAccess.bindAddress": return remote.bindAddress
        default:
            guard let def = defaults[key] else { return "error: unknown app setting '\(key)'" }
            return load(d)[key] ?? def
        }
    }

    // partial: remoteAccess.* through POST /remote; automation.* are kept, not applied (no automation HTTP port on a server)
    // @port ScriptCall.run(_: String) / case "set ac app setting": h=414bbf4a3d39f6a8 @55cabf8c3
    static func set(_ key: String, _ v: String, _ d: isolated Daemon) async -> String {
        switch key {
        case "automation.enabled":
            let on = (v == "true" || v == "1" || v == "yes")
            guard store(d, key, String(on)) else { return "error: couldn't save \(key)" }
        case "automation.port":
            guard let n = Int(v), n > 0, n < 65536 else { return "error: port must be in 1..65535" }
            guard store(d, key, String(n)) else { return "error: couldn't save \(key)" }
        case "automation.bindAddress":
            guard store(d, key, v.isEmpty ? "127.0.0.1" : v) else { return "error: couldn't save \(key)" }
        case "managed.serverURL", "managed.acIngestURL":
            guard store(d, key, v) else { return "error: couldn't save \(key)" }
        case "remoteAccess.enabled":
            let on = (v == "true" || v == "1" || v == "yes")
            _ = await d.remoteApply(.object(["enabled": .bool(on)]))
        case "remoteAccess.port":
            guard let n = Int(v), n >= 1024, n < 65536 else { return "error: port must be in 1024..65535" }
            _ = await d.remoteApply(.object(["port": .number(Double(n))]))
        case "remoteAccess.bindAddress":
            _ = await d.remoteApply(.object(["bindAddress": .string(v.isEmpty ? "0.0.0.0" : v)]))
        default:
            return "error: unknown app setting '\(key)'"
        }
        return "ok"
    }
}
