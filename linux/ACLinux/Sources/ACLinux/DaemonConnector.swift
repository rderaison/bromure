import Foundation

/// The messaging connector (Signal, WhatsApp, Slack to the Switchboard) on a
/// Linux server. macOS sets it up in its own window, which a fat client
/// doesn't have, so `bromure-ac connector` does here: the window's steps over
/// the shared engine (MessagingConnectorEngine).
extension Daemon {
    /// `GET /connector` (its status) and `POST /connector {action, …}`.
    // partial: the actions are the window's own (macOS: its test hooks): each answers once it's done; no window, inject or set-channel
    // @port ACAutomationServer.route(fd: Int32, method: String, path: String, bodyJSON: [String:Any], acceptGzip: Bool, stateDelta: Bool, testLoginUser: String?) / case ("POST", "/connector"): h=c0ec64e16fa02f25 @d58d29819
    func connectorRoute(_ method: String, _ body: JSONValue) async -> ControlResponse {
        guard method == "GET" || method == "POST" else { return .error(405, "Method not allowed") }
        let action = method == "GET" ? "status" : body["action"]?.stringValue ?? "status"
        let ready: (engine: KubeClusterEngine, owner: UUID?)? = await MainActor.run {
            guard let s = SessionStores.shared, let e = s.kubeEngine else { return nil }
            return (e, s.kube.connector?.id)
        }
        guard let ready else { return .error(503, "unavailable") }
        if action == "delete", let owner = ready.owner {
            if kubeOwnerUnderRepair(owner) {
                return .error(409, "The connector's machine is having its disks repaired; delete it once that's done")
            }
            await ready.engine.deleteConnector(owner)
            await removeKubeMachines(owner: owner)
            return ControlResponse(200, ["ok": true])
        }
        return await Self.connectorCommand(action, body, engine: ready.engine)
    }

    /// "+15551234567" from what the user typed, or nil.
    // @port SignalSetupView.e164(_: String) h=6d4a3944d70171cf @3ab9224c8
    public static func e164(_ s: String) -> String? {
        let d = s.filter { $0.isASCII && $0.isNumber }
        guard d.count >= 8, d.count <= 15 else { return nil }
        return "+" + d
    }

    // partial: see connectorRoute
    // @port ACAppDelegate.wireAutomationCallbacks(into: ACAutomationServer) / server.onConnectorCommand h=245ed4ca2edc2aa4 @d35c000be
    @MainActor static func connectorCommand(_ action: String, _ body: JSONValue, engine: KubeClusterEngine) async -> ControlResponse {
        let store = engine.store
        func refused(_ why: String?) -> ControlResponse { .error(400, why ?? "The connector didn't answer") }
        if action == "create" {
            return ControlResponse(200, ["ok": true, "id": .string(engine.ensureConnector().id.uuidString)])
        }
        guard let c = store.connector else {
            return action == "status" ? ControlResponse(200, ["ok": true, "exists": false])
                : .error(404, "There's no messaging connector yet: `bromure-ac connector create` makes it.")
        }
        let status = store.status(c.id)
        // What works on a stopped connector; the rest talks to its machine.
        switch action {
        case "status":
            return ControlResponse(200, JSONValue(foundation: connectorStatus(c, status, engine)) ?? .object([:]))
        case "start": engine.startConnector(c.id); return ControlResponse(200, ["ok": true])
        case "stop": await engine.stopConnector(c.id); return ControlResponse(200, ["ok": true])
        case "restart": engine.restartConnector(c.id); return ControlResponse(200, ["ok": true])
        case "autostart":
            guard case .bool(let on)? = body["on"] else { return refused("on is required (true or false)") }
            engine.setConnectorAutoStart(c.id, on)
            return ControlResponse(200, ["ok": true])
        default: break
        }
        guard status.phase == .running else {
            return .error(409, "The connector isn't running (\(status.phase.rawValue)): `bromure-ac connector start`.")
        }
        func text(_ key: String) -> String {
            (body[key]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func number(_ key: String) -> String? { e164(text(key)) }
        let badNumber = "a phone number in international format is required (+1 555 123 4567)"
        switch action {
        case "signal-link":
            let r = await engine.signalLinkURI()
            guard r.ok, let uri = r.value else { return refused(r.message) }
            return ControlResponse(200, ["ok": true, "uri": .string(uri)])
        case "signal-finish":
            return ControlResponse(200, ["ok": true, "connected": .bool(await engine.signalFinishLink().ok)])
        case "signal-register":
            guard let n = number("number") else { return refused(badNumber) }
            let captcha = text("captcha")
            let r = await engine.signalRegister(number: n, voice: body["voice"] == .bool(true),
                                                captcha: captcha.isEmpty ? nil : captcha)
            if r.ok { return ControlResponse(200, ["ok": true]) }
            return .error(400, r.message ?? "Signal refused the number", ["captchaRequired": .bool(r.captchaRequired)])
        case "signal-verify":
            guard let n = number("number"), let user = number("user") else { return refused(badNumber) }
            let code = text("code").filter { $0.isASCII && $0.isNumber }
            guard !code.isEmpty else { return refused("the code Signal sent is required") }
            let r = await engine.signalVerify(number: n, code: code, userNumber: user)
            return r.ok ? ControlResponse(200, ["ok": true]) : refused(r.message)
        case "whatsapp-pair":
            guard let n = number("phone") else { return refused(badNumber) }
            let r = await engine.whatsappPairingCode(phone: n)
            guard r.ok, let code = r.value else { return refused(r.message) }
            return ControlResponse(200, ["ok": true, "code": .string(code)])
        case "whatsapp-finish":
            // With `user`, the linked account is the Switchboard's own and
            // answers that number only; without, it's the user's own.
            let user = text("user")
            guard user.isEmpty || e164(user) != nil else { return refused(badNumber) }
            let r = await engine.whatsappFinishLink(mode: user.isEmpty ? .linked : .ownNumber, userPhone: e164(user))
            return ControlResponse(200, ["ok": true, "connected": .bool(r.ok)])
        case "slack-setup":
            let r = await engine.slackSetup(botToken: text("bot"), appToken: text("app"))
            guard r.ok else { return refused(r.message) }
            return ControlResponse(200, ["ok": true, "workspace": .string(r.value ?? "")])
        case "slack-pair":
            guard c.slack != nil else { return refused("Slack isn't set up yet: its two tokens come first") }
            return ControlResponse(200, ["ok": true, "code": .string(engine.slackStartPairing())])
        case "disconnect", "send":
            guard let kind = ConnectorChannel.Kind(rawValue: text("channel")) else {
                return refused("channel is required: signal, whatsapp or slack")
            }
            if action == "disconnect" {
                await engine.disconnect(kind)
                return ControlResponse(200, ["ok": true])
            }
            guard !text("text").isEmpty else { return refused("text is required") }
            guard c.channel(kind)?.connected == true else { return refused("\(kind.displayName) isn't connected") }
            return await engine.sendToUser(text("text"), via: kind) ? ControlResponse(200, ["ok": true])
                : refused("The message didn't go out on \(kind.displayName): see `bromure-ac connector status --log`.")
        default:
            return refused("unknown action \(action)")
        }
    }

    // @port-skip linux-only: onConnectorCommand's "status" answer, with what the window shows besides
    @MainActor private static func connectorStatus(_ c: MessagingConnector, _ st: KubeClusterStatus,
                                                   _ engine: KubeClusterEngine) -> [String: Any] {
        var pairing = "none"
        if engine.slackPairingAborted { pairing = "aborted" }
        else if let p = engine.slackPairing { pairing = Date() < p.until ? "waiting" : "expired" }
        var o: [String: Any] = [
            "ok": true, "exists": true, "id": c.id.uuidString, "phase": st.phase.rawValue,
            "step": st.step ?? "", "message": st.message ?? "", "log": Array(st.log.suffix(120)),
            "autoStart": c.autoStart, "slackPairing": pairing,
            "channels": [c.signal, c.whatsapp, c.slack].compactMap { $0 }.map { ch -> [String: Any] in
                ["kind": ch.kind.rawValue, "mode": ch.mode.rawValue, "connected": ch.connected,
                 "account": ch.account ?? "", "workspace": ch.workspace ?? ""]
            },
        ]
        if let i = st.connector {
            o["info"] = ["signalUp": i.signalUp, "whatsappUp": i.whatsappUp,
                         "whatsappLoggedIn": i.whatsappLoggedIn, "signalAccounts": i.signalAccounts]
        }
        return o
    }
}

/// Slack's "create an app" page, its settings filled in.
// @port-skip linux-only: the CLI's link (macOS: SlackSetupView's button)
@MainActor public func slackCreateAppLink() -> String {
    KubeClusterEngine.slackCreateAppURL?.absoluteString ?? "https://api.slack.com/apps"
}
