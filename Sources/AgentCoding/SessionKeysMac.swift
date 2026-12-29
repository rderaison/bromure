import Foundation

/// The keys panel's "from this Mac": what ConfigScan finds in the user's
/// command-line tools, once they said it may look.
@MainActor
enum SessionKeysMac {
    private static let setting = "keysPanelReadsThisMac"
    static var unanswered: Bool { UserDefaults.standard.object(forKey: setting) == nil }
    static func answer(_ yes: Bool) { UserDefaults.standard.set(yes, forKey: setting) }

    static func look(_ model: SessionKeysModel) async {
        guard UserDefaults.standard.bool(forKey: setting) else { return }
        await fill(model) { offers(ConfigScan.scan()) }
    }

    /// Only for a panel that's open: they hold real keys.
    static func fill(_ model: SessionKeysModel, _ found: @escaping @Sendable () -> [SessionKeysModel.Offer]) async {
        let list = await Task.detached(priority: .userInitiated, operation: found).value
        if model.shown != nil { model.nearby = list }
    }

    /// Only what one click can add: no sign-in, no agent's key, no file.
    nonisolated static func offers(_ found: [ConfigScan.Finding]) -> [SessionKeysModel.Offer] {
        let wanted = found.compactMap { f -> ConfigScan.Finding? in
            var f = f
            switch f.payload {
            case .git, .gitTokens, .docker, .awsStatic, .digitalOcean, .manual: break
            default: return nil
            }
            f.wholeFiles = []
            f.include = true
            return f
        }
        var p = Profile(name: "", tool: .claude, authMode: .subscription)
        _ = ConfigScan.apply(wanted, to: &p)
        return p.teleportOptions.compactMap { ref in
            guard let key = wire(ref, in: p) else { return nil }
            return .init(id: "mac " + ref.id, kind: ref.editorType.rawValue, title: p.keyTitle(ref), workspace: nil,
                         body: ["op": "add", "replace": false, "keys": [key]], hosts: p.credentialHosts(ref))
        }
    }

    nonisolated private static func wire(_ ref: CredentialRef, in p: Profile) -> [String: AnyHashable]? {
        switch ref {
        case .git(let id):
            guard let c = p.gitHTTPSCredentials.first(where: { $0.id == id }) else { return nil }
            return ["kind": "git", "host": c.host, "username": c.username, "secret": c.token]
        case .docker(let id):
            guard let c = p.dockerRegistries.first(where: { $0.id == id }), !c.username.isEmpty else { return nil }
            return ["kind": "docker", "host": c.host, "username": c.username, "secret": c.password]
        case .manual(let id):
            guard let c = p.manualTokens.first(where: { $0.id == id }), !c.hostFilters.isEmpty else { return nil }
            return ["kind": "manual", "name": c.name, "variable": c.envVarName, "hosts": c.hostFilters, "secret": c.realValue]
        case .aws:
            let c = p.awsCredentials
            return ["kind": "aws", "id": c.accessKeyID, "secret": c.secretAccessKey, "session": c.sessionToken]
        case .digitalOcean: return ["kind": "digitalOcean", "secret": p.digitalOceanToken]
        default: return nil
        }
    }
}

import SwiftUI

extension SessionKeysPanel {
    /// `__shot-ui keys[-restart|-unknown|-replace|-empty]`: demo keys.
    static func shot(_ which: String) -> (AnyView, NSSize) {
        let id = UUID()
        func key(_ kind: String, _ title: String, _ host: String, asks: Bool = false) -> SessionKeysModel.Key {
            .init(id: title, kind: kind, title: title, hosts: [host], asks: asks, removable: true)
        }
        var s = SessionKeysModel.State(name: "web-app", running: true, restart: which == "keys-restart")
        if which != "keys-empty" {
            s.keys = [key("git", "GitHub", "github.com"), key("aws", "AWS", "amazonaws.com", asks: true),
                      key("database", "Postgres, staging", "db.staging.example.com"), key("manual", "NPM_TOKEN", "registry.npmjs.org")]
            s.offers = [.init(id: "1", kind: "linear", title: "Linear", workspace: "website", body: [:])]
        }
        let m = SessionKeysModel(states: [id: s]) { _, body in
            body == nil ? nil : (409, ["ok": false, "exists": ["GitHub"]])
        }
        m.nearby = [.init(id: "2", kind: "digitalOcean", title: "DigitalOcean", workspace: nil, body: [:])]
        m.shown = id
        let paste = ["keys-unknown": "ACME_API_TOKEN=0123456789abcdef", "keys-replace": "ghp_0123456789abcdef0123"][which]
        let view = VStack(alignment: .trailing, spacing: 14) {
            SessionKeysPill(model: SessionKeysModel(states: [id: s]) { _, _ in nil }, id: id, onSettings: { _ in }, onRestart: { _ in })
            SessionKeysPanel(model: m, id: id, onSettings: { _ in }, onRestart: { _ in })
                .background(RoundedRectangle(cornerRadius: 14).fill(Color(nsColor: .windowBackgroundColor)).shadow(radius: 8))
                .task { if let paste { await m.paste(paste, into: id) } }
        }
        .padding(20)
        .frame(width: 410, height: 540, alignment: .top)
        .background(Color(nsColor: .underPageBackgroundColor))
        return (AnyView(view), NSSize(width: 410, height: 540))
    }
}
