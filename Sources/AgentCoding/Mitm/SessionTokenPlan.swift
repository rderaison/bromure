import Foundation
import Crypto

/// Built once per session launch from a Profile's saved tokens. Pairs
/// every real token with a freshly-minted fake — the real values stay
/// on the host (fed to MitmEngine.swapper); the fakes get written into
/// the VM's env vars + .git-credentials. The VM never holds a real
/// secret in any file or env var.
public struct SessionTokenPlan: Sendable {
    public struct Entry: Sendable {
        public let realValue: String
        public let fakeValue: String
        public let purpose: Purpose
        /// Stable consent ID for the source credential. nil = the
        /// credential isn't gated. Multiple entries may share the
        /// same ID (e.g. a docker registry's primary + auth-realm
        /// rows both come from the same registry credential).
        public let consentCredentialID: String?
        /// Display name shown in the consent prompt.
        public let consentDisplayName: String
        /// Request-path selectors the swap is limited to (empty = any path).
        public var pathScopes: [String] = []
        /// The configured endpoint's URL, for a credential that has one: what
        /// says whether it may go out over plain HTTP.
        public var endpointURL: String?
        public init(realValue: String, fakeValue: String, purpose: Purpose,
                    consentCredentialID: String? = nil,
                    consentDisplayName: String = "",
                    pathScopes: [String] = [], endpointURL: String? = nil) {
            self.realValue = realValue
            self.fakeValue = fakeValue
            self.purpose = purpose
            self.consentCredentialID = consentCredentialID
            self.consentDisplayName = consentDisplayName
            self.pathScopes = pathScopes
            self.endpointURL = endpointURL
        }
    }

    public enum Purpose: Sendable {
        /// ANTHROPIC_API_KEY env var — Claude Code reads this.
        case anthropicAPIKey
        /// OPENAI_API_KEY env var — Codex reads this.
        case openaiAPIKey
        /// XAI_API_KEY env var — Grok Build reads this. Swapped on the wire
        /// to api.x.ai (OpenAI-style `Authorization: Bearer`).
        case xaiAPIKey
        /// MOONSHOT_API_KEY env var + the `[providers.kimi]` api_key the
        /// kimi.toml block writes — Kimi Code (open-platform auth) sends it
        /// as `Authorization: Bearer` to api.moonshot.ai.
        case moonshotAPIKey
        /// META_API_KEY env var — Muse Code reads it first, ahead of any
        /// stored key or sign-in, and sends it as `Authorization: Bearer` to
        /// api.meta.ai, the only host it's swapped on.
        case metaAPIKey
        /// omp's provider API key. omp is provider-agnostic, so the swap host
        /// is carried on the purpose (the selected `ompProvider`'s host, or a
        /// `custom` OpenAI-compatible base URL's host). Distinct from the
        /// single-provider purposes so `fakeForOmp()` is unambiguous even when
        /// a Claude/OpenAI/… tool is also configured in the same profile.
        case ompAPIKey(host: String)
        /// Hermes Agent's provider API key: like omp's, the host is the
        /// provider it's switched to (or a custom base URL's host). Its own
        /// purpose, so omp and Hermes on different providers each get theirs.
        case hermesAPIKey(host: String)
        /// Amazon Bedrock API key — AWS_BEARER_TOKEN_BEDROCK in Claude Code's
        /// settings env; sent as `Authorization: Bearer` to that region's
        /// bedrock-runtime host, which is the only host the swap applies to.
        case bedrockAPIKey(region: String)
        /// A gateway's API key Claude Code sends as `Authorization: Bearer`
        /// (ANTHROPIC_AUTH_TOKEN) to that host — OpenRouter's Anthropic-
        /// compatible endpoint. Swapped on the gateway host only.
        case cloudAPIKey(host: String)
        /// HTTPS git credential. Materialized in ~/.git-credentials and
        /// the gh / glab configs.
        case gitHTTPS(host: String, username: String)
        /// User-defined entry from the editor's Advanced section.
        /// `envVarName` may be empty (then nothing is exported and the
        /// user copy-pastes the fake from the welcome banner).
        case manual(name: String, envVarName: String, hostFilter: String)
        /// DigitalOcean PAT. Injected as DIGITALOCEAN_ACCESS_TOKEN env
        /// + ~/.config/doctl/config.yaml in the VM.
        case digitalOcean
        /// Linear personal API key. Injected as LINEAR_API_KEY env in
        /// the VM; swapped on requests to linear.app (the GraphQL API at
        /// api.linear.app and the MCP server at mcp.linear.app).
        case linear
        /// Twilio API credential. The realValue / fakeValue are either the
        /// naked secret (exported as TWILIO_AUTH_TOKEN) or the full
        /// `base64("<SID>:<secret>")` Basic blob. Swapped on api.twilio.com.
        case twilio
        /// Container-registry Basic auth. The realValue / fakeValue are
        /// the full `base64("<user>:<password>")` strings — that's what
        /// docker writes in `~/.docker/config.json` and sends as
        /// `Authorization: Basic <…>`. host is the registry hostname.
        case dockerRegistry(host: String, username: String)
        /// MCP server bearer token. The real token never reaches the VM;
        /// a fake is injected into the MCP config and the MITM proxy
        /// swaps it for the real value on the wire.
        case mcpBearer(serverName: String, envVarName: String, host: String)
        /// HTTPS-database secret (Mongo Data API / ClickHouse / Elastic).
        /// The fake is injected under the user-named `envVars`; the swap
        /// rewrites it to the real value on requests to `host`. `isPrimary`
        /// marks the raw-secret entry (the one whose fake is exported as an
        /// env var) vs. an auxiliary blob entry (Basic auth base64) that is
        /// swapped on the wire only.
        case httpDatabase(host: String, endpointID: String,
                          envVars: [String], isPrimary: Bool)
    }

    public var entries: [Entry]

    /// The Postgres / MySQL servers the database proxy brokers this session,
    /// each with the fake password the guest holds.
    public var wireDatabaseRoutes: [WireDatabaseRoute] = []
    /// `[(envVar, url)]`: connection URLs carrying the fake password, for the
    /// wire credentials that name a URL variable.
    public var wireDatabaseURLExports: [(String, String)] = []

    /// Set when this is a Claude **subscription**-mode session and a shared
    /// subscription credential is registered: the bogus `ANTHROPIC_API_KEY`
    /// exported into the guest. Unlike `entries`, this carries NO real secret
    /// and is deliberately kept out of `tokenMap()` — the proxy recognizes it
    /// via the store's bogus-key registry and injects a live OAuth Bearer token
    /// pulled from the host store instead of doing a static fake→real swap.
    public var claudeSubscriptionBogusKey: String?
    /// Claude on the host-kept subscription WITH its account features: the
    /// stand-in `~/.claude/.credentials.json` (see `ClaudeStandIn`) to write
    /// instead of exporting `claudeSubscriptionBogusKey`. Nil = API-key mode.
    public var claudeOAuthStandIn: Data?

    public init(entries: [Entry] = [], claudeSubscriptionBogusKey: String? = nil) {
        self.entries = entries
        self.claudeSubscriptionBogusKey = claudeSubscriptionBogusKey
    }

    /// Deterministic bogus `ANTHROPIC_API_KEY` for a subscription session.
    /// Per-profile (so concurrent sessions get distinct keys and the registry
    /// stays unambiguous) and stable in `(salt, profileID)` so Claude Code
    /// never sees the key rotate. Valid Anthropic `sk-ant-api03-…` shape with a
    /// `brm-` marker so the proxy can tell it apart from a real user key.
    public static func claudeSubscriptionBogusKey(salt: Data, profileID: UUID) -> String {
        deriveFake(prefix: "sk-ant-api03-brm-",
                   real: "claude-subscription:\(profileID.uuidString)",
                   salt: salt)
    }

    /// Build the proxy's swap map. Each entry becomes one fake→real
    /// replacement, scoped to the host the real token belongs to (so a
    /// stray fake leaking to a third-party host is left alone, not
    /// quietly rewritten with the wrong value). Not on iOS: Bromure Remote
    /// shares this file without the proxy's TokenSwap.
#if os(macOS) || os(Linux) || os(Windows)
    public func tokenMap() -> TokenMap {
        let mapped = entries.map { e in
            TokenMap.Entry(
                fake: e.fakeValue,
                real: e.realValue,
                host: hostScope(for: e.purpose),
                // Database creds can ride in the JSON/SQL body (Mongo Data API
                // payloads, ClickHouse POST bodies), so sweep the body too.
                body: bodyScan(for: e.purpose),
                consentCredentialID: e.consentCredentialID,
                consentDisplayName: e.consentCredentialID != nil
                    ? e.consentDisplayName : nil,
                paths: e.pathScopes,
                cleartext: cleartext(for: e)
            )
        }
        return TokenMap(entries: mapped)
    }

    private func cleartext(for e: Entry) -> TokenMap.Entry.Cleartext {
        if let url = e.endpointURL { return .of(url: url) }
        // A Postgres / MySQL server's scope is host:port, but no HTTP goes there.
        if case .httpDatabase(let h, _, _, _) = e.purpose,
           wireDatabaseRoutes.contains(where: { h == $0.scope }) { return .never }
        return .byScope
    }
#endif

    private func bodyScan(for purpose: Purpose) -> Bool {
        if case .httpDatabase = purpose { return true }
        return false
    }

    /// Look up a fake token to use in place of a tool's real API key.
    public func fakeForAnthropic() -> String? {
        for e in entries {
            if case .anthropicAPIKey = e.purpose { return e.fakeValue }
        }
        return nil
    }

    public func fakeForOpenAI() -> String? {
        for e in entries {
            if case .openaiAPIKey = e.purpose { return e.fakeValue }
        }
        return nil
    }

    public func fakeForXAI() -> String? {
        for e in entries {
            if case .xaiAPIKey = e.purpose { return e.fakeValue }
        }
        return nil
    }

    public func fakeForKimi() -> String? {
        for e in entries {
            if case .moonshotAPIKey = e.purpose { return e.fakeValue }
        }
        return nil
    }

    public func fakeForMeta() -> String? {
        for e in entries {
            if case .metaAPIKey = e.purpose { return e.fakeValue }
        }
        return nil
    }

    public func fakeForOmp() -> String? {
        for e in entries {
            if case .ompAPIKey = e.purpose { return e.fakeValue }
        }
        return nil
    }

    public func fakeForHermes() -> String? {
        for e in entries {
            if case .hermesAPIKey = e.purpose { return e.fakeValue }
        }
        return nil
    }

    /// Fake gateway key for `host` (Claude Code's ANTHROPIC_AUTH_TOKEN).
    public func fakeForCloud(host: String) -> String? {
        for e in entries {
            if case .cloudAPIKey(let h) = e.purpose, h == host { return e.fakeValue }
        }
        return nil
    }

    /// Fake Bedrock API key for Claude Code's AWS_BEARER_TOKEN_BEDROCK.
    public func fakeForBedrock() -> String? {
        for e in entries {
            if case .bedrockAPIKey = e.purpose { return e.fakeValue }
        }
        return nil
    }

    /// Fake to embed into ~/.git-credentials for the matching host.
    public func fakeForGitHTTPS(host: String, username: String) -> String? {
        for e in entries {
            if case .gitHTTPS(let h, let u) = e.purpose,
               h == host, u == username {
                return e.fakeValue
            }
        }
        return nil
    }

    /// Every host scope a credential in this plan is injected on (a domain,
    /// matched exact-or-subdomain). Feeds the OpenShell provider layer: a
    /// destination Bromure injects a credential for must stay reachable.
    public var credentialHostScopes: [String] {
        entries.compactMap { e in
            // A Postgres / MySQL server's scope is host:port, not a domain:
            // `wireDatabaseRoutes` carries it with its port.
            if case .httpDatabase(let h, _, _, _) = e.purpose,
               wireDatabaseRoutes.contains(where: { h == $0.scope }) { return nil }
            return hostScope(for: e.purpose)?.lowercased()
        }
    }

    private func hostScope(for purpose: Purpose) -> String? {
        switch purpose {
        case .anthropicAPIKey:        return "anthropic.com"
        case .openaiAPIKey:           return "openai.com"
        case .xaiAPIKey:              return "x.ai"
        case .moonshotAPIKey:         return "moonshot.ai"
        case .metaAPIKey:             return MuseCode.apiHost
        case .ompAPIKey(let host):    return host.isEmpty ? nil : host
        case .hermesAPIKey(let host): return host.isEmpty ? nil : host
        case .bedrockAPIKey(let region): return Bedrock.runtimeHost(region: region)
        case .cloudAPIKey(let host):  return host.isEmpty ? nil : host
        case .gitHTTPS(let host, _):  return host
        case .manual(_, _, let host): return host.isEmpty ? nil : host
        case .digitalOcean:           return "digitalocean.com"
        case .linear:                 return "linear.app"
        case .twilio:                 return "twilio.com"
        case .dockerRegistry(let host, _): return host
        case .mcpBearer(_, _, let host): return host.isEmpty ? nil : host
        case .httpDatabase(let host, _, _, _): return host.isEmpty ? nil : host
        }
    }

    /// `[(envVar, fake)]` for every database endpoint's primary secret, so
    /// SessionDisk can export the fakes under the user-named variables.
    public var httpDatabaseEnvExports: [(String, String)] {
        var out: [(String, String)] = []
        var seen = Set<String>()
        for e in entries {
            if case .httpDatabase(_, _, let envVars, let isPrimary) = e.purpose,
               isPrimary {
                // One export per name, the first endpoint's (as with the
                // connection URLs): a later one would override it.
                for v in envVars where !v.isEmpty && seen.insert(v).inserted { out.append((v, e.fakeValue)) }
            }
        }
        return out
    }

    /// Look up the fake base64 auth blob for a given (host, username)
    /// pair so Profile.prepareHomeDirectory can write it into the VM's
    /// ~/.docker/config.json. Returns nil if no docker entry matches.
    public func fakeForDockerRegistry(host: String, username: String) -> String? {
        for e in entries {
            if case .dockerRegistry(let h, let u) = e.purpose,
               h == host, u == username {
                return e.fakeValue
            }
        }
        return nil
    }

    /// Hardcoded list of cloud registries whose distribution-spec auth
    /// challenge points at a different hostname than the registry
    /// itself. Each docker-registry credential gets a duplicate swap
    /// entry per realm, so the Basic-auth check on the realm host
    /// substitutes correctly.
    static func dockerAuthRealms(for host: String) -> [String] {
        let h = host.lowercased().trimmingCharacters(in: .whitespaces)
        switch h {
        case "registry.digitalocean.com":
            return ["api.digitalocean.com"]
        case "docker.io", "registry-1.docker.io", "index.docker.io":
            return ["auth.docker.io"]
        case "public.ecr.aws":
            return ["public.ecr.aws"]
        default:
            return []
        }
    }

    /// Fake to expose to the VM as DIGITALOCEAN_ACCESS_TOKEN and in
    /// ~/.config/doctl/config.yaml. nil = no DO token configured.
    public func fakeForDigitalOcean() -> String? {
        for e in entries {
            if case .digitalOcean = e.purpose { return e.fakeValue }
        }
        return nil
    }

    /// Fake to expose to the VM as LINEAR_API_KEY. nil = no Linear key
    /// configured.
    public func fakeForLinear() -> String? {
        for e in entries {
            if case .linear = e.purpose { return e.fakeValue }
        }
        return nil
    }

    /// Fake Twilio secret to export as TWILIO_AUTH_TOKEN. Returns the FIRST
    /// twilio entry's fake, which is the naked-secret entry (appended before
    /// the base64 blob below).
    public func fakeForTwilio() -> String? {
        for e in entries {
            if case .twilio = e.purpose { return e.fakeValue }
        }
        return nil
    }

    /// MCP bearer token entries keyed by server name. SessionDisk uses
    /// this to inject fake tokens into the MCP config files.
    public var mcpBearerFakes: [(serverName: String, envVarName: String, fake: String)] {
        var out: [(String, String, String)] = []
        for e in entries {
            if case .mcpBearer(let name, let envVar, _) = e.purpose {
                out.append((name, envVar, e.fakeValue))
            }
        }
        return out
    }

    /// Manual entries that have an env var name set, formatted as
    /// `[(envName, fake)]` for SessionDisk to materialize in the meta
    /// share's manual_tokens.env file.
    public var manualEnvExports: [(String, String)] {
        var out: [(String, String)] = []
        for e in entries {
            if case .manual(_, let envName, _) = e.purpose, !envName.isEmpty {
                out.append((envName, e.fakeValue))
            }
        }
        return out + aliasExports
    }

    /// Extra `(envName, fake)` exports for manual tokens' `envVarAliases`.
    public var aliasExports: [(String, String)] = []

    /// All manual entries with their (display name, env var, fake)
    /// triple. Used for the welcome message so the user knows which
    /// fakes are live in the VM.
    public var manualEntries: [(name: String, envVarName: String, fake: String)] {
        var out: [(String, String, String)] = []
        for e in entries {
            if case .manual(let name, let envName, _) = e.purpose {
                out.append((name, envName, e.fakeValue))
            }
        }
        return out
    }
}

public extension Profile {
    /// Build the swap plan for this session. Pure function of
    /// `(profile state, salt)` — same inputs always produce the same
    /// fakes, so Claude Code's "API key fingerprint changed" warning
    /// stays quiet across launches. Rotating either the real value
    /// (user pasted a new key) or the salt (user deleted
    /// `~/Library/Application Support/BromureAC/fake-salt.bin`) is the
    /// only way fakes change.
    func makeTokenPlan(salt: Data, claudeSubscriptionAvailable: Bool = false) -> SessionTokenPlan {
        var entries: [SessionTokenPlan.Entry] = []
        var aliasExports: [(String, String)] = []

        // Claude Code through Amazon Bedrock with a Bedrock API key: the key
        // rides on the Claude spec (`.bedrock` auth + apiKey) and is swapped
        // on that region's bedrock-runtime host only. SigV4 Bedrock has no
        // key — the AWS resigner handles it.
        if let claude = allToolSpecs.first(where: { $0.tool == .claude && $0.authMode == .bedrock }),
           let raw = claude.apiKey {
            let real = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !real.isEmpty {
                let region = Bedrock.region(credential: nil, workspaceRegion: awsCredentials.region)
                entries.append(.init(
                    realValue: real,
                    fakeValue: SessionTokenPlan.deriveFake(prefix: "bedrock-brm-", real: real, salt: salt),
                    purpose: .bedrockAPIKey(region: region),
                    consentCredentialID: nil,
                    consentDisplayName: "Amazon Bedrock API key"))
            }
        }

        // Primary tool API key gating: the primary tool's flag lives
        // on Profile (apiKeyRequiresApproval); each entry in
        // additionalTools carries its own `requireApproval`.
        for spec in allToolSpecs where spec.authMode == .token {
            guard let raw = spec.apiKey else { continue }
            let real = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if real.isEmpty { continue }
            let isPrimary = (spec.tool == self.tool)
            let gated = isPrimary ? apiKeyRequiresApproval : spec.requireApproval
            let consentID: String? = gated
                ? ConsentCredentialID.primaryToolAPIKey(tool: spec.tool.rawValue)
                : nil
            let displayName = "\(spec.tool.displayName) API key"
            switch spec.tool {
            case .claude:
                if let base = claudeGatewayBaseURL, let host = URL(string: base)?.host {
                    // Gateway key: scoped to the gateway, never to anthropic.com.
                    entries.append(.init(
                        realValue: real,
                        fakeValue: SessionTokenPlan.deriveFake(prefix: "sk-or-v1-brm-",
                                                               real: real, salt: salt),
                        purpose: .cloudAPIKey(host: host),
                        consentCredentialID: consentID,
                        consentDisplayName: "\(host) API key"))
                    continue
                }
                entries.append(.init(
                    realValue: real,
                    fakeValue: SessionTokenPlan.deriveFake(prefix: "sk-ant-api03-brm-",
                                                           real: real, salt: salt),
                    purpose: .anthropicAPIKey,
                    consentCredentialID: consentID,
                    consentDisplayName: displayName))
            case .codex:
                entries.append(.init(
                    realValue: real,
                    fakeValue: SessionTokenPlan.deriveFake(prefix: "sk-brm-",
                                                           real: real, salt: salt),
                    purpose: .openaiAPIKey,
                    consentCredentialID: consentID,
                    consentDisplayName: displayName))
            case .grok:
                // xAI keys are `xai-…`; keep the prefix so grok-cli accepts
                // the fake's shape. The swap rule (purpose .xaiAPIKey →
                // host x.ai) replaces it with the real key on requests to
                // api.x.ai, so the VM only ever holds the fake.
                entries.append(.init(
                    realValue: real,
                    fakeValue: SessionTokenPlan.deriveFake(prefix: "xai-brm-",
                                                           real: real, salt: salt),
                    purpose: .xaiAPIKey,
                    consentCredentialID: consentID,
                    consentDisplayName: displayName))
            case .kimi:
                // Moonshot keys are `sk-…`; keep an sk-shaped prefix so the
                // kimi CLI accepts the fake, with the -brm- marker for the
                // proxy's own recognition. Swapped on requests to
                // api.moonshot.ai (purpose .moonshotAPIKey → host moonshot.ai).
                entries.append(.init(
                    realValue: real,
                    fakeValue: SessionTokenPlan.deriveFake(prefix: "sk-kimi-brm-",
                                                           real: real, salt: salt),
                    purpose: .moonshotAPIKey,
                    consentCredentialID: consentID,
                    consentDisplayName: displayName))
            case .muse:
                // Muse Code takes any non-empty key. Swapped on requests to
                // api.meta.ai only (purpose .metaAPIKey), so the VM only
                // ever holds the fake.
                entries.append(.init(
                    realValue: real,
                    fakeValue: SessionTokenPlan.deriveFake(prefix: "meta-brm-",
                                                           real: real, salt: salt),
                    purpose: .metaAPIKey,
                    consentCredentialID: consentID,
                    consentDisplayName: displayName))
            case .omp, .hermes:
                // omp / Hermes read the key from its provider's env var and send it to
                // that provider's host; the fake is swapped for the real one on
                // that host only. Fake prefix mimics the provider's key shape so
                // omp accepts it.
                let prov = spec.effectiveOmpProvider
                let host = prov == .custom
                    ? (URL(string: spec.ompBaseURL ?? "")?.host ?? "")
                    : prov.apiHost
                // `custom` without a base URL can't be host-scoped — skip the
                // swap (the real key falls through to the env). The UI requires
                // a base URL for `custom`, so this is a misconfiguration guard.
                guard !host.isEmpty else { continue }
                let prefix: String
                switch prov {
                case .anthropic:        prefix = "sk-ant-api03-brm-"
                case .xai:              prefix = "xai-brm-"
                // .nous never gets here: no key, no host (the guard above).
                case .openai, .zai, .custom, .nous: prefix = "sk-brm-"
                }
                entries.append(.init(
                    realValue: real,
                    fakeValue: SessionTokenPlan.deriveFake(prefix: prefix,
                                                           real: real, salt: salt),
                    purpose: spec.tool == .hermes ? .hermesAPIKey(host: host) : .ompAPIKey(host: host),
                    consentCredentialID: consentID,
                    consentDisplayName: displayName,
                    endpointURL: prov == .custom ? spec.ompBaseURL : nil))
            }
        }

        // omp's other providers: each key swapped on its own host only.
        for extra in ompExtraProviders where !extra.apiKey.isEmpty {
            guard let host = extra.host, !host.isEmpty,
                  !entries.contains(where: { e in
                      if case .cloudAPIKey(let h) = e.purpose { return h == host && e.realValue == extra.apiKey }
                      return false
                  })
            else { continue }
            let prefix: String
            switch extra.provider {
            case .anthropic: prefix = "sk-ant-api03-brm-"
            case .xai:       prefix = "xai-brm-"
            default:         prefix = "sk-brm-"
            }
            entries.append(.init(
                realValue: extra.apiKey,
                fakeValue: SessionTokenPlan.deriveFake(prefix: prefix, real: extra.apiKey, salt: salt),
                purpose: .cloudAPIKey(host: host),
                consentCredentialID: nil,
                consentDisplayName: "\(extra.provider.displayName) API key",
                endpointURL: extra.baseURL))
        }

        for entry in manualTokens where entry.isUsable {
            let real = entry.realValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if real.isEmpty { continue }
            let consentID: String? = entry.requireApproval
                ? ConsentCredentialID.manualToken(entry.id) : nil
            let fake = SessionTokenPlan.deriveFake(prefix: "brm_", real: real, salt: salt)
            // One token may authenticate to several hosts: fan out to one plan
            // entry per scope, all sharing the same real/fake pair. The env var
            // is exported only once (by the first entry) so the guest doesn't
            // see a duplicated export.
            for (i, host) in entry.effectiveHostScopes.enumerated() {
                entries.append(.init(
                    realValue: real,
                    fakeValue: fake,
                    purpose: .manual(name: entry.name,
                                     envVarName: i == 0 ? entry.envVarName : "",
                                     hostFilter: host),
                    consentCredentialID: consentID,
                    consentDisplayName: entry.name.isEmpty
                        ? "manual token" : "“\(entry.name)” token",
                    pathScopes: entry.pathFilters))
            }
            for alias in entry.envVarAliases where !alias.isEmpty && alias != entry.envVarName {
                aliasExports.append((alias, fake))
            }
        }

        // MCP server bearer tokens.
        for server in mcpServers where server.enabled && server.transport == .http {
            let real = server.bearerToken.trimmingCharacters(in: .whitespacesAndNewlines)
            if real.isEmpty { continue }
            let host = server.urlHost ?? ""
            entries.append(.init(
                realValue: real,
                fakeValue: SessionTokenPlan.deriveFake(prefix: "brm-mcp_",
                                                         real: real, salt: salt),
                purpose: .mcpBearer(serverName: server.name,
                                    envVarName: server.bearerTokenEnvVar,
                                    host: host),
                consentCredentialID: nil,
                consentDisplayName: "\u{201c}\(server.name)\u{201d} MCP token",
                endpointURL: server.url))
        }

        // DigitalOcean PAT.
        let doRaw = digitalOceanToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if !doRaw.isEmpty {
            let doFake = SessionTokenPlan.deriveFake(prefix: "dop_v1_",
                                                      real: doRaw, salt: salt,
                                                      targetLength: 64)
            let doConsentID: String? = digitalOceanTokenRequiresApproval
                ? ConsentCredentialID.digitalOcean() : nil
            let doDisplay = "DigitalOcean PAT"
            entries.append(.init(
                realValue: doRaw,
                // Real DO PATs are 64 chars — `dop_v1_<hex>`.
                // Match the prefix + length so client validators
                // (doctl, terraform-provider-digitalocean) accept.
                fakeValue: doFake,
                purpose: .digitalOcean,
                consentCredentialID: doConsentID,
                consentDisplayName: doDisplay))
            // `doctl registry login` / `docker login -u $TOKEN -p $TOKEN
            // registry.digitalocean.com` wraps the PAT in HTTP Basic
            // auth — the wire form is `Authorization: Basic
            // base64("<token>:<token>")`. The naked-token swap above
            // can't see through the base64 transform, so add an
            // explicit pair for the encoded blob. Scope tracks the
            // .digitalOcean entry (digitalocean.com).
            let realB64 = Data("\(doRaw):\(doRaw)".utf8).base64EncodedString()
            let fakeB64 = Data("\(doFake):\(doFake)".utf8).base64EncodedString()
            entries.append(.init(
                realValue: realB64,
                fakeValue: fakeB64,
                purpose: .digitalOcean,
                consentCredentialID: doConsentID,
                consentDisplayName: doDisplay))
        }

        // Linear personal API key.
        let linRaw = linearToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if !linRaw.isEmpty {
            let linConsentID: String? = linearTokenRequiresApproval
                ? ConsentCredentialID.linear() : nil
            entries.append(.init(
                realValue: linRaw,
                // Real Linear keys are `lin_api_` + 40 chars; match the
                // shape so client-side validators accept the fake.
                fakeValue: SessionTokenPlan.deriveFake(prefix: "lin_api_",
                                                       real: linRaw, salt: salt,
                                                       targetLength: 48),
                purpose: .linear,
                consentCredentialID: linConsentID,
                consentDisplayName: "Linear API key"))
        }

        // Twilio API credential (Account/API-key SID + secret). The SID is
        // identity (it rides in the request URL path), so it never swaps; only
        // the secret is faked. Twilio auth is HTTP Basic —
        // `Authorization: Basic base64("<SID>:<secret>")` — so, like
        // DigitalOcean, register BOTH the naked-secret swap (covers an SDK that
        // sends TWILIO_AUTH_TOKEN unencoded) AND the pre-encoded base64 blob
        // (the wire form the naked swap can't see through). The naked entry is
        // appended first so `fakeForTwilio()` returns it for the env export.
        if twilioCredential.isUsable {
            let sid = twilioCredential.sid.trimmingCharacters(in: .whitespacesAndNewlines)
            let realSecret = twilioCredential.secret.trimmingCharacters(in: .whitespacesAndNewlines)
            if !sid.isEmpty, !realSecret.isEmpty {
                // Real Twilio Auth Tokens are 32 hex chars; API Key secrets are
                // longer base64-ish. Match length so client validators accept.
                let fakeSecret = SessionTokenPlan.deriveFake(
                    prefix: "brm-twilio-", real: realSecret, salt: salt,
                    targetLength: max(32, realSecret.count))
                let twConsentID: String? = twilioCredential.requireApproval
                    ? ConsentCredentialID.twilio() : nil
                let twDisplay = "Twilio API key (\(sid))"
                entries.append(.init(
                    realValue: realSecret,
                    fakeValue: fakeSecret,
                    purpose: .twilio,
                    consentCredentialID: twConsentID,
                    consentDisplayName: twDisplay))
                let realB64 = Data("\(sid):\(realSecret)".utf8).base64EncodedString()
                let fakeB64 = Data("\(sid):\(fakeSecret)".utf8).base64EncodedString()
                entries.append(.init(
                    realValue: realB64,
                    fakeValue: fakeB64,
                    purpose: .twilio,
                    consentCredentialID: twConsentID,
                    consentDisplayName: twDisplay))
            }
        }

        for reg in dockerRegistries where reg.isUsable {
            let realPass = reg.password.trimmingCharacters(in: .whitespacesAndNewlines)
            if realPass.isEmpty { continue }
            // Mint a fake password derived from the real one (HKDF over
            // the real value + salt) so the same input always produces
            // the same fake — clients that cache `auth` blobs don't see
            // the value rotate session-to-session.
            //
            // Both the real and fake `auth` strings are
            // base64("<user>:<password>"). The proxy substitutes the
            // fake base64 with the real base64 on the wire, scoped to
            // the registry host (so a stray copy of the fake leaking to
            // a third-party host is left alone, not rewritten).
            let fakePass = SessionTokenPlan.deriveFake(
                prefix: "brm-docker-",
                real: realPass,
                salt: salt,
                targetLength: max(40, realPass.count))
            let realB64 = Data("\(reg.username):\(realPass)".utf8).base64EncodedString()
            let fakeB64 = Data("\(reg.username):\(fakePass)".utf8).base64EncodedString()
            let regConsentID: String? = reg.requireApproval
                ? ConsentCredentialID.dockerRegistry(reg.id) : nil
            let regDisplay = "registry “\(reg.host)” (\(reg.username))"
            entries.append(.init(
                realValue: realB64,
                fakeValue: fakeB64,
                purpose: .dockerRegistry(host: reg.host, username: reg.username),
                consentCredentialID: regConsentID,
                consentDisplayName: regDisplay))
            // Distribution-spec auth flow: GET /v2/ returns 401 with
            // a `WWW-Authenticate: Bearer realm="https://<auth-host>/…"`.
            // For multi-host providers (DO: api.digitalocean.com,
            // Docker Hub: auth.docker.io) the realm lives on a
            // different hostname than the registry, so an entry
            // scoped to the registry host alone never fires on the
            // auth call. Add one swap entry per known auth realm with
            // the same fake/real base64 pair.
            for realm in SessionTokenPlan.dockerAuthRealms(for: reg.host) {
                entries.append(.init(
                    realValue: realB64,
                    fakeValue: fakeB64,
                    // Reuse .dockerRegistry purpose; only the host
                    // scope differs. Carry the realm in the host slot.
                    purpose: .dockerRegistry(host: realm, username: reg.username),
                    consentCredentialID: regConsentID,
                    consentDisplayName: regDisplay))
            }
        }

        for cred in gitHTTPSCredentials where cred.isUsable {
            let real = cred.token.trimmingCharacters(in: .whitespacesAndNewlines)
            if real.isEmpty { continue }
            let h = cred.host.lowercased()
            let prefix: String
            // Match exact lengths so client-side prefix-and-length
            // validators (gh, glab) don't reject. Real GitHub classic
            // PAT = 40 chars (ghp_ + 36). GitLab PAT = "glpat-" + 20.
            let target: Int?
            if h == "github.com" || h.hasSuffix(".github.com") {
                prefix = "ghp_"
                target = 40
            } else if h == "gitlab.com" || h.hasPrefix("gitlab.") {
                prefix = "glpat-"
                target = 26
            } else {
                prefix = "brm_"
                target = nil
            }
            let credConsentID: String? = cred.requireApproval
                ? ConsentCredentialID.gitHTTPS(cred.id) : nil
            let fake = SessionTokenPlan.deriveFake(prefix: prefix,
                                                   real: real, salt: salt,
                                                   targetLength: target)
            let user = cred.effectiveUsername
            entries.append(.init(
                realValue: real,
                fakeValue: fake,
                purpose: .gitHTTPS(host: cred.host, username: user),
                consentCredentialID: credConsentID,
                consentDisplayName: "git token (\(user)@\(cred.host))"))
            // git itself (the `store` helper's credential) authenticates
            // with `Authorization: Basic base64("<user>:<token>")` — the
            // fake never appears in clear, so the entry above never fired
            // and every HTTPS clone/push sent the fake ("Invalid username
            // or token"). Swap the whole Basic blob too. Appended after the
            // raw entry so `fakeForGitHTTPS` keeps returning the raw fake.
            entries.append(.init(
                realValue: Data("\(user):\(real)".utf8).base64EncodedString(),
                fakeValue: Data("\(user):\(fake)".utf8).base64EncodedString(),
                purpose: .gitHTTPS(host: cred.host, username: user),
                consentCredentialID: credConsentID,
                consentDisplayName: "git token (\(user)@\(cred.host))"))
        }

        var wireRoutes: [WireDatabaseRoute] = []
        var wireURLs: [(String, String)] = []
        for db in httpDatabases where db.isUsable {
            let realSecret = db.secret.trimmingCharacters(in: .whitespacesAndNewlines)
            if realSecret.isEmpty { continue }
            var host = db.host.lowercased().trimmingCharacters(in: .whitespaces)
            // A wire server's fake is scoped to host:port: the HTTP swap never
            // matches it (HTTP doesn't go to a database port), and the
            // database proxy finds it by that scope.
            if db.engine.isWire, let port = db.effectivePort {
                let bare = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
                host = WireDatabaseRoute.scope(host: bare, port: port)
            }
            let fakeSecret = SessionTokenPlan.deriveFake(
                prefix: "brm-db-", real: realSecret, salt: salt,
                targetLength: max(32, realSecret.count))
            let dbConsentID: String? = db.requireApproval
                ? ConsentCredentialID.httpDatabase(db.id) : nil
            let dbDisplay = db.name.isEmpty
                ? "\(db.engine.displayName) (\(db.host))"
                : "“\(db.name)” (\(db.engine.displayName))"
            // Primary: raw secret → injected under the user-named env vars and
            // swapped wherever the fake appears (header / query param / body).
            entries.append(.init(
                realValue: realSecret,
                fakeValue: fakeSecret,
                purpose: .httpDatabase(host: host, endpointID: db.id.uuidString,
                                       envVars: db.envVars, isPrimary: true),
                consentCredentialID: dbConsentID,
                consentDisplayName: dbDisplay))
            // Basic auth also rides as `Authorization: Basic base64(user:secret)`
            // — the naked-secret swap can't see through base64, so add the
            // encoded blob pair (no env export; isPrimary=false).
            if db.engine.isWire, let port = db.effectivePort {
                let bare = db.host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: " []"))
                assert(host == WireDatabaseRoute.scope(host: bare, port: port))
                let route = WireDatabaseRoute(
                    endpointID: db.id, engine: db.engine == .postgres ? .postgres : .mysql,
                    displayName: db.name.isEmpty ? "\(db.engine.displayName) (\(bare))" : db.name,
                    host: bare, port: port, username: db.username.trimmingCharacters(in: .whitespaces),
                    database: db.database.trimmingCharacters(in: .whitespaces), fake: fakeSecret,
                    tls: db.tls, mode: db.guardrail, requireApproval: db.requireApproval)
                wireRoutes.append(route)
                let url = route.connectionURL
                let urlVar = db.urlEnvVar.trimmingCharacters(in: .whitespaces)
                // One export per name: a second endpoint on the same name
                // would be written after the first and win, sending code
                // meant for the first database to the other. The first row
                // keeps it (the editor flags the clash).
                if urlVar.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil,
                   !wireURLs.contains(where: { $0.0 == urlVar }) {
                    wireURLs.append((urlVar, url))
                }
                continue
            }
            if db.auth == .basic {
                let realB64 = Data("\(db.username):\(realSecret)".utf8).base64EncodedString()
                let fakeB64 = Data("\(db.username):\(fakeSecret)".utf8).base64EncodedString()
                entries.append(.init(
                    realValue: realB64,
                    fakeValue: fakeB64,
                    purpose: .httpDatabase(host: host, endpointID: db.id.uuidString,
                                           envVars: [], isPrimary: false),
                    consentCredentialID: dbConsentID,
                    consentDisplayName: dbDisplay))
            }
        }

        // Claude subscription mode: when a shared subscription credential is
        // registered on the host, run the guest in API-key mode with a bogus
        // key (the proxy swaps it for a live OAuth Bearer token). Without a
        // credential we emit nothing, so the guest falls back to interactive
        // `claude login`.
        var bogus: String? = nil
        if claudeSubscriptionAvailable,
           allToolSpecs.contains(where: { $0.tool == .claude && $0.authMode == .subscription }) {
            bogus = SessionTokenPlan.claudeSubscriptionBogusKey(salt: salt, profileID: id)
        }

        // OpenShell credential placeholders: credentials the guest receives
        // as an environment variable show up as `openshell:resolve:env:<VAR>`
        // instead of a format-mimicking stand-in. The swap map pairs the
        // placeholder with the real value exactly as it would a stand-in, so
        // host scoping, consent and the leak alarm all apply unchanged.
        if openShellCredentialPlaceholders && usesOpenShellPolicy {
            var byFake: [String: SessionTokenPlan.Entry] = [:]
            entries = entries.map { e in
                guard let variable = SessionTokenPlan.placeholderVariable(for: e.purpose) else { return e }
                let placeholder = SessionTokenPlan.placeholderPrefix + variable
                let n = SessionTokenPlan.Entry(realValue: e.realValue, fakeValue: placeholder, purpose: e.purpose,
                                               consentCredentialID: e.consentCredentialID,
                                               consentDisplayName: e.consentDisplayName, pathScopes: e.pathScopes,
                                               endpointURL: e.endpointURL)
                byFake[e.fakeValue] = n
                return n
            }
            // Aliases get their own placeholder, bound to the same secret.
            aliasExports = aliasExports.map { alias, fake in
                guard let original = byFake[fake] else { return (alias, fake) }
                let placeholder = SessionTokenPlan.placeholderPrefix + alias
                entries.append(SessionTokenPlan.Entry(realValue: original.realValue, fakeValue: placeholder,
                                                      purpose: original.purpose,
                                                      consentCredentialID: original.consentCredentialID,
                                                      consentDisplayName: original.consentDisplayName,
                                                      pathScopes: original.pathScopes,
                                                      endpointURL: original.endpointURL))
                return (alias, placeholder)
            }
        }

        var plan = SessionTokenPlan(entries: entries, claudeSubscriptionBogusKey: bogus)
        plan.aliasExports = aliasExports
        plan.wireDatabaseRoutes = wireRoutes
        plan.wireDatabaseURLExports = wireURLs
        return plan
    }
}

extension SessionTokenPlan {
    public static let placeholderPrefix = "openshell:resolve:env:"

    /// The environment variable a credential reaches the guest through, for
    /// the credentials that can carry an OpenShell placeholder. nil for the
    /// ones wrapped in another format (git / registry Basic auth, subscription
    /// JWTs, Twilio's Basic blob, omp's provider-dependent variable), which
    /// keep Bromure's stand-ins.
    static func placeholderVariable(for purpose: Purpose) -> String? {
        switch purpose {
        case .anthropicAPIKey: return "ANTHROPIC_API_KEY"
        case .openaiAPIKey: return "OPENAI_API_KEY"
        case .xaiAPIKey: return "XAI_API_KEY"
        case .moonshotAPIKey: return "MOONSHOT_API_KEY"
        case .metaAPIKey: return MuseCode.apiKeyVariable
        case .bedrockAPIKey: return "AWS_BEARER_TOKEN_BEDROCK"
        case .cloudAPIKey: return "ANTHROPIC_AUTH_TOKEN"
        case .digitalOcean: return "DIGITALOCEAN_ACCESS_TOKEN"
        case .linear: return "LINEAR_API_KEY"
        case .manual(_, let variable, _): return variable.isEmpty ? nil : variable
        case .mcpBearer(_, let variable, _): return variable.isEmpty ? nil : variable
        default: return nil
        }
    }
}

extension SessionTokenPlan {
    /// HKDF-SHA256 derivation: `prefix || base62(HKDF(real, salt))`,
    /// truncated to a target total length.
    ///
    /// Stable across launches for a given (real, salt) pair so cached
    /// API-key identity in clients (Claude Code etc.) doesn't see the
    /// fake rotate session-to-session.
    ///
    /// `targetLength` lets us match the exact format clients validate.
    /// GitHub PATs are 40 chars. Anthropic / OpenAI accept arbitrary
    /// lengths so we leave them at the default. Base62 keeps us inside
    /// the alphabet GitHub uses, so `gh` / curl don't reject on
    /// "looks-wrong" character checks.
    static func deriveFake(prefix: String,
                           real: String,
                           salt: Data,
                           targetLength: Int? = nil) -> String {
        let derived = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: Data(real.utf8)),
            salt: salt,
            info: Data("bromure-ac-fake-token-v2".utf8),
            outputByteCount: 32
        )
        let bytes: [UInt8] = derived.withUnsafeBytes { Array($0) }
        let alphabet = Array("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")
        let suffixLen: Int
        if let total = targetLength {
            suffixLen = max(0, total - prefix.count)
        } else {
            suffixLen = 32
        }
        var suffix = ""
        for i in 0..<suffixLen {
            suffix.append(alphabet[Int(bytes[i % bytes.count]) % alphabet.count])
        }
        return prefix + suffix
    }
}
