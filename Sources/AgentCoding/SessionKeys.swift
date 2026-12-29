import Foundation
import Observation

// The keys panel (SessionKeysView): which credentials a session's workspace
// has, and adding one by pasting it. The workspace's host does the work
// (SessionKeysHost); a client reads what was pasted, and never shows, logs
// or keeps it.

/// What a pasted text holds.
struct PastedKeys: Equatable {
    /// One that isn't recognised: its website and variable are asked for.
    struct Unknown: Equatable, Identifiable {
        let id = UUID()
        let secret: String
        var variable: String
        static func == (a: Self, b: Self) -> Bool { a.secret == b.secret && a.variable == b.variable }
    }
    enum Note: Equatable { case standIn, agentKey, privateKey, awsSecretMissing, twilioHalf, nothing }

    /// As `POST /profiles/{id}/keys` takes them.
    var keys: [[String: AnyHashable]] = []
    var unknown: [Unknown] = []
    var note: Note?

    static let longest = 1 << 20

    init(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t.utf8.count <= Self.longest else { note = .nothing; return }
        if t.contains("-----BEGIN"), t.contains("PRIVATE KEY-----"), !t.contains("contexts:") { note = .privateKey; return }
        if t.contains("clusters:"), t.contains("contexts:") {
            keys = [["kind": "kubernetes", "secret": t]]
            return
        }
        let vars = EnvFileImport.parse(t).filter { !$0.value.isEmpty }
        // A lone key may have a "=" of its own at its end (base64).
        if !vars.isEmpty, t.contains("\n") || Self.key(t) == nil { read(vars) } else { readOne(t) }
        if keys.isEmpty, unknown.isEmpty, note == nil { note = .nothing }
    }

    private mutating func readOne(_ text: String) {
        var t = text
        if t.lowercased().hasPrefix("bearer ") { t = String(t.dropFirst(7)).trimmingCharacters(in: .whitespaces) }
        if t.count > 1, let q = t.first, q == t.last, "\"'`".contains(q) { t = String(t.dropFirst().dropLast()) }
        guard !t.contains(where: \.isWhitespace) else { return }
        if let n = Self.noted(t) { note = n }
        else if let k = Self.key(t) { keys = [k] }
        else if t.count >= 8 { unknown = [Unknown(secret: t, variable: "")] }
    }

    private mutating func read(_ vars: [EnvFileImport.ParsedVar]) {
        var aws: [String: AnyHashable] = [:], twilio: [String: AnyHashable] = [:]
        for v in vars {
            if Self.isStandIn(v.value) { note = .standIn; continue }
            // A reference into 1Password is a value to look up, not a key of
            // the service's own shape.
            let slot = v.value.hasPrefix("op://") ? nil : EnvFileImport.slot(forName: v.name)
            switch slot {
            case .toolKey: note = .agentKey
            case .gitToken(let host): put(["kind": "git", "host": host, "secret": v.value])
            case .digitalOcean: put(["kind": "digitalOcean", "secret": v.value])
            case .linear: put(["kind": "linear", "secret": v.value])
            case .awsAccessKeyID: aws["id"] = v.value
            case .awsSecretAccessKey: aws["secret"] = v.value
            case .awsSessionToken: aws["session"] = v.value
            case .twilioSID: twilio["id"] = v.value
            case .twilioSecret: twilio["secret"] = v.value
            case nil:
                if let n = Self.noted(v.value) { note = n }
                else if var k = Self.key(v.value) {
                    if k["kind"] as? String == "manual" { k["variable"] = v.name; k["name"] = v.name }
                    put(k)
                } else if Self.saysSecret(v.name), v.value.count >= 8 { unknown.append(Unknown(secret: v.value, variable: v.name)) }
            }
        }
        if aws["id"] != nil, aws["secret"] != nil { aws["kind"] = "aws"; put(aws) }
        else if !aws.isEmpty { note = .awsSecretMissing }
        if twilio["id"] != nil, twilio["secret"] != nil { twilio["kind"] = "twilio"; put(twilio) }
        else if !twilio.isEmpty { note = .twilioHalf }
    }

    /// GH_TOKEN and GITHUB_TOKEN are one key.
    private mutating func put(_ k: [String: AnyHashable]) { if !keys.contains(k) { keys.append(k) } }

    private static func isStandIn(_ s: String) -> Bool { s.hasPrefix("brm_") || s.hasPrefix("bromure-") }

    private static func noted(_ s: String) -> Note? {
        if isStandIn(s) { return .standIn }
        if ["sk-ant-", "sk-proj-", "sk-svcacct-", "xai-"].contains(where: s.hasPrefix) { return .agentKey }
        if s.count == 20, s.hasPrefix("AKIA") || s.hasPrefix("ASIA") { return .awsSecretMissing }
        return nil
    }

    static func saysSecret(_ name: String) -> Bool {
        let parts = Set(name.uppercased().split(separator: "_").map(String.init))
        guard !parts.contains("PUBLIC"), !parts.contains("PUBLISHABLE") else { return false }
        return !parts.isDisjoint(with: ["KEY", "APIKEY", "TOKEN", "SECRET", "PASSWORD", "PASS", "PWD", "PAT", "CREDENTIAL", "CREDENTIALS"])
    }

    /// The public start every key of a service has.
    private static let shapes: [(starts: [String], key: [String: AnyHashable])] = {
        func m(_ name: String, _ variable: String, _ host: String) -> [String: AnyHashable] {
            ["kind": "manual", "name": name, "variable": variable, "hosts": [host]]
        }
        let stripe = m("Stripe", "STRIPE_API_KEY", "stripe.com")
        return [
            (["ghp_", "gho_", "ghu_", "ghs_", "github_pat_"], ["kind": "git", "host": "github.com"]),
            (["glpat-"], ["kind": "git", "host": "gitlab.com"]),
            (["dop_v1_", "doo_v1_"], ["kind": "digitalOcean"]),
            (["lin_api_"], ["kind": "linear"]),
            (["npm_"], m("npm", "NPM_TOKEN", "registry.npmjs.org")),
            (["xoxb-"], m("Slack", "SLACK_BOT_TOKEN", "slack.com")),
            (["xoxp-"], m("Slack", "SLACK_USER_TOKEN", "slack.com")),
            (["xapp-"], m("Slack", "SLACK_APP_TOKEN", "slack.com")),
            (["sk_live_", "sk_test_", "rk_live_", "rk_test_"], stripe),
            (["hf_"], m("Hugging Face", "HF_TOKEN", "huggingface.co")),
            (["pypi-"], m("PyPI", "TWINE_PASSWORD", "pypi.org")),
            (["SG."], m("SendGrid", "SENDGRID_API_KEY", "sendgrid.com")),
            (["gsk_"], m("Groq", "GROQ_API_KEY", "groq.com")),
            (["sk-or-"], m("OpenRouter", "OPENROUTER_API_KEY", "openrouter.ai")),
            (["AIza"], m("Google", "GOOGLE_API_KEY", "googleapis.com")),
        ]
    }()

    static func key(_ s: String) -> [String: AnyHashable]? {
        guard s.count >= 16, !s.contains(where: \.isWhitespace),
              var k = shapes.first(where: { $0.starts.contains(where: s.hasPrefix) })?.key else { return nil }
        k["secret"] = s
        return k
    }
}

@MainActor
@Observable
final class SessionKeysModel {
    struct Key: Identifiable, Equatable {
        let id: String   // the CredentialRef
        let kind: String
        let title: String
        let hosts: [String]
        let asks: Bool
        let removable: Bool
    }
    /// One another workspace has, or this computer.
    struct Offer: Identifiable, Equatable {
        let id: String
        let kind: String
        let title: String
        /// "website"; nil: this computer.
        let workspace: String?
        let body: [String: AnyHashable]
        var hosts: [String] = []
    }
    struct State: Equatable {
        var name = ""
        var keys: [Key] = []
        var offers: [Offer] = []
        var running = false
        var restart = false
    }
    enum Notice: Equatable {
        case added([String], refs: [String])
        case removed(String)
        case exists([String])
        case note(PastedKeys.Note)
        case failed(String)
    }
    /// GET (no body) or POST /profiles/{id}/keys; nil: no answer.
    typealias Send = @MainActor (UUID, [String: Any]?) async -> (status: Int, body: [String: Any])?

    /// By workspace. None: not known, or its host has no such call.
    private(set) var states: [UUID: State] = [:]
    /// The workspace whose panel is open.
    var shown: UUID? {
        didSet {
            guard shown != oldValue else { return }
            forget()
            if shown == nil { nearby = [] }   // they hold this Mac's keys
        }
    }
    private(set) var notice: Notice?
    private(set) var unknown: [PastedKeys.Unknown] = []
    private(set) var busy = false
    /// "Later" on the restart banner; the pill's dot stays.
    private(set) var later: Set<UUID> = []
    /// Keys found on this computer (SessionKeysMac).
    var nearby: [Offer] = []

    @ObservationIgnored private let send: Send
    /// What "Replace" sends again. Dropped with the panel.
    @ObservationIgnored private var refused: [[String: AnyHashable]] = []
    @ObservationIgnored private var asked: [UUID: Int] = [:]

    init(states: [UUID: State] = [:], send: @escaping Send) {
        self.send = send
        self.states = states
    }

    /// Nothing pasted outlives the panel.
    private func forget() {
        notice = nil
        unknown = []
        refused = []
    }

    func toggle(_ id: UUID?) {
        guard let id, states[id] != nil else { return }
        shown = shown == id ? nil : id
    }

    /// After a save elsewhere (the settings).
    func changed(_ id: UUID) {
        if states[id] != nil, !busy { Task { await load(id) } }
    }

    func dismissNotice() { notice = nil; refused = [] }
    func putOff(_ id: UUID) { later.insert(id) }

    func offers(_ id: UUID) -> [Offer] {
        guard let s = states[id] else { return [] }
        let mine = nearby.filter { n in
            !s.offers.contains { Self.same($0.kind, $0.title, $0.hosts, n) } && !s.keys.contains { Self.same($0.kind, $0.title, $0.hosts, n) }
        }
        return s.offers + mine
    }
    private static func same(_ kind: String, _ title: String, _ hosts: [String], _ n: Offer) -> Bool {
        guard kind == n.kind else { return false }
        switch kind {
        case "git", "docker": return title == n.title || !Set(hosts).isDisjoint(with: n.hosts)
        case "manual": return title == n.title || (!hosts.isEmpty && Set(hosts) == Set(n.hosts))
        default: return true
        }
    }

    func load(_ id: UUID) async { _ = await ask(id, nil) }

    /// The answer, taken unless a later request's came first.
    private func ask(_ id: UUID, _ body: [String: Any]?) async -> (status: Int, body: [String: Any])? {
        let n = (asked[id] ?? 0) + 1
        asked[id] = n
        guard let r = await send(id, body) else { return nil }
        if r.status == 200, let s = Self.state(r.body) {
            if asked[id] == n {
                if !s.restart { later.remove(id) }
                if states[id] != s { states[id] = s }
            } else if body != nil {
                // Asked meanwhile, perhaps answered from before the change.
                await load(id)
            }
        } else if r.status == 404, asked[id] == n { states[id] = nil }
        return r
    }

    nonisolated static func state(_ j: [String: Any]) -> State? {
        guard j["ok"] as? Bool == true, let keys = j["keys"] as? [[String: Any]] else { return nil }
        return State(
            name: j["name"] as? String ?? "",
            keys: keys.compactMap { k in
                guard let ref = k["ref"] as? String, let kind = k["kind"] as? String, let title = k["title"] as? String else { return nil }
                return Key(id: ref, kind: kind, title: title, hosts: k["hosts"] as? [String] ?? [],
                           asks: k["asks"] as? Bool ?? false, removable: k["removable"] as? Bool ?? false)
            },
            offers: (j["offers"] as? [[String: Any]] ?? []).compactMap { o in
                guard let from = o["from"] as? String, let ref = o["ref"] as? String, let kind = o["kind"] as? String,
                      let title = o["title"] as? String else { return nil }
                return Offer(id: from + " " + ref, kind: kind, title: title, workspace: o["workspace"] as? String ?? "",
                             body: ["op": "copy", "from": from, "ref": ref])
            },
            running: j["running"] as? Bool ?? false, restart: j["restart"] as? Bool ?? false)
    }

    // MARK: Adding

    func paste(_ text: String, into id: UUID) async {
        guard !busy else { return }
        let p = PastedKeys(text)
        forget()
        if !p.keys.isEmpty { await add(p.keys, to: id, replace: false) }
        guard shown == id else { return }
        unknown = p.unknown
        if notice == nil, let n = p.note { notice = .note(n) }
    }

    /// The first unknown one, now that its website is known.
    func addUnknown(website: String, variable: String, to id: UUID) async {
        guard let u = unknown.first, !busy else { return }
        let sites = website.split { ", ".contains($0) }.map(String.init)
        if await add([["kind": "manual", "secret": u.secret, "variable": variable, "name": variable, "hosts": sites]], to: id, replace: false) {
            unknown.removeAll { $0.id == u.id }
        }
    }
    func skipUnknown() { if !unknown.isEmpty { unknown.removeFirst() } }

    func take(_ o: Offer, for id: UUID) async {
        guard !busy else { return }
        await run(o.body, id, keys: (o.body["keys"] as? [[String: AnyHashable]]) ?? [])
    }

    func replace(in id: UUID) async {
        guard !refused.isEmpty, !busy else { return }
        await add(refused, to: id, replace: true)
    }

    func undo(in id: UUID) async {
        guard case .added(_, let refs) = notice, !busy else { return }
        busy = true
        defer { busy = false }
        for r in refs {
            guard let a = await ask(id, ["op": "remove", "ref": r]), a.status == 200 else { return fail(nil) }
        }
        notice = nil
    }

    func remove(_ k: Key, from id: UUID) async {
        guard !busy else { return }
        if await run(["op": "remove", "ref": k.id], id, keys: []) { notice = .removed(k.title) }
    }

    @discardableResult
    private func add(_ keys: [[String: AnyHashable]], to id: UUID, replace: Bool) async -> Bool {
        await run(["op": "add", "keys": keys, "replace": replace], id, keys: keys)
    }

    @discardableResult
    private func run(_ body: [String: Any], _ id: UUID, keys: [[String: AnyHashable]]) async -> Bool {
        busy = true
        defer { busy = false }
        let replaced: [String] = if body["replace"] as? Bool == true, case .exists(let n) = notice { n } else { [] }
        notice = nil
        refused = []
        let r = await ask(id, body)
        guard shown == id else { return r?.status == 200 }
        guard let r else { fail(nil); return false }
        if r.status == 200 {
            let refs = r.body["added"] as? [String] ?? []
            let names = refs.compactMap { ref in states[id]?.keys.first { $0.id == ref }?.title }
            // What was there before is gone: nothing to go back to.
            if !replaced.isEmpty { notice = .added(replaced + names, refs: []) }
            else if body["op"] as? String != "remove" { notice = .added(names, refs: refs) }
            return true
        }
        if r.status == 409, let there = r.body["exists"] as? [String], !there.isEmpty {
            refused = keys
            notice = .exists(there)
            // Asked again as a replacement, which then is what counts.
            unknown.removeAll { u in keys.contains { $0["secret"] as? String == u.secret } }
        } else { fail(r.body["error"] as? String) }
        return false
    }

    private func fail(_ why: String?) {
        notice = .failed(why ?? NSLocalizedString("The host didn’t answer.", comment: "teleport"))
    }
}
