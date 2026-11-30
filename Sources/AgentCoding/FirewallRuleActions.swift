import AppKit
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

/// One firewall editor's live edits (issue #48): each valid change to the
/// rule table is committed at once — saved and in force on the running
/// workspace, its timer armed — as a Guardrails grant is, instead of waiting
/// for Save (a test meant Save, closing the window, reopening; and a timed
/// rule extended in the table still expired on the old, saved clock).
/// Closing the editor without saving puts back the rules it opened with,
/// with what changed elsewhere meanwhile (a timeline quick action, an
/// expiry) carried over, and nothing that expired since brought back.
@MainActor final class FirewallLiveEdit {
    /// Commit rules: persist and apply. True when they're in force.
    typealias Commit = (String) -> Bool

    let profileID: UUID
    private let commit: Commit
    /// What closing without saving puts back.
    private(set) var restore: String
    /// The last rules this editor put in force; nil: none yet.
    private(set) var applied: String?
    /// Every text this editor committed: their change notices (which may
    /// arrive after a later edit) are its own, not changes made elsewhere.
    private var ownCommits: Set<String> = []
    private var finished = false
    /// A save is on its way (a fat client's: its document reaches the host
    /// after the live commits already sent): no more edits go out, and a
    /// close meanwhile reverts only if the save fails.
    private var saving = false
    private var revertIfSaveFails = false
    /// The table's latest text: if the save fails with the editor still
    /// open, what it shows goes in force (through the usual settle).
    private var latest: String?
    var isSaving: Bool { saving }
    private var observer: NSObjectProtocol?
    /// Typing settles first: a host half typed isn't put in force.
    private let settle: TimeInterval
    private var pending: DispatchWorkItem?

    init(profileID: UUID, opening: String, settle: TimeInterval = 0.4,
         commit: @escaping Commit, observeChanges: Bool = true) {
        self.profileID = profileID
        self.restore = opening
        self.settle = settle
        self.commit = commit
        guard observeChanges else { return }
        observer = NotificationCenter.default.addObserver(
            forName: .bromureFirewallRulesChanged, object: profileID, queue: .main) { [weak self] note in
            guard let new = note.userInfo?["rules"] as? String else { return }
            let previous = note.userInfo?["previous"] as? String
            MainActor.assumeIsolated { self?.changedElsewhere(previous: previous, new: new) }
        }
    }

    deinit { observer.map(NotificationCenter.default.removeObserver) }

    /// The table changed: in force once the typing settles, when it parses
    /// (a half-typed rule waits for the next keystroke).
    func edited(_ text: String) {
        guard !finished else { return }
        latest = text
        guard !saving else { return }
        pending?.cancel()
        pending = nil
        guard settle > 0 else { apply(text); return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.apply(text) }
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + settle, execute: work)
    }

    private func apply(_ text: String) {
        pending = nil
        guard !finished, !saving, text != (applied ?? restore),
              (try? EgressPolicy.parse(text, strict: true)) != nil else { return }
        // Marked first: the host may announce the change before returning.
        ownCommits.insert(text)
        if commit(text) { applied = text }
    }

    /// The rules changed by another path while the editor is open: carried
    /// into what a cancel restores. Our own commits come back here too.
    func changedElsewhere(previous: String?, new: String) {
        guard !finished, !ownCommits.contains(new) else { return }
        if let previous {
            // The restore point already had it, or takes it rule by rule;
            // unmergeable, the newest rules in force are the safer ones.
            restore = FirewallRuleActions.merge(external: previous, new, into: restore) ?? new
        } else {
            restore = new
        }
    }

    /// Save pressed: the saved document carries the latest rules, so the
    /// edit still settling is dropped and nothing more is sent after it.
    func beginSave() {
        pending?.cancel()
        pending = nil
        saving = true
    }

    /// The save failed (the editor stays open): edits go live again, and a
    /// close that came meanwhile reverts now.
    func saveFailed() {
        saving = false
        if revertIfSaveFails { revertIfSaveFails = false; revert(); return }
        // Still open: what the table shows goes in force, after the same
        // settle a keystroke gets (a half-typed host isn't frozen in).
        if let latest { edited(latest) }
    }

    /// Saved: the edits stay. A Save writes the editor as it was at the
    /// click — for every field, the rules too; the window then closes.
    func keep() {
        pending?.cancel()
        saving = false
        finished = true
    }

    /// Closed without saving: the opening rules (plus changes made
    /// elsewhere) back in force — nothing to do when no edit was applied.
    func revert(now: Date = Date()) {
        guard !finished else { return }
        // Closed while its save is on its way: the save decides.
        if saving { revertIfSaveFails = true; return }
        pending?.cancel()
        finished = true
        guard let applied else { return }
        let back = EgressPolicy.sweeping(restore, now: now, workspaceStopped: false) ?? restore
        if back != applied { _ = commit(back) }
    }
}

/// The expiry sweep's timers (an extension can't hold stored properties).
@MainActor private enum FirewallSweep {
    static var timer: Timer?
    /// One-shot at the soonest timed rule's expiry, so the rule is switched
    /// off — and the connections it allowed are cut — at that instant, not
    /// up to a sweep interval later.
    static var expiryTimer: Timer?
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

extension ACAppDelegate {

    /// Push a workspace's outbound rules to its running VM: the switch port
    /// (L4, every frame — see `VMNetSwitch.setEgressPolicy`) and the MiTM
    /// (SNI / CONNECT / HTTP-verb layers read it per connection). No restart.
    func applyLiveFirewall(for profile: Profile, sandbox: UbuntuSandboxVM?) {
        mitmEngine?.setGuardrailsConfig(Self.makeGuardrailsConfig(for: profile), for: profile.id)
        sandbox?.applyEgressPolicy(profile.resolvedEgressPolicy)
    }

    /// Apply a quick edit to a workspace's rules: save, push live to the
    /// running VM, tell an open editor. Whether the edit holds now: made, or
    /// already so (an Allow whose rule is there); false when it couldn't be
    /// made or saved.
    @MainActor @discardableResult
    func applyFirewallEdit(_ edit: FirewallRuleActions.Edit, profileID: UUID) -> Bool {
        applyFirewallEditResult(edit, profileID: profileID).succeeded
    }

    /// The edit applied to the workspace's rules as they are now, and saved.
    /// A failure says why: a fat client's drawer must not show an Allow that
    /// installed nothing (Finding: "Remote firewall drawer reports failed
    /// edits as successful").
    @MainActor
    func applyFirewallEditResult(_ edit: FirewallRuleActions.Edit, profileID: UUID) -> FirewallCommitResult {
        guard let p = profiles.first(where: { $0.id == profileID }) else { return .failed("unknown workspace") }
        switch FirewallRuleActions.outcome(edit, to: p.egressRules) {
        case .changed(let text): return commitFirewallRulesResult(text, profileID: profileID)
        case .unchanged:         return .unchanged
        case .failed(let why):   return .failed(why)
        }
    }

    /// Persist `text` as a workspace's rules and apply it live. True when
    /// they changed.
    @MainActor @discardableResult
    func commitFirewallRules(_ text: String, profileID: UUID) -> Bool {
        commitFirewallRulesResult(text, profileID: profileID) == .changed
    }

    @MainActor @discardableResult
    func commitFirewallRulesResult(_ text: String, profileID: UUID) -> FirewallCommitResult {
        guard var p = profiles.first(where: { $0.id == profileID }) else { return .failed("unknown workspace") }
        guard p.egressRules != text else { return .unchanged }
        let previous = p.egressRules
        p.egressRules = text
        // Given while no VM of it runs anywhere: an until-stop rule is for
        // the next boot. Not while the other process has it open -- that
        // VM's rule ends with it, or with the next boot if it crashed. On
        // disk BEFORE the rules (under the grants' lock): the other
        // process's launch reading these rules finds their grant.
        let dir = store.profileDirectory(for: p)
        let saved: Bool
        // No lock, no edit: the other process may be reading and replacing
        // these very files.
        do { saved = try NextBootGrants.locked(dir) {
            let idle = runningSessions[profileID] == nil && !diskInUse(profileID)
                && !WorkspaceLease.heldElsewhere(profileID, dir: dir)
            let before = NextBootGrants.read(dir)
            let kept = UntilStopRules.keptForNextBoot(before, previous: previous, new: text, idle: idle)
            // A grant this edit gives is on disk before its rule, or the
            // rule isn't saved (`NextBootGrants.record`).
            guard NextBootGrants.record(kept, was: before, dir) else {
                NSLog("[bromure-ac] firewall: rules for \(p.name) not saved: couldn't record their next-boot grant")
                return false
            }
            do { try store.update(p) } catch {
                NSLog("[bromure-ac] firewall: couldn't save rules for \(p.name): \(error)")
                if kept != before, !NextBootGrants.write(before, dir) {
                    NSLog("[bromure-ac] firewall: couldn't restore \(p.name)'s next-boot grants")
                }
                return false
            }
            return true
        } } catch {
            NSLog("[bromure-ac] firewall: rules for \(p.name) not saved: \(error)")
            return .failed("couldn't lock the workspace's firewall rules")
        }
        guard saved else { return .failed("couldn't save the workspace's firewall rules") }
        if let i = profiles.firstIndex(where: { $0.id == profileID }) { profiles[i] = p }
        // Running: switch port + MiTM now. Only the rules are patched into the
        // session's and pane's copies (those are launch-time, model-overlaid
        // profiles), so a later editor save diffs against what's in force —
        // nothing else is re-applied (no terminal re-theme, no env refresh).
        let session = runningSessions[profileID]
        let pane = pane(for: profileID)
        session?.profile.egressRules = text
        pane?.profile.egressRules = text
        if session != nil || pane != nil {
            applyLiveFirewall(for: p, sandbox: session?.sandbox ?? pane?.sandbox)
        }
        // `previous` lets an open editor with unsaved edits merge the change
        // into them rule by rule instead of dropping them.
        NotificationCenter.default.post(name: .bromureFirewallRulesChanged, object: profileID,
                                        userInfo: ["rules": text, "previous": previous])
        scheduleNextFirewallExpiry()
        return .changed
    }

    /// (Re)arm the one-shot timer for the soonest timed-rule expiry across
    /// workspaces. The evaluators already ignore an expired rule on their own;
    /// this makes the host switch it off at that instant, which re-checks the
    /// open connections it allowed (`MitmEngine.setGuardrailsConfig`).
    @MainActor func scheduleNextFirewallExpiry(now: Date = Date()) {
        FirewallSweep.expiryTimer?.invalidate()
        FirewallSweep.expiryTimer = nil
        let next = profiles.lazy.filter { $0.egressRules.contains("#@until=") }
            .compactMap { (try? EgressPolicy.parse($0.egressRules))?.nextExpiry }
            .min()
        guard let next else { return }
        let t = Timer(fire: max(next, now).addingTimeInterval(0.2), interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.sweepFirewallRules() }
        }
        t.tolerance = 0.3
        RunLoop.main.add(t, forMode: .common)
        FirewallSweep.expiryTimer = t
    }

    /// Start the periodic sweep that switches off expired temporary rules and
    /// saves them. Enforcement doesn't wait for it — the evaluator ignores an
    /// expired rule the moment it expires — so this only keeps the saved text,
    /// the editor and the timeline honest. (The previous run's "until the
    /// workspace stops" rules end at launch and at each boot: `UntilStopRules`.)
    @MainActor func startFirewallExpirySweep() {
        guard FirewallSweep.timer == nil else { return }
        let t = Timer(timeInterval: 15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sweepFirewallRules() }
        }
        t.tolerance = 3
        RunLoop.main.add(t, forMode: .common)
        FirewallSweep.timer = t
    }

    @MainActor func sweepFirewallRules(now: Date = Date()) {
        for p in profiles where p.egressRules.contains("#@") {
            if let text = EgressPolicy.sweeping(p.egressRules, now: now, workspaceStopped: false) {
                commitFirewallRules(text, profileID: p.id)
            }
        }
        // A timed rule saved from the editor arms its expiry timer here.
        scheduleNextFirewallExpiry(now: now)
    }

    /// `profiles` was reassigned: for each workspace whose rules differ from
    /// `old`, re-arm the expiry timer (a timed rule saved by the CLI or the
    /// editor gets its instant switch-off too) and tell observers.
    @MainActor func firewallProfilesChanged(from old: [Profile]) {
        let before = Dictionary(old.map { ($0.id, $0.egressRules) }, uniquingKeysWith: { a, _ in a })
        let changed = profiles.filter { before[$0.id] != $0.egressRules }.map(\.id)
        guard !changed.isEmpty else { return }
        scheduleNextFirewallExpiry()
        for id in changed {
            NotificationCenter.default.post(name: .bromureFirewallPolicyChanged, object: id)
        }
    }

    /// Wire the firewall's proxy-route cut to the guest: reset agentd's bridge
    /// socket for that connection (see `HTTPMitmConnection.cutForFirewall`).
    @MainActor func installFirewallGuestAbort() {
        EgressConnectionRegistry.shared.guestAbort = { [weak self] pid, port, done in
            Task { @MainActor in
                defer { done() }
                _ = try? await self?.guestJSONRequest(
                    profileID: pid, request: ["bridge_abort": ["port": Int(port)], "timeout": 5])
            }
        }
    }

    /// At launch, synchronously, before any workspace can boot: the "until
    /// the workspace stops" rules the last run left on (a crash, a forced
    /// quit) end -- but a workspace's the other live Bromure process has
    /// open (`UntilStopRules.atLaunch`).
    /// A rule given while the workspace was stopped, for its next boot,
    /// stays: the grant is on disk (`NextBootGrants`), whichever process gave it.
    @MainActor func endPreviousRunUntilStopRules() {
        for p in profiles {
            let dir = store.profileDirectory(for: p)
            // No lock: this workspace's sweep waits for its boot, which
            // ends what's left on regardless (`endStaleUntilStopRules`).
            do { try NextBootGrants.locked(dir) {
                // The rules as saved now, not as loaded a moment ago: a grant
                // the other process saved since is in them, and the commit
                // below must not write the copy without it back.
                var rules = p.egressRules
                if let fresh = UntilStopRules.savedRules(dir), fresh != rules,
                   let i = profiles.firstIndex(where: { $0.id == p.id }) {
                    profiles[i].egressRules = fresh
                    rules = fresh
                }
                guard UntilStopRules.mayHaveUntilStop(rules) else { return }
                let elsewhere = WorkspaceLease.heldElsewhere(p.id, dir: dir)
                if let text = UntilStopRules.atLaunch(rules, heldElsewhere: elsewhere,
                                                      keep: NextBootGrants.read(dir)) {
                    commitFirewallRules(text, profileID: p.id)
                }
            } } catch {
                NSLog("[bromure-ac] firewall: launch sweep of \(p.name) deferred to its boot: \(error)")
            }
        }
    }

    /// A boot holding the workspace's lease: an until-stop rule left on by
    /// a VM that's gone ends, in the saved rules and in `profile` (what the
    /// boot applies) -- unless it was given for this boot.
    ///
    /// Throws, changing nothing, and the boot is refused: `LockFailed` when
    /// the grants' lock can't be taken (which rules this boot may keep can't
    /// be known then, nor the outcome saved without racing the other
    /// process); `ConsumeFailed` when the grants can't be taken off disk
    /// (kept for this boot and left there, they'd be honored again by a
    /// launch or boot after a crash).
    @MainActor func endStaleUntilStopRules(booting profile: inout Profile) throws {
        let dir = store.profileDirectory(for: profile)
        let id = profile.id
        let keep: Set<String> = try NextBootGrants.locked(dir) {
            let keep = NextBootGrants.read(dir)
            // This boot takes them, first: one that can't, doesn't boot.
            try NextBootGrants.consume(dir)
            // (That commit gives nothing -- it turns no until-stop rule on.)
            if let saved = profiles.first(where: { $0.id == id }),
               let text = UntilStopRules.atBoot(saved.egressRules, keep: keep) {
                commitFirewallRules(text, profileID: id)
            }
            return keep
        }
        if let text = UntilStopRules.atBoot(profile.egressRules, keep: keep) {
            NSLog("[bromure-ac] firewall: '\(profile.name)' boots: until-stop rules a gone VM left on end")
            profile.egressRules = text
        }
    }

    /// The workspace stopped: its "until the workspace stops" rules end.
    @MainActor func endUntilStopFirewallRules(for profileID: UUID) {
        guard let p = profiles.first(where: { $0.id == profileID }) else { return }
        let dir = store.profileDirectory(for: p)
        do { try NextBootGrants.locked(dir) {
            // Left on disk, they name rules this sweep ends; a boot that
            // can't consume them is refused (`endStaleUntilStopRules`).
            if !NextBootGrants.write([], dir) {
                NSLog("[bromure-ac] firewall: couldn't drop \(p.name)'s next-boot grants at its stop")
            }
            if let text = EgressPolicy.sweeping(p.egressRules, now: Date(), workspaceStopped: true) {
                commitFirewallRules(text, profileID: profileID)
            }
        } } catch {
            // Left on in the saved rules, but no VM runs them: its next boot
            // (or launch) ends them.
            NSLog("[bromure-ac] firewall: until-stop rules of \(p.name) end at its next boot: \(error)")
        }
    }
}

/// One open workspace settings window and its live firewall edit. However
/// the window closes — Save, Cancel, the close button, its host going away —
/// the session ends: unsaved edits go back (a save's `keep` came first) and
/// `onGone` drops the owner's reference, so the next open builds a new
/// editor from the rules now in force with a new live edit. A window kept
/// after the close button showed the reverted edits as in force, its live
/// edit finished and deaf to further edits (CWE-670).
@MainActor final class SettingsWindowSession {
    let window: NSWindow
    let live: FirewallLiveEdit?
    private var observer: NSObjectProtocol?
    private var onGone: ((SettingsWindowSession) -> Void)?

    init(window: NSWindow, live: FirewallLiveEdit?, onGone: @escaping (SettingsWindowSession) -> Void) {
        self.window = window
        self.live = live
        self.onGone = onGone
        observer = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    /// Closes the window, ending the session.
    func close() {
        end()
        window.close()
    }

    var hasEnded: Bool { onGone == nil }

    private func end() {
        guard let gone = onGone else { return }
        onGone = nil
        observer.map(NotificationCenter.default.removeObserver)
        observer = nil
        live?.revert()
        gone(self)
    }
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

/// A firewall commit's result: the rules changed, were already so, or
/// couldn't be changed (why).
enum FirewallCommitResult: Equatable {
    case changed, unchanged
    case failed(String)
    var succeeded: Bool { if case .failed = self { return false }; return true }
}
