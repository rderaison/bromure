import Foundation
import SandboxEngine

/// Firewall quick actions: the Security Timeline's "Allow…", "Block…",
/// "Switch rule off" / "Remove rule" on a firewall row, and the host-side
/// upkeep of temporary rules (timed expiry, "until the workspace stops").
///
/// The pure part (`FirewallRuleActions`) turns a timeline verdict into rule
/// suggestions and applies an edit to a workspace's pf text; the app part
/// (`ACAppDelegate` extension) saves the result and pushes it live to the
/// running VM — no restart.
enum FirewallRuleActions {

    /// How long a quick allow lasts.
    enum Duration: Equatable, CaseIterable {
        case always, fifteenMinutes, oneHour, untilStop

        /// The rule's temporary fields for this duration, from `now`.
        func apply(to rule: inout EgressPolicy.Rule, now: Date) {
            rule.enabled = true
            rule.expiresAt = nil
            rule.untilStop = false
            switch self {
            case .always:         break
            case .fifteenMinutes: rule.expiresAt = EgressPolicy.expiry(in: 15 * 60, from: now)
            case .oneHour:        rule.expiresAt = EgressPolicy.expiry(in: 60 * 60, from: now)
            case .untilStop:      rule.untilStop = true
            }
        }
    }

    /// One edit to a workspace's ruleset.
    enum Edit: Equatable {
        /// Put `rule` first (first match wins, so it takes precedence over
        /// whatever decided before), replacing any rule with the same text.
        case insert(EgressPolicy.Rule)
        /// Switch off the first rule whose `text` is this (clearing its expiry).
        case disable(ruleText: String)
        /// Switch on the first rule whose `text` is this, for `Duration`.
        case enable(ruleText: String, Duration)
        /// Delete every rule whose `text` is this.
        case remove(ruleText: String)
    }

    /// `text` with `edit` applied, or nil when the text doesn't parse or the
    /// edit changes nothing (rule not found).
    static func apply(_ edit: Edit, to text: String, now: Date = Date()) -> String? {
        if case .changed(let out) = outcome(edit, to: text, now: now) { return out }
        return nil
    }

    /// What an edit does to a ruleset: new rules, nothing (it's already so:
    /// an Allow whose rule is there), or it can't be made, and why.
    enum Outcome: Equatable {
        case changed(String)
        case unchanged
        case failed(String)
    }

    static func outcome(_ edit: Edit, to text: String, now: Date = Date()) -> Outcome {
        guard var policy = try? EgressPolicy.parse(text) else { return .failed("the workspace's firewall rules don't parse") }
        let gone = Outcome.failed("that rule is no longer in the workspace's firewall")
        switch edit {
        case .insert(let rule):
            policy.rules.removeAll { $0.text == rule.text }
            policy.rules.insert(rule, at: 0)
        case .disable(let ruleText):
            guard let i = policy.rules.firstIndex(where: { $0.text == ruleText }) else { return gone }
            policy.rules[i].enabled = false
            policy.rules[i].expiresAt = nil
            policy.rules[i].untilStop = false
        case .enable(let ruleText, let duration):
            guard let i = policy.rules.firstIndex(where: { $0.text == ruleText }) else { return gone }
            duration.apply(to: &policy.rules[i], now: now)
        case .remove(let ruleText):
            let before = policy.rules.count
            policy.rules.removeAll { $0.text == ruleText }
            guard policy.rules.count != before else { return gone }
        }
        let out = policy.serialize()
        return out == text ? .unchanged : .changed(out)
    }

    /// Whether `text` has a rule named `ruleText` (the timeline only offers to
    /// switch off / remove a rule that's still in the workspace — not one
    /// since edited, nor the built-in local-models allowance).
    static func contains(ruleText: String, in text: String) -> Bool {
        ((try? EgressPolicy.parse(text))?.rules ?? []).contains { $0.text == ruleText }
    }

    /// A rule target offered for a destination: an exact host / IP, or a whole
    /// registrable domain (`wholeDomain`, "Allow all of github.com").
    struct Target: Equatable {
        let name: String
        let wholeDomain: Bool
        init(_ name: String, wholeDomain: Bool = false) { self.name = name; self.wholeDomain = wholeDomain }
    }

    /// The rule targets worth offering for a destination, most specific first:
    /// the host the guest asked for (the CONNECT host / SNI / queried DNS
    /// name — the name the proxy route matches too, so a rule made from a
    /// transparent row holds on both routes); then its registrable domain
    /// (`api.github.com` → `github.com`) when different and not a shared
    /// CDN / hosting suffix (never "all of cloudflare.net"); then the other
    /// names seen for the address (CNAME targets), exact only. A bare IP for a
    /// flow with no hostname.
    ///
    /// Aliases that name the provider's server rather than the site — CDN /
    /// shared-hosting names (`www.iana.org.cdn.cloudflare.net`) and
    /// infrastructure-looking ones (`dyna.wikimedia.org`, `…t-msedge.net`) —
    /// are not offered (the row's tooltip still lists them): a rule on one
    /// would be about the CDN, not the destination. A row whose host is such
    /// a name (older rows) is offered under the site's name instead, when an
    /// alias has it.
    static func targets(for fw: SecurityTimeline.Firewall) -> [Target] {
        if var host = fw.host?.lowercased(), !host.isEmpty, EgressPolicy.parseIPv4(host) == nil {
            var aliases = fw.aliases.map { $0.lowercased() }
                .filter { !$0.isEmpty && EgressPolicy.parseIPv4($0) == nil && $0 != host }
            if isServerName(host), let site = aliases.first(where: { !isServerName($0) }) {
                aliases.removeAll { $0 == site }
                aliases.insert(host, at: 0)
                host = site
            }
            var out = [Target(host)]
            if let domain = registrableDomain(of: host), domain != host, !isSharedHosting(host) {
                out.append(Target(domain, wholeDomain: true))
            }
            for alias in aliases where !isServerName(alias) && !out.contains(Target(alias)) {
                out.append(Target(alias))
            }
            return out
        }
        if let ip = fw.ip ?? fw.host, EgressPolicy.parseIPv4(ip) != nil { return [Target(ip)] }
        return []
    }

    /// Domains under which unrelated parties' sites live (CDNs, cloud and
    /// static hosting): "allow all of" one of these would open every
    /// customer of that provider, so it's never offered.
    static let sharedHostingSuffixes: Set<String> = [
        // CDNs / edge networks
        "cloudflare.net", "cloudflare-dns.com", "akamai.net", "akamaiedge.net", "akamaized.net",
        "akamaihd.net", "akamaitechnologies.com", "edgekey.net", "edgesuite.net", "cloudfront.net",
        "fastly.net", "fastlylb.net", "fastly-edge.com", "azureedge.net", "azurefd.net",
        "edgecastcdn.net", "llnwd.net", "b-cdn.net", "cdn77.org", "kxcdn.com", "stackpathdns.com",
        "incapdns.net", "impervadns.net", "sucuri.net", "jsdelivr.net", "cdninstagram.com",
        // Cloud / app hosting
        "amazonaws.com", "elasticbeanstalk.com", "awsglobalaccelerator.com", "aws.dev",
        "googleusercontent.com", "googleapis.com", "appspot.com", "cloudfunctions.net", "run.app",
        "web.app", "firebaseapp.com", "azurewebsites.net", "cloudapp.net", "cloudapp.azure.com",
        "trafficmanager.net", "blob.core.windows.net", "windows.net",
        "herokuapp.com", "herokudns.com", "digitaloceanspaces.com", "ondigitalocean.app",
        "fly.dev", "onrender.com", "railway.app", "vercel.app", "now.sh", "netlify.app",
        "pages.dev", "workers.dev", "r2.dev", "deno.dev", "glitch.me", "repl.co", "replit.dev",
        "surge.sh", "ngrok.io", "ngrok-free.app", "ngrok.app", "trycloudflare.com",
        // Static / user-content hosting
        "github.io", "githubusercontent.com", "gitlab.io", "bitbucket.io", "blogspot.com",
        "wordpress.com", "wpengine.com", "wixsite.com", "squarespace.com", "myshopify.com",
        "tumblr.com", "neocities.org", "000webhostapp.com",
    ]

    /// Whether `host` lives under a shared CDN / hosting suffix.
    static func isSharedHosting(_ host: String) -> Bool {
        let h = host.lowercased()
        return sharedHostingSuffixes.contains { h == $0 || h.hasSuffix("." + $0) }
    }

    /// Labels (split on "." and "-") that mark a CDN / load-balancer server
    /// name rather than a site: `x.cdn.example.net`, `e123.edgekey.net`,
    /// `dyna.wikimedia.org`, `part-0012.t-0009.t-msedge.net`.
    static let infrastructureLabels: Set<String> = [
        "cdn", "edgekey", "edgesuite", "edge", "dyna", "dyn", "geo", "geodns", "anycast",
        "lb", "elb", "glb", "gslb", "msedge", "fastly", "fastlylb", "cloudfront",
        "trafficmanager", "edgecast", "llnwd", "footprint",
    ]

    /// Whether `name` looks like a CDN / load-balancer server name.
    static func looksLikeInfrastructure(_ name: String) -> Bool {
        let labels = name.lowercased().split(whereSeparator: { $0 == "." || $0 == "-" })
        return labels.contains { l in
            infrastructureLabels.contains(String(l)) || l.contains("cdn") || l.contains("akamai")
        }
    }

    /// A name for the provider's server, not the site: never offered as a
    /// rule target (only shown in the row's details).
    static func isServerName(_ name: String) -> Bool {
        isSharedHosting(name) || looksLikeInfrastructure(name)
    }

    /// What the workspace's CURRENT rules decide for this row's destination
    /// (nil: nothing to evaluate) — so an old "blocked" row whose host has
    /// since been allowed says so instead of offering to allow it again.
    static func currentDecision(for fw: SecurityTimeline.Firewall, policy: EgressPolicy,
                                now: Date = Date()) -> (denied: Bool, rule: String?)? {
        guard isActionable(fw) else { return nil }
        let names = ([fw.host] + fw.aliases.map(Optional.some)).compactMap { $0 }
            .filter { EgressPolicy.parseIPv4($0) == nil && !$0.isEmpty }
        let ip = (fw.ip ?? fw.host).flatMap(EgressPolicy.parseIPv4)
        let proto: EgressPolicy.Proto = fw.proto == "udp" ? .udp : .tcp
        let port = UInt16(truncatingIfNeeded: fw.port ?? 0)
        let rule = policy.firstMatch(ip: ip, hostnames: names, proto: proto, port: port, now: now)
        let denied = policy.verdict(ip: ip, hostnames: names, proto: proto, port: port, now: now) == .deny
        return (denied, rule?.text)
    }

    /// The existing rule with the same text as `rule`, if any — a quick
    /// allow then shows what's already there (on, off, until when) instead
    /// of silently resetting it.
    static func existing(_ rule: EgressPolicy.Rule, in text: String) -> EgressPolicy.Rule? {
        ((try? EgressPolicy.parse(text))?.rules ?? []).first { $0.text == rule.text }
    }

    /// An allow rule for a blocked destination: protocol + port as seen (the
    /// most specific match that lets exactly this kind of flow through).
    static func allowRule(target: String, fw: SecurityTimeline.Firewall) -> EgressPolicy.Rule? {
        let proto = fw.proto == "udp" ? "udp" : "tcp"
        let ports = (fw.port ?? 0) > 0 ? ":\(fw.port!)" : ""
        return try? EgressPolicy.parse("allow \(proto) \(target)\(ports)").rules.first
    }

    /// A deny rule for an allowed destination: every protocol and port to it
    /// — "block this host", not just this one port of it.
    static func blockRule(target: String) -> EgressPolicy.Rule? {
        try? EgressPolicy.parse("deny any \(target)").rules.first
    }

    /// Whether a row can carry quick actions at all: a ruleset decision
    /// (not a transport drop) on TCP/UDP with a destination we can name.
    static func isActionable(_ fw: SecurityTimeline.Firewall) -> Bool {
        fw.byPolicy && (fw.proto == "tcp" || fw.proto == "udp") && !targets(for: fw).isEmpty
    }

    // MARK: Editor merge

    /// Whether two rule texts say the same thing (formatting aside).
    static func sameRules(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        guard let pa = try? EgressPolicy.parse(a), let pb = try? EgressPolicy.parse(b) else { return false }
        return pa == pb
    }

    /// Carry a change made outside the editor (`old` → `new`: a timeline
    /// quick action, an expiry) onto the editor's unsaved text `ours`, rule
    /// by rule (rules are matched by their text): removed rules go, added
    /// rules come in at their position, a rule whose on/off state or time
    /// limit changed takes the new state (it's what's in force), and a changed
    /// default posture is adopted. Everything else the user edited stays.
    /// nil when a side doesn't parse — the editor then asks.
    static func merge(external old: String, _ new: String, into ours: String) -> String? {
        if sameRules(ours, old) { return new }
        guard let o = try? EgressPolicy.parse(old), let n = try? EgressPolicy.parse(new),
              var u = try? EgressPolicy.parse(ours) else { return nil }
        let oldTexts = Set(o.rules.map(\.text)), newTexts = Set(n.rules.map(\.text))
        // Removed outside.
        u.rules.removeAll { oldTexts.contains($0.text) && !newTexts.contains($0.text) }
        for (i, r) in n.rules.enumerated() {
            if let j = u.rules.firstIndex(where: { $0.text == r.text }) {
                // Present on both sides: a state change made outside wins.
                if let was = o.rules.first(where: { $0.text == r.text }),
                   was.enabled != r.enabled || was.expiresAt != r.expiresAt || was.untilStop != r.untilStop {
                    u.rules[j].enabled = r.enabled
                    u.rules[j].expiresAt = r.expiresAt
                    u.rules[j].untilStop = r.untilStop
                }
            } else if !oldTexts.contains(r.text) {
                // Added outside (a quick action puts it first).
                u.rules.insert(r, at: min(i, u.rules.count))
            }
            // In `old` and `new` but deleted in the editor: stays deleted.
        }
        if o.defaultAction != n.defaultAction { u.defaultAction = n.defaultAction }
        return u.serialize()
    }

    /// Two-label registrable domain, or three under a common second-level
    /// public suffix (`co.uk`, `com.au`…). Deliberately simple — no PSL — and
    /// only ever OFFERED next to the exact host, never applied silently.
    static func registrableDomain(of host: String) -> String? {
        let labels = host.lowercased().split(separator: ".").map(String.init)
        guard labels.count >= 2 else { return nil }
        let secondLevel: Set<String> = ["co", "com", "org", "net", "ac", "gov", "edu", "ne", "or", "go"]
        if labels.count >= 3, labels[labels.count - 1].count == 2,
           secondLevel.contains(labels[labels.count - 2]) {
            return labels.suffix(3).joined(separator: ".")
        }
        return labels.suffix(2).joined(separator: ".")
    }
}

// MARK: - App side

extension Notification.Name {
    /// A workspace's firewall rules changed outside its editor (a timeline
    /// quick action, an expiry): `object` is the profile id, `userInfo["rules"]`
    /// the new pf text. An open editor reloads its rule table from it.
    static let bromureFirewallRulesChanged = Notification.Name("io.bromure.firewallRulesChanged")
    /// A workspace's saved firewall rules changed by ANY path (editor, CLI /
    /// automation, quick action, expiry): `object` is the profile id. What
    /// shows the rules' current verdict (the Security Timeline's "Allowed
    /// now" / "Blocked now") re-evaluates.
    static let bromureFirewallPolicyChanged = Notification.Name("io.bromure.firewallPolicyChanged")
}

// MARK: - One edit over the wire (a fat client's drawer → the host)

extension FirewallRuleActions.Duration {
    var wire: String {
        switch self {
        case .always: return "always"
        case .fifteenMinutes: return "15m"
        case .oneHour: return "1h"
        case .untilStop: return "untilStop"
        }
    }
    init?(wire: String) {
        guard let d = Self.allCases.first(where: { $0.wire == wire }) else { return nil }
        self = d
    }
}

extension FirewallRuleActions.Edit {
    /// One edit as a fat client sends it, for the host to apply to the rules
    /// it holds at that moment (POST /profiles/{id}/firewall-edit). Sending
    /// the whole edited document instead lost a concurrent edit: two quick
    /// Allows each read the same rules, and the second's commit dropped the
    /// first's rule (Finding CWE-362, "Concurrent remote firewall allows can
    /// discard an earlier rule"). An inserted rule travels as a one-rule
    /// document, so its on/off and time limit come along.
    var wire: [String: Any] {
        switch self {
        case .insert(let rule):
            return ["op": "insert", "rule": EgressPolicy(rules: [rule]).serialize()]
        case .disable(let text):
            return ["op": "disable", "ruleText": text]
        case .enable(let text, let duration):
            return ["op": "enable", "ruleText": text, "duration": duration.wire]
        case .remove(let text):
            return ["op": "remove", "ruleText": text]
        }
    }

    init?(wire d: [String: Any]) {
        switch d["op"] as? String {
        case "insert":
            guard let doc = d["rule"] as? String, doc.count <= 16_384,
                  let policy = try? EgressPolicy.parse(doc), policy.rules.count == 1 else { return nil }
            self = .insert(policy.rules[0])
        case "disable":
            guard let t = d["ruleText"] as? String, !t.isEmpty else { return nil }
            self = .disable(ruleText: t)
        case "enable":
            guard let t = d["ruleText"] as? String, !t.isEmpty,
                  let du = (d["duration"] as? String).flatMap(FirewallRuleActions.Duration.init(wire:)) else { return nil }
            self = .enable(ruleText: t, du)
        case "remove":
            guard let t = d["ruleText"] as? String, !t.isEmpty else { return nil }
            self = .remove(ruleText: t)
        default:
            return nil
        }
    }
}

/// The "until the workspace stops" rules given to a workspace while no VM
/// of it ran anywhere, by rule text: meant for its next boot, which keeps
/// those -- only those. On disk in the workspace's directory, under a lock:
/// this process's memory was the only record, so the other Bromure process
/// (the app and its login agent share the profiles) launching before the
/// boot took the grant for a crash's leftover and switched it off (Finding
/// CWE-362, "A second Bromure process clears a valid until-stop grant for
/// the next boot").
enum NextBootGrants {
    static let fileName = "firewall-next-boot.json"
    static let lockName = "firewall-next-boot.lock"
    private static let inProcess = NSLock()
    nonisolated(unsafe) private static var held: [String: Int] = [:]

    /// The grants couldn't be consumed (`write([])` failed): a boot taking
    /// them would leave them on disk for a later launch or boot to honor
    /// again -- after a crash, a stale allow (Finding CWE-703, "Failed grant
    /// write still saves an until-stop allow for the next boot").
    struct ConsumeFailed: LocalizedError {
        let path: String
        var errorDescription: String? {
            String(format: NSLocalizedString("Couldn't update the workspace's firewall grants (%@).", comment: "firewall grants"),
                   path)
        }
    }

    /// Record the grants an edit leaves (`kept`, were `before`) ahead of its
    /// rules; false: don't save the rules. A grant the edit gives must be on
    /// disk first -- saved without it, the rule reads as a crash's leftover
    /// and the next launch or boot switches it off (Finding CWE-703, "Failed
    /// grant write still saves an until-stop allow for the next boot"). One
    /// it only drops failing to go is logged, not fatal: the rule it named
    /// is off or gone, and a boot that can't consume what's left is refused.
    static func record(_ kept: Set<String>, was before: Set<String>, _ dir: URL) -> Bool {
        guard kept != before, !write(kept, dir) else { return true }
        guard kept.isSubset(of: before) else { return false }
        NSLog("[bromure-ac] firewall: couldn't drop ended next-boot grants in \(dir.lastPathComponent)")
        return true
    }

    /// A boot takes the grants: off disk, or `ConsumeFailed`.
    static func consume(_ dir: URL) throws {
        guard write([], dir) else { throw ConsumeFailed(path: dir.appendingPathComponent(fileName).path) }
    }

    static func read(_ dir: URL) -> Set<String> {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent(fileName)),
              let list = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return Set(list)
    }

    /// Replace the grants (none: the file goes). False when it couldn't be written.
    @discardableResult
    static func write(_ grants: Set<String>, _ dir: URL) -> Bool {
        let url = dir.appendingPathComponent(fileName)
        guard !grants.isEmpty else {
            try? FileManager.default.removeItem(at: url)
            return !FileManager.default.fileExists(atPath: url.path)
        }
        guard let data = try? JSONEncoder().encode(grants.sorted()) else { return false }
        return (try? data.write(to: url, options: .atomic)) != nil
    }

    /// The grants' lock couldn't be taken: `body` didn't run.
    struct LockFailed: LocalizedError, CustomStringConvertible {
        let path: String
        let code: Int32
        var description: String { "couldn't lock \(path): \(String(cString: strerror(code)))" }
        var errorDescription: String? {
            String(format: NSLocalizedString("Couldn't lock the workspace's firewall rules (%@).", comment: "firewall lock"),
                   String(cString: strerror(code)))
        }
    }

    /// `body` holding the grants' lock: one process at a time reads, decides
    /// and writes them (re-entrant within a process). Only ever under it: a
    /// lock file that can't be opened or locked throws `LockFailed`, and
    /// `body` doesn't run. It used to run anyway, unlocked, and the app's and
    /// the login agent's read-modify-writes of the grants and the rules could
    /// interleave -- a launch sweep clearing a grant just saved, an update
    /// lost (Finding CWE-362, "Next-boot grant updates run without a lock
    /// when lock acquisition fails").
    static func locked<T>(_ dir: URL, _ body: () throws -> T) throws -> T {
        let key = dir.standardizedFileURL.path
        inProcess.lock()
        let mine = held[key, default: 0] > 0
        if mine { held[key, default: 0] += 1 }
        inProcess.unlock()
        if mine {
            defer { inProcess.lock(); held[key, default: 0] -= 1; inProcess.unlock() }
            return try body()
        }
        let path = dir.appendingPathComponent(lockName).path
        let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw LockFailed(path: path, code: errno) }
        while flock(fd, LOCK_EX) != 0 {
            let e = errno
            guard e == EINTR else { close(fd); throw LockFailed(path: path, code: e) }
        }
        inProcess.lock(); held[key, default: 0] += 1; inProcess.unlock()
        defer {
            inProcess.lock(); held[key, default: 0] -= 1; inProcess.unlock()
            close(fd)
        }
        return try body()
    }
}

/// When "until the workspace stops" rules end, besides the stop itself
/// (`unregisterSession`). A crash or a forced quit skips that stop: the
/// rule stayed on in the saved rules, and the first sweep after a relaunch
/// came 15 s later and spared a workspace already running again -- the
/// rule lasted the whole next session (Finding CWE-693, "Until-stop allow
/// rules survive a rapid restart or crash"). A boot doesn't ask whether
/// the workspace is running: it isn't, and no other VM of it is either.
enum UntilStopRules {
    /// At launch, before anything can boot: the rules the last run left
    /// end, but for a workspace the other live Bromure process has open
    /// (its VM's rule; that process ends it). nil: nothing changes.
    /// `keep`: given while it was stopped, for its next boot (`NextBootGrants`).
    static func atLaunch(_ rules: String, heldElsewhere: Bool, keep: Set<String> = [], now: Date = Date()) -> String? {
        if heldElsewhere { return nil }
        return keep.isEmpty ? EgressPolicy.sweeping(rules, now: now, workspaceStopped: true)
            : atBoot(rules, keep: keep, now: now)
    }

    /// At a boot, once it holds the workspace's lease: an until-stop rule
    /// still on belongs to a VM that's gone (a crash of either process
    /// left it), but those in `keep`: given while the workspace was
    /// stopped, for this boot. nil: nothing changes.
    static func atBoot(_ rules: String, keep: Set<String>, now: Date = Date()) -> String? {
        guard rules.contains("#@"), var p = try? EgressPolicy.parse(rules) else { return nil }
        var changed = p.disableExpired(now: now)
        for i in p.rules.indices where p.rules[i].untilStop && !keep.contains(p.rules[i].text) {
            p.rules[i].enabled = false
            p.rules[i].untilStop = false
            changed = true
        }
        return changed ? p.serialize() : nil
    }

    /// A workspace's firewall rules as its profile.json has them now.
    static func savedRules(_ dir: URL) -> String? {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("profile.json")),
              mayHaveUntilStop(String(decoding: data, as: UTF8.self)),   // else nothing to sweep: skip the decode
              let p = try? { () -> JSONDecoder in
                  let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d   // as ProfileStore saves it
              }().decode(Profile.self, from: data) else { return nil }
        return p.egressRules
    }

    /// Worth parsing for an until-stop rule (the parser takes any case).
    static func mayHaveUntilStop(_ rules: String) -> Bool {
        rules.range(of: "#@until=stop", options: .caseInsensitive) != nil
    }

    /// The until-stop rules on in `rules`, by rule text.
    static func untilStopRules(_ rules: String) -> Set<String> {
        guard mayHaveUntilStop(rules), let p = try? EgressPolicy.parse(rules) else { return [] }
        return Set(p.rules.filter { $0.untilStop && $0.enabled }.map(\.text))
    }

    /// What the next boot keeps after a commit from `previous` to `new`:
    /// what it kept, and -- only when no VM of the workspace runs anywhere
    /// (`idle`) -- the until-stop rules this commit turned on; never one
    /// `new` no longer has on. A rule already on before (a crash leftover)
    /// isn't given by this commit.
    static func keptForNextBoot(_ kept: Set<String>, previous: String, new: String, idle: Bool) -> Set<String> {
        let now = untilStopRules(new)
        let given = idle ? now.subtracting(untilStopRules(previous)) : []
        return kept.union(given).intersection(now)
    }
}

/// A firewall commit's result: the rules changed, were already so, or
/// couldn't be changed (why).
enum FirewallCommitResult: Equatable {
    case changed, unchanged
    case failed(String)
    var succeeded: Bool { if case .failed = self { return false }; return true }
}
