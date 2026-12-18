import Foundation

/// `POST /debug/editor {action, …}` (macOS: ACAppDelegate's onEditorDebug):
/// the E2E and doc hooks the fat-client suite drives on a remote server
/// through the tunnel. Debug runs only, as GET /health says. A server has
/// no windows: the hooks that act on its own agent sessions, sign-ins and
/// delegations are here; the ones that drive macOS's windows (the chat's
/// composer and card, the wizard, sheets, the sidebar) are a fat client's,
/// on its own mirror.
extension Daemon {
    // partial: the session, sign-in and delegation hooks (no windows on a server)
    // @port ACAutomationServer.route(fd: Int32, method: String, path: String, bodyJSON: [String:Any], acceptGzip: Bool, stateDelta: Bool, testLoginUser: String?) / case ("POST", "/debug/editor"): h=72626985c369530c @419a8ef59
    func debugEditor(_ body: JSONValue) async -> ControlResponse {
        guard ProcessInfo.processInfo.environment["BROMURE_DEBUG_CLAUDE"] != nil else {
            return .error(403, "Local only")
        }
        let params = body.foundationObject as? [String: Any] ?? [:]
        let action = params["action"] as? String ?? ""
        let r: [String: Any]
        switch action {
        case "start-unattended", "unattended-refusal", "roster-state":
            r = await debugWorkspaceHook(action, params)
        case "sign-in-sim", "sign-in-sim-state":
            guard let p = Self.debugProfile(params["profile"]) else { r = ["error": "profile required"]; break }
            let resp = await signInSimulator(.object(["profile": .string(p.id.uuidString),
                                                      "state": .bool(action == "sign-in-sim-state")]))
            r = resp.body.foundationObject as? [String: Any] ?? ["error": "sign-in-sim"]
        default:
            r = await MainActor.run { Self.debugSessionHook(action, params) }
        }
        return ControlResponse(r["error"] == nil ? 200 : 400, JSONValue(foundation: r) ?? .object([:]))
    }

    /// A workspace by name or id, as the hooks find it (any case).
    // @port-skip linux-only: see debugEditor
    static func debugProfile(_ raw: Any?) -> Profile? {
        let key = (raw as? String ?? "").lowercased()
        guard !key.isEmpty else { return nil }
        return ProfileStore().loadAll().first { $0.name.lowercased() == key || $0.id.uuidString.lowercased() == key }
    }

    // partial: start-unattended / unattended-refusal through the session host; roster-state from the outbox roster
    // @port-skip linux-only: see debugEditor (macOS: onEditorDebug's start-unattended, unattended-refusal, roster-state)
    func debugWorkspaceHook(_ action: String, _ params: [String: Any]) async -> [String: Any] {
        guard let profile = Self.debugProfile(params["profile"]) else {
            return ["error": action == "roster-state" ? "profile required" : "unknown profile"]
        }
        let running = live[profile.id.uuidString.lowercased()] != nil
        return await MainActor.run {
            guard let host = LinuxSessionHost.shared else { return ["error": "no session host"] }
            switch action {
            case "start-unattended":
                host.startProfileForAutomation(profile.id, detached: params["detached"] as? Bool ?? false)
                return ["ok": true, "refusal": host.unattendedLaunchRefusal(profile.id) ?? ""]
            case "unattended-refusal":
                return ["refusal": host.unattendedLaunchRefusal(profile.id) ?? ""]
            default:
                var out: [String: Any] = ["ok": true, "profileID": profile.id.uuidString, "session": running]
                if let model = host.tabs[profile.id] {
                    out["sessionTabs"] = model.tabs.map(\.index)
                    out["rosterLive"] = model.rosterLive
                }
                return out
            }
        }
    }

    /// The hooks on this server's agent sessions and delegations.
    // partial: no windows (a fat client selects and shows the session on its own mirror)
    // @port-skip linux-only: see debugEditor (macOS: onEditorDebug's session and delegation cases)
    @MainActor
    static func debugSessionHook(_ action: String, _ params: [String: Any]) -> [String: Any] {
        guard let stores = SessionStores.shared, let engine = stores.engine else { return ["error": "no session engine"] }
        let store = stores.sessions
        let sid = (params["id"] as? String).flatMap(UUID.init(uuidString:))
        switch action {
        case "start-session":
            guard let profileName = params["profile"] as? String,
                  let profile = ProfileStore().loadAll().first(where: { $0.name.lowercased() == profileName.lowercased() }),
                  let toolRaw = params["tool"] as? String, let tool = Profile.Tool(rawValue: toolRaw)
            else { return ["error": "profile and tool required"] }
            let id = engine.start(.init(profileID: profile.id, tool: tool, cwd: params["cwd"] as? String ?? "~",
                                        cloneURL: params["cloneURL"] as? String,
                                        openingMessage: params["message"] as? String), remotely: true)
            return ["ok": true, "id": id.uuidString]
        case "resume-session":
            guard let id = sid, store.session(id) != nil else { return ["error": "unknown session"] }
            if let why = engine.resume(id, message: params["message"] as? String, remotely: true) {
                return ["error": why]
            }
            return ["ok": true]
        case "worktree-session":
            guard let id = sid, let parent = store.session(id), let name = params["name"] as? String
            else { return ["error": "id and name required"] }
            let tool = (params["tool"] as? String).flatMap(Profile.Tool.init(rawValue:)) ?? parent.tool
            guard let newID = engine.startWorktree(from: id, name: name, tool: tool,
                                                   message: params["message"] as? String, remotely: true)
            else { return ["error": "the session has no folder to branch"] }
            return ["ok": true, "id": newID.uuidString]
        case "archive-session", "unarchive-session":
            guard let id = sid, store.session(id) != nil else { return ["error": "unknown session"] }
            if action == "archive-session" { engine.archive(id) } else { engine.unarchive(id) }
            return ["ok": true, "archived": store.session(id)?.isArchived ?? false]
        case "delete-session":
            guard let id = sid, store.session(id) != nil else { return ["error": "unknown session"] }
            engine.delete(id)
            return ["ok": true, "present": store.session(id) != nil, "deleted": store.session(id)?.isDeleted ?? false]
        case "sessions":
            // No sidebar on a server: no bucket, and alive is the last probe's.
            return ["filePaneOpen": false, "sessions": store.sessions.map { s -> [String: Any] in
                ["id": s.id.uuidString, "title": s.title, "tool": s.tool.rawValue,
                 "cwd": s.cwd, "windowIndex": s.windowIndex ?? -1,
                 "ended": s.endedAt != nil, "launching": s.isLaunching,
                 "archived": s.isArchived, "deleted": s.isDeleted,
                 "agentAlive": s.agentAlive ?? false,
                 "changes": s.changesSeenAt != nil,
                 "nickname": s.nickname ?? "",
                 "transcript": s.agentTranscriptID ?? "",
                 "bucket": "",
                 "error": s.lastError ?? ""]
            }]
        case "nickname":
            guard let id = sid, store.session(id) != nil else { return ["error": "unknown session"] }
            if let why = store.setNickname(id, params["nickname"] as? String, reclaim: params["reclaim"] as? Bool ?? false) {
                return ["error": why]
            }
            return ["ok": true, "nickname": store.session(id)?.nickname ?? ""]
        case "delegations":
            return ["delegations": stores.delegations.delegations.compactMap { JSONValue.encoding($0)?.foundationObject },
                    "engine": stores.delegationEngine?.debugState ?? [:]]
        case "delegate":
            guard let id = sid, store.session(id) != nil,
                  let title = params["title"] as? String, let brief = params["brief"] as? String,
                  let delegations = stores.delegationEngine
            else { return ["error": "id, title and brief required"] }
            let tool = (params["tool"] as? String).flatMap(Profile.Tool.init(rawValue:))
            let scope = params["scope"] as? [String] ?? []
            let worktree = params["worktree"] as? Bool
            let workspace = params["workspace"] as? String
            let files = params["files"] as? [String] ?? []
            let contract = params["contract"] as? String
            Task {
                do {
                    let d = try await delegations.delegate(from: id, title: title, brief: brief, contract: contract,
                                                           scope: scope, tool: tool, worktree: worktree,
                                                           workspace: workspace, files: files)
                    BACDebug.log("delegation", "debug delegate → \(d.id.uuidString)")
                } catch {
                    BACDebug.log("delegation", "debug delegate refused: \(error)")
                }
            }
            return ["ok": true, "queued": true]
        case "delegation-post":
            guard let s = params["id"] as? String, let d = stores.delegations.delegation(matching: s),
                  let from = (params["from"] as? String).flatMap(DelegationMessage.Party.init(rawValue:)),
                  let kind = (params["kind"] as? String).flatMap(DelegationMessage.Kind.init(rawValue:)),
                  let text = params["text"] as? String, let delegations = stores.delegationEngine
            else { return ["error": "id, from, kind and text required"] }
            let answers = (params["answers"] as? String).flatMap { stores.delegations.message(matching: $0, in: [d])?.1.id }
            Task {
                do { _ = try await delegations.post(d.id, from: from, kind: kind, text: text, answering: answers) }
                catch { BACDebug.log("delegation", "debug post refused: \(error)") }
            }
            return ["ok": true, "queued": true]
        default:
            return ["error": "no \(action.isEmpty ? "action" : "'\(action)'") on a Linux server (no windows: a fat client's hooks are its own)"]
        }
    }
}

extension Daemon {
    /// `POST /detect/prompt-injection {text, kind: rules|source}`: the real
    /// detectors (the heuristic scanner and the ONNX models, when
    /// installed) on the text given — the E2E suite's check of the detection
    /// code with known good and bad data, no VM needed. Debug runs only.
    // @port ACAutomationServer.route(fd: Int32, method: String, path: String, bodyJSON: [String:Any], acceptGzip: Bool, stateDelta: Bool, testLoginUser: String?) / case ("POST", "/detect/prompt-injection"): h=23153643ed6249f6 @419a8ef59
    func detectPromptInjection(_ body: JSONValue) async -> ControlResponse {
        guard ProcessInfo.processInfo.environment["BROMURE_DEBUG_CLAUDE"] != nil else {
            return .error(403, "Debug endpoints require BROMURE_DEBUG_CLAUDE")
        }
        let text = body["text"]?.stringValue ?? ""
        let kind = body["kind"]?.stringValue ?? "rules"
        return ControlResponse(200, JSONValue(foundation: await Self.runDetection(text: text, kind: kind)) ?? .object([:]))
    }

    // partial: async (no semaphore bridge)
    // @port ACAutomationServer.static runDetection(text: String, kind: String) h=2aed6146bb222910 @419a8ef59
    static func runDetection(text: String, kind: String) async -> [String: Any] {
        if kind == "source" {
            let installed = PromptInjectionModels.isInstalled(.promptGuard)
            let hit = await PromptInjectionClassifier.shared.detect(spans: [(id: "test", content: text)]) != nil
            return ["detector": "source", "flagged": hit, "modelInstalled": installed]
        }
        // rules: deterministic heuristics + ModernBERT (if installed).
        let findings = RulesFileScanner.scanHiddenUnicode(text) + RulesFileScanner.scanInstructionContent(text)
        let heuristicHigh = findings.contains { $0.severity == .high }
        let installed = PromptInjectionModels.isInstalled(.claudeMdGuard)
        var hit = false
        if installed {
            hit = await PromptInjectionClassifier.claudeMd.detect(spans: [(id: "test", content: text)]) != nil
        }
        return ["detector": "rules", "flagged": heuristicHigh || hit, "heuristicHigh": heuristicHigh,
                "signals": findings.map { $0.signal }, "modelFlagged": hit, "modelInstalled": installed]
    }
}
