import Foundation
#if canImport(os)
import os
/// The checkpoint locks: OSAllocatedUnfairLock where Apple's `os` is there,
/// LockedState (PlatformCompat) elsewhere.
private typealias CheckpointLock<State> = OSAllocatedUnfairLock<State>
#else
private typealias CheckpointLock<State> = LockedState<State>
#endif
#if canImport(AppKit)
import AppKit
#endif
// The iOS fat client compiles this file without SandboxEngine (macOS-only:
// Virtualization et al.) — PlatformStubs.swift supplies the EgressPolicy
// stand-in there.
#if canImport(SandboxEngine)
import SandboxEngine
#endif

/// Preset accent colors for visual identification in the profile picker.
public enum ProfileColor: String, Codable, CaseIterable, Equatable, Sendable {
    case blue, red, green, orange, purple, pink, teal, gray
    public var label: String {
        switch self {
        case .blue:   return NSLocalizedString("Blue", comment: "Profile color name")
        case .red:    return NSLocalizedString("Red", comment: "Profile color name")
        case .green:  return NSLocalizedString("Green", comment: "Profile color name")
        case .orange: return NSLocalizedString("Orange", comment: "Profile color name")
        case .purple: return NSLocalizedString("Purple", comment: "Profile color name")
        case .pink:   return NSLocalizedString("Pink", comment: "Profile color name")
        case .teal:   return NSLocalizedString("Teal", comment: "Profile color name")
        case .gray:   return NSLocalizedString("Gray", comment: "Profile color name")
        }
    }
}

/// `host:port` with an IPv6 literal bracketed, the one form the proxy's
/// scopes and endpoint keys use (`TokenSwapper.splitScope` reads it back).
enum HostAuthority {
    /// Lowercased; an IPv6 literal without its brackets.
    static func bare(_ host: String) -> String {
        let h = host.lowercased()
        return h.hasPrefix("[") && h.hasSuffix("]") ? String(h.dropFirst().dropLast()) : h
    }

    /// `h:6443`, `[2001:db8::1]:6443`.
    static func format(host: String, port: Int) -> String {
        let h = bare(host)
        return h.contains(":") ? "[\(h)]:\(port)" : "\(h):\(port)"
    }
}

/// One Kubernetes context (cluster + auth) the user pointed bromure
/// at. The full kubeconfig is materialized in the VM at session prep
/// using only the synthetic credentials we generate; the real cert /
/// token / exec-output stays on the host and the proxy substitutes it
/// on the wire.
public struct KubeconfigEntry: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    /// Display name (and YAML context name) — e.g. "prod-east".
    public var name: String
    /// Full server URL with scheme + port, e.g. https://k8s.example.com:6443.
    public var serverURL: String
    /// PEM-encoded API server CA. Optional but recommended — when
    /// blank we fall back to the Bromure CA, which kubectl will
    /// trust because we've already installed it system-wide in the VM.
    public var caCertPEM: String
    /// Optional default namespace.
    public var namespace: String
    /// Auth flavour for this context. Type-safe enum + Codable
    /// support via a discriminator field.
    public var auth: Auth

    /// A kubeconfig is configured once it names a server to talk to.
    public var isUsable: Bool { !serverURL.trimmingCharacters(in: .whitespaces).isEmpty }

    /// A copy with the secret material (auth token/cert/command + CA PEM) blanked
    /// but the identity (name, server, namespace, guardrail flags) intact — what
    /// the remote profile export ships so the guardrails pane can list the context
    /// without the secret crossing the wire. `ProfileSecrets.overlay` treats the
    /// blank auth as "keep the stored secret" on the save round-trip.
    public func redactedIdentity() -> KubeconfigEntry {
        var e = self
        e.caCertPEM = ""
        // Blank the secret material but keep the auth *kind*, so the editor shows a
        // clientCert / exec context as such (not an empty bearer row) and
        // `Auth.isBlank` still reads it as untouched on the save round-trip.
        switch auth {
        case .bearerToken:                e.auth = .bearerToken("")
        case .clientCert:                 e.auth = .clientCert(certPEM: "", keyPEM: "")
        case .execPlugin(_, _, let secs): e.auth = .execPlugin(command: "", args: [], refreshSeconds: secs)
        }
        return e
    }

    public enum Auth: Codable, Equatable, Sendable {
        /// Static bearer token (rotated rarely).
        case bearerToken(String)
        /// mTLS client cert + key (PEM).
        case clientCert(certPEM: String, keyPEM: String)
        /// External command + args producing an ExecCredential JSON
        /// (the kubectl client-go exec plugin contract). Output is
        /// polled on the host every `refreshSeconds`; the resulting
        /// token gets piped into the swap map.
        case execPlugin(command: String, args: [String], refreshSeconds: Int)

        // Custom Codable: JSON-tagged form so we can evolve cases
        // without breaking older profile.json files.
        private enum CodingKeys: String, CodingKey {
            case kind, token, cert, key, command, args, refreshSeconds
        }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            switch try c.decode(String.self, forKey: .kind) {
            case "bearerToken":
                self = .bearerToken(try c.decode(String.self, forKey: .token))
            case "clientCert":
                self = .clientCert(
                    certPEM: try c.decode(String.self, forKey: .cert),
                    keyPEM:  try c.decode(String.self, forKey: .key))
            case "execPlugin":
                self = .execPlugin(
                    command: try c.decode(String.self, forKey: .command),
                    args:    try c.decodeIfPresent([String].self, forKey: .args) ?? [],
                    refreshSeconds: try c.decodeIfPresent(Int.self, forKey: .refreshSeconds) ?? 600)
            default:
                self = .bearerToken("")
            }
        }
        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .bearerToken(let t):
                try c.encode("bearerToken", forKey: .kind)
                try c.encode(t, forKey: .token)
            case .clientCert(let cert, let key):
                try c.encode("clientCert", forKey: .kind)
                try c.encode(cert, forKey: .cert)
                try c.encode(key, forKey: .key)
            case .execPlugin(let cmd, let args, let secs):
                try c.encode("execPlugin", forKey: .kind)
                try c.encode(cmd, forKey: .command)
                try c.encode(args, forKey: .args)
                try c.encode(secs, forKey: .refreshSeconds)
            }
        }

        /// True when this auth carries no secret material — the shape a redacted
        /// export round-trips (so a save can tell "unchanged" from a real edit).
        public var isBlank: Bool {
            switch self {
            case .bearerToken(let t):        return t.isEmpty
            case .clientCert(let c, let k):  return c.isEmpty && k.isEmpty
            case .execPlugin(let cmd, _, _): return cmd.isEmpty
            }
        }
    }

    /// When true, every fake→real swap involving this context's
    /// bearer / exec token prompts on the host. See `ConsentBroker`.
    public var requireApproval: Bool

    public init(id: UUID = UUID(), name: String = "", serverURL: String = "",
                caCertPEM: String = "", namespace: String = "",
                auth: Auth = .bearerToken(""),
                requireApproval: Bool = false) {
        self.id = id
        self.name = name
        self.serverURL = serverURL
        self.caCertPEM = caCertPEM
        self.namespace = namespace
        self.auth = auth
        self.requireApproval = requireApproval
    }

    /// Bare host[:port] used as the proxy's routing key when
    /// registering client identities and cluster CAs (see `endpointKey`).
    public var hostPattern: String {
        guard let url = URL(string: serverURL), let host = url.host else { return "" }
        if let port = url.port { return HostAuthority.format(host: host, port: port) }
        return host
    }

    /// The token swap's scope: host and the port kubectl dials, 443 (80 for
    /// http) when the URL omits it, so a token meant for `h:6443` is never
    /// handed to `h:443` or the other way round.
    public var tokenScope: String {
        guard let url = URL(string: serverURL), let host = url.host else { return "" }
        let port = url.port ?? (url.scheme?.lowercased() == "http" ? 80 : 443)
        // An IPv6 host is bracketed ([2001:db8::1]:443): its own colons
        // would otherwise swallow the port (splitScope).
        return HostAuthority.format(host: host, port: port)
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, serverURL, caCertPEM, namespace, auth, requireApproval
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id              = try c.decode(UUID.self, forKey: .id)
        name            = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        serverURL       = try c.decodeIfPresent(String.self, forKey: .serverURL) ?? ""
        caCertPEM       = try c.decodeIfPresent(String.self, forKey: .caCertPEM) ?? ""
        namespace       = try c.decodeIfPresent(String.self, forKey: .namespace) ?? ""
        auth            = try c.decodeIfPresent(Auth.self, forKey: .auth) ?? .bearerToken("")
        requireApproval = try c.decodeIfPresent(Bool.self, forKey: .requireApproval) ?? false
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(serverURL, forKey: .serverURL)
        try c.encode(caCertPEM, forKey: .caCertPEM)
        try c.encode(namespace, forKey: .namespace)
        try c.encode(auth, forKey: .auth)
        if requireApproval { try c.encode(true, forKey: .requireApproval) }
    }
}

/// One existing SSH private key the user pointed bromure at. We copy
/// the encrypted bytes onto the host (under `agent/imported/`) and
/// stash the decryption passphrase (if any) in the macOS Keychain.
/// At session launch we ssh-add each one into the private bromure
/// agent so the in-VM ssh client can sign with it through the
/// vsock-bridged agent socket.
public struct ImportedSSHKey: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    /// User-supplied display name shown in the editor row
    /// ("personal", "work-cluster", etc.).
    public var label: String
    /// Basename of the file under `profiles/<id>/agent/imported/`.
    /// We rename on import to avoid collisions; original filename
    /// would also be a leak source if the user happened to encode
    /// secrets in it.
    public var filename: String
    /// Cached public-key text (read from the matching `.pub` if it
    /// existed at import). Optional — purely for the editor display.
    public var publicKeyText: String
    /// Hint for the UI; the actual passphrase lives in Keychain.
    public var hasPassphrase: Bool
    /// When true, every SSH sign request using this key prompts for
    /// user consent on the host. See `ConsentBroker`.
    public var requireApproval: Bool
    /// Set when the key isn't a file at all but lives in an ssh-agent on
    /// the host — a YubiKey behind gpg-agent, Secretive, 1Password — whose
    /// private half can't be copied. Holds that agent's socket path ("~"
    /// allowed; "" = bromure's own `SSH_AUTH_SOCK`). Nothing is copied or
    /// ssh-add'ed: the VM is shown this one key (matched by
    /// `publicKeyText`) and its sign requests are forwarded to the socket.
    /// The agent's other keys stay invisible to the VM.
    public var hostAgentSocket: String?

    public var isFromHostAgent: Bool { hostAgentSocket != nil }

    public init(id: UUID = UUID(),
                label: String,
                filename: String,
                publicKeyText: String = "",
                hasPassphrase: Bool = false,
                requireApproval: Bool = false,
                hostAgentSocket: String? = nil) {
        self.id = id
        self.label = label
        self.filename = filename
        self.publicKeyText = publicKeyText
        self.hasPassphrase = hasPassphrase
        self.requireApproval = requireApproval
        self.hostAgentSocket = hostAgentSocket
    }

    private enum CodingKeys: String, CodingKey {
        case id, label, filename, publicKeyText, hasPassphrase, requireApproval, hostAgentSocket
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id              = try c.decode(UUID.self, forKey: .id)
        label           = try c.decodeIfPresent(String.self, forKey: .label) ?? ""
        filename        = try c.decodeIfPresent(String.self, forKey: .filename) ?? ""
        publicKeyText   = try c.decodeIfPresent(String.self, forKey: .publicKeyText) ?? ""
        hasPassphrase   = try c.decodeIfPresent(Bool.self, forKey: .hasPassphrase) ?? false
        requireApproval = try c.decodeIfPresent(Bool.self, forKey: .requireApproval) ?? false
        hostAgentSocket = try c.decodeIfPresent(String.self, forKey: .hostAgentSocket)
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(label, forKey: .label)
        try c.encode(filename, forKey: .filename)
        try c.encode(publicKeyText, forKey: .publicKeyText)
        try c.encode(hasPassphrase, forKey: .hasPassphrase)
        if requireApproval { try c.encode(true, forKey: .requireApproval) }
        try c.encodeIfPresent(hostAgentSocket, forKey: .hostAgentSocket)
    }
}

/// One arbitrary token-swap rule, beyond the auto-derived Claude /
/// Codex / git PAT entries. The user adds these in the editor's
/// Advanced section for any other API the VM might call (Stripe,
/// Google Maps, internal APIs, etc.). The real value never crosses
/// vsock — at session launch the host mints a fake (`brm_<random>`),
/// puts the fake in the named env var, and configures the MITM
/// engine to swap fake→real on the wire.
public struct ManualToken: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    /// Display label shown in the editor row ("Stripe sandbox").
    public var name: String
    /// The real secret. Stored in profile.json; never written into the VM.
    public var realValue: String
    /// Env var name to inject the fake under (e.g. "STRIPE_API_KEY").
    /// Empty = inject nothing, the user has to copy-paste manually.
    public var envVarName: String
    /// Host scopes. Empty = swap on any host where the fake appears. Each
    /// non-empty entry is an exact-or-subdomain match: a scope of
    /// `example.com` swaps on requests to `example.com` and any
    /// `*.example.com`, but not on `example.com.evil.com`. Match is
    /// case-insensitive; substring matching is deliberately NOT used. One
    /// token may authenticate to several hosts (each becomes its own swap
    /// scope, sharing the token's single deterministic fake).
    public var hostFilters: [String]
    /// When true, every fake→real substitution for this token prompts
    /// the user on the host. See `ConsentBroker`.
    public var requireApproval: Bool
    /// Request-path selectors (OpenShell endpoint `path` syntax, e.g.
    /// `/v1/**`) the swap is limited to. Empty = any path. Set when the token
    /// comes from an OpenShell provider profile whose endpoints narrow by path.
    public var pathFilters: [String] = []
    /// Extra env var names that also receive the fake (a provider profile's
    /// `env_vars` beyond the first, e.g. `GH_TOKEN` next to `GITHUB_TOKEN`).
    public var envVarAliases: [String] = []

    public init(id: UUID = UUID(), name: String = "", realValue: String = "",
                envVarName: String = "", hostFilters: [String] = [],
                requireApproval: Bool = false, pathFilters: [String] = [],
                envVarAliases: [String] = []) {
        self.id = id
        self.name = name
        self.realValue = realValue
        self.envVarName = envVarName
        self.hostFilters = hostFilters
        self.requireApproval = requireApproval
        self.pathFilters = pathFilters
        self.envVarAliases = envVarAliases
    }

    public var isUsable: Bool {
        !realValue.isEmpty
    }

    /// A third-party service an agent's integrations call with an API key of
    /// their own: offered as a ready-made credential (its variable and the
    /// hosts the key goes to), so the guest only ever holds the stand-in.
    public struct ServicePreset: Equatable, Sendable, Identifiable {
        public var id: String { envVarName }
        public let name: String
        public let envVarName: String
        /// Exact-or-subdomain scopes the stand-in is swapped on.
        public let hosts: [String]
        public var token: ManualToken {
            ManualToken(name: name, envVarName: envVarName, hostFilters: hosts)
        }
    }

    /// Hermes Agent's integrations that take their own API key (web search
    /// and extraction, browser services, image generation, voice, memory),
    /// as its docs name the variables, with the API hosts its clients call
    /// (read from Hermes's source). Each key stays on the host: the agent
    /// gets a stand-in, swapped back only on these hosts.
    public static let hermesIntegrationPresets: [ServicePreset] = [
        .init(name: "Firecrawl (web search & extract)", envVarName: "FIRECRAWL_API_KEY", hosts: ["firecrawl.dev"]),
        .init(name: "Exa (web search)", envVarName: "EXA_API_KEY", hosts: ["exa.ai"]),
        .init(name: "Tavily (web search)", envVarName: "TAVILY_API_KEY", hosts: ["tavily.com"]),
        .init(name: "Parallel (web search)", envVarName: "PARALLEL_API_KEY", hosts: ["parallel.ai"]),
        .init(name: "Perplexity (web search)", envVarName: "PERPLEXITY_API_KEY", hosts: ["perplexity.ai"]),
        .init(name: "Brave Search", envVarName: "BRAVE_SEARCH_API_KEY", hosts: ["search.brave.com"]),
        .init(name: "Browserbase (cloud browser)", envVarName: "BROWSERBASE_API_KEY", hosts: ["browserbase.com"]),
        .init(name: "Browser Use (cloud browser)", envVarName: "BROWSER_USE_API_KEY", hosts: ["browser-use.com"]),
        .init(name: "FAL (image generation)", envVarName: "FAL_KEY", hosts: ["fal.run", "fal.ai", "fal.media"]),
        .init(name: "Krea (image generation)", envVarName: "KREA_API_KEY", hosts: ["krea.ai"]),
        .init(name: "ElevenLabs (text to speech)", envVarName: "ELEVENLABS_API_KEY", hosts: ["elevenlabs.io"]),
        .init(name: "Groq (speech to text)", envVarName: "GROQ_API_KEY", hosts: ["groq.com"]),
        .init(name: "Honcho (memory)", envVarName: "HONCHO_API_KEY", hosts: ["honcho.dev"]),
        .init(name: "Mem0 (memory)", envVarName: "MEM0_API_KEY", hosts: ["mem0.ai"]),
    ]

    /// The scopes that produce a swap: the non-empty host filters, or a
    /// single "any host" (empty string) sentinel when none are set.
    public var effectiveHostScopes: [String] {
        let hosts = hostFilters.map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return hosts.isEmpty ? [""] : hosts
    }

    private enum CodingKeys: String, CodingKey {
        // `hostFilter` (singular) is the legacy pre-multi-host key, decoded for
        // migration only; new profiles write `hostFilters`.
        case id, name, realValue, envVarName, hostFilter, hostFilters, requireApproval
        case pathFilters, envVarAliases
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id              = try c.decode(UUID.self, forKey: .id)
        name            = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        realValue       = try c.decodeIfPresent(String.self, forKey: .realValue) ?? ""
        envVarName      = try c.decodeIfPresent(String.self, forKey: .envVarName) ?? ""
        if let list = try c.decodeIfPresent([String].self, forKey: .hostFilters) {
            hostFilters = list
        } else if let single = try c.decodeIfPresent(String.self, forKey: .hostFilter), !single.isEmpty {
            // Migrate legacy single-host profiles — a list typed into that
            // one field ("a.com, b.com") becomes its hosts.
            hostFilters = single.split(whereSeparator: { $0 == "," || $0 == " " })
                .map { String($0) }.filter { !$0.isEmpty }
        } else {
            hostFilters = []
        }
        requireApproval = try c.decodeIfPresent(Bool.self, forKey: .requireApproval) ?? false
        pathFilters = try c.decodeIfPresent([String].self, forKey: .pathFilters) ?? []
        envVarAliases = try c.decodeIfPresent([String].self, forKey: .envVarAliases) ?? []
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(realValue, forKey: .realValue)
        try c.encode(envVarName, forKey: .envVarName)
        if !hostFilters.isEmpty { try c.encode(hostFilters, forKey: .hostFilters) }
        if requireApproval { try c.encode(true, forKey: .requireApproval) }
        if !pathFilters.isEmpty { try c.encode(pathFilters, forKey: .pathFilters) }
        if !envVarAliases.isEmpty { try c.encode(envVarAliases, forKey: .envVarAliases) }
    }
}

/// An OpenShell provider profile attached to a workspace: the profile YAML as
/// imported, the instance name its `_provider_<name>` rule carries, and the
/// workspace credentials (`manualTokens`) minted from it.
public struct OpenShellProviderAttachment: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var instanceName: String
    public var profileYAML: String
    public var tokenIDs: [UUID]
    public init(id: UUID = UUID(), instanceName: String, profileYAML: String, tokenIDs: [UUID]) {
        self.id = id; self.instanceName = instanceName
        self.profileYAML = profileYAML; self.tokenIDs = tokenIDs
    }
}

/// One HTTPS-token Git credential for a single forge host. Materializes
/// as a line in ~/.git-credentials inside the VM and (for known hosts)
/// as a `gh` / `glab` CLI config entry so those tools auth without an
/// extra `gh auth login` step.
public struct GitHTTPSCredential: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    /// Bare host, no scheme — "github.com", "gitlab.com", "git.example.com".
    public var host: String
    public var username: String
    /// Personal access token (or fine-grained token, OAuth token, etc.).
    /// Stored in profile.json alongside the API key — same trust boundary.
    public var token: String
    /// When true, every fake→real swap for this token prompts on the
    /// host. See `ConsentBroker`.
    public var requireApproval: Bool

    public init(id: UUID = UUID(), host: String = "github.com",
                username: String = "", token: String = "",
                requireApproval: Bool = false) {
        self.id = id
        self.host = host
        self.username = username
        self.token = token
        self.requireApproval = requireApproval
    }

    /// True if this entry has enough to be written to ~/.git-credentials.
    /// The username may be blank — forges take any name with a token, and a
    /// GitHub token saved without one used to be skipped entirely (no
    /// ~/.git-credentials line, so an in-VM clone of a private repo failed
    /// with "could not read Username").
    public var isUsable: Bool {
        !host.trimmingCharacters(in: .whitespaces).isEmpty
            && !token.isEmpty
    }

    /// The name git sends with the token: the one set, else the forge's
    /// convention for token auth.
    public var effectiveUsername: String {
        let u = username.trimmingCharacters(in: .whitespaces)
        if !u.isEmpty { return u }
        let h = host.trimmingCharacters(in: .whitespaces).lowercased()
        if h == "github.com" || h.hasSuffix(".github.com") { return "x-access-token" }
        if h == "gitlab.com" || h.hasPrefix("gitlab.") { return "oauth2" }
        return "git"
    }

    private enum CodingKeys: String, CodingKey {
        case id, host, username, token, requireApproval
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id              = try c.decode(UUID.self, forKey: .id)
        host            = try c.decodeIfPresent(String.self, forKey: .host) ?? ""
        username        = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        token           = try c.decodeIfPresent(String.self, forKey: .token) ?? ""
        requireApproval = try c.decodeIfPresent(Bool.self, forKey: .requireApproval) ?? false
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(host, forKey: .host)
        try c.encode(username, forKey: .username)
        try c.encode(token, forKey: .token)
        if requireApproval { try c.encode(true, forKey: .requireApproval) }
    }
}

/// One container-registry credential — Docker Hub, GHCR, GitLab CR,
/// a private registry, etc. Materializes as an entry in
/// ~/.docker/config.json's `auths` dict so `docker pull` / `docker
/// push` / `docker login` (skipped) just work.
///
/// Docker auth is HTTP Basic: the value stored in config.json is
/// `base64("<user>:<password>")`, sent as `Authorization: Basic <b64>`
/// to the registry's auth endpoint. We mint a fake password (HKDF) and
/// write `base64("<user>:<fake>")` into the VM. The proxy substitutes
/// the fake base64 string with the real one on the wire — scoped to
/// the registry host so a stray copy of the base64 string sent to a
/// third-party host is left alone.
public struct DockerRegistryCredential: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    /// Registry hostname — "ghcr.io", "docker.io", "registry.gitlab.com",
    /// "myregistry.example.com". For Docker Hub, "docker.io" is the
    /// expected input; we rewrite it to the canonical
    /// `https://index.docker.io/v1/` key when writing config.json so
    /// the Docker CLI picks it up.
    public var host: String
    public var username: String
    /// Personal access token / password. Stored in the encrypted
    /// secrets.enc next to the rest of the profile's secrets.
    public var password: String
    /// When true, every fake→real swap of the registry's Basic-auth
    /// blob prompts on the host. See `ConsentBroker`.
    public var requireApproval: Bool

    public init(id: UUID = UUID(),
                host: String = "",
                username: String = "",
                password: String = "",
                requireApproval: Bool = false) {
        self.id = id
        self.host = host
        self.username = username
        self.password = password
        self.requireApproval = requireApproval
    }

    public var isUsable: Bool {
        !host.trimmingCharacters(in: .whitespaces).isEmpty
            && !username.trimmingCharacters(in: .whitespaces).isEmpty
            && !password.isEmpty
    }

    private enum CodingKeys: String, CodingKey {
        case id, host, username, password, requireApproval
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id              = try c.decode(UUID.self, forKey: .id)
        host            = try c.decodeIfPresent(String.self, forKey: .host) ?? ""
        username        = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        password        = try c.decodeIfPresent(String.self, forKey: .password) ?? ""
        requireApproval = try c.decodeIfPresent(Bool.self, forKey: .requireApproval) ?? false
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(host, forKey: .host)
        try c.encode(username, forKey: .username)
        try c.encode(password, forKey: .password)
        if requireApproval { try c.encode(true, forKey: .requireApproval) }
    }
}

/// An HTTPS-accessible database the agent talks to over the MITM (Mongo Atlas
/// Data API, ClickHouse HTTP interface, Elasticsearch). Carries both the
/// credential (swapped fake→real on the wire, like docker/git creds) and the
/// per-endpoint Guardrails mode (the host + engine drive the classifier).
public struct HTTPDatabaseEndpoint: Codable, Equatable, Sendable, Identifiable {
    public enum Engine: String, Codable, CaseIterable, Sendable {
        case mongoDataAPI, clickHouse, elasticsearch
        /// Wire-protocol servers: brokered by the host's database proxy
        /// (`DBWireProxy`), not the HTTP token swap.
        case postgres, mysql
        public var displayName: String {
            switch self {
            case .mongoDataAPI:  return "MongoDB (Data API)"
            case .clickHouse:    return "ClickHouse"
            case .elasticsearch: return "Elasticsearch"
            case .postgres:      return "PostgreSQL"
            case .mysql:         return "MySQL"
            }
        }
        /// Spoken over its own wire protocol (Postgres, MySQL) rather than HTTPS.
        public var isWire: Bool { self == .postgres || self == .mysql }
        public var defaultPort: Int? {
            switch self {
            case .postgres: return 5432
            case .mysql:    return 3306
            default:        return nil
            }
        }
    }
    /// How the database proxy reaches a wire-protocol server.
    public enum WireTLS: String, Codable, CaseIterable, Sendable {
        /// TLS with a certificate this Mac trusts (or one pinned in
        /// Guardrails); the connection fails without it. The default.
        case required
        /// TLS when the server offers it, plaintext otherwise.
        case preferred
        /// Plaintext (a local or dev server). The password crosses the
        /// network only as a challenge response (SCRAM, md5, MySQL's
        /// scrambles); a server that asks for the password itself
        /// (cleartext, or RSA-encrypted to a key it sends) is refused, as
        /// on If available's plaintext fallback.
        case disabled
        public var displayName: String {
            switch self {
            case .required:  return NSLocalizedString("Required", comment: "Database TLS mode")
            case .preferred: return NSLocalizedString("If available", comment: "Database TLS mode")
            case .disabled:  return NSLocalizedString("Off", comment: "Database TLS mode")
            }
        }
    }
    /// How the real secret is presented on the wire — drives which swap
    /// entries we mint. All are raw-string swaps except `basic`, which also
    /// needs the base64(user:pass) blob swapped.
    public enum AuthKind: String, Codable, CaseIterable, Sendable {
        case basic     // Authorization: Basic base64(user:secret)  (+ raw secret)
        case apiKey    // a header / param carrying the raw secret (Mongo api-key, X-ClickHouse-Key, …)
        case bearer    // Authorization: Bearer <secret> / ApiKey <secret>
        public var displayName: String {
            switch self {
            case .basic:  return "Username + password"
            case .apiKey: return "API key"
            case .bearer: return "Bearer token"
            }
        }
    }

    public var id: UUID
    public var name: String
    public var engine: Engine
    /// Bare host (no scheme/port) the endpoint lives on — user-specified, so
    /// self-hosted instances work. Both the swap and the guardrail scope to it.
    public var host: String
    public var auth: AuthKind
    public var username: String       // basic only
    /// Real secret (password / API key / bearer). Stored in profile.json; a
    /// fake is what ever reaches the VM.
    public var secret: String
    /// Env var name(s) the fake secret is injected under (user-named, like
    /// manual tokens) so the agent can reference it.
    public var envVars: [String]
    /// Guardrails mode for this endpoint. See `GuardrailsPolicy.Mode`
    /// for the four states (Off / Prompt before write / Block
    /// destructive / Read-only).
    public var guardrail: GuardrailsPolicy.Mode
    public var requireApproval: Bool
    /// Wire engines: the server's port (nil = the engine's default).
    public var port: Int?
    /// Wire engines: the default database, for the connection URL.
    public var database: String
    /// Wire engines: how the proxy reaches the server.
    public var tls: WireTLS
    /// Wire engines: an env var that receives a full connection URL
    /// (`postgres://user:<fake>@host:port/db`), e.g. `DATABASE_URL`.
    public var urlEnvVar: String

    public init(id: UUID = UUID(), name: String = "", engine: Engine = .clickHouse,
                host: String = "", auth: AuthKind = .basic, username: String = "",
                secret: String = "", envVars: [String] = [],
                guardrail: GuardrailsPolicy.Mode = .promptOnWrite, requireApproval: Bool = false,
                port: Int? = nil, database: String = "", tls: WireTLS = .required,
                urlEnvVar: String = "") {
        self.id = id; self.name = name; self.engine = engine; self.host = host
        self.auth = auth; self.username = username; self.secret = secret
        self.envVars = envVars; self.guardrail = guardrail; self.requireApproval = requireApproval
        self.port = port; self.database = database; self.tls = tls; self.urlEnvVar = urlEnvVar
    }

    /// A new Postgres / MySQL endpoint beside `existing`. It exports the
    /// engine's password variable and a `DATABASE_URL` — each only while no
    /// other endpoint exports that name: two rows on one name would both be
    /// written to the session's environment and the later one would win, so
    /// code meant for the first database would reach the second. A taken URL
    /// variable becomes `DATABASE_URL_2`, `_3`, …; a taken password variable
    /// is left out (the URL carries the password).
    public static func newWire(engine: Engine, existing: [HTTPDatabaseEndpoint]) -> HTTPDatabaseEndpoint {
        let taken = Set(existing.flatMap { e in
            (e.envVars + [e.urlEnvVar]).map { $0.trimmingCharacters(in: .whitespaces) }
        })
        let password = engine == .mysql ? "MYSQL_PWD" : "PGPASSWORD"
        var url = "DATABASE_URL", n = 2
        while taken.contains(url) { url = "DATABASE_URL_\(n)"; n += 1 }
        return HTTPDatabaseEndpoint(engine: engine, auth: .basic,
                                    envVars: taken.contains(password) ? [] : [password], urlEnvVar: url)
    }

    /// The names `endpoint` exports that another endpoint in `all` exports
    /// too: only one of them reaches the session (the editor warns).
    public static func sharedNames(of endpoint: HTTPDatabaseEndpoint, in all: [HTTPDatabaseEndpoint]) -> [String] {
        let others = Set(all.filter { $0.id != endpoint.id }.flatMap(\.exportedNames))
        var seen = Set<String>()
        return endpoint.exportedNames.filter { others.contains($0) && seen.insert($0).inserted }
    }

    /// The variable names this endpoint exports into the session.
    public var exportedNames: [String] {
        (envVars + (engine.isWire ? [urlEnvVar] : []))
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// The session plan's test too: a password of only spaces or newlines
    /// is trimmed away there, leaving no route (Finding: "Whitespace-only
    /// database password falsely lights Guardrails in Security Overview").
    public var isUsable: Bool {
        !host.trimmingCharacters(in: .whitespaces).isEmpty
            && !secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (!engine.isWire || (!username.trimmingCharacters(in: .whitespaces).isEmpty && effectivePort != nil))
    }

    /// The port a wire engine's server listens on.
    public var effectivePort: Int? {
        if let port { return (1...65535).contains(port) ? port : nil }
        return engine.defaultPort
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, engine, host, auth, username, secret, envVars, guardrail, requireApproval
        case port, database, tls, urlEnvVar
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        engine = try c.decodeIfPresent(Engine.self, forKey: .engine) ?? .clickHouse
        host = try c.decodeIfPresent(String.self, forKey: .host) ?? ""
        auth = try c.decodeIfPresent(AuthKind.self, forKey: .auth) ?? .basic
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        secret = try c.decodeIfPresent(String.self, forKey: .secret) ?? ""
        envVars = try c.decodeIfPresent([String].self, forKey: .envVars) ?? []
        guardrail = try c.decodeIfPresent(GuardrailsPolicy.Mode.self, forKey: .guardrail) ?? .off
        requireApproval = try c.decodeIfPresent(Bool.self, forKey: .requireApproval) ?? false
        port = try c.decodeIfPresent(Int.self, forKey: .port)
        database = try c.decodeIfPresent(String.self, forKey: .database) ?? ""
        tls = try c.decodeIfPresent(WireTLS.self, forKey: .tls) ?? .required
        urlEnvVar = try c.decodeIfPresent(String.self, forKey: .urlEnvVar) ?? ""
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(engine, forKey: .engine)
        try c.encode(host, forKey: .host)
        try c.encode(auth, forKey: .auth)
        if !username.isEmpty { try c.encode(username, forKey: .username) }
        try c.encode(secret, forKey: .secret)
        if !envVars.isEmpty { try c.encode(envVars, forKey: .envVars) }
        if guardrail != .off { try c.encode(guardrail, forKey: .guardrail) }
        if requireApproval { try c.encode(true, forKey: .requireApproval) }
        if let port { try c.encode(port, forKey: .port) }
        if !database.isEmpty { try c.encode(database, forKey: .database) }
        if tls != .required { try c.encode(tls, forKey: .tls) }
        if !urlEnvVar.isEmpty { try c.encode(urlEnvVar, forKey: .urlEnvVar) }
    }
}

/// AWS API credentials for `aws` CLI / SDKs inside the VM.
///
/// Unlike the simple Bearer-token APIs (DigitalOcean, OpenAI, etc.)
/// AWS signs each request with SigV4 — the secret key is consumed
/// locally to compute an HMAC over the canonical request, then the
/// signature (not the secret) crosses the wire. So we can't fake →
/// real swap on the wire the way it does for Bearer tokens.
///
/// Instead the real access key + secret live on the host (in the
/// MitmEngine's `AWSCredentialServer`). The guest's `credential_process`
/// helper gets the real `AccessKeyId` paired with a *fake* secret, so
/// the SDK signs a request whose signature is bound to fail. The host
/// `AWSResigner` intercepts the proxied request, strips the doomed
/// signature, and recomputes SigV4 with the real material that never
/// enters the VM's address space. If the proxy is bypassed, AWS
/// rejects with `InvalidSignatureException` — fail-closed.

public enum AWSAuthMode: String, Codable, CaseIterable, Sendable {
    case staticKeys
    case ssoProfile
}

public struct AWSCredentials: Codable, Equatable, Sendable {
    /// How the credentials are sourced: static IAM keys or SSO profile.
    public var authMode: AWSAuthMode
    /// e.g. `AKIAIOSFODNN7EXAMPLE`. Identity-only on the wire.
    public var accessKeyID: String
    /// Secret signing key. Stored encrypted in the secrets vault.
    public var secretAccessKey: String
    /// Optional STS session token for temporary credentials. Adds
    /// `aws_session_token` to the credentials file + `AWS_SESSION_TOKEN`
    /// env. Stored encrypted alongside the secret.
    public var sessionToken: String
    /// Default region for the SDK (`AWS_DEFAULT_REGION` + ~/.aws/config).
    public var region: String
    /// When true, every host-side SigV4 signing call (one per AWS
    /// API request) prompts for user consent until a time-bounded
    /// grant covers the request. See `ConsentBroker`.
    public var requireApproval: Bool

    /// The `[profile <name>]` from `~/.aws/config` when `authMode == .ssoProfile`.
    public var ssoProfileName: String
    /// Read-only, populated from config discovery.
    public var ssoAccountId: String
    /// Read-only, populated from config discovery.
    public var ssoRoleName: String

    public init(accessKeyID: String = "",
                secretAccessKey: String = "",
                sessionToken: String = "",
                region: String = "",
                requireApproval: Bool = false,
                authMode: AWSAuthMode = .staticKeys,
                ssoProfileName: String = "",
                ssoAccountId: String = "",
                ssoRoleName: String = "") {
        self.authMode = authMode
        self.accessKeyID = accessKeyID
        self.secretAccessKey = secretAccessKey
        self.sessionToken = sessionToken
        self.region = region
        self.requireApproval = requireApproval
        self.ssoProfileName = ssoProfileName
        self.ssoAccountId = ssoAccountId
        self.ssoRoleName = ssoRoleName
    }

    /// True when credentials are configured enough to attempt signing.
    public var isUsable: Bool {
        switch authMode {
        case .staticKeys:
            return !accessKeyID.trimmingCharacters(in: .whitespaces).isEmpty
                && !secretAccessKey.isEmpty
        case .ssoProfile:
            return !ssoProfileName.trimmingCharacters(in: .whitespaces).isEmpty
        }
    }

    private enum CodingKeys: String, CodingKey {
        case authMode, accessKeyID, secretAccessKey, sessionToken, region
        case requireApproval, ssoProfileName, ssoAccountId, ssoRoleName
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        authMode        = try c.decodeIfPresent(AWSAuthMode.self, forKey: .authMode) ?? .staticKeys
        accessKeyID     = try c.decodeIfPresent(String.self, forKey: .accessKeyID) ?? ""
        secretAccessKey = try c.decodeIfPresent(String.self, forKey: .secretAccessKey) ?? ""
        sessionToken    = try c.decodeIfPresent(String.self, forKey: .sessionToken) ?? ""
        region          = try c.decodeIfPresent(String.self, forKey: .region) ?? ""
        requireApproval = try c.decodeIfPresent(Bool.self, forKey: .requireApproval) ?? false
        ssoProfileName  = try c.decodeIfPresent(String.self, forKey: .ssoProfileName) ?? ""
        ssoAccountId    = try c.decodeIfPresent(String.self, forKey: .ssoAccountId) ?? ""
        ssoRoleName     = try c.decodeIfPresent(String.self, forKey: .ssoRoleName) ?? ""
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        if authMode != .staticKeys { try c.encode(authMode, forKey: .authMode) }
        try c.encode(accessKeyID, forKey: .accessKeyID)
        try c.encode(secretAccessKey, forKey: .secretAccessKey)
        try c.encode(sessionToken, forKey: .sessionToken)
        try c.encode(region, forKey: .region)
        if requireApproval { try c.encode(true, forKey: .requireApproval) }
        if !ssoProfileName.isEmpty { try c.encode(ssoProfileName, forKey: .ssoProfileName) }
        if !ssoAccountId.isEmpty { try c.encode(ssoAccountId, forKey: .ssoAccountId) }
        if !ssoRoleName.isEmpty { try c.encode(ssoRoleName, forKey: .ssoRoleName) }
    }
}

/// Twilio API credentials for the Twilio REST API inside the VM.
///
/// Twilio authenticates with HTTP Basic auth — `Authorization: Basic
/// base64("<SID>:<secret>")` — where the pair is either an Account SID
/// (`AC…`) + Auth Token, or an API Key SID (`SK…`) + its secret. The SID
/// is identity (it appears in the request URL path, `/2010-04-01/Accounts/
/// <AccountSID>/…`), so it stays in profile.json; the secret is the secret,
/// stored in the encrypted vault.
///
/// This is a wire-swapped Bearer-equivalent (like Docker registry creds, NOT
/// like AWS): the guest gets a FAKE secret, and the proxy swaps the Basic
/// blob `base64("<SID>:<fake>")` → `base64("<SID>:<real>")` on requests to
/// `twilio.com`. The naked-secret swap is registered too, so an SDK that
/// sends the secret unencoded (e.g. as `TWILIO_AUTH_TOKEN`) is covered.
public struct TwilioCredential: Codable, Equatable, Sendable {
    /// Account SID (`AC…`) or API Key SID (`SK…`). Identity, not secret —
    /// it rides in the request path, so it stays in profile.json.
    public var sid: String
    /// Auth Token / API Key secret. Stored encrypted in the secrets vault.
    public var secret: String
    /// When true, every host-side fake→real swap of the Basic blob prompts
    /// for consent until a time-bounded grant covers it. See `ConsentBroker`.
    public var requireApproval: Bool

    public init(sid: String = "", secret: String = "", requireApproval: Bool = false) {
        self.sid = sid
        self.secret = secret
        self.requireApproval = requireApproval
    }

    /// True when both halves are present — enough to attempt a swap.
    public var isUsable: Bool {
        !sid.trimmingCharacters(in: .whitespaces).isEmpty && !secret.isEmpty
    }

    private enum CodingKeys: String, CodingKey { case sid, secret, requireApproval }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sid             = try c.decodeIfPresent(String.self, forKey: .sid) ?? ""
        secret          = try c.decodeIfPresent(String.self, forKey: .secret) ?? ""
        requireApproval = try c.decodeIfPresent(Bool.self, forKey: .requireApproval) ?? false
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        if !sid.isEmpty { try c.encode(sid, forKey: .sid) }
        if !secret.isEmpty { try c.encode(secret, forKey: .secret) }
        if requireApproval { try c.encode(true, forKey: .requireApproval) }
    }
}

/// One user-defined environment variable exported into the VM at
/// session prepare time. No proxy substitution — the value is written
/// verbatim into `proxy.env` (which `.bashrc` sources), so anything
/// the user doesn't want on the VM disk should NOT go here. Useful
/// for non-secret toggles like `MY_FEATURE_FLAG=1`, `RUST_LOG=debug`,
/// `DEBUG=app:*`, etc.
public struct EnvironmentVariable: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    /// POSIX env-var name. Anything outside `[A-Za-z_][A-Za-z0-9_]*`
    /// is stripped at materialization time so a stray space or `-`
    /// doesn't produce an unsourceable shell line.
    public var name: String
    /// Value. Shell-quoted on the way into `proxy.env`, so spaces,
    /// quotes, dollar signs etc. are safe.
    public var value: String

    public init(id: UUID = UUID(), name: String = "", value: String = "") {
        self.id = id
        self.name = name
        self.value = value
    }

    /// True when the entry has a non-empty, syntactically-valid name.
    /// Empty values are allowed (`export FOO=` clears the variable).
    public var isUsable: Bool {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return false }
        return EnvironmentVariable.isValidName(trimmed)
    }

    /// POSIX env-var name regex: leading [A-Za-z_], rest [A-Za-z0-9_].
    public static func isValidName(_ s: String) -> Bool {
        guard let first = s.first else { return false }
        if !(first.isLetter || first == "_") { return false }
        for c in s.dropFirst() {
            if !(c.isLetter || c.isNumber || c == "_") { return false }
        }
        return true
    }
}

/// An MCP server configured in a profile. At VM boot time the host
/// serializes these into the agent-appropriate config file (Claude Code
/// JSON or Codex TOML) and injects them into the guest.
public struct MCPServer: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID

    public var name: String

    public enum Transport: String, Codable, CaseIterable, Sendable {
        case http
        case stdio
    }
    public var transport: Transport

    public var command: String
    public var arguments: [String]

    public var url: String

    public var environment: [EnvironmentVariable]

    public var bearerTokenEnvVar: String

    public var bearerToken: String

    public var enabled: Bool

    /// When non-empty, this raw JSON is used as the server config
    /// instead of the structured fields above. Allows arbitrary
    /// MCP config shapes (OAuth blocks, custom fields, etc.).
    public var rawJSON: String

    public var startupTimeoutSec: Int?
    public var toolTimeoutSec: Int?

    /// OAuth state obtained by the host-side broker. When non-nil the
    /// bearer token is managed — the broker populates `bearerToken`
    /// from `oauthState.accessToken` and refreshes it on launch.
    public var oauthState: MCPOAuthState?

    public init(
        id: UUID = UUID(),
        name: String = "",
        transport: Transport = .http,
        command: String = "",
        arguments: [String] = [],
        url: String = "",
        environment: [EnvironmentVariable] = [],
        bearerTokenEnvVar: String = "",
        bearerToken: String = "",
        enabled: Bool = true,
        rawJSON: String = "",
        startupTimeoutSec: Int? = nil,
        toolTimeoutSec: Int? = nil,
        oauthState: MCPOAuthState? = nil
    ) {
        self.id = id
        self.name = name
        self.transport = transport
        self.command = command
        self.arguments = arguments
        self.url = url
        self.environment = environment
        self.bearerTokenEnvVar = bearerTokenEnvVar
        self.bearerToken = bearerToken
        self.enabled = enabled
        self.rawJSON = rawJSON
        self.startupTimeoutSec = startupTimeoutSec
        self.toolTimeoutSec = toolTimeoutSec
        self.oauthState = oauthState
    }

    public var urlHost: String? {
        guard transport == .http, let parsed = URL(string: url) else { return nil }
        return parsed.host
    }

    public var isUsable: Bool {
        let hasName = !name.trimmingCharacters(in: .whitespaces).isEmpty
        switch transport {
        case .stdio: return hasName && !command.trimmingCharacters(in: .whitespaces).isEmpty
        case .http:  return hasName && !url.trimmingCharacters(in: .whitespaces).isEmpty
        }
    }
}

/// OAuth tokens and client registration obtained by the host-side broker
/// for an HTTP MCP server. Persisted in the profile so the access token
/// can be refreshed across sessions without re-authorizing.
public struct MCPOAuthState: Codable, Equatable, Sendable {
    public var clientID: String
    public var clientSecret: String?
    public var authorizationEndpoint: String
    public var tokenEndpoint: String
    public var registrationEndpoint: String?
    public var accessToken: String
    public var refreshToken: String?
    public var expiresAt: Date?
    public var authorizedAt: Date
    public var callbackPort: UInt16?

    public init(
        clientID: String,
        clientSecret: String? = nil,
        authorizationEndpoint: String,
        tokenEndpoint: String,
        registrationEndpoint: String? = nil,
        accessToken: String,
        refreshToken: String? = nil,
        expiresAt: Date? = nil,
        authorizedAt: Date = Date(),
        callbackPort: UInt16? = nil
    ) {
        self.clientID = clientID
        self.clientSecret = clientSecret
        self.authorizationEndpoint = authorizationEndpoint
        self.tokenEndpoint = tokenEndpoint
        self.registrationEndpoint = registrationEndpoint
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.authorizedAt = authorizedAt
        self.callbackPort = callbackPort
    }
}

/// One agentic-coding profile: which tool, how it auths, what folder it
/// works against, and where its persistent disk lives.
/// A config file carried over whole rather than reduced to one attribute.
public struct ImportedConfigFile: Codable, Equatable, Sendable, Identifiable {
    public var id: String { path }
    /// Path relative to the guest's home, e.g. ".gitconfig". Validated on the
    /// way in — an absolute path or one containing ".." is rejected, so an
    /// imported file can never be written outside /home/ubuntu.
    public var path: String
    /// Sanitized body. Never contains a secret.
    public var contents: String
    /// How many secret-bearing lines were removed, so the UI can say so.
    public var strippedSecrets: Int
    /// Settings dropped or forced off because they don't work in the guest.
    public var disabled: [String]

    public init(path: String, contents: String, strippedSecrets: Int = 0,
                disabled: [String] = []) {
        self.path = path
        self.contents = contents
        self.strippedSecrets = strippedSecrets
        self.disabled = disabled
    }

    /// Rejects anything that isn't a plain relative path under the home dir.
    public static func isSafeRelativePath(_ p: String) -> Bool {
        guard !p.isEmpty, !p.hasPrefix("/"), !p.hasPrefix("~") else { return false }
        let parts = p.split(separator: "/", omittingEmptySubsequences: false)
        return !parts.contains("..") && !parts.contains("") && !p.contains("\\0")
    }
}

/// How an approved coding task leaves the board: merged into the branch it
/// came from (the default), or opened as a pull request on the forge.
public enum TaskFinish: String, Codable, CaseIterable, Sendable {
    case merge
    case pullRequest

    /// UserDefaults key mirroring the Preferences template's choice.
    public static let appDefaultKey = "codingTasks.finish"

    /// The app-wide default (Preferences). Merge unless set otherwise.
    public static var appDefault: TaskFinish {
        get {
            (UserDefaults.standard.string(forKey: appDefaultKey)).flatMap(TaskFinish.init(rawValue:)) ?? .merge
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: appDefaultKey) }
    }

    /// The effective choice: the task's own, else its workspace's, else the
    /// app's.
    public static func resolve(task: TaskFinish?, workspace: TaskFinish?,
                               app: TaskFinish) -> TaskFinish {
        task ?? workspace ?? app
    }

    public var label: String {
        switch self {
        case .merge: return NSLocalizedString("Merge into the branch", comment: "task finish preference")
        case .pullRequest: return NSLocalizedString("Open a pull request", comment: "task finish preference")
        }
    }
}

/// How much Kimi Code asks before acting in a workspace. The VM is the
/// sandbox and Bromure's host-side guardrails watch its traffic, so the
/// default is Kimi's "Never Ask" mode (`--auto`): no tool approvals at all,
/// Bromure's own MCP tools included, and Kimi answers its own questions and
/// plan exits. "Ask When Needed" (`--yolo`, Kimi's former YOLO mode) still
/// runs ordinary commands and edits WITHOUT asking — it only stops before
/// sensitive files (.env, SSH keys), dangerous commands (rm -rf, shutdown),
/// leaving Plan mode, and when the agent has a question. The UI labels it by
/// that behavior ("Ask before sensitive actions"), since "ask when needed"
/// reads as if routine commands were approved one by one. Kimi has no working per-tool allow list (it ignores
/// `[[permission.rules]]`), so the mode is the only lever — passed on every
/// interactive launch and resume (a resume without it falls back to Kimi's
/// "Always Ask").
public enum KimiApprovals: String, Codable, CaseIterable, Sendable {
    case neverAsk
    case askWhenNeeded

    /// The Kimi Code flag for an interactive launch. Never combined with
    /// `--prompt` (Kimi refuses it; a one-shot run never asks anyway).
    public var launchFlag: String {
        switch self {
        case .neverAsk: return "--auto"
        case .askWhenNeeded: return "--yolo"
        }
    }

    public var label: String {
        switch self {
        case .neverAsk: return NSLocalizedString("Never ask", comment: "Kimi approvals setting")
        case .askWhenNeeded: return NSLocalizedString("Ask before sensitive actions", comment: "Kimi approvals setting: --yolo (Kimi’s Ask When Needed mode); ordinary commands still run without asking")
        }
    }
}

public struct Profile: Codable, Identifiable, Equatable, Sendable {
    public enum Tool: String, Codable, CaseIterable, Sendable {
        case claude
        case codex
        case grok
        case kimi
        case omp
        /// Hermes Agent (Nous Research, the `hermes` CLI). Provider-
        /// switchable like omp -- it reuses omp's provider fields
        /// (`ompProvider`/`ompBaseURL`/`ompModel`) -- and API-key only.
        case hermes
        /// Muse Code (Meta, the `muse` CLI): Muse Spark models on
        /// api.meta.ai, by API key (`META_API_KEY`) or a Meta sign-in.
        case muse
        public var displayName: String {
            switch self {
            case .claude: return "Claude Code"
            case .codex:  return "Codex"
            case .grok:   return "Grok Build"
            case .kimi:   return "Kimi Code"
            case .omp:    return "Oh My Pi"
            case .hermes: return "Hermes Agent"
            case .muse:   return "Muse Code"
            }
        }

        /// An agent that reaches any of `OmpProvider`'s providers natively,
        /// switched by a setting (omp, Hermes) rather than tied to one.
        public var switchesProvider: Bool { self == .omp || self == .hermes }

        /// Hermes starts only on a model the workspace names (Models
        /// settings, or the workspace's own pick): with none, its sessions
        /// are saved without one and can't be reopened ("storage_unavailable").
        /// Not startable until then; the workspace's settings still save.
        public var needsModelToStart: Bool { self == .hermes }

        /// The guest variable carrying Hermes's (stand-in) provider key: the
        /// bashrc `hermes()` wrapper hands it to Hermes as its provider's
        /// variable at launch.
        public static let hermesKeyVariable = "BROMURE_HERMES_API_KEY"
        /// True when this tool reports run completion through its own
        /// per-tab hooks — a trustworthy "the agent is finished" signal the
        /// automation engine can stamp, chain, and tear down a clone on.
        ///
        /// Claude Code (`Stop` hook), Kimi Code (`[[hooks]]` event = "Stop",
        /// plus a clean exit from its one-shot `--prompt` mode), Codex
        /// (`[[hooks.Stop]]` in ~/.codex/config.toml, seeded with its trust
        /// by agentd `_seed_codex_hooks`) and Grok (the same
        /// ~/.claude/settings.json Stop hook as Claude) all qualify. A tool
        /// left out here never completes a run: its tab stays open and the
        /// run reads as running for days, since the proxy's silence
        /// heuristic doesn't report for hook-driven agents
        /// (`ACAppDelegate.hookDrivenAgents`, the UI-side twin).
        public var hasReliableDoneSignal: Bool {
            switch self {
            // Muse Code: its own `Stop` hook in ~/.config/muse/settings.json.
            case .claude, .kimi, .codex, .grok, .muse: return true
            // omp drives its per-tab sidebar dot via a turn hook (loaded with
            // --hook; see Profile bashrc), but its "done" isn't yet trusted for
            // automation teardown/chaining — automation uses the worktree-exit
            // reporter fallback until the hook path is hardened.
            case .omp: return false
            // Hermes reports through its shell hooks (hermes-hook.py), but
            // they run in its shared gateway and find their tab through
            // Hermes's session registry: like omp's, its "done" drives the
            // dot, not yet automation teardown/chaining (the worktree-exit
            // reporter does that).
            case .hermes: return false
            }
        }

        /// Env-var name the in-VM init script writes the API key to when
        /// auth mode is .token.
        ///
        /// omp is provider-agnostic; this returns its DEFAULT provider's env
        /// var (Anthropic). When a profile pins a different `ompProvider`,
        /// callers with the `ToolSpec` in scope use
        /// `ToolSpec.effectiveOmpProvider.apiKeyEnvVar` instead.
        public var apiKeyEnvVar: String {
            switch self {
            case .claude: return "ANTHROPIC_API_KEY"
            case .codex:  return "OPENAI_API_KEY"
            case .grok:   return "XAI_API_KEY"
            case .kimi:   return "MOONSHOT_API_KEY"
            case .omp:    return "ANTHROPIC_API_KEY"
            case .hermes: return "ANTHROPIC_API_KEY"
            case .muse:   return MuseCode.apiKeyVariable
            }
        }

        /// Env exports that pin this tool at the local engine serving
        /// `model`. The model name must match what the engine reports in
        /// `/v1/models` (we launch it with `--model <repo>`, so it's the
        /// repo). Keys are dummies — the engine ignores them.
        ///
        /// Claude Code resolves *several* model slots (main + small/fast +
        /// the opus/sonnet/haiku aliases the `/model` picker maps to); we
        /// point every slot at the one local model so no slot falls back to
        /// a cloud model the engine doesn't serve.
        /// `context`: the model's window. Claude takes a model it doesn't know
        /// for one with a million tokens, and would never compact in time.
        public func localEnvExports(model: String, key: String, context: Int? = nil) -> [(name: String, value: String)] {
            // Target the MITM sentinel host (not loopback): the request goes
            // through the proxy, so local inference gets the same prompt-injection
            // detection + trace capture as cloud. The MITM forwards to the on-host
            // engine. (Codex configures its base URL via config.toml separately.)
            let base = "https://\(InferenceService.localMitmHost)"
            switch self {
            case .claude:
                // ANTHROPIC_AUTH_TOKEN (sent as `Authorization: Bearer`),
                // NOT ANTHROPIC_API_KEY (`x-api-key`): vllm-mlx's --api-key
                // only checks Bearer, so x-api-key 401s. Use only one of them
                // — setting both makes Claude Code warn about conflicting auth.
                // Disable non-essential traffic so telemetry / bootstrap /
                // mcp-registry don't spray the engine with 404s (and don't
                // carry the key off to api.anthropic.com).
                return [
                    ("ANTHROPIC_BASE_URL", base),
                    ("ANTHROPIC_AUTH_TOKEN", key),
                    ("ANTHROPIC_MODEL", model),
                    ("ANTHROPIC_SMALL_FAST_MODEL", model),
                    ("ANTHROPIC_DEFAULT_OPUS_MODEL", model),
                    ("ANTHROPIC_DEFAULT_SONNET_MODEL", model),
                    ("ANTHROPIC_DEFAULT_HAIKU_MODEL", model),
                    ("CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC", "1"),
                ] + (context.map { [("CLAUDE_CODE_MAX_CONTEXT_TOKENS", String($0))] } ?? [])
            case .codex:
                // Codex doesn't redirect via env — it uses the Responses API
                // and a config-file provider. The real wiring is a
                // `~/.codex/config.toml` model_provider with wire_api="chat"
                // (written by SessionDisk). We still export the dummy key the
                // provider's env_key points at.
                return [
                    ("OPENAI_API_KEY", key),
                ]
            case .grok:
                // The grok CLI's "Custom Models Endpoint" (verified against
                // grok 0.2.x README): GROK_MODELS_BASE_URL + XAI_API_KEY.
                // Setting models_base_url switches grok to API-key auth
                // (Authorization: Bearer), so it never triggers the browser
                // login. The model list is fetched from {base}/models.
                // (The older GROK_BASE_URL/GROK_API_KEY are ignored by this
                // CLI — they're what left grok stuck on the OAuth screen.)
                return [
                    ("GROK_MODELS_BASE_URL", "\(base)/v1"),
                    ("XAI_API_KEY", key),
                ]
            case .kimi:
                // Kimi Code doesn't read provider credentials from the shell
                // env — the only env-driven model wiring is the KIMI_MODEL_*
                // override family, which fully defines an ad-hoc provider and
                // takes precedence over config.toml. Point it at the engine's
                // OpenAI-compatible surface.
                return [
                    ("KIMI_MODEL_PROVIDER_TYPE", "openai"),
                    ("KIMI_MODEL_BASE_URL", "\(base)/v1"),
                    ("KIMI_MODEL_API_KEY", key),
                    ("KIMI_MODEL_NAME", model),
                    ("KIMI_CODE_NO_AUTO_UPDATE", "1"),
                    ("KIMI_DISABLE_TELEMETRY", "1"),
                ]
            case .omp:
                // Local omp is wired through a models.yml OpenAI-compatible
                // provider (`bromure`) that SessionDisk stages, pointing at the
                // on-host engine via the MITM sentinel host. That provider's
                // `apiKeyEnv` is OPENAI_API_KEY, so we export the dummy key
                // here (the engine ignores it). The base URL + model live in
                // models.yml; the `--model` at launch matches its entry.
                //
                // A local model can take a long time to produce its first
                // token (cold load, big prompt, slow hardware); omp's default
                // first-event timeout would abort the stream. Give it 30 min.
                _ = (model, base)
                return [
                    ("OPENAI_API_KEY", key),
                    ("PI_STREAM_FIRST_EVENT_TIMEOUT_MS", "1800000"),
                ]
            case .hermes:
                // Local Hermes runs on a `custom` endpoint (the engine via
                // the MITM sentinel host), staged into ~/.hermes/config.yaml
                // with `key_env: OPENAI_API_KEY`; the dummy key rides in
                // Hermes's own variable (see SessionDisk.hermesKeyVariable).
                _ = (model, base)
                return [(Self.hermesKeyVariable, key)]
            case .muse:
                // Muse Code runs on Meta's models only (ModelAgent
                // .runsOtherProviders): never pointed at a local engine.
                _ = (model, base, key)
                return []
            }
        }
    }

    /// The upstream provider an `omp` workspace talks to. omp is
    /// provider-agnostic (60+ providers); Bromure ties each into one path so
    /// the API-key field, the MITM swap host, and the default `--model` are
    /// well-defined. Anthropic's ToS forbid using a Claude *subscription*
    /// outside Claude Code, so omp is API-key only here (no OAuth). `.custom`
    /// is any OpenAI-compatible endpoint (base URL supplied by the user);
    /// local on-device inference is the profile's `authMode == .local`, not a
    /// provider here.
    public enum OmpProvider: String, Codable, CaseIterable, Sendable {
        case anthropic
        case openai
        case xai
        case zai
        case custom
        /// Nous Portal (a subscription sign-in) — Hermes only: omp has no
        /// such provider, and the omp picker leaves it out (`ompChoices`).
        case nous

        public static let `default`: OmpProvider = .anthropic

        /// The providers omp itself can be switched to.
        public static var ompChoices: [OmpProvider] { allCases.filter { $0 != .nous } }

        public var displayName: String {
            switch self {
            case .anthropic: return "Anthropic (Claude)"
            case .openai:    return "OpenAI"
            case .xai:       return "xAI (Grok)"
            case .zai:       return "z.ai (GLM)"
            case .custom:    return "Custom (OpenAI-compatible)"
            case .nous:      return "Nous Portal"
            }
        }

        /// Env var omp reads the API key from for this provider.
        public var apiKeyEnvVar: String {
            switch self {
            case .anthropic:        return "ANTHROPIC_API_KEY"
            case .openai, .custom:  return "OPENAI_API_KEY"
            case .xai:              return "XAI_API_KEY"
            case .zai:              return "ZAI_API_KEY"
            // A sign-in, not a key: Hermes reads its login from auth.json.
            case .nous:             return ""
            }
        }

        /// The upstream API host the MITM scopes the fake→real key swap to.
        /// Empty for `.custom` (host is derived from the user's base URL).
        public var apiHost: String {
            switch self {
            case .anthropic: return "api.anthropic.com"
            case .openai:    return "api.openai.com"
            case .xai:       return "api.x.ai"
            case .zai:       return "api.z.ai"
            case .custom, .nous: return ""
            }
        }

        /// A fuzzy `--model` default omp will resolve (or nil to let omp pick
        /// its own default for the provider).
        public var defaultModel: String? {
            switch self {
            case .anthropic: return "sonnet"
            case .openai:    return "gpt-5.2"
            case .xai:       return "grok"
            case .zai:       return "glm-5.3-flash"
            case .custom, .nous: return nil
            }
        }

        /// `.custom` needs a user-supplied OpenAI-compatible base URL staged
        /// into `~/.omp/agent/models.yml`.
        public var needsBaseURL: Bool { self == .custom }
    }

    public enum AuthMode: String, Codable, CaseIterable, Sendable {
        case token         // user-supplied API key, injected as env var
        case subscription  // user runs `claude login` / `codex login` in the VM
        case bedrock       // AWS Bedrock via SSO or static IAM keys
        case local         // on-host vllm-mlx engine; tool pinned via base-URL env

        public var displayName: String {
            switch self {
            case .token:        return "API token"
            case .subscription: return "Subscription (interactive login)"
            case .bedrock:      return "Bedrock (AWS)"
            case .local:        return "Local model"
            }
        }
    }

    /// Configuration for one coding agent inside a profile. The `tool`
    /// field is the discriminator. Used both for the profile's primary
    /// agent (the one auto-launched in the first kitty) and any
    /// additional agents the user wants pre-configured.
    public struct ToolSpec: Codable, Equatable, Sendable, Identifiable {
        public var tool: Tool
        public var authMode: AuthMode
        /// Cleartext API key. Only honored when `authMode == .token`.
        public var apiKey: String?
        /// Catalog id (or HF repo) of the local model to serve this tool.
        /// Only honored when `authMode == .local`.
        public var localModelID: String?
        /// When true, every fake→real swap of this tool's API key
        /// prompts on the host. See `ConsentBroker`.
        public var requireApproval: Bool
        /// Upstream provider for an `omp` tool (nil ⇒ the default, Anthropic).
        /// Ignored for every other tool and when `authMode == .local`.
        public var ompProvider: OmpProvider?
        /// OpenAI-compatible base URL for `ompProvider == .custom`.
        public var ompBaseURL: String?
        /// Optional `--model` override for omp (fuzzy, e.g. "opus", "gpt-5.2").
        /// nil ⇒ the provider's default model (or the local sentinel in local
        /// mode).
        public var ompModel: String?

        public var id: Tool { tool }

        /// The effective omp provider (default Anthropic). Only meaningful
        /// when `tool == .omp`.
        public var effectiveOmpProvider: OmpProvider {
            ompProvider ?? .default
        }

        public init(tool: Tool, authMode: AuthMode = .token,
                    apiKey: String? = nil, localModelID: String? = nil,
                    requireApproval: Bool = false,
                    ompProvider: OmpProvider? = nil,
                    ompBaseURL: String? = nil,
                    ompModel: String? = nil) {
            self.tool = tool
            self.authMode = authMode
            self.apiKey = apiKey
            self.localModelID = localModelID
            self.requireApproval = requireApproval
            self.ompProvider = ompProvider
            self.ompBaseURL = ompBaseURL
            self.ompModel = ompModel
        }

        private enum CodingKeys: String, CodingKey {
            case tool, authMode, apiKey, localModelID, requireApproval
            case ompProvider, ompBaseURL, ompModel
        }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            tool            = try c.decode(Tool.self, forKey: .tool)
            authMode        = try c.decodeIfPresent(AuthMode.self, forKey: .authMode) ?? .token
            apiKey          = try c.decodeIfPresent(String.self, forKey: .apiKey)
            localModelID    = try c.decodeIfPresent(String.self, forKey: .localModelID)
            requireApproval = try c.decodeIfPresent(Bool.self, forKey: .requireApproval) ?? false
            ompProvider     = try c.decodeIfPresent(OmpProvider.self, forKey: .ompProvider)
            ompBaseURL      = try c.decodeIfPresent(String.self, forKey: .ompBaseURL)
            ompModel        = try c.decodeIfPresent(String.self, forKey: .ompModel)
        }
        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(tool, forKey: .tool)
            try c.encode(authMode, forKey: .authMode)
            try c.encodeIfPresent(apiKey, forKey: .apiKey)
            try c.encodeIfPresent(localModelID, forKey: .localModelID)
            if requireApproval { try c.encode(true, forKey: .requireApproval) }
            try c.encodeIfPresent(ompProvider, forKey: .ompProvider)
            try c.encodeIfPresent(ompBaseURL, forKey: .ompBaseURL)
            try c.encodeIfPresent(ompModel, forKey: .ompModel)
        }

        /// The `--model` value omp launches with (nil ⇒ let omp use its
        /// provider default). Local mode prefers `localFallback` — the
        /// RESOLVED served name (catalog repo / server id) the caller
        /// computed — over the raw `localModelID`, which stores the catalog
        /// ID: staging the ID sent omp requests the engine 400s ("Model not
        /// downloaded: qwen3-coder-next-mlx-mxfp4").
        public func resolvedOmpModel(localFallback: String?) -> String? {
            guard tool == .omp else { return nil }
            if let m = ompModel?.trimmingCharacters(in: .whitespaces), !m.isEmpty {
                return m
            }
            if authMode == .local {
                return localFallback ?? (localModelID?.isEmpty == false ? localModelID : nil)
            }
            return effectiveOmpProvider.defaultModel
        }
    }

    public var id: UUID
    public var name: String
    /// **Primary** coding agent — the one auto-launched in the first
    /// kitty tab when the session opens. Additional pre-configured
    /// agents live in `additionalTools`.
    public var tool: Tool
    public var authMode: AuthMode

    /// Plaintext API token. Stored encrypted in the profile dir (via
    /// ProfileSecrets), not in the keychain — the agentic-coding base image is
    /// the only consumer and it lives on the same Mac.
    public var apiKey: String?

    /// PRIMARY-tool omp settings (mirrors `ToolSpec.omp*` for additional
    /// tools). Only meaningful when `tool == .omp`; nil ⇒ the default provider.
    public var ompProvider: OmpProvider?
    public var ompBaseURL: String?
    public var ompModel: String?

    /// Other coding agents the user wants available in this profile.
    /// Each gets its env var exported (token mode) and its `<tool>
    /// login` flow callable (subscription mode), but is not
    /// auto-launched — the user runs it manually from a new tab.
    /// Cannot contain the primary tool; uniqued on save.
    public var additionalTools: [ToolSpec]

    /// Absolute host paths of folders shared into the VM. Each folder is
    /// mounted at /home/ubuntu/<basename>. Empty → no folder mounts.
    /// Capped at 8 by the base image's fstab pre-allocation.
    public var folderPaths: [String]
    /// The folders of `folderPaths` the VM may only read. Their virtiofs
    /// share is read-only in the hypervisor (`VZSharedDirectory(readOnly:)`):
    /// no write reaches the Mac, whatever runs in the guest, root included.
    public var readOnlyFolderPaths: [String] = []

    /// What a boot attaches for the shared folders: each path, marked when
    /// read-only. A change to it needs a cold boot (the shares are fixed in
    /// the VM's configuration), like adding or removing a folder.
    public var folderShareSignature: [String] {
        folderPaths.map { isFolderReadOnly($0) ? "ro:" + $0 : $0 }
    }

    /// `path` (one of `folderPaths`) is shared read-only. Compared as the
    /// same folder, not the same string (`/x/` is `/x`, a symlink is its
    /// target, `/X` is `/x` on a case-insensitive disk): an entry spelled
    /// differently by the API must not quietly mount read-write. Any doubt
    /// errs toward read-only.
    public func isFolderReadOnly(_ path: String) -> Bool {
        Self.isReadOnly(path, keys: Set(readOnlyFolderPaths.map(Self.folderKey)))
    }

    /// The entries of `readOnly` that mark one of `folders` (compared as
    /// `isFolderReadOnly` does, so what's read-only stays so). A mark left
    /// for a folder no longer shared would come back with it: re-added by an
    /// editor that only writes `folderPaths` (the remote menu, a document),
    /// it'd silently mount read-only instead of a new share's read-write
    /// (Finding: "Remote menu keeps a removed folder's read-only setting
    /// when it is added again"). Every load and document merge decodes
    /// through here.
    static func readOnly(_ readOnly: [String], of folders: [String]) -> [String] {
        guard !readOnly.isEmpty else { return [] }
        // A mark stays when `isFolderReadOnly` would find one of `folders`
        // read-only by it: the same folder, or the spelling of one that
        // couldn't be looked up.
        let keys = Set(folders.flatMap { [folderKey($0), spellingKey($0)] })
        return readOnly.filter { keys.contains(folderKey($0)) }
    }

    /// `path` is one of the read-only folders `keys` (their `folderKey`s)
    /// name: the same folder, or an entry that couldn't be looked up here
    /// (missing, not readable) spelled like it, case ignored.
    static func isReadOnly(_ path: String, keys: Set<String>) -> Bool {
        keys.contains(folderKey(path)) || keys.contains(spellingKey(path))
    }

    /// The folder `path` names: a folder that exists is its volume and file
    /// number, which tells `Repo` from `repo` on a case-sensitive volume
    /// and makes them one folder on a case-insensitive one. A path that
    /// doesn't exist here (not created yet, another machine's) falls back
    /// to its spelling, with case ignored: errs toward read-only.
    static func folderKey(_ path: String) -> String {
        let resolved = resolvedFolderPath(path)
        if let a = try? FileManager.default.attributesOfItem(atPath: resolved),
           let volume = (a[.systemNumber] as? NSNumber)?.uint64Value,
           let file = (a[.systemFileNumber] as? NSNumber)?.uint64Value {
            return "file:\(volume):\(file)"
        }
        return spellingKey(path)
    }

    /// The key of a path that couldn't be looked up: its spelling, case ignored.
    static func spellingKey(_ path: String) -> String { "path:" + resolvedFolderPath(path).lowercased() }

    private static func resolvedFolderPath(_ path: String) -> String {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            .standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// Public half of the SSH key generated for this profile, for the user
    /// to paste into github.com/settings/keys. nil if the user opted out.
    public var sshPublicKey: String?

    /// HTTPS personal-access tokens, one per forge host. Each one is
    /// written to ~/.git-credentials in the VM so plain `git clone https://…`
    /// just works, and (for github.com / gitlab.com) into the matching CLI
    /// config so `gh` / `glab` auth without a separate login step.
    public var gitHTTPSCredentials: [GitHTTPSCredential]

    /// True when a usable github.com credential is present — the VM's `gh`
    /// is then authenticated (GH_TOKEN + ~/.git-credentials, see
    /// SessionDisk), so PR flows like `gh pr create` work. Host matching
    /// mirrors SessionDisk's GH_TOKEN rule.
    public var hasGitHubCredential: Bool {
        gitHTTPSCredentials.contains { cred in
            guard cred.isUsable else { return false }
            let h = cred.host.lowercased()
            return h == "github.com" || h.hasSuffix(".github.com")
        }
    }

    /// User-defined manual swap rules for the MITM proxy. Real values
    /// stay on the host; the VM's env carries fakes. See ManualToken.
    public var manualTokens: [ManualToken]

    /// Credentials the VM created through an API (STS, iam:CreateAccessKey,
    /// registry and cluster logins …) and the proxy kept on the host,
    /// handing the VM fakes. Saved here so the fakes keep working after a
    /// restart. See `MintedCredential`.
    public var mintedCredentials: [MintedCredential] = []

    /// Pre-existing SSH private keys the user has pointed at this
    /// profile. Loaded into the bromure ssh-agent at every session
    /// launch alongside the auto-generated key.
    public var importedSSHKeys: [ImportedSSHKey]

    /// Plain key=value environment variables exported into the VM via
    /// `proxy.env`. No proxy substitution — meant for non-secret
    /// toggles, log levels, feature flags, etc. Empty by default.
    public var environmentVariables: [EnvironmentVariable]

    /// How aggressively the proxy records traffic for this profile.
    /// Default `.off` — opt-in because higher levels write request/
    /// response bodies (encrypted) to disk.
    public var traceLevel: TraceLevel

    /// When true, sessions running under this profile do NOT stream
    /// metadata to bromure.io even if the Mac is enrolled. The trace
    /// inspector still records locally per `traceLevel`. Default
    /// false — managed mode (= enrolled) implies streaming on; this
    /// flag is the per-profile escape hatch ("I'm prototyping
    /// against my personal Anthropic key, my admin doesn't need to
    /// see this"). Mirrors a similar opt-out on Bromure Web.
    public var privateMode: Bool

    /// When true, the workspace's embedded browser keeps its Chromium profile
    /// (cookies, logins, history) on an encrypted per-workspace disk between
    /// sessions, so the agent stays signed in to sites. Default false — the
    /// browser is fully ephemeral (a clean profile discarded on close).
    public var browserPersistent: Bool

    /// Whether the embedded browser may upload files via the in-page file
    /// picker (and the host file-transfer bridge). Default true.
    public var browserAllowUploads: Bool
    /// Whether the embedded browser may download files. Default true.
    public var browserAllowDownloads: Bool
    /// Whether the embedded browser may use the camera (getUserMedia video).
    /// Default false — the host camera is never exposed unless you opt in.
    public var browserWebcam: Bool
    /// Whether the embedded browser may use the microphone. Default false.
    public var browserMicrophone: Bool
    /// The workspace has no embedded browser: the pane stays empty and the
    /// agents' `browser` MCP tools refuse. The browser runs in its own VM,
    /// outside this workspace's network policy, so an agent driving it
    /// could reach any site -- a strict workspace may want it off. Default
    /// false (the browser is available).
    public var browserDisabled: Bool

    /// True when a setting that only applies at browser boot differs from
    /// `other`; a live browser must be restarted to pick the change up.
    public func browserBootSettingsDiffer(from other: Profile) -> Bool {
        browserPersistent != other.browserPersistent
            || browserAllowUploads != other.browserAllowUploads
            || browserAllowDownloads != other.browserAllowDownloads
            || browserWebcam != other.browserWebcam
            || browserMicrophone != other.browserMicrophone
    }

    /// **Fusion** configuration. The agents whose answers are fused on a
    /// Claude-Code text turn (any subset of the configured providers, 1–3).
    /// Fusion engages per-session from the title-bar toggle; it's only
    /// engageable when `fusionConfigurable` (≥2 of these have a usable
    /// credential). Empty = nothing selected yet.
    public var fusionLegs: Set<Tool>
    /// Provider whose model judges + synthesizes the fused answer.
    public var fusionJudgeProvider: Tool?
    /// The judge model id (e.g. "claude-opus-4-8", or a local model id when
    /// `fusionJudgeLocal`). nil → engine default.
    public var fusionJudgeModel: String?

    /// **Local Fusion leg** — a local model fused in alongside the cloud
    /// legs (Fusion calls it host-side on the loopback engine). A catalog
    /// id; nil = no local leg. Independent of the per-tool `.local` agent
    /// auth — this is purely "also fuse this local model's answer".
    public var fusionLocalLeg: String?
    /// When true, the Fusion judge runs on the local engine (the model is
    /// `fusionJudgeModel`, a local catalog id) instead of a cloud provider.
    public var fusionJudgeLocal: Bool

    /// **Routing** — top-level, per-profile backend selection for the
    /// coding agent's LLM traffic. Orthogonal to Fusion (which is an
    /// *identity* concern). Selecting `.local` auto-engages
    /// MITM interception; the user never flips a separate "mitm on" switch.
    public enum Routing: String, Codable, CaseIterable, Sendable {
        /// Pass-through to the real cloud upstream (today's behaviour).
        case cloud
        /// Always serve from the local on-host inference engine.
        case local

        public var displayName: String {
            switch self {
            case .cloud:  return "Cloud"
            case .local:  return "Local"
            }
        }
    }

    /// Backend routing for this profile's agent LLM calls. Default `.cloud`.
    public var modelRouting: Routing

    /// Catalog id (or raw HF repo) of the model the local engine should
    /// serve when routing is `.local`. nil → engine default /
    /// no model selected yet.
    public var activeModelID: String?

    /// Base URL of a user-supplied OpenAI-compatible inference server (vLLM,
    /// Ollama, LM Studio, llama-server, …) that serves this profile's local
    /// model instead of the built-in in-process MLX engine. nil/empty →
    /// built-in engine. When set, `activeModelID` names a model by the id
    /// THAT server knows (e.g. `qwen3:32b` on Ollama), not a catalog id.
    public var localEngineURL: String?
    /// Optional bearer token `localEngineURL` requires (vLLM `--api-key`).
    public var localEngineAPIKey: String?
    /// The local model's context window from the Models settings (entered or
    /// probed) — set on the launch copy by the models overlay, never saved.
    /// Wins over the server's advertised value and the 128K fallback.
    public var localModelContextWindow: Int? = nil
    /// The context window on omp's own Models row: omp switched natively to a
    /// custom OpenAI-compatible server, or omp's local-route model (wins over
    /// `localModelContextWindow` for omp's models.yml). Launch copy only.
    public var ompContextWindow: Int? = nil
    /// The providers configured in Settings → Models that omp isn't on, so
    /// its model picker still offers them (the assigned one stays the
    /// default). Launch copy only.
    public var ompExtraProviders: [OmpExtraProvider] = []

    /// One provider omp can switch to besides its own.
    public struct OmpExtraProvider: Equatable, Sendable {
        public var provider: ModelProvider
        /// The real key (swapped in on `host` only); empty for a keyless server.
        public var apiKey: String
        /// OpenAI-compatible base URL (an entry in omp's models.yml); nil for
        /// a provider omp reaches natively from its key's env var.
        public var baseURL: String?
        /// The model ids offered for an OpenAI-compatible one.
        public var models: [String]

        public init(provider: ModelProvider, apiKey: String, baseURL: String?, models: [String]) {
            self.provider = provider
            self.apiKey = apiKey
            self.baseURL = baseURL
            self.models = models
        }

        /// The env var omp reads its key from.
        public var envVar: String {
            if baseURL == nil, let op = provider.ompProvider { return op.apiKeyEnvVar }
            return "BROMURE_OMP_\(provider.rawValue.uppercased())_API_KEY"
        }
        /// Where its key is swapped in.
        public var host: String? {
            if let baseURL { return URL(string: baseURL)?.host?.lowercased() }
            return provider.ompProvider?.apiHost
        }
        /// Its provider name in omp's models.yml.
        public var yamlName: String { "bromure-\(provider.rawValue)" }
        /// The provider as omp names it (its own slug for a native one).
        public var ompSlug: String {
            if baseURL == nil, let op = provider.ompProvider { return op.rawValue }
            return yamlName
        }
    }

    /// Per-workspace override of the global model settings. nil ⇒ this workspace
    /// inherits `ModelSettingsStore.shared` (the Preferences → Models config).
    /// Non-nil ⇒ a complete `ModelSettings` (seeded from the global one when the
    /// override is turned on) that this workspace uses instead. Edited via the
    /// Models pane inside the workspace editor and committed with Save/Cancel.
    public var modelOverride: ModelOverride? = nil

    /// `localEngineURL` normalized to a server-root base URL, or nil when the
    /// built-in engine serves this profile.
    public var localEngineBaseURL: URL? { Profile.normalizedEngineBase(localEngineURL) }

    /// The concrete model id `.local` agents are configured with — what the
    /// engine actually serves: the catalog entry's repo for the built-in
    /// engine (it registers models under their repo), or the custom server's
    /// own id verbatim. Agents see this real name (their capability lookups,
    /// context sizing, and UI all key off the model name); the repair proxy
    /// only steps in to remap retired names after a host-side model switch.
    public var localAgentModelName: String? {
        guard let id = activeModelID, !id.isEmpty else { return nil }
        if localEngineBaseURL != nil { return id }
        #if canImport(SandboxEngine)
        return CatalogStore.shared.resolve(id)?.repo ?? id
        #else
        // Client mirror (iOS/visionOS): no local catalog — the server
        // resolves catalog ids to repos; the raw id is display-only here.
        return id
        #endif
    }

    /// Normalize a user-typed engine URL to a server-root base: defaults the
    /// scheme to http (loopback engines rarely have TLS) and strips a pasted
    /// OpenAI-style `/v1` suffix — endpoints are joined as `{base}/v1/...`.
    public static func normalizedEngineBase(_ raw: String?) -> URL? {
        guard var s = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !s.isEmpty else { return nil }
        if !s.contains("://") { s = "http://" + s }
        while s.hasSuffix("/") { s.removeLast() }
        if s.lowercased().hasSuffix("/v1") { s.removeLast(3) }
        while s.hasSuffix("/") { s.removeLast() }
        return URL(string: s)
    }

    /// Whether the user has consented to swap the Claude subscription
    /// OAuth tokens (access + refresh) on disk for proxy-side fakes.
    /// `unset` = haven't asked yet (proxy will prompt on first clean
    /// `sk-ant-oat01-…` it sees on anthropic.com). `accepted` = swap
    /// is active; the proxy keeps the real tokens and the VM holds
    /// fakes. `declined` = user said "Never for this profile" — proxy
    /// must not prompt or call into the VM agent again for this
    /// profile.
    public var subscriptionTokenSwap: SubscriptionTokenSwapState

    /// Same three-state swap consent as `subscriptionTokenSwap`, but
    /// scoped to the Codex / ChatGPT OAuth tokens (`~/.codex/auth.json`
    /// — access, refresh, id_token). Independent of the Claude one
    /// because a profile may use either or both providers via
    /// `additionalTools`.
    public var codexTokenSwap: SubscriptionTokenSwapState

    /// When set, the host already holds the user's real Claude OAuth
    /// access + refresh tokens — typically because the user said
    /// "save as default" after a swap on a previous profile (or saved
    /// them in Preferences). New sessions for this profile mint fakes
    /// from these reals at boot, register the swap, and seed the VM's
    /// credentials file without prompting. Stored encrypted on disk
    /// alongside the rest of the profile's secrets.
    public var defaultClaudeTokens: StoredOAuthTokens?

    /// Codex equivalent of `defaultClaudeTokens` — access + refresh +
    /// id_token. Same auto-seed-at-boot semantics.
    public var defaultCodexTokens: StoredOAuthTokens?

    /// Pre-configured Kubernetes contexts. At session prep we
    /// generate a synthetic ~/.kube/config in the VM and register the
    /// real credentials with the proxy for upstream substitution.
    public var kubeconfigs: [KubeconfigEntry]

    /// "Guardrails" guard — strips destructive operations from protocols the agent
    /// speaks (Kubernetes first), enforced host-side in the MITM.
    public var guardrails: GuardrailsPolicy

    /// Outbound-connection firewall in pf-style text (the canonical form; the
    /// editor renders it as a table). Empty = allow-all. Governs TCP/UDP egress
    /// (switch L4 + SNI) and, via `web` rules, HTTP method restrictions.
    public var egressRules: String = ""

    /// An NVIDIA OpenShell sandbox policy (YAML, schema version 1). When
    /// non-empty it REPLACES `egressRules`: connections are default-deny and
    /// allowed only by its `network_policies` (plus the provider layer Bromure
    /// derives from the workspace's own credentials and agents), and requests
    /// on inspected endpoints are checked in the MiTM. See `OpenShellPolicy`.
    public var networkPolicy: String = ""

    /// OpenShell provider profiles attached to this workspace. Each adds a
    /// `_provider_<name>` rule (its endpoints) to the effective OpenShell
    /// policy; its credentials live in `manualTokens`, bound to those endpoints.
    public var openShellProviders: [OpenShellProviderAttachment] = []

    /// OpenShell policy advisor for this workspace (`OpenShellAdvisor`):
    /// whether agents may propose rules via `http://policy.local`, and whether
    /// risk-free proposals are approved automatically. Stored as the raw mode
    /// (`off` / `review` / `auto`).
    public var openShellAdvisorMode: String = "off"

    /// Agent watchdog (`AgentWatchdog`): `off`, `alert` (record a detection
    /// finding when the session drifts), or `quarantine` (also cut the VM's
    /// network and pause it). Stored raw so the iOS mirror can carry it.
    public var watchdogMode: String = "off"

    /// Whether the workspace's firewall is an OpenShell policy.
    public var usesOpenShellPolicy: Bool {
        !networkPolicy.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Whether anything restricts the workspace's traffic: its OpenShell
    /// policy, the organization boundary (which puts every workspace under
    /// OpenShell), or a Bromure Firewall ruleset that restricts something.
    /// What the Sandbox drawer (the shield) is for -- not only OpenShell:
    /// the firewall blocks too, and the drawer allows them (Finding:
    /// "Sandbox shield disappears for workspaces using the Bromure
    /// Firewall").
    public var restrictsEgress: Bool {
        if usesOpenShellPolicy { return true }
        #if canImport(SandboxEngine)
        if OpenShellGovernance.shared.boundaryYAML != nil { return true }
        let rules = egressRules.trimmingCharacters(in: .whitespacesAndNewlines)
        return !rules.isEmpty && ((try? EgressPolicy.parse(rules))?.isActive ?? false)
        #else
        return !egressRules.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        #endif
    }

    /// "Log allowed connections" (Firewall pane): whether the Security
    /// Timeline gets a row for connections the firewall lets through, not just
    /// the blocked ones. nil = automatic — logged while the workspace has
    /// rules (or denies unmatched traffic), so a workspace with no firewall
    /// doesn't claim to have "allowed" anything. Rows are deduplicated per
    /// destination (one a minute) and fold into a counted row.
    public var logAllowedConnections: Bool? = nil

    /// "Tell the agent when policy blocks it" (`PolicySteering`): a note in
    /// the agent's session naming what was refused and why, so it asks the
    /// user instead of routing around the block. nil = automatic — on while
    /// the workspace runs an OpenShell policy.
    public var tellAgentOnDeny: Bool? = nil

    /// Whether policy denials are told to the workspace's agents.
    public var tellsAgentOnDeny: Bool { tellAgentOnDeny ?? usesOpenShellPolicy }

    /// Parsed firewall rules, or allow-all when empty/unparseable (never blocks
    /// on a bad rule — the editor validates before save). An OpenShell policy
    /// that fails to parse is the exception: it fails CLOSED (deny all but the
    /// provider layer), as OpenShell does.
    public var resolvedEgressPolicy: EgressPolicy {
        #if canImport(SandboxEngine)
        // An organization boundary puts every workspace under OpenShell: its
        // own policy (checked against the boundary), or the boundary itself.
        if usesOpenShellPolicy || OpenShellGovernance.shared.boundaryYAML != nil {
            var policy = resolvedOpenShellEgressPolicy
            policy.logsAllowed = logAllowedConnections ?? policy.isActive
            return policy
        }
        #endif
        #if canImport(SandboxEngine)
        var none = EgressPolicy.allowAll
        none.logsAllowed = logAllowedConnections
        guard !egressRules.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              var policy = try? EgressPolicy.parse(egressRules) else { return none }
        // Automatic: by the user's own rules, before the built-in allowance
        // below makes every parsed ruleset look "active".
        policy.logsAllowed = logAllowedConnections ?? policy.isActive
        // The local-inference sentinel (guest → https://bromure.llm → on-host
        // engine) never leaves this Mac, so no egress ruleset may cut agents
        // off from Local Models — without this, `default deny` 403s every
        // local-model call. Prepended: evaluation is first-match-wins, so no
        // user rule can shadow it.
        policy.rules.insert(
            EgressPolicy.Rule(action: .allow, proto: .web,
                              target: .host(domain: InferenceService.localMitmHost,
                                            includeApex: true)),
            at: 0)
        return policy
        #else
        // Client mirror (iOS/visionOS): the stub EgressPolicy carries no rule
        // model and the client never enforces egress — the server does.
        guard !egressRules.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .allowAll }
        return (try? EgressPolicy.parse(egressRules)) ?? .allowAll
        #endif
    }

    /// Opt out of host-side transparent interception for this workspace. When
    /// true, the switch stops diverting the VM's :80/:443 flows into the MiTM,
    /// so guardrails only apply to traffic that cooperatively uses the proxy
    /// env vars. Default false (interception on) — the firewall is meant to be
    /// unbypassable; this is an escape hatch for a workspace that breaks under
    /// interception (e.g. heavy cert-pinning not covered by the passthrough list).
    public var disableTransparentProxy: Bool = false

    /// Strict credential mode: block any outbound request carrying a
    /// credential Bromure didn't inject for that destination (a token the
    /// agent found or guessed). Implies full interception — the transparent
    /// proxy can't be disabled and the no-MITM passthrough list is ignored for
    /// this workspace, so every HTTP(S) request is inspected. See
    /// `UnmanagedCredentialGuard`.
    public var strictCredentials: Bool = false

    /// Custom credentials with no host filter (injected on any host) — not
    /// allowed under strict credential mode.
    public var unboundCredentialNames: [String] {
        manualTokens.filter { $0.isUsable && $0.effectiveHostScopes == [""] }
            .map { $0.name.isEmpty ? $0.envVarName : $0.name }
    }

    /// Strict sandbox: agents in this workspace get no path to root in the
    /// guest (no sudo, no docker group, no console session) and a root-owned
    /// attestor reports which executable opened each connection, so an
    /// OpenShell policy's `binaries` are enforced (OpenShell RFC 0012 binary
    /// identity). The cooperative proxy env is dropped — every connection goes
    /// through transparent interception, where it can be attributed. Applies at
    /// the next VM start.
    public var strictSandbox: Bool = false

    /// Kernel sentry: an in-kernel event stream (eBPF + a vsock bridge
    /// module, lockdown raised after load) the host watches for tampering
    /// and silence. `best_effort` runs without it when it can't load; `hard`
    /// refuses to start agent sessions without it. Applies at the next VM
    /// start.
    public var kernelSentry: KernelSentryMode = .off
    /// OpenShell credential placeholders: under an OpenShell policy, the
    /// guest sees `openshell:resolve:env:<VAR>` instead of Bromure's
    /// format-mimicking stand-ins for credentials delivered as environment
    /// variables, resolved by the proxy with OpenShell's rules (headers
    /// always; bodies / WebSocket text only where the endpoint opts in).
    public var openShellCredentialPlaceholders: Bool = false
    /// OpenShell engine: Python packages install into the home folder by
    /// default (`pip install` → `~/.local`), since the sandbox has no root for
    /// system-wide installs. npm already installs globally into
    /// `~/.npm-global` on every workspace. Default on.
    public var sandboxHomePackages: Bool = true
    /// OpenShell engine: the agent can ask for a system package
    /// (`apt-get install …`, with or without sudo); the request waits in the
    /// Sandbox drawer and, once approved, the guest's root supervisor installs
    /// it. The agent never gets root. Default on.
    public var sandboxSystemPackages: Bool = true
    /// The two above, in force: only under the OpenShell engine.
    public var effectiveSandboxHomePackages: Bool { usesOpenShellPolicy && sandboxHomePackages }
    public var effectiveSandboxSystemPackages: Bool { usesOpenShellPolicy && sandboxSystemPackages }

    /// Strict modes as actually applied: the workspace's own switches, or the
    /// organization's requirement (bromure.io managed policy).
    public var effectiveStrictCredentials: Bool {
        Self.organizationRequiresStrictCredentials || strictCredentials
    }

    /// The organization (bromure.io managed policy) requires strict credential
    /// mode on every workspace of this install.
    public static var organizationRequiresStrictCredentials: Bool {
        #if os(macOS)
        return OpenShellGovernance.shared.managed?.requireStrictCredentials == true
        #else
        return false
        #endif
    }

    /// The kernel sentry as applied: the workspace's own setting, raised to
    /// the organization's minimum (bromure.io managed policy).
    public var effectiveKernelSentry: KernelSentryMode {
        #if os(macOS)
        let floor = OpenShellGovernance.shared.kernelSentryFloor
        if floor.rank > kernelSentry.rank { return floor }
        #endif
        return kernelSentry
    }

    public var effectiveStrictSandbox: Bool {
        #if os(macOS)
        if OpenShellGovernance.shared.managed?.requireStrictSandbox == true { return true }
        #endif
        return strictSandbox || policyHasProcessSection
    }

    /// An OpenShell `process` section needs the strict sandbox: its seccomp
    /// filters and no_new_privs would otherwise be skipped (they'd break the
    /// sudo a non-strict workspace grants), which silently fails open.

    public var policyHasProcessSection: Bool {
        networkPolicy.split(separator: "\n", omittingEmptySubsequences: true).contains { line in
            line.hasPrefix("process:") && !line.hasPrefix("process: null") && !line.hasPrefix("process: ~")
        }
    }

    /// Interception opt-out as actually applied: strict credential mode
    /// overrides the escape hatch.
    public var effectiveDisableTransparentProxy: Bool {
        disableTransparentProxy && !effectiveStrictCredentials && !effectiveStrictSandbox
    }

    /// Suppress the interruptive "environment may be compromised" alert when a
    /// session credential is seen heading to a host it wasn't minted for. The
    /// leak is STILL blocked (the proxy returns 451) and STILL recorded in the
    /// Security Timeline — this only stops the modal + VM pause. Default false
    /// (alerts on). For workspaces where the prompt is more noise than signal.
    public var disableExfiltrationAlerts: Bool = false

    /// Supply-chain security policy — age-gate package installs,
    /// look up OSV / socket.dev for known-bad versions, strip
    /// install scripts. Enforced host-side in the MITM; the in-VM
    /// `.npmrc` / `pip.conf` can only further restrict, never loosen.
    public var supplyChain: SupplyChainPolicy

    /// Prompt-injection / rogue-instruction detection policy — local
    /// PromptGuard scan of tool_result content + ModernBERT/heuristic scan
    /// of CLAUDE.md authority context. Enforced host-side in the MITM.
    public var promptInjection: PromptInjectionPolicy
    /// PII protection — personal data swapped for stand-ins before it reaches
    /// the model provider, restored in the replies. Enforced in the MITM.
    public var pii: PIIPolicy
    /// Squelch — noise cut from the command output the agent sends its
    /// model (passing tests, progress, download chatter). Enforced in the MITM.
    public var squelch = SquelchPolicy()
    /// Claude Code's `/ship` and `/steward` turned off for this workspace
    /// (hidden through `skillOverrides`): no commit, push or pull request
    /// from them, and no watch. Default: allowed (ClaudeShip).
    public var claudeShipDisabled = false
    /// The switch was off under a build that kept no record of the
    /// `skillOverrides` entries it wrote, so this workspace's home may hold
    /// that build's "off" entries, which can't be told from the user's own.
    /// Known from a profile saved without this key while off. Only asks: the
    /// editor offers, when the switch goes back on, to remove them
    /// (`claudeShipReclaimToken`); cleared once the user answers.
    public var claudeShipLegacyOff = false
    /// The user's answer to that offer: remove the "off" entries for /ship
    /// and /steward, once. A fresh token per answer; the home records the one
    /// it applied, so a later "off" of the user's is never taken back.
    public var claudeShipReclaimToken: String?

    /// DigitalOcean Personal Access Token. Injected as
    /// DIGITALOCEAN_ACCESS_TOKEN env + ~/.config/doctl/config.yaml in
    /// the VM as a fake; proxy swaps to the real value on
    /// api.digitalocean.com requests. Empty = not configured.
    public var digitalOceanToken: String

    /// Linear personal API key (`lin_api_…`). Injected as LINEAR_API_KEY
    /// env in the VM as a fake — SDKs, MCP servers and CLI tools that
    /// honour that variable are authenticated automatically; the proxy
    /// swaps to the real value on linear.app requests (api.linear.app,
    /// mcp.linear.app). Empty = not configured.
    public var linearToken: String

    /// Twilio API credentials (Account/API-key SID + secret). Injected as
    /// TWILIO_ACCOUNT_SID / TWILIO_AUTH_TOKEN env in the VM with a FAKE
    /// secret; the proxy swaps the Basic-auth blob to the real value on
    /// api.twilio.com requests. Empty struct (`isUsable == false`) = not
    /// configured. See `TwilioCredential`.
    public var twilioCredential: TwilioCredential

    /// AWS credentials injected into ~/.aws/credentials + environment
    /// for the AWS CLI / SDKs. See `AWSCredentials` for the SigV4
    /// reasoning. Empty struct (`isUsable == false`) = not configured.
    public var awsCredentials: AWSCredentials

    /// When true and the Claude tool is configured, write Bedrock env
    /// vars into `~/.claude/settings.json` so Claude Code uses the AWS
    /// credential chain instead of an Anthropic API key.
    public var bedrockEnabled: Bool

    /// Bedrock model ID, e.g. `us.anthropic.claude-sonnet-4-6-v1:0`.
    /// Empty string uses Claude Code's default.
    public var bedrockModelID: String

    /// Claude Code through an Anthropic-compatible gateway (OpenRouter):
    /// ANTHROPIC_BASE_URL, and the gateway's model id per tier (`small` /
    /// `medium` / `large`) pinned into its env. Set by the launch-time model
    /// overlay; nil = Claude talks to Anthropic itself — the models map then
    /// holds the Anthropic models chosen in Preferences → Models (empty =
    /// Claude Code's own default).
    public var claudeGatewayBaseURL: String?
    public var claudeGatewayModels: [String: String]

    /// Container-registry credentials. One entry per host. Materialized
    /// as ~/.docker/config.json `auths` entries (with FAKE base64 auth
    /// strings); the proxy swaps fake → real on the wire when the
    /// request hits the matching registry host.
    public var dockerRegistries: [DockerRegistryCredential]

    /// HTTPS-accessible databases (Mongo Data API, ClickHouse, Elasticsearch).
    /// Each carries a fake-swapped credential plus a per-endpoint Guardrails
    /// mode so destructive queries can be blocked on the host.
    public var httpDatabases: [HTTPDatabaseEndpoint]

    /// Gate the primary tool's API key behind a consent prompt. See
    /// `ConsentBroker`. Default false.
    public var apiKeyRequiresApproval: Bool

    /// Gate the DigitalOcean PAT behind a consent prompt. Default false.
    public var digitalOceanTokenRequiresApproval: Bool

    /// Gate the Linear API key behind a consent prompt. Default false.
    public var linearTokenRequiresApproval: Bool

    /// Gate the auto-generated bromure SSH key behind a consent prompt
    /// (per-sign). Imported keys carry their own flag on the struct.
    /// Default false.
    public var sshKeyRequiresApproval: Bool

    public var createdAt: Date
    public var lastUsedAt: Date?

    /// Fields the app maintains itself, never the editor: a save from a
    /// working copy takes them from the stored profile instead.
    /// What the app saves outside the editor while it's open -- the VM
    /// dashboard's notes, the sidebar's Squelch switch: a field the editor
    /// left as it `opened` it takes `stored`'s; one edited keeps the edit.
    mutating func adoptAppEdits(from stored: Profile, opened: Profile) {
        if comments == opened.comments { comments = stored.comments }
        if squelch.enabled == opened.squelch.enabled { squelch.enabled = stored.squelch.enabled }
        // Keys the panel added or removed (SessionKeysHost).
        func keep<T: Equatable>(_ f: WritableKeyPath<Profile, T>) {
            if self[keyPath: f] == opened[keyPath: f] { self[keyPath: f] = stored[keyPath: f] }
        }
        keep(\.gitHTTPSCredentials); keep(\.manualTokens); keep(\.dockerRegistries); keep(\.httpDatabases); keep(\.kubeconfigs)
        keep(\.awsCredentials); keep(\.digitalOceanToken); keep(\.linearToken); keep(\.twilioCredential)
        // An MCP server's OAuth state the launch refreshed while the editor
        // was open (`keepRefreshedMCPOAuth`): the editor's copy still holds
        // the refresh token a rotating server has spent. Left as opened, the
        // app's wins; Authorize / Sign out in the editor changed it, and wins.
        for i in mcpServers.indices {
            let id = mcpServers[i].id
            guard let was = opened.mcpServers.first(where: { $0.id == id }),
                  was.oauthState == mcpServers[i].oauthState,
                  let now = stored.mcpServers.first(where: { $0.id == id }) else { continue }
            mcpServers[i].oauthState = now.oauthState
        }
    }

    /// A new workspace made from this one (a duplicate, the template)
    /// answers the base-image offer for itself: the source's Update would
    /// reset the copy's cloned disk at its first boot, unasked; its "No"
    /// or "Remind me later" would silence the copy's own question.
    public mutating func forgetBaseImageAnswers() {
        baseImageUpgradeAcceptedFor = nil
        baseImageUpgradeDeclinedFor = nil
        baseImageUpgradeRemindAfter = nil
    }

    public mutating func adoptRuntimeFields(from stored: Profile) {
        createdAt = stored.createdAt
        // The later of the two: a use recorded while the editor was open
        // wins; nothing ever moves it backwards.
        switch (lastUsedAt, stored.lastUsedAt) {
        case let (a?, b?): lastUsedAt = max(a, b)
        case (nil, let b): lastUsedAt = b
        default: break
        }
        if stored.baseImageVersionAtClone != nil {
            baseImageVersionAtClone = stored.baseImageVersionAtClone
        }
        // The answers to the base-image offer: only the app records them
        // (the drift prompt, the chooser after a base-image install, the
        // launch that applies an Update and clears it), never the editor.
        // The stored ones win, nil included -- an editor opened before the
        // chooser held no Update, and its save erased it (Finding "Saving
        // an older workspace editor copy erases the Update choice").
        baseImageUpgradeAcceptedFor = stored.baseImageUpgradeAcceptedFor
        baseImageUpgradeDeclinedFor = stored.baseImageUpgradeDeclinedFor
        baseImageUpgradeRemindAfter = stored.baseImageUpgradeRemindAfter
    }

    /// The base-image version stamp captured the moment this profile's
    /// disk was clonefile()'d from base.img. Used to detect when the base
    /// has been rebuilt since the clone (so we can offer to reset).
    public var baseImageVersionAtClone: String?
    /// The base version the user answered "No" to upgrading to: the offer
    /// stays quiet until a different base is on disk.
    public var baseImageUpgradeDeclinedFor: String?
    /// "Remind me later": the offer stays quiet until this moment has
    /// passed — so the next boot after it, whichever comes last.
    public var baseImageUpgradeRemindAfter: Date?
    /// The base version the user chose to move this workspace to (the
    /// chooser after a base-image install): its next boot resets the disk
    /// onto that base without asking.
    public var baseImageUpgradeAcceptedFor: String?
    /// Which workspaces agents here may reach — delegate work into, ask a
    /// session of by @nickname. nil = every workspace (and remote hosts):
    /// what a new workspace starts with (`newProfileFromTemplate`). A list
    /// names the only ones (empty = none but this one), once the user turns
    /// "Every workspace" off in General › Reach.
    public var agentReach: [UUID]?

    /// Visual color in the picker sidebar. Optional in JSON for forward
    /// compat — older profile files don't have this field.
    public var color: ProfileColor

    /// Free-form notes the user can attach to a profile (e.g. "work — uses
    /// the staging API key").
    public var comments: String

    /// VM RAM allocation in GB: `Profile.defaultMemoryGB` for a new
    /// workspace, whatever the host has; user can bump
    /// up to 32 in the editor for memory-hungry agents/builds.
    public var memoryGB: Int
    /// Runtime-only, never saved: RAM in MB for a managed machine smaller
    /// than 1 GB (the messaging connector). Wins over `memoryGB` when set.
    public var memoryMB: Int? = nil

    /// A new workspace's RAM, on every host.
    public static let defaultMemoryGB = 2

    /// What it was up to 5.6, by the host's RAM. Saved in the preferences
    /// template along with everything else, chosen or not (`loadTemplate`).
    static func formerDefaultMemoryGB(hostBytes: UInt64 = ProcessInfo.processInfo.physicalMemory) -> Int {
        let hostGB = hostBytes / (1024 * 1024 * 1024)
        return hostGB < 16 ? 2 : hostGB < 18 ? 4 : hostGB < 36 ? 6 : 8
    }

    /// Render this workspace's terminal natively on the host (libghostty
    /// surface fed by a PTY over vsock) instead of the guest framebuffer.
    /// Default for new workspaces since plan phase 3; existing profiles
    /// keep whatever they had (decode default false) until edited. Both
    /// paths are views of the same tmux session, so the toggle is safe to
    /// flip between launches. See docs/plans/native-terminal.md.
    public var nativeTerminal: Bool

    /// What to do with the VM when the user closes the session window.
    /// `.suspend` saves RAM to disk and resumes instantly next launch.
    /// `.shutdown` does a clean ACPI poweroff. `.ask` prompts each time.
    public enum CloseAction: String, Codable, CaseIterable, Sendable {
        /// Keep the VM running in the background, detached — reattach later.
        case background
        case suspend
        case shutdown
        case ask

        public var displayName: String {
            switch self {
            case .background: return NSLocalizedString("Run in the background", comment: "")
            case .suspend:    return NSLocalizedString("Suspend", comment: "")
            case .shutdown:   return NSLocalizedString("Shut down", comment: "")
            case .ask:        return NSLocalizedString("Ask", comment: "")
            }
        }
    }

    /// What happens when the user closes a session window: run in the
    /// background (detach, VM keeps running), suspend, shut down, or ask each
    /// time. Defaults to `.ask`.
    public var closeAction: CloseAction

    /// Boot a VM for this profile automatically when the agent starts (at login,
    /// via the LaunchAgent installed while any profile has this on). Default off.
    public var bootAtStartup: Bool

    /// Memory saver: once nothing has run in the workspace for a few minutes
    /// (every agent idle, no other program, no container, no window showing
    /// it), its VM is shut down; the next message or window boots it again.
    /// Default on.
    public var memorySaver: Bool

    /// What happens when a coding task done in this workspace is approved
    /// on the board: merged into its branch, or opened as a pull request.
    /// nil = the app-wide default (Preferences, i.e. the template's own
    /// value — see `TaskFinish.appDefault`).
    public var taskFinish: TaskFinish? = nil

    /// Whether a second agent checks a finished coding task before the user
    /// is asked to review it. nil = the app-wide default (Preferences), off
    /// unless turned on -- see `TaskChecking`.
    public var taskCheck: Bool? = nil
    /// Which model each task size means here (nil: the app's choice; see TaskSize.swift).
    public var taskModels: [String: [String: String]]? = nil
    /// A mirrored workspace's other models for its tasks, as its host lists
    /// them (never saved); nil: the host is older.
    var taskModelGroups: [TaskModelGroup]? = nil

    /// How much Kimi Code asks before acting here (see `KimiApprovals`).
    public var kimiApprovals: KimiApprovals = .neverAsk

    public enum NetworkMode: String, Codable, CaseIterable, Sendable {
        case nat
        case bridged
        public var displayName: String {
            switch self {
            case .nat:     return "NAT"
            case .bridged: return "Bridged"
            }
        }
    }

    /// Network attachment style. NAT uses VZ's built-in NAT (default,
    /// works everywhere). Bridged puts the VM on the chosen host interface
    /// (LAN-routable IP) via vmnet's bridged mode — entitled by
    /// com.apple.developer.networking.vmnet, not the restricted
    /// com.apple.vm.networking — so it needs a Developer-ID-signed build.
    public var networkMode: NetworkMode

    /// Host interface identifier when `networkMode == .bridged`. nil falls
    /// back to the first available bridged interface at launch time.
    public var bridgedInterfaceID: String?

    public enum CursorShape: String, Codable, CaseIterable, Sendable {
        case block, beam, underline
        public var displayName: String {
            switch self {
            case .block:     return "Block"
            case .beam:      return "Beam (I-cursor)"
            case .underline: return "Underline"
            }
        }
    }

    /// Cursor shape passed to kitty. Default beam matches Terminal.app.
    public var cursorShape: CursorShape

    /// Blinking cursor. Off by default — matches the guest kitty config,
    /// which pins cursor_blink_interval 0. Native terminal surfaces map
    /// this to ghostty's cursor-style-blink.
    public var cursorBlink: Bool

    /// XKB keyboard layout to force inside the VM. nil = auto-match
    /// macOS's currently-selected layout (default), with live updates
    /// when the user switches layouts on the host. Set to e.g. `"fr"`
    /// or `"ch:fr"` to pin a specific layout regardless of macOS state.
    public var keyboardLayoutOverride: String?

    /// X11 `xset r rate` overrides for this profile. nil = match the
    /// host's macOS settings (read live from NSEvent / IOHIDSystem).
    /// Useful when the X-server pipeline makes the host's cadence
    /// feel laggier than typing in a Cocoa app — the typical fix is
    /// to bump the rate ~2× the macOS value. Both clamped at session
    /// launch (`detectKeyRepeat`) so out-of-range values still work.
    public var keyRepeatDelayMs: Int?
    public var keyRepeatRateHz: Int?

    /// Combined window/terminal opacity (0.3–1.0). Applied as both kitty's
    /// `background_opacity` (needs a compositor in the VM to fully take
    /// effect) and the macOS `NSWindow.alphaValue` (works always — gives
    /// the rad see-through-to-the-desktop effect).
    public var windowOpacity: Double

    /// Git identity written to ~/.gitconfig at session prepare time.
    /// Empty → no .gitconfig is generated (system git defaults apply).
    public var gitUserName: String
    public var gitUserEmail: String

    /// Config files imported whole from the user's Mac (see
    /// `ConfigFileSanitize`). Secrets are already stripped — those still come
    /// in through the typed credential path so the VM only sees a fake — and
    /// host-only settings are neutralized. Written into the guest home at
    /// prepare time, under whatever the managed generator produces for the
    /// same path.
    public var importedConfigFiles: [ImportedConfigFile]

    /// Terminal styling. When `useTerminalAppDefaults` is true (default),
    /// kitty inherits the Terminal.app default-profile font + colors
    /// captured at app startup. When false, the four `customX` overrides
    /// are used (with per-field fallback to Terminal defaults if nil).
    public var useTerminalAppDefaults: Bool
    public var customFontFamily: String?
    public var customFontSize: Int?
    public var customBackgroundHex: String?
    public var customForegroundHex: String?

    /// Deprecated: a kitty-era `disable_ligatures` toggle. The native ghostty
    /// path doesn't use it and the editor no longer shows it. Kept for
    /// Codable back-compat with existing profile JSON.
    public var fontLigatures: Bool

    public var mcpServers: [MCPServer]

    /// Where /home/ubuntu lives.
    /// - `.virtiofs` (legacy): a host directory (`profiles/<id>/home`)
    ///   shared into the guest. Inodes churn across suspend/restore and
    ///   git-over-virtiofs is fragile — kept only so existing workspaces
    ///   keep working until the user opts into the upgrade.
    /// - `.ext4`: a sparse raw image (`profiles/<id>/home.img`) attached
    ///   as a second virtio-blk device; the guest agent formats, mounts
    ///   and seeds it. Stable inodes across suspend/restore, real POSIX
    ///   semantics, and the host file shrinks back via fstrim/discard.
    public enum HomeModel: String, Codable, Sendable {
        case virtiofs
        case ext4
    }

    /// Missing in pre-upgrade JSON → decoder defaults to `.virtiofs`.
    /// New profiles are created `.ext4`.
    public var homeModel: HomeModel
    /// Size of the ext4 home image, GiB; nil = the app-wide default
    /// (`SessionDisk.resolvedHomeImageGB`, scaled to free disk space when the
    /// home is created, and not grown by it afterwards). Grow-only: a larger value takes
    /// effect at the next cold boot (the host grows home.img, the guest
    /// agent grows the filesystem) — a running VM can't see its disk grow.
    public var homeImageGB: Int? = nil

    public init(
        id: UUID = UUID(),
        name: String,
        tool: Tool,
        authMode: AuthMode,
        apiKey: String? = nil,
        additionalTools: [ToolSpec] = [],
        folderPaths: [String] = [],
        sshPublicKey: String? = nil,
        gitHTTPSCredentials: [GitHTTPSCredential] = [],
        manualTokens: [ManualToken] = [],
        importedSSHKeys: [ImportedSSHKey] = [],
        environmentVariables: [EnvironmentVariable] = [],
        // .aiDetails by default for new profiles: captures request +
        // response bodies for the well-known LLM hosts (Anthropic,
        // OpenAI, …) so the Trace Inspector has something to show out
        // of the box. Non-AI traffic stays metadata-only; bodies are
        // AES-GCM-sealed at rest. Old profiles loaded from disk keep
        // their stored value (the decoder fallback at TraceLevel.off
        // preserves prior behaviour for pre-field profiles).
        traceLevel: TraceLevel = .aiDetails,
        privateMode: Bool = false,
        browserPersistent: Bool = false,
        browserAllowUploads: Bool = true,
        browserAllowDownloads: Bool = true,
        browserWebcam: Bool = false,
        browserMicrophone: Bool = false,
        browserDisabled: Bool = false,
        fusionLegs: Set<Tool> = [],
        fusionJudgeProvider: Tool? = nil,
        fusionJudgeModel: String? = nil,
        fusionLocalLeg: String? = nil,
        fusionJudgeLocal: Bool = false,
        modelRouting: Routing = .cloud,
        activeModelID: String? = nil,
        localEngineURL: String? = nil,
        localEngineAPIKey: String? = nil,
        subscriptionTokenSwap: SubscriptionTokenSwapState = .unset,
        codexTokenSwap: SubscriptionTokenSwapState = .unset,
        defaultClaudeTokens: StoredOAuthTokens? = nil,
        defaultCodexTokens: StoredOAuthTokens? = nil,
        kubeconfigs: [KubeconfigEntry] = [],
        guardrails: GuardrailsPolicy = GuardrailsPolicy(),
        supplyChain: SupplyChainPolicy = SupplyChainPolicy(),
        promptInjection: PromptInjectionPolicy = PromptInjectionPolicy(),
        pii: PIIPolicy = PIIPolicy(),
        digitalOceanToken: String = "",
        linearToken: String = "",
        twilioCredential: TwilioCredential = TwilioCredential(),
        awsCredentials: AWSCredentials = AWSCredentials(),
        bedrockEnabled: Bool = false,
        bedrockModelID: String = "",
        claudeGatewayBaseURL: String? = nil,
        claudeGatewayModels: [String: String] = [:],
        dockerRegistries: [DockerRegistryCredential] = [],
        httpDatabases: [HTTPDatabaseEndpoint] = [],
        apiKeyRequiresApproval: Bool = false,
        digitalOceanTokenRequiresApproval: Bool = false,
        linearTokenRequiresApproval: Bool = false,
        sshKeyRequiresApproval: Bool = false,
        createdAt: Date = Date(),
        lastUsedAt: Date? = nil,
        baseImageVersionAtClone: String? = nil,
        baseImageUpgradeDeclinedFor: String? = nil,
        baseImageUpgradeRemindAfter: Date? = nil,
        agentReach: [UUID]? = nil,
        color: ProfileColor = .blue,
        comments: String = "",
        memoryGB: Int = Profile.defaultMemoryGB,
        nativeTerminal: Bool = true,
        networkMode: NetworkMode = .nat,
        bridgedInterfaceID: String? = nil,
        gitUserName: String = "",
        importedConfigFiles: [ImportedConfigFile] = [],
        gitUserEmail: String = "",
        useTerminalAppDefaults: Bool = false,
        customFontFamily: String? = nil,
        customFontSize: Int? = nil,
        customBackgroundHex: String? = nil,
        customForegroundHex: String? = nil,
        fontLigatures: Bool = false,
        cursorShape: CursorShape = .block,
        cursorBlink: Bool = false,
        windowOpacity: Double = 0.97,
        keyboardLayoutOverride: String? = nil,
        keyRepeatDelayMs: Int? = nil,
        keyRepeatRateHz: Int? = nil,
        closeAction: CloseAction = .ask,
        bootAtStartup: Bool = false,
        memorySaver: Bool = true,
        mcpServers: [MCPServer] = [],
        // New profiles get the ext4 home image; only the decoder (old
        // JSON) and the registration scratch profile use .virtiofs.
        homeModel: HomeModel = .ext4
    ) {
        self.id = id
        self.name = name
        self.tool = tool
        self.authMode = authMode
        self.apiKey = apiKey
        self.additionalTools = additionalTools
        self.folderPaths = folderPaths
        self.sshPublicKey = sshPublicKey
        self.gitHTTPSCredentials = gitHTTPSCredentials
        self.manualTokens = manualTokens
        self.importedSSHKeys = importedSSHKeys
        self.environmentVariables = environmentVariables
        self.traceLevel = traceLevel
        self.privateMode = privateMode
        self.browserPersistent = browserPersistent
        self.browserAllowUploads = browserAllowUploads
        self.browserAllowDownloads = browserAllowDownloads
        self.browserWebcam = browserWebcam
        self.browserMicrophone = browserMicrophone
        self.browserDisabled = browserDisabled
        self.fusionLegs = fusionLegs
        self.fusionJudgeProvider = fusionJudgeProvider
        self.fusionJudgeModel = fusionJudgeModel
        self.fusionLocalLeg = fusionLocalLeg
        self.fusionJudgeLocal = fusionJudgeLocal
        self.modelRouting = modelRouting
        self.activeModelID = activeModelID
        self.localEngineURL = localEngineURL
        self.localEngineAPIKey = localEngineAPIKey
        self.subscriptionTokenSwap = subscriptionTokenSwap
        self.codexTokenSwap = codexTokenSwap
        self.defaultClaudeTokens = defaultClaudeTokens
        self.defaultCodexTokens = defaultCodexTokens
        self.kubeconfigs = kubeconfigs
        self.guardrails = guardrails
        self.supplyChain = supplyChain
        self.promptInjection = promptInjection
        self.pii = pii
        self.digitalOceanToken = digitalOceanToken
        self.linearToken = linearToken
        self.twilioCredential = twilioCredential
        self.awsCredentials = awsCredentials
        self.bedrockEnabled = bedrockEnabled
        self.bedrockModelID = bedrockModelID
        self.claudeGatewayBaseURL = claudeGatewayBaseURL
        self.claudeGatewayModels = claudeGatewayModels
        self.dockerRegistries = dockerRegistries
        self.httpDatabases = httpDatabases
        self.apiKeyRequiresApproval = apiKeyRequiresApproval
        self.digitalOceanTokenRequiresApproval = digitalOceanTokenRequiresApproval
        self.linearTokenRequiresApproval = linearTokenRequiresApproval
        self.sshKeyRequiresApproval = sshKeyRequiresApproval
        self.createdAt = createdAt
        self.lastUsedAt = lastUsedAt
        self.baseImageVersionAtClone = baseImageVersionAtClone
        self.baseImageUpgradeDeclinedFor = baseImageUpgradeDeclinedFor
        self.baseImageUpgradeRemindAfter = baseImageUpgradeRemindAfter
        self.agentReach = agentReach
        self.color = color
        self.comments = comments
        self.memoryGB = memoryGB
        self.nativeTerminal = nativeTerminal
        self.networkMode = networkMode
        self.bridgedInterfaceID = bridgedInterfaceID
        self.cursorShape = cursorShape
        self.cursorBlink = cursorBlink
        self.windowOpacity = windowOpacity
        self.keyboardLayoutOverride = keyboardLayoutOverride
        self.keyRepeatDelayMs = keyRepeatDelayMs
        self.keyRepeatRateHz = keyRepeatRateHz
        self.gitUserName = gitUserName
        self.importedConfigFiles = importedConfigFiles
        self.gitUserEmail = gitUserEmail
        self.useTerminalAppDefaults = useTerminalAppDefaults
        self.customFontFamily = customFontFamily
        self.customFontSize = customFontSize
        self.customBackgroundHex = customBackgroundHex
        self.customForegroundHex = customForegroundHex
        self.fontLigatures = fontLigatures
        self.closeAction = closeAction
        self.bootAtStartup = bootAtStartup
        self.memorySaver = memorySaver
        self.mcpServers = mcpServers
        self.homeModel = homeModel
    }

    /// Default-tolerant decoder so old JSON files (missing newer fields) load.
    enum CodingKeys: String, CodingKey {
        case id, name, tool, authMode, apiKey, sshPublicKey
        case ompProvider, ompBaseURL, ompModel
        case folderPath  // legacy: single folder, migrated to folderPaths
        case folderPaths
        case readOnlyFolderPaths
        case createdAt, lastUsedAt, baseImageVersionAtClone, agentReach, color, comments
        case baseImageUpgradeDeclinedFor, baseImageUpgradeRemindAfter, baseImageUpgradeAcceptedFor
        case memoryGB, nativeTerminal, gitUserName, gitUserEmail, importedConfigFiles
        case useTerminalAppDefaults, customFontFamily, customFontSize
        case customBackgroundHex, customForegroundHex, fontLigatures
        case networkMode, bridgedInterfaceID
        case cursorShape, cursorBlink, windowOpacity, keyboardLayoutOverride
        case keyRepeatDelayMs, keyRepeatRateHz
        case gitHTTPSCredentials
        case additionalTools
        case manualTokens
        case mintedCredentials
        case importedSSHKeys
        case environmentVariables
        case traceLevel
        case privateMode
        case browserPersistent
        case browserAllowUploads
        case browserAllowDownloads
        case browserWebcam
        case browserMicrophone
        case browserDisabled
        case fusionEnabled   // legacy; decoded for migration, never encoded
        case fusionLegs
        case fusionJudgeProvider
        case fusionJudgeModel
        case fusionLocalLeg
        case fusionJudgeLocal
        case modelRouting
        case activeModelID
        case localEngineURL
        case modelOverride
        case localEngineAPIKey
        case subscriptionTokenSwap
        case codexTokenSwap
        case kubeconfigs
        case guardrails
        case egressRules
        case networkPolicy
        case openShellProviders
        case openShellAdvisorMode
        case watchdogMode
        case logAllowedConnections
        case tellAgentOnDeny
        case disableTransparentProxy
        case strictCredentials
        case strictSandbox
        case kernelSentry
        case openShellCredentialPlaceholders
        case sandboxHomePackages, sandboxSystemPackages
        case disableExfiltrationAlerts
        case supplyChain
        case promptInjection
        case pii
        case squelch
        case claudeShipDisabled
        case claudeShipLegacyOff
        case claudeShipReclaimToken
        case digitalOceanToken
        case linearToken
        case twilioCredential
        case awsCredentials
        case bedrockEnabled, bedrockModelID
        case claudeGatewayBaseURL, claudeGatewayModels
        case dockerRegistries
        case httpDatabases
        case apiKeyRequiresApproval
        case digitalOceanTokenRequiresApproval
        case linearTokenRequiresApproval
        case sshKeyRequiresApproval
        case closeAction
        case bootAtStartup
        case memorySaver
        case taskFinish
        case taskCheck
        case taskModels
        case kimiApprovals
        case mcpServers
        case homeModel
        case homeImageGB
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id              = try c.decode(UUID.self, forKey: .id)
        name            = try c.decode(String.self, forKey: .name)
        tool            = try c.decode(Tool.self, forKey: .tool)
        authMode        = try c.decode(AuthMode.self, forKey: .authMode)
        apiKey          = try c.decodeIfPresent(String.self, forKey: .apiKey)
        ompProvider     = try c.decodeIfPresent(OmpProvider.self, forKey: .ompProvider)
        ompBaseURL      = try c.decodeIfPresent(String.self, forKey: .ompBaseURL)
        ompModel        = try c.decodeIfPresent(String.self, forKey: .ompModel)
        // Migration: old profiles had a single `folderPath`; promote to
        // a one-element folderPaths array.
        if let many = try c.decodeIfPresent([String].self, forKey: .folderPaths) {
            folderPaths = many
        } else if let legacy = try c.decodeIfPresent(String.self, forKey: .folderPath),
                  !legacy.isEmpty {
            folderPaths = [legacy]
        } else {
            folderPaths = []
        }
        readOnlyFolderPaths = Self.readOnly(
            try c.decodeIfPresent([String].self, forKey: .readOnlyFolderPaths) ?? [], of: folderPaths)
        sshPublicKey    = try c.decodeIfPresent(String.self, forKey: .sshPublicKey)

        createdAt       = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        lastUsedAt      = try c.decodeIfPresent(Date.self, forKey: .lastUsedAt)
        baseImageVersionAtClone = try c.decodeIfPresent(String.self, forKey: .baseImageVersionAtClone)
        baseImageUpgradeDeclinedFor = try c.decodeIfPresent(String.self, forKey: .baseImageUpgradeDeclinedFor)
        baseImageUpgradeRemindAfter = try c.decodeIfPresent(Date.self, forKey: .baseImageUpgradeRemindAfter)
        baseImageUpgradeAcceptedFor = try c.decodeIfPresent(String.self, forKey: .baseImageUpgradeAcceptedFor)
        agentReach      = try c.decodeIfPresent([UUID].self, forKey: .agentReach)
        color           = try c.decodeIfPresent(ProfileColor.self, forKey: .color) ?? .blue
        comments        = try c.decodeIfPresent(String.self, forKey: .comments) ?? ""
        memoryGB        = try c.decodeIfPresent(Int.self, forKey: .memoryGB) ?? 8
        nativeTerminal  = try c.decodeIfPresent(Bool.self, forKey: .nativeTerminal) ?? false
        gitUserName     = try c.decodeIfPresent(String.self, forKey: .gitUserName) ?? ""
        importedConfigFiles = (try c.decodeIfPresent([ImportedConfigFile].self,
                                                     forKey: .importedConfigFiles) ?? [])
            .filter { ImportedConfigFile.isSafeRelativePath($0.path) }
        gitUserEmail    = try c.decodeIfPresent(String.self, forKey: .gitUserEmail) ?? ""
        useTerminalAppDefaults = try c.decodeIfPresent(Bool.self, forKey: .useTerminalAppDefaults) ?? true
        customFontFamily       = try c.decodeIfPresent(String.self, forKey: .customFontFamily)
        customFontSize         = try c.decodeIfPresent(Int.self, forKey: .customFontSize)
        customBackgroundHex    = try c.decodeIfPresent(String.self, forKey: .customBackgroundHex)
        customForegroundHex    = try c.decodeIfPresent(String.self, forKey: .customForegroundHex)
        fontLigatures          = try c.decodeIfPresent(Bool.self, forKey: .fontLigatures) ?? false
        networkMode            = try c.decodeIfPresent(NetworkMode.self, forKey: .networkMode) ?? .nat
        bridgedInterfaceID     = try c.decodeIfPresent(String.self, forKey: .bridgedInterfaceID)
        cursorShape            = try c.decodeIfPresent(CursorShape.self, forKey: .cursorShape) ?? .beam
        cursorBlink            = try c.decodeIfPresent(Bool.self, forKey: .cursorBlink) ?? false
        windowOpacity          = try c.decodeIfPresent(Double.self, forKey: .windowOpacity) ?? 1.0
        keyboardLayoutOverride = try c.decodeIfPresent(String.self, forKey: .keyboardLayoutOverride)
        keyRepeatDelayMs       = try c.decodeIfPresent(Int.self, forKey: .keyRepeatDelayMs)
        keyRepeatRateHz        = try c.decodeIfPresent(Int.self, forKey: .keyRepeatRateHz)
        gitHTTPSCredentials    = try c.decodeIfPresent([GitHTTPSCredential].self, forKey: .gitHTTPSCredentials) ?? []
        // Strip out any entry that duplicates the primary tool — same
        // tool can't appear twice. Decoder is the right place to enforce
        // since older profiles never had this field, and a manual JSON
        // edit could violate the invariant.
        let rawAdditional = try c.decodeIfPresent([ToolSpec].self, forKey: .additionalTools) ?? []
        var seen: Set<Tool> = [tool]
        var dedup: [ToolSpec] = []
        for spec in rawAdditional where !seen.contains(spec.tool) {
            dedup.append(spec)
            seen.insert(spec.tool)
        }
        additionalTools = dedup
        manualTokens = try c.decodeIfPresent([ManualToken].self, forKey: .manualTokens) ?? []
        mintedCredentials = try c.decodeIfPresent([MintedCredential].self, forKey: .mintedCredentials) ?? []
        importedSSHKeys = try c.decodeIfPresent([ImportedSSHKey].self, forKey: .importedSSHKeys) ?? []
        environmentVariables = try c.decodeIfPresent([EnvironmentVariable].self,
                                                     forKey: .environmentVariables) ?? []
        traceLevel = try c.decodeIfPresent(TraceLevel.self, forKey: .traceLevel) ?? .off
        privateMode = try c.decodeIfPresent(Bool.self, forKey: .privateMode) ?? false
        browserPersistent = try c.decodeIfPresent(Bool.self, forKey: .browserPersistent) ?? false
        browserAllowUploads = try c.decodeIfPresent(Bool.self, forKey: .browserAllowUploads) ?? true
        browserAllowDownloads = try c.decodeIfPresent(Bool.self, forKey: .browserAllowDownloads) ?? true
        browserWebcam = try c.decodeIfPresent(Bool.self, forKey: .browserWebcam) ?? false
        browserMicrophone = try c.decodeIfPresent(Bool.self, forKey: .browserMicrophone) ?? false
        browserDisabled = try c.decodeIfPresent(Bool.self, forKey: .browserDisabled) ?? false
        // Fusion config. New keys default to empty/nil. Legacy profiles that
        // had `fusionEnabled == true` migrate to fusing whatever providers they
        // had credentials for — resolved lazily by `fusionConfigurable`, so we
        // just leave legs empty here and let the user pick in the new panel.
        fusionLegs = try c.decodeIfPresent(Set<Tool>.self, forKey: .fusionLegs) ?? []
        fusionJudgeProvider = try c.decodeIfPresent(Tool.self, forKey: .fusionJudgeProvider)
        fusionJudgeModel = try c.decodeIfPresent(String.self, forKey: .fusionJudgeModel)
        fusionLocalLeg = try c.decodeIfPresent(String.self, forKey: .fusionLocalLeg)
        fusionJudgeLocal = try c.decodeIfPresent(Bool.self, forKey: .fusionJudgeLocal) ?? false
        // Leniently: a value this build doesn't know — "hybrid", dropped
        // 2026-09-12, was "cloud, falling back to local" — reads as cloud
        // instead of failing the whole workspace (it vanished from the list).
        modelRouting = (try? c.decodeIfPresent(String.self, forKey: .modelRouting))
            .flatMap { $0 }.flatMap(Routing.init(rawValue:)) ?? .cloud
        activeModelID = try c.decodeIfPresent(String.self, forKey: .activeModelID)
        localEngineURL = try c.decodeIfPresent(String.self, forKey: .localEngineURL)
        modelOverride = try c.decodeIfPresent(ModelOverride.self, forKey: .modelOverride)
        localEngineAPIKey = try c.decodeIfPresent(String.self, forKey: .localEngineAPIKey)
        subscriptionTokenSwap = try c.decodeIfPresent(SubscriptionTokenSwapState.self,
                                                      forKey: .subscriptionTokenSwap) ?? .unset
        codexTokenSwap = try c.decodeIfPresent(SubscriptionTokenSwapState.self,
                                               forKey: .codexTokenSwap) ?? .unset
        kubeconfigs = try c.decodeIfPresent([KubeconfigEntry].self, forKey: .kubeconfigs) ?? []
        guardrails = try c.decodeIfPresent(GuardrailsPolicy.self, forKey: .guardrails) ?? GuardrailsPolicy()
        egressRules = try c.decodeIfPresent(String.self, forKey: .egressRules) ?? ""
        networkPolicy = try c.decodeIfPresent(String.self, forKey: .networkPolicy) ?? ""
        openShellProviders = try c.decodeIfPresent([OpenShellProviderAttachment].self,
                                                   forKey: .openShellProviders) ?? []
        openShellAdvisorMode = try c.decodeIfPresent(String.self, forKey: .openShellAdvisorMode) ?? "off"
        watchdogMode = try c.decodeIfPresent(String.self, forKey: .watchdogMode) ?? "off"
        logAllowedConnections = try c.decodeIfPresent(Bool.self, forKey: .logAllowedConnections)
        tellAgentOnDeny = try c.decodeIfPresent(Bool.self, forKey: .tellAgentOnDeny)
        disableTransparentProxy = try c.decodeIfPresent(Bool.self, forKey: .disableTransparentProxy) ?? false
        strictCredentials = try c.decodeIfPresent(Bool.self, forKey: .strictCredentials) ?? false
        strictSandbox = try c.decodeIfPresent(Bool.self, forKey: .strictSandbox) ?? false
        kernelSentry = (try? c.decodeIfPresent(KernelSentryMode.self, forKey: .kernelSentry)) ?? .off
        openShellCredentialPlaceholders = try c.decodeIfPresent(Bool.self, forKey: .openShellCredentialPlaceholders) ?? false
        sandboxHomePackages = try c.decodeIfPresent(Bool.self, forKey: .sandboxHomePackages) ?? true
        sandboxSystemPackages = try c.decodeIfPresent(Bool.self, forKey: .sandboxSystemPackages) ?? true
        disableExfiltrationAlerts = try c.decodeIfPresent(Bool.self, forKey: .disableExfiltrationAlerts) ?? false
        supplyChain = try c.decodeIfPresent(SupplyChainPolicy.self, forKey: .supplyChain) ?? SupplyChainPolicy()
        promptInjection = try c.decodeIfPresent(PromptInjectionPolicy.self, forKey: .promptInjection) ?? PromptInjectionPolicy()
        pii = try c.decodeIfPresent(PIIPolicy.self, forKey: .pii) ?? PIIPolicy()
        squelch = try c.decodeIfPresent(SquelchPolicy.self, forKey: .squelch) ?? SquelchPolicy()
        claudeShipDisabled = try c.decodeIfPresent(Bool.self, forKey: .claudeShipDisabled) ?? false
        // Saved off by a build before the record: that build wrote the "off"
        // entries. A later build always saves the key while off.
        claudeShipLegacyOff = try c.decodeIfPresent(Bool.self, forKey: .claudeShipLegacyOff) ?? claudeShipDisabled
        claudeShipReclaimToken = try c.decodeIfPresent(String.self, forKey: .claudeShipReclaimToken)
        digitalOceanToken = try c.decodeIfPresent(String.self, forKey: .digitalOceanToken) ?? ""
        linearToken = try c.decodeIfPresent(String.self, forKey: .linearToken) ?? ""
        twilioCredential = try c.decodeIfPresent(TwilioCredential.self, forKey: .twilioCredential) ?? TwilioCredential()
        awsCredentials = try c.decodeIfPresent(AWSCredentials.self, forKey: .awsCredentials) ?? AWSCredentials()
        bedrockEnabled = try c.decodeIfPresent(Bool.self, forKey: .bedrockEnabled) ?? false
        bedrockModelID = try c.decodeIfPresent(String.self, forKey: .bedrockModelID) ?? ""
        claudeGatewayBaseURL = try c.decodeIfPresent(String.self, forKey: .claudeGatewayBaseURL)
        claudeGatewayModels = try c.decodeIfPresent([String: String].self, forKey: .claudeGatewayModels) ?? [:]
        dockerRegistries = try c.decodeIfPresent([DockerRegistryCredential].self, forKey: .dockerRegistries) ?? []
        httpDatabases = try c.decodeIfPresent([HTTPDatabaseEndpoint].self, forKey: .httpDatabases) ?? []
        apiKeyRequiresApproval = try c.decodeIfPresent(Bool.self, forKey: .apiKeyRequiresApproval) ?? false
        digitalOceanTokenRequiresApproval = try c.decodeIfPresent(Bool.self, forKey: .digitalOceanTokenRequiresApproval) ?? false
        linearTokenRequiresApproval = try c.decodeIfPresent(Bool.self, forKey: .linearTokenRequiresApproval) ?? false
        sshKeyRequiresApproval = try c.decodeIfPresent(Bool.self, forKey: .sshKeyRequiresApproval) ?? false
        closeAction = try c.decodeIfPresent(CloseAction.self, forKey: .closeAction) ?? .ask
        bootAtStartup = try c.decodeIfPresent(Bool.self, forKey: .bootAtStartup) ?? false
        memorySaver = try c.decodeIfPresent(Bool.self, forKey: .memorySaver) ?? true
        taskFinish = try c.decodeIfPresent(TaskFinish.self, forKey: .taskFinish)
        taskCheck = try c.decodeIfPresent(Bool.self, forKey: .taskCheck)
        taskModels = try? c.decodeIfPresent([String: [String: String]].self, forKey: .taskModels)
        // An unknown value (a newer build's) falls back to the default.
        kimiApprovals = (try? c.decodeIfPresent(KimiApprovals.self, forKey: .kimiApprovals)) ?? .neverAsk
        mcpServers = try c.decodeIfPresent([MCPServer].self, forKey: .mcpServers) ?? []
        // Pre-upgrade profiles have no homeModel key → they stay on the
        // legacy virtiofs home until the user accepts the migration.
        homeModel = try c.decodeIfPresent(HomeModel.self, forKey: .homeModel) ?? .virtiofs
        homeImageGB = try c.decodeIfPresent(Int.self, forKey: .homeImageGB)
    }

    /// Explicit encoder — skips the legacy `folderPath` key (we only ever
    /// read it during migration), so the JSON only carries `folderPaths`.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(tool, forKey: .tool)
        try c.encodeIfPresent(ompProvider, forKey: .ompProvider)
        try c.encodeIfPresent(ompBaseURL, forKey: .ompBaseURL)
        try c.encodeIfPresent(ompModel, forKey: .ompModel)
        try c.encode(authMode, forKey: .authMode)
        try c.encodeIfPresent(apiKey, forKey: .apiKey)
        try c.encode(folderPaths, forKey: .folderPaths)
        if !readOnlyFolderPaths.isEmpty { try c.encode(readOnlyFolderPaths, forKey: .readOnlyFolderPaths) }
        try c.encodeIfPresent(sshPublicKey, forKey: .sshPublicKey)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encodeIfPresent(lastUsedAt, forKey: .lastUsedAt)
        try c.encodeIfPresent(baseImageVersionAtClone, forKey: .baseImageVersionAtClone)
        try c.encodeIfPresent(baseImageUpgradeDeclinedFor, forKey: .baseImageUpgradeDeclinedFor)
        try c.encodeIfPresent(baseImageUpgradeRemindAfter, forKey: .baseImageUpgradeRemindAfter)
        try c.encodeIfPresent(baseImageUpgradeAcceptedFor, forKey: .baseImageUpgradeAcceptedFor)
        try c.encodeIfPresent(agentReach, forKey: .agentReach)
        try c.encode(color, forKey: .color)
        try c.encode(comments, forKey: .comments)
        try c.encode(memoryGB, forKey: .memoryGB)
        try c.encode(nativeTerminal, forKey: .nativeTerminal)
        try c.encode(gitUserName, forKey: .gitUserName)
        try c.encode(importedConfigFiles, forKey: .importedConfigFiles)
        try c.encode(gitUserEmail, forKey: .gitUserEmail)
        try c.encode(useTerminalAppDefaults, forKey: .useTerminalAppDefaults)
        try c.encodeIfPresent(customFontFamily, forKey: .customFontFamily)
        try c.encodeIfPresent(customFontSize, forKey: .customFontSize)
        try c.encodeIfPresent(customBackgroundHex, forKey: .customBackgroundHex)
        try c.encodeIfPresent(customForegroundHex, forKey: .customForegroundHex)
        try c.encode(fontLigatures, forKey: .fontLigatures)
        try c.encode(networkMode, forKey: .networkMode)
        try c.encodeIfPresent(bridgedInterfaceID, forKey: .bridgedInterfaceID)
        try c.encode(cursorShape, forKey: .cursorShape)
        try c.encode(cursorBlink, forKey: .cursorBlink)
        try c.encode(windowOpacity, forKey: .windowOpacity)
        try c.encodeIfPresent(keyboardLayoutOverride, forKey: .keyboardLayoutOverride)
        try c.encodeIfPresent(keyRepeatDelayMs, forKey: .keyRepeatDelayMs)
        try c.encodeIfPresent(keyRepeatRateHz, forKey: .keyRepeatRateHz)
        if !gitHTTPSCredentials.isEmpty {
            try c.encode(gitHTTPSCredentials, forKey: .gitHTTPSCredentials)
        }
        if !additionalTools.isEmpty {
            try c.encode(additionalTools, forKey: .additionalTools)
        }
        if !manualTokens.isEmpty {
            try c.encode(manualTokens, forKey: .manualTokens)
        }
        if !mintedCredentials.isEmpty {
            try c.encode(mintedCredentials, forKey: .mintedCredentials)
        }
        if !importedSSHKeys.isEmpty {
            try c.encode(importedSSHKeys, forKey: .importedSSHKeys)
        }
        if !environmentVariables.isEmpty {
            try c.encode(environmentVariables, forKey: .environmentVariables)
        }
        if traceLevel != .off {
            try c.encode(traceLevel, forKey: .traceLevel)
        }
        if browserPersistent {
            try c.encode(browserPersistent, forKey: .browserPersistent)
        }
        // Encode only when non-default so existing profiles stay compact and
        // migrate to the right defaults (uploads/downloads on, media off).
        if !browserAllowUploads { try c.encode(browserAllowUploads, forKey: .browserAllowUploads) }
        if !browserAllowDownloads { try c.encode(browserAllowDownloads, forKey: .browserAllowDownloads) }
        if browserWebcam { try c.encode(browserWebcam, forKey: .browserWebcam) }
        if browserMicrophone { try c.encode(browserMicrophone, forKey: .browserMicrophone) }
        if browserDisabled { try c.encode(browserDisabled, forKey: .browserDisabled) }
        // Only emit privateMode when true — keeps default-config JSON
        // small for the common (managed-mode-streaming) case.
        if privateMode {
            try c.encode(privateMode, forKey: .privateMode)
        }
        // Only emit Fusion config when set, so profiles that never touch
        // Fusion serialize compactly (no spurious diffs). Legacy `fusionEnabled`
        // is intentionally never written back.
        if !fusionLegs.isEmpty {
            try c.encode(fusionLegs, forKey: .fusionLegs)
        }
        if let fusionJudgeProvider {
            try c.encode(fusionJudgeProvider, forKey: .fusionJudgeProvider)
        }
        if let fusionJudgeModel {
            try c.encode(fusionJudgeModel, forKey: .fusionJudgeModel)
        }
        if let fusionLocalLeg, !fusionLocalLeg.isEmpty {
            try c.encode(fusionLocalLeg, forKey: .fusionLocalLeg)
        }
        if fusionJudgeLocal {
            try c.encode(fusionJudgeLocal, forKey: .fusionJudgeLocal)
        }
        // Routing: only emit when non-default so cloud-only profiles stay compact.
        if modelRouting != .cloud {
            try c.encode(modelRouting, forKey: .modelRouting)
        }
        if let activeModelID, !activeModelID.isEmpty {
            try c.encode(activeModelID, forKey: .activeModelID)
        }
        if let localEngineURL, !localEngineURL.isEmpty {
            try c.encode(localEngineURL, forKey: .localEngineURL)
        }
        try c.encodeIfPresent(modelOverride, forKey: .modelOverride)
        if let localEngineAPIKey, !localEngineAPIKey.isEmpty {
            try c.encode(localEngineAPIKey, forKey: .localEngineAPIKey)
        }
        if subscriptionTokenSwap != .unset {
            try c.encode(subscriptionTokenSwap, forKey: .subscriptionTokenSwap)
        }
        if codexTokenSwap != .unset {
            try c.encode(codexTokenSwap, forKey: .codexTokenSwap)
        }
        if !kubeconfigs.isEmpty {
            try c.encode(kubeconfigs, forKey: .kubeconfigs)
        }
        // Encode guardrails unconditionally (like supplyChain below): its inner
        // encode() emits only non-default fields, so a default profile yields an
        // empty `guardrails: {}`. This is required now that allowInsecureBypass
        // defaults ON — an `isActive` gate would drop the block for a profile
        // whose only non-default is the bypass turned OFF, silently reverting it
        // to ON on reload.
        try c.encode(guardrails, forKey: .guardrails)
        if !egressRules.isEmpty {
            try c.encode(egressRules, forKey: .egressRules)
        }
        if !networkPolicy.isEmpty {
            try c.encode(networkPolicy, forKey: .networkPolicy)
        }
        if !openShellProviders.isEmpty {
            try c.encode(openShellProviders, forKey: .openShellProviders)
        }
        if openShellAdvisorMode != "off" {
            try c.encode(openShellAdvisorMode, forKey: .openShellAdvisorMode)
        }
        if watchdogMode != "off" {
            try c.encode(watchdogMode, forKey: .watchdogMode)
        }
        if strictCredentials {
            try c.encode(strictCredentials, forKey: .strictCredentials)
        }
        if strictSandbox {
            try c.encode(strictSandbox, forKey: .strictSandbox)
        }
        if openShellCredentialPlaceholders {
            try c.encode(true, forKey: .openShellCredentialPlaceholders)
        }
        if !sandboxHomePackages { try c.encode(false, forKey: .sandboxHomePackages) }
        if !sandboxSystemPackages { try c.encode(false, forKey: .sandboxSystemPackages) }
        if kernelSentry != .off {
            try c.encode(kernelSentry, forKey: .kernelSentry)
        }
        try c.encodeIfPresent(logAllowedConnections, forKey: .logAllowedConnections)
        try c.encodeIfPresent(tellAgentOnDeny, forKey: .tellAgentOnDeny)
        if disableExfiltrationAlerts {
            try c.encode(disableExfiltrationAlerts, forKey: .disableExfiltrationAlerts)
        }
        if disableTransparentProxy {
            try c.encode(disableTransparentProxy, forKey: .disableTransparentProxy)
        }
        // Encode supply-chain unconditionally: its empty/default form
        // already represents "all defaults" via the inner encode()
        // which only emits non-default fields. This means a profile
        // with all-default supply chain (the new-profile state) gets
        // an empty `supplyChain: {}` blob, but adding any non-default
        // toggle gets persisted automatically.
        try c.encode(supplyChain, forKey: .supplyChain)
        try c.encode(promptInjection, forKey: .promptInjection)
        if pii != PIIPolicy() { try c.encode(pii, forKey: .pii) }
        if squelch != SquelchPolicy() { try c.encode(squelch, forKey: .squelch) }
        if claudeShipDisabled { try c.encode(true, forKey: .claudeShipDisabled) }
        if claudeShipDisabled || claudeShipLegacyOff { try c.encode(claudeShipLegacyOff, forKey: .claudeShipLegacyOff) }
        try c.encodeIfPresent(claudeShipReclaimToken, forKey: .claudeShipReclaimToken)
        if !digitalOceanToken.isEmpty {
            try c.encode(digitalOceanToken, forKey: .digitalOceanToken)
        }
        if !linearToken.isEmpty {
            try c.encode(linearToken, forKey: .linearToken)
        }
        if twilioCredential.isUsable || twilioCredential.requireApproval {
            try c.encode(twilioCredential, forKey: .twilioCredential)
        }
        if awsCredentials.isUsable
            || !awsCredentials.region.isEmpty
            || !awsCredentials.accessKeyID.isEmpty
            || awsCredentials.authMode != .staticKeys {
            try c.encode(awsCredentials, forKey: .awsCredentials)
        }
        if bedrockEnabled { try c.encode(true, forKey: .bedrockEnabled) }
        if !bedrockModelID.isEmpty { try c.encode(bedrockModelID, forKey: .bedrockModelID) }
        try c.encodeIfPresent(claudeGatewayBaseURL, forKey: .claudeGatewayBaseURL)
        if !claudeGatewayModels.isEmpty { try c.encode(claudeGatewayModels, forKey: .claudeGatewayModels) }
        if !dockerRegistries.isEmpty {
            try c.encode(dockerRegistries, forKey: .dockerRegistries)
        }
        if !httpDatabases.isEmpty {
            try c.encode(httpDatabases, forKey: .httpDatabases)
        }
        if apiKeyRequiresApproval { try c.encode(true, forKey: .apiKeyRequiresApproval) }
        if digitalOceanTokenRequiresApproval {
            try c.encode(true, forKey: .digitalOceanTokenRequiresApproval)
        }
        if linearTokenRequiresApproval {
            try c.encode(true, forKey: .linearTokenRequiresApproval)
        }
        if sshKeyRequiresApproval { try c.encode(true, forKey: .sshKeyRequiresApproval) }
        try c.encode(closeAction, forKey: .closeAction)
        if bootAtStartup { try c.encode(bootAtStartup, forKey: .bootAtStartup) }
        if !memorySaver { try c.encode(memorySaver, forKey: .memorySaver) }
        try c.encodeIfPresent(taskFinish, forKey: .taskFinish)
        try c.encodeIfPresent(taskCheck, forKey: .taskCheck)
        try c.encodeIfPresent(taskModels, forKey: .taskModels)
        if kimiApprovals != .neverAsk { try c.encode(kimiApprovals, forKey: .kimiApprovals) }
        // Encode homeModel unconditionally: its ABSENCE is what marks a
        // pre-upgrade profile (decoder defaults to .virtiofs), so a new
        // ext4 profile must always carry the key explicitly.
        try c.encode(homeModel, forKey: .homeModel)
        try c.encodeIfPresent(homeImageGB, forKey: .homeImageGB)
        if !mcpServers.isEmpty {
            try c.encode(mcpServers, forKey: .mcpServers)
        }
    }

    /// Every tool configured on this profile, primary first. Each entry
    /// is a self-contained ToolSpec — sites that need to enumerate every
    /// agent (e.g. SessionDisk's api_key.env writer, the welcome message)
    /// can iterate this without caring which one is "primary".
    public var allToolSpecs: [ToolSpec] {
        // The primary tool's local model is the profile-level activeModelID;
        // its omp provider/base-URL/model come from the profile-level mirrors.
        var specs = [ToolSpec(tool: tool, authMode: authMode, apiKey: apiKey,
                              localModelID: activeModelID,
                              ompProvider: ompProvider, ompBaseURL: ompBaseURL,
                              ompModel: ompModel)]
        // Defensive: filter out any duplicate of the primary in case the
        // editor's invariant slipped (or a JSON edit bypassed the decoder).
        for s in additionalTools where s.tool != tool {
            specs.append(s)
        }
        return specs
    }

    // MARK: - Local Models ↔ Agents sync (Bug#6)

    /// Pin every agent (primary + additional) at the on-host engine. Called when
    /// the user turns on local mode and picks a model in "Local Models", so that
    /// one action configures the workspace's agents — no second trip to the
    /// "Agents" pane. Each `.local` agent serves the profile's `activeModelID`.
    public mutating func setAllAgentsLocal() {
        authMode = .local
        for i in additionalTools.indices { additionalTools[i].authMode = .local }
    }

    /// Undo `setAllAgentsLocal` when local mode is turned off (routing leaves
    /// `.local`): restore each agent's pre-local auth from `prior` so a
    /// subscription isn't clobbered, falling back to `.token`. Only touches
    /// agents currently in `.local` mode, so a manually cloud-configured agent
    /// is left alone.
    public mutating func clearAgentsLocal(restoring prior: [Tool: AuthMode] = [:]) {
        if authMode == .local { authMode = prior[tool] ?? .token }
        for i in additionalTools.indices where additionalTools[i].authMode == .local {
            additionalTools[i].authMode = prior[additionalTools[i].tool] ?? .token
        }
    }

    // MARK: - Fusion eligibility

    /// The providers an Oh My Pi leg can be fused on: the ones whose wire
    /// Fusion already speaks (Anthropic Messages, OpenAI / xAI chat). omp on
    /// z.ai or a custom endpoint isn't offered as a leg.
    public static let fusionOmpProviders: Set<OmpProvider> = [.anthropic, .openai, .xai]

    /// True when `tool` is enabled in this profile AND has a credential Fusion
    /// can drive as a leg: an API key (token mode), Bedrock (Claude only), or a
    /// subscription (host-side — assumed registered; the leg call fails
    /// gracefully if not). Used for the panel's leg checkboxes + judge picker.
    ///
    /// Reads the profile's own tool specs — call it on the workspace's
    /// EFFECTIVE profile (`overlaidWithGlobalModels`, i.e. Preferences › Models
    /// + the workspace override projected on), not the stored one: since the
    /// global Models store, the stored specs only hold legacy per-workspace
    /// credentials (which the overlay keeps for unregistered providers).
    public func hasUsableCredential(for tool: Tool) -> Bool {
        // Hermes isn't a Fusion leg: its providers are the other agents'
        // (and omp's), already fusable on their own.
        if tool == .hermes { return false }
        guard let s = allToolSpecs.first(where: { $0.tool == tool }) else { return false }
        switch s.authMode {
        case .token:
            // omp: only on a provider Fusion can call (see fusionOmpProviders).
            if tool.switchesProvider, !Self.fusionOmpProviders.contains(s.effectiveOmpProvider) { return false }
            return !(s.apiKey ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .bedrock:
            return tool == .claude && awsCredentials.isUsable
        case .subscription:
            // omp is API-key only — it has no subscription to borrow.
            return !tool.switchesProvider
        case .local:
            // A tool in local mode has no *cloud* identity, so it isn't a
            // cloud Fusion leg. The local Fusion leg/judge is a standalone
            // backend (`fusionLocalLeg` / `fusionJudgeLocal`), not tied to a
            // tool's credential.
            return false
        }
    }

    /// Providers that can participate in Fusion (enabled + credentialed).
    public var fusionUsableProviders: [Tool] {
        Tool.allCases.filter { hasUsableCredential(for: $0) }
    }

    /// `modelRouting`, but a *pure*-`.local` route with no agent actually in
    /// `.local` auth mode is downgraded to `.cloud`.
    ///
    /// `modelRouting == .local` is the mechanism that reroutes a cloud-auth
    /// agent's LLM calls (e.g. to `api.anthropic.com`) onto the on-host MLX
    /// engine. That only makes sense when an agent is genuinely meant to run
    /// locally. If a profile is flagged `.local` yet **no** tool is in `.local`
    /// auth mode — e.g. a subscription Claude that still has a model selected —
    /// honoring it would short-circuit the agent's management calls and reroute
    /// `/v1/messages` into the engine, returning empty/garbled 200s instead of
    /// the real subscription response. Treat that as cloud.
    public var effectiveModelRouting: Routing {
        if modelRouting == .local,
           !allToolSpecs.contains(where: { $0.authMode == .local }) {
            return .cloud
        }
        return modelRouting
    }

    /// Base domains of the cloud providers whose agent is in `.local` auth
    /// mode. The proxy uses this to keep routing *per-agent* in a mixed
    /// profile: only a host owned by a genuinely-local agent gets short-
    /// circuited / rerouted to the engine, so a subscription Claude sharing a
    /// VM with a local Codex still reaches `api.anthropic.com`.
    public var localProviderCloudHosts: Set<String> {
        // A workspace can mix agents: Claude on an Anthropic API key or
        // subscription next to omp (or Codex, Kimi…) on a private server.
        // A host is only "local" when no agent that is NOT local speaks to
        // it — a cloud agent's traffic always wins. Without this, a local
        // omp (Anthropic is its default provider) put anthropic.com in the
        // set, and a token/subscription Claude in the same workspace had its
        // /v1/messages rerouted to the private server and its management
        // calls answered with `{}` ("API returned an empty or malformed
        // response"). The launch overlay enables every agent, so that hit
        // every Claude workspace once omp was set to a local model.
        var local: Set<String> = []
        var cloud: Set<String> = []
        for spec in allToolSpecs {
            if spec.authMode == .local {
                // A local omp is configured against the bromure.llm sentinel
                // (omp-models.yml `bromure` provider) and never calls its
                // provider's real host; it claims none.
                if spec.tool.switchesProvider { continue }
                local.formUnion(Self.providerHosts(spec))
            } else {
                cloud.formUnion(Self.providerHosts(spec))
            }
        }
        return local.subtracting(cloud)
    }

    /// The cloud hosts an agent speaks to natively (omp: its provider's).
    static func providerHosts(_ spec: ToolSpec) -> Set<String> {
        switch spec.tool {
        case .claude: return ["anthropic.com"]
        case .codex:  return ["openai.com", "chatgpt.com"]
        case .grok:   return ["x.ai", "grok.com"]
        case .kimi:   return ["moonshot.ai", "kimi.com", "kimi.ai"]
        case .muse:   return [MuseCode.apiHost]
        case .omp, .hermes:
            switch spec.effectiveOmpProvider {
            case .anthropic: return ["anthropic.com"]
            case .openai:    return ["openai.com", "chatgpt.com"]
            case .xai:       return ["x.ai", "grok.com"]
            case .zai:       return ["z.ai"]
            case .nous:      return ["nousresearch.com"]
            case .custom:
                if let h = spec.ompBaseURL.flatMap({ URL(string: $0)?.host }) { return [h.lowercased()] }
                return []
            }
        }
    }

    /// The model id the on-host engine should serve for this profile, or
    /// nil if no local inference is needed. Single-engine phase: one model.
    /// A tool explicitly in `.local` mode wins (primary first); otherwise
    /// Local/Hybrid routing needs the active model served too.
    public var localEngineModelID: String? {
        // Any agent in `.local` mode serves the profile's single active model.
        if allToolSpecs.contains(where: { $0.authMode == .local }),
           let m = activeModelID, !m.isEmpty { return m }
        // A local Fusion leg or judge also needs the engine serving its model.
        if let m = fusionLocalLeg, !m.isEmpty { return m }
        if fusionJudgeLocal, let m = fusionJudgeModel, !m.isEmpty { return m }
        if effectiveModelRouting != .cloud, let m = activeModelID, !m.isEmpty { return m }
        return nil
    }

    /// Every distinct local model this profile would load — per-tool `.local`
    /// agents, the Fusion local leg + judge, and the active/routing model.
    /// Used to warn when their combined memory approaches the host's, since
    /// the engine can serve several at once (parallel models).
    public var distinctLocalModelIDs: [String] {
        var ids = Set<String>()
        // Every `.local` agent (primary or additional) serves activeModelID.
        if allToolSpecs.contains(where: { $0.authMode == .local }),
           let m = activeModelID { ids.insert(m) }
        if let m = fusionLocalLeg { ids.insert(m) }
        if fusionJudgeLocal, let m = fusionJudgeModel { ids.insert(m) }
        if effectiveModelRouting != .cloud, let m = activeModelID { ids.insert(m) }
        return ids.filter { !$0.isEmpty }.sorted()
    }

    /// Whether Fusion can be engaged for this profile: at least two providers
    /// have a usable credential. Gates the title-bar toggle; the actual legs
    /// used are `fusionLegs` (intersected with usable providers) at runtime.
    public var fusionConfigurable: Bool {
        // Cloud providers with creds, plus the local leg if one is selected.
        fusionUsableProviders.count + ((fusionLocalLeg?.isEmpty == false) ? 1 : 0) >= 2
    }

    /// Resolve the final styling for this profile. Each `customX` field
    /// overrides Terminal.app's value; missing fields fall through to the
    /// Terminal default. The legacy `useTerminalAppDefaults` flag is no
    /// longer consulted — it's preserved on disk for backward compat
    /// only, since older profiles with that flag set true used to make
    /// `customX` get silently ignored (the bug that ate font picks).
    ///
    /// Font names starting with `.` (e.g. `.AppleSystemUIFont`) are
    /// macOS-internal identifiers that Linux fontconfig cannot resolve;
    /// kitty silently falls back when handed one. We rewrite to the
    /// always-installed JetBrains Mono instead.
    public func resolveStyle(against terminalDefaults: TerminalAppDefaults) -> TerminalAppDefaults {
        let raw = customFontFamily ?? terminalDefaults.fontFamily
        let safeFamily = (raw.hasPrefix(".") || raw.isEmpty) ? "JetBrains Mono" : raw
        return TerminalAppDefaults(
            fontFamily:     safeFamily,
            fontSize:       customFontSize     ?? terminalDefaults.fontSize,
            backgroundHex:  customBackgroundHex ?? terminalDefaults.backgroundHex,
            foregroundHex:  customForegroundHex ?? terminalDefaults.foregroundHex
        )
    }
}

/// Real OAuth tokens captured from a `claude login` / `codex login`
/// flow inside the VM, stored on the host so the proxy can swap them
/// onto the wire and so future sessions don't require re-login.
/// Always lives in the encrypted secrets blob, never in profile.json.
public struct StoredOAuthTokens: Codable, Sendable, Equatable {
    public let accessToken: String
    public let refreshToken: String
    /// Codex carries an `id_token` alongside access/refresh; Claude
    /// doesn't. Optional so one struct serves both providers.
    public let idToken: String?
    public let savedAt: Date

    public init(accessToken: String, refreshToken: String,
                idToken: String? = nil, savedAt: Date = Date()) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.idToken = idToken
        self.savedAt = savedAt
    }
}

/// At-rest secret payload — everything that should never appear on
/// disk in plaintext. ProfileStore extracts these out of the in-memory
/// Profile before serialising profile.json, AES-GCM-encrypts the
/// JSON-encoded form with the keychain master key, and writes
/// `secrets.enc` next to it.
///
/// Every field is keyed by the parent collection's stable id (the
/// `additionalTools[].tool.rawValue`, the `gitHTTPSCredentials[].id`,
/// etc.) so editor reorderings don't desync secrets from their slots.
struct ProfileSecrets: Codable {
    var apiKey: String?
    /// Keyed by `Tool.rawValue` ("claude", "codex").
    var additionalToolApiKeys: [String: String]
    /// Keyed by `GitHTTPSCredential.id.uuidString`.
    var gitHTTPSTokens: [String: String]
    /// Keyed by `ManualToken.id.uuidString`.
    var manualTokenValues: [String: String]
    /// Whole kubeconfig entries, in their entirety. Cert PEMs, exec
    /// commands, tokens — too sensitive to ever sit in profile.json.
    var kubeconfigs: [KubeconfigEntry]?
    /// DigitalOcean PAT.
    var digitalOceanToken: String?
    /// Linear personal API key. Optional so older `secrets.enc` blobs
    /// (written before this field existed) keep decoding cleanly.
    var linearToken: String?
    /// AWS secret access key + session token (the two real secrets in
    /// an AWS credential set — accessKeyID is identity-only).
    var awsSecretAccessKey: String?
    var awsSessionToken: String?
    /// Twilio Auth Token / API Key secret (the SID is identity and stays in
    /// profile.json). Optional so older `secrets.enc` blobs keep decoding.
    var twilioSecret: String?
    /// The workspace's own model-provider API keys (Models pane override),
    /// keyed by `ModelProvider.rawValue`, plus its own custom-server key.
    /// Optional so older `secrets.enc` blobs keep decoding.
    var modelProviderKeys: [String: String]?
    var modelLocalServerKey: String?
    /// Keyed by `DockerRegistryCredential.id.uuidString`. Holds the
    /// raw registry password / access token; the host + username live
    /// in profile.json since they're identity, not secret. Optional so
    /// older `secrets.enc` blobs (written before this field existed)
    /// keep decoding cleanly.
    var dockerRegistryPasswords: [String: String]?
    /// HTTPS-database real secrets. Keyed by HTTPDatabaseEndpoint.id.uuidString.
    /// Optional for forward-compat with older `secrets.enc` blobs.
    var httpDatabaseSecrets: [String: String]?
    /// Real OAuth bearer pairs for the subscription-token swap path.
    /// When set, new sessions for this profile auto-seed the VM's
    /// credentials file with proxy-side fakes derived from these
    /// reals; on the wire the proxy swaps fakes back to reals.
    var defaultClaudeTokens: StoredOAuthTokens?
    var defaultCodexTokens: StoredOAuthTokens?
    /// MCP server bearer tokens. Keyed by MCPServer.id.uuidString.
    var mcpBearerTokens: [String: String]?
    /// MCP OAuth state blobs. Keyed by MCPServer.id.uuidString.
    var mcpOAuthStates: [String: MCPOAuthState]?
    /// MCP server environment-variable values (commonly API keys).
    /// Keyed by "<serverID>/<variableID>". Optional for forward-compat.
    var mcpEnvironmentValues: [String: String]?
    /// MCP raw-JSON config blobs (free-form — can embed OAuth blocks and
    /// tokens, so treated as secret wholesale). Keyed by MCPServer.id.
    var mcpRawJSONs: [String: String]?
    /// Profile-level environment-variable values. Documented as non-secret,
    /// but nothing stops a user from putting a key in one — so they're
    /// write-only over the remote export path like everything else here.
    /// Keyed by EnvironmentVariable.id.uuidString.
    var environmentVariableValues: [String: String]?
    /// Minted credentials' real values, keyed by MintedCredential.id: the
    /// token or secret access key, and the session token. Optional for
    /// older `secrets.enc` blobs.
    var mintedCredentialSecrets: [String: MintedSecret]?
    struct MintedSecret: Codable, Equatable {
        var secret: String
        var sessionToken: String
    }

    var isEmpty: Bool {
        (apiKey?.isEmpty ?? true)
            && additionalToolApiKeys.isEmpty
            && gitHTTPSTokens.isEmpty
            && manualTokenValues.isEmpty
            && (kubeconfigs?.isEmpty ?? true)
            && (digitalOceanToken?.isEmpty ?? true)
            && (linearToken?.isEmpty ?? true)
            && (awsSecretAccessKey?.isEmpty ?? true)
            && (awsSessionToken?.isEmpty ?? true)
            && (twilioSecret?.isEmpty ?? true)
            && (modelProviderKeys?.isEmpty ?? true)
            && (modelLocalServerKey?.isEmpty ?? true)
            && (dockerRegistryPasswords?.isEmpty ?? true)
            && defaultClaudeTokens == nil
            && defaultCodexTokens == nil
            && (mcpBearerTokens?.isEmpty ?? true)
            && (mcpOAuthStates?.isEmpty ?? true)
            && (mcpEnvironmentValues?.isEmpty ?? true)
            && (mcpRawJSONs?.isEmpty ?? true)
            && (environmentVariableValues?.isEmpty ?? true)
            && (mintedCredentialSecrets?.isEmpty ?? true)
    }

    /// Pull every secret string out of the profile, replacing them
    /// with empty placeholders, and return the harvested set.
    static func extract(stripping profile: inout Profile) -> ProfileSecrets {
        var s = ProfileSecrets(apiKey: nil,
                               additionalToolApiKeys: [:],
                               gitHTTPSTokens: [:],
                               manualTokenValues: [:])

        if let k = profile.apiKey, !k.isEmpty {
            s.apiKey = k
            profile.apiKey = nil
        }

        for (i, spec) in profile.additionalTools.enumerated() {
            if let k = spec.apiKey, !k.isEmpty {
                s.additionalToolApiKeys[spec.tool.rawValue] = k
                profile.additionalTools[i].apiKey = nil
            }
        }

        for (i, cred) in profile.gitHTTPSCredentials.enumerated() {
            if !cred.token.isEmpty {
                s.gitHTTPSTokens[cred.id.uuidString] = cred.token
                profile.gitHTTPSCredentials[i].token = ""
            }
        }

        for (i, t) in profile.manualTokens.enumerated() {
            if !t.realValue.isEmpty {
                s.manualTokenValues[t.id.uuidString] = t.realValue
                profile.manualTokens[i].realValue = ""
            }
        }

        for (i, m) in profile.mintedCredentials.enumerated() where !m.secret.isEmpty || !m.sessionToken.isEmpty {
            s.mintedCredentialSecrets = s.mintedCredentialSecrets ?? [:]
            s.mintedCredentialSecrets?[m.id.uuidString] = MintedSecret(secret: m.secret, sessionToken: m.sessionToken)
            profile.mintedCredentials[i].secret = ""
            profile.mintedCredentials[i].sessionToken = ""
        }

        if !profile.kubeconfigs.isEmpty {
            s.kubeconfigs = profile.kubeconfigs
            profile.kubeconfigs = []
        }
        if !profile.digitalOceanToken.isEmpty {
            s.digitalOceanToken = profile.digitalOceanToken
            profile.digitalOceanToken = ""
        }
        if !profile.linearToken.isEmpty {
            s.linearToken = profile.linearToken
            profile.linearToken = ""
        }
        if !profile.awsCredentials.secretAccessKey.isEmpty {
            s.awsSecretAccessKey = profile.awsCredentials.secretAccessKey
            profile.awsCredentials.secretAccessKey = ""
        }
        if !profile.awsCredentials.sessionToken.isEmpty {
            s.awsSessionToken = profile.awsCredentials.sessionToken
            profile.awsCredentials.sessionToken = ""
        }
        if !profile.twilioCredential.secret.isEmpty {
            s.twilioSecret = profile.twilioCredential.secret
            profile.twilioCredential.secret = ""
        }
        if var o = profile.modelOverride {
            var keys: [String: String] = [:]
            // The redaction stand-in ("••••••••", what a describe/export sends
            // for a key) is no key: lifted as one, it overwrote the stored key
            // on the round trip -- a fat client's save, or `PATCH` of a fetched
            // document -- and the proxy then sent it upstream (non-ASCII: every
            // request refused as malformed).
            for k in o.settings.providers.indices {
                if let key = o.settings.providers[k].apiKey, !key.isEmpty {
                    if !ModelSettings.isRedactedSecret(key) { keys[o.settings.providers[k].provider.rawValue] = key }
                    o.settings.providers[k].apiKey = ""
                }
            }
            if let key = o.settings.localServer?.apiKey, !key.isEmpty {
                if !ModelSettings.isRedactedSecret(key) { s.modelLocalServerKey = key }
                o.settings.localServer?.apiKey = ""
            }
            if !keys.isEmpty { s.modelProviderKeys = keys }
            profile.modelOverride = o
        }

        for (i, reg) in profile.dockerRegistries.enumerated() {
            if !reg.password.isEmpty {
                if s.dockerRegistryPasswords == nil { s.dockerRegistryPasswords = [:] }
                s.dockerRegistryPasswords?[reg.id.uuidString] = reg.password
                profile.dockerRegistries[i].password = ""
            }
        }

        for (i, db) in profile.httpDatabases.enumerated() {
            if !db.secret.isEmpty {
                if s.httpDatabaseSecrets == nil { s.httpDatabaseSecrets = [:] }
                s.httpDatabaseSecrets?[db.id.uuidString] = db.secret
                profile.httpDatabases[i].secret = ""
            }
        }

        if let t = profile.defaultClaudeTokens {
            s.defaultClaudeTokens = t
            profile.defaultClaudeTokens = nil
        }
        if let t = profile.defaultCodexTokens {
            s.defaultCodexTokens = t
            profile.defaultCodexTokens = nil
        }

        for (i, server) in profile.mcpServers.enumerated() {
            if !server.bearerToken.isEmpty {
                if s.mcpBearerTokens == nil { s.mcpBearerTokens = [:] }
                s.mcpBearerTokens?[server.id.uuidString] = server.bearerToken
                profile.mcpServers[i].bearerToken = ""
            }
            if let oauth = server.oauthState {
                if s.mcpOAuthStates == nil { s.mcpOAuthStates = [:] }
                s.mcpOAuthStates?[server.id.uuidString] = oauth
                profile.mcpServers[i].oauthState = nil
            }
            for (j, env) in server.environment.enumerated() where !env.value.isEmpty {
                if s.mcpEnvironmentValues == nil { s.mcpEnvironmentValues = [:] }
                s.mcpEnvironmentValues?["\(server.id.uuidString)/\(env.id.uuidString)"] = env.value
                profile.mcpServers[i].environment[j].value = ""
            }
            if !server.rawJSON.isEmpty {
                if s.mcpRawJSONs == nil { s.mcpRawJSONs = [:] }
                s.mcpRawJSONs?[server.id.uuidString] = server.rawJSON
                profile.mcpServers[i].rawJSON = ""
            }
        }

        for (i, env) in profile.environmentVariables.enumerated() where !env.value.isEmpty {
            if s.environmentVariableValues == nil { s.environmentVariableValues = [:] }
            s.environmentVariableValues?[env.id.uuidString] = env.value
            profile.environmentVariables[i].value = ""
        }

        return s
    }

    /// Mutates the profile to restore secrets onto the matching
    /// fields. Missing keys are tolerated — they leave the field
    /// empty, which the editor will surface as "needs re-entry".
    func apply(to profile: inout Profile) {
        if let k = apiKey { profile.apiKey = k }

        for (i, spec) in profile.additionalTools.enumerated() {
            if let k = additionalToolApiKeys[spec.tool.rawValue] {
                profile.additionalTools[i].apiKey = k
            }
        }

        for (i, cred) in profile.gitHTTPSCredentials.enumerated() {
            if let t = gitHTTPSTokens[cred.id.uuidString] {
                profile.gitHTTPSCredentials[i].token = t
            }
        }

        for (i, t) in profile.manualTokens.enumerated() {
            if let v = manualTokenValues[t.id.uuidString] {
                profile.manualTokens[i].realValue = v
            }
        }

        for (i, m) in profile.mintedCredentials.enumerated() {
            if let v = mintedCredentialSecrets?[m.id.uuidString] {
                profile.mintedCredentials[i].secret = v.secret
                profile.mintedCredentials[i].sessionToken = v.sessionToken
            }
        }

        if let kcs = kubeconfigs { profile.kubeconfigs = kcs }
        if let do_ = digitalOceanToken { profile.digitalOceanToken = do_ }
        if let lin = linearToken { profile.linearToken = lin }
        if let sk = awsSecretAccessKey { profile.awsCredentials.secretAccessKey = sk }
        if let st = awsSessionToken { profile.awsCredentials.sessionToken = st }
        if let tw = twilioSecret { profile.twilioCredential.secret = tw }
        if var o = profile.modelOverride {
            for k in o.settings.providers.indices {
                if let key = modelProviderKeys?[o.settings.providers[k].provider.rawValue],
                   ModelSettings.isRedactedSecret(o.settings.providers[k].apiKey) {
                    o.settings.providers[k].apiKey = key
                }
            }
            if let key = modelLocalServerKey, o.settings.localServer != nil,
               ModelSettings.isRedactedSecret(o.settings.localServer?.apiKey) {
                o.settings.localServer?.apiKey = key
            }
            profile.modelOverride = o
        }
        if let map = dockerRegistryPasswords {
            for (i, reg) in profile.dockerRegistries.enumerated() {
                if let p = map[reg.id.uuidString] {
                    profile.dockerRegistries[i].password = p
                }
            }
        }
        if let map = httpDatabaseSecrets {
            for (i, db) in profile.httpDatabases.enumerated() {
                if let sec = map[db.id.uuidString] {
                    profile.httpDatabases[i].secret = sec
                }
            }
        }
        if let t = defaultClaudeTokens { profile.defaultClaudeTokens = t }
        if let t = defaultCodexTokens { profile.defaultCodexTokens = t }
        if let map = mcpBearerTokens {
            for (i, server) in profile.mcpServers.enumerated() {
                if let t = map[server.id.uuidString] {
                    profile.mcpServers[i].bearerToken = t
                }
            }
        }
        if let map = mcpOAuthStates {
            for (i, server) in profile.mcpServers.enumerated() {
                if let state = map[server.id.uuidString] {
                    profile.mcpServers[i].oauthState = state
                }
            }
        }
        if let map = mcpEnvironmentValues {
            for (i, server) in profile.mcpServers.enumerated() {
                for (j, env) in server.environment.enumerated() {
                    if let v = map["\(server.id.uuidString)/\(env.id.uuidString)"] {
                        profile.mcpServers[i].environment[j].value = v
                    }
                }
            }
        }
        if let map = mcpRawJSONs {
            for (i, server) in profile.mcpServers.enumerated() {
                if let raw = map[server.id.uuidString] {
                    profile.mcpServers[i].rawJSON = raw
                }
            }
        }
        if let map = environmentVariableValues {
            for (i, env) in profile.environmentVariables.enumerated() {
                if let v = map[env.id.uuidString] {
                    profile.environmentVariables[i].value = v
                }
            }
        }
    }

    /// Overlay the non-empty secrets from `newer` on top of `self`.
    /// `self` is the workspace's *existing* on-disk secret set; `newer`
    /// is whatever the caller actually supplied in an edit (harvested via
    /// `extract`, so it only ever holds values the caller typed). Used by
    /// the headless update path: a profile document round-tripped through
    /// `describe`/export comes back with blank secrets, so without this a
    /// save would wipe every stored secret. Keys the caller left blank
    /// keep their existing value; keys the caller set are replaced.
    mutating func overlay(with newer: ProfileSecrets) {
        if let v = newer.apiKey { apiKey = v }
        additionalToolApiKeys.merge(newer.additionalToolApiKeys) { _, n in n }
        gitHTTPSTokens.merge(newer.gitHTTPSTokens) { _, n in n }
        manualTokenValues.merge(newer.manualTokenValues) { _, n in n }
        if let v = newer.mintedCredentialSecrets {
            mintedCredentialSecrets = (mintedCredentialSecrets ?? [:]).merging(v) { _, n in n }
        }
        // Kube round-trips through the redacted export with blank auth. Merge per
        // id so an identity/guardrail edit (name, requireApproval, …) applies while
        // a blank auth keeps the stored cert/token; a real incoming auth still wins.
        // (Only the redacted round-trip paths call overlay; local saves persist the
        // full profile directly, so this never suppresses a local deletion.)
        if let incoming = newer.kubeconfigs, !incoming.isEmpty {
            var merged = kubeconfigs ?? []
            for e in incoming {
                if let i = merged.firstIndex(where: { $0.id == e.id }) {
                    let stored = merged[i]
                    merged[i] = e                    // identity + guardrail edits from the caller
                    // Auth and CA are both redacted on the wire (redactedIdentity):
                    // keep whatever the caller didn't re-enter, so an unrelated edit
                    // (or a token change) can't silently drop the stored cert/token.
                    if e.auth.isBlank      { merged[i].auth = stored.auth }
                    if e.caCertPEM.isEmpty { merged[i].caCertPEM = stored.caCertPEM }
                } else {
                    merged.append(e)
                }
            }
            kubeconfigs = merged
        }
        if let v = newer.digitalOceanToken { digitalOceanToken = v }
        if let v = newer.linearToken { linearToken = v }
        if let v = newer.awsSecretAccessKey { awsSecretAccessKey = v }
        if let v = newer.awsSessionToken { awsSessionToken = v }
        if let v = newer.twilioSecret { twilioSecret = v }
        if let v = newer.modelProviderKeys {
            var merged = modelProviderKeys ?? [:]
            for (k, key) in v where !ModelSettings.isRedactedSecret(key) { merged[k] = key }
            modelProviderKeys = merged
        }
        if let v = newer.modelLocalServerKey, !ModelSettings.isRedactedSecret(v) { modelLocalServerKey = v }
        if let m = newer.dockerRegistryPasswords {
            dockerRegistryPasswords = (dockerRegistryPasswords ?? [:]).merging(m) { _, n in n }
        }
        if let m = newer.httpDatabaseSecrets {
            httpDatabaseSecrets = (httpDatabaseSecrets ?? [:]).merging(m) { _, n in n }
        }
        if let v = newer.defaultClaudeTokens { defaultClaudeTokens = v }
        if let v = newer.defaultCodexTokens { defaultCodexTokens = v }
        if let m = newer.mcpBearerTokens {
            mcpBearerTokens = (mcpBearerTokens ?? [:]).merging(m) { _, n in n }
        }
        if let m = newer.mcpOAuthStates {
            mcpOAuthStates = (mcpOAuthStates ?? [:]).merging(m) { _, n in n }
        }
        if let m = newer.mcpEnvironmentValues {
            mcpEnvironmentValues = (mcpEnvironmentValues ?? [:]).merging(m) { _, n in n }
        }
        if let m = newer.mcpRawJSONs {
            mcpRawJSONs = (mcpRawJSONs ?? [:]).merging(m) { _, n in n }
        }
        if let m = newer.environmentVariableValues {
            environmentVariableValues = (environmentVariableValues ?? [:]).merging(m) { _, n in n }
        }
    }
}

/// Centralized profile-UUID → MAC-address mapping, persisted as
/// `profile-macs.json` under the AC application-support root. Each
/// profile gets one stable MAC the first time it launches and keeps
/// it forever — that's what makes `restoreMachineStateFrom` work
/// across launches (VZ rejects mismatched MACs) and keeps vmnet's
/// DHCP lease table stable per profile.
///
/// File layout:
///   ```
///   { "<uuid>": "02:ab:cd:ef:01:02", ... }
///   ```
///
/// One file per host, NSLock-guarded for concurrent access from
/// multiple AC sessions in the same app run. Profile deletion drops
/// the entry via `release(profileID:)`.
public final class MACBindings: @unchecked Sendable {
    public static let shared = MACBindings()

    private let fileURL: URL
    private let lock = NSLock()
    private var bindings: [String: String] = [:]
    private var loaded = false

    private init() {
        let dir = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BromureAC", isDirectory: true)
        self.fileURL = dir.appendingPathComponent("profile-macs.json")
    }

    /// Look up the MAC for `profileID`, minting a fresh one (and
    /// persisting it) on first call. Locally-administered unicast
    /// (`02:` prefix) so it never collides with a real OUI.
    public func macAddress(for profileID: UUID) -> String {
        lock.lock()
        defer { lock.unlock() }
        loadLocked()
        let key = profileID.uuidString
        if let existing = bindings[key] { return existing }
        let mac = Self.generate()
        bindings[key] = mac
        saveLocked()
        return mac
    }

    /// Drop the mapping for a profile that's being deleted. No-op if
    /// no entry exists.
    public func release(profileID: UUID) {
        lock.lock()
        defer { lock.unlock() }
        loadLocked()
        if bindings.removeValue(forKey: profileID.uuidString) != nil {
            saveLocked()
        }
    }

    private func loadLocked() {
        if loaded { return }
        loaded = true
        guard let data = try? Data(contentsOf: fileURL),
              let dict = try? JSONDecoder().decode([String: String].self, from: data)
        else { return }
        bindings = dict
    }

    private func saveLocked() {
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(bindings) else { return }
        try? data.write(to: fileURL, options: .atomic)
        // Local-only — exclude from iCloud / Time Machine.
        var url = fileURL
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    private static func generate() -> String {
        let b1 = UInt8.random(in: 0...255)
        let b2 = UInt8.random(in: 0...255)
        let b3 = UInt8.random(in: 0...255)
        let b4 = UInt8.random(in: 0...255)
        let b5 = UInt8.random(in: 0...255)
        return String(format: "02:%02x:%02x:%02x:%02x:%02x", b1, b2, b3, b4, b5)
    }
}


/// The checkpoint code's log line: the app's log on the Mac. The iOS app
/// builds this file without it (and has no checkpoints to log).
func checkpointLog(_ line: @autoclosure () -> String) {
    #if os(macOS)
    AppLog.stamp(line())
    #endif
}

/// Deletes old checkpoints one at a time, at background priority, in small steps.
///
/// No longer used for checkpoints the ladder drops: those are unlinked whole
/// (`ProfileStore.pruneCheckpoints`), as deleting a clone of a large home
/// stalled APFS shrunk or not. Its `enabled` (BROMURE_NO_REAPER) still says
/// whether any are deleted or taken automatically.
///
/// Cloning an image is instant, but deleting a clone isn't: APFS has to walk its
/// extents, which took 7-18 s for a 6 GB allocation on an idle Mac. A panic on a
/// Mac running 8 VMs caught this happening with the APFS transaction flusher, the
/// VMs' disk threads and logd all stuck on one lock until the watchdog rebooted the
/// machine. Nothing showed the delete held that lock, but it's work we can pace.
///
/// A retired image is renamed first, so it's out of the list at once and a crash
/// can't leave a shortened file passing for a checkpoint. It then shrinks by
/// `step` at a time, a short transaction each (the longest call fell from about
/// 7 s to about 110 ms). Truncating a clone leaves the image it shares blocks with
/// alone, as APFS copies on write.
public final class CheckpointReaper: @unchecked Sendable {
    public static let shared = CheckpointReaper()
    static let retiredExtension = "deleting"

    private let queue = DispatchQueue(label: "io.bromure.checkpoint-reaper", qos: .background)
    private let lock = NSLock()
    private var queued = Set<String>()
    private let step: off_t
    private let stepPause: useconds_t
    private let filePause: useconds_t
    /// False under BROMURE_NO_REAPER=1: nothing is deleted, and the automatic
    /// checkpoints a session start takes aren't taken (`ProfileStore.prune`,
    /// `ACAppDelegate`), so no APFS clone is made or deleted that a
    /// user didn't ask for. Checkpoints already retired stay on disk as
    /// `.deleting` until a run without it.
    public let enabled: Bool

    static func enabled(in env: [String: String]) -> Bool { env["BROMURE_NO_REAPER"] != "1" }

    /// Paced so a backlog (every checkpoint a long-running server should have
    /// let go of) drains in the background: at 50 ms a step it held two thirds
    /// of a core while it lasted.
    init(step: off_t = 512 * 1024 * 1024, stepPause: useconds_t = 250_000, filePause: useconds_t = 2_000_000,
         enabled: Bool = CheckpointReaper.enabled(in: ProcessInfo.processInfo.environment)) {
        self.enabled = enabled
        self.step = step
        self.stepPause = stepPause
        self.filePause = filePause
    }

    /// Take a checkpoint out of the list now, and delete it when its turn comes.
    public func retire(_ url: URL) {
        let retired = url.appendingPathExtension(Self.retiredExtension)
        guard rename(url.path, retired.path) == 0 else { return }
        enqueue(retired)
    }

    /// Queue whatever is already retired in `dir`.
    public func sweep(_ dir: URL) {
        let names = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        for url in names where url.pathExtension == Self.retiredExtension { enqueue(url) }
    }

    /// Wait for everything queued so far.
    func drain() { queue.sync {} }

    private func enqueue(_ url: URL) {
        lock.lock()
        let isNew = queued.insert(url.path).inserted
        lock.unlock()
        guard isNew else { return }
        queue.async { [self] in
            remove(url)
            lock.lock()
            queued.remove(url.path)
            lock.unlock()
            usleep(filePause)
        }
    }

    private func remove(_ url: URL) {
        // O_NOFOLLOW and a single link: shrinking must only ever touch this one
        // file. Anything else just gets unlinked.
        let fd = open(url.path, O_WRONLY | O_NOFOLLOW)
        if fd >= 0 {
            var st = stat()
            if fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1 {
                var size = st.st_size
                while size > 0 {
                    size = max(0, size - step)
                    guard ftruncate(fd, size) == 0 else { break }
                    usleep(stepPause)
                }
            }
            close(fd)
        }
        try? FileManager.default.removeItem(at: url)
    }
}

/// Reads / writes profiles under ~/Library/Application Support/BromureAC/profiles/<id>/.
/// Each profile dir holds:
///   profile.json   — the Profile struct
///   disk.img       — CoW clone of base.img, written by the VM
///   ssh/id_ed25519, ssh/id_ed25519.pub  — the profile's SSH keypair (if any)
public final class ProfileStore {
    /// Where its workspaces are (a server judges only its own store: shareGuard).
    let rootDir: URL
    private let fm = FileManager.default
    private let reaper: CheckpointReaper

    /// Where `ProfileStore()` keeps profiles when no root is given: unset,
    /// Application Support (below), or in a test run a folder of the
    /// process's own (a test never writes the user's profiles); the Linux
    /// daemon sets its state dir.
    nonisolated(unsafe) public static var defaultRootDir: URL?

    public init(rootDir: URL? = nil, reaper: CheckpointReaper = .shared) {
        self.reaper = reaper
        if let rootDir {
            self.rootDir = rootDir
        } else if let root = Self.defaultRootDir {
            self.rootDir = root
        } else if isTestRun() {
            self.rootDir = testRunDirectory("profiles")
        } else {
            let appSupport = FileManager.default.urls(
                for: .applicationSupportDirectory, in: .userDomainMask
            ).first!
            self.rootDir = appSupport
                .appendingPathComponent("BromureAC", isDirectory: true)
                .appendingPathComponent("profiles", isDirectory: true)
        }
    }

    public var profilesDirectory: URL { rootDir }

    /// Unix-domain control socket for the CLI ↔ agent control plane. Sits at
    /// ~/Library/Application Support/BromureAC/control.sock (next to the
    /// profiles dir), owner-only (chmod 0600) — reaching it proves local
    /// ownership, which is the access gate for `exec` / `vm` operations.
    public var controlSocketURL: URL {
        rootDir.deletingLastPathComponent()
            .appendingPathComponent("control.sock")
    }

    /// The control socket's real path when it can't be reached at
    /// `controlSocketURL` (the Windows server: Linux symlinks it there, and
    /// Windows can't without privileges). nil everywhere else.
    nonisolated(unsafe) public static var controlSocketPathOverride: String?

    /// Where the templated "default profile" (Bromure → Preferences…)
    /// is persisted. Sits next to the profiles dir, not inside it, so
    /// `loadAll()` doesn't surface it as a real profile in the picker.
    public var templateURL: URL {
        rootDir.deletingLastPathComponent()
            .appendingPathComponent("profile-template.json")
    }
    /// Encrypted secrets blob for the template (default OAuth tokens
    /// + any other secrets the user pre-set in Preferences). Same
    /// AES-GCM layout as a regular profile's `secrets.enc`.
    public var templateSecretsURL: URL {
        rootDir.deletingLastPathComponent()
            .appendingPathComponent("profile-template.enc")
    }

    /// Stable identity of the template Profile. Picked deliberately
    /// out of the random-UUID space so any code path that filters
    /// `profile.id == .templateID` can route to template-specific
    /// behaviour without ambiguity.
    public static let templateID = UUID(uuidString: "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB")!

    /// Beside the profile's own keys in the template's file.
    private struct TemplateMarks: Codable {
        /// `memoryGB` is what the user saw and saved, not an old default.
        var memoryChosen: Bool?
    }

    /// Load the user's preferences template, or a factory default if
    /// none has been saved yet. Always returns a valid Profile —
    /// downstream code can treat the template like any other profile.
    public func loadTemplate() -> Profile {
        var template: Profile
        if let data = try? Data(contentsOf: templateURL),
           let decoded = try? JSONDecoder.iso8601().decode(Profile.self, from: data) {
            template = decoded
            // Saved before the default was 2 GB, with the size it gave this
            // host: not a choice. Any other size was one.
            if (try? JSONDecoder().decode(TemplateMarks.self, from: data))?.memoryChosen != true,
               template.memoryGB == Profile.formerDefaultMemoryGB() {
                template.memoryGB = Profile.defaultMemoryGB
            }
        } else {
            template = Profile(
                id: Self.templateID,
                name: "Defaults",
                tool: .claude,
                authMode: .subscription,
                guardrails: GuardrailsPolicy.defaultForNewProfile())
        }
        // Force the canonical id/name so the user can't accidentally
        // shadow a real profile by saving over the template.
        template.id = Self.templateID
        template.name = "Defaults"
        // The template never has a home of its own, and profiles derived
        // from it must get the modern ext4 home — a template persisted
        // before the upgrade would otherwise decode as .virtiofs and
        // stamp every NEW workspace legacy.
        template.homeModel = .ext4
        // Merge the encrypted secrets blob (default OAuth tokens etc).
        let blobURL = templateSecretsURL
        if let cipher = try? Data(contentsOf: blobURL),
           let plain = try? SecretsVault.decrypt(cipher),
           let secrets = try? JSONDecoder().decode(ProfileSecrets.self, from: plain) {
            secrets.apply(to: &template)
        }
        return template
    }

    /// Persist the user's preferences template. Splits secrets the
    /// same way regular profiles do.
    public func saveTemplate(_ template: Profile) throws {
        if let guardShares = Self.shareGuard { try guardShares(self, template, loadTemplate().folderPaths) }
        var stripped = template
        stripped.id = Self.templateID
        stripped.name = "Defaults"
        let secrets = ProfileSecrets.extract(stripping: &stripped)
        // The template's finish choice is the app-wide default the board
        // reads without decrypting the template (see TaskFinish.appDefault).
        TaskFinish.appDefault = stripped.taskFinish ?? .merge
        TaskChecking.appDefault = stripped.taskCheck ?? false
        TaskModels.appDefault = TaskModels(stripped.taskModels)
        var data = try JSONEncoder.iso8601().encode(stripped)
        if var doc = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
            doc["memoryChosen"] = true
            data = try JSONSerialization.data(withJSONObject: doc)
        }
        try fm.createDirectory(at: templateURL.deletingLastPathComponent(),
                               withIntermediateDirectories: true)
        try data.write(to: templateURL, options: .atomic)
        let blobURL = templateSecretsURL
        if secrets.isEmpty {
            try? fm.removeItem(at: blobURL)
        } else {
            let plain = try JSONEncoder().encode(secrets)
            let cipher = try SecretsVault.encrypt(plain)
            try cipher.write(to: blobURL, options: .atomic)
            try fm.setAttributes(
                [.posixPermissions: NSNumber(value: 0o600)],
                ofItemAtPath: blobURL.path)
        }
    }

    /// Fork a fresh, save-ready Profile from the user's template.
    /// Generates a new UUID + createdAt; everything else (settings,
    /// default OAuth tokens, kubeconfigs, etc.) is copied through
    /// from the template — including the template's primary agent and
    /// its auth mode, so a new profile honors the user's Preferences
    /// default (e.g. Claude in subscription mode). `tool`/`authMode`
    /// are optional overrides; leave them nil to keep the template's.
    public func newProfileFromTemplate(name: String,
                                        tool: Profile.Tool? = nil,
                                        authMode: Profile.AuthMode? = nil) -> Profile {
        var p = loadTemplate()
        p.id = UUID()
        p.name = name
        if let tool { p.tool = tool }
        if let authMode {
            p.authMode = authMode
        } else if p.tool == .omp, p.authMode == .subscription {
            // omp has no OAuth subscription — default it to API-key mode.
            // (Hermes's subscription is its Nous Portal sign-in: kept.)
            p.authMode = .token
        }
        p.createdAt = Date()
        p.lastUsedAt = nil
        p.baseImageVersionAtClone = nil
        p.forgetBaseImageAnswers()
        // A new workspace's agents reach every workspace (and the remote
        // hosts this Mac mirrors) until the user narrows it in General ›
        // Reach — whatever the template holds.
        p.agentReach = nil
        // The template's finish choice is the APP default, not a
        // per-workspace override: a new workspace follows it live.
        p.taskFinish = nil
        p.taskCheck = nil
        p.taskModels = nil
        return p
    }

    public func profileDirectory(for profile: Profile) -> URL {
        rootDir.appendingPathComponent(profile.id.uuidString, isDirectory: true)
    }

    /// Whether workspace `id` still has its directory: false only once it
    /// was deleted (a load that failed, or skipped a corrupt profile.json,
    /// leaves it there).
    public func hasDirectory(_ id: UUID) -> Bool {
        var dir: ObjCBool = false
        return fm.fileExists(atPath: rootDir.appendingPathComponent(id.uuidString, isDirectory: true).path,
                             isDirectory: &dir) && dir.boolValue
    }

    /// `vm run --rm`: a marker in the workspace's own directory, so the
    /// mark outlives the process -- a quit, a signal or a crash while the
    /// VM is stopped (a reboot's relaunch waiting on a prompt, a boot that
    /// gave up) can't turn it into a kept workspace (Finding CWE-459, "vm
    /// run --rm reboot keeps the workspace only in memory, so quit during
    /// relaunch retains the disk"). It goes with the directory.
    /// It holds the pid of the process that owns the workspace (made it, or
    /// boots it): two processes share this store (the login agent and the
    /// GUI), and only the owner -- or anyone once the owner is gone -- may
    /// sweep it.
    static let ephemeralMarker = "ephemeral"

    private func ephemeralMarkerURL(_ profile: Profile) -> URL {
        profileDirectory(for: profile).appendingPathComponent(Self.ephemeralMarker)
    }

    /// Mark (or re-claim) `profile` as `vm run --rm`, owned by `owner`.
    public func markEphemeral(_ profile: Profile, owner: pid_t = getpid()) {
        try? Data(String(owner).utf8).write(to: ephemeralMarkerURL(profile), options: .atomic)
    }

    public func isEphemeral(_ profile: Profile) -> Bool {
        fm.fileExists(atPath: ephemeralMarkerURL(profile).path)
    }

    /// The marker's owning pid; nil with no marker, 0 when unreadable.
    public func ephemeralOwner(_ profile: Profile) -> pid_t? {
        guard isEphemeral(profile) else { return nil }
        let text = (try? String(contentsOf: ephemeralMarkerURL(profile), encoding: .utf8)) ?? ""
        return pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    }

    /// Whether this process may delete a stopped `--rm` workspace: it owns
    /// it (`mine`), or (`!mine`, a launch) its owner is no longer running.
    /// A pid that's alive again under another program errs on keeping it.
    public func ephemeralSweepable(_ profile: Profile, mine: Bool, isAlive: (pid_t) -> Bool = ProfileStore.processAlive) -> Bool {
        guard let owner = ephemeralOwner(profile) else { return false }
        if mine { return owner == getpid() }
        return owner != getpid() && (owner <= 0 || !isAlive(owner))
    }

    /// Whether this process may claim or delete `profile`'s `--rm` mark:
    /// there is one, and it is this process's or its owner is gone. Never a
    /// live other process's (it may be running that workspace right now).
    public func mayTakeEphemeral(_ profile: Profile, isAlive: (pid_t) -> Bool = ProfileStore.processAlive) -> Bool {
        guard let owner = ephemeralOwner(profile) else { return false }
        return owner == getpid() || owner <= 0 || !isAlive(owner)
    }

    /// `vm run --rm`, or a boot of a marked workspace: mark it this
    /// process's -- unless a live other process owns it.
    @discardableResult
    public func claimEphemeral(_ profile: Profile, isAlive: (pid_t) -> Bool = ProfileStore.processAlive) -> Bool {
        if isEphemeral(profile), !mayTakeEphemeral(profile, isAlive: isAlive) { return false }
        markEphemeral(profile)
        return true
    }

    public static func processAlive(_ pid: pid_t) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }

    public func diskURL(for profile: Profile) -> URL {
        // `isDirectory:`: without it, building the path stats the file, and the
        // main thread asks for this path constantly.
        profileDirectory(for: profile).appendingPathComponent("disk.img", isDirectory: false)
    }

    /// The host-side dir mounted as /home/ubuntu in the guest (legacy
    /// `.virtiofs` home model). Persistent across `Reset disk` — anything
    /// the user installs into their home (npm-global, cargo, .ssh,
    /// .bash_history, etc.) survives.
    public func homeDirectory(for profile: Profile) -> URL {
        profileDirectory(for: profile).appendingPathComponent("home", isDirectory: true)
    }

    /// Sparse raw ext4 image backing /home/ubuntu for `.ext4`-model
    /// profiles. Created as an all-holes file (apparent size fixed,
    /// allocated size ~0); the guest agent formats it on first boot and
    /// fstrim/discard punches freed blocks back out of the host file.
    public func homeImageURL(for profile: Profile) -> URL {
        profileDirectory(for: profile).appendingPathComponent("home.img", isDirectory: false)
    }

    /// Tiny host dir attached as the `bromure-home` virtiofs tag for
    /// `.ext4`-model profiles. Existing base images' fstab mounts that tag
    /// at /home/ubuntu, and tty1's autologin shell sources its
    /// `.bash_profile` — which is how the guest agent gets bootstrapped on
    /// a freshly-cloned system disk (nothing else Bromure controls runs
    /// that early). The agent then mounts the ext4 home image OVER
    /// /home/ubuntu, shadowing this dir for the rest of the boot.
    public func bootstrapHomeDirectory(for profile: Profile) -> URL {
        profileDirectory(for: profile).appendingPathComponent("boot-home", isDirectory: true)
    }

    /// Where the pre-migration virtiofs home is parked after a successful
    /// move into home.img. Kept so a migration the user regrets (or a bug)
    /// loses nothing; surfaced in the storage UI for deletion.
    public func homeBackupDirectory(for profile: Profile) -> URL {
        profileDirectory(for: profile).appendingPathComponent("home.pre-ext4", isDirectory: true)
    }

    /// Write the bootstrap home for an `.ext4` profile: just the managed
    /// `.bash_profile` (hostname + agentd bootstrap). No `.bashrc` — the
    /// real dotfiles live in the ext4 image, seeded by the guest agent.
    public func prepareBootstrapHomeDirectory(for profile: Profile) throws {
        let dir = bootstrapHomeDirectory(for: profile)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: NSNumber(value: 0o755)])
        try Self.bashProfileContent.write(
            to: dir.appendingPathComponent(".bash_profile"),
            atomically: true, encoding: .utf8)
    }

    /// Legacy SSH dir (pre-home-mount profiles). Kept so we can migrate.
    public func sshDirectory(for profile: Profile) -> URL {
        profileDirectory(for: profile).appendingPathComponent("ssh", isDirectory: true)
    }

    public func loadAll() -> [Profile] {
        guard let entries = try? fm.contentsOfDirectory(at: rootDir, includingPropertiesForKeys: nil) else {
            return []
        }
        var profiles: [Profile] = []
        for entry in entries where entry.hasDirectoryPath {
            let json = entry.appendingPathComponent("profile.json")
            let blobURL = entry.appendingPathComponent("secrets.enc")
            guard fm.fileExists(atPath: json.path),
                  let data = try? Data(contentsOf: json),
                  var profile = try? JSONDecoder.iso8601().decode(Profile.self, from: data) else {
                continue
            }

            // Migration: pre-encryption profile.json carried tokens
            // in plaintext. If the encrypted blob doesn't exist and
            // the in-memory profile has secrets, re-save once now.
            // That writes secrets.enc + a scrubbed profile.json,
            // leaving disk in the new format with no plaintext.
            let needsMigration = !fm.fileExists(atPath: blobURL.path)
                && hasInlineSecrets(profile)
            if !needsMigration {
                mergeSecrets(into: &profile, dir: entry)
            }
            profiles.append(profile)

            if needsMigration {
                do {
                    try save(profile)
                    FileHandle.standardError.write(Data(
                        "[vault] migrated profile '\(profile.name)' to encrypted secrets store\n".utf8))
                } catch {
                    FileHandle.standardError.write(Data(
                        "[vault] migration failed for '\(profile.name)': \(error)\n".utf8))
                }
            }
        }
        return profiles.sorted { (a, b) in
            (a.lastUsedAt ?? a.createdAt) > (b.lastUsedAt ?? b.createdAt)
        }
    }

    private func hasInlineSecrets(_ profile: Profile) -> Bool {
        if let k = profile.apiKey, !k.isEmpty { return true }
        if profile.additionalTools.contains(where: { ($0.apiKey ?? "").isEmpty == false }) {
            return true
        }
        if profile.gitHTTPSCredentials.contains(where: { !$0.token.isEmpty }) {
            return true
        }
        if profile.manualTokens.contains(where: { !$0.realValue.isEmpty }) {
            return true
        }
        if profile.mintedCredentials.contains(where: { !$0.secret.isEmpty || !$0.sessionToken.isEmpty }) {
            return true
        }
        if !profile.awsCredentials.secretAccessKey.isEmpty
            || !profile.awsCredentials.sessionToken.isEmpty {
            return true
        }
        if profile.httpDatabases.contains(where: { !$0.secret.isEmpty }) {
            return true
        }
        return false
    }

    /// What a server lets a workspace share, asked before anything of a save
    /// is written: the store, the workspace and the folders it already
    /// shares (a new one: what it was made from, the preferences template
    /// or a duplicate's source). Throws to refuse. nil on a Mac; the Linux
    /// daemon sets it (ShareRules), for its own store.
    nonisolated(unsafe) public static var shareGuard: ((_ store: ProfileStore, _ profile: Profile, _ alreadyShared: [String]) throws -> Void)?

    /// The folders the stored `id` shares, read from its profile.json alone
    /// (no secrets); nil when there's no such workspace.
    func storedFolderPaths(id: UUID) -> [String]? {
        let url = rootDir.appendingPathComponent(id.uuidString, isDirectory: true).appendingPathComponent("profile.json")
        guard let data = try? Data(contentsOf: url),
              let doc = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        if let many = doc["folderPaths"] as? [String] { return many }
        if let one = doc["folderPath"] as? String { return [one] }
        return []
    }

    @discardableResult
    public func save(_ profile: Profile) throws -> Profile {
        try save(profile, alreadyShared: nil)
    }

    /// `save`, the folders `profile` may keep sharing given (a duplicate:
    /// its source's), else read from what's stored.
    @discardableResult
    func save(_ profile: Profile, alreadyShared: [String]?) throws -> Profile {
        if let guardShares = Self.shareGuard {
            try guardShares(self, profile, alreadyShared ?? storedFolderPaths(id: profile.id) ?? loadTemplate().folderPaths)
        }
        let dir = profileDirectory(for: profile)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let profile = carryingStoredMinted(profile, dir: dir)

        // Split secrets out. The Profile in memory keeps every field;
        // on disk we write profile.json (no secrets) + secrets.enc
        // (AES-GCM with the keychain master key).
        var stripped = profile
        let secrets = ProfileSecrets.extract(stripping: &stripped)

        let data = try JSONEncoder.iso8601().encode(stripped)
        try data.write(to: dir.appendingPathComponent("profile.json"), options: .atomic)

        try writeSecretsBlob(secrets, dir: dir)
        return profile
    }

    /// `profile` with the minted credentials already stored kept. Only the
    /// process whose VM minted one records it, while every other copy in
    /// memory -- the other Bromure process's, loaded at its startup, an
    /// editor's, a launch's -- still has the older list: a save from one of
    /// those dropped the record and its secret, and the access key the guest
    /// still holds was then signed with the workspace's own key (Finding
    /// CWE-284, "The other Bromure process's launch rewrites a workspace and
    /// drops minted keys"). A stored credential the copy doesn't have is
    /// kept; the copy's own version of one wins; long-expired ones go.
    func carryingStoredMinted(_ profile: Profile, dir: URL) -> Profile {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("profile.json")),
              var stored = try? JSONDecoder.iso8601().decode(Profile.self, from: data),
              stored.id == profile.id else { return profile }
        let have = Set(profile.mintedCredentials.map(\.id))
        guard stored.mintedCredentials.contains(where: { !have.contains($0.id) }) else { return profile }
        mergeSecrets(into: &stored, dir: dir)
        var out = profile
        out.mintedCredentials = MintedCredential.pruned(
            profile.mintedCredentials + stored.mintedCredentials.filter { !have.contains($0.id) })
        return out
    }

    /// Drop the encrypted blob (and best-effort delete any plaintext
    /// remnants if migration left them) when a profile is removed.
    /// Called from `delete(_:)` via the existing removeItem on the
    /// directory, so this is mostly a belt-and-braces helper.
    private func writeSecretsBlob(_ secrets: ProfileSecrets, dir: URL) throws {
        let blobURL = dir.appendingPathComponent("secrets.enc")
        if secrets.isEmpty {
            // No secrets at all — nothing to store. Drop any prior
            // blob so the file system reflects current truth.
            try? fm.removeItem(at: blobURL)
            return
        }
        let plain = try JSONEncoder().encode(secrets)
        let cipher = try SecretsVault.encrypt(plain)
        try cipher.write(to: blobURL, options: .atomic)
        try fm.setAttributes(
            [.posixPermissions: NSNumber(value: 0o600)],
            ofItemAtPath: blobURL.path)
    }

    private func mergeSecrets(into profile: inout Profile, dir: URL) {
        let blobURL = dir.appendingPathComponent("secrets.enc")
        guard fm.fileExists(atPath: blobURL.path),
              let cipher = try? Data(contentsOf: blobURL),
              let plain  = try? SecretsVault.decrypt(cipher),
              let secrets = try? JSONDecoder().decode(ProfileSecrets.self, from: plain)
        else { return }
        secrets.apply(to: &profile)
    }

    /// The stored copy of a workspace (profile.json only — no secrets), or
    /// nil when it isn't saved yet.
    public func storedProfile(id: UUID) -> Profile? {
        let json = rootDir.appendingPathComponent(id.uuidString, isDirectory: true)
            .appendingPathComponent("profile.json")
        guard let data = try? Data(contentsOf: json) else { return nil }
        return try? JSONDecoder.iso8601().decode(Profile.self, from: data)
    }

    /// Save an editor's working copy without clobbering what the app kept
    /// up to date while the editor was open (`lastUsedAt` moves every
    /// launch; an older copy wrote it backwards).
    public func saveEdited(_ profile: inout Profile) throws {
        if let stored = storedProfile(id: profile.id) { profile.adoptRuntimeFields(from: stored) }
        holdHomeSizeToImage(&profile)
        try save(profile)
    }

    /// A home size below the workspace's existing image is raised to the
    /// image's size. The disk layer only grows an image, so a smaller
    /// setting never took effect and only came back as the size of the next
    /// home after an erase -- and an editor that opened before the image
    /// existed offered one (Finding CWE-670, "Home size stays shrinkable
    /// after the image exists").
    func holdHomeSizeToImage(_ profile: inout Profile) {
        guard profile.homeModel == .ext4, let gb = profile.homeImageGB,
              let n = (try? fm.attributesOfItem(atPath: homeImageURL(for: profile).path))?[.size] as? NSNumber
        else { return }
        let imageGB = Int(n.int64Value >> 30)
        if gb < imageGB { profile.homeImageGB = imageGB }
    }

    /// A workspace whose directory is gone: the other process sharing this
    /// store (login agent, GUI) deleted it -- a stopped `vm run --rm`
    /// workspace its sweep took. An update from a stale copy must not write
    /// it back, secrets and all, as a kept workspace (Finding CWE-459, "The
    /// other Bromure process recreates a deleted vm run --rm workspace,
    /// including its secrets").
    public struct ProfileGone: LocalizedError {
        public let name: String
        public var errorDescription: String? {
            String(format: NSLocalizedString(
                "“%@” no longer exists: another Bromure process deleted it.",
                comment: "workspace deleted by the other process (login agent or app)"), name)
        }
    }

    /// Whether `profile` is still saved here (what `loadAll` lists).
    public func exists(_ profile: Profile) -> Bool {
        fm.fileExists(atPath: profileDirectory(for: profile).appendingPathComponent("profile.json").path)
    }

    /// Save a change to a workspace that is already saved -- from a copy
    /// held in memory, which may outlive the directory. Never recreates it.
    /// Returns what was written: `profile` with the stored minted
    /// credentials it lacked (see `carryingStoredMinted`).
    @discardableResult
    public func update(_ profile: Profile) throws -> Profile {
        guard exists(profile) else { throw ProfileGone(name: profile.name) }
        return try save(profile)
    }

    /// Keep an MCP server's refreshed OAuth state (`MCPOAuthBroker.refresh`)
    /// in the saved workspace. A server that rotates refresh tokens (OAuth
    /// 2.1 for public clients) spends the old one on each refresh: a launch
    /// that refreshed only its in-memory copy left the spent token stored,
    /// and the next launch's refresh failed (invalid_grant) -- the agent got
    /// an expired bearer until the user authorized again.
    ///
    /// Read-modify-write of the stored copy (profile.json + secrets.enc, as
    /// whoever saved last wrote them), touching only that server's
    /// `oauthState`, so edits saved since the caller's copy was loaded stay.
    /// Written only while the stored state is still the one refreshed from
    /// (same client and refresh token): a re-authorization saved meanwhile
    /// wins. Returns whether it wrote.
    @discardableResult
    public func persistRefreshedMCPOAuth(_ refreshed: MCPOAuthState, from old: MCPOAuthState,
                                         serverID: UUID, profileID: UUID) throws -> Bool {
        guard var stored = storedProfile(id: profileID) else { return false }
        mergeSecrets(into: &stored, dir: profileDirectory(for: stored))
        guard Self.mergeRefreshedMCPOAuth(refreshed, from: old, serverID: serverID, into: &stored)
        else { return false }
        try update(stored)
        return true
    }

    /// `profile`'s server `serverID` takes `refreshed` while its OAuth state
    /// is still `old` (same client, same refresh token). Returns whether it
    /// changed anything.
    static func mergeRefreshedMCPOAuth(_ refreshed: MCPOAuthState, from old: MCPOAuthState,
                                       serverID: UUID, into profile: inout Profile) -> Bool {
        guard let i = profile.mcpServers.firstIndex(where: { $0.id == serverID }),
              let current = profile.mcpServers[i].oauthState,
              current.clientID == old.clientID,
              current.tokenEndpoint == old.tokenEndpoint,
              current.refreshToken == old.refreshToken,
              current != refreshed else { return false }
        profile.mcpServers[i].oauthState = refreshed
        return true
    }

    /// Stamp a launch on a saved workspace; never recreates a deleted one.
    /// Returns what was written, minted credentials as stored.
    @discardableResult
    public func touch(_ profile: Profile) throws -> Profile {
        var p = profile
        p.lastUsedAt = Date()
        return try update(p)
    }

    public func delete(_ profile: Profile) throws {
        try fm.removeItem(at: profileDirectory(for: profile))
        MACBindings.shared.release(profileID: profile.id)
    }

    /// Deep-copy a profile under a new identity. Everything that
    /// matters carries over: profile fields (incl. credentials, since
    /// they're already in `source` after `loadAll` merged the secrets
    /// blob), the per-profile system disk, the persistent home (the
    /// virtiofs dir and/or the ext4 home.img), and the host-only
    /// `agent/` + `ssh/` dirs.
    ///
    /// Skipped on purpose:
    ///   - `vm.state` / `tabs.json` — a RAM snapshot saved against the
    ///     source profile's MAC + UUID would diverge on the duplicate
    ///     instantly. Cold boot.
    ///   - MAC binding — `MACBindings` mints a fresh MAC on first
    ///     launch keyed by the new UUID, so vmnet's lease table stays
    ///     stable per-profile.
    ///
    /// Disk.img, home/, agent/ are copied via `clonefile(2)` — APFS
    /// CoW makes the duplicate instant and zero additional disk space
    /// until the two diverge, even when the home directory is large.
    public func duplicate(_ source: Profile, named newName: String) throws -> Profile {
        var fresh = source
        fresh.id = UUID()
        // Its own kubeconfig entry ids: per-entry state on the host (the
        // exec poller, consent grants) must not be shared by two running
        // copies.
        for i in fresh.kubeconfigs.indices { fresh.kubeconfigs[i].id = UUID() }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        fresh.name = trimmed.isEmpty ? source.name + " copy" : trimmed
        fresh.lastUsedAt = nil
        // createdAt stamps the duplicate — sorting in the picker uses
        // (lastUsedAt ?? createdAt), so leaving the source's createdAt
        // would file the copy under wherever the original sits in the
        // list, which is confusing.
        fresh.createdAt = Date()
        // Its cloned disk is the source's: the source's pending Update
        // (the chooser after a base-image install) would reset it at the
        // copy's first boot, though nobody chose that for the copy
        // (Finding "Duplicating a workspace copies its pending disk reset").
        fresh.forgetBaseImageAnswers()

        // The clones cost nothing at first but grow as either copy is
        // written, like any new VM's disks: keep the same 1 GB floor.
        // Before anything is written, so a refusal leaves no half-made
        // profile behind. (macOS only: the iOS fat client compiles this file
        // without SandboxEngine, and holds no VM disks.)
        #if canImport(SandboxEngine)
        try EphemeralDisk.checkDiskSpace(at: rootDir.path)
        #endif

        // First, write the new profile.json + encrypted secrets blob to
        // the new dir. Doing this before the data clones means a clone
        // failure mid-way leaves us with a directory that at least has
        // a valid metadata layer (the user can still see + delete it).
        try save(fresh, alreadyShared: source.folderPaths)

        let srcDir = profileDirectory(for: source)
        let dstDir = profileDirectory(for: fresh)

        // Per-profile disk image (system layer). May not exist yet if
        // the source was created but never launched.
        let srcDisk = srcDir.appendingPathComponent("disk.img")
        if fm.fileExists(atPath: srcDisk.path) {
            let dstDisk = dstDir.appendingPathComponent("disk.img")
            try? fm.removeItem(at: dstDisk)
            try Self.cloneItem(at: srcDisk, to: dstDisk)
        }

        // Persistent home dir (virtiofs model). clonefile() recurses, so
        // one call duplicates the whole tree as APFS CoW.
        let srcHome = srcDir.appendingPathComponent("home", isDirectory: true)
        if fm.fileExists(atPath: srcHome.path) {
            let dstHome = dstDir.appendingPathComponent("home", isDirectory: true)
            try? fm.removeItem(at: dstHome)
            try Self.cloneItem(at: srcHome, to: dstHome)
        }

        // Home image (ext4 model). clonefile shares the extent map, so
        // the duplicate is instant, costs no additional space until the
        // two diverge, and stays sparse — existing holes (and future
        // fstrim punches on either copy) never materialize on the other.
        // NOT cloned: boot-home/ (regenerated every launch) and
        // home.pre-ext4/ (the source's own pre-migration backup).
        let srcHomeImg = srcDir.appendingPathComponent("home.img")
        if fm.fileExists(atPath: srcHomeImg.path) {
            let dstHomeImg = dstDir.appendingPathComponent("home.img")
            try? fm.removeItem(at: dstHomeImg)
            try Self.cloneItem(at: srcHomeImg, to: dstHomeImg)
        }

        // Host-only ssh material — auto-generated keypair seed under
        // agent/, plus any imported keys under agent/imported/, plus
        // the legacy ssh/ dir (still present for migration).
        for sub in ["agent", "ssh"] {
            let srcSub = srcDir.appendingPathComponent(sub, isDirectory: true)
            guard fm.fileExists(atPath: srcSub.path) else { continue }
            let dstSub = dstDir.appendingPathComponent(sub, isDirectory: true)
            try? fm.removeItem(at: dstSub)
            try Self.cloneItem(at: srcSub, to: dstSub)
        }

        return fresh
    }

    /// Try `clonefile(2)` first (APFS CoW, instant, zero space) and
    /// fall back to a recursive plain copy if the kernel rejects it.
    /// `clonefile()` is fussy about cross-volume paths, missing
    /// destination parents, and a handful of edge cases — the
    /// fallback keeps duplicate working even when the fast path
    /// can't.
    private static func cloneItem(at src: URL, to dst: URL) throws {
        let fm = FileManager.default
        // Belt-and-braces: ensure the destination's parent exists.
        // `save(fresh)` creates the top-level profile dir, but if a
        // future caller hands in a deeper destination this catches it
        // before clonefile's terse ENOENT.
        let parent = dst.deletingLastPathComponent()
        if !fm.fileExists(atPath: parent.path) {
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        }

        let srcPath = src.path(percentEncoded: false)
        let dstPath = dst.path(percentEncoded: false)

        let result = cloneFile(srcPath, dstPath)
        if result == 0 { return }

        let cloneErrno = errno
        let cloneErr = String(cString: strerror(cloneErrno))
        FileHandle.standardError.write(Data(
            "[duplicate] clonefile \(srcPath) → \(dstPath) failed (\(cloneErr)) — falling back to plain copy\n".utf8))

        // Plain recursive copy. Slower (no CoW) but works across
        // volumes and on whatever edge case got us here. Wipe any
        // partial result clonefile may have left.
        try? fm.removeItem(at: dst)
        do {
            try fm.copyItem(at: src, to: dst)
        } catch {
            throw NSError(domain: "BromureAC.duplicate", code: Int(cloneErrno),
                          userInfo: [NSLocalizedDescriptionKey:
                            "duplicate \(srcPath) → \(dstPath): clonefile (\(cloneErr)) and copy (\(error.localizedDescription)) both failed"])
        }
    }

    /// Wipe the per-profile disk so the next launch re-clones from base.
    /// The home dir (mounted as /home/ubuntu) is intentionally untouched
    /// so settings, history, and installed tools survive a reset.
    ///
    /// Also drops any saved VM state — a RAM snapshot paired with a
    /// fresh disk would diverge instantly (the kernel's view of the
    /// block device wouldn't match what's on disk).
    public func resetDisk(for profile: Profile) throws {
        let disk = diskURL(for: profile)
        if fm.fileExists(atPath: disk.path) {
            try fm.removeItem(at: disk)
        }
        let dir = profileDirectory(for: profile)
        try? fm.removeItem(at: dir.appendingPathComponent("vm.state"))
        try? fm.removeItem(at: dir.appendingPathComponent("tabs.json"))
    }

    // MARK: - Disk checkpoints (rollback points)

    /// A point-in-time clone of a profile's disk, taken after a successful boot
    /// (so it's proven bootable). Lets the user roll back a session that corrupted
    /// the disk to a recent good state instead of a full reset to base.
    public struct DiskCheckpoint: Identifiable, Sendable {
        public let id: String        // unix timestamp (seconds) — the filename stem
        public let createdAt: Date
        public let url: URL
        public let allocatedBytes: Int64
    }

    public func checkpointsDirectory(for profile: Profile) -> URL {
        profileDirectory(for: profile).appendingPathComponent("checkpoints")
    }

    /// Home (ext4 home.img) rollback points, kept apart from the disk's so
    /// either can be reverted without touching the other.
    public func homeCheckpointsDirectory(for profile: Profile) -> URL {
        checkpointsDirectory(for: profile).appendingPathComponent("home")
    }

    /// The tiered "go back in time" ladder: which of `dates` to KEEP.
    /// The newest `boots` stay unconditionally (the last few sessions), then
    /// the newest checkpoint of each of today and the `days` calendar days
    /// before it, then the newest of each of this and the `weeks` calendar
    /// weeks before it; everything older is pruned. The cut-offs are midnight
    /// and the week's start: a day's checkpoint isn't dropped because it was
    /// taken earlier in that day than it is now.
    ///
    /// By default: the last session, and the newest of each calendar day back
    /// to the day before yesterday, so at most 3 an image (automatic ones are one a day). It kept
    /// up to 14: a 128 GB home, grown over time, with that many clones sharing
    /// its blocks stalled APFS whenever one was deleted, until the Mac's
    /// watchdog rebooted it. Each clone makes every delete of the others cost more.
    public static func checkpointRetention(_ dates: [Date], now: Date,
                                           boots: Int = 1, days: Int = 2,
                                           weeks: Int = 0,
                                           calendar: Calendar = .current) -> Set<Date> {
        let sorted = dates.sorted(by: >)
        var keep = Set(sorted.prefix(max(0, boots)))
        if let dayCut = calendar.date(byAdding: .day, value: -days, to: calendar.startOfDay(for: now)) {
            var seen = Set<DateComponents>()
            for d in sorted where d >= dayCut {
                let day = calendar.dateComponents([.year, .month, .day], from: d)
                if seen.insert(day).inserted { keep.insert(d) }
            }
        }
        // Whole weeks, as the days are whole days: from the start of the week
        // `weeks` back, not this moment's weekday and time `weeks` back.
        if weeks > 0, let thisWeek = calendar.dateInterval(of: .weekOfYear, for: now)?.start,
           let weekCut = calendar.date(byAdding: .weekOfYear, value: -weeks, to: thisWeek) {
            var seen = Set<DateComponents>()
            for d in sorted where d >= weekCut {
                let week = calendar.dateComponents([.yearForWeekOfYear, .weekOfYear], from: d)
                if seen.insert(week).inserted { keep.insert(d) }
            }
        }
        return keep
    }

    /// CoW-clone the current disk into `checkpoints/<ts>.img` (pruning to the
    /// ladder is `pruneCheckpoints`, run after). clonefile is instant + near-zero space (shares
    /// blocks with the live disk until they diverge), so this is cheap to do
    /// every boot. Cloning a live disk yields a crash-consistent image (ext4
    /// journal replays on restore) — acceptable for a rollback point, and
    /// the source just booted.
    ///
    /// `automatic` (the one a session start takes): none if one was already
    /// taken that calendar day. Never while the workspace's checkpoints are
    /// being deleted: a clone would add to what that delete has to untangle.
    @discardableResult
    public func snapshotDisk(for profile: Profile, at date: Date, automatic: Bool = false) throws -> DiskCheckpoint? {
        try snapshotImage(diskURL(for: profile), of: profile,
                          into: checkpointsDirectory(for: profile), at: date, automatic: automatic)
    }

    /// Automatic home checkpoints stop above this: clones of a home that size
    /// are what stalled APFS (see `checkpointRetention`).
    public static let automaticHomeCheckpointCap: Int64 = 64 << 30

    /// Same rollback ladder for the ext4 home image — the "my agent trashed
    /// my code an hour ago" recovery path. No-op for legacy virtiofs homes
    /// (no home.img to clone).
    /// `automatic`: as for the disk, and none for a home over
    /// `automaticHomeCheckpointCap`.
    @discardableResult
    public func snapshotHomeImage(for profile: Profile, at date: Date, automatic: Bool = false) throws -> DiskCheckpoint? {
        let image = homeImageURL(for: profile)
        let dir = homeCheckpointsDirectory(for: profile)
        if automatic, let size = (try? fm.attributesOfItem(atPath: image.path))?[.size] as? Int64,
           size > Self.automaticHomeCheckpointCap {
            checkpointLog("'\(profile.name)': home is \(size >> 30) GB, over \(Self.automaticHomeCheckpointCap >> 30) GB: no automatic checkpoint")
            return nil   // the ones it has still age out (`pruneCheckpoints`)
        }
        return try snapshotImage(image, of: profile, into: dir, at: date, automatic: automatic)
    }

    private func snapshotImage(_ image: URL, of profile: Profile, into dir: URL,
                               at date: Date, automatic: Bool) throws -> DiskCheckpoint? {
        guard fm.fileExists(atPath: image.path) else { return nil }
        guard !Self.isPurgingCheckpoints(profile.id) else {
            checkpointLog("'\(profile.name)': its checkpoints are being deleted: no new one of \(image.lastPathComponent)")
            return nil
        }
        if automatic, let newest = list(in: dir).first,
           Calendar.current.isDate(newest.createdAt, inSameDayAs: date) {
            return nil   // one a day
        }
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let ts = Int(date.timeIntervalSince1970)
        let dst = dir.appendingPathComponent("\(ts).img")
        guard !fm.fileExists(atPath: dst.path) else { return nil }   // one per second
        try Self.cloneItem(at: image, to: dst)
        return list(in: dir).first { $0.id == String(ts) }
    }

    /// Newest first.
    public func listCheckpoints(for profile: Profile) -> [DiskCheckpoint] {
        list(in: checkpointsDirectory(for: profile))
    }

    /// Newest first.
    public func listHomeCheckpoints(for profile: Profile) -> [DiskCheckpoint] {
        list(in: homeCheckpointsDirectory(for: profile))
    }

    private func list(in dir: URL) -> [DiskCheckpoint] {
        let urls = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.totalFileAllocatedSizeKey])) ?? []
        return urls.compactMap { url -> DiskCheckpoint? in
            guard url.pathExtension == "img",
                  let ts = Int(url.deletingPathExtension().lastPathComponent) else { return nil }
            let bytes = (try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize)
                .flatMap { Int64($0) } ?? 0
            return DiskCheckpoint(id: String(ts), createdAt: Date(timeIntervalSince1970: TimeInterval(ts)),
                                  url: url, allocatedBytes: bytes)
        }.sorted { $0.createdAt > $1.createdAt }
    }

    /// A session start's checkpoints: the disk's, the home's, then what's beyond
    /// the ladder. A delete of the workspace's checkpoints (the launch clearing
    /// a backlog, Delete All) refuses new ones while it runs, so they wait for
    /// it to end rather than being skipped: the session start doesn't come
    /// again, and the boot would have no rollback point. Off the main thread.
    func takeSessionStartCheckpoints(for profile: Profile, done: (@Sendable () -> Void)? = nil) {
        Self.afterCheckpointPurge(profile.id) { [self] in
            // Another delete started meanwhile: wait for that one too.
            if Self.isPurgingCheckpoints(profile.id) {
                checkpointLog("'\(profile.name)': session-start checkpoints wait for a checkpoint delete to end")
                takeSessionStartCheckpoints(for: profile, done: done)
                return
            }
            let now = Date()
            do { _ = try snapshotDisk(for: profile, at: now, automatic: true) }
            catch {
                FileHandle.standardError.write(Data("[checkpoint] snapshot \(profile.name) failed: \(error)\n".utf8))
            }
            do { _ = try snapshotHomeImage(for: profile, at: now, automatic: true) }
            catch {
                FileHandle.standardError.write(Data("[checkpoint] home snapshot \(profile.name) failed: \(error)\n".utf8))
            }
            // Then what's beyond the ladder, both images at once.
            pruneCheckpoints(for: profile, now: now)
            done?()
        }
    }

    /// Delete what a workspace holds beyond the ladder, disk and home, in one
    /// go: each renamed out of the list now, then unlinked whole, one after
    /// another, off the main thread (`purgeCheckpointsInBackground`), the way
    /// `rm` cleared the stalled server. Not shrunk step by step by the reaper.
    /// Separate from taking a checkpoint: a delete under way refuses new ones,
    /// and the disk's must not stop the home's. True if a delete started.
    @discardableResult
    public func pruneCheckpoints(for profile: Profile, now: Date) -> Bool {
        guard reaper.enabled else { return false }   // BROMURE_NO_REAPER=1: keep everything
        guard !Self.isPurgingCheckpoints(profile.id) else { return false }   // that delete has them
        let files = Self.takeOutOfList(checkpointBacklog(for: profile, now: now))
        guard !files.isEmpty else { return false }
        return Self.purgeCheckpointsInBackground(files, of: profile.id, name: profile.name, why: "beyond the checkpoint ladder")
    }

    /// Rename each kept-looking checkpoint (`N.img`) to `N.img.deleting`, so no
    /// list or revert offers it while it waits its turn. What can't be renamed
    /// (gone already) is dropped. One whose `.deleting` name is taken (a
    /// leftover, itself in the list to delete) stays put and is unlinked as it
    /// is: renaming over the leftover would unlink it here, maybe on main.
    static func takeOutOfList(_ files: [URL]) -> [URL] {
        files.compactMap { url -> URL? in
            guard url.pathExtension != CheckpointReaper.retiredExtension else { return url }
            let to = url.appendingPathExtension(CheckpointReaper.retiredExtension)
            var st = stat()
            if lstat(to.path, &st) == 0 { return url }
            return rename(url.path, to.path) == 0 ? to : nil
        }
    }

    /// Every checkpoint file a workspace holds, disk and home, kept or already
    /// retired (`.deleting`): what "Delete All Checkpoints" removes. Regular files
    /// only, named as checkpoints are, directly in the two checkpoint folders:
    /// nothing else in the workspace (disk.img, home.img) can be listed.
    public func allCheckpointFiles(for profile: Profile) -> [URL] {
        Self.checkpointFiles(in: [checkpointsDirectory(for: profile), homeCheckpointsDirectory(for: profile)])
    }

    static func checkpointFiles(in dirs: [URL]) -> [URL] {
        dirs.flatMap { dir -> [URL] in
            let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
            return names.compactMap { name -> URL? in
                var stem = name
                if stem.hasSuffix("." + CheckpointReaper.retiredExtension) {
                    stem = String(stem.dropLast(CheckpointReaper.retiredExtension.count + 1))
                }
                let ts = stem.dropLast(4)
                guard stem.hasSuffix(".img"), !ts.isEmpty, ts.allSatisfy(\.isASCII), ts.allSatisfy(\.isNumber) else { return nil }
                let url = dir.appendingPathComponent(name, isDirectory: false)
                var st = stat()
                guard lstat(url.path, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { return nil }
                return url
            }
        }.sorted { $0.path < $1.path }
    }

    /// Workspaces whose checkpoints are being deleted: no revert reads one
    /// meanwhile (`revertImage` refuses), and no second delete starts. Shared by
    /// "Delete All Checkpoints" and the delete a home resize starts.
    /// Each with what waits for it to end (`afterCheckpointPurge`).
    private static let purging = CheckpointLock(initialState: [UUID: [@Sendable () -> Void]]())
    static func isPurgingCheckpoints(_ id: UUID) -> Bool { purging.withLock { $0[id] != nil } }

    /// Run `work` on a background queue once no delete of `id`'s checkpoints
    /// runs: now if none does, else when it ends.
    static func afterCheckpointPurge(_ id: UUID, _ work: @escaping @Sendable () -> Void) {
        let now = purging.withLock { s -> Bool in
            guard s[id] != nil else { return true }
            s[id]!.append(work)
            return false
        }
        if now { DispatchQueue.global(qos: .utility).async(execute: work) }
    }

    /// One delete at a time, app-wide: the backlog a launch clears for every
    /// workspace goes through it file by file, not all at once.
    static let purgeQueue = DispatchQueue(label: "io.bromure.checkpoint-purge", qos: .utility)

    /// Delete `files` (a workspace's checkpoints) off the main thread, one unlink
    /// each, logging each one's time. False if a delete for `id` already runs.
    /// `done` runs on the main thread.
    @discardableResult
    static func purgeCheckpointsInBackground(_ files: [URL], of id: UUID, name: String, why: String,
                                             done: @escaping @MainActor ((deleted: Int, failed: [URL]), TimeInterval) -> Void = { _, _ in })
        -> Bool {
        guard purging.withLock({ s -> Bool in
            guard s[id] == nil else { return false }
            s[id] = []
            return true
        }) else { return false }
        checkpointLog("'\(name)': deleting \(files.count) checkpoints (\(why)), one unlink each")
        purgeQueue.async {
            let t0 = Date()
            let result = unlinkOneByOne(files) { i, url, took in
                checkpointLog("'\(name)': checkpoint \(i + 1)/\(files.count) \(url.lastPathComponent) gone in \(String(format: "%.1f", took)) s")
            }
            let total = Date().timeIntervalSince(t0)
            let waiting = purging.withLock { $0.removeValue(forKey: id) ?? [] }
            for work in waiting { DispatchQueue.global(qos: .utility).async(execute: work) }
            checkpointLog("'\(name)': \(result.deleted) checkpoints deleted in \(Int(total)) s, \(result.failed.count) failed")
            DispatchQueue.main.async { MainActor.assumeIsolated { done(result, total) } }
        }
        return true
    }

    /// What this store's checkpoints were last pruned to: `ladderGeneration`,
    /// or "off" while BROMURE_NO_REAPER=1 kept them all.
    var checkpointLadderMark: URL { rootDir.appendingPathComponent(".checkpoint-ladder", isDirectory: false) }
    static let ladderGeneration = "3-per-image"

    /// The checkpoints a workspace holds beyond the ladder, and any left
    /// retired (`.deleting`).
    func checkpointBacklog(for profile: Profile, now: Date) -> [URL] {
        let dirs = [checkpointsDirectory(for: profile), homeCheckpointsDirectory(for: profile)]
        let extra = dirs.flatMap { dir -> [URL] in
            let all = list(in: dir)
            let keep = Self.checkpointRetention(all.map(\.createdAt), now: now)
            return all.filter { !keep.contains($0.createdAt) }.map(\.url)
        }
        let retired = Self.checkpointFiles(in: dirs).filter { $0.pathExtension == CheckpointReaper.retiredExtension }
        return (extra + retired).sorted { $0.path < $1.path }
    }

    /// At launch. A run under BROMURE_NO_REAPER=1 leaves every checkpoint, and
    /// a smaller ladder leaves the ones the old one kept: unlink that backlog
    /// whole now, one file at a time (what cleared the stalled server), before
    /// the machines boot, rather than at their next session starts. Once
    /// done, it isn't looked for again. Returns how many workspaces it started on.
    @discardableResult
    func settleCheckpointBacklog(_ profiles: [Profile], now: Date = Date(),
                                 done: @escaping @MainActor () -> Void = {}) -> Int {
        let mark = checkpointLadderMark
        func write(_ s: String) { try? Data(s.utf8).write(to: mark, options: .atomic) }
        guard reaper.enabled else {
            try? fm.createDirectory(at: rootDir, withIntermediateDirectories: true)
            write("off")
            return 0
        }
        guard (try? String(contentsOf: mark, encoding: .utf8)) != Self.ladderGeneration else {
            return sweepRetiredCheckpoints(profiles, done: done)
        }
        let jobs = profiles.map { ($0, checkpointBacklog(for: $0, now: now)) }.filter { !$0.1.isEmpty }
        guard !jobs.isEmpty else {
            try? fm.createDirectory(at: rootDir, withIntermediateDirectories: true)
            write(Self.ladderGeneration)
            DispatchQueue.main.async { MainActor.assumeIsolated { done() } }
            return 0
        }
        // The mark is written once every delete ran clean, so a quit midway
        // picks up the rest at the next launch.
        let left = CheckpointLock(initialState: (count: jobs.count, clean: true))
        var started = 0
        for (p, files) in jobs {
            let ok = Self.purgeCheckpointsInBackground(Self.takeOutOfList(files), of: p.id, name: p.name,
                                                       why: "beyond the checkpoint ladder") { result, _ in
                let last = left.withLock { s -> Bool in
                    s.count -= 1
                    if !result.failed.isEmpty { s.clean = false }
                    return s.count == 0 && s.clean
                }
                if last { write(Self.ladderGeneration) }
                if left.withLock({ $0.count == 0 }) { done() }
            }
            if ok { started += 1 } else {
                left.withLock { $0.count -= 1; $0.clean = false }   // another delete runs: next launch
            }
        }
        if started == 0 { DispatchQueue.main.async { MainActor.assumeIsolated { done() } } }
        return started
    }

    /// Every launch, once the ladder is settled: the checkpoints a delete had
    /// renamed out of the list (`.deleting`) but not unlinked when the app quit
    /// or crashed. Hidden from every list, they would hold their space until
    /// that workspace's next session start pruned it, which may never come.
    /// One that fails to unlink is logged and tried again at the next launch.
    /// Returns how many workspaces it started on.
    @discardableResult
    func sweepRetiredCheckpoints(_ profiles: [Profile], done: @escaping @MainActor () -> Void = {}) -> Int {
        let jobs = profiles.map { p -> (Profile, [URL]) in
            let dirs = [checkpointsDirectory(for: p), homeCheckpointsDirectory(for: p)]
            return (p, Self.checkpointFiles(in: dirs).filter { $0.pathExtension == CheckpointReaper.retiredExtension })
        }.filter { !$0.1.isEmpty }
        let left = CheckpointLock(initialState: jobs.count)
        var started = 0
        for (p, files) in jobs {
            let ok = Self.purgeCheckpointsInBackground(files, of: p.id, name: p.name,
                                                       why: "left half deleted by a quit") { _, _ in
                if left.withLock({ $0 -= 1; return $0 == 0 }) { done() }
            }
            if ok { started += 1 } else if left.withLock({ $0 -= 1; return $0 == 0 }), started > 0 {
                DispatchQueue.main.async { MainActor.assumeIsolated { done() } }   // the others already ended
            }
        }
        if started == 0 { DispatchQueue.main.async { MainActor.assumeIsolated { done() } } }
        return started
    }

    /// Unlink each file at once, one after another: the opposite of the reaper's
    /// paced truncation. On a Mac whose checkpoints stalled APFS while the reaper
    /// shrank them, a plain `rm` of each, one at a time, is what cleared them.
    /// Blocking (minutes, on a large long-used image): never on the main thread.
    /// `unlink` doesn't follow a symlink; `checkpointFiles` lists none anyway.
    @discardableResult
    static func unlinkOneByOne(_ urls: [URL], progress: (Int, URL, TimeInterval) -> Void = { _, _, _ in })
        -> (deleted: Int, failed: [URL]) {
        precondition(!Thread.isMainThread, "deleting checkpoints blocks: run it off the main thread")
        var deleted = 0
        var failed: [URL] = []
        for (i, url) in urls.enumerated() {
            let t0 = Date()
            let rc = unlink(url.path)
            let err = errno
            if rc == 0 || err == ENOENT { deleted += 1 } else { failed.append(url) }   // ENOENT: the reaper got it
            progress(i, url, Date().timeIntervalSince(t0))
        }
        return (deleted, failed)
    }

    /// Restore a checkpoint over the live disk. The VM MUST be stopped first (the
    /// caller enforces this) — replacing an open disk image would corrupt it.
    /// Clears saved RAM state so the kernel's block-device view matches the disk.
    public func revertDisk(for profile: Profile, to checkpointID: String) throws {
        try revertImage(fromCheckpoint: checkpointID,
                        in: checkpointsDirectory(for: profile),
                        over: diskURL(for: profile), profile: profile)
    }

    /// Restore a home checkpoint over the live home.img. Same rules: the VM
    /// must be stopped, and saved RAM state is cleared (a resumed kernel
    /// would hold stale ext4 state for the replaced device). Only the home
    /// rolls back — the system disk is untouched.
    public func revertHomeImage(for profile: Profile, to checkpointID: String) throws {
        try revertImage(fromCheckpoint: checkpointID,
                        in: homeCheckpointsDirectory(for: profile),
                        over: homeImageURL(for: profile), profile: profile)
        Self.homeImageChanged(profile.id)   // a checkpoint from before a grow is smaller
    }

    /// A workspace's home image was created, grown, erased or rolled back:
    /// an open editor measures it again. Posted where the file changes --
    /// a boot creates it in `prepare()`, long before the session registers,
    /// and a boot that then fails never registers at all (Finding CWE-670,
    /// "Home-size floor stays at 8 GB after prepare() has created the image").
    public static func homeImageChanged(_ id: UUID) {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .bromureWorkspaceStorageChanged, object: id)
        }
    }

    private func revertImage(fromCheckpoint checkpointID: String, in dir: URL,
                             over image: URL, profile: Profile) throws {
        // Checked last, right before the live image goes: a modal before this
        // may have run the run loop, and a delete started from it.
        guard !Self.isPurgingCheckpoints(profile.id) else {
            throw NSError(domain: "BromureAC.checkpoint", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Its checkpoints are being deleted."])
        }
        let src = dir.appendingPathComponent("\(checkpointID).img")
        guard fm.fileExists(atPath: src.path) else {
            throw NSError(domain: "BromureAC.checkpoint", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Checkpoint \(checkpointID) not found"])
        }
        if fm.fileExists(atPath: image.path) { try fm.removeItem(at: image) }
        try Self.cloneItem(at: src, to: image)
        let profileDir = profileDirectory(for: profile)
        try? fm.removeItem(at: profileDir.appendingPathComponent("vm.state"))
        try? fm.removeItem(at: profileDir.appendingPathComponent("tabs.json"))
    }

    /// Wipe the per-profile **home** directory. Inverse of resetDisk:
    /// the profile's system disk is left alone (so apt-installed tools
    /// remain), but everything under /home/ubuntu — projects, .ssh,
    /// .bash_history, npm-global, .cargo, .bashrc.local — is gone.
    /// The next launch's `prepareHomeDirectory` rebuilds the managed
    /// dotfiles + Bromure-owned config from the saved profile.
    public func resetHome(for profile: Profile) throws {
        let home = homeDirectory(for: profile)
        if fm.fileExists(atPath: home.path) {
            try fm.removeItem(at: home)
        }
        // ext4 model: the home IS the image. Delete it — the next launch
        // creates a blank sparse image and the guest agent re-formats +
        // re-seeds it.
        let img = homeImageURL(for: profile)
        if fm.fileExists(atPath: img.path) {
            try fm.removeItem(at: img)
            Self.homeImageChanged(profile.id)
        }
        // Erased means erased: the home's rollback checkpoints hold the
        // same data and must not survive the wipe.
        try? fm.removeItem(at: homeCheckpointsDirectory(for: profile))
    }

    /// Logical size of a per-profile disk image (sparse — what it
    /// actually occupies on disk, not the 24 GB allocation). Returns 0
    /// if the file doesn't exist yet.
    public func diskSizeBytes(for profile: Profile) -> Int64 {
        Self.allocatedBytes(at: diskURL(for: profile))
    }

    /// Bytes the profile's home occupies on the host. ext4 model: the
    /// image's *allocated* size (sparse-aware, O(1)) plus any leftover
    /// pre-migration backup. virtiofs model: recursive walk of the home
    /// dir (lazily; suitable for backgrounding via Task). Returns 0 if
    /// nothing exists yet.
    public func homeSizeBytes(for profile: Profile) -> Int64 {
        let img = homeImageURL(for: profile)
        if fm.fileExists(atPath: img.path) {
            return Self.allocatedBytes(at: img)
                + Self.directoryBytes(at: homeBackupDirectory(for: profile))
        }
        return Self.directoryBytes(at: homeDirectory(for: profile))
    }

    /// Last-modified timestamp of the profile's home (the image file for
    /// ext4 profiles, the home dir otherwise), or nil if it doesn't
    /// exist. Used by the storage stack to show "active X minutes ago"
    /// labels.
    public func homeLastModified(for profile: Profile) -> Date? {
        let img = homeImageURL(for: profile)
        let url = fm.fileExists(atPath: img.path) ? img : homeDirectory(for: profile)
        guard let attrs = try? fm.attributesOfItem(atPath: url.path) else { return nil }
        return attrs[.modificationDate] as? Date
    }

    /// Bytes the file actually occupies on disk (st_blocks * 512), via
    /// Foundation's fileAllocatedSizeKey. For sparse images this is way
    /// smaller than the apparent file size.
    private static func allocatedBytes(at url: URL) -> Int64 {
        guard FileManager.default.fileExists(atPath: url.path) else { return 0 }
        let values = try? url.resourceValues(forKeys: [.fileAllocatedSizeKey, .totalFileAllocatedSizeKey])
        if let v = values?.totalFileAllocatedSize { return Int64(v) }
        if let v = values?.fileAllocatedSize { return Int64(v) }
        // Fallback: stat'd size (may overstate for sparse files).
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let n = attrs[.size] as? NSNumber {
            return n.int64Value
        }
        return 0
    }

    /// Recursive walk summing st_blocks*512 of every regular file.
    /// Symlinks are not followed; directories themselves contribute the
    /// inode block. Bounded by the file system — caller should call from
    /// a Task to avoid blocking the UI on huge home dirs.
    private static func directoryBytes(at url: URL) -> Int64 {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return 0 }
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .isRegularFileKey]
        // Don't skip hidden files — we want .ssh, .config, .bashrc etc.
        // counted, since they're a real part of the user's footprint.
        guard let enumerator = fm.enumerator(at: url,
                                             includingPropertiesForKeys: keys,
                                             options: [],
                                             errorHandler: nil) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            let v = try? fileURL.resourceValues(forKeys: Set(keys))
            if v?.isRegularFile == true {
                if let n = v?.totalFileAllocatedSize { total &+= Int64(n) }
                else if let n = v?.fileAllocatedSize { total &+= Int64(n) }
            }
        }
        return total
    }

    /// Make sure the host-side /home/ubuntu mirror exists with the dotfiles
    /// the in-VM agent expects.
    ///
    /// `terminalDefaults` is the snapshot of Terminal.app's default profile
    /// captured at app startup — passed in so we use a stable value across
    /// the session (Terminal.app prefs may change while AC is running).
    ///
    /// The npm packages of the coding-agent CLIs baked into the image —
    /// the ones whose install scripts the guest's npm may run.
    static let agentCLIPackages = [
        "@anthropic-ai/claude-code",
        "@openai/codex",
        "@moonshot-ai/kimi-code",
        "@oh-my-pi/pi-coding-agent",
    ]

    /// **Managed files** (.bashrc, .bash_profile, .profile, .npmrc,
    /// .config/kitty/kitty.conf) are **always overwritten** so changes to
    /// the agent-launch logic ship without any per-profile migration.
    /// User customizations belong in ~/.bashrc.local, which we source from
    /// the managed .bashrc and never touch.
    ///
    /// Migrates legacy SSH keys from profiles/<id>/ssh into
    /// profiles/<id>/home/.ssh on first run.
    /// Claude Code `permissions.allow` rules merged into every workspace's
    /// settings.json (bromure-agentd.py's `_CLAUDE_ALWAYS_ALLOWED` mirrors it
    /// for the guest-side rewrite). The whole `delegation` server: it only
    /// reaches the host, which enforces the per-workspace reach policy.
    /// And `display`: showing the user a picture or a chart touches nothing.
    /// And reading the delegation inbox, where the files other agents hand
    /// over land: a VM's home is its workspace's own, so that inbox holds
    /// only what was sent to this workspace. Read only — rewriting or
    /// unpacking a file there (another session's incoming files too) goes
    /// through the approval mode like any other edit.
    static let claudeAlwaysAllowed = ["mcp__delegation", "mcp__display"] + claudeInboxRules
    static let claudeInboxRules = ["Read(~/.bromure/inbox/**)"]
    /// Rules earlier builds seeded and every merge re-added, so the user
    /// couldn't drop them: taken back out (CWE-732, "Sidecar Claude can read
    /// and edit every workspace's delegation inbox without a prompt").
    static let claudeRetractedRules = ["Edit(~/.bromure/inbox/**)"]
    /// `permissions.additionalDirectories` merged in too: Claude's built-in
    /// read-only commands (ls, cat, grep…) then run there unprompted.
    static let claudeInboxDirectory = "~/.bromure/inbox"
    /// Claude Code's built-in /diff plugin (kept off: see writeHomeSeedFiles).
    static let claudeDiffPlugin = "cc-plugin-diff@builtin"

    /// ~/.grok/hooks/bromure-status.json: a cancelled Grok turn
    /// (`StopCancelled`, fired instead of `Stop`) reports the tab idle --
    /// done on its dot, but the turn didn't finish (`AgentStatus.endsTurn`).
    static let grokStatusHooksJSON = """
    {
      "hooks": {
        "StopCancelled": [
          {
            "hooks": [
              { "type": "command", "command": "/home/ubuntu/.bromure/agent-status.sh idle", "timeout": 5 }
            ]
          }
        ]
      }
    }

    """

    public func prepareHomeDirectory(for profile: Profile,
                                     terminalDefaults: TerminalAppDefaults,
                                     tokenPlan: SessionTokenPlan? = nil,
                                     kubeconfigYAML: String? = nil,
                                     claudePermissionMode: String? = nil) throws {
        let home = homeDirectory(for: profile)
        if !fm.fileExists(atPath: home.path) {
            try fm.createDirectory(
                at: home,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: 0o755)]
            )
        }
        try populateManagedHome(in: home, profile: profile,
                                tokenPlan: tokenPlan,
                                kubeconfigYAML: kubeconfigYAML,
                                claudePermissionMode: claudePermissionMode,
                                seedMode: false)
    }

    /// Write the managed home files into `home`. Two callers:
    /// - `prepareHomeDirectory` (virtiofs model): `home` is the live
    ///   host-side /home/ubuntu mirror. Read-modify-write against the
    ///   guest's actual state is fine here (`seedMode == false`).
    /// - `writeHomeSeedFiles` (ext4 model): `home` is the `home-seed/files`
    ///   staging dir inside the meta share. The guest agent copies these
    ///   into the ext4 home per `manifest.tsv`. Anything that must merge
    ///   with the guest's *current* state (`.claude/settings.json`) or
    ///   that touches other host dirs (legacy ssh migration) is skipped
    ///   (`seedMode == true`) and handled by the agent from
    ///   `claude-settings.spec.json` instead.
    /// The generic identity agents commit under when nobody configured one —
    /// deliberately not a real person (Bromure ships widely; never the
    /// user's own name or address).
    static let genericGitName = "Bromure Agent"
    static let genericGitEmail = "agent@bromure.invalid"

    /// The `[user]` identity written to the guest's ~/.gitconfig. The
    /// workspace's own identity wins; with none, the template's (the one set
    /// for all workspaces); a field still missing — and not supplied by an
    /// imported ~/.gitconfig, which is written above the managed block —
    /// takes the generic agent identity, so a first commit never dies on
    /// "Please tell me who you are". Returned empty fields are not written.
    static func resolvedGitIdentity(name rawName: String, email rawEmail: String,
                                    template: Profile?,
                                    importedGitconfig: String?) -> (name: String, email: String) {
        let ws = CharacterSet.whitespaces
        var name = rawName.trimmingCharacters(in: ws)
        var email = rawEmail.trimmingCharacters(in: ws)
        if name.isEmpty && email.isEmpty, let template {
            name = template.gitUserName.trimmingCharacters(in: ws)
            email = template.gitUserEmail.trimmingCharacters(in: ws)
        }
        #if os(macOS) || BROMURE_LINUX
        let imported = importedGitconfig.flatMap { try? GitConfigParse.parse($0) }?.identity
        #else
        let imported: (name: String?, email: String?)? = nil   // the iOS client never seeds a guest home
        #endif
        if name.isEmpty && (imported?.name ?? "").isEmpty { name = genericGitName }
        if email.isEmpty && (imported?.email ?? "").isEmpty { email = genericGitEmail }
        return (name, email)
    }

    private func populateManagedHome(in home: URL,
                                     profile: Profile,
                                     tokenPlan: SessionTokenPlan?,
                                     kubeconfigYAML: String?,
                                     claudePermissionMode: String? = nil,
                                     seedMode: Bool) throws {
        // Managed dotfiles — always rewrite.
        try Self.bashrcContent.write(
            to: home.appendingPathComponent(".bashrc"),
            atomically: true, encoding: .utf8)
        try Self.bashProfileContent.write(
            to: home.appendingPathComponent(".bash_profile"),
            atomically: true, encoding: .utf8)
        try Self.profileContent.write(
            to: home.appendingPathComponent(".profile"),
            atomically: true, encoding: .utf8)
        // .npmrc: the prefix is ours (globally-installed CLIs must land where
        // the guest's PATH expects), but anything else the user configured —
        // scopes, registries, strict-ssl — is appended below it.
        var npmrc = "prefix=/home/ubuntu/.npm-global\n"
        // npm 11.19+ runs install scripts only for packages on
        // `allow-scripts`. The coding agents update themselves with a
        // plain `npm install -g` into the prefix above; without their
        // postinstall, Claude Code lands as a stub with no native binary
        // ("claude native binary not installed") that shadows the working
        // baked copy on PATH. Allow exactly the agent CLIs Bromure ships.
        npmrc += Self.agentCLIPackages.map { "allow-scripts[]=\($0)\n" }.joined()
        if let f = profile.importedConfigFiles.first(where: { $0.path == ".npmrc" }),
           !f.contents.isEmpty {
            npmrc += "\n# --- imported from your Mac ---\n" + f.contents
        }
        try npmrc.write(
            to: home.appendingPathComponent(".npmrc"),
            atomically: true, encoding: .utf8)
        // Stale X-era dotfiles from previous sessions: the persistent home
        // survives upgrades, so sweep the launchers that would otherwise
        // linger (nothing reads them anymore — boot is headless and
        // bromure-agentd owns the session).
        try? fm.removeItem(at: home.appendingPathComponent(".xinitrc"))
        try? fm.removeItem(at: home.appendingPathComponent(".bromure-tab-agent.sh"))

        // .bashrc.local: user customizations. Created empty on first run,
        // never overwritten thereafter.
        let local = home.appendingPathComponent(".bashrc.local")
        if !fm.fileExists(atPath: local.path) {
            try Self.bashrcLocalSeed.write(to: local, atomically: true, encoding: .utf8)
        }

        // HTTPS Git credentials: write ~/.git-credentials in the format
        // git's `store` helper expects. One line per usable cred. File is
        // chmod 600 because it carries cleartext tokens.
        //
        // Only the FAKE is ever written — the real token lives solely in the
        // host's MITM swap map. A cred without a fake (no token plan, or a
        // plan that has no entry for it) is SKIPPED, never written with its
        // real value: a real secret must not reach the guest-visible home
        // (the whole wire-boundary guarantee), and for virtiofs that home is
        // the live `/home/ubuntu`. Every production caller supplies a plan
        // whose coverage over usable creds is total, so this only drops
        // degenerate creds (e.g. a whitespace-only token) a session couldn't
        // have used anyway.
        let gitCredsURL = home.appendingPathComponent(".git-credentials")
        let usableCreds = profile.gitHTTPSCredentials.filter { $0.isUsable }
        let gitLines = usableCreds.compactMap { c -> String? in
            guard let fake = tokenPlan?.fakeForGitHTTPS(host: c.host, username: c.effectiveUsername)
            else { return nil }
            let user = Self.percentEncode(c.effectiveUsername)
            let tok  = Self.percentEncode(fake)
            let host = c.host.trimmingCharacters(in: .whitespaces)
            return "https://\(user):\(tok)@\(host)"
        }
        if !gitLines.isEmpty {
            try (gitLines.joined(separator: "\n") + "\n")
                .write(to: gitCredsURL, atomically: true, encoding: .utf8)
            try fm.setAttributes(
                [.posixPermissions: NSNumber(value: 0o600)],
                ofItemAtPath: gitCredsURL.path)
        } else if fm.fileExists(atPath: gitCredsURL.path) {
            // We previously wrote one — drop it so cleared-out tokens
            // don't keep working in the VM.
            try? fm.removeItem(at: gitCredsURL)
        }

        // .gitconfig: generated when there's a user identity OR HTTPS
        // creds (so we can install the credential helper). Skipping
        // entirely leaves the system git defaults intact.
        let gitconfig = home.appendingPathComponent(".gitconfig")
        // A workspace with no identity of its own takes the one set for all
        // workspaces (the template) — else agents can't commit, and stall
        // asking whose name to use.
        let importedGit = profile.importedConfigFiles.first { $0.path == ".gitconfig" }
        let (name, email) = Self.resolvedGitIdentity(
            name: profile.gitUserName, email: profile.gitUserEmail,
            template: profile.gitUserName.trimmingCharacters(in: .whitespaces).isEmpty
                && profile.gitUserEmail.trimmingCharacters(in: .whitespaces).isEmpty
                ? loadTemplate() : nil,
            importedGitconfig: importedGit?.contents)
        if !name.isEmpty || !email.isEmpty || !usableCreds.isEmpty || importedGit != nil {
            var lines = [Self.managedSentinel]
            // The user's own file goes FIRST: git resolves single-valued keys
            // last-wins, so the managed block below overrides identity and the
            // credential helper while everything else they configured stands.
            if let importedGit, !importedGit.contents.isEmpty {
                lines.append("")
                lines.append("# --- imported from your Mac ---")
                lines.append(importedGit.contents.trimmingCharacters(in: .newlines))
                lines.append("")
                lines.append("# --- Bromure ---")
            }
            if !name.isEmpty || !email.isEmpty {
                lines.append("[user]")
                if !name.isEmpty { lines.append("    name  = \(name)") }
                if !email.isEmpty { lines.append("    email = \(email)") }
            }
            if !usableCreds.isEmpty {
                // Read-only use of the store file: git's `store` helper ERASES
                // a credential the server rejects, so one rejected request
                // (e.g. before the proxy swap worked) left ~/.git-credentials
                // empty for the rest of the VM's life and every later clone
                // failed with "could not read Username". Only `get` is
                // forwarded; `store` / `erase` are ignored — the file is
                // Bromure's, rewritten from the workspace at each boot.
                lines.append("[credential]")
                lines.append("    helper = \"!f() { [ \\\"$1\\\" = get ] || return 0; exec git credential-store --file \\\"$HOME/.git-credentials\\\" get; }; f\"")
            }
            try lines.joined(separator: "\n")
                .appending("\n")
                .write(to: gitconfig, atomically: true, encoding: .utf8)
        } else {
            // Cleanly remove a previously-managed .gitconfig if the user
            // blanked the fields out — but only if it was OURS.
            if let contents = try? String(contentsOf: gitconfig, encoding: .utf8),
               contents.hasPrefix("# Managed by Bromure Agentic Coding.") {
                try? fm.removeItem(at: gitconfig)
            }
        }

        // Any other imported config file, verbatim. `.gitconfig` and `.npmrc`
        // are handled above (they merge with a managed file); the rest have no
        // generator to collide with. The path check is a belt-and-braces repeat
        // of the one on decode — this writes to disk, so it does not get to
        // trust its input.
        for f in profile.importedConfigFiles
        where f.path != ".gitconfig" && f.path != ".npmrc" && !f.contents.isEmpty {
            guard ImportedConfigFile.isSafeRelativePath(f.path) else { continue }
            // Imported before the scan learned to leave it (another Mac's
            // Hermes install records, say): not seeded.
            guard !AgentConfigScan.isDenied(homeRelativePath: f.path) else { continue }
            let dest = home.appendingPathComponent(f.path)
            // Seed, don't manage: these are the user's own settings, so an edit
            // made inside the VM has to survive the next launch. (In seedMode
            // `home` is a staging dir that was just cleared, so this always
            // writes there — the guest-side manifest carries the same
            // if-missing rule through to the ext4 home.)
            if !seedMode && fm.fileExists(atPath: dest.path) { continue }
            let parent = dest.deletingLastPathComponent()
            if !fm.fileExists(atPath: parent.path) {
                try? fm.createDirectory(at: parent, withIntermediateDirectories: true)
            }
            try? f.contents.write(to: dest, atomically: true, encoding: .utf8)
        }

        // gh / glab CLI configs for known hosts. Lets `gh pr create` and
        // `glab mr create` use the same token without a separate `gh auth
        // login` step. Files are chmod 600 (tokens in plaintext).
        // When a tokenPlan is provided, fakes are written here too —
        // the gh CLI sends the fake as a Bearer header, and the MITM
        // engine swaps it on the way upstream.
        try writeGHConfig(in: home, creds: usableCreds, tokenPlan: tokenPlan)
        try writeGLabConfig(in: home, creds: usableCreds, tokenPlan: tokenPlan)

        let npmGlobal = home.appendingPathComponent(".npm-global", isDirectory: true)
        if !fm.fileExists(atPath: npmGlobal.path) {
            try fm.createDirectory(at: npmGlobal, withIntermediateDirectories: true)
        }

        // (kitty.conf generation removed with the framebuffer: appearance
        // now flows into the native surfaces via TerminalAppDefaults
        // .ghosttyConfig on the host. A stale ~/.config/kitty/kitty.conf in
        // the persistent home is harmless — nothing launches kitty.)

        // ~/.tmux.conf — ONE tmux session per VM; each tab is a tmux window.
        // The native terminal views attach as grouped clients of this
        // session. Base config here:
        // - mouse OFF: tmux doesn't capture the mouse, so a plain drag is
        //   ghostty's own native selection (select never copies, ⌘C copies)
        //   and the wheel scrolls the native scrollback. tmux still forwards
        //   mouse to apps that request it (Claude/vim), so TUI clicks work.
        // - renumber-windows OFF: a window's index must be STABLE for its
        //   lifetime. Native terminal surfaces bind to a window index
        //   (grouped view session + select-window), and the controller
        //   caches surfaces by index — so renumbering on close would swap
        //   which window a cached surface shows (killing an early tab shifted
        //   e.g. logs↔sh). The host tracks tabs by model position and maps to
        //   the (now gap-tolerant) index via model.tabs[i].index, so the tab
        //   bar stays contiguous regardless.
        try """
        set -g status off
        set -g mouse off
        set -g escape-time 10
        set -g history-limit 100000
        set -g default-terminal "screen-256color"
        set -g window-size latest
        set -g base-index 0
        set -g renumber-windows off
        set -g set-clipboard on
        """.write(to: home.appendingPathComponent(".tmux.conf"),
                  atomically: true, encoding: .utf8)

        // ~/.kube/config — synthetic kubeconfig with throwaway client
        // certs / fake bearer tokens. Real credentials live on the
        // host; the proxy substitutes them on the wire.
        if let kube = kubeconfigYAML, !kube.isEmpty {
            let kubeDir = home.appendingPathComponent(".kube", isDirectory: true)
            try fm.createDirectory(at: kubeDir, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: NSNumber(value: 0o700)])
            let kubeFile = kubeDir.appendingPathComponent("config")
            try kube.write(to: kubeFile, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: NSNumber(value: 0o600)],
                                 ofItemAtPath: kubeFile.path)
        }

        // ~/.config/doctl/config.yaml — DigitalOcean CLI config
        // with the FAKE PAT. doctl reads access-token from this file
        // (or DIGITALOCEAN_ACCESS_TOKEN env, also set in proxy.env).
        if let plan = tokenPlan, let doFake = plan.fakeForDigitalOcean() {
            let doctlDir = home.appendingPathComponent(".config/doctl",
                                                       isDirectory: true)
            try fm.createDirectory(at: doctlDir, withIntermediateDirectories: true)
            let yaml = """
            # Managed by Bromure Agentic Coding.
            access-token: \(doFake)
            """
            let url = doctlDir.appendingPathComponent("config.yaml")
            try yaml.write(to: url, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: NSNumber(value: 0o600)],
                                 ofItemAtPath: url.path)
        }

        // ~/.aws/config — points the SDK at our credential_process
        // helper, which reads short-lived JSON from a vsock-bridged
        // Unix socket. The real access key + secret never land on the
        // guest disk OR in the SDK's process memory: the helper hands
        // out the real AccessKeyId paired with a *fake* SecretAccessKey,
        // so the SDK signs a doomed request. The host MitmEngine's
        // AWSResigner strips that signature and re-signs with the real
        // material before the request leaves the box. If the proxy is
        // bypassed somehow, AWS rejects the request — fail-closed.
        //
        // ~/.aws/credentials is always nuked if we previously wrote
        // one, even when no creds are configured for this profile —
        // we never want a stale secret left behind.
        let awsCreds = profile.awsCredentials
        let awsDir = home.appendingPathComponent(".aws", isDirectory: true)
        let awsCredsURL = awsDir.appendingPathComponent("credentials")
        let awsConfigURL = awsDir.appendingPathComponent("config")
        if let contents = try? String(contentsOf: awsCredsURL, encoding: .utf8),
           contents.hasPrefix("# Managed by Bromure Agentic Coding.") {
            try? fm.removeItem(at: awsCredsURL)
        }
        if awsCreds.isUsable {
            try fm.createDirectory(at: awsDir, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: NSNumber(value: 0o700)])
            var lines = [
                "# Managed by Bromure Agentic Coding.",
                "[default]",
                "credential_process = /mnt/bromure-meta/bromure-aws-creds.py",
            ]
            let region = awsCreds.region.trimmingCharacters(in: .whitespaces)
            if !region.isEmpty {
                lines.append("region = \(region)")
            }
            try (lines.joined(separator: "\n") + "\n")
                .write(to: awsConfigURL, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: NSNumber(value: 0o600)],
                                 ofItemAtPath: awsConfigURL.path)
        } else if let contents = try? String(contentsOf: awsConfigURL, encoding: .utf8),
                  contents.hasPrefix("# Managed by Bromure Agentic Coding.") {
            try? fm.removeItem(at: awsConfigURL)
        }

        // ~/.claude/settings.json — Bedrock configuration for Claude Code.
        // Seed mode: the merge below reads the guest's CURRENT settings,
        // which the host can't see inside an ext4 image — the guest agent
        // does the equivalent merge from `claude-settings.spec.json`
        // (written by finalizeHomeSeed). Only the RMW parts are skipped;
        // the plain status-script file is emitted in both modes.
        let claudeDir = home.appendingPathComponent(".claude", isDirectory: true)
        let claudeSettingsURL = claudeDir.appendingPathComponent("settings.json")
        if seedMode {
            // fallthrough to the usesClaude block below
        } else if profile.bedrockEnabled {
            try fm.createDirectory(at: claudeDir, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: NSNumber(value: 0o700)])
            var env: [String: String] = ["CLAUDE_CODE_USE_BEDROCK": "1"]
            // A Bedrock API key (fake — swapped on the wire) instead of the
            // AWS credential chain; Claude Code reads AWS_BEARER_TOKEN_BEDROCK.
            if let fake = tokenPlan?.fakeForBedrock() {
                env["AWS_BEARER_TOKEN_BEDROCK"] = fake
            } else {
                env["AWS_PROFILE"] = "default"
            }
            let region = awsCreds.region.trimmingCharacters(in: .whitespaces)
            if !region.isEmpty {
                env["AWS_REGION"] = region
            }
            let modelID = profile.bedrockModelID.trimmingCharacters(in: .whitespaces)
            if !modelID.isEmpty {
                env["ANTHROPIC_MODEL"] = modelID
            }
            let settings: [String: Any] = ["env": env]
            let data = try JSONSerialization.data(withJSONObject: settings,
                                                  options: [.prettyPrinted, .sortedKeys])
            try data.write(to: claudeSettingsURL, options: .atomic)
            try fm.setAttributes([.posixPermissions: NSNumber(value: 0o600)],
                                 ofItemAtPath: claudeSettingsURL.path)
        } else if fm.fileExists(atPath: claudeSettingsURL.path),
                  let data = try? Data(contentsOf: claudeSettingsURL),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let env = json["env"] as? [String: Any],
                  env["CLAUDE_CODE_USE_BEDROCK"] != nil {
            try? fm.removeItem(at: claudeSettingsURL)
        }

        // Default Claude Code to a permission mode that runs the agent
        // autonomously inside the disposable VM (the VM + MITM proxy ARE the
        // sandbox, so per-action prompts are mostly friction here): `auto` on
        // Anthropic's route, `bypassPermissions` on any other, where auto
        // mode's classifier can't run (ClaudePermissionMode). Merged into
        // ~/.claude/settings.json via read-modify-write — so we never clobber
        // the Bedrock `env` written just above or any other user settings —
        // and a mode the user picked is respected. Only for workspaces that
        // actually use Claude Code (primary or additional tool).
        let usesClaude = profile.tool == .claude
            || profile.additionalTools.contains { $0.tool == .claude }
        if usesClaude && !seedMode {
            try? fm.createDirectory(at: claudeDir, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: NSNumber(value: 0o700)])
            var settings: [String: Any] = [:]
            if let data = try? Data(contentsOf: claudeSettingsURL),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                settings = json
            }
            // The permission mode: auto on Anthropic's route, bypass on any
            // other (see ClaudePermissionMode); a mode the user chose is kept.
            var perms = settings["permissions"] as? [String: Any] ?? [:]
            let seededMode = ClaudePermissionMode.reconcile(
                current: perms["defaultMode"],
                record: ClaudePermissionMode.readRecord(in: claudeDir),
                desired: claudePermissionMode ?? ClaudePermissionMode.seeded(for: profile))
            perms["defaultMode"] = seededMode.mode
            if seededMode.owned == ClaudePermissionMode.bypass {
                // What bypass mode's one-time "accept the risk" dialog
                // writes when accepted (agentd's _preaccept_yolo does the same).
                settings["skipDangerousModePermissionPrompt"] = true
            }
            // Agent-to-agent traffic (delegate, report, deliver…) is our own
            // MCP to the host; auto mode's guardrails kept blocking it.
            // Merged into the user's list, never replacing it.
            var allow = (perms["allow"] as? [String] ?? []).filter { !Self.claudeRetractedRules.contains($0) }
            for rule in Self.claudeAlwaysAllowed where !allow.contains(rule) {
                allow.append(rule)
            }
            perms["allow"] = allow
            var dirs = perms["additionalDirectories"] as? [String] ?? []
            if !dirs.contains(Self.claudeInboxDirectory) { dirs.append(Self.claudeInboxDirectory) }
            perms["additionalDirectories"] = dirs
            settings["permissions"] = perms
            // Auto mode's classifier: what this VM is (see ClaudeAutoMode) —
            // Bromure's entries replaced, the user's own kept.
            var autoMode = settings["autoMode"] as? [String: Any] ?? [:]
            autoMode["environment"] = ClaudeAutoMode.merged(
                autoMode["environment"], managed: ClaudeAutoMode.environment(userText: ClaudeAutoMode.userText))
            settings["autoMode"] = autoMode
            // We used to seed CLAUDE_CODE_DISABLE_MOUSE_CLICKS=1 because the
            // framebuffer kitty and Claude Code's fullscreen-TUI mouse capture
            // fought over click-drag selection. tmux now owns the mouse (the
            // native terminal views enable mouse mode; selection copies via
            // OSC 52), so clicks can flow to the TUI again. Strip the stale
            // seed — but only our exact value, so a user who set it on
            // purpose keeps it.
            var claudeEnv = settings["env"] as? [String: Any] ?? [:]
            if claudeEnv["CLAUDE_CODE_DISABLE_MOUSE_CLICKS"] as? String == "1" {
                claudeEnv.removeValue(forKey: "CLAUDE_CODE_DISABLE_MOUSE_CLICKS")
                settings["env"] = claudeEnv
            }
            // Selection is the terminal/tmux's job (mouse-release already
            // copies); Claude Code's own copy-on-select double-copies and
            // clobbers the clipboard. Forced off at every session start —
            // Claude Code's own default is true and it persists it into
            // settings.json, so seed-only-if-unset never wins. Flipping it
            // back mid-session (/config) works but resets next session.
            settings["copyOnSelect"] = false
            // Claude Code's built-in /diff plugin opens its own multi-window
            // diff, which fights Bromure's session view and Files pane. Forced
            // off at every session start (bromure-agentd's twin does the
            // same); the user's other plugins are kept.
            var plugins = settings["enabledPlugins"] as? [String: Any] ?? [:]
            plugins[Self.claudeDiffPlugin] = false
            settings["enabledPlugins"] = plugins
            // /ship and /steward: off when the workspace says so, the user's
            // other skill overrides kept, and a skill the user turned off left
            // off (bromure-agentd's twin does the same).
            // The user's re-enable (see claudeShipReclaimToken), once.
            let applied = ClaudeShip.reclaimed(in: claudeDir)
            let reclaim = profile.claudeShipDisabled ? nil
                : profile.claudeShipReclaimToken.flatMap { $0 == applied ? nil : $0 }
            let ship = ClaudeShip.skillOverrides(settings["skillOverrides"],
                                                 allowed: !profile.claudeShipDisabled,
                                                 owned: ClaudeShip.readOwnedOverrides(in: claudeDir),
                                                 reclaim: reclaim != nil)
            if let o = ship.overrides {
                settings["skillOverrides"] = o
            } else {
                settings.removeValue(forKey: "skillOverrides")
            }
            // Managed status hooks — report working/done/needsInput to the host
            // for the sidebar status dot.
            let hookScript = "/home/ubuntu/.bromure/agent-status.sh"
            func hookCmd(_ arg: String) -> [[String: Any]] {
                [["hooks": [["type": "command", "command": "\(hookScript) \(arg)"]]]]
            }
            // Pending-question dump. Claude Code writes an assistant turn to the
            // transcript only once the turn COMPLETES, so while an
            // AskUserQuestion picker is up the question exists nowhere on disk —
            // a remote reader shows the run sitting silent with nothing to
            // answer. PreToolUse dumps the tool input, PostToolUse clears it,
            // and Stop sweeps it (a DECLINED picker doesn't reliably fire
            // PostToolUse, and a stale dump would stay clickable). Byte-identical
            // to what bromure-agentd's `_seed_question_hooks` writes, so
            // whichever runs second recognises these and leaves them alone.
            let pq = "\"$HOME/.bromure/pq-$(pwd | tr './' '--').json\""
            let pqPre: [String: Any] = ["matcher": "AskUserQuestion", "hooks":
                [["type": "command", "command": "mkdir -p ~/.bromure && cat > " + pq]]]
            let pqPost: [String: Any] = ["matcher": "AskUserQuestion", "hooks":
                [["type": "command", "command": "rm -f " + pq]]]
            let pqStop: [String: Any] = ["hooks":
                [["type": "command", "command": "rm -f " + pq]]]

            var hooks = settings["hooks"] as? [String: Any] ?? [:]
            // Entries under `key` that are NOT ours, so a user's own hooks
            // survive. These four keys used to be ASSIGNED outright, which
            // deleted the question hooks above at every single session start —
            // seeded once by a coding task, gone by the next boot.
            func othersUnder(_ key: String) -> [[String: Any]] {
                (hooks[key] as? [[String: Any]] ?? []).filter { entry in
                    guard let data = try? JSONSerialization.data(withJSONObject: entry),
                          let text = String(data: data, encoding: .utf8) else { return true }
                    return !text.contains(hookScript) && !text.contains("/.bromure/pq-")
                }
            }
            hooks["SessionStart"] = hookCmd("start") + othersUnder("SessionStart")
            // `policy`: notes about actions the workspace's policy refused
            // (PolicySteering), read right after the tool call that hit them.
            hooks["UserPromptSubmit"] = hookCmd("working") + hookCmd("policy") + othersUnder("UserPromptSubmit")
            hooks["PreToolUse"] = hookCmd("working") + [pqPre] + othersUnder("PreToolUse")
            hooks["PostToolUse"] = hookCmd("policy") + [pqPost] + othersUnder("PostToolUse")
            // Stop drains them too: a note written after the blocked tool's
            // PostToolUse ran would otherwise wait for the next message. One
            // `stop` command (the hooks of an event run in parallel): it
            // reports `done` only when no note kept the turn going.
            hooks["Stop"] = hookCmd("stop") + [pqStop] + othersUnder("Stop")
            hooks["Notification"] = hookCmd("needsInput") + othersUnder("Notification")
            // A turn the API refused (auth, quota, overload) fires StopFailure,
            // not Stop: without it the tab sat "working" forever. A refused
            // turn is the user's to fix — needs you. (Grok runs these hooks
            // too and has the same event.)
            hooks["StopFailure"] = hookCmd("needsInput") + othersUnder("StopFailure")
            settings["hooks"] = hooks

            let data = try JSONSerialization.data(withJSONObject: settings,
                                                  options: [.prettyPrinted, .sortedKeys])
            try data.write(to: claudeSettingsURL, options: .atomic)
            try? fm.setAttributes([.posixPermissions: NSNumber(value: 0o600)],
                                  ofItemAtPath: claudeSettingsURL.path)
            // Recorded once settings.json holds what it describes.
            ClaudeShip.writeOwnedOverrides(ship.owned, reclaimed: reclaim ?? applied, in: claudeDir)
            ClaudePermissionMode.writeRecord(seededMode.owned, in: claudeDir)

            // Pre-approve the session's ANTHROPIC_API_KEY in ~/.claude.json
            // (customApiKeyResponses stores the key's last-20 suffix) so the
            // "use this API key from your environment?" prompt never blocks a
            // first launch or a cloned workspace, whose per-profile bogus key
            // differs from the approval the base's home carries. Guest-side
            // twin for the ext4 model: agentd's _approve_claude_api_key.
            let envKey = tokenPlan?.fakeForAnthropic()
                ?? tokenPlan?.claudeSubscriptionBogusKey
            if let envKey, !envKey.isEmpty {
                let claudeJSONURL = home.appendingPathComponent(".claude.json")
                var cfg: [String: Any] = [:]
                if let data = try? Data(contentsOf: claudeJSONURL),
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    cfg = json
                }
                var responses = cfg["customApiKeyResponses"] as? [String: Any] ?? [:]
                var approved = responses["approved"] as? [String] ?? []
                let suffix = String(envKey.suffix(20))
                if !approved.contains(suffix) {
                    approved.append(suffix)
                    responses["approved"] = approved
                    cfg["customApiKeyResponses"] = responses
                    if let out = try? JSONSerialization.data(
                        withJSONObject: cfg, options: [.prettyPrinted, .sortedKeys]) {
                        try? out.write(to: claudeJSONURL, options: .atomic)
                    }
                }
            }
        }
        // Claude with its account features: the OAuth stand-in the proxy
        // turns into the real login (see ClaudeStandIn). Written in both
        // modes; with the mode off, taken back — only when it's ours.
        let claudeCredsURL = home.appendingPathComponent(".claude", isDirectory: true)
            .appendingPathComponent(".credentials.json")
        if let creds = tokenPlan?.claudeOAuthStandIn {
            try? fm.createDirectory(at: claudeCredsURL.deletingLastPathComponent(),
                                    withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: NSNumber(value: 0o700)])
            try? creds.write(to: claudeCredsURL, options: .atomic)
            try? fm.setAttributes([.posixPermissions: NSNumber(value: 0o600)],
                                  ofItemAtPath: claudeCredsURL.path)
        } else if !seedMode, let data = try? Data(contentsOf: claudeCredsURL),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  obj["_bromureManaged"] as? Bool == true {
            try? fm.removeItem(at: claudeCredsURL)
        }
        do {
            // The reporter script the hooks call (idempotent overwrite).
            // Written in BOTH modes — it's a plain managed file, no merge.
            // Written for EVERY profile, not just the hook-driven agents:
            // Claude's hooks and Kimi's `[[hooks]]` (see the kimi.toml block
            // SessionDisk stages) are the accurate per-tab reporters, but the
            // worktree launcher also calls it on any agent's exit, so a
            // codex/grok tab's dot settles too.
            let bromureDir = home.appendingPathComponent(".bromure", isDirectory: true)
            try? fm.createDirectory(at: bromureDir, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: NSNumber(value: 0o755)])
            let statusScript = #"""
            #!/bin/sh
            # Bromure Claude-hook status reporter → per-tab sidebar dot.
            # $1 = working|done|idle|needsInput (idle: at its prompt, no turn ended).
            # `handin`: a board task's agent handing its task to review, run by
            # the agent itself as its last action -- never by a hook. Reported
            # as a `done` with a `handin` line: a plain `done` is only a turn's
            # end (a provider crash ends one too) and hands no task in.
            # $2 = optional tmux pane. Claude/Kimi hooks run inside the tab's
            # pane, so $TMUX_PANE is set and $2 is omitted; omp's hook passes
            # $TMUX_PANE explicitly (its pi.exec may not inherit the env).
            # Either way the pane resolves this tab's window index — reported in
            # the filename so each tab's dot is independent.
            # `policy` (Claude's PostToolUse / UserPromptSubmit / Stop): hand the model
            # the notes the host left for this tab when the workspace's policy
            # blocked something it did (PolicySteering), as the hook's
            # additionalContext. The notes are in the host's read-only meta
            # share, never a guest folder: a Stop note keeps the turn going, so
            # one any guest process could write would be a prompt nobody typed.
            # Each is claimed by an exclusive marker, so two hooks firing at
            # once never hand over the same one.
            # `stop` (Claude's one Stop hook): a turn that ends with notes
            # owed is kept going with them (`decision: block`), and then it has
            # NOT ended: reporting `done` too would let the host type a held
            # notice and finish a task while the agent works on. Claude runs a
            # Stop event's hooks in parallel, so the drain and the report are
            # one command. A `done` run for a Stop event does the same, and a
            # `policy` one leaves the notes to it: a settings file seeded before
            # (Claude since turned off, Grok still loading it) lists both.
            stop_json=""
            stop_event='"hook_\{0,1\}[eE]vent_\{0,1\}[nN]ame"[[:space:]]*:[[:space:]]*"Stop"'
            if [ "${1:-}" = stop ] || [ "${1:-}" = done ]; then
              if [ ! -t 0 ]; then stop_json=$(cat 2>/dev/null); fi
              stop_read=1
              if [ "$1" = stop ] || printf '%s' "$stop_json" | grep -q "$stop_event"; then
                kept=$(printf '%s' "$stop_json" | BROMURE_STOP_DRAIN=1 sh "$0" policy)
                rc=$?
                if [ -n "$kept" ]; then printf '%s\n' "$kept"; exit 0; fi
                # 3: a note is owed but couldn't be checked or claimed here
                # (the sandbox can't read the mount table, the home isn't
                # writable). Not "the turn ended": done would let the host
                # type a held notice and finish the task over an undelivered
                # note — the tab says it needs you instead.
                if [ "$rc" = 3 ]; then undelivered=1; else drained=1; fi
              fi
              if [ -n "${undelivered:-}" ]; then set -- needsInput "${2:-}"; else set -- done "${2:-}"; fi
            fi
            # A hand-in: no hook's event on stdin to read (the agent's shell
            # may hold a pipe nobody closes), no note to drain.
            handin=""
            if [ "${1:-}" = handin ]; then handin=1; set -- done "${2:-}"; fi
            if [ "${1:-}" = policy ]; then
              pol_json=""
              if [ ! -t 0 ]; then pol_json=$(cat 2>/dev/null); fi
              if [ -z "${BROMURE_STOP_DRAIN:-}" ] && printf '%s' "$pol_json" | grep -q "$stop_event"; then exit 0; fi
              [ -n "${TMUX_PANE:-}" ] || exit 0
              idx=$(tmux display-message -p -t "$TMUX_PANE" '#{window_index}' 2>/dev/null)
              [ -n "$idx" ] || exit 0
              set -- /mnt/bromure-meta/policy-notes/w"$idx"-*.note
              [ -e "$1" ] || exit 0
              printf '%s' "$pol_json" | python3 -I -c '
            import json, os, stat, sys
            event = "PostToolUse"
            try:
                e = json.load(sys.stdin)
                event = e.get("hook_event_name") or e.get("hookEventName") or event
            except Exception:
                pass
            # The host share itself, not something mounted over it (outside the
            # strict sandbox the guest has sudo, and a bind mount would stack a
            # guest folder on the path): the mount covering the notes must be
            # the read-only virtiofs export, and each note must be on it.
            share = "/mnt/bromure-meta"
            def procfs(fd):
                # The table is procfs itself, not a file bound over it.
                if not sys.platform.startswith("linux"):
                    return True
                import ctypes
                buf = ctypes.create_string_buffer(256)
                if ctypes.CDLL(None, use_errno=True).fstatfs(fd, buf) != 0:
                    return False
                return int.from_bytes(buf.raw[:ctypes.sizeof(ctypes.c_long)], sys.byteorder) == 0x9FA0
            def owed():
                # A note is here and cannot be handed over from this pane.
                sys.exit(3 if os.environ.get("BROMURE_STOP_DRAIN") else 0)
            dev = None
            try:
                table = open("/proc/self/mountinfo")
            except OSError:
                owed()
            try:
                with table as h:
                    if not procfs(h.fileno()):
                        raise OSError("not procfs")
                    for line in h:
                        a, _, b = line.partition(" - ")
                        a, b = a.split(), b.split()
                        mp = a[4].replace("\\040", " ")
                        if mp == share or share.startswith(mp.rstrip("/") + "/"):
                            ok = (mp == share and a[3] == "/" and "ro" in a[5].split(",")
                                  and b[:2] == ["virtiofs", "bromure-meta"])
                            major, minor = a[2].split(":")
                            dev = os.makedev(int(major), int(minor)) if ok else None
                        elif mp.startswith(share + "/"):
                            dev = None
            except (OSError, ValueError, IndexError):
                dev = None
            if dev is None:
                # Notes are here (the shell saw them) but the share cannot be
                # vouched for: owed, not drained (Finding CWE-670, "A mount
                # check that cannot validate the share reports done and drops
                # the owed-note hold").
                owed()
            claims = os.path.join(os.path.expanduser("~"), ".bromure", "policy-claims")
            try:
                os.makedirs(claims, mode=0o700, exist_ok=True)
            except OSError:
                owed()
            notes = []
            stuck = False
            for f in sorted(sys.argv[1:]):
                # Checked and read through one descriptor, so nothing can swap
                # the file in between.
                try:
                    nfd = os.open(f, os.O_RDONLY | os.O_NOFOLLOW)
                except OSError:
                    continue
                with os.fdopen(nfd) as h:
                    st = os.fstat(nfd)
                    if not stat.S_ISREG(st.st_mode) or st.st_dev != dev:
                        continue
                    try:
                        cfd = os.open(os.path.join(claims, os.path.basename(f)),
                                      os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
                    except FileExistsError:
                        continue            # handed over already
                    except OSError:
                        stuck = True        # cannot claim it: still owed
                        continue
                    os.close(cfd)
                    try:
                        notes.append(h.read().strip())
                    except (OSError, ValueError):
                        pass
            # Forget the claims on notes the host has since dropped.
            try:
                live = set(os.listdir(os.path.dirname(sys.argv[1])))
                for n in os.listdir(claims):
                    if n not in live:
                        os.unlink(os.path.join(claims, n))
            except OSError:
                pass
            if stuck and not notes:
                owed()
            if notes and event == "Stop":
                # The turn ended on the blocked action, before the note was
                # written: keep the turn going with the note, rather than
                # holding it until the next message.
                print(json.dumps({"decision": "block", "reason": "\n".join(notes)}))
            elif notes:
                print(json.dumps({"hookSpecificOutput": {"hookEventName": event,
                                                         "additionalContext": "\n".join(notes)}}))
            ' "$@"
              exit $?
            fi
            d=/mnt/bromure-outbox
            [ -d "$d" ] || exit 0
            # The host's folder for these reports: under an OpenShell sandbox
            # the hook may write there and nowhere else in the outbox. A host
            # that didn't make it reads them from the outbox itself.
            [ -d "$d/agent" ] && d="$d/agent"
            # No pane → bail. An empty -t target resolves to the ACTIVE window,
            # which stamps this signal onto whatever tab the user is looking at
            # (a task's "done" once killed the plan interview).
            pane="${2:-${TMUX_PANE:-}}"
            [ -n "$pane" ] || exit 0
            idx=$(tmux display-message -p -t "$pane" '#{window_index}' 2>/dev/null)
            [ -n "$idx" ] || exit 0
            signal="${1:-}"
            # Claude hands the hook its JSON on stdin. Read it once: it names
            # the transcript file (kept per tab, below) and, for a
            # Notification, WHICH notification. Not a terminal → nothing to read.
            hook_json=""
            if [ -n "${stop_read:-}" ]; then hook_json=$stop_json
            elif [ -z "$handin" ] && [ ! -t 0 ]; then hook_json=$(cat 2>/dev/null); fi
            # Only real prompt/stop events. Never block agent progress on a
            # missing helper, slow checkout or unsupported repository.
            turns=/mnt/bromure-meta/turn-checkpoints.py
            if [ -r "$turns" ] && [ -n "$hook_json" ]; then
              case "$signal" in
                working|done)
                  if printf '%s' "$hook_json" | grep -Eq '"hook_event_name"|"hookEventName"' && \
                     printf '%s' "$hook_json" | grep -Eq '"(UserPromptSubmit|Stop)"'; then
                    printf '%s' "$hook_json" | timeout -k 1 4 python3 "$turns" hook >/dev/null 2>&1 || true
                  fi ;;
              esac
            fi
            # Claude's Notification hook fires for more than questions: an
            # idle_prompt comes after the agent has merely sat at its prompt
            # for a while. Reporting that as "needs input" made every idle
            # agent look like it had a dialog up, and the host then held its
            # delegation notices indefinitely (that is the state it never
            # types over). Only a real prompt is needsInput; idle is "idle"
            # (done on the dot, but no turn ended: no run or task finishes);
            # anything else (auth_success, elicitation bookkeeping, quota
            # notices) says nothing about the turn.
            # Grok runs these same hooks (it loads ~/.claude/settings.json)
            # but spells the field notificationType; without it every grok
            # notification, idle included, read as a dialog.
            if [ "$signal" = "needsInput" ] && [ -n "$hook_json" ]; then
              ntype=$(printf '%s' "$hook_json" | sed -n 's/.*"notification_\{0,1\}[tT]ype"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)
              case "$ntype" in
                "") ;;
                permission_prompt|elicitation_dialog|elicitation_url_dialog|agent_needs_input) ;;
                idle_prompt) signal="idle" ;;   # at its prompt: no turn ended
                *) exit 0 ;;
              esac
            fi
            # A policy note owed to this tab that its Stop couldn't hand over
            # (see `stop`): until new activity or a Stop that drains, no
            # `done` for this tab — not the idle_prompt that follows a minute
            # later, not Grok's StopCancelled, not a typed one — or the host
            # finishes the task over the note.
            # Kept in the outbox, beside the status this run writes: the home
            # may be what couldn't be written (no claims folder).
            owed="$d/.policy-owed-$idx"
            if [ -n "${undelivered:-}" ]; then
              : > "$owed" 2>/dev/null
            elif [ -n "${drained:-}" ] || [ "$signal" = "working" ]; then
              rm -f "$owed" 2>/dev/null
            fi
            # The mark holds for a note not handed over yet: with none left for
            # this window (handed over, or pruned by the host), it goes. Window
            # indexes are reused -- a new tab numbered like a closed one isn't
            # owed that tab's note (Finding CWE-670, "Owed-note mark follows a
            # reused tmux window after the note is gone").
            if [ -e "$owed" ]; then
              left=""
              for n in /mnt/bromure-meta/policy-notes/w"$idx"-*.note; do
                if [ -e "$n" ] && [ ! -e "$HOME/.bromure/policy-claims/${n##*/}" ]; then left=1; break; fi
              done
              [ -n "$left" ] || rm -f "$owed" 2>/dev/null
            fi
            # An idle report too: the note is still owed, the tab needs you.
            if { [ "$signal" = "done" ] || [ "$signal" = "idle" ]; } && [ -e "$owed" ]; then signal="needsInput"; fi
            # The mark goes on new activity (a PreToolUse `working`), but the
            # note it held for may still be unread: a `done` that didn't drain
            # (StopCancelled, an Interrupt, a typed `done`) is no turn end
            # while a note for this tab sits unclaimed (Finding CWE-670,
            # "PreToolUse working clears an owed policy note, so a non-Stop
            # done finishes the task"). Notes are only written for tabs whose
            # hooks drain them (Claude's).
            if { [ "$signal" = "done" ] || [ "$signal" = "idle" ]; } && [ -z "${drained:-}" ]; then
              for n in /mnt/bromure-meta/policy-notes/w"$idx"-*.note; do
                [ -e "$n" ] || continue
                [ -e "$HOME/.bromure/policy-claims/${n##*/}" ] && continue
                signal="needsInput"; break
              done
            fi
            # Tool-call lineage: a PreToolUse also lands, as one JSON line, in
            # agent-tool-<idx>.jsonl — the call's id, tool, command and the
            # agent's pid, written BEFORE the tool runs. The host ties the
            # processes and network flows that follow to the call
            # (NetworkLineage). Every agent spells it its own way (Grok's
            # camelCase + a snake alias, Kimi's tool_call_id); python3
            # normalizes. Only on a PreToolUse — other events skip it cheaply.
            if [ -n "$hook_json" ] && printf '%s' "$hook_json" | grep -q '"hook_event_name"[[:space:]]*:[[:space:]]*"PreToolUse"'; then
              printf '%s' "$hook_json" | BROMURE_TOOL_OUT="$d/agent-tool-$idx.jsonl" BROMURE_HOOK_PPID="$PPID" \
                python3 -c '
            import json, os, sys, time
            try:
                e = json.load(sys.stdin)
            except Exception:
                sys.exit(0)
            def proc(pid, f):
                try:
                    return open("/proc/%d/%s" % (pid, f), "rb").read()
                except Exception:
                    return b""
            # The agent: the first ancestor that is not the shell running the hook.
            # The Hermes hook names its agent (the gateway running its tools).
            pid = int(os.environ.get("BROMURE_HOOK_AGENT_PID") or os.environ.get("BROMURE_HOOK_PPID") or 0)
            for _ in range(6):
                comm = proc(pid, "comm").decode(errors="replace").strip()
                if pid <= 1 or comm not in ("sh", "bash", "dash", "zsh"):
                    break
                stat = proc(pid, "stat").decode(errors="replace")
                pid = int(stat.rsplit(")", 1)[-1].split()[1]) if ")" in stat else 0
            raw = proc(pid, "cmdline").split(b"\0")
            argv = b" ".join(raw).decode(errors="replace").lower()
            names = ("claude", "codex", "kimi", "grok", "omp", "hermes", "muse")
            # The program first (bun /usr/bin/omp …): anywhere in argv, the
            # model of omp (--model anthropic/claude-…) read as Claude.
            progs = [os.path.basename(w.decode(errors="replace").lower()) for w in raw[:2]]
            agent = next((a for a in names if any(p == a or p.startswith(a + ".") for p in progs)), "") \
                or next((a for a in names if a in argv), "")
            if not agent:
                agent = "grok" if os.environ.get("GROK_HOOK_EVENT") else \
                    ("kimi" if str(e.get("client_type", "")).startswith("kimi") else "")
            inp = e.get("tool_input") or e.get("toolInput") or {}
            cmd = inp.get("command") if isinstance(inp, dict) else None
            if isinstance(cmd, list):
                cmd = " ".join(str(c) for c in cmd)
            line = {
                "agent": agent,
                "tool_use_id": e.get("tool_use_id") or e.get("toolUseId") or e.get("tool_call_id") or "",
                "tool": e.get("tool_name") or e.get("toolName") or "",
                "command": (cmd if isinstance(cmd, str) else json.dumps(inp, sort_keys=True))[:4000],
                "session_id": e.get("session_id") or e.get("sessionId") or "",
                "pid": pid,
                "ts": time.time(),
            }
            with open(os.environ["BROMURE_TOOL_OUT"], "a") as f:
                f.write(json.dumps(line, separators=(",", ":")) + "\n")
            ' 2>/dev/null || true
            fi
            # "start" (SessionStart) says nothing about the turn — it's only
            # here to record the transcript below before the first prompt.
            # Line 2: the conversation the hook is about. Codex runs its
            # hooks in its SHARED background server, which carries the
            # $TMUX_PANE of the tab that started it — a second Codex tab's
            # turns were stamped onto the first tab (shown "Working" while
            # idle). The host re-routes by this id.
            sid=""
            if [ -n "$hook_json" ]; then
              sid=$(printf '%s' "$hook_json" | sed -n 's/.*"session_\{0,1\}[iI]d"[[:space:]]*:[[:space:]]*"\([0-9A-Za-z_-]*\)".*/\1/p' 2>/dev/null | head -1)
            fi
            # Line 3, on a turn's end: the /ship watch the transcript shows
            # running ("ship #41", "ship <branch>"), or none ("ship") -- the
            # host keeps the Mac awake and the tab says so (ClaudeShip).
            ship=""
            if [ -n "${stop_read:-}" ] && [ -n "$hook_json" ] && [ -r "$HOME/.bromure/ship-watch.py" ]; then
              stp=$(printf '%s' "$hook_json" | sed -n 's/.*"transcript_path"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' 2>/dev/null | head -1)
              if [ -n "$stp" ] && [ -r "$stp" ]; then
                ship=$(python3 -I "$HOME/.bromure/ship-watch.py" "$stp" 2>/dev/null | head -1)
                ship="ship${ship:+ $ship}"
              fi
            fi
            if [ "$signal" != "start" ]; then
              # A hand-in is the task's one and only: its own file, named for
              # it alone (agent-status-<win>-handin-<nonce>.txt), never the
              # tab's replaceable one -- the next hook's report (omp's async
              # `working`, the turn's `done` while the host is slow) replaced
              # it unread and the task stayed In Progress (Finding CWE-362).
              hf=""
              [ -z "$handin" ] || hf="$d/agent-status-$idx-handin-$(date +%s%N 2>/dev/null)-$$.txt"
              # One file per tab, and the host collects it about every half
              # second: a report written before then replaces the last one
              # unread. A turn's end or a question the host hasn't collected
              # yet is let through first (bounded: Codex gives some hooks 3 s)
              # -- the agent's next report (a PreToolUse `working`, a
              # Notification) right after a `done` lost the done, and the
              # task never left In Progress.
              f="$d/agent-status-$idx.txt"
              [ -n "$hf" ] || case "$(head -c 16 "$f" 2>/dev/null)" in
                done*|needsInput*)
                  n=0
                  while [ -e "$f" ] && [ "$n" -lt 15 ]; do sleep 0.1; n=$((n + 1)); done ;;
              esac
              # Last line, on a done: the branch of the tab it ended in, read
              # from this pane now. The host finishes that branch's run or
              # task; asking the guest later by window index could read
              # another tab that took the index since (Finding CWE-362).
              wt=""
              if [ "$signal" = "done" ]; then
                wt=$(tmux display-message -p -t "$pane" '#{@worktree}' 2>/dev/null)
                case "$wt" in wt/*[!A-Za-z0-9._/@+-]*|wt/) wt="" ;; wt/*) ;; *) wt="" ;; esac
              fi
              # And a hand-in says so (a note still owed made it needsInput: not one).
              { printf '%s\n%s' "$signal" "$sid"; [ -z "$ship" ] || printf '\n%s' "$ship"
                [ -z "$wt" ] || printf '\nworktree %s' "$wt"
                [ -z "$hf" ] || printf '\nhandin'; } > "$d/.agent-status-$idx-$$.tmp" 2>/dev/null \
                && mv -f "$d/.agent-status-$idx-$$.tmp" "${hf:-$f}" 2>/dev/null || true
            fi
            # Remember the transcript per tab: the host then reads THIS
            # agent's transcript even when another agent in the same folder
            # (a delegate) writes newer files there. SessionStart records it
            # as the agent starts — before its first prompt, while the file
            # doesn't exist yet — and again on a /clear or a resume. Line 2 = the pane and boot it was
            # written from: window indices get reused (a closed last tab, a
            # fresh boot), and the next tab at this index must not inherit
            # the record — readers drop it when those don't match.
            if [ -n "$hook_json" ]; then
              tp=$(printf '%s' "$hook_json" | sed -n 's/.*"transcript_path"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' 2>/dev/null | head -1)
              if [ -n "$tp" ]; then
                boot=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)
                printf '%s\n%s %s\n' "$tp" "$pane" "$boot" > "$HOME/.bromure/.transcript-$idx.tmp" 2>/dev/null \
                  && mv -f "$HOME/.bromure/.transcript-$idx.tmp" "$HOME/.bromure/transcript-$idx.path" 2>/dev/null || true
              fi
            fi
            exit 0
            """#
            let scriptURL = bromureDir.appendingPathComponent("agent-status.sh")
            try? statusScript.write(to: scriptURL, atomically: true, encoding: .utf8)
            try? fm.setAttributes([.posixPermissions: NSNumber(value: 0o755)],
                                  ofItemAtPath: scriptURL.path)
            // What it runs at a turn's end: the /ship watch the transcript
            // shows (ClaudeShip.scannerScript).
            let shipURL = bromureDir.appendingPathComponent("ship-watch.py")
            try? ClaudeShip.scannerScript.write(to: shipURL, atomically: true, encoding: .utf8)
            try? fm.setAttributes([.posixPermissions: NSNumber(value: 0o755)],
                                  ofItemAtPath: shipURL.path)
        }
        do {
            // omp (Oh My Pi) turn-status hook. omp is provider-agnostic, so the
            // host's MITM traffic heuristic can't see its LLM calls (z.ai,
            // Ollama, custom endpoints…) — its own turn hooks are the only
            // reliable per-tab "thinking" signal. This module maps them to the
            // same agent-status.sh reporter Claude/Kimi call. omp auto-discovers
            // a bare `.ts` dropped in ~/.omp/agent/hooks/. Written for every
            // profile (inert when omp never runs), like agent-status.sh above;
            // seeded on the ext4 path too (any file under `home` lands in the
            // seed via finalizeHomeSeed).
            let ompHooksDir = home
                .appendingPathComponent(".omp/agent/hooks", isDirectory: true)
            try? fm.createDirectory(at: ompHooksDir, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: NSNumber(value: 0o755)])
            let ompHook = #"""
            // Bromure Agentic Coding — omp turn-status reporter (managed; do not edit).
            //
            // Maps omp's turn hooks to ~/.bromure/agent-status.sh so the sidebar
            // shows a live "thinking" dot for omp on ANY provider — the MITM
            // traffic heuristic can't, since omp may talk to z.ai/Ollama/custom
            // (hosts it never sees). Loaded explicitly via `--hook` (verified:
            // omp does NOT auto-discover ~/.omp/agent/hooks in this version).
            //
            // TMUX + TMUX_PANE are read from this hook's OWN process env (omp
            // runs inside the tab's tmux pane, so both are set) and baked into
            // the exec, so the reporter resolves THIS tab AND can reach the tmux
            // server even if pi.exec doesn't forward the environment.
            import type { HookAPI } from "@oh-my-pi/pi-coding-agent";

            export default function bromureStatus(pi: HookAPI): void {
              const env = (typeof process !== "undefined" && process.env) ? process.env : {};
              const tmux = env.TMUX || "";
              const pane = env.TMUX_PANE || "";
              // The session's own file and id, Claude-hook shaped, so
              // agent-status.sh records which transcript THIS tab writes
              // (two omp sessions in one folder never read each other's) and
              // the host learns the id it resumes with `--resume <id>`.
              const sessionJSON = (ctx: any): string => {
                try {
                  const sm = ctx?.sessionManager;
                  const file = sm?.getSessionFile?.() ?? "";
                  const id = sm?.getSessionId?.() ?? "";
                  if (!file && !id) return "";
                  return JSON.stringify({ hook_event_name: "SessionStart", session_id: id, transcript_path: file });
                } catch {
                  return "";
                }
              };
              // One report at a time, in the order they happened: run at
              // once, a turn that failed right away could end with its
              // "working" written over its "done", and the tab stayed busy.
              let last: Promise<unknown> = Promise.resolve();
              const run = (cmd: string): void => {
                // status reporting must never break a turn
                last = last.then(() => pi.exec("sh", ["-c", cmd])).catch(() => {});
              };
              const report = (state: string, ctx?: any): void => {
                if (!pane) return;
                const json = ctx ? sessionJSON(ctx) : "";
                const feed = json ? "echo " + Buffer.from(json).toString("base64") + " | base64 -d | " : "";
                const cmd = feed + "TMUX='" + tmux + "' TMUX_PANE='" + pane +
                  "' /home/ubuntu/.bromure/agent-status.sh '" + state + "'";
                run(cmd);
              };
              pi.on("session_start", (_event: any, ctx: any) => { report("start", ctx); });
              // agent_start / agent_end bracket the whole run of one prompt.
              // turn_end fires after EVERY model step — including the one
              // that only asks for a tool — so it read "done" while the tool
              // ran (verified on omp 18.2.8).
              pi.on("agent_start", (_event: any, ctx: any) => { report("working", ctx); });
              // The call itself, Claude-hook shaped, for the tool-call lineage
              // line agent-status.sh writes (agent-tool-<win>.jsonl).
              pi.on("tool_call", (event: any) => {
                if (!pane) return;
                const payload = JSON.stringify({
                  hook_event_name: "PreToolUse",
                  tool_name: event?.toolName ?? event?.name ?? "",
                  tool_use_id: event?.toolCallId ?? event?.id ?? "",
                  tool_input: event?.input ?? event?.args ?? event?.arguments ?? {},
                  session_id: event?.sessionId ?? "",
                });
                const b64 = Buffer.from(payload).toString("base64");
                const cmd = "echo " + b64 + " | base64 -d | TMUX='" + tmux + "' TMUX_PANE='" + pane +
                  "' /home/ubuntu/.bromure/agent-status.sh working";
                run(cmd);
              });
              pi.on("agent_end", () => { report("done"); });
              // Waited for: omp exits once this returns.
              pi.on("session_shutdown", async () => { report("done"); await last; });
            }
            """#
            let ompHookURL = ompHooksDir.appendingPathComponent("agent-status.ts")
            try? ompHook.write(to: ompHookURL, atomically: true, encoding: .utf8)
            try? fm.setAttributes([.posixPermissions: NSNumber(value: 0o644)],
                                  ofItemAtPath: ompHookURL.path)
        }
        do {
            // Hermes's status hook + transcript mirror (see
            // `Profile.hermesHookScript`), registered in ~/.hermes/config.yaml
            // by the bashrc. Written for every profile, inert where Hermes
            // never runs, like agent-status.sh beside it.
            let bromureDir = home.appendingPathComponent(".bromure", isDirectory: true)
            try? fm.createDirectory(at: bromureDir, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: NSNumber(value: 0o755)])
            let url = bromureDir.appendingPathComponent("hermes-hook.py")
            try? Profile.hermesHookScript.write(to: url, atomically: true, encoding: .utf8)
            try? fm.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: url.path)
        }
        do {
            // Muse Code's status hooks + transcript mirror (`Profile
            // .museHookScript`), as the plugin the bashrc's `muse` wrapper
            // installs and approves. Written for every profile, inert where
            // Muse never runs.
            let bromureDir = home.appendingPathComponent(".bromure", isDirectory: true)
            let url = bromureDir.appendingPathComponent("muse-hook.py")
            try? Profile.museHookScript.write(to: url, atomically: true, encoding: .utf8)
            try? fm.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: url.path)
            let plugin = bromureDir.appendingPathComponent("muse-plugin", isDirectory: true)
            for (rel, text) in Profile.musePluginFiles {
                let f = plugin.appendingPathComponent(rel)
                try? fm.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: NSNumber(value: 0o755)])
                try? text.write(to: f, atomically: true, encoding: .utf8)
                try? fm.setAttributes([.posixPermissions: NSNumber(value: rel.hasSuffix(".sh") ? 0o755 : 0o644)],
                                      ofItemAtPath: f.path)
            }
        }
        do {
            // Grok's turn-end hooks it has and Claude Code doesn't. A turn
            // the user cancels (Ctrl+C / Esc) fires `StopCancelled` INSTEAD
            // of `Stop` (Grok ≥ 1.0.46), so the tab read "working" until
            // Grok's idle_prompt notification a minute or more later — and
            // the composer held every message that long. These can't live in
            // ~/.claude/settings.json (where Grok picks up the shared hooks):
            // Claude Code rejects hook events it doesn't know. Grok's own
            // global hooks dir is always trusted. Written for every profile,
            // inert where Grok never runs.
            let grokHooksDir = home.appendingPathComponent(".grok/hooks", isDirectory: true)
            try? fm.createDirectory(at: grokHooksDir, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: NSNumber(value: 0o755)])
            let grokHooks = Self.grokStatusHooksJSON
            let url = grokHooksDir.appendingPathComponent("bromure-status.json")
            try? grokHooks.write(to: url, atomically: true, encoding: .utf8)
            try? fm.setAttributes([.posixPermissions: NSNumber(value: 0o644)], ofItemAtPath: url.path)
        }

        // ~/.docker/config.json — Docker stores per-registry HTTP Basic
        // creds here as `auths.<key>.auth = base64("<user>:<password>")`.
        // We write FAKE base64 strings; the proxy substitutes the real
        // values on the wire when the request hits the matching
        // registry host.
        //
        // To coexist with `docker login` run from inside the VM, our
        // file carries a sentinel top-level key that Docker ignores.
        // Cleanup only deletes a previously-managed file (sentinel
        // present); a hand-managed config.json is left alone.
        let dockerDir = home.appendingPathComponent(".docker", isDirectory: true)
        let dockerConfigURL = dockerDir.appendingPathComponent("config.json")
        let usableRegs = profile.dockerRegistries.filter { $0.isUsable }
        let bromureSentinel = "_bromureManaged"
        // Only the FAKE base64 auth is ever written; a registry without a
        // plan entry is skipped, never written with the real
        // `base64("<user>:<password>")`. Keeping a real credential out of the
        // guest-visible home is the boundary guarantee — for virtiofs this
        // file is the live home. Every production caller passes a plan whose
        // coverage over usable regs is total.
        var dockerAuths: [String: [String: String]] = [:]
        for reg in usableRegs {
            guard let fake = tokenPlan?.fakeForDockerRegistry(
                host: reg.host, username: reg.username) else { continue }
            dockerAuths[Self.dockerConfigKey(for: reg.host)] = ["auth": fake]
        }
        if !dockerAuths.isEmpty {
            try fm.createDirectory(at: dockerDir, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: NSNumber(value: 0o700)])
            let payload: [String: Any] = [
                bromureSentinel: "Managed by Bromure Agentic Coding.",
                "auths": dockerAuths,
            ]
            let data = try JSONSerialization.data(
                withJSONObject: payload,
                options: [.prettyPrinted, .sortedKeys])
            try data.write(to: dockerConfigURL, options: .atomic)
            try fm.setAttributes([.posixPermissions: NSNumber(value: 0o600)],
                                 ofItemAtPath: dockerConfigURL.path)
        } else if let data = try? Data(contentsOf: dockerConfigURL),
                  let json = try? JSONSerialization.jsonObject(with: data),
                  let dict = json as? [String: Any],
                  dict[bromureSentinel] != nil {
            // No fake to write (creds cleared, or no plan) — drop a file we
            // previously managed so a stale credential can't linger.
            try? fm.removeItem(at: dockerConfigURL)
        }

        // Migrate legacy SSH keys: profiles/<id>/ssh → home/.ssh. Host-dir
        // move — meaningless (and destructive) against a seed staging dir,
        // so virtiofs mode only. Seed mode ships the public key explicitly
        // (writeHomeSeedFiles) and tombstones the private key in the
        // manifest instead.
        if !seedMode {
            let legacySSH = sshDirectory(for: profile)
            let newSSH = home.appendingPathComponent(".ssh", isDirectory: true)
            if fm.fileExists(atPath: legacySSH.path) && !fm.fileExists(atPath: newSSH.path) {
                try fm.moveItem(at: legacySSH, to: newSSH)
            }

            // Enforce the no-private-key-in-the-VM rule: any private key
            // file Bromure may have written here in the past is removed
            // every launch. The agent-forwarded key (held only on host)
            // takes over via SSH_AUTH_SOCK.
            let privateKeyFile = newSSH.appendingPathComponent("id_ed25519")
            try? fm.removeItem(at: privateKeyFile)
        }
    }

    // MARK: - Home seed (ext4 home model)
    //
    // For `.ext4`-model profiles the host can't write /home/ubuntu directly
    // (it lives inside home.img). Instead each launch stages the SAME
    // managed files under `<meta-share>/home-seed/`:
    //
    //   home-seed/
    //     files/<relpath>              payloads, mirroring $HOME layout
    //     manifest.tsv                 how to apply each entry (below)
    //     claude-settings.spec.json    inputs for the guest-side settings merge
    //
    // manifest.tsv — one entry per line, tab-separated:
    //   D <perms> <relpath>            mkdir -p with perms
    //   o <perms> <relpath>            copy from files/, always overwrite
    //   m <perms> <relpath>            copy from files/ only if missing
    //   d -      <relpath>             delete
    //   p -      <relpath> <prefix>    delete if file starts with <prefix>
    //   j -      <relpath> <key>       delete if JSON object has top-level <key>
    //
    // The guest agent (bromure-agentd.py, apply_home_seed) executes it at
    // boot before the tmux session starts, and again whenever
    // seed.generation bumps (live credential/env refresh).

    /// Sentinel prefix shared by every "ours, safe to delete" text config.
    static let managedSentinel = "# Managed by Bromure Agentic Coding."

    /// Relpaths applied create-if-missing instead of overwrite.
    private static let seedIfMissing: Set<String> = [".bashrc.local"]
    /// Relpaths chmod 600 (everything else is 644).
    private static let seed600: Set<String> = [
        ".git-credentials", ".kube/config", ".config/doctl/config.yaml",
        ".aws/config", ".docker/config.json", ".config/gh/hosts.yml",
        ".config/glab-cli/config.yml", ".codex/auth.json", ".grok/auth.json",
        ".kimi-code/credentials/kimi-code.json", ".claude/.credentials.json",
        Profile.hermesNousSidecar,
    ]
    /// Relpaths chmod 755 (scripts).
    private static let seed755: Set<String> = [".bromure/agent-status.sh", ".bromure/hermes-hook.py",
                                                     ".bromure/muse-hook.py", ".bromure/ship-watch.py"]
    /// Directories created 0700 (everything else 0755).
    private static let seedDir700: Set<String> = [
        ".kube", ".aws", ".claude", ".docker", ".ssh", ".codex", ".grok",
        ".kimi-code", ".kimi-code/credentials", ".hermes",
    ]

    /// Stage the managed dotfiles into `<seedDir>/files`. Clears previous
    /// seed contents in place (never removes `seedDir` itself — same
    /// virtiofs inode-preservation rule as the meta share it lives in).
    /// Call `finalizeHomeSeed` after any extra files (codex/grok auth
    /// seeds) have been added, to emit the manifest + merge spec.
    public func writeHomeSeedFiles(for profile: Profile,
                                   into seedDir: URL,
                                   terminalDefaults: TerminalAppDefaults,
                                   tokenPlan: SessionTokenPlan? = nil,
                                   kubeconfigYAML: String? = nil) throws {
        try fm.createDirectory(at: seedDir, withIntermediateDirectories: true)
        if let entries = try? fm.contentsOfDirectory(at: seedDir,
                                                     includingPropertiesForKeys: nil) {
            for entry in entries { try? fm.removeItem(at: entry) }
        }
        let files = seedDir.appendingPathComponent("files", isDirectory: true)
        try fm.createDirectory(at: files, withIntermediateDirectories: true)
        try populateManagedHome(in: files, profile: profile,
                                tokenPlan: tokenPlan,
                                kubeconfigYAML: kubeconfigYAML,
                                seedMode: true)

        // Public half of the profile's generated SSH key, for the user's
        // reference (`cat ~/.ssh/id_ed25519.pub`). The private half never
        // enters the VM — signing goes through the vsock-bridged agent.
        if let pub = profile.sshPublicKey, !pub.isEmpty {
            let sshDir = files.appendingPathComponent(".ssh", isDirectory: true)
            try fm.createDirectory(at: sshDir, withIntermediateDirectories: true)
            try (pub.hasSuffix("\n") ? pub : pub + "\n").write(
                to: sshDir.appendingPathComponent("id_ed25519.pub"),
                atomically: true, encoding: .utf8)
        }
    }

    /// Emit `manifest.tsv` + `claude-settings.spec.json` for the staged
    /// seed. Walks `files/` so late additions (codex/grok auth seeds) are
    /// picked up; then appends the cleanup entries for the conditional
    /// files that were NOT generated this launch (mirroring the
    /// delete-if-managed logic of the virtiofs path).
    /// `anthropicEnvKey` — the exact ANTHROPIC_API_KEY this session exports
    /// (token-mode fake or subscription bogus). Its last-20 suffix rides in
    /// the spec so the guest pre-approves it in ~/.claude.json
    /// (customApiKeyResponses) — otherwise Claude's "use this API key from
    /// your environment?" prompt blocks first launches and cloned
    /// workspaces (whose per-profile bogus key differs from the approval
    /// the base workspace's home carries).
    public func finalizeHomeSeed(for profile: Profile, seedDir: URL,
                                 anthropicEnvKey: String? = nil,
                                 bedrockBearerFake: String? = nil) throws {
        let files = seedDir.appendingPathComponent("files", isDirectory: true)
        let importedPaths = Set(profile.importedConfigFiles.map(\.path))
        var dirLines: [String] = []
        var fileLines: [String] = []
        var present: Set<String> = []

        let keys: [URLResourceKey] = [.isDirectoryKey]
        if let walker = fm.enumerator(at: files, includingPropertiesForKeys: keys,
                                      options: [], errorHandler: nil) {
            let rootPath = files.standardizedFileURL.path
            for case let url as URL in walker {
                let full = url.standardizedFileURL.path
                guard full.hasPrefix(rootPath + "/") else { continue }
                let rel = String(full.dropFirst(rootPath.count + 1))
                let isDir = (try? url.resourceValues(forKeys: Set(keys)))?.isDirectory ?? false
                if isDir {
                    let perms = Self.seedDir700.contains(rel) ? "700" : "755"
                    dirLines.append("D\t\(perms)\t\(rel)")
                } else {
                    present.insert(rel)
                    // Imported config is seeded once; everything else is
                    // managed and rewritten every launch. `.gitconfig` and
                    // `.npmrc` are excluded because they carry a managed block
                    // (identity, npm prefix) that must stay current.
                    let seedOnce = Self.seedIfMissing.contains(rel)
                        || (rel != ".gitconfig" && rel != ".npmrc"
                            && importedPaths.contains(rel))
                    let mode = seedOnce ? "m" : "o"
                    let perms = Self.seed600.contains(rel) ? "600"
                        : Self.seed755.contains(rel) ? "755" : "644"
                    fileLines.append("\(mode)\t\(perms)\t\(rel)")
                }
            }
        }

        // Unconditional sweeps, mirroring the virtiofs path.
        var cleanupLines: [String] = [
            "d\t-\t.xinitrc",
            "d\t-\t.bromure-tab-agent.sh",
            "d\t-\t.ssh/id_ed25519",
            // ~/.aws/credentials is nuked whenever it's ours — we never
            // want a stale secret left behind (see populateManagedHome).
            "p\t-\t.aws/credentials\t\(Self.managedSentinel)",
        ]
        // Conditional cleanups: only when the file was NOT staged this
        // launch (the user cleared the creds / config that produced it).
        if !present.contains(".git-credentials") {
            cleanupLines.append("d\t-\t.git-credentials")
        }
        if !present.contains(".gitconfig") {
            cleanupLines.append("p\t-\t.gitconfig\t\(Self.managedSentinel)")
        }
        if !present.contains(".aws/config") {
            cleanupLines.append("p\t-\t.aws/config\t\(Self.managedSentinel)")
        }
        if !present.contains(".docker/config.json") {
            cleanupLines.append("j\t-\t.docker/config.json\t_bromureManaged")
        }
        // Hermes's Nous stand-ins, once Hermes is off Nous Portal.
        if !present.contains(Profile.hermesNousSidecar) {
            cleanupLines.append("d\t-\t\(Profile.hermesNousSidecar)")
        }
        // Claude's OAuth stand-in, when account features are off again.
        if !present.contains(".claude/.credentials.json") {
            cleanupLines.append("j\t-\t.claude/.credentials.json\t_bromureManaged")
        }

        let manifest = (dirLines.sorted() + fileLines.sorted() + cleanupLines)
            .joined(separator: "\n") + "\n"
        try manifest.write(to: seedDir.appendingPathComponent("manifest.tsv"),
                           atomically: true, encoding: .utf8)

        // Inputs for the guest-side ~/.claude/settings.json merge — the
        // one managed file that must be reconciled with the guest's
        // current content rather than overwritten. Mirrors the virtiofs
        // branch of populateManagedHome; the python side lives in
        // bromure-agentd.py (_seed_claude_settings).
        let usesClaude = profile.tool == .claude
            || profile.additionalTools.contains { $0.tool == .claude }
        var spec: [String: Any] = ["usesClaude": usesClaude]
        // Claude Code's first-run wizard asks for a text style: the guest
        // answers with the host's appearance (and marks onboarding done) so a
        // session opens on the conversation — agentd `_preonboard`.
        spec["claudeTheme"] = Self.claudeThemeForHostAppearance()
        if usesClaude, let key = anthropicEnvKey, !key.isEmpty {
            // Claude Code stores approvals as the key's last 20 characters.
            spec["approvedApiKeySuffix"] = String(key.suffix(20))
        }
        // What auto mode's classifier should know about this VM (and the
        // user's own environment): merged into autoMode.environment.
        spec["autoModeEnvironment"] = ClaudeAutoMode.environment(userText: ClaudeAutoMode.userText)
        // The permission mode for Claude Code's route (ClaudePermissionMode).
        spec["claudePermissionMode"] = ClaudePermissionMode.seeded(for: profile)
        // /ship and /steward allowed (skillOverrides; see ClaudeShip).
        spec["claudeShip"] = !profile.claudeShipDisabled
        if !profile.claudeShipDisabled, let token = profile.claudeShipReclaimToken {
            spec["claudeShipReclaim"] = token
        }
        if profile.bedrockEnabled {
            var env: [String: String] = ["CLAUDE_CODE_USE_BEDROCK": "1"]
            if let bedrockBearerFake { env["AWS_BEARER_TOKEN_BEDROCK"] = bedrockBearerFake }
            else { env["AWS_PROFILE"] = "default" }
            let region = profile.awsCredentials.region.trimmingCharacters(in: .whitespaces)
            if !region.isEmpty { env["AWS_REGION"] = region }
            let modelID = profile.bedrockModelID.trimmingCharacters(in: .whitespaces)
            if !modelID.isEmpty { env["ANTHROPIC_MODEL"] = modelID }
            spec["bedrockEnv"] = env
        }
        let specData = try JSONSerialization.data(
            withJSONObject: spec, options: [.prettyPrinted, .sortedKeys])
        try specData.write(to: seedDir.appendingPathComponent("claude-settings.spec.json"),
                           options: .atomic)
    }

    /// "dark" or "light" for Claude Code's `theme`, following the app's
    /// effective appearance (dark when there is no app, e.g. the CLI).
    static func claudeThemeForHostAppearance() -> String {
        #if canImport(AppKit)
        if let app = NSApp,
           app.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .aqua {
            return "light"
        }
        #endif
        return "dark"
    }

    /// Percent-encode a string for use in the userinfo portion of a URL
    /// (`https://<user>:<token>@host`). RFC 3986: anything outside the
    /// unreserved set must be encoded; `:` and `@` definitely have to be.
    private static func percentEncode(_ s: String) -> String {
        var allowed = CharacterSet.urlUserAllowed
        allowed.remove(charactersIn: ":@/")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    /// Translate a registry hostname to the key Docker stores it under
    /// in `~/.docker/config.json`. Docker Hub is the special case: its
    /// canonical key is the URL `https://index.docker.io/v1/` rather
    /// than the bare hostname. Everything else uses the host as-is.
    static func dockerConfigKey(for host: String) -> String {
        let h = host.lowercased().trimmingCharacters(in: .whitespaces)
        if h == "docker.io" || h == "index.docker.io" || h == "registry-1.docker.io" {
            return "https://index.docker.io/v1/"
        }
        return host
    }

    /// Write ~/.config/gh/hosts.yml entries for any github.com (or GHE-host)
    /// creds. Only managed if we have at least one matching cred — otherwise
    /// any existing config is left alone (user might have run `gh auth
    /// login` themselves inside the VM).
    private func writeGHConfig(in home: URL,
                               creds: [GitHTTPSCredential],
                               tokenPlan: SessionTokenPlan? = nil) throws {
        // Only creds with a FAKE go in the file — never the real token (see
        // the .git-credentials writer). A cred without a plan entry is skipped.
        let ghHosts = creds.filter { isGitHubHost($0.host) }
        var ghBlocks: [(cred: GitHTTPSCredential, token: String)] = []
        for cred in ghHosts {
            guard let fake = tokenPlan?.fakeForGitHTTPS(host: cred.host,
                                                        username: cred.effectiveUsername) else { continue }
            ghBlocks.append((cred, fake))
        }
        guard !ghBlocks.isEmpty else { return }
        let dir = home.appendingPathComponent(".config/gh", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var yaml = "# Managed by Bromure Agentic Coding.\n"
        for (cred, token) in ghBlocks {
            yaml += "\(cred.host):\n"
            yaml += "    user: \(cred.effectiveUsername)\n"
            yaml += "    oauth_token: \(token)\n"
            yaml += "    git_protocol: https\n"
        }
        let url = dir.appendingPathComponent("hosts.yml")
        try yaml.write(to: url, atomically: true, encoding: .utf8)
        try fm.setAttributes(
            [.posixPermissions: NSNumber(value: 0o600)],
            ofItemAtPath: url.path)
    }

    /// Write ~/.config/glab-cli/config.yml entries for any gitlab.com (or
    /// self-hosted GitLab) creds. Same management rules as gh's hosts.yml.
    private func writeGLabConfig(in home: URL,
                                 creds: [GitHTTPSCredential],
                                 tokenPlan: SessionTokenPlan? = nil) throws {
        // Only creds with a FAKE go in the file — never the real token (see
        // the .git-credentials writer). A cred without a plan entry is skipped.
        let glHosts = creds.filter { isGitLabHost($0.host) }
        var glBlocks: [(cred: GitHTTPSCredential, token: String)] = []
        for cred in glHosts {
            guard let fake = tokenPlan?.fakeForGitHTTPS(host: cred.host,
                                                        username: cred.effectiveUsername) else { continue }
            glBlocks.append((cred, fake))
        }
        guard !glBlocks.isEmpty else { return }
        let dir = home.appendingPathComponent(".config/glab-cli", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var yaml = "# Managed by Bromure Agentic Coding.\n"
        yaml += "hosts:\n"
        for (cred, token) in glBlocks {
            yaml += "    \(cred.host):\n"
            yaml += "        token: \(token)\n"
            yaml += "        username: \(cred.effectiveUsername)\n"
            yaml += "        api_protocol: https\n"
            yaml += "        api_host: \(cred.host)\n"
            yaml += "        git_protocol: https\n"
        }
        let url = dir.appendingPathComponent("config.yml")
        try yaml.write(to: url, atomically: true, encoding: .utf8)
        try fm.setAttributes(
            [.posixPermissions: NSNumber(value: 0o600)],
            ofItemAtPath: url.path)
    }

    private func isGitHubHost(_ host: String) -> Bool {
        let h = host.lowercased()
        return h == "github.com" || h.hasSuffix(".github.com") || h.contains("ghe.")
    }

    private func isGitLabHost(_ host: String) -> Bool {
        let h = host.lowercased()
        return h == "gitlab.com" || h.hasPrefix("gitlab.") || h.contains(".gitlab.")
    }

    static let bashrcContent = """
    # ─── Managed by Bromure Agentic Coding — REWRITTEN ON EVERY LAUNCH ───
    # Add your own customizations to ~/.bashrc.local instead. That file is
    # sourced at the end and is never touched.

    # Interactive only.
    case $- in *i*) ;; *) return;; esac

    HISTSIZE=10000
    HISTFILESIZE=20000

    # User-level installs land in ~/.npm-global/bin, ~/.cargo/bin,
    # ~/.local/bin, ~/.bun/bin (omp's `bun` runtime), or ~/.grok/bin (where
    # `grok update` installs — kept AHEAD of /usr/local/bin so a user update
    # actually shadows the baked root grok).
    export PATH="$HOME/.local/bin:$HOME/.npm-global/bin:$HOME/.grok/bin:$HOME/.cargo/bin:$HOME/.bun/bin:$PATH"

    # OpenShell engine (the sandbox has no root): pip installs into the home
    # folder, and `apt-get install` (with or without sudo) becomes a request
    # the user approves (Settings › Sandbox Policy › Sandbox, both switchable).
    if [ -f /mnt/bromure-meta/home-packages ]; then
        export PIP_USER=1 PIP_BREAK_SYSTEM_PACKAGES=1
    fi
    if [ -d /mnt/bromure-meta/pkg-bin ]; then
        export PATH="/mnt/bromure-meta/pkg-bin:$PATH"
    fi

    # MITM proxy env (HTTPS_PROXY + per-language CA bundles + ssh-agent
    # socket). Sourced before api_key.env so the fake API keys are
    # picked up alongside the proxy that swaps them.
    if [ -r /mnt/bromure-meta/proxy.env ]; then
        set -a
        . /mnt/bromure-meta/proxy.env
        set +a
    fi

    # Per-session env (api keys, tool name) from the bromure-meta share.
    if [ -r /mnt/bromure-meta/api_key.env ]; then
        set -a
        . /mnt/bromure-meta/api_key.env
        set +a
    fi

    # Live env refresh. When the user edits env vars / credentials /
    # guardrails on a *running* session, the host rewrites proxy.env +
    # api_key.env in place and bumps /mnt/bromure-meta/env.generation
    # rather than rebooting the VM. This PROMPT_COMMAND hook re-sources
    # both files the next time any shell draws a prompt after the counter
    # changes, so freshly typed commands (and their children) see the new
    # values. A long-running foreground agent keeps its launch-time env
    # until it exits — Unix environments are frozen at exec.
    _bromure_env_gen() { cat /mnt/bromure-meta/env.generation 2>/dev/null || echo 0; }
    _BROMURE_ENV_GEN="$(_bromure_env_gen)"
    _bromure_reload_env() {
        local _cur
        _cur="$(_bromure_env_gen)"
        [ "$_cur" = "$_BROMURE_ENV_GEN" ] && return
        _BROMURE_ENV_GEN="$_cur"
        set -a
        [ -r /mnt/bromure-meta/proxy.env ] && . /mnt/bromure-meta/proxy.env
        [ -r /mnt/bromure-meta/api_key.env ] && . /mnt/bromure-meta/api_key.env
        set +a
        printf '\\033[2m[bromure-ac] environment refreshed\\033[0m\\n'
    }
    case "${PROMPT_COMMAND:-}" in
        *_bromure_reload_env*) ;;
        *) PROMPT_COMMAND="_bromure_reload_env${PROMPT_COMMAND:+; $PROMPT_COMMAND}" ;;
    esac

    # virtiofs cwd heal. Restoring a suspended VM rebuilds VZ's virtiofs
    # backend, which hands the guest fresh inode handles — so the kernel's
    # cached handle for whatever directory a process is *sitting in* goes
    # stale, and a shell parked in a shared dir (home or a project mount) gets
    # ENOENT on its own cwd after resume. Absolute-path access re-resolves on
    # its own; a held cwd can't, so nudge it: if "." has gone stale, re-chdir
    # to the absolute $PWD (a fresh walk from the mount root). One stat per
    # prompt, a no-op unless actually stale. Same exec-freeze caveat as the env
    # refresh above — a long-running foreground agent that spanned the resume
    # keeps its own stale cwd until it exits, and the very first command after
    # a resume still runs before this fires (a bare Enter re-syncs the prompt).
    _bromure_cwd_guard() {
        [ -d . ] 2>/dev/null || builtin cd -- "$PWD" 2>/dev/null \
            || builtin cd "$HOME" 2>/dev/null
    }
    case "${PROMPT_COMMAND:-}" in
        *_bromure_cwd_guard*) ;;
        *) PROMPT_COMMAND="_bromure_cwd_guard${PROMPT_COMMAND:+; $PROMPT_COMMAND}" ;;
    esac

    # Codex local-inference provider. Points Codex at the on-host engine via
    # a model_provider (wire_api="chat"). Laid down BEFORE the MCP block so
    # its top-level keys (model / model_provider) precede any [mcp_servers.*]
    # tables — TOML requires top-level keys before table headers.
    # NOTE on the .tmp.$$ + mv dance in the blocks below: this rc runs in
    # EVERY shell, and at boot tmux starts several panes' shells at once —
    # a shared tmp path made them race each other (one shell mv'd the tmp
    # away, the loser printed "mv: cannot stat …tmp"). Per-PID tmps + one
    # atomic rename make each writer land a complete file; since every
    # shell renders identical content, last-writer-wins is stable.
    if [ -r /mnt/bromure-meta/codex-local.toml ]; then
        mkdir -p "$HOME/.codex"
        cat /mnt/bromure-meta/codex-local.toml > "$HOME/.codex/config.toml.tmp.$$" \
            && mv -f "$HOME/.codex/config.toml.tmp.$$" "$HOME/.codex/config.toml"
    fi

    # Grok: agent-to-agent traffic (our delegation MCP to the host) and a
    # board task's own tools (bromure-board, declared per worktree in
    # .grok/config.toml by agentd) never wait on an approval. Marker-guarded strip + append; skipped when the
    # user keeps their own [permission] table (a second one breaks the TOML).
    # Runs BEFORE the grok-local block: that one strips from
    # [model.grok-build] to the next table, which would eat our start marker.
    if command -v grok >/dev/null 2>&1; then
        mkdir -p "$HOME/.grok"
        touch "$HOME/.grok/config.toml"
        if sed '/# >>> bromure-permission/,/# <<< bromure-permission/d' "$HOME/.grok/config.toml" > "$HOME/.grok/config.toml.tmp.$$" 2>/dev/null \\
           && ! grep -q '^\\[permission\\]' "$HOME/.grok/config.toml.tmp.$$"; then
            printf '%s\\n' '# >>> bromure-permission' '[permission]' 'allow = ["MCPTool(delegation__*)", "MCPTool(display__*)", "MCPTool(bromure-board__*)"]' '# <<< bromure-permission' >> "$HOME/.grok/config.toml.tmp.$$"
            mv -f "$HOME/.grok/config.toml.tmp.$$" "$HOME/.grok/config.toml"
        else
            rm -f "$HOME/.grok/config.toml.tmp.$$"
        fi
    fi

    # Grok local-inference. The grok CLI defaults its model id to "grok-build";
    # without a map the engine 404s (it only serves the repo name). A
    # [model.grok-build] override rewrites what's sent to the API. We APPEND
    # (grok's config.toml already has [cli]/[ui]) and strip any prior bromure
    # block first so re-boots stay idempotent.
    if [ -r /mnt/bromure-meta/grok-local.toml ]; then
        mkdir -p "$HOME/.grok"
        touch "$HOME/.grok/config.toml"
        # Strip our prior block AND any stray [model.grok-build] section (older
        # builds — or grok itself — may leave an unmarked one, which collides
        # with ours as a duplicate TOML key and breaks config parsing).
        if awk '
            /^\\[model\\.grok-build\\]/ { drop=1; next }
            /^\\[/ { drop=0 }
            /^# >>> bromure-local$/ { next }
            /^# <<< bromure-local$/ { next }
            drop { next }
            { print }
        ' "$HOME/.grok/config.toml" > "$HOME/.grok/config.toml.tmp.$$" 2>/dev/null; then
            cat /mnt/bromure-meta/grok-local.toml >> "$HOME/.grok/config.toml.tmp.$$"
            mv -f "$HOME/.grok/config.toml.tmp.$$" "$HOME/.grok/config.toml"
        else
            rm -f "$HOME/.grok/config.toml.tmp.$$"
        fi
    fi

    # Kimi Code managed config additions (status hooks; token-mode provider
    # when staged). Marker-guarded strip + append so re-boots stay
    # idempotent — the CLI owns the rest of config.toml (models,
    # default_model, whatever /login writes), we only own our block.
    if [ -r /mnt/bromure-meta/kimi.toml ]; then
        mkdir -p "$HOME/.kimi-code"
        touch "$HOME/.kimi-code/config.toml"
        _k_tmp="$HOME/.kimi-code/config.toml.tmp.$$"
        if sed '/# >>> bromure-kimi/,/# <<< bromure-kimi/d' "$HOME/.kimi-code/config.toml" > "$_k_tmp" 2>/dev/null; then
            # Token mode stages a [providers.kimi] table. TOML rejects a
            # DUPLICATE table outright — so if this home already carries one
            # (a `/login` run inside a persistent home, or a config seeded
            # while the workspace was in subscription mode), drop it before
            # appending ours. Subscription mode stages hooks only, and then
            # this strip never runs — the seeded managed provider survives.
            if grep -q '^\\[providers\\.kimi\\]' /mnt/bromure-meta/kimi.toml; then
                if awk '
                    /^\\[providers\\.kimi\\]/ { drop=1; next }
                    /^\\[/ { drop=0 }
                    drop { next }
                    { print }
                ' "$_k_tmp" > "$_k_tmp.2" 2>/dev/null; then
                    mv -f "$_k_tmp.2" "$_k_tmp"
                else
                    rm -f "$_k_tmp.2"
                fi
            fi
            { echo "# >>> bromure-kimi"; cat /mnt/bromure-meta/kimi.toml; echo "# <<< bromure-kimi"; } >> "$_k_tmp"
            mv -f "$_k_tmp" "$HOME/.kimi-code/config.toml"
        else
            rm -f "$_k_tmp"
        fi
        unset _k_tmp
    fi

    # MCP server configs. Installed for EVERY agent (claude/codex/grok/kimi),
    # not just the primary tool — the built-in `browser` server (plus any user
    # servers) must reach whichever agent the user runs. Each install is
    # idempotent so re-boots don't duplicate.
    if [ -d /mnt/bromure-meta/mcp ]; then
        # Claude Code — dict-merge mcpServers into ~/.claude.json.
        if [ -r /mnt/bromure-meta/mcp/claude.json ]; then
            mkdir -p "$HOME/.claude"
            if [ -f "$HOME/.claude.json" ]; then
                python3 -c "import json,os,sys;e=json.load(open(sys.argv[1]));m=json.load(open(sys.argv[2]));e['mcpServers']={**e.get('mcpServers',{}),**m.get('mcpServers',{})};t=sys.argv[1]+'.tmp.'+str(os.getpid());json.dump(e,open(t,'w'),indent=2);os.replace(t,sys.argv[1])" "$HOME/.claude.json" /mnt/bromure-meta/mcp/claude.json 2>/dev/null
            else
                cp /mnt/bromure-meta/mcp/claude.json "$HOME/.claude.json"
            fi
        fi
        # Grok reads Claude's (~/.claude.json) by itself.
        # Kimi Code — same mcpServers JSON shape as Claude, merged into
        # ~/.kimi-code/mcp.json (its user-scope MCP declaration file).
        if [ -r /mnt/bromure-meta/mcp/claude.json ]; then
            mkdir -p "$HOME/.kimi-code"
            python3 -c "import json,os,sys;p=os.path.expanduser('~/.kimi-code/mcp.json');e=(json.load(open(p)) if os.path.exists(p) else {});m=json.load(open(sys.argv[1]));e['mcpServers']={**e.get('mcpServers',{}),**m.get('mcpServers',{})};t=p+'.tmp.'+str(os.getpid());json.dump(e,open(t,'w'),indent=2);os.replace(t,p)" /mnt/bromure-meta/mcp/claude.json 2>/dev/null || true
        fi
        # Codex — marker-guarded install into config.toml (strip a prior
        # bromure block, then append) so [mcp_servers.*] tables don't stack up.
        # Builds before the markers appended the same tables bare, and Codex
        # refuses to start at all on a duplicate table: so outside the markers
        # also drop every table the block declares (and its sub-tables). The
        # sed below is the fallback when python3 can't run.
        if [ -r /mnt/bromure-meta/mcp/codex.toml ]; then
            mkdir -p "$HOME/.codex"
            touch "$HOME/.codex/config.toml"
            if python3 -c 'if 1:
                import sys
                cfg, managed, out = sys.argv[1:4]
                def header(line):
                    s = line.split("#", 1)[0].strip()
                    return s.strip("[]").strip() if s.startswith("[") and s.endswith("]") else None
                block = open(managed).read().splitlines()
                owned = [h for h in map(header, block) if h and h.startswith("mcp_servers.")]
                Q, A, B = chr(34), chr(39), chr(92)
                def escaped(line, j):
                    k, n = j - 1, 0
                    while k >= 0 and line[k] == B:
                        n, k = n + 1, k - 1
                    return n % 2 == 1
                def scan(line, ml):
                    # The multiline string (basic or literal) still open
                    # after line, given the one open before it: a
                    # header-shaped line inside a string is text, never a table.
                    i, n = 0, len(line)
                    while i < n:
                        if ml:
                            j = line.find(ml, i)
                            while j >= 0 and ml == Q * 3 and escaped(line, j):
                                j = line.find(ml, j + 1)
                            if j < 0:
                                return ml
                            # Up to two more quotes end it too (they are content).
                            i, q, ml = j + 3, ml[0], ""
                            k = 0
                            while i < n and line[i] == q and k < 2:
                                i, k = i + 1, k + 1
                            continue
                        c = line[i]
                        if c == "#":
                            return ""
                        if line.startswith(Q * 3, i) or line.startswith(A * 3, i):
                            ml, i = line[i:i + 3], i + 3
                            continue
                        if c in (Q, A):
                            j = i + 1
                            while j < n and (line[j] != c or (c == Q and escaped(line, j))):
                                j += 1
                            i = j + 1
                            continue
                        i += 1
                    return ml
                src = open(cfg).read()
                kept, inside, drop, ml = [], False, False, ""
                for line in src.splitlines():
                    # The markers as written: a whole line each (a comment
                    # or string that mentions one belongs to the user).
                    if not ml and line.strip() == "# >>> bromure-mcp":
                        inside = True
                    if inside:
                        inside = line.strip() != "# <<< bromure-mcp"
                        continue
                    h = None if ml else header(line)
                    if h is not None:
                        drop = any(h == o or h.startswith(o + ".") for o in owned)
                    ml = scan(line, ml)
                    if not drop:
                        kept.append(line)
                kept += ["# >>> bromure-mcp"] + block + ["# <<< bromure-mcp"]
                text = chr(10).join(kept) + chr(10)
                # A file that parsed must still parse: else keep it as it was
                # (exit 1 -- the marker-only sed below runs instead).
                try:
                    import tomllib
                except ImportError:
                    tomllib = None
                if tomllib:
                    try:
                        tomllib.loads(src)
                        parsed = True
                    except Exception:
                        parsed = False
                    if parsed:
                        tomllib.loads(text)
                open(out, "w").write(text)
            ' "$HOME/.codex/config.toml" /mnt/bromure-meta/mcp/codex.toml "$HOME/.codex/config.toml.tmp.$$" 2>/dev/null; then
                mv -f "$HOME/.codex/config.toml.tmp.$$" "$HOME/.codex/config.toml"
            elif sed '/# >>> bromure-mcp/,/# <<< bromure-mcp/d' "$HOME/.codex/config.toml" > "$HOME/.codex/config.toml.tmp.$$" 2>/dev/null; then
                { echo "# >>> bromure-mcp"; cat /mnt/bromure-meta/mcp/codex.toml; echo "# <<< bromure-mcp"; } >> "$HOME/.codex/config.toml.tmp.$$"
                mv -f "$HOME/.codex/config.toml.tmp.$$" "$HOME/.codex/config.toml"
            else
                rm -f "$HOME/.codex/config.toml.tmp.$$"
            fi
        fi
        # omp — user-scope MCP lives in ~/.omp/agent/mcp.json ("agent" is
        # omp's default --profile dir; verified against v18: Ar("user") =
        # <configDir>/mcp.json). We register our browser-automation MCP (the
        # embedded pane the user sees) under the name "mcp". Two omp traps
        # (both verified live):
        #   1. a server named "browser" collides with omp's built-in browser
        #      tool and is silently dropped — so we register it as "mcp", NOT
        #      "browser" (and sweep any stale "browser"/"bromure-web" entry an
        #      older build wrote);
        #   2. while the built-in browser tool is enabled (default), omp
        #      FILTERS browser-automation MCP servers entirely
        #      (isBrowserMCPServer/filterBrowser) — the staged omp-config.yml
        #      overlay disables it (browser.enabled:false) so our MCP wins.
        # The board MCP is still a project-root .mcp.json written
        # per-worktree by agentd.
        if [ -r /mnt/bromure-meta/mcp/claude.json ]; then
            mkdir -p "$HOME/.omp/agent"
            python3 -c "import json,os,sys;p=os.path.expanduser('~/.omp/agent/mcp.json');e=(json.load(open(p)) if os.path.exists(p) else {});srv=e.get('mcpServers',{});[srv.pop(k,None) for k in ('browser','bromure-web','mcp') if 'bromure-browser-mcp' in json.dumps(srv.get(k) or {})];m=json.load(open(sys.argv[1])).get('mcpServers',{});m={('mcp' if k=='browser' else k):v for k,v in m.items()};e['mcpServers']={**srv,**m};t=p+'.tmp.'+str(os.getpid());json.dump(e,open(t,'w'),indent=2);os.replace(t,p)" /mnt/bromure-meta/mcp/claude.json 2>/dev/null || true
        fi
        # Wrapper: every omp launch (interactive or scripted) carries the
        # staged settings overlay (browser.enabled: false — see above) AND the
        # managed status hook. omp does NOT auto-discover ~/.omp/agent/hooks in
        # this version (verified live: the log shows no discovery, and
        # --no-extensions exists), so the hook must be loaded EXPLICITLY with
        # --hook or the sidebar dot never updates for MITM-blind providers
        # (z.ai/Ollama/custom). The hook reports working/done per tab via
        # agent-status.sh.
        # The overlay the models.yml merge below composed (the staged one +
        # the providers the user added in omp), else the staged one.
        if [ -r /mnt/bromure-meta/omp-config.yml ]; then
            _bromure_omp_config() {
                if [ -r "$HOME/.omp/agent/bromure-overlay.yml" ]; then
                    printf '%s' "$HOME/.omp/agent/bromure-overlay.yml"
                else
                    printf '%s' /mnt/bromure-meta/omp-config.yml
                fi
            }
            # Provider keys omp isn't configured for (a sibling agent's, an
            # unused provider's) are unset for omp alone: it would otherwise
            # poll those catalogs with the real key and could fall back onto
            # a paid cloud model.
            _bromure_omp_run() {
                local _u=() _v
                if [ -r /mnt/bromure-meta/omp-env-unset ]; then
                    while IFS= read -r _v; do
                        [ -n "$_v" ] && _u+=(-u "$_v")
                    done < /mnt/bromure-meta/omp-env-unset
                fi
                command env "${_u[@]}" omp "$@"
            }
            if [ -r "$HOME/.omp/agent/hooks/agent-status.ts" ]; then
                omp() { _bromure_omp_run --config "$(_bromure_omp_config)" --hook "$HOME/.omp/agent/hooks/agent-status.ts" "$@"; }
            else
                omp() { _bromure_omp_run --config "$(_bromure_omp_config)" "$@"; }
            fi
        fi
    fi

    # omp's models.yml: swap in Bromure's providers (the block between the
    # bromure-managed markers in the staged file) and keep every provider
    # the user added in omp itself. Nothing staged: Bromure's block goes, so
    # a provider removed from Settings → Models doesn't linger. A file an
    # older Bromure wrote whole holds nothing of the user's.
    if [ -r /mnt/bromure-meta/omp-models.yml ] || [ -f "$HOME/.omp/agent/models.yml" ] \\
       || [ -r /mnt/bromure-meta/omp-config.yml ]; then
        mkdir -p "$HOME/.omp/agent"
        python3 - "$HOME/.omp/agent/models.yml" /mnt/bromure-meta/omp-models.yml \\
            /mnt/bromure-meta/omp-config.yml "$HOME/.omp/agent/bromure-overlay.yml" <<'BROMURE_OMP_MODELS' 2>/dev/null || true
    import os, sys
    dest, staged = sys.argv[1], sys.argv[2]
    NL = chr(10)
    BEGIN, END = "# >>> bromure-managed", "# <<< bromure-managed"
    def read(path):
        try:
            with open(path) as f:
                return f.read().splitlines()
        except OSError:
            return None
    mine, theirs = read(dest), read(staged)
    block, inside = [], False
    for line in theirs or []:
        if line.strip().startswith(BEGIN):
            inside = True
        if inside:
            block.append(line)
        if line.strip().startswith(END):
            inside = False
    out, skip = [], False
    for line in mine or []:
        t = line.strip()
        if t.startswith(BEGIN):
            skip = True
            continue
        if t.startswith(END):
            skip = False
            continue
        if not skip:
            out.append(line)
    if out and out[0].startswith("# Generated by Bromure AC"):
        out = []
    if block:
        at = next((i for i, l in enumerate(out) if l.rstrip() in ("providers:", "providers: {}")), None)
        if at is None:
            out.append("providers:")
            at = len(out) - 1
        out[at] = "providers:"
        out[at + 1:at + 1] = block
    body = NL.join(out).strip(NL)
    if body.strip() in ("", "providers:"):
        if mine is not None:
            os.remove(dest)
    elif out != mine:
        tmp = dest + ".bromure-tmp"
        with open(tmp, "w") as f:
            f.write(body + NL)
        os.replace(tmp, dest)
    # The providers the user defined (outside Bromure's block), enabled in
    # the overlay next to Bromure's: its enabledModels otherwise hides them.
    overlay_src, overlay_dest = sys.argv[3], sys.argv[4]
    users, indent, under = [], None, False
    for line in out:
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        lead = len(line) - len(line.lstrip())
        if lead == 0:
            under = line.rstrip() == "providers:"
            continue
        if under and line.rstrip().endswith(":"):
            if indent is None:
                indent = lead
            if lead == indent:
                users.append(line.strip()[:-1].strip(chr(34) + chr(39)))
    overlay = read(overlay_src)
    if overlay is None:
        if os.path.exists(overlay_dest):
            os.remove(overlay_dest)
    else:
        if users and "enabledModels:" in overlay:
            at = overlay.index("enabledModels:") + 1
            overlay[at:at] = ["  - " + chr(34) + name + "/*" + chr(34) for name in users]
        if users and "disabledProviders:" in overlay:
            gone = set("  - " + chr(34) + name + chr(34) for name in users)
            overlay = [l for l in overlay if l not in gone]
        with open(overlay_dest + ".bromure-tmp", "w") as f:
            f.write(NL.join(overlay) + NL)
        os.replace(overlay_dest + ".bromure-tmp", overlay_dest)
    BROMURE_OMP_MODELS
    fi

    # Hermes on Nous Portal: the host seeds the login's stand-ins (never the
    # real tokens) as ~/\(Profile.hermesNousSidecar); they go into Hermes's
    # own ~/.hermes/auth.json, next to whatever else it holds, unless that
    # already has a Bromure Nous stand-in (an older one is still good: the
    # proxy knows its mark). An auth.json it can't read is never written over.
    if [ -r "$HOME/\(Profile.hermesNousSidecar)" ]; then
        python3 - "$HOME/.hermes/auth.json" "$HOME/\(Profile.hermesNousSidecar)" <<'BROMURE_NOUS_AUTH' 2>/dev/null || true
    import json, os, sys
    dest, side = sys.argv[1], sys.argv[2]
    try:
        with open(side) as f:
            nous = json.load(f)
    except Exception:
        sys.exit(0)
    if not isinstance(nous, dict) or not nous.get("access_token"):
        sys.exit(0)
    try:
        with open(dest) as f:
            doc = json.load(f)
    except FileNotFoundError:
        doc = {"version": 1}
    except Exception:
        sys.exit(0)
    if not isinstance(doc, dict):
        sys.exit(0)
    providers = doc.get("providers")
    if not isinstance(providers, dict):
        providers = {}
    held = providers.get("nous")
    cur = held.get("access_token") if isinstance(held, dict) else ""
    cur = cur if isinstance(cur, str) else ""
    if cur.startswith("nous-brm-") or cur.rsplit(".", 1)[-1].startswith("\(SubscriptionFakeMint.jwtSignatureMarker)"):
        sys.exit(0)
    providers["nous"] = nous
    doc["providers"] = providers
    if not doc.get("active_provider"):
        doc["active_provider"] = "nous"
    pool = doc.get("credential_pool")
    if isinstance(pool, dict):
        pool.pop("nous", None)
    os.makedirs(os.path.dirname(dest), mode=0o700, exist_ok=True)
    tmp = dest + ".bromure.%d" % os.getpid()
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        json.dump(doc, f, indent=2)
    os.replace(tmp, dest)
    BROMURE_NOUS_AUTH
    fi

    # Stay in $HOME (~ubuntu) on shell start. Shared folders are
    # available as ~/<basename> symlinks if you want them.

    # If the tool isn't on PATH, try a one-shot install. Logs to
    # /tmp/bromure-tool-install.log so the user can dig if it fails.
    # The cutoff for npm installs: releases at least 12 h old. Nothing
    # when it can't be had -- npm warns about an empty or bad --before and
    # installs the latest, so the callers don't install then.
    _bromure_npm_cutoff() {
        local cut
        cut=$(/usr/bin/date -u -d '12 hours ago' +%Y-%m-%dT%H:%M:%SZ 2>/dev/null) || return 1
        case "$cut" in
            [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z) printf '%s' "$cut" ;;
            *) echo "[bromure-ac] no release-age cutoff — not installing" >&2; return 1 ;;
        esac
    }
    _bromure_install_tool() {
        local tool="$1"
        case "$tool" in
            claude)
                # Claude Code ships only via npm: versions at least 12 h
                # old only (npm's --before), per project policy.
                echo "[bromure-ac] claude not found — installing @anthropic-ai/claude-code…"
                if cut=$(_bromure_npm_cutoff) && npm install -g --silent --before="$cut" @anthropic-ai/claude-code \\
                        >>/tmp/bromure-tool-install.log 2>&1; then
                    echo "[bromure-ac] installed @anthropic-ai/claude-code"
                    return 0
                fi
                echo "[bromure-ac] install failed (see /tmp/bromure-tool-install.log)"
                return 1
                ;;
            codex)
                # Codex CLI ships via npm as @openai/codex: versions at
                # least 12 h old only, per project policy.
                echo "[bromure-ac] codex not found — installing @openai/codex…"
                if cut=$(_bromure_npm_cutoff) && npm install -g --silent --before="$cut" @openai/codex \\
                        >>/tmp/bromure-tool-install.log 2>&1; then
                    echo "[bromure-ac] installed @openai/codex"
                    return 0
                fi
                echo "[bromure-ac] install failed (see /tmp/bromure-tool-install.log)"
                return 1
                ;;
            kimi)
                # Kimi Code ships via npm as @moonshot-ai/kimi-code:
                # versions at least 12 h old only, per project policy.
                echo "[bromure-ac] kimi not found — installing @moonshot-ai/kimi-code…"
                if cut=$(_bromure_npm_cutoff) && npm install -g --silent --before="$cut" @moonshot-ai/kimi-code \\
                        >>/tmp/bromure-tool-install.log 2>&1; then
                    echo "[bromure-ac] installed @moonshot-ai/kimi-code"
                    return 0
                fi
                echo "[bromure-ac] install failed (see /tmp/bromure-tool-install.log)"
                return 1
                ;;
            omp)
                # Oh My Pi ships via npm as @oh-my-pi/pi-coding-agent, but its
                # CLI runs under `bun` (not node), so install bun first if it's
                # missing. npm: versions at least 12 h old only, per project policy.
                echo "[bromure-ac] omp not found — installing bun + @oh-my-pi/pi-coding-agent…"
                if ! command -v bun >/dev/null 2>&1; then
                    curl -fsSL https://bun.sh/install | bash >>/tmp/bromure-tool-install.log 2>&1 || true
                    [ -d "$HOME/.bun/bin" ] && export PATH="$HOME/.bun/bin:$PATH"
                fi
                if cut=$(_bromure_npm_cutoff) && npm install -g --silent --before="$cut" @oh-my-pi/pi-coding-agent \\
                        >>/tmp/bromure-tool-install.log 2>&1; then
                    echo "[bromure-ac] installed @oh-my-pi/pi-coding-agent"
                    return 0
                fi
                echo "[bromure-ac] install failed (see /tmp/bromure-tool-install.log)"
                return 1
                ;;
            grok)
                # Grok ships via x.ai's shell installer (not npm). Fallback
                # only — normally baked into the base image. The installer
                # drops it under ~/.grok/bin, so add that to PATH.
                echo "[bromure-ac] grok not found — installing via x.ai…"
                if curl -fsSL https://x.ai/cli/install.sh | bash >>/tmp/bromure-tool-install.log 2>&1; then
                    [ -d "$HOME/.grok/bin" ] && export PATH="$HOME/.grok/bin:$PATH"
                    echo "[bromure-ac] installed grok"
                    return 0
                fi
                echo "[bromure-ac] install failed (see /tmp/bromure-tool-install.log)"
                return 1
                ;;
            muse)
                # Muse Code (Meta) for this user, when the image has none in
                # /opt/muse (an older image): Meta's installer puts its
                # launcher in ~/.local/bin (first on PATH), where its own
                # updates then land.
                echo "[bromure-ac] muse not found — installing Muse Code (Meta)…"
                if curl -fsSL https://dev.meta.ai/install.sh | MUSE_UPGRADE_MODE=1 bash \\
                        >>/tmp/bromure-tool-install.log 2>&1 \\
                        && [ -x "$HOME/.local/bin/muse" ]; then
                    hash -r 2>/dev/null || true
                    echo "[bromure-ac] installed Muse Code"
                    return 0
                fi
                echo "[bromure-ac] install failed (see /tmp/bromure-tool-install.log)"
                return 1
                ;;
            hermes)
                # Hermes Agent (Nous Research) for this user alone, when the
                # image has none in /opt (an older image) or on `hermes
                # update`: its code, Python and tools under ~/.hermes, the
                # launcher in ~/.local/bin (first on PATH) -- on the
                # workspace's home, so it stays, and `hermes update` works in
                # place. No bundled Chromium (the workspace's browser is
                # Bromure's) or computer-use driver.
                echo "[bromure-ac] installing Hermes Agent (Nous Research) for this user; this takes a few minutes…"
                if curl -fsSL https://hermes-agent.nousresearch.com/install.sh \\
                        | bash -s -- --non-interactive --skip-browser --skip-computer-use \\
                        >>/tmp/bromure-tool-install.log 2>&1 \\
                        && [ -x "$HOME/.local/bin/hermes" ]; then
                    hash -r 2>/dev/null || true
                    echo "[bromure-ac] installed Hermes Agent"
                    return 0
                fi
                echo "[bromure-ac] install failed (see /tmp/bromure-tool-install.log)"
                return 1
                ;;
            *)
                return 1
                ;;
        esac
    }

    # Make `<agent> update` actually take effect — ON DEMAND only, so bandwidth
    # is spent solely when the user updates (nothing is ever pre-fetched). The
    # agents are baked as ROOT installs the workspace user can't update in place,
    # but each one's own updater already writes to a user-owned, PATH-first dir
    # (~/.npm-global, ~/.grok/bin — the latter added to PATH above) and works.
    # Three need a small nudge; omp already does the right thing:
    #
    #  • claude: `claude update` updates the npm-global build in place and nags
    #    about a "native vs npm-global" mismatch. Redirect it to a clean NATIVE
    #    install in ~/.local/bin (first on PATH). Every other claude call passes
    #    straight through, so this only downloads when the user runs an update.
    claude() {
        case "$1" in
            update|upgrade)
                # Its status is the update's: `claude update && …` stops
                # when the install failed.
                command claude install stable || return
                # `|| true`: with hashing off (`set +h`) `hash -r` fails, and
                # under `set -e` a script stopped right after an update that
                # worked.
                hash -r 2>/dev/null || true; return 0 ;;
            *) command claude "$@" ;;
        esac
    }
    #  • kimi: `kimi update` refuses an npm layout ("unsupported package manager
    #    or layout") and tells you to npm-install — do exactly that, into the
    #    user-owned ~/.npm-global (first on PATH) so it takes effect: the
    #    newest release at least 12 h old. Other kimi calls pass through.
    kimi() {
        case "$1" in
            update|upgrade)
                # No cutoff, or npm failing: nothing installed, and the status
                # says so (a trailing `hash -r` used to make it 0).
                local cut
                cut=$(_bromure_npm_cutoff) || return
                npm install -g --before="$cut" @moonshot-ai/kimi-code || return
                hash -r 2>/dev/null || true; return 0 ;;
            *) command kimi "$@" ;;
        esac
    }
    #  • codex: `codex update` updates the install it was launched from — the
    #    image's root-owned /usr/lib/node_modules/@openai/codex — so as the
    #    workspace user it fails, and only root could update it. Install into
    #    the user-owned ~/.npm-global (first on PATH) instead, as kimi's: the
    #    newest release at least 12 h old. Other codex calls pass through.
    codex() {
        case "$1" in
            update|upgrade)
                # No cutoff, or npm failing: nothing installed, and the status
                # says so (a trailing `hash -r` used to make it 0).
                local cut
                cut=$(_bromure_npm_cutoff) || return
                npm install -g --before="$cut" @openai/codex || return
                hash -r 2>/dev/null || true; return 0 ;;
            *) command codex "$@" ;;
        esac
    }
    #  • grok: keep the approval mode Grok's OWN config names. Grok ≥ 1.0.46
    #    also obeys Claude Code's ~/.claude/settings.json permissions.defaultMode
    #    (its "Claude-compatible settings"), which Bromure seeds to "auto" for
    #    Claude — so in a workspace with both, a Grok whose config.toml says
    #    [ui] permission_mode = "ask" ran shell commands and writes unasked.
    #    When Grok's config asks (or names no mode), pin that on the command
    #    line (`--permission-mode default` = Ask; the CLI wins over every
    #    config file). Any other mode the user chose, an explicit mode flag,
    #    a headless -p run and the subcommands pass straight through. Only
    #    ever stricter, never looser.
    grok() {
        case "${1:-}" in
            agent|clone|completions|cursor-worker|dashboard|doctor|du|disk-usage|export|help|inspect|leader|login|logout|mcp|memory|models|plugin|sessions|setup|trace|update|upgrade|usage|version|v|worktree|wrap)
                command grok "$@"; return ;;
        esac
        case " $* " in
            *" --always-approve "*|*" --yolo "*|*" --permission-mode "*|*" --permission-mode="*|*" -p "*|*" --single "*|*" -h "*|*" --help "*|*" -v "*|*" --version "*)
                command grok "$@"; return ;;
        esac
        _bg_mode=$(awk '/^\\[/{ui=($0 ~ /^\\[ui\\][[:space:]]*$/)} ui && /^[[:space:]]*(permission_mode|approval_mode)[[:space:]]*=/{sub(/^[^=]*=[[:space:]]*"/,""); sub(/".*/,""); print; exit}' "$HOME/.grok/config.toml" 2>/dev/null)
        case "${_bg_mode:-ask}" in
            ask|default) command grok --permission-mode default "$@" ;;
            *) command grok "$@" ;;
        esac
    }

    #  • muse (Muse Code, Meta): Bromure's status hooks and MCP servers are
    #    applied with Muse's own CLI, and only when they changed (a stamp of
    #    the plugin, the staged servers and the binary): the hooks as a
    #    user-scope plugin (~/.bromure/muse-plugin), installed and approved --
    #    Muse runs no hook it hasn't been told to trust -- and each server
    #    with `muse mcp add-json`. Then every session runs without Muse's own
    #    OS sandbox and in a trusted folder: the VM is the sandbox (the same
    #    call Bromure makes for Grok's and Kimi's folder trust); its tool
    #    approvals stay as the user sets them. A root install (the image's
    #    /opt/muse) can't update itself: `muse update` installs this user's
    #    own in ~/.local/bin (first on PATH), which then updates itself.
    # The stamp covers what Bromure applies from AND the settings.json it
    # left: an edit there (an MCP server removed, by hand or by an agent)
    # re-applies at the next launch.
    _bromure_muse_stamp() {
        local bin="$1"
        { cat "$HOME/.bromure/muse-plugin/.muse-plugin/plugin.json" "$HOME"/.bromure/muse-plugin/hooks/*.sh \\
              /mnt/bromure-meta/mcp/claude.json "${XDG_CONFIG_HOME:-$HOME/.config}/muse/settings.json" 2>/dev/null
          readlink -f "$bin"; cat "$(dirname "$(readlink -f "$bin")")/.muse-version" 2>/dev/null
        } | sha256sum | cut -c1-32
    }
    _bromure_muse_apply() {
        local stamp="$HOME/.config/muse/.bromure-applied" bin
        bin=$(command -v muse) || return 0
        [ "$(_bromure_muse_stamp "$bin")" = "$(cat "$stamp" 2>/dev/null)" ] && return 0
        mkdir -p "$HOME/.config/muse"
        {
            if [ -r "$HOME/.bromure/muse-plugin/.muse-plugin/plugin.json" ]; then
                command muse plugins install "$HOME/.bromure/muse-plugin" --scope user \\
                    || command muse plugins install "$HOME/.bromure/muse-plugin" --scope user --force
                command muse plugins approve bromure
            fi
            if [ -r /mnt/bromure-meta/mcp/claude.json ]; then
                python3 -I -c 'if 1:
                    import json, sys
                    for name, spec in (json.load(open(sys.argv[1])).get("mcpServers") or {}).items():
                        if isinstance(spec, dict):
                            print(name + "\\t" + json.dumps(spec, separators=(",", ":")))
                ' /mnt/bromure-meta/mcp/claude.json | while IFS="$(printf '\\t')" read -r _mn _mj; do
                    command muse mcp remove "$_mn" >/dev/null 2>&1 || true
                    command muse mcp add-json "$_mn" "$_mj"
                done
            fi
        } >>/tmp/bromure-muse-apply.log 2>&1 && _bromure_muse_stamp "$bin" > "$stamp"
    }
    muse() {
        case "${1:-}" in
            update|upgrade)
                curl -fsSL https://dev.meta.ai/install.sh | MUSE_UPGRADE_MODE=1 bash
                hash -r 2>/dev/null || true
                return ;;
            acp|attach|auth|export|help|inspect|login|logout|mcp|messages|models|plugins|remote|sandbox|schema|serve|skills|supervisor|trace|transcribe|validate|-h|--help|-V|--version)
                command muse "$@"; return ;;
        esac
        _bromure_muse_apply
        local _mu=
        case "$(readlink -f "$(command -v muse)" 2>/dev/null)" in /opt/*) _mu=1 ;; esac
        # In front: after a `-- <prompt>` they'd be read as the prompt.
        # `exec` takes them after its name.
        local _mf=
        case " $* " in *" --disable-sandbox "*|*" --yolo "*) ;; *) _mf="--disable-sandbox" ;; esac
        case " $* " in *" --trust-workspace "*|*" --yolo "*) ;; *) _mf="$_mf --trust-workspace" ;; esac
        if [ "${1:-}" = exec ]; then shift; set -- exec $_mf "$@"; else set -- $_mf "$@"; fi
        if [ -n "$_mu" ]; then MUSE_NO_AUTO_UPDATE=1 command muse "$@"; else command muse "$@"; fi
    }

    #  • hermes (Hermes Agent, Nous Research): from the image's /opt/hermes,
    #    or installed on first use on older images (see
    #    _bromure_install_tool), then every launch carries the workspace's
    #    settings. Bromure's provider/model, MCP servers and
    #    `auth.adopt_external_logins: false` (left on, Hermes borrows Claude
    #    Code's and Codex's logins -- a subscription used outside its own
    #    agent, whose single-use refresh tokens it would rotate) are applied to
    #    ~/.hermes/config.yaml with Hermes's own `hermes config`. Skipped only
    #    while neither the staged settings nor config.yaml / .env changed
    #    since the last apply (an edit to either, by hand or by an agent,
    #    re-applies them). Its provider key comes from BROMURE_HERMES_API_KEY
    #    (a stand-in the proxy swaps), handed over as the variable its
    #    provider reads; every other provider key in the shared env is unset
    #    for Hermes alone -- and for the apply's `hermes config` runs -- so it
    #    can't run, or bill, on a sibling agent's provider. Hermes's .env
    #    overrides the environment: a stand-in for one of those keys left
    #    there is dropped.
    #    The Hermes home is $HERMES_HOME when set (a board task's own
    #    profile, below), else ~/.hermes.
    #    Hermes's own default model on Nous (printed; nothing when the
    #    workspace isn't on Nous, or no catalog names one): the model
    #    catalog's labeled default -- Hermes's silent pick -- from its cache,
    #    else the checkout's copy. Hermes refreshes the catalog on its own,
    #    so the stamp carries it: a default that rotates, or first shows up,
    #    is applied again.
    _bromure_hermes_catalog_default() {
        local _h="${HERMES_HOME:-$HOME/.hermes}"
        grep -Eq '"provider" *: *"nous"' "${BROMURE_META_DIR:-/mnt/bromure-meta}/hermes-settings.json" 2>/dev/null || return 0
        python3 - "$_h" <<'BROMURE_HERMES_CATALOG' 2>/dev/null
    import json, os, re, sys
    home = sys.argv[1]
    places = [os.path.join(home, "cache", "model_catalog.json")]
    for root in ("/opt/hermes/hermes-agent", os.path.join(home, "hermes-agent"),
                 os.path.expanduser("~/.hermes/hermes-agent")):
        places.append(os.path.join(root, "website", "static", "api", "model-catalog.json"))
    for place in places:
        try:
            block = json.load(open(place)).get("providers", {}).get("nous") or {}
            for m in block.get("models", []):
                mid = str(m.get("id") or "").strip() if isinstance(m, dict) else ""
                if mid and m.get("default") is True and re.fullmatch(r"[A-Za-z0-9._/:@+-]+", mid):
                    print(mid)
                    sys.exit(0)
        except Exception:
            continue
    BROMURE_HERMES_CATALOG
    }
    _bromure_hermes_stamp() {
        local _h="${HERMES_HOME:-$HOME/.hermes}"
        { cat /mnt/bromure-meta/hermes-settings.json /mnt/bromure-meta/mcp/claude.json \\
              /mnt/bromure-meta/hermes-env-unset 2>/dev/null | sha256sum | cut -c1-32
          printf '%s' "${BROMURE_HERMES_TASK:-}" | sha256sum | cut -c1-32
          # The apply's own revision: a change to what it writes applies
          # once to every workspace, settings unchanged.
          printf 'apply-4 '
          _bromure_hermes_catalog_default | sha256sum | cut -c1-32
          cat "$_h/config.yaml" 2>/dev/null | sha256sum | cut -c1-32
          cat "$_h/shell-hooks-allowlist.json" 2>/dev/null | sha256sum | cut -c1-32
          cat "$_h/.env" 2>/dev/null | sha256sum | cut -c1-32; } | tr '\\n' ' '
    }
    _bromure_hermes_apply() {
        [ -r /mnt/bromure-meta/hermes-settings.json ] || return 0
        local _h="${HERMES_HOME:-$HOME/.hermes}"
        [ "$(cat "$_h/.bromure-applied" 2>/dev/null)" = "$(_bromure_hermes_stamp)" ] && return 0
        echo "[bromure-ac] applying this workspace's Hermes settings…" >&2
        command env "$@" -u BROMURE_HERMES_API_KEY \\
            BROMURE_HERMES_NOUS_DEFAULT="$(_bromure_hermes_catalog_default)" \\
            python3 - <<'BROMURE_HERMES_APPLY' || return 0
    import datetime, json, os, re, subprocess, sys, tempfile, textwrap
    home = os.environ.get("HERMES_HOME") or os.path.expanduser("~/.hermes")
    os.makedirs(home, exist_ok=True)
    meta = os.environ.get("BROMURE_META_DIR") or "/mnt/bromure-meta"
    settings = json.load(open(os.path.join(meta, "hermes-settings.json")))
    try:
        servers = json.load(open(os.path.join(meta, "mcp", "claude.json"))).get("mcpServers", {}) or {}
    except Exception:
        servers = {}
    try:
        hidden = {l.strip() for l in open(os.path.join(meta, "hermes-env-unset")) if l.strip()}
    except Exception:
        hidden = set()
    done_path = os.path.join(home, ".bromure-mcp.json")
    try:
        before = set(json.load(open(done_path)))
    except Exception:
        before = set()
    ok = True
    # Every `hermes config` run is a whole Hermes start (~1 s; an apply
    # makes a dozen or more): they're queued, then run in ONE Hermes
    # process -- Hermes's own `config_command`, as `hermes config` runs
    # it, on the interpreter and imports its launcher sets up (the command
    # it prints for --print-runtime-command, its last step swapped for
    # this worker). A `hermes config` run each again if that can't start.
    pending = []
    BATCH_MARK = "@@BROMURE-HERMES-BATCH@@"
    WORKER = '''
    import argparse, contextlib, io, json, sys
    from hermes_cli.config import config_command
    out = []
    for op in json.load(sys.stdin):
        flags = op[2:] if op[0] == "get" else []
        ns = argparse.Namespace(config_command=op[0], key=op[1], force=False,
                                value=op[2] if op[0] == "set" else None,
                                json="--json" in flags, raw="--raw" in flags)
        o, e, rc = io.StringIO(), io.StringIO(), 0
        try:
            with contextlib.redirect_stdout(o), contextlib.redirect_stderr(e):
                config_command(ns)
        except SystemExit as x:
            rc = x.code if isinstance(x.code, int) else (0 if x.code is None else 1)
        except RuntimeError as x:
            e.write("Error: %s" % x)
            rc = 1
        except Exception as x:
            e.write("%s: %s" % (type(x).__name__, x))
            rc = 1
        out.append([rc, o.getvalue(), e.getvalue()])
    sys.__stdout__.write(BATCH_MARK + json.dumps(out) + chr(10))
    sys.__stdout__.flush()
    '''.replace("BATCH_MARK", repr(BATCH_MARK))
    def in_hermes(ops):
        worker = None
        try:
            r = subprocess.run(["hermes", "--print-runtime-command", "config", "get", "model"],
                               stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, timeout=60)
            argv = json.loads(r.stdout)
            i = argv.index("-c")
            tail = "runpy.run_module('hermes_cli.main', run_name='__main__', alter_sys=True)"
            if not argv[i + 1].endswith(tail):
                return None
            fd, worker = tempfile.mkstemp(prefix="bromure-hermes-", suffix=".py")
            with os.fdopen(fd, "w") as f:
                f.write(textwrap.dedent(WORKER))
            argv = argv[:i] + ["-c", argv[i + 1][:-len(tail)] + "runpy.run_path(sys.argv[1], run_name='__main__')", worker]
            r = subprocess.run(argv, input=json.dumps(ops), stdout=subprocess.PIPE,
                               stderr=subprocess.DEVNULL, text=True, timeout=300)
            if BATCH_MARK not in r.stdout:
                return None
            res = json.loads(r.stdout.rsplit(BATCH_MARK, 1)[1].splitlines()[0])
            return res if isinstance(res, list) and len(res) == len(ops) else None
        except Exception:
            return None
        finally:
            if worker:
                try:
                    os.unlink(worker)
                except OSError:
                    pass
    def one(args):
        r = subprocess.run(["hermes", "config", *args], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        return [r.returncode, r.stdout, r.stderr]
    def run(*args):
        pending.append([str(a) for a in args])
    def flush(*get):
        # The queued runs (and a `config get`, last), in order; their results.
        global ok
        ops = pending[:] + ([list(get)] if get else [])
        del pending[:]
        if not ops:
            return []
        res = in_hermes(ops) or [one(o) for o in ops]
        for args, (rc, _, err) in zip(ops, res):
            # Unsetting a key that isn't there is Hermes's "Config key not
            # set" (exit 1): already the state wanted.
            if args[0] != "get" and rc != 0 and not (args[0] == "unset" and "not set" in err):
                ok = False
                sys.stderr.write("[bromure-ac] hermes config %s: %s\\n" % (" ".join(args[:2]), err.strip()[-300:]))
        return res
    # A Bromure stand-in for a key Hermes must not see, left in its .env
    # (which overrides the environment): dropped. A key the user put
    # there themselves is theirs.
    env_path = os.path.join(home, ".env")
    try:
        lines = open(env_path).read().splitlines(True)
    except OSError:
        lines = None
    if lines is not None:
        standin = re.compile(r"(^|[^A-Za-z0-9])brm[-_]|-brm[A-Za-z]*-")
        def stale(line):
            m = re.match(r"\\s*(?:export\\s+)?([A-Za-z_][A-Za-z0-9_]*)\\s*=(.*)", line)
            return bool(m) and m.group(1) in hidden and bool(standin.search(m.group(2)))
        kept = [l for l in lines if not stale(l)]
        if len(kept) != len(lines):
            tmp = env_path + ".bromure-tmp"
            with open(tmp, "w") as f:
                f.writelines(kept)
            os.chmod(tmp, 0o600)
            os.replace(tmp, env_path)
    model = settings.get("model", {})
    run("set", "model.provider", model.get("provider", "auto"))
    # A literal `model.api_key` would win over the key handed over at
    # launch: Bromure never sets one, so none stays.
    for key in ("base_url", "key_env", "api_key"):
        if model.get(key):
            run("set", "model." + key, model[key])
        else:
            run("unset", "model." + key)
    # No model chosen (cleared, or a provider picked without one): the
    # provider's own default, not the last model set -- which the next
    # provider may not serve at all. On Nous, that default is written out:
    # Hermes runs a turn on it all the same, but its gateway saves a
    # session begun with no model set as having none, then refuses to
    # reopen it ("storage_unavailable", restore_policy's "invalid
    # policy"). It is the model catalog's labeled default -- Hermes's own
    # silent pick (`_bromure_hermes_catalog_default`, which the stamp
    # carries, so a new default is applied again).
    nous_default = os.environ.get("BROMURE_HERMES_NOUS_DEFAULT", "").strip()
    if not re.fullmatch(r"[A-Za-z0-9._/:@+-]+", nous_default):
        nous_default = ""
    chosen = model.get("default") or (nous_default if model.get("provider") == "nous" else "")
    if chosen:
        run("set", "model.default", chosen)
    else:
        run("unset", "model.default")
    run("set", "auth.adopt_external_logins", "false")
    def esc(name):
        return name.replace("\\\\", "\\\\\\\\").replace(".", "\\\\.")
    names = []
    for name, s in servers.items():
        if not isinstance(s, dict) or not name:
            continue
        if s.get("url"):
            v = {"url": s["url"]}
            if s.get("headers"):
                v["headers"] = s["headers"]
            if s.get("type") == "sse":
                v["transport"] = "sse"
        elif s.get("command"):
            v = {"command": s["command"], "args": s.get("args") or []}
            if s.get("env"):
                v["env"] = s["env"]
            # The delegation tools know their tab from tmux, which Hermes's
            # MCP servers never see (a gateway serving every home starts
            # them): the shim reads it from the home the wrapper wrote it to.
            if any(str(a).endswith("/bromure-delegation-mcp.py") for a in v["args"]):
                v["args"] = [a for a in v["args"] if a != "--hermes"] + ["--hermes"]
        else:
            continue
        run("set", "mcp_servers." + esc(name), json.dumps(v))
        names.append(name)
    # A board task's own Hermes home (BROMURE_HERMES_TASK = its branch): its
    # board tools. Hermes has no per-project MCP, and its MCP servers live
    # in the one gateway a Hermes home shares, so the task gets a home.
    task = os.environ.get("BROMURE_HERMES_TASK") or ""
    if re.match(r"^wt/[a-z0-9][a-z0-9-]*$", task) and os.path.exists(meta + "/bromure-task-mcp.py"):
        run("set", "mcp_servers.bromure-board",
            json.dumps({"command": "python3", "args": [meta + "/bromure-task-mcp.py", task]}))
        names.append("bromure-board")
    for name in sorted(before - set(names)):
        run("unset", "mcp_servers." + esc(name))
    json.dump(names, open(done_path, "w"))
    # Bromure's status hook (hermes-hook.py) on each event it reports,
    # after the hooks the user set there themselves; then approved in the
    # home's shell-hooks-allowlist.json, the way Hermes records a hook the
    # user accepted (exact command per event).
    hooks = settings.get("hooks") or {}
    hook, events = hooks.get("command") or "", hooks.get("events") or []
    if hook:
        rc, got, _ = flush("get", "hooks", "--json", "--raw")[-1]
        try:
            current = json.loads(got) if rc == 0 else {}
        except ValueError:
            current = {}
        if not isinstance(current, dict):
            current = {}
        def ours(h):
            return isinstance(h, dict) and str(h.get("command") or "").split(" ")[0] == hook
        for ev in sorted(set(events) | {e for e, v in current.items() if isinstance(v, list) and any(ours(h) for h in v)}):
            have = current.get(ev) if isinstance(current.get(ev), list) else []
            want = [h for h in have if not ours(h)]
            if ev in events:
                want.append({"command": hook, "timeout": 20})
            if have != want:
                if want:
                    run("set", "hooks." + ev, json.dumps(want))
                else:
                    run("unset", "hooks." + ev)
        allow_path = os.path.join(home, "shell-hooks-allowlist.json")
        try:
            allow = json.load(open(allow_path))
        except (OSError, ValueError):
            allow = {}
        if not isinstance(allow, dict) or not isinstance(allow.get("approvals"), list):
            allow = {"approvals": []}
        have = {(a.get("event"), a.get("command")) for a in allow["approvals"] if isinstance(a, dict)}
        now = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        missing = [{"event": ev, "command": hook, "approved_at": now} for ev in events if (ev, hook) not in have]
        if missing:
            allow["approvals"] += missing
            tmp = allow_path + ".bromure-tmp"
            with open(tmp, "w") as f:
                json.dump(allow, f, indent=2)
            os.chmod(tmp, 0o600)
            os.replace(tmp, allow_path)
    flush()
    sys.exit(0 if ok else 3)
    BROMURE_HERMES_APPLY
        # Stamped with config.yaml and .env as the apply left them.
        _bromure_hermes_stamp > "$_h/.bromure-applied"
    }
    #    A board task (`--bromure-task=wt/<slug>`, from agentd): its own
    #    Hermes profile, bt-<slug> (cloned from the user's on first use),
    #    which carries the task's board tools.
    _bromure_hermes_task_home() {
        local _s="${1#wt/}" _p
        _p="bt-$_s"
        if [ ${#_p} -gt 64 ]; then
            _p="bt-${_s:0:52}-$(printf '%s' "$_s" | sha256sum | cut -c1-8)"
        fi
        if [ ! -e "$HOME/.hermes/profiles/$_p" ]; then
            shift
            command env "$@" -u BROMURE_HERMES_API_KEY hermes profile create "$_p" --clone >/dev/null 2>&1 \\
                || mkdir -p "$HOME/.hermes/profiles/$_p"
        fi
        printf '%s' "$HOME/.hermes/profiles/$_p"
    }
    #    A chat in a tab: its own Hermes profile, tab-<window> (cloned from
    #    the user's on first use). Hermes starts MCP servers from a gateway
    #    that serves every home, never from the tab, so the delegation
    #    shim can't see its tab's tmux pane: it reads its window from the
    #    home (bromure-window, written by the wrapper), and a home is one
    #    window's at a time. A resumed session goes back to the home that
    #    holds it, when no other window's chat is using that home. Prints
    #    the home; fails outside tmux.
    _bromure_hermes_tab_home() {
        local _sid="$1" _w _p _h _r="$HOME/.hermes" _f _cloned=""
        shift
        [ -n "${TMUX_PANE:-}" ] || return 1
        if [ -n "$_sid" ] && _h=$(_bromure_hermes_session_home "$_sid") && [ -n "$_h" ] \\
                && _bromure_hermes_claim "$_h"; then
            printf '%s' "$_h"
            return 0
        fi
        _w=$(tmux display-message -p -t "$TMUX_PANE" '#{window_index}' 2>/dev/null)
        case "$_w" in ''|*[!0-9]*) return 1 ;; esac
        _p="tab-$_w"
        _h="$_r/profiles/$_p"
        if [ ! -e "$_h/config.yaml" ]; then
            # The user's own settings applied first, so the clone has them
            # (and, with the same files, the same stamp: no second apply).
            _bromure_hermes_apply "$@" >/dev/null 2>&1
            # A bare folder in its place -- Hermes's gateway reopens every
            # home it ever served, a deleted one too, with a log, a lock, a
            # stock SOUL.md -- is one `profile create` refuses. Moved aside
            # (hidden: no gateway serves a dot-name; kept: Hermes never
            # deletes one) so Hermes's own clone makes the profile. Never
            # one with anything of the user's: its config, keys, login or
            # conversations.
            if [ -d "$_h" ] && [ ! -e "$_h/.env" ] && [ ! -e "$_h/auth.json" ] && [ ! -e "$_h/state.db" ]; then
                mv "$_h" "$_r/profiles/.bromure-stale-$_p-$(date +%s)-$$" 2>/dev/null
            fi
            if command env "$@" -u BROMURE_HERMES_API_KEY hermes profile create "$_p" --clone >/dev/null 2>&1 \\
                    && [ -e "$_h/config.yaml" ]; then
                _cloned=1
            else
                mkdir -p "$_h"
            fi
            # Hermes starts the new home's MCP servers as it appears: its
            # window now, not after the settings step (seconds later).
            printf 'w%s\\n' "$_w" > "$_h/bromure-window"
            # Bromure's own files the settings step reads back (the MCP
            # servers it set, the hooks it approved, the catalog its Nous
            # default comes from). Never the user's config.yaml or .env by
            # hand: Hermes's clone strips their messaging channels (bot
            # tokens, allowlists, platform sections) -- a raw copy would hand
            # this tab's gateway the user's bots. A home Hermes didn't clone
            # gets the settings step instead.
            for _f in shell-hooks-allowlist.json .bromure-mcp.json cache/model_catalog.json; do
                if [ -e "$_r/$_f" ] && [ ! -e "$_h/$_f" ]; then
                    mkdir -p "$(dirname "$_h/$_f")" && cp -p "$_r/$_f" "$_h/$_f"
                fi
            done
            # Hermes cloned the user's settings and they're applied (their
            # stamp is current): so are the clone's -- stamped as such, no
            # second settings step (a dozen seconds) in every new tab. Not
            # when the user's step failed, nor for a home Hermes didn't
            # clone: the tab's own step then runs.
            if [ -n "$_cloned" ] && [ -s "$_r/.bromure-applied" ] \\
                    && [ "$(cat "$_r/.bromure-applied")" = "$(HERMES_HOME= _bromure_hermes_stamp)" ]; then
                HERMES_HOME="$_h" _bromure_hermes_stamp > "$_h/.bromure-applied"
            fi
        fi
        _bromure_hermes_claim "$_h" || return 1
        printf '%s' "$_h"
    }
    #    Whether this run is a chat (a tab's conversation), not a subcommand
    #    (auth, config, model, sessions, ...: the user's own home) nor a
    #    profile the user picked.
    _bromure_hermes_is_chat() {
        local _x
        for _x in "$@"; do
            case "$_x" in -p|--profile|--profile=*|-p?*) return 1 ;; esac
        done
        case "${1:-}" in ''|chat|-*) return 0 ;; esac
        return 1
    }
    #    The session id a run resumes (`--resume <id>`, `-r <id>`,
    #    `--resume=<id>`), printed; nothing for any other run.
    _bromure_hermes_resume_id() {
        local _id=""
        while [ $# -gt 0 ]; do
            case "$1" in
                --resume|-r) _id="${2:-}"; break ;;
                --resume=*) _id="${1#--resume=}"; break ;;
            esac
            shift
        done
        case "$_id" in [A-Za-z0-9]*) ;; *) return 0 ;; esac
        case "$_id" in *[!A-Za-z0-9_.-]*|*..*) return 0 ;; esac
        printf '%s' "$_id"
    }
    #    The Hermes home whose sessions include $1 (the user's, then each
    #    profile's), printed; nothing when none does.
    _bromure_hermes_session_home() {
        python3 - "$1" <<'BROMURE_HERMES_SESSION_HOME' 2>/dev/null
    import glob, os, sqlite3, sys, urllib.parse
    sid, root = sys.argv[1], os.path.expanduser("~/.hermes")
    for home in [root] + sorted(glob.glob(os.path.join(root, "profiles", "*"))):
        db = os.path.join(home, "state.db")
        if not os.path.isfile(db):
            continue
        try:
            con = sqlite3.connect("file:" + urllib.parse.quote(db) + "?mode=ro", uri=True, timeout=2)
            try:
                if con.execute("SELECT 1 FROM sessions WHERE id = ? LIMIT 1", (sid,)).fetchone():
                    print(home)
                    sys.exit(0)
            finally:
                con.close()
        except sqlite3.Error:
            continue
    BROMURE_HERMES_SESSION_HOME
    }
    #    Hold home $1 until this chat ends: an exclusive flock(2) on
    #    $1/.bromure-lease, kept on the shell's fd 197 (never passed on to
    #    Hermes; `hermes()` lets go once its chat exits, the kernel when
    #    the tab's shell dies). Every chat Bromure lets run holds it, so
    #    one home is one chat at a time -- another pane of the same window
    #    too: a chat let in beside the holder without a lease of its own
    #    was unguarded once the holder exited, and another window could
    #    take the home from under it.
    _bromure_hermes_lease() {
        [ -n "$1" ] || return 1
        exec 197<>"$1/.bromure-lease" || return 1
        if python3 -c 'import fcntl; fcntl.flock(197, fcntl.LOCK_EX | fcntl.LOCK_NB)' 2>/dev/null; then
            _lease=1
            return 0
        fi
        exec 197>&-
        return 1
    }
    #    Make home $1 this tab window's: fails when a chat from another
    #    window is using it (one home, one window: its delegation tools
    #    speak for the window the home names).
    _bromure_hermes_claim() {
        [ -n "$1" ] || return 1
        python3 - "$1" "${TMUX_PANE:-}" <<'BROMURE_HERMES_CLAIM' 2>/dev/null
    import json, os, subprocess, sys
    home = os.path.realpath(sys.argv[1])
    pane = sys.argv[2]
    root = os.path.realpath(os.path.expanduser("~/.hermes"))
    me = (os.getpid(), os.getppid())
    windows = {}

    def window_of(p):
        if not p:
            return ""
        if p not in windows:
            try:
                out = subprocess.run(["tmux", "display-message", "-p", "-t", p, "#{window_index}"],
                                     capture_output=True, text=True, timeout=5).stdout.strip()
            except Exception:
                out = ""
            windows[p] = out if out.isdigit() else ""
        return windows[p]

    def environ_of(pid):
        try:
            with open("/proc/%d/environ" % pid, "rb") as f:
                raw = f.read()
        except OSError:
            return {}
        env = {}
        for kv in raw.split(b"\\0"):
            k, sep, v = kv.partition(b"=")
            if sep:
                env[k.decode(errors="replace")] = v.decode(errors="replace")
        return env

    def home_of(words, env):
        if "--profile" in words:
            i = words.index("--profile")
            name = words[i + 1] if i + 1 < len(words) else ""
            if name and name != "default":
                return os.path.join(root, "profiles", name)
            if name == "default":
                return root
        h = env.get("HERMES_HOME") or ""
        return os.path.realpath(h) if os.path.isabs(h) else root

    mine = window_of(pane)
    if not mine:
        sys.exit(1)
    # Hermes's own record of the chats on this home (the hook reads it too).
    try:
        with open(os.path.join(home, "runtime", "active_sessions.json")) as f:
            entries = json.load(f).get("entries") or []
    except (OSError, ValueError, AttributeError):
        entries = []
    for e in entries:
        try:
            pid = int(e.get("pid"))
        except (AttributeError, TypeError, ValueError):
            continue
        if pid in me or not os.path.exists("/proc/%d" % pid):
            continue
        if window_of(environ_of(pid).get("TMUX_PANE") or "") != mine:
            sys.exit(1)
    # And any chat process on it: the launcher (a script, or inline code),
    # `-m hermes_cli.main`, the TUI's gateway child. A gateway is none of
    # them: one serves every home.
    for d in os.listdir("/proc"):
        if not d.isdigit() or int(d) in me:
            continue
        try:
            with open("/proc/%s/cmdline" % d, "rb") as f:
                words = [w.decode(errors="replace") for w in f.read().split(b"\\0") if w]
            with open("/proc/%s/comm" % d, "rb") as f:
                comm = f.read().decode(errors="replace").strip()
        except OSError:
            continue
        if not comm.startswith("python") and comm != "hermes":
            continue
        if "hermes_cli.main" in words and "gateway" in words:
            continue
        cli = any(os.path.basename(w) == "hermes" for w in words[:3]) \\
            or ("-c" in words[:3] and any("hermes_bootstrap" in w for w in words[:4])) \\
            or "hermes_cli.main" in words or any("tui_gateway" in w for w in words)
        if not cli or any("hermes-hook" in w for w in words):
            continue
        env = environ_of(int(d))
        if home_of(words, env) == home and window_of(env.get("TMUX_PANE") or "") != mine:
            sys.exit(1)
    sys.exit(0)
    BROMURE_HERMES_CLAIM
    }
    #    A profile signs in with the user's own login: Hermes keeps it in
    #    each home's auth.json (a clone takes none), so a newer one of the
    #    user's is copied in before each run.
    _bromure_hermes_sync_auth() {
        local _h="${HERMES_HOME:-}" _r="$HOME/.hermes"
        [ -n "$_h" ] && [ "$_h" != "$_r" ] && [ -d "$_h" ] || return 0
        if [ -s "$_r/auth.json" ] && { [ ! -e "$_h/auth.json" ] || [ "$_r/auth.json" -nt "$_h/auth.json" ]; }; then
            install -m 600 "$_r/auth.json" "$_h/auth.json" 2>/dev/null || true
        fi
    }
    #    The base image carries Hermes in /opt/hermes, installed as root
    #    when the image was built. Its code and runtime are shared, but each
    #    data root needs a dependency environment of its own, which Hermes's
    #    first-launch sync refuses to build for a user who doesn't own the
    #    checkout. `hermes pm repair` builds it from /opt's runtime instead,
    #    its packages from the image's payload cache (/opt/hermes/uv-cache):
    #    seconds, nothing downloaded but the index's answers, nothing written
    #    under /opt but its install lock. Done once per data root, and again
    #    when the image brings another Hermes.
    _bromure_hermes_opt() {
        case "$(readlink -f "$(type -P hermes)" 2>/dev/null)" in
            /opt/hermes/*) return 0 ;;
        esac
        return 1
    }
    _bromure_hermes_opt_ready() {
        _bromure_hermes_opt || return 0
        local _h="${HERMES_HOME:-$HOME/.hermes}" _s
        _s=$(cat /opt/hermes/hermes-agent/install-stamp.json /opt/hermes/hermes-agent/.hermes-bootstrap-complete 2>/dev/null | sha256sum | cut -c1-64)
        [ "$(cat "$_h/.bromure-opt-repaired" 2>/dev/null)" = "$_s" ] && return 0
        mkdir -p "$_h" || return 1
        # The image's default config, so a fresh data root reads Hermes's
        # defaults rather than nothing.
        if [ ! -e "$_h/config.yaml" ] && [ -r /opt/hermes/config.yaml ]; then
            install -m 600 /opt/hermes/config.yaml "$_h/config.yaml"
        fi
        echo "[bromure-ac] preparing Hermes Agent for this workspace…"
        # Twice at most: it still asks the package index about versions (the
        # packages themselves come from the image), and one network hiccup
        # shouldn't leave the workspace without its agent.
        if command hermes pm repair >>/tmp/bromure-tool-install.log 2>&1 \\
            || { sleep 3; command hermes pm repair >>/tmp/bromure-tool-install.log 2>&1; }; then
            printf '%s\\n' "$_s" > "$_h/.bromure-opt-repaired"
            return 0
        fi
        echo "[bromure-ac] Hermes setup failed (see /tmp/bromure-tool-install.log)"
        return 1
    }
    #    The `/model` that puts a resumed session on the workspace's model
    #    (printed; fails when there's nothing to do): only for a bare resume
    #    (`--resume <id>`, `-r <id>`, `-c`, `--continue`, with or without
    #    --yolo) -- anything else on the line is the user's own.
    _bromure_hermes_resume_model() {
        local _r="" _v
        while [ $# -gt 0 ]; do
            case "$1" in
                --resume|-r) [ $# -ge 2 ] || return 1; _r=1; shift ;;
                --resume=*|-c|--continue) _r=1 ;;
                --yolo) ;;
                *) return 1 ;;
            esac
            shift
        done
        [ -n "$_r" ] && [ -r /mnt/bromure-meta/hermes-settings.json ] || return 1
        _v=$(python3 -c '
    import json, re
    m = json.load(open("/mnt/bromure-meta/hermes-settings.json")).get("model") or {}
    model, prov = str(m.get("default") or ""), str(m.get("provider") or "")
    ok = re.compile("[A-Za-z0-9._/:@+-]+")
    if model and prov not in ("", "auto") and ok.fullmatch(model) and ok.fullmatch(prov):
        print("/model " + model + " --provider " + prov + " --session")
    ' 2>/dev/null) && [ -n "$_v" ] || return 1
        printf '%s' "$_v"
    }
    #    What Hermes's composer in tmux pane $1 holds (printed): its last
    #    `❯ ` row, less the italic placeholder Hermes draws in an empty one.
    #    Fails (2) with no composer on screen. With $2: whether the composer
    #    holds exactly $2 (fails 1 if not) -- read across the rows Hermes
    #    wraps it onto: it cuts long input at the pane's width, character by
    #    character, and carries on at the next row's first column -- and
    #    nothing typed after it: the cursor sits right after it. Fails 3 when
    #    $2 ends a row exactly: then nothing on screen tells whether more
    #    input follows (see below), and the caller must make it end elsewhere.
    _bromure_hermes_composer() {
        local _w
        _w=$(tmux display-message -p -t "$1" '#{pane_width} #{cursor_x} #{cursor_y}' 2>/dev/null)
        tmux capture-pane -p -e -t "$1" 2>/dev/null | python3 -c '
    import re, sys, unicodedata
    esc, glyph = chr(27), chr(0x276F) + " "
    geo = (sys.argv[1] if len(sys.argv) > 1 else "").split()
    width, cx, cy = (int(g) for g in geo) if len(geo) == 3 and all(g.isdigit() for g in geo) else (0, 0, 0)
    want = sys.argv[2] if len(sys.argv) > 2 else None
    lines = sys.stdin.read().split(chr(10))
    at = [n for n, l in enumerate(lines) if glyph in l]
    if not at:
        sys.exit(2)
    def visible(row):
        italic, text = False, ""
        for sgr, ch in re.findall(esc + "[[]([0-9;]*)m|([^" + esc + "])", row):
            if ch:
                text += "" if italic else ch
                continue
            codes, i = (sgr or "0").split(";"), 0
            while i < len(codes):
                if codes[i] in ("38", "48", "58"):
                    i += 5 if codes[i + 1:i + 2] == ["2"] else 3
                    continue
                if codes[i] in ("", "0", "23"):
                    italic = False
                elif codes[i] == "3":
                    italic = True
                i += 1
        return text
    def cols(s):
        return sum(0 if unicodedata.combining(c) else 2 if unicodedata.east_asian_width(c) in "WF" else 1 for c in s)
    head, first = lines[at[-1]].split(glyph, 1)
    if want is None:
        print(visible(first).strip())
        sys.exit(0)
    if width <= 0:
        sys.exit(1)
    # Lay $2 out as Hermes would after its prompt, then compare row by row
    # (tmux drops the blanks that end a row).
    rows, used = [""], cols(visible(head)) + 2
    for c in want:
        if used + cols(c) > width:
            rows.append("")
            used = 0
        rows[-1] += c
        used += cols(c)
    shown = [visible(first)] + [visible(l) for l in lines[at[-1] + 1:at[-1] + len(rows) + 1]]
    if [r.rstrip() for r in shown[:len(rows)]] != [r.rstrip() for r in rows]:
        sys.exit(1)
    # Nothing typed after it (the rows do not tell: tmux drops trailing
    # blanks, and what follows a full row may be the next row of input or
    # the row under the composer, whatever the skin draws there): the
    # cursor sits right after the text. Not for a text ending a row
    # exactly: Hermes then parks the cursor above the composer, and does
    # the same with one or more full rows of input after it -- so no answer
    # (3), rather than a yes nothing backs.
    if used >= width:
        sys.exit(3)
    last = at[-1] + len(rows) - 1
    sys.exit(0 if (cx, cy) == (used, last) else 1)
    ' "$_w" ${2+"$2"}
    }
    #    Whether Hermes is what terminal $1 runs in the foreground: a
    #    process of the terminal's foreground group (pgid = tpgid) that isn't
    #    a shell. This probe runs on that terminal too, as a background job,
    #    so its own ps and awk are never in that group; the bracket keeps
    #    awk's pattern from matching its own command line all the same.
    _bromure_hermes_foreground() {
        ps -t "$1" -o pgid=,tpgid=,args= 2>/dev/null | awk '
            $1 == $2 && $3 !~ "^-?(.*/)?(ba|da|z)?sh$" && /herm[e]s/ { found = 1 }
            END { exit !found }'
    }
    #    Type $2 (the resume's `/model`) into the Hermes that is starting in
    #    tmux pane $1, once its composer is up and empty, then send it. The
    #    screen must have changed since the start (an earlier Hermes's last
    #    frame shows a composer too) and a Hermes must run on the pane's
    #    terminal. Never types over the user's own text; gives up after a
    #    minute, and sends nothing it doesn't then see in the composer.
    _bromure_hermes_type_model() {
        local _p="$1" _m="$2" _i=0 _j _c _tty _first
        _tty=$(tmux display-message -p -t "$_p" '#{pane_tty}' 2>/dev/null) || return 0
        _tty="${_tty#/dev/}"
        _first=$(tmux capture-pane -p -t "$_p" 2>/dev/null)
        while [ "$_i" -lt 120 ]; do
            sleep 0.5; _i=$((_i + 1))
            [ "$(tmux capture-pane -p -t "$_p" 2>/dev/null)" != "$_first" ] || continue
            _c=$(_bromure_hermes_composer "$_p") || continue
            [ -z "$_c" ] || return 0
            _bromure_hermes_foreground "$_tty" || continue
            tmux send-keys -t "$_p" -l -- "$_m" || return 0
            for _j in 1 2 3 4 5 6 7 8 9 10; do
                sleep 0.2
                _bromure_hermes_composer "$_p" "$_m"
                case $? in
                    0) tmux send-keys -t "$_p" Enter; return 0 ;;
                    # It ends a row exactly, where the check can't see past
                    # it: one more blank (Hermes strips it) ends it inside
                    # the next row, where it can.
                    3) tmux send-keys -t "$_p" -l -- " " || return 0; _m="$_m " ;;
                esac
            done
            return 0
        done
    }
    hermes() {
        if ! type -P hermes >/dev/null 2>&1; then
            _bromure_install_tool hermes || return 127
        fi
        case "${1:-}" in
            update|upgrade)
                # /opt's Hermes is root's, and its updater refuses anyone
                # else: install this user's own copy, which takes over (its
                # launcher is first on PATH) and updates itself from then on.
                if _bromure_hermes_opt; then
                    _bromure_install_tool hermes; return
                fi ;;
        esac
        _bromure_hermes_opt_ready || return 1
        case "${1:-}" in
            uninstall|--version|-V|help|-h|--help) command hermes "$@"; return ;;
        esac
        local _u=() _v _k="" _a=() _t=""
        if [ -r /mnt/bromure-meta/hermes-env-unset ]; then
            while IFS= read -r _v; do
                [ -n "$_v" ] && _u+=(-u "$_v")
            done < /mnt/bromure-meta/hermes-env-unset
        fi
        for _v in "$@"; do
            case "$_v" in
                --bromure-task=wt/*) _t="${_v#--bromure-task=}" ;;
                *) _a+=("$_v") ;;
            esac
        done
        set -- "${_a[@]}"
        case "$_t" in wt/[a-z0-9]*) ;; *) _t="" ;; esac
        case "${_t#wt/}" in *[!a-z0-9-]*) _t="" ;; esac
        # Only a home this tab just claimed gets its window: a chat's
        # identity is never rewritten by a home another tab holds, nor by
        # a command that isn't a chat (`hermes config`, `sessions`, …).
        local _claimed=""
        if [ -n "$_t" ]; then
            local -x HERMES_HOME BROMURE_HERMES_TASK="$_t"
            HERMES_HOME=$(_bromure_hermes_task_home "$_t" "${_u[@]}")
            if [ -n "${TMUX_PANE:-}" ]; then
                if ! _bromure_hermes_claim "$HERMES_HOME"; then
                    echo "[bromure-ac] this task's Hermes is running in another tab; open it there." >&2
                    return 1
                fi
                _claimed=1
            fi
        elif [ -n "${HERMES_HOME:-}" ] && [ "${BROMURE_AC_REGISTER:-}" != 1 ] \\
                && [ -n "${TMUX_PANE:-}" ] && _bromure_hermes_is_chat "$@"; then
            # A home the user chose: still one tab's at a time.
            if ! _bromure_hermes_claim "$HERMES_HOME"; then
                echo "[bromure-ac] the Hermes home $HERMES_HOME is in use by another tab's Hermes; quit it there first." >&2
                return 1
            fi
            _claimed=1
        elif [ -z "${HERMES_HOME:-}" ] && [ "${BROMURE_AC_REGISTER:-}" != 1 ] \\
                && [ -n "${TMUX_PANE:-}" ] && _bromure_hermes_is_chat "$@"; then
            # Never the shared home instead: its gateway would give this
            # tab another tab's identity.
            local _th
            if ! _th=$(_bromure_hermes_tab_home "$(_bromure_hermes_resume_id "$@")" "${_u[@]}") \\
                    || [ -z "$_th" ]; then
                echo "[bromure-ac] couldn't give this tab its own Hermes home (another tab's Hermes is using it); try again in a moment." >&2
                return 1
            fi
            local -x HERMES_HOME="$_th"
            _claimed=1
        fi
        _bromure_hermes_sync_auth
        # A sign-in machine only runs `hermes auth add nous`: the workspace
        # settings (provider, MCP servers, hooks) are a dozen `hermes config`
        # runs for nothing there, ahead of the sign-in page.
        [ "${BROMURE_AC_REGISTER:-}" = 1 ] || _bromure_hermes_apply "${_u[@]}"
        # The window this home's chat runs in, for its delegation tools
        # (Hermes's MCP servers never see the tab's tmux pane) -- under the
        # home's lease, held until the chat ends: the claim above only sees
        # chats already running, and two tabs resuming one session at once
        # both passed it. After the settings step, so nothing it starts
        # inherits the lease.
        local _lease=""
        if [ -n "$_claimed" ] && [ -n "${HERMES_HOME:-}" ]; then
            if ! _bromure_hermes_lease "$HERMES_HOME"; then
                echo "[bromure-ac] the Hermes home $HERMES_HOME is in use by another Hermes chat (in another tab, or another pane of this one); quit it there first." >&2
                return 1
            fi
            local _win
            _win=$(tmux display-message -p -t "$TMUX_PANE" '#{window_index}' 2>/dev/null)
            case "$_win" in
                ''|*[!0-9]*) rm -f "$HERMES_HOME/bromure-window" ;;
                *) printf 'w%s\\n' "$_win" > "$HERMES_HOME/bromure-window.tmp" \\
                       && mv -f "$HERMES_HOME/bromure-window.tmp" "$HERMES_HOME/bromure-window" ;;
            esac
        fi
        # A resumed session runs on the model it was stored with, not
        # config.yaml's, and Hermes refuses --provider / -m on a resume. A
        # session begun on another provider (a local model, before the
        # workspace moved to Nous Portal) then wanted that provider's key,
        # hidden from it: "No API key for the custom endpoint". Bromure's
        # own resume (nothing but the resume and --yolo) moves it to the
        # workspace's model with Hermes's session-only /model, typed into
        # the composer once Hermes is up -- what Hermes itself says to do
        # after a resume. Not `chat --query`: a seeded query goes in
        # literally, as a turn on the old model.
        local _rm
        if [ -n "${TMUX_PANE:-}" ] && [ -t 0 ] \
                && _rm=$(_bromure_hermes_resume_model "$@"); then
            ( exec 197>&-; _bromure_hermes_type_model "$TMUX_PANE" "$_rm" </dev/null >/dev/null 2>&1 & )
        fi
        [ -r /mnt/bromure-meta/hermes-key-var ] && _k=$(head -1 /mnt/bromure-meta/hermes-key-var 2>/dev/null)
        # Hermes never holds the lease (fd 197): the gateway it may start
        # outlives the chat and would keep the home leased for good.
        local _rc
        if [ -n "$_k" ] && [ -n "${BROMURE_HERMES_API_KEY:-}" ]; then
            command env "${_u[@]}" -u BROMURE_HERMES_API_KEY "$_k=$BROMURE_HERMES_API_KEY" hermes "$@" 197>&-
        else
            command env "${_u[@]}" -u BROMURE_HERMES_API_KEY hermes "$@" 197>&-
        fi
        _rc=$?
        [ -z "$_lease" ] || exec 197>&-
        return $_rc
    }

    #  • The Nous Portal sign-in (RegistrationLaunch.nousLoginCommand). The
    #    shared copy Hermes keeps of its last Nous login goes first: with one
    #    there, `auth add` stops to ask "Import these credentials? [Y/n]" --
    #    nobody answers that in a hidden tab. In a throwaway sign-in machine
    #    the home is a folder shared from the Mac, and Hermes's first run
    #    from /opt writes its per-user runtime (~470 MB) into its data root:
    #    over that share, a minute or more before the sign-in page. There it
    #    gets a data root on the machine's own disk, and the login is copied
    #    to ~/.hermes/auth.json, where the Mac picks it up, as it lands.
    _bromure_nous_signin() {
        rm -f ~/.hermes/shared/nous_auth.json
        if [ "${BROMURE_AC_REGISTER:-}" != 1 ] || ! _bromure_hermes_opt; then
            hermes auth add nous --type oauth; return
        fi
        local -x HERMES_HOME=/var/tmp/bromure-hermes-signin
        local _rc _w
        mkdir -p "$HERMES_HOME" ~/.hermes && chmod 700 "$HERMES_HOME" || return 1
        rm -f "$HERMES_HOME/shared/nous_auth.json"
        ( while sleep 1; do
              if [ -s "$HERMES_HOME/auth.json" ] && [ "$HERMES_HOME/auth.json" -nt ~/.hermes/auth.json ]; then
                  install -m 600 "$HERMES_HOME/auth.json" ~/.hermes/auth.json
              fi
          done ) &
        _w=$!
        hermes auth add nous --type oauth
        _rc=$?
        kill "$_w" 2>/dev/null; wait "$_w" 2>/dev/null
        if [ -s "$HERMES_HOME/auth.json" ] && [ "$HERMES_HOME/auth.json" -nt ~/.hermes/auth.json ]; then
            install -m 600 "$HERMES_HOME/auth.json" ~/.hermes/auth.json
        fi
        return $_rc
    }

    # Auto-launch the agent on the FIRST interactive shell of this VM
    # session only. Subsequent kitty tabs / new windows / nested shells
    # all skip the launch and land at plain bash. The marker lives in
    # /tmp so it resets across reboots.
    _bromure_marker=/tmp/.bromure-ac-agent-launched
    # Auto-launch the agent ONLY in a registration VM (BROMURE_AC_REGISTER=1),
    # so a throwaway login VM kicks off `claude`/`codex` automatically. Normal
    # sessions intentionally land at a plain shell — the user starts the agent
    # themselves. Gated to once per boot by the marker; `-t 1` (interactive
    # terminal) is used instead of `$SHLVL=1` because the kitty's bash runs at
    # SHLVL 2 (login shell → startx → openbox → kitty adds a level).
    # Worktree tab: the host opens this window with BROMURE_AC_WT_TOOL set (see
    # `worktree-create`). Run that tool here — this branch runs regardless of
    # the primary-tab marker, so a worktree sub-agent always starts even though
    # the first tab already claimed the marker. All the env/MCP/token setup
    # above has already run for this interactive shell.
    if [ -n "${BROMURE_AC_WT_TOOL:-}" ] && [ -t 1 ]; then
        _wt_tool="$BROMURE_AC_WT_TOOL"; unset BROMURE_AC_WT_TOOL
        # Pin the agent's start dir to the checkout root the guest agent
        # chose. tmux already opens the window there (-c), but the agent
        # must never inherit a drifted $PWD — an agent started in a
        # subfolder scopes itself to that subfolder.
        _wt_dir="${BROMURE_AC_WT_DIR:-}"; unset BROMURE_AC_WT_DIR
        if [ -n "$_wt_dir" ] && [ -d "$_wt_dir" ]; then
            cd -- "$_wt_dir" 2>/dev/null || true
        fi
        # Extra CLI flags for THIS launch only, decided host-side by agentd
        # (empty for manual worktrees; the unattended-automation path passes
        # each tool's skip-confirmation flag so the "trust this folder" /
        # permission prompt can't hang the run). Captured and unset before the
        # tool runs, so it never leaks to the agent, a subshell, or the next
        # command — and .bashrc holds no knowledge of what the flags mean.
        # Flags have no spaces, so $_wt_flags is left unquoted to word-split
        # (empty → nothing).
        _wt_flags="${BROMURE_AC_WT_FLAGS:-}"; unset BROMURE_AC_WT_FLAGS
        if ! command -v "$_wt_tool" >/dev/null 2>&1; then
            _bromure_install_tool "$_wt_tool" || true
            hash -r 2>/dev/null || true
        fi
        # Resuming a Claude session that never got a conversation in this
        # folder: `--continue` would die on "No conversation found to
        # continue" — start it fresh instead. (Claude keeps a folder's
        # conversations under its path with every non-alphanumeric as "-".)
        case " $_wt_flags " in *" --continue "*)
            if [ "$_wt_tool" = "claude" ] && ! ls "$HOME/.claude/projects/$(pwd | sed 's/[^A-Za-z0-9]/-/g')"/*.jsonl >/dev/null 2>&1; then
                _wt_flags=$(printf '%s' " $_wt_flags " | sed 's/ --continue / /')
            fi ;;
        esac
        # Type $1 into this tab's agent once it is up, with a beat for its
        # input box to draw — a fallback for a launch that hands Kimi its
        # opening message here (the host types board messages itself).
        # "Up" is read from the pane's process list: an agent started from
        # this file runs in the shell's process group, so tmux's
        # pane_current_command keeps naming bash while it runs.
        _bromure_type_when_up() {
            _tw_pane="${TMUX_PANE:-}"
            [ -n "$_tw_pane" ] || return 0
            _tw_tty=$(tmux display-message -p -t "$_tw_pane" '#{pane_tty}' 2>/dev/null)
            _tw_tty="${_tw_tty#/dev/}"
            _tw_i=0
            while [ "$_tw_i" -lt 180 ]; do
                sleep 1; _tw_i=$((_tw_i + 1))
                ps -t "$_tw_tty" -o args= 2>/dev/null | grep -v -E '^-?(bash|sh)( |$)' \\
                    | grep -q -E '(^|[^A-Za-z0-9])kimi([^A-Za-z]|$)' || continue
                sleep 4
                tmux send-keys -t "$_tw_pane" -l -- "$1" && sleep 1 \\
                    && tmux send-keys -t "$_tw_pane" Enter
                return 0
            done
        }
        _wt_interactive="${BROMURE_AC_WT_INTERACTIVE:-}"; unset BROMURE_AC_WT_INTERACTIVE
        # Kimi's approval mode for an interactive launch: the workspace's
        # setting, staged by the host (Never Ask = --auto, the default; Ask
        # When Needed = --yolo). Without one Kimi starts in "Always Ask" and
        # prompts for every command and MCP tool. A launch whose flags already
        # carry a mode (the host's own session launches) keeps it — Kimi
        # refuses --auto and --yolo together.
        _kimi_mode=--auto
        case "$(cat /mnt/bromure-meta/kimi-approvals 2>/dev/null)" in --yolo) _kimi_mode=--yolo ;; esac
        case " $_wt_flags " in *" --auto "*|*" --yolo "*) _kimi_mode= ;; esac
        if command -v "$_wt_tool" >/dev/null 2>&1; then
            # Say "in worktree" only for a linked git worktree (its git dir
            # differs from the shared common dir) — a plain session runs in
            # the folder itself.
            _wt_where=
            if [ "$(git rev-parse --path-format=absolute --git-dir 2>/dev/null)" != \\
                 "$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" ]; then
                _wt_where=' in worktree'
            fi
            printf '\\033[2m[bromure-ac] starting %s%s…\\033[0m\\n' "$_wt_tool" "$_wt_where"
            if [ "$_wt_tool" = "kimi" ] && [ -n "$_wt_interactive" ]; then
                # A coding-board task (agentd sets BROMURE_AC_WT_INTERACTIVE):
                # Kimi must stay in its TUI so review feedback and the
                # landing brief reach the SAME conversation — the one-shot
                # --prompt run exits and leaves a bare shell, where typed
                # feedback ran as bash commands. $_kimi_mode is the
                # workspace's approval mode (refused with --prompt, fine
                # here). The host types the
                # opening message in once the TUI is up; a prompt handed over
                # here anyway is typed by the fallback above. -c (a
                # resume) stays in $_wt_flags.
                if [ -n "${BROMURE_AC_WT_PROMPT:-}" ]; then
                    _wt_prompt=$(printf '%s' "$BROMURE_AC_WT_PROMPT" | base64 -d 2>/dev/null)
                    unset BROMURE_AC_WT_PROMPT
                    ( _bromure_type_when_up "$_wt_prompt" </dev/null >/dev/null 2>&1 & )
                fi
                "$_wt_tool" $_wt_flags $_kimi_mode
                _wt_rc=$?
            elif [ -n "${BROMURE_AC_WT_PROMPT:-}" ]; then
                _wt_prompt=$(printf '%s' "$BROMURE_AC_WT_PROMPT" | base64 -d 2>/dev/null)
                unset BROMURE_AC_WT_PROMPT
                if [ "$_wt_tool" = "kimi" ]; then
                    # kimi refuses positional prompts outright ("unknown
                    # command"); its --prompt one-shot mode is the only way to
                    # hand it an initial task, runs fully autonomously by
                    # design, and ERRORS if combined with --yolo/--auto — so
                    # the flags are dropped. The = form binds a prompt that
                    # starts with "-" unambiguously. The process exits when
                    # the turn completes — its own Stop hook reports done,
                    # and so does the clean-exit path below.
                    # A landing hand-off resumes kimi's own conversation
                    # (-c, the one flag kept).
                    case " $_wt_flags " in
                        *" -c "*) "$_wt_tool" -c --prompt="$_wt_prompt" ;;
                        *) "$_wt_tool" --prompt="$_wt_prompt" ;;
                    esac
                    _wt_rc=$?
                    # One-shot mode exits when the turn ends, dropping to this
                    # shell. Point the way back in — the session is still there.
                    [ "$_wt_rc" -eq 0 ] && printf \\
                        '\\033[2m[bromure-ac] run finished — `kimi -c` resumes it interactively\\033[0m\\n'
                elif [ "$_wt_tool" = "omp" ]; then
                    # omp needs an explicit --model to run non-interactively;
                    # the host stages the resolved model (provider default or
                    # local model) in the meta share. --auto-approve (in
                    # $_wt_flags) skips tool prompts; the TUI runs the seeded
                    # message and auto-approves. "--" ends option parsing so a
                    # prompt starting with "-" is the positional message.
                    _omp_model=""
                    [ -r /mnt/bromure-meta/omp-model ] \\
                        && _omp_model=$(cat /mnt/bromure-meta/omp-model 2>/dev/null)
                    if [ -n "$_omp_model" ]; then
                        "$_wt_tool" $_wt_flags --model "$_omp_model" -- "$_wt_prompt"
                    else
                        "$_wt_tool" $_wt_flags -- "$_wt_prompt"
                    fi
                    _wt_rc=$?
                elif [ "$_wt_tool" = "hermes" ]; then
                    # Hermes takes its opening message as `chat --query`: on a
                    # terminal it's sent as the first turn and the session
                    # stays open. Its flags ($_wt_flags: --yolo, -c) go after
                    # the subcommand, which takes them too: -c takes an
                    # optional session name, and would read `chat` as one.
                    # The `=` form keeps a prompt starting with "-" the
                    # query's value.
                    "$_wt_tool" chat --query="$_wt_prompt" $_wt_flags
                    _wt_rc=$?
                else
                    # "--" ends option parsing, so the prompt is unambiguously the
                    # positional argument. Without it a prompt whose first character
                    # is "-" — an automation written as a bullet list, say — is read
                    # as a flag by the agent's own parser, which dies before the run
                    # starts ("error: unknown option '- Generate a report…'").
                    "$_wt_tool" $_wt_flags -- "$_wt_prompt"
                    _wt_rc=$?
                fi
            elif [ "$_wt_tool" = "kimi" ]; then
                # An interactive Kimi with no opening message on its command
                # line (a branch session: the host types it once the TUI is
                # up) — in the workspace's approval mode too.
                "$_wt_tool" $_wt_flags $_kimi_mode
                _wt_rc=$?
            else
                "$_wt_tool" $_wt_flags
                _wt_rc=$?
            fi
            # A nonzero exit means the agent DIED (bad flag, config error,
            # crash) rather than finishing — flag the tab needs-input so the
            # board card turns red instead of sitting "in progress" forever;
            # the error is on screen in this terminal. A clean exit means the
            # agent is genuinely finished, whatever the tool: report done so
            # the tab's dot settles even for agents with no completion hook.
            # (The automation engine still only ACTS on a done from a
            # hook-driven agent — see Profile.Tool.hasReliableDoneSignal.)
            if [ "$_wt_rc" -ne 0 ]; then
                printf '\\033[31m[bromure-ac] %s exited with status %s\\033[0m\\n' "$_wt_tool" "$_wt_rc"
                sh "$HOME/.bromure/agent-status.sh" needsInput 2>/dev/null || true
            else
                sh "$HOME/.bromure/agent-status.sh" done 2>/dev/null || true
            fi
        else
            # Not installed (and the install above failed): the same marker
            # the host's launch watch looks for, so it fails fast.
            printf '\\033[31m[bromure-ac] %s exited with status 127 (command not found)\\033[0m\\n' "$_wt_tool"
            sh "$HOME/.bromure/agent-status.sh" needsInput 2>/dev/null || true
        fi
        unset _wt_tool _wt_prompt _wt_flags _wt_dir _wt_interactive _kimi_mode
    fi

    if [ "$BROMURE_AC_REGISTER" = "1" ] \\
       && [ -t 1 ] \\
       && [ ! -e "$_bromure_marker" ] \\
       && [ -n "$BROMURE_AC_TOOL" ]; then
        if ! command -v "$BROMURE_AC_TOOL" >/dev/null 2>&1; then
            _bromure_install_tool "$BROMURE_AC_TOOL" || true
            # Re-source PATH-affecting bits in case install added bins.
            hash -r 2>/dev/null || true
        fi
        if command -v "$BROMURE_AC_TOOL" >/dev/null 2>&1; then
            : > "$_bromure_marker"
            # Visible breadcrumb so a slow-starting agent doesn't
            # look like a hung black terminal — particularly after
            # a reboot, when /tmp is fresh and this auto-launch
            # path runs again from scratch.
            printf '\\033[2m[bromure-ac] starting %s…\\033[0m\\n' "$BROMURE_AC_TOOL"
            # kimi's TUI does NOT prompt for login on first run (the user
            # would have to type /login); its `kimi login` subcommand drives
            # the device-code flow directly, which is exactly what a
            # registration VM exists for.
            # Each CLI's login subcommand goes straight to the browser
            # hand-off — no wizard in between (see launchRegistrationAgentIfNeeded).
            case "$BROMURE_AC_TOOL" in
                claude) claude auth login --claudeai ;;
                codex)  codex login ;;
                grok)   grok login ;;
                kimi)   kimi login ;;
                # Hermes signs in to Nous Portal (RegistrationLaunch.nousLoginCommand).
                hermes) _bromure_nous_signin ;;
                *)      "$BROMURE_AC_TOOL" ;;
            esac
        fi
    fi
    unset _bromure_marker

    # User customizations.
    [ -f "$HOME/.bashrc.local" ] && . "$HOME/.bashrc.local"
    """

    private static let bashrcLocalSeed = """
    # ~/.bashrc.local — your customizations live here. Anything in this
    # file is sourced at the end of the managed .bashrc and is preserved
    # across Bromure AC updates.
    #
    # Examples:
    #   alias ll='ls -lah'
    #   export EDITOR=nvim
    """

    /// .bash_profile: bash sources this on login shells (agetty autologin
    /// gives us one). On tty1 we exec startx so the user lands in kitty;
    /// any other login shell just sources .bashrc.
    ///
    /// **Hostname change happens here, before startx**, because xauth's
    /// MIT-MAGIC-COOKIE is keyed by the hostname at the moment the X
    /// server initializes. Changing it from xinitrc (after the X server
    /// is up) makes every later X client (openbox, kitty) fail to
    /// authenticate, which collapses the session.
    private static let bashProfileContent = #"""
    # Apply per-profile hostname BEFORE startx — see comment above.
    if [ -r /mnt/bromure-meta/hostname.txt ]; then
        NEW_HOST=$(head -1 /mnt/bromure-meta/hostname.txt | tr -d '[:space:]')
        # Every terminal is a login shell too: only the first one (tty1, at
        # boot) has anything to change. sudo -n everywhere in this file: under
        # the strict sandbox the agent user has no sudo, and a plain sudo
        # prompts for a password on the terminal (>/dev/null doesn't hide
        # the prompt, which goes to the tty).
        if [ -n "$NEW_HOST" ] && [ "$(hostname)" != "$NEW_HOST" ]; then
            # /etc/hosts first, so subsequent sudo calls can resolve.
            NEW_HOSTS=$(mktemp 2>/dev/null || echo /tmp/hosts.new)
            {
                printf '127.0.0.1\tlocalhost %s\n'  "$NEW_HOST"
                printf '::1\tlocalhost %s\n'         "$NEW_HOST"
                printf '127.0.1.1\t%s\n'             "$NEW_HOST"
                printf '\n# Bromure AC: managed at session boot.\n'
            } > "$NEW_HOSTS"
            sudo -n install -m 644 "$NEW_HOSTS" /etc/hosts >/dev/null 2>&1 || true
            rm -f "$NEW_HOSTS"
            sudo -n hostname "$NEW_HOST" >/dev/null 2>&1 || true
            echo "$NEW_HOST" | sudo -n tee /etc/hostname >/dev/null 2>&1 || true
        fi
    fi

    # Headless boot (plan phase 3): on tty1 (the agetty autologin terminal)
    # bootstrap the bromure-agentd systemd unit and hand the session to it —
    # X11/kitty stay on disk but never start. Rewritten whenever the marker
    # line is missing, so existing images converge without a rebuild (agentd's
    # task_fix_systemd_unit is the twin for images that don't reboot — keep
    # the unit text byte-identical with _UNIT_CONTENT there). KillMode=process
    # is the load-bearing line: the tmux server and every agent in it live in
    # this service's cgroup, and the default control-group kill made the
    # hot-upgrade exit(0) SIGTERM the whole session and stall the respawn for
    # TimeoutStopSec (default 90s) — a frozen, then emptied, workspace.
    # StartLimitIntervalSec=0: the daemon must respawn forever; the default
    # 5-in-10s limit permanently failed the unit on a crash loop even after
    # the host restaged a fixed source.
    if [ "$(tty)" = "/dev/tty1" ] && [ -r /mnt/bromure-meta/bromure-agentd.py ]; then
        if ! grep -sq "python3 -s " /etc/systemd/system/bromure-agentd.service; then
            sudo -n tee /etc/systemd/system/bromure-agentd.service >/dev/null <<'UNIT'
    [Unit]
    Description=Bromure guest agent daemon
    DefaultDependencies=no
    After=mnt-bromure\x2dmeta.mount local-fs.target systemd-tmpfiles-setup.service systemd-journald.socket
    Conflicts=shutdown.target
    Before=shutdown.target
    StartLimitIntervalSec=0
    ConditionPathExists=/mnt/bromure-meta/bromure-agentd.py
    [Service]
    Type=simple
    User=ubuntu
    ExecStart=/usr/bin/python3 -s /mnt/bromure-meta/bromure-agentd.py
    Restart=always
    RestartSec=1
    KillMode=process
    TimeoutStopSec=5
    [Install]
    WantedBy=multi-user.target
    UNIT
            sudo -n systemctl daemon-reload >/dev/null 2>&1 || true
            sudo -n systemctl enable bromure-agentd.service >/dev/null 2>&1 || true
        fi
        sudo -n systemctl start bromure-agentd.service >/dev/null 2>&1 || true
    fi
    [ -f "$HOME/.bashrc" ] && . "$HOME/.bashrc"
    """#

    /// .profile: fallback for shells that read .profile (sh login shells,
    /// some cron contexts). Just hands off to .bashrc.
    private static let profileContent = """
    if [ -n "$BASH_VERSION" ] && [ -f "$HOME/.bashrc" ]; then
        . "$HOME/.bashrc"
    fi
    """


}

extension JSONDecoder {
    static func iso8601() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}

extension JSONEncoder {
    static func iso8601() -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }
}

// MARK: - Configured-credential enumeration (Credentials + Guardrails panes)

/// Category buckets for the Credentials pane's grouped, configured-only list.
public enum CredentialCategory: Int, CaseIterable, Sendable {
    case agents, git, cloud, databases, ssh, other
    public var title: String {
        switch self {
        case .agents:    return "Agents"
        case .git:       return "Git"
        case .cloud:     return "Cloud"
        case .databases: return "Databases"
        case .ssh:       return "SSH"
        case .other:     return "Other"
        }
    }
    public var symbol: String {
        switch self {
        case .agents:    return "sparkles"
        case .git:       return "arrow.triangle.branch"
        case .cloud:     return "cloud.fill"
        case .databases: return "cylinder.split.1x2.fill"
        case .ssh:       return "key.fill"
        case .other:     return "ellipsis.curlybraces"
        }
    }
}

/// A stable reference to one configured credential on a `Profile`. Both the
/// Credentials pane (shows only configured credentials) and the Guardrails pane
/// (approval + write-mode per credential) enumerate these so the two stay in
/// lockstep with what actually produces a swap at session launch.
public enum CredentialRef: Hashable, Sendable, Identifiable {
    case primaryToolKey
    case additionalTool(Profile.Tool)
    case git(UUID)
    case manual(UUID)
    case docker(UUID)
    case database(UUID)
    case kube(UUID)
    case aws
    case digitalOcean
    case linear
    case twilio
    case managedSSHKey
    case importedSSHKey(UUID)

    public var id: String {
        switch self {
        case .primaryToolKey:        return "primaryToolKey"
        case .additionalTool(let u): return "tool:\(u.rawValue)"
        case .git(let u):            return "git:\(u.uuidString)"
        case .manual(let u):         return "manual:\(u.uuidString)"
        case .docker(let u):         return "docker:\(u.uuidString)"
        case .database(let u):       return "db:\(u.uuidString)"
        case .kube(let u):           return "kube:\(u.uuidString)"
        case .aws:                   return "aws"
        case .digitalOcean:          return "do"
        case .linear:                return "linear"
        case .twilio:                return "twilio"
        case .managedSSHKey:         return "ssh-managed"
        case .importedSSHKey(let u): return "ssh:\(u.uuidString)"
        }
    }

    /// Parse the stable `id` wire form back into a ref — lets the server ship the
    /// configured-credential list (computed from the real profile, before secrets
    /// are blanked) to a remote guardrails pane.
    public init?(wireID: String) {
        switch wireID {
        case "primaryToolKey": self = .primaryToolKey
        case "aws":            self = .aws
        case "do":             self = .digitalOcean
        case "linear":         self = .linear
        case "twilio":         self = .twilio
        case "ssh-managed":    self = .managedSSHKey
        default:
            let parts = wireID.split(separator: ":", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { return nil }
            switch parts[0] {
            case "tool":
                guard let t = Profile.Tool(rawValue: parts[1]) else { return nil }
                self = .additionalTool(t)
            case "git":    guard let u = UUID(uuidString: parts[1]) else { return nil }; self = .git(u)
            case "manual": guard let u = UUID(uuidString: parts[1]) else { return nil }; self = .manual(u)
            case "docker": guard let u = UUID(uuidString: parts[1]) else { return nil }; self = .docker(u)
            case "db":     guard let u = UUID(uuidString: parts[1]) else { return nil }; self = .database(u)
            case "kube":   guard let u = UUID(uuidString: parts[1]) else { return nil }; self = .kube(u)
            case "ssh":    guard let u = UUID(uuidString: parts[1]) else { return nil }; self = .importedSSHKey(u)
            default: return nil
            }
        }
    }

    public var category: CredentialCategory {
        switch self {
        case .primaryToolKey, .additionalTool:              return .agents
        case .git:                                          return .git
        case .aws, .digitalOcean, .docker, .kube, .linear, .twilio:  return .cloud
        case .database:                                     return .databases
        case .managedSSHKey, .importedSSHKey:               return .ssh
        case .manual:                                       return .other
        }
    }

    public var symbol: String {
        switch self {
        case .primaryToolKey, .additionalTool: return "sparkles"
        case .git:                             return "arrow.triangle.branch"
        case .manual:                          return "key.horizontal.fill"
        case .docker:                          return "shippingbox.fill"
        case .database:                        return "cylinder.split.1x2.fill"
        case .kube:                            return "shippingbox.fill"
        case .aws:                             return "server.rack"
        case .digitalOcean:                    return "cloud.fill"
        case .linear:                          return "line.diagonal"
        case .twilio:                          return "phone.fill"
        case .managedSSHKey, .importedSSHKey:  return "key.fill"
        }
    }

    /// Which credential-editor type this ref belongs to (drives the edit sheet).
    public var editorType: CredentialEditorType {
        switch self {
        case .primaryToolKey, .additionalTool: return .agents
        case .git:                             return .git
        case .manual:                          return .manual
        case .docker:                          return .docker
        case .database:                        return .database
        case .kube:                            return .kubernetes
        case .aws:                             return .aws
        case .digitalOcean:                    return .digitalOcean
        case .linear:                          return .linear
        case .twilio:                          return .twilio
        case .managedSSHKey, .importedSSHKey:  return .ssh
        }
    }
}

/// The distinct credential kinds the "Add credential" picker offers; also the
/// editor page a Credentials-pane row opens.
public enum CredentialEditorType: String, CaseIterable, Identifiable, Sendable {
    case agents, git, ssh, aws, digitalOcean, linear, twilio, kubernetes, docker, database, manual
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .agents:       return "Agent API key"
        case .git:          return "Git token"
        case .ssh:          return "SSH key"
        case .aws:          return "AWS credentials"
        case .digitalOcean: return "DigitalOcean token"
        case .linear:       return "Linear API key"
        case .twilio:       return "Twilio API key"
        case .kubernetes:   return "Kubernetes"
        case .docker:       return "Container registry"
        case .database:     return "Database"
        case .manual:       return "Other API key"
        }
    }
    public var symbol: String {
        switch self {
        case .agents:       return "sparkles"
        case .git:          return "arrow.triangle.branch"
        case .ssh:          return "key.fill"
        case .aws:          return "server.rack"
        case .digitalOcean: return "cloud.fill"
        case .linear:       return "line.diagonal"
        case .twilio:       return "phone.fill"
        case .kubernetes:   return "shippingbox.fill"
        case .docker:       return "shippingbox.fill"
        case .database:     return "cylinder.split.1x2.fill"
        case .manual:       return "key.horizontal.fill"
        }
    }
    public var subtitle: String {
        switch self {
        case .agents:       return "Anthropic, OpenAI, or xAI API key for a coding agent"
        case .git:          return "Personal access token for GitHub, GitLab, or Bitbucket"
        case .ssh:          return "Import a private key, or use the per-workspace key"
        case .aws:          return "Static IAM keys or SSO — SigV4-signed on the wire"
        case .digitalOcean: return "doctl / API personal access token"
        case .linear:       return "Linear personal API key"
        case .twilio:       return "Account/API-key SID + secret — HTTP Basic on the wire"
        case .kubernetes:   return "A cluster context (token, client cert, or exec plugin)"
        case .docker:       return "Registry login for Docker Hub, ghcr.io, and others"
        case .database:     return "PostgreSQL, MySQL, MongoDB Data API, ClickHouse, or Elasticsearch"
        case .manual:       return "Any other token — you choose the env var and host(s)"
        }
    }
}

public extension Profile {
    /// The write policies the proxy enforces: the stored ones, except a
    /// service this workspace holds no usable credential for is off. The
    /// AWS / DigitalOcean / git-forge policies match on the host alone, so
    /// without this a workspace with no AWS key still prompted on every
    /// write to *.amazonaws.com — each upload to a presigned S3 URL another
    /// service handed out — and the Guardrails pane, which lists only
    /// configured credentials, showed no control for it. The stored mode is
    /// kept: add the credential and its policy applies. Kubernetes, Docker and
    /// databases already apply only to the hosts their credentials name.
    func enforcedGuardrails() -> GuardrailsPolicy {
        var g = guardrails
        // A key the proxy minted (an STS AssumeRole the VM made through
        // Bromure) is a managed credential too: an AWS one signs for any AWS
        // host (no host list).
        let minted = mintedCredentials.filter { !$0.secret.isEmpty }
        if !awsCredentials.isUsable, !minted.contains(where: { $0.kind == .sigV4 && $0.hosts.isEmpty }) {
            g.aws = .off
        }
        if digitalOceanToken.isEmpty,
           !minted.contains(where: { $0.hosts.contains { GuardrailsConfig.isDigitalOceanHost($0) } }) {
            g.digitalOcean = .off
        }
        let forgeHosts = gitHTTPSCredentials.filter(\.isUsable).map { $0.host.lowercased() }
        if !forgeHosts.contains(where: { $0 == "github.com" || $0.hasSuffix(".github.com") }) { g.github = .off }
        // The pane's mapping (`guardrailModeBinding`), widened to every host
        // the proxy's own match covers (`gitForgeBlockReason`).
        if !forgeHosts.contains(where: { $0 == "gitlab.com" || $0.hasSuffix(".gitlab.com") || $0.hasPrefix("gitlab.") }) {
            g.gitlab = .off
        }
        if !forgeHosts.contains(where: { $0 == "bitbucket.org" || $0.hasSuffix(".bitbucket.org") }) { g.bitbucket = .off }
        return g
    }

    /// Every credential that is actually configured (produces a swap), in
    /// category order. The single list the Credentials and Guardrails panes
    /// consume, using the same usability predicates as `makeTokenPlan`.
    func configuredCredentials() -> [CredentialRef] {
        var refs: [CredentialRef] = []
        // Agents
        if authMode == .token, !(apiKey ?? "").isEmpty { refs.append(.primaryToolKey) }
        for spec in additionalTools where spec.authMode == .token && !(spec.apiKey ?? "").isEmpty {
            refs.append(.additionalTool(spec.id))
        }
        // Git
        for c in gitHTTPSCredentials where c.isUsable { refs.append(.git(c.id)) }
        // Cloud
        if awsCredentials.isUsable { refs.append(.aws) }
        if !digitalOceanToken.isEmpty { refs.append(.digitalOcean) }
        if !linearToken.isEmpty { refs.append(.linear) }
        if twilioCredential.isUsable { refs.append(.twilio) }
        for r in dockerRegistries where r.isUsable { refs.append(.docker(r.id)) }
        for k in kubeconfigs where k.isUsable { refs.append(.kube(k.id)) }
        // Databases
        for d in httpDatabases where d.isUsable { refs.append(.database(d.id)) }
        // SSH
        if sshPublicKey != nil { refs.append(.managedSSHKey) }
        for k in importedSSHKeys { refs.append(.importedSSHKey(k.id)) }
        // Other
        for m in manualTokens where m.isUsable { refs.append(.manual(m.id)) }
        return refs
    }

    /// Configured credentials grouped by category (only non-empty categories),
    /// in display order.
    func configuredCredentialsByCategory() -> [(CredentialCategory, [CredentialRef])] {
        credentialsByCategory(configuredCredentials())
    }

    /// Group an explicit ref list by category (only non-empty categories), in
    /// display order. Used with a server-supplied list when a remote profile's
    /// blanked secrets would otherwise hide creds from `configuredCredentials()`.
    func credentialsByCategory(_ all: [CredentialRef]) -> [(CredentialCategory, [CredentialRef])] {
        CredentialCategory.allCases.compactMap { cat in
            let items = all.filter { $0.category == cat }
            return items.isEmpty ? nil : (cat, items)
        }
    }

    /// The id the consent broker keeps this credential's grants under — the
    /// same one each gated call site passes to `ConsentBroker.consent`.
    func consentCredentialID(_ ref: CredentialRef) -> String {
        switch ref {
        case .primaryToolKey:        return ConsentCredentialID.primaryToolAPIKey(tool: tool.rawValue)
        case .additionalTool(let t): return ConsentCredentialID.primaryToolAPIKey(tool: t.rawValue)
        case .git(let u):            return ConsentCredentialID.gitHTTPS(u)
        case .manual(let u):         return ConsentCredentialID.manualToken(u)
        case .docker(let u):         return ConsentCredentialID.dockerRegistry(u)
        case .database(let u):       return ConsentCredentialID.httpDatabase(u)
        case .kube(let u):           return ConsentCredentialID.kubeconfig(u)
        case .aws:                   return ConsentCredentialID.aws()
        case .digitalOcean:          return ConsentCredentialID.digitalOcean()
        case .linear:                return ConsentCredentialID.linear()
        case .twilio:                return ConsentCredentialID.twilio()
        case .managedSSHKey:         return ConsentCredentialID.bromureSSHKey()
        case .importedSSHKey(let u): return ConsentCredentialID.sshKey(u.uuidString)
        }
    }

    /// A short human title for a credential row.
    func credentialTitle(_ ref: CredentialRef) -> String {
        switch ref {
        case .primaryToolKey:
            return "\(tool.displayName) API key"
        case .additionalTool(let u):
            return (additionalTools.first { $0.id == u }?.tool.displayName ?? "Agent") + " API key"
        case .git(let u):
            guard let c = gitHTTPSCredentials.first(where: { $0.id == u }) else { return "Git token" }
            return c.username.isEmpty ? "Git token (\(c.host))" : "\(c.username)@\(c.host)"
        case .manual(let u):
            let m = manualTokens.first { $0.id == u }
            if let n = m?.name, !n.isEmpty { return n }
            if let e = m?.envVarName, !e.isEmpty { return e }
            return "Manual token"
        case .docker(let u):
            return dockerRegistries.first { $0.id == u }?.host ?? "Registry"
        case .database(let u):
            guard let d = httpDatabases.first(where: { $0.id == u }) else { return "Database" }
            return d.name.isEmpty ? d.engine.displayName : d.name
        case .kube(let u):
            return kubeconfigs.first { $0.id == u }?.name ?? "Kubernetes"
        case .aws:            return "AWS credentials"
        case .digitalOcean:   return "DigitalOcean token"
        case .linear:         return "Linear API key"
        case .twilio:         return "Twilio API key"
        case .managedSSHKey:  return "Workspace SSH key"
        case .importedSSHKey(let u):
            return importedSSHKeys.first { $0.id == u }?.label ?? "SSH key"
        }
    }

    /// The destination host(s) shown under a credential row (informational).
    func credentialHosts(_ ref: CredentialRef) -> [String] {
        func toolHosts(_ t: Tool) -> [String] {
            switch t {
            case .claude: return ["anthropic.com"]
            case .codex:  return ["openai.com"]
            case .grok:   return ["x.ai"]
            case .kimi:   return ["moonshot.ai", "kimi.ai", "kimi.com"]
            case .muse:   return [MuseCode.apiHost]
            // omp is multi-provider and this accessor only sees the Tool, not
            // the profile's `ompProvider` — return every supported provider
            // host so the credential stays valid whichever the user picks.
            // The precise per-request swap host comes from SessionTokenPlan,
            // which has the ToolSpec.
            case .omp, .hermes: return ["anthropic.com", "openai.com", "x.ai", "z.ai"]
            }
        }
        switch ref {
        case .primaryToolKey: return toolHosts(tool)
        case .additionalTool(let u): return toolHosts(additionalTools.first { $0.id == u }?.tool ?? tool)
        case .git(let u): return gitHTTPSCredentials.first { $0.id == u }.map { [$0.host] } ?? []
        case .manual(let u):
            return manualTokens.first { $0.id == u }?.hostFilters.filter { !$0.isEmpty } ?? []
        case .docker(let u): return dockerRegistries.first { $0.id == u }.map { [$0.host] } ?? []
        case .database(let u): return httpDatabases.first { $0.id == u }.map { [$0.host] } ?? []
        case .kube(let u):
            guard let k = kubeconfigs.first(where: { $0.id == u }) else { return [] }
            return [URL(string: k.serverURL)?.host ?? k.serverURL]
        case .aws:          return ["amazonaws.com"]
        case .digitalOcean: return ["digitalocean.com"]
        case .linear:       return ["linear.app"]
        case .twilio:       return ["twilio.com"]
        case .managedSSHKey, .importedSSHKey: return []
        }
    }
}

/// A workspace's kernel sentry requirement (see `Profile.kernelSentry`).
public enum KernelSentryMode: String, Codable, CaseIterable, Sendable {
    case off
    case bestEffort = "best_effort"
    case hard

    var rank: Int {
        switch self {
        case .off: return 0
        case .bestEffort: return 1
        case .hard: return 2
        }
    }

    /// As the editor names it.
    var label: String {
        switch self {
        case .off: return NSLocalizedString("Off", comment: "kernel sentry mode")
        case .bestEffort: return NSLocalizedString("Best effort", comment: "kernel sentry mode")
        case .hard: return NSLocalizedString("Required", comment: "kernel sentry mode")
        }
    }
}

extension Notification.Name {
    /// A workspace's storage may have changed under an open editor: it
    /// started (a boot creates the home image) or stopped. `object` is the
    /// profile id; its editor measures the storage again.
    static let bromureWorkspaceStorageChanged = Notification.Name("io.bromure.workspaceStorageChanged")
}

extension Profile {
    /// Home-relative path of the Nous login's stand-ins the host seeds for a
    /// Hermes on Nous Portal (`providers.nous`, never a real token). The
    /// managed .bashrc merges it into Hermes's own `~/.hermes/auth.json`,
    /// which also holds the user's other Hermes logins — so a seed (which
    /// overwrites what it manages) never owns that file.
    static let hermesNousSidecar = ".hermes/.bromure-nous.json"
}
