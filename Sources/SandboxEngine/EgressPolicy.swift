import Foundation

/// Per-profile outbound-connection policy: a pf-style ruleset that governs which
/// TCP/UDP flows a VM may open, and — for HTTP(S) hosts that get MiTM'd — which
/// request methods are allowed. Evaluated at two layers that share this one
/// model: the L2 switch (by destination IP + DNS-snooped hostname, all protocols)
/// and the MiTM (by TLS SNI, and by HTTP method). Lives in SandboxEngine so both
/// layers can use it — AgentCoding (the MiTM) depends on SandboxEngine, not the
/// reverse.
///
/// Canonical serialization is pf-style text (one rule per line); the editor binds
/// to the structured form and mirrors it as text. See `parse` / `serialize`.
///
///     allow tcp api.github.com:443
///     allow web api.example.com GET,POST          # only these verbs reach the site
///     deny  web api.internal PUT,DELETE           # block these verbs, allow the rest
///     deny  udp any:53
///     deny  any 10.0.0.0/8
///     default deny
public struct EgressPolicy: Sendable, Equatable, Codable {
    public enum Action: String, Sendable, Equatable, Codable { case allow, deny }
    /// `web` is HTTP(S)-over-TCP — a proto whose rules can additionally restrict
    /// request methods. At the switch (L4) a `web` rule governs the TCP flow.
    public enum Proto: String, Sendable, Equatable, Codable { case tcp, udp, web, any }
    public enum DefaultAction: String, Sendable, Equatable, Codable { case allow, deny }

    /// What a matched flow is permitted to do at the connection layer.
    /// `splice` relays without terminating TLS (an OpenShell `tls: skip`
    /// endpoint) even for a host the MiTM would otherwise intercept.
    public enum Verdict: Sendable, Equatable { case allow, deny, mitm, splice }

    /// A rule target: any, a hostname (suffix-matched), or an IPv4 host/CIDR.
    public enum Target: Sendable, Equatable, Codable {
        case any
        /// `domain`, lowercased. `includeApex` distinguishes `example.com`
        /// (apex + subdomains) from `*.example.com` (subdomains only).
        case host(domain: String, includeApex: Bool)
        /// IPv4 network + mask, host byte order (a bare IP is /32).
        case cidr(net: UInt32, mask: UInt32)

        func matches(ip: UInt32?, hostnames: [String]) -> Bool {
            switch self {
            case .any:
                return true
            case .cidr(let net, let mask):
                // Proxy-layer callers (CONNECT 192.0.2.10:6443) pass no IP, only
                // the target as a hostname — an IP literal there is the address.
                // Canonical dotted decimal only (`parseIPv4`): any other
                // spelling is denied before rules are read (`verdict`).
                guard let ip = ip ?? hostnames.lazy.compactMap(EgressPolicy.parseIPv4).first
                else { return false }
                return (ip & mask) == (net & mask)
            case .host(let domain, let apex):
                // A fully qualified name (`evil.com.`) resolves like `evil.com`:
                // compared without its trailing dots, on both sides.
                let d = EgressPolicy.withoutTrailingDots(domain)
                for h in hostnames {
                    let l = EgressPolicy.withoutTrailingDots(h.lowercased())
                    if apex && l == d { return true }
                    if l.hasSuffix("." + d) { return true }
                }
                return false
            }
        }
    }

    /// `name` without the trailing dots of a fully qualified spelling.
    /// A host name as every policy decision compares it: lowercased, its
    /// trailing dots (a fully qualified `registry.npmjs.org.`) gone.
    public static func normalizedHost(_ host: String) -> String { withoutTrailingDots(host.lowercased()) }

    public static func withoutTrailingDots(_ name: String) -> String {
        var n = Substring(name)
        while n.hasSuffix(".") { n = n.dropLast() }
        return String(n)
    }

    /// A set of port ranges; empty means "any port".
    public struct PortSet: Sendable, Equatable, Codable {
        public var ranges: [ClosedRange<UInt16>]
        public init(_ ranges: [ClosedRange<UInt16>] = []) { self.ranges = ranges }
        public var isAny: Bool { ranges.isEmpty }
        public func contains(_ p: UInt16) -> Bool { ranges.isEmpty || ranges.contains { $0.contains(p) } }
    }

    /// The method list carried by a `web`-proto rule. The rule's `action`
    /// decides how it reads: with `allow` it's an allowlist (only these verbs
    /// pass), with `deny` a denylist (these verbs are blocked). `readOnly` is
    /// sugar for GET/HEAD/OPTIONS. A `web` rule with no list means all methods
    /// (allow) or none (deny).
    public enum MethodSpec: Sendable, Equatable, Codable {
        case readOnly              // GET / HEAD / OPTIONS
        case list([String])        // uppercased method names

        static let readMethods: Set<String> = ["GET", "HEAD", "OPTIONS"]
        /// Membership only — the allow/deny sense is applied by the rule.
        public func contains(_ method: String) -> Bool {
            let m = method.uppercased()
            switch self {
            case .readOnly:     return MethodSpec.readMethods.contains(m)
            case .list(let ms): return ms.contains(m)
            }
        }
    }

    public struct Rule: Sendable, Equatable, Codable {
        public var action: Action
        public var proto: Proto
        public var target: Target
        public var ports: PortSet
        public var methods: MethodSpec?   // only meaningful for a `.web` proto
        /// A switched-off rule stays in the list (serialized as `#@off …`, a
        /// comment to older parsers) but never matches.
        public var enabled: Bool
        /// A temporary rule: from this instant on it no longer matches (the
        /// evaluator checks the clock itself, so expiry is exact even before
        /// the host flips the rule off and saves it). Serialized as
        /// `#@until=<unix seconds>`.
        public var expiresAt: Date?
        /// A temporary rule that lasts until the workspace stops; the host turns
        /// it off when the workspace's VM goes away. Serialized `#@until=stop`.
        public var untilStop: Bool

        public init(action: Action, proto: Proto, target: Target,
                    ports: PortSet = PortSet(), methods: MethodSpec? = nil,
                    enabled: Bool = true, expiresAt: Date? = nil, untilStop: Bool = false) {
            self.action = action; self.proto = proto; self.target = target
            self.ports = ports; self.methods = methods
            self.enabled = enabled; self.expiresAt = expiresAt; self.untilStop = untilStop
        }

        private enum CodingKeys: String, CodingKey {
            case action, proto, target, ports, methods, enabled, expiresAt, untilStop
        }

        /// Rules encoded before on/off + expiry existed decode as enabled,
        /// permanent rules.
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            action = try c.decode(Action.self, forKey: .action)
            proto = try c.decode(Proto.self, forKey: .proto)
            target = try c.decode(Target.self, forKey: .target)
            ports = try c.decodeIfPresent(PortSet.self, forKey: .ports) ?? PortSet()
            methods = try c.decodeIfPresent(MethodSpec.self, forKey: .methods)
            enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
            expiresAt = try c.decodeIfPresent(Date.self, forKey: .expiresAt)
            untilStop = try c.decodeIfPresent(Bool.self, forKey: .untilStop) ?? false
        }

        /// Whether the rule takes part in evaluation at `now`: switched on and
        /// not past its expiry.
        public func isEffective(at now: Date) -> Bool {
            guard enabled else { return false }
            if let expiresAt, now >= expiresAt { return false }
            return true
        }

        /// A temporary (timed or until-stop) rule.
        public var isTemporary: Bool { expiresAt != nil || untilStop }

        /// The rule as one pf line WITHOUT its on/off state or expiry — what the
        /// rule does. Used as the rule's name in the Security Timeline and to
        /// find it again for quick actions (disable / remove).
        public var text: String {
            var parts: [String] = [action.rawValue, proto.rawValue,
                                    EgressPolicy.targetString(target, ports: ports)]
            if proto == .web, let m = methods { parts.append(EgressPolicy.methodsString(m)) }
            return parts.joined(separator: " ")
        }

        func matches(ip: UInt32?, hostnames: [String], proto: Proto, port: UInt16) -> Bool {
            protoMatches(proto) && ports.contains(port) && target.matches(ip: ip, hostnames: hostnames)
        }
        private func protoMatches(_ p: Proto) -> Bool {
            if self.proto == .any || p == .any { return true }
            if self.proto == p { return true }
            // `web` is HTTP(S)-over-TCP, so a web rule governs TCP flows (and a
            // TCP query resolves a web rule) — the switch's L4 (TCP) check and
            // the verb layer land on the same rule.
            return (self.proto == .web && p == .tcp) || (self.proto == .tcp && p == .web)
        }

        /// Whether `method` is permitted by this rule. Only a `.web` rule can
        /// forbid a method; `action` sets the sense of `methods` (allow =
        /// allowlist, deny = denylist). No list ⇒ all (allow) or none (deny).
        func methodAllowed(_ method: String) -> Bool {
            guard proto == .web else { return true }
            guard let methods else { return action == .allow }
            // Fail closed: a method the proxy couldn't parse ("?", empty) must
            // not slip past a deny-list rule — `deny web host POST` used to let
            // an unparsed POST through because "?" isn't in the list (B35).
            if action == .deny, method.isEmpty || method == "?" { return false }
            let inList = methods.contains(method)
            return action == .allow ? inList : !inList
        }
    }

    public var defaultAction: DefaultAction
    public var rules: [Rule]
    /// The workspace's "Log allowed connections" choice: true/false when it
    /// made one, nil = automatic (allowed connections are logged while a
    /// ruleset is in force). Not part of the pf text — a per-workspace
    /// setting carried alongside the rules to the switch and the proxy.
    public var logsAllowed: Bool? = nil

    /// An OpenShell sandbox policy that replaces the pf rules for this
    /// workspace. When set, `rules` / `defaultAction` are ignored: every
    /// connection verdict comes from it (default deny), and inspected requests
    /// are checked with `OpenShellPolicy.evaluateRequest` in the MiTM.
    public var openShell: OpenShellPolicy? {
        didSet { inspectedPorts = openShell?.inspectedPorts ?? [] }
    }

    /// OpenShell `binaries` are enforced: the workspace runs a strict sandbox
    /// whose root attestor reports each connection's executable. Rules then
    /// apply only to their listed binaries; a connection with no attested
    /// identity matches only Bromure's provider rules.
    public var enforceBinaries: Bool = false

    public init(defaultAction: DefaultAction = .allow, rules: [Rule] = []) {
        self.defaultAction = defaultAction
        self.rules = rules
    }

    public init(openShell: OpenShellPolicy) {
        self.defaultAction = .deny
        self.rules = []
        self.openShell = openShell
        self.inspectedPorts = openShell.inspectedPorts
    }

    /// Whether connections this policy allows are logged (see `logsAllowed`).
    public var reportsAllowed: Bool { logsAllowed ?? isActive }

    /// The all-allow policy — the non-breaking default for a profile with no
    /// rules configured.
    public static let allowAll = EgressPolicy(defaultAction: .allow, rules: [])

    public var isActive: Bool { openShell != nil || defaultAction == .deny || !rules.isEmpty }

    /// Whether a flow with no identifiable hostname at L4 should be handed to
    /// the MiTM (on an intercepted port) rather than decided at the switch:
    /// OpenShell rules are keyed by hostname, which the SNI / Host header
    /// supplies authoritatively once the flow reaches the MiTM.
    public var defersToInterception: Bool { openShell != nil }

    /// Where `policy.local` (the OpenShell policy advisor) lives inside a
    /// workspace: the guest maps the name to this reserved TEST-NET-1 address,
    /// the switch always diverts :80 to it into the interception layer, and
    /// the MiTM answers it itself. Never routed anywhere.
    public static let advisorAddress: UInt32 = (192 << 24) | (0 << 16) | (2 << 8) | 254
    public static let advisorAddressString = "192.0.2.254"

    /// TCP ports beyond 80/443 whose flows must reach the interception layer:
    /// OpenShell applies its L7 rules (and middlewares) on any port, so every
    /// port of an inspected endpoint is diverted. Plain L4 endpoints are left
    /// on the native path (a server-speaks-first protocol would stall behind a
    /// client-first peek).
    /// (Cached: the switch reads it per packet.)
    public private(set) var inspectedPorts: Set<UInt16> = []

    /// Whether an address-level deny on this TCP port should be handed to the
    /// interception layer, which re-decides with the TLS SNI / HTTP Host.
    /// Only when some endpoint names a hostname on this port can that change
    /// the verdict; otherwise the deny is final and the connect is refused at
    /// the SYN, as OpenShell fails the connect instead of accepting it.
    public func defersToInterception(port: UInt16) -> Bool {
        openShell?.hostnameEndpointCovers(port: port) ?? false
    }

    // MARK: - Temporary rules

    /// The soonest expiry among switched-on timed rules (nil: none).
    public var nextExpiry: Date? {
        rules.filter(\.enabled).compactMap(\.expiresAt).min()
    }

    /// Switch off every timed rule whose expiry has passed (clearing the
    /// expiry). True when anything changed.
    @discardableResult
    public mutating func disableExpired(now: Date) -> Bool {
        var changed = false
        for i in rules.indices {
            if let e = rules[i].expiresAt, now >= e {
                if rules[i].enabled { rules[i].enabled = false }
                rules[i].expiresAt = nil
                changed = true
            }
        }
        return changed
    }

    /// Switch off every "until the workspace stops" rule — the workspace
    /// stopped. True when anything changed.
    @discardableResult
    public mutating func disableUntilStop() -> Bool {
        var changed = false
        for i in rules.indices where rules[i].untilStop {
            rules[i].enabled = false
            rules[i].untilStop = false
            changed = true
        }
        return changed
    }

    /// `text` with expired rules (and, when `workspaceStopped`, until-stop
    /// rules) switched off, or nil when nothing needs to change (or the text
    /// doesn't parse — never rewrite what the user is still fixing).
    public static func sweeping(_ text: String, now: Date, workspaceStopped: Bool) -> String? {
        guard text.contains("#@"), var p = try? parse(text) else { return nil }
        var changed = p.disableExpired(now: now)
        if workspaceStopped { changed = p.disableUntilStop() || changed }
        return changed ? p.serialize() : nil
    }

    /// A timed rule's expiry `seconds` from `now`, on a whole second (the text
    /// form stores seconds, so the in-memory and saved rule compare equal).
    public static func expiry(in seconds: TimeInterval, from now: Date = Date()) -> Date {
        Date(timeIntervalSince1970: (now.timeIntervalSince1970 + seconds).rounded(.down))
    }

    // MARK: - Evaluation

    /// The first rule that matches this flow (proto/target/port), or nil to fall
    /// back to `defaultAction`. Method is not considered here — the L4 and SNI
    /// layers match by flow; the verb layer applies `methods` to the same rule.
    /// Switched-off and expired rules are skipped.
    public func firstMatch(ip: UInt32?, hostnames: [String], proto: Proto, port: UInt16,
                           now: Date = Date()) -> Rule? {
        rules.first {
            $0.isEffective(at: now) && $0.matches(ip: ip, hostnames: hostnames, proto: proto, port: port)
        }
    }

    /// Connection-layer verdict: `.deny` = drop/close; `.mitm` = a `web` rule
    /// forces MiTM (overriding passthrough); `.allow` = permit (normal MiTM-vs-
    /// passthrough logic still applies at the SNI layer). Used by both the switch
    /// (IP/snoop) and the MiTM (SNI).
    /// Why the binary-identity gate refused a connection `exe` opened that
    /// the policy otherwise allows: the rule that matched lists no binaries
    /// (under the strict sandbox it then applies to no program, as in
    /// OpenShell), or doesn't list this one. nil when binaries aren't
    /// enforced, or the policy denies the destination anyway.
    public func identityDenialReason(hostnames: [String], ip: UInt32?, port: UInt16, exe: String) -> String? {
        guard enforceBinaries, let openShell else { return nil }
        let hosts = hostnames.isEmpty ? (ip.map { [Self.ipv4String($0)] } ?? []) : hostnames
        guard case .allow(let key, _, _) = openShell.evaluateConnect(hostnames: hosts, ip: ip, port: port),
              let rule = openShell.networkPolicies.first(where: { $0.key == key }), !rule.isManaged else { return nil }
        return rule.binaries.isEmpty
            ? "rule `\(key)` lists no binaries, so with the strict sandbox it applies to no program (\(exe) included)"
            : "rule `\(key)` doesn't list \(exe) in its binaries (the strict sandbox enforces them)"
    }

    public func verdict(ip: UInt32?, hostnames: [String], proto: Proto, port: UInt16,
                        identity: OpenShellPolicy.BinaryIdentity? = nil,
                        now: Date = Date()) -> Verdict {
        // No resolved address (a proxy's CONNECT or Host): a target the
        // resolver reads as an IPv4 address spelled any other way than
        // a.b.c.d — 167772163, 10.1, 0x0a.1.2.3, 010.1.2.3, ::ffff:10.0.0.1 —
        // dials an address the rules never saw (no CIDR matched it: a `deny
        // 10.0.0.0/8` under `default allow` let it through), or, read
        // differently by the dialer, another one than the rule matched.
        if ip == nil, hostnames.contains(where: Self.isNonCanonicalIPv4Literal) { return .deny }
        if let openShell {
            // OpenShell endpoints are TCP-only: any other transport is denied.
            guard proto != .udp else { return .deny }
            // A connection straight to an address (no hostname known for it)
            // is a connection to that IP literal: an endpoint whose host is
            // that literal matches, as in OpenShell.
            let hosts = hostnames.isEmpty ? (ip.map { [Self.ipv4String($0)] } ?? []) : hostnames
            switch openShell.evaluateConnect(hostnames: hosts, ip: ip, port: port,
                                             identity: identity, enforceBinaries: enforceBinaries) {
            case .deny: return .deny
            case .allow(_, let inspect, let tlsSkip):
                return tlsSkip ? .splice : (inspect ? .mitm : .allow)
            }
        }
        guard let rule = firstMatch(ip: ip, hostnames: hostnames, proto: proto, port: port, now: now) else {
            return defaultAction == .deny ? .deny : .allow
        }
        switch rule.action {
        case .allow:
            // A `web` allow forces MiTM so the verb layer can see the request.
            return rule.proto == .web ? .mitm : .allow
        case .deny:
            // `deny web host M,N` blocks only those verbs, so the connection is
            // allowed + MiTM'd to inspect the method. A blanket web deny (no
            // list) or any non-web deny drops the flow.
            if rule.proto == .web, rule.methods != nil { return .mitm }
            return .deny
        }
    }

    /// Whether an HTTP `method` to this host is allowed. Resolves the same
    /// first-matching rule as the connection layer; only a `.web` rule can
    /// forbid a method (allow-list or deny-list per its action). Everything
    /// else permits — connection deny is handled at the connection layer.
    public func permitsMethod(hostnames: [String], port: UInt16, method: String,
                              now: Date = Date()) -> Bool {
        // OpenShell request rules are evaluated on the full request (method,
        // path, query) by `OpenShellPolicy.evaluateRequest`, not here.
        if openShell != nil { return true }
        guard let rule = firstMatch(ip: nil, hostnames: hostnames, proto: .tcp, port: port, now: now) else { return true }
        return rule.methodAllowed(method)
    }
}

// MARK: - pf-style parsing / serialization

extension EgressPolicy {
    public struct ParseError: Error, Equatable { public let line: Int; public let message: String }

    /// Parse the pf-style text into a structured policy. Unknown/blank lines and
    /// `#` comments are skipped; the first `ParseError` aborts (callers surface
    /// `line`/`message` in the editor). Absent `default` ⇒ `.allow`.
    ///
    /// `strict`: an `#@until=` that's neither `stop` nor a Unix time in
    /// range is an error -- what the editor and an incoming edit check.
    /// Enforcement reads saved rules leniently (an unparseable ruleset
    /// would fall back to allowing everything): such a time is clamped
    /// into range, and a word there is ignored, as before.
    public static func parse(_ text: String, strict: Bool = false) throws -> EgressPolicy {
        var rules: [Rule] = []
        var def: DefaultAction = .allow
        for (i, raw) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let ann = annotations(of: String(raw))
            let line = String(ann.body.prefix(while: { $0 != "#" }))
            let toks = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            if toks.isEmpty { continue }
            let ln = i + 1
            if strict, let bad = ann.badExpiry {
                throw ParseError(line: ln, message: "bad time limit '#@until=\(bad)' (a Unix time, or 'stop')")
            }

            if toks[0].lowercased() == "default" {
                // Only rules can be switched off; a `#@off default …` is just
                // a comment.
                if !ann.enabled { continue }
                guard toks.count == 2, let d = DefaultAction(rawValue: toks[1].lowercased()) else {
                    throw ParseError(line: ln, message: "expected 'default allow' or 'default deny'")
                }
                def = d
                continue
            }

            guard let action = Action(rawValue: toks[0].lowercased()) else {
                throw ParseError(line: ln, message: "unknown action '\(toks[0])' (allow / deny)")
            }
            // Optional proto: token[1] is a proto keyword, else it's the target.
            var idx = 1
            var proto: Proto = .any
            if idx < toks.count, let p = Proto(rawValue: toks[idx].lowercased()) {
                proto = p; idx += 1
            }
            guard idx < toks.count else {
                throw ParseError(line: ln, message: "missing target host / IP / CIDR")
            }
            let (target, ports) = try parseTarget(toks[idx], line: ln)
            idx += 1

            var methods: MethodSpec?
            if idx < toks.count {
                guard proto == .web else {
                    throw ParseError(line: ln, message: "HTTP methods apply only to 'web' rules")
                }
                methods = try parseMethods(Array(toks[idx...]), line: ln)
            }
            // A time limit that isn't a number, either way the safe one: an
            // allow has run out, a deny stays.
            let notANumber = ann.badExpiry.flatMap { Double($0) }?.isNaN == true
            let expiresAt = ann.expiresAt
                ?? (notANumber && action == .allow ? Date(timeIntervalSince1970: 0) : nil)
            rules.append(Rule(action: action, proto: proto, target: target, ports: ports, methods: methods,
                              enabled: ann.enabled, expiresAt: expiresAt, untilStop: ann.untilStop))
        }
        return EgressPolicy(defaultAction: def, rules: rules)
    }

    /// Canonical pf text for the ruleset (round-trips through `parse`).
    public func serialize() -> String {
        var out = rules.map { Self.annotate($0.text, enabled: $0.enabled,
                                            expiresAt: $0.expiresAt, untilStop: $0.untilStop) }
        out.append("default \(defaultAction.rawValue)")
        return out.joined(separator: "\n")
    }

    // MARK: on/off + expiry annotations
    //
    // Kept inside comments so the text stays plain pf for anything that reads
    // it, and an older parser degrades safely: a switched-off rule
    // (`#@off allow …`) is a comment there, i.e. still off; an expiry
    // (`allow … #@until=1760000000`, `#@until=stop`) is an ignored comment.

    /// The latest expiry a rule can carry (9999-12-31T23:59:59Z): past it a
    /// time is clamped. Far inside `Int`, so writing one never traps.
    public static let maxExpiry: TimeInterval = 253_402_300_799

    /// A Unix time from an `#@until=` value, or nil when it isn't one in
    /// range (0 ... `maxExpiry`, finite).
    static func expiry(fromAnnotation v: Substring) -> TimeInterval? {
        guard let secs = Double(v), secs.isFinite, secs >= 0, secs <= maxExpiry else { return nil }
        return secs
    }

    /// `t` as whole seconds within 0 ... `maxExpiry`: a time outside it
    /// (or not a number) can't trap the conversion to `Int`. Not a number
    /// reads as long past -- an expired rule, the safe side.
    static func annotationSeconds(_ t: TimeInterval) -> Int {
        guard !t.isNaN else { return 0 }
        return Int(min(max(t, 0), maxExpiry).rounded(.down))
    }

    /// Split a raw line into its rule text and the Bromure annotations.
    /// `badExpiry`: an `#@until=` value that isn't `stop` or a Unix time in
    /// range (a number outside it is clamped into `expiresAt`).
    static func annotations(of raw: String) -> (body: String, enabled: Bool, expiresAt: Date?, untilStop: Bool,
                                                 badExpiry: String?) {
        var body = raw
        var enabled = true
        let lead = raw.drop(while: { $0 == " " || $0 == "\t" })
        if lead.hasPrefix("#@off") {
            let rest = lead.dropFirst(5)
            if rest.isEmpty || rest.first == " " || rest.first == "\t" {
                enabled = false
                body = String(rest)
            }
        }
        var expiresAt: Date?
        var untilStop = false
        var badExpiry: String?
        if let hash = body.firstIndex(of: "#") {
            let comment = body[body.index(after: hash)...]
            if comment.hasPrefix("@") {
                for tok in comment.dropFirst().split(whereSeparator: { $0 == " " || $0 == "\t" }) {
                    let t = tok.lowercased()
                    guard t.hasPrefix("until=") else { continue }   // unknown: forward-compatible
                    let v = t.dropFirst(6)
                    if v == "stop" { untilStop = true }
                    else if let secs = expiry(fromAnnotation: v) { expiresAt = Date(timeIntervalSince1970: secs) }
                    else {
                        badExpiry = String(v)
                        // A number out of range: clamped, not dropped -- a
                        // huge one still ends, a negative one is past. Not a
                        // number: no time at all (`parse` decides by action).
                        if let secs = Double(v), !secs.isNaN {
                            expiresAt = Date(timeIntervalSince1970: TimeInterval(annotationSeconds(secs)))
                        }
                    }
                }
            }
        }
        return (body, enabled, expiresAt, untilStop, badExpiry)
    }

    /// A rule line (`code`, no comment) with its on/off state and expiry.
    static func annotate(_ code: String, enabled: Bool, expiresAt: Date?, untilStop: Bool) -> String {
        var line = code
        if untilStop {
            line += " #@until=stop"
        } else if let expiresAt {
            line += " #@until=\(annotationSeconds(expiresAt.timeIntervalSince1970))"
        }
        return enabled ? line : "#@off " + line
    }

    // MARK: parse helpers

    private static func parseTarget(_ token: String, line: Int) throws -> (Target, PortSet) {
        // Split host-part from an optional :ports suffix (IPv4/CIDR carry no
        // ':', so `10.0.0.0/8:636` is a CIDR with ports — the form
        // `targetString` serializes).
        var hostPart = token
        var ports = PortSet()
        if let colon = token.lastIndex(of: ":") {
            hostPart = String(token[..<colon])
            ports = try parsePorts(String(token[token.index(after: colon)...]), line: line)
        }
        let target: Target
        let lp = hostPart.lowercased()
        if lp == "any" || lp == "*" {
            target = .any
        } else if hostPart.contains("/") {
            target = try parseCIDR(hostPart, line: line)
        } else if let ip = parseRuleIPv4(hostPart) {
            target = .cidr(net: ip, mask: 0xFFFF_FFFF)          // bare IP = /32
        } else if lp.hasPrefix("*.") {
            target = .host(domain: String(lp.dropFirst(2)), includeApex: false)
        } else {
            target = .host(domain: lp, includeApex: true)
        }
        return (target, ports)
    }

    private static func parsePorts(_ s: String, line: Int) throws -> PortSet {
        let t = s.lowercased()
        if t.isEmpty || t == "*" || t == "any" { return PortSet() }   // any port
        var ranges: [ClosedRange<UInt16>] = []
        for part in s.split(separator: ",") {
            let bits = part.split(separator: "-", maxSplits: 1)
            if bits.count == 2, let lo = UInt16(bits[0]), let hi = UInt16(bits[1]), lo <= hi {
                ranges.append(lo...hi)
            } else if bits.count == 1, let p = UInt16(bits[0]) {
                ranges.append(p...p)
            } else {
                throw ParseError(line: line, message: "bad port '\(part)'")
            }
        }
        return PortSet(ranges)
    }

    private static func parseMethods(_ toks: [String], line: Int) throws -> MethodSpec {
        // Accept a bare comma list (GET,POST), the `read-only` shorthand, or a
        // legacy `methods GET,POST` form.
        var parts = toks
        if parts.first?.lowercased() == "methods" { parts = Array(parts.dropFirst()) }
        if parts.count == 1, parts[0].lowercased() == "read-only" { return .readOnly }
        let list = parts.joined()
            .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).uppercased() }
            .filter { !$0.isEmpty }
        guard !list.isEmpty else {
            throw ParseError(line: line, message: "expected HTTP methods (e.g. GET,POST) or 'read-only'")
        }
        for m in list where !m.allSatisfy({ $0.isLetter }) {
            throw ParseError(line: line, message: "bad HTTP method '\(m)'")
        }
        return .list(list)
    }

    private static func parseCIDR(_ s: String, line: Int) throws -> Target {
        let parts = s.split(separator: "/")
        guard parts.count == 2, let ip = parseRuleIPv4(String(parts[0])),
              let bits = UInt8(parts[1]), bits <= 32 else {
            throw ParseError(line: line, message: "bad CIDR '\(s)'")
        }
        let mask: UInt32 = bits == 0 ? 0 : (0xFFFF_FFFF << (32 - UInt32(bits)))
        return .cidr(net: ip, mask: mask)
    }

    /// Public dotted-quad parser for callers outside SandboxEngine.
    public static func parseIPv4Address(_ s: String) -> UInt32? { parseIPv4(s) }

    /// Canonical dotted decimal only: four octets, each 0–255 in decimal
    /// digits, no leading zero. "010" read as 10 here is 8 to an inet_aton
    /// reader — the policy and the dialer must agree on the address.
    public static func parseIPv4(_ s: String) -> UInt32? {
        let octets = s.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4 else { return nil }
        var v: UInt32 = 0
        for o in octets {
            guard !o.isEmpty, o.count <= 3, o.allSatisfy({ $0 >= "0" && $0 <= "9" }),
                  o.count == 1 || o.first != "0",
                  let n = UInt16(o), n <= 255 else { return nil }
            v = (v << 8) | UInt32(n)
        }
        return v
    }

    /// An address in a rule, as it always read: decimal octets, a leading zero
    /// allowed ("010.0.0.0/8" is 10.0.0.0/8). Never an error — a document
    /// that fails to parse enforces nothing at all. (A flow's target is
    /// matched canonical-only: `parseIPv4`.)
    static func parseRuleIPv4(_ s: String) -> UInt32? {
        let octets = s.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4 else { return nil }
        var v: UInt32 = 0
        for o in octets {
            guard let n = UInt16(o), n <= 255 else { return nil }
            v = (v << 8) | UInt32(n)
        }
        return v
    }

    /// A target the system reads as an IPv4 address without asking DNS, but
    /// not spelled as canonical a.b.c.d: what getaddrinfo or inet_aton take
    /// as a number (hex, octal, a single integer, a short form), or an IPv6
    /// literal carrying an IPv4 address (::ffff:a.b.c.d, ::a.b.c.d).
    /// An IPv6 authority comes bracketed (`CONNECT [::ffff:10.0.0.1]:443`)
    /// and is dialed unbracketed: the brackets are looked through.
    public static func isNonCanonicalIPv4Literal(_ target: String) -> Bool {
        var host = target
        if host.hasPrefix("["), host.hasSuffix("]"), host.count > 2 {
            host = String(host.dropFirst().dropLast())
        }
        guard parseIPv4(host) == nil, !host.isEmpty else { return false }
        var a = in_addr()
        if inet_aton(host, &a) != 0 { return true }
        var hints = addrinfo()
        hints.ai_flags = AI_NUMERICHOST
        hints.ai_family = AF_UNSPEC
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &res) == 0, let r = res else { return false }
        defer { freeaddrinfo(res) }
        switch r.pointee.ai_family {
        case AF_INET:
            return true
        case AF_INET6:
            let b = r.pointee.ai_addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { p in
                withUnsafeBytes(of: p.pointee.sin6_addr) { Array($0) }
            }
            let zero10 = b[0..<10].allSatisfy { $0 == 0 }
            let mapped = zero10 && b[10] == 0xFF && b[11] == 0xFF
            // ::a.b.c.d (deprecated IPv4-compatible) — not :: or ::1.
            let compatible = zero10 && b[10] == 0 && b[11] == 0 && b[12..<16].contains { $0 != 0 }
                && !(b[12] == 0 && b[13] == 0 && b[14] == 0)
            return mapped || compatible
        default:
            return false
        }
    }

    // MARK: serialize helpers

    public static func ipv4String(_ v: UInt32) -> String {
        "\((v >> 24) & 0xFF).\((v >> 16) & 0xFF).\((v >> 8) & 0xFF).\(v & 0xFF)"
    }

    static func targetString(_ t: Target, ports: PortSet) -> String {
        let host: String
        switch t {
        case .any: host = "any"
        case .host(let d, let apex): host = apex ? d : "*.\(d)"
        case .cidr(let net, let mask):
            let bits = mask == 0 ? 0 : 32 - mask.trailingZeroBitCount
            host = bits == 32 ? ipv4String(net) : "\(ipv4String(net))/\(bits)"
        }
        guard !ports.isAny else { return host }
        let p = ports.ranges.map { $0.lowerBound == $0.upperBound ? "\($0.lowerBound)" : "\($0.lowerBound)-\($0.upperBound)" }
            .joined(separator: ",")
        return "\(host):\(p)"
    }

    static func methodsString(_ m: MethodSpec) -> String {
        switch m {
        case .readOnly:     return "read-only"
        case .list(let ms): return ms.joined(separator: ",")
        }
    }
}

// MARK: - Editor bridge (structured rows ⇄ pf text, for the table UI)

extension EgressPolicy {
    /// One rule as free-text fields the table binds to. `methods` is `read-only`,
    /// a bare comma list (`GET,POST`), or empty.
    public struct EditRow: Identifiable, Equatable, Sendable {
        public var id = UUID()
        public var action: String
        public var proto: String
        public var host: String
        public var ports: String
        public var methods: String
        /// Off rows are kept (as `#@off …`) but never match.
        public var enabled: Bool
        /// A timed row's expiry (nil: permanent).
        public var expiresAt: Date?
        /// A row that lasts until the workspace stops.
        public var untilStop: Bool
        public init(action: String = "allow", proto: String = "tcp", host: String = "any",
                    ports: String = "", methods: String = "",
                    enabled: Bool = true, expiresAt: Date? = nil, untilStop: Bool = false) {
            self.action = action; self.proto = proto; self.host = host
            self.ports = ports; self.methods = methods
            self.enabled = enabled; self.expiresAt = expiresAt; self.untilStop = untilStop
        }
    }

    public func editRows() -> [EditRow] {
        rules.map { r in
            let host: String
            switch r.target {
            case .any: host = "any"
            case .host(let d, let apex): host = apex ? d : "*.\(d)"
            case .cidr(let net, let mask):
                let bits = mask == 0 ? 0 : 32 - mask.trailingZeroBitCount
                host = bits == 32 ? Self.ipv4String(net) : "\(Self.ipv4String(net))/\(bits)"
            }
            let ports = r.ports.isAny ? "" : r.ports.ranges
                .map { $0.lowerBound == $0.upperBound ? "\($0.lowerBound)" : "\($0.lowerBound)-\($0.upperBound)" }
                .joined(separator: ",")
            let methods: String
            switch r.methods {
            case .readOnly?:       methods = "read-only"
            case .list(let ms)?:   methods = ms.joined(separator: ",")
            case nil:              methods = ""
            }
            return EditRow(action: r.action.rawValue, proto: r.proto.rawValue,
                           host: host, ports: ports, methods: methods,
                           enabled: r.enabled, expiresAt: r.expiresAt, untilStop: r.untilStop)
        }
    }

    /// Assemble a pf ruleset from editor rows + default posture. The result is
    /// what gets stored and re-parsed — a round-trip through `parse`.
    public static func pfText(rows: [EditRow], defaultAllow: Bool) -> String {
        var lines = rows.compactMap { row -> String? in
            let host = row.host.trimmingCharacters(in: .whitespaces)
            guard !host.isEmpty else { return nil }
            let proto = row.proto.trimmingCharacters(in: .whitespaces).isEmpty ? "any" : row.proto
            var parts = [row.action, proto]
            let ports = row.ports.trimmingCharacters(in: .whitespaces)
            let anyPort = ports.isEmpty || ports.lowercased() == "any" || ports == "*"
            parts.append(anyPort ? host : "\(host):\(ports)")
            let m = row.methods.trimmingCharacters(in: .whitespaces)
            if proto == "web", !m.isEmpty {
                parts.append(m)   // bare list or read-only — parseMethods handles both
            }
            return annotate(parts.joined(separator: " "), enabled: row.enabled,
                            expiresAt: row.expiresAt, untilStop: row.untilStop)
        }
        lines.append("default \(defaultAllow ? "allow" : "deny")")
        return lines.joined(separator: "\n")
    }

    /// The default posture parsed from pf text (for the editor's toggle).
    public static func defaultAllow(from text: String) -> Bool {
        ((try? parse(text))?.defaultAction ?? .allow) == .allow
    }
}
