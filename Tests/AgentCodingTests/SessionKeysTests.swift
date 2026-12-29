import AppKit
import Foundation
import SwiftUI
import Testing
@testable import bromure_ac

@MainActor
@Suite("Keys panel")
struct SessionKeysTests {
    private let gh = "ghp_" + String(repeating: "a", count: 36)

    private func kinds(_ p: PastedKeys) -> [String] { p.keys.compactMap { $0["kind"] as? String } }

    @Test("one pasted value is known by how it starts")
    func one() {
        for (text, kind, host) in [(gh, "git", "github.com"), ("  \"glpat-abcdefghijklmnopqrst\"\n", "git", "gitlab.com"),
                                   ("Bearer dop_v1_" + String(repeating: "0", count: 64), "digitalOcean", nil),
                                   ("lin_api_" + String(repeating: "x", count: 40), "linear", nil),
                                   ("npm_" + String(repeating: "x", count: 36), "manual", nil)] as [(String, String, String?)] {
            let p = PastedKeys(text)
            #expect(kinds(p) == [kind] && p.unknown.isEmpty && p.note == nil, "\(kind)")
            #expect(p.keys[0]["host"] as? String == host)
            #expect(p.keys[0]["secret"] as? String == text.replacingOccurrences(of: "Bearer ", with: "").trimmingCharacters(in: .init(charactersIn: " \"\n")))
        }
        #expect(PastedKeys("brm_abcdefabcdefabcdef").note == .standIn)
        #expect(PastedKeys("sk-ant-api03-abcdefabcdefabcdef").note == .agentKey)
        #expect(PastedKeys("AKIAIOSFODNN7EXAMPLE").note == .awsSecretMissing)
        #expect(PastedKeys("TWILIO_AUTH_TOKEN=0123456789abcdef").note == .twilioHalf)
        #expect(PastedKeys("-----BEGIN OPENSSH PRIVATE KEY-----\nabc\n-----END OPENSSH PRIVATE KEY-----").note == .privateKey)
        for t in ["", "   ", "hello there, how are you", "short"] { #expect(PastedKeys(t).note == .nothing) }
        let u = PastedKeys("c2VjcmV0LXZhbHVl=")
        #expect(u.unknown == [.init(secret: "c2VjcmV0LXZhbHVl=", variable: "")] && u.keys.isEmpty)
    }

    @Test("a .env: known ones, one to ask about, and what isn't a key left out")
    func env() {
        let p = PastedKeys("""
        # app
        PORT=3000
        NODE_ENV=production
        export GH_TOKEN='\(gh)'
        GITHUB_TOKEN=\(gh)
        AWS_ACCESS_KEY_ID=AKIAIOSFODNN7EXAMPLE
        AWS_SECRET_ACCESS_KEY=wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY
        PAYMENTS_KEY=\("sk_" + "live_")abcdefghijklmnopqrstuvwx
        ACME_API_TOKEN=0123456789abcdef
        STRIPE_PUBLISHABLE_KEY=pk_live_abcdefghijkl
        ANTHROPIC_API_KEY=sk-ant-api03-abcdef
        VAULTED_TOKEN=op://vault/item/field
        """)
        #expect(kinds(p) == ["git", "manual", "aws"])
        #expect(p.keys[1]["variable"] as? String == "PAYMENTS_KEY" && p.keys[1]["hosts"] as? [String] == ["stripe.com"])
        #expect(p.unknown.map(\.variable) == ["ACME_API_TOKEN", "VAULTED_TOKEN"])
        #expect(p.note == .agentKey)
        #expect(kinds(PastedKeys("aws_access_key_id = AKIAIOSFODNN7EXAMPLE\naws_secret_access_key = abcdefabcdef")) == ["aws"])
        #expect(kinds(PastedKeys("apiVersion: v1\nclusters: []\ncontexts: []")) == ["kubernetes"])
    }

    private func workspace(_ name: String = "web-app") -> Profile { Profile(name: name, tool: .claude, authMode: .subscription) }

    @Test("added, known already, replaced, removed; nothing half done")
    func add() throws {
        var p = workspace()
        func add(_ keys: [[String: AnyHashable]], replace: Bool = false) throws -> [CredentialRef] {
            try SessionKeysHost.apply(["op": "add", "keys": keys, "replace": replace], to: &p, others: [])
        }
        let git: [String: AnyHashable] = ["kind": "git", "host": "https://GitHub.com/me", "secret": " \(gh)\n"]
        let first = try add([git, ["kind": "linear", "secret": "lin_api_1"]])
        #expect(first.count == 2 && p.gitHTTPSCredentials.map(\.host) == ["github.com"] && p.gitHTTPSCredentials[0].token == gh)
        #expect(try add([git]).isEmpty, "the same one is no news")
        // Another value for one of two: neither is saved until it's said.
        let was = p
        let two: [[String: AnyHashable]] = [["kind": "git", "host": "github.com", "secret": "ghp_other"], ["kind": "digitalOcean", "secret": "dop"]]
        do { _ = try add(two); Issue.record("not refused") } catch let r as SessionKeysHost.Refusal {
            #expect(r.status == 409 && r.exists == ["GitHub"] && !r.message.contains("ghp_other"))
        }
        #expect(p == was)
        p.gitHTTPSCredentials[0].requireApproval = true
        #expect(try add(two, replace: true) == [.digitalOcean])
        #expect(p.gitHTTPSCredentials.count == 1 && p.gitHTTPSCredentials[0].token == "ghp_other" && p.gitHTTPSCredentials[0].requireApproval)
        for r in p.configuredCredentials() where SessionKeysHost.removable(r) {
            _ = try SessionKeysHost.apply(["op": "remove", "ref": r.id], to: &p, others: [])
        }
        #expect(p.configuredCredentials().filter(SessionKeysHost.removable).isEmpty)
    }

    @Test("a key with no website, a bad one, or a line break isn't taken")
    func refused() {
        var p = workspace()
        p.environmentVariables = [.init(name: "TAKEN", value: "1")]
        let was = p
        func manual(_ hosts: [String], _ variable: String = "ACME", _ secret: String = "secret-value") -> [String: AnyHashable] {
            ["kind": "manual", "variable": variable, "hosts": hosts, "secret": secret]
        }
        for k in [manual([]), manual(["com"]), manual(["*"]), manual(["a b.com"]), manual(["-x.com"]), manual(["x.com"], "1BAD"), manual(["x.com"], "TAKEN"),
                  manual(["x.com"], "ACME", "a\r\nHost: evil"), ["kind": "git", "secret": "x"], ["kind": "aws", "secret": "x"], ["kind": "agents", "secret": "x"]] {
            #expect(throws: SessionKeysHost.Refusal.self) {
                _ = try SessionKeysHost.apply(["op": "add", "keys": [["kind": "linear", "secret": "fine"], k]], to: &p, others: [])
            }
            #expect(p == was)
        }
        #expect((try? SessionKeysHost.host("*.Example.com:8443/path")) == "example.com")
    }

    @Test("a pasted kubeconfig is read, but may run nothing and name no file")
    func kube() throws {
        func yaml(_ cluster: String, _ user: String) -> String {
            """
            apiVersion: v1
            kind: Config
            clusters: [{name: c, cluster: {server: "https://k.example.com", \(cluster)}}]
            users: [{name: u, user: {\(user)}}]
            contexts: [{name: staging, context: {cluster: c, user: u}}]
            """
        }
        var p = workspace()
        func add(_ y: String) throws { _ = try SessionKeysHost.apply(["op": "add", "keys": [["kind": "kubernetes", "secret": y]]], to: &p, others: []) }
        for y in [yaml("\"client\\u002dkey\": x", "\"client\\u002dkey\": /etc/passwd, token: t"), yaml("certificate-authority: /etc/hosts", "token: t"),
                  yaml("x: y", "exec: {command: touch, args: [/tmp/x]}"), yaml("x: y", "tokenFile: /etc/hosts"), yaml("x: y", "x: y"), "clusters: contexts:"] {
            #expect(throws: SessionKeysHost.Refusal.self) { try add(y) }
        }
        #expect(p.kubeconfigs.isEmpty)
        try add(yaml("x: y", "token: abc"))
        #expect(p.kubeconfigs.map(\.name) == ["staging"] && p.kubeconfigs[0].auth == .bearerToken("abc"))
        #expect(p.keysNeedRestart(booted: workspace()) && !p.keysNeedRestart(booted: p))
    }

    @Test("what's told of the keys has none of them, and another workspace's are offered once")
    func state() throws {
        var a = workspace(), b = workspace("website"), c = workspace("old")
        a.gitHTTPSCredentials = [.init(host: "github.com", token: "SECRET-1", requireApproval: true)]
        a.awsCredentials = .init(accessKeyID: "SECRET-2", secretAccessKey: "SECRET-3")
        b.gitHTTPSCredentials = [.init(host: "github.com", token: "SECRET-4")]
        for i in 0..<2 {
            var o = i == 0 ? b : c
            o.linearToken = "SECRET-5"
            o.manualTokens = [.init(name: "Sentry", realValue: "SECRET-6", envVarName: "SENTRY_TOKEN", hostFilters: ["sentry.io"])]
            if i == 0 { b = o } else { c = o }
        }
        b.lastUsedAt = Date()
        let j = SessionKeysHost.state(a, others: [a, c, b], running: true, restart: true)
        let text = String(decoding: try JSONSerialization.data(withJSONObject: j), as: UTF8.self)
        #expect(!text.contains("SECRET-"))
        let s = try #require(SessionKeysModel.state(j))
        #expect(s.keys.map(\.title) == ["GitHub", "AWS"] && s.keys.map(\.asks) == [true, false] && s.restart)
        #expect(s.offers.map(\.title) == ["Linear", "Sentry"] && s.offers.allSatisfy { $0.workspace == "website" })
        let added = try SessionKeysHost.apply(s.offers[1].body, to: &a, others: [a, b, c])
        #expect(added.count == 1 && a.manualTokens.first?.realValue == "SECRET-6" && a.manualTokens.first?.id != b.manualTokens[0].id)
    }

    @Test("a workspace's settings left open don't undo what the panel did")
    func editorOpen() {
        let opened = workspace()
        var stored = opened, draft = opened
        stored.linearToken = "new"
        stored.manualTokens = [.init(name: "a", realValue: "b", envVarName: "C")]
        draft.memoryGB = 8
        draft.adoptAppEdits(from: stored, opened: opened)
        #expect(draft.linearToken == "new" && draft.manualTokens == stored.manualTokens && draft.memoryGB == 8)
    }

    /// The panel against the real host half.
    private final class Host {
        var p: Profile, others: [Profile] = [], down = false, bodies: [[String: Any]] = []
        init(_ p: Profile) { self.p = p }
        func answer(_ body: [String: Any]?) -> (status: Int, body: [String: Any])? {
            if down { return nil }
            do {
                var added: [CredentialRef] = []
                if let body { bodies.append(body); added = try SessionKeysHost.apply(body, to: &p, others: others) }
                var s = SessionKeysHost.state(p, others: others, running: true, restart: false)
                s["added"] = added.map(\.id)
                return (200, s)
            } catch let r as SessionKeysHost.Refusal { return (r.status, ["ok": false, "error": r.message, "exists": r.exists]) } catch { return nil }
        }
    }

    @Test("paste, undo, replace, one to ask about, and a host that doesn't answer")
    func panel() async throws {
        let h = Host(workspace()), id = h.p.id
        let m = SessionKeysModel { _, b in h.answer(b) }
        m.toggle(id)
        #expect(m.shown == nil, "not before it's known")
        await m.load(id)
        m.toggle(id)
        await m.paste(gh, into: id)
        guard case .added(let names, let refs) = m.notice else { Issue.record("\(String(describing: m.notice))"); return }
        #expect(names == ["GitHub"] && refs.count == 1 && m.states[id]?.keys.contains { $0.title == "GitHub" } == true)
        await m.undo(in: id)
        #expect(m.notice == nil && h.p.gitHTTPSCredentials.isEmpty)

        await m.paste(gh, into: id)
        await m.paste("ghp_" + String(repeating: "b", count: 36), into: id)
        #expect(m.notice == .exists(["GitHub"]) && h.p.gitHTTPSCredentials[0].token == gh)
        await m.replace(in: id)
        #expect(m.notice == .added(["GitHub"], refs: []) && h.p.gitHTTPSCredentials[0].token.hasSuffix("b"))

        await m.paste("ACME_TOKEN=0123456789abcdef\nLINEAR_API_KEY=lin", into: id)
        #expect(m.unknown.map(\.variable) == ["ACME_TOKEN"] && h.p.linearToken == "lin")
        await m.addUnknown(website: "nonsense", variable: "ACME_TOKEN", to: id)
        #expect(m.unknown.count == 1)
        await m.addUnknown(website: "api.acme.dev", variable: "ACME_TOKEN", to: id)
        #expect(m.unknown.isEmpty && h.p.manualTokens.first?.hostFilters == ["api.acme.dev"])

        h.down = true
        await m.paste("lin_api_" + String(repeating: "z", count: 40), into: id)
        guard case .failed = m.notice else { Issue.record("no word of it"); return }
        #expect(m.states[id] != nil, "what was known stays")
        m.shown = nil
        #expect(m.notice == nil && m.unknown.isEmpty)
    }

    @Test("a look at the keys that a change overtakes doesn't hide the change")
    func overtaken() async {
        let h = Host(workspace()), id = h.p.id
        var m: SessionKeysModel!
        var hold: CheckedContinuation<Void, Never>?
        m = SessionKeysModel { _, b in
            guard b != nil else { return h.answer(nil) }
            await withCheckedContinuation { hold = $0 }
            return h.answer(b)
        }
        await m.load(id)
        m.shown = id
        let add = Task { await m.paste(gh, into: id) }
        while hold == nil { await Task.yield() }
        await m.load(id)
        #expect(m.states[id]?.keys.contains { $0.title == "GitHub" } == false)
        hold?.resume()
        await add.value
        #expect(m.states[id]?.keys.contains { $0.title == "GitHub" } == true)
    }

    @Test("this Mac's keys: only those one click can add, and none it has")
    func thisMac() async throws {
        func f(_ p: ConfigScan.Payload) -> ConfigScan.Finding {
            .init(id: UUID().uuidString, kind: .npm, path: URL(fileURLWithPath: "/x"), title: "", detail: "", credentialCount: 1, symbol: "", payload: p)
        }
        let offers = SessionKeysMac.offers([
            f(.gitTokens([.init(host: "github.com", username: "me", token: gh)])), f(.digitalOcean("dop")), f(.sshKey(label: "id")),
            f(.manual(name: "npm", value: "npm_x", envVar: "NPM_TOKEN", hosts: ["registry.npmjs.org"])), f(.agentKeys([(.claude, "sk-ant")])),
        ])
        #expect(offers.map(\.kind).sorted() == ["digitalOcean", "git", "manual"])
        let h = Host(workspace()), id = h.p.id
        h.p.digitalOceanToken = "other"
        let m = SessionKeysModel { _, b in h.answer(b) }
        await m.load(id)
        await SessionKeysMac.fill(m) { offers }
        #expect(m.nearby.isEmpty, "a scan that ends after the panel closed leaves nothing")
        m.shown = id
        await SessionKeysMac.fill(m) { offers }
        #expect(m.offers(id).map(\.kind) == ["git", "manual"])
        await m.take(m.offers(id)[1], for: id)
        #expect(h.p.manualTokens.first?.realValue == "npm_x" && m.offers(id).map(\.kind) == ["git"])
        m.shown = nil
        #expect(m.nearby.isEmpty)
        // As a server gets it.
        for b in h.bodies { #expect(JSONSerialization.isValidJSONObject(b)) }
    }
}
