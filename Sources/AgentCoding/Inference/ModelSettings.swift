import Foundation

// MARK: - Global model configuration
//
// A single, app-wide model configuration that every agent (Claude Code, Codex,
// Grok, Kimi, omp) inherits — replacing the old per-workspace ToolSpec model/
// auth fields and the cloud/local/hybrid `Routing`. The user registers each
// provider once, wires up a local server (the recommended local route) and/or
// on-device models (the "lazy" backup), and picks a model for three capability
// TIERS — small / medium / large — which map onto each agent's model slots
// (Claude Code's haiku/sonnet/opus; the single model of every other agent).
//
// This type is intentionally self-contained (Foundation only, Codable) so it can
// be persisted globally and threaded through staging + the proxy without pulling
// in the profile graph. Wiring lives in later stages.

/// What the host whose workspaces these are can run and configure. An agent
/// or provider newer than the host is offered only when its /state lists it
/// (`agents`, `modelProviders`; Bromure 5.8 on): an older host refuses a
/// whole profile or Models save that names one it doesn't know. The ones
/// before those lists, every host knows. Pure.
struct HostOffer: Equatable, Sendable {
    /// nil: the host sends no lists.
    var agents: Set<String>?
    var providers: Set<String>?
    /// Plain Macs and PCs (Bromure Sidecar), with the agents each says it can
    /// install and run; none listed: an older Sidecar.
    var machines: [UUID: Set<String>] = [:]
    /// The workspace or machine whose settings these are (`at`).
    var place: UUID?

    /// This app's own workspaces.
    static let everything = HostOffer(agents: Set(Profile.Tool.allCases.map(\.rawValue)),
                                      providers: Set(ModelProvider.allCases.map(\.rawValue)))

    init(agents: Set<String>?, providers: Set<String>?, machines: [UUID: Set<String>] = [:]) {
        self.agents = agents; self.providers = providers; self.machines = machines
    }

    init(state: [String: Any], machines: [UUID: Set<String>] = [:]) {
        self.init(agents: (state["agents"] as? [String]).map(Set.init),
                  providers: (state["modelProviders"] as? [String]).map(Set.init), machines: machines)
    }

    /// The machines of a host's /state `workspaces`.
    static func machines(_ workspaces: [[String: Any]]) -> [UUID: Set<String>] {
        Dictionary(workspaces.compactMap { w -> (UUID, Set<String>)? in
            guard w["hostKind"] as? String == "agent-host",
                  let id = (w["id"] as? String).flatMap(UUID.init(uuidString:)) else { return nil }
            return (id, Set(w["agents"] as? [String] ?? []))
        }, uniquingKeysWith: { a, _ in a })
    }

    /// What one workspace's own settings offer.
    func at(_ workspace: UUID) -> HostOffer {
        var copy = self
        copy.place = workspace
        return copy
    }

    /// On `machine`, or on any workspace when nil.
    func has(_ tool: Profile.Tool, on machine: UUID? = nil) -> Bool {
        if let machine = machine ?? place, let its = machines[machine] {
            // The machine's own list decides, but for an agent this host has
            // yet to hear of. Sidecars from before it had neither of these.
            if its.isEmpty ? [.hermes, .muse].contains(tool) : !its.contains(tool.rawValue) { return false }
        }
        return tool != .muse || agents?.contains(tool.rawValue) == true
    }

    func has(_ provider: ModelProvider) -> Bool {
        provider != .meta || providers?.contains(provider.rawValue) == true
    }

    func tools(on machine: UUID? = nil) -> [Profile.Tool] {
        Profile.Tool.allCases.filter { has($0, on: machine) }
    }
}

/// A model provider Bromure can hold credentials for. `.custom` is any
/// OpenAI-compatible endpoint the user supplies a base URL for.
public enum ModelProvider: String, Codable, CaseIterable, Sendable {
    case anthropic, openai, xai, zai, moonshot, bedrock, openrouter, custom
    /// Nous Research's Portal: a subscription (OAuth device sign-in) only,
    /// and only Hermes Agent reaches it (its own `nous` provider).
    case nous
    /// Meta's Model API (Muse Spark): an API key or a Meta sign-in (Muse
    /// Code's device-code login).
    case meta

    public var displayName: String {
        switch self {
        case .anthropic: return "Anthropic (Claude)"
        case .openai:    return "OpenAI"
        case .xai:       return "xAI (Grok)"
        case .zai:       return "z.ai (GLM)"
        case .moonshot:  return "Moonshot (Kimi)"
        case .bedrock:   return "Amazon Bedrock"
        case .openrouter: return "OpenRouter"
        case .custom:    return "Custom (OpenAI-compatible)"
        case .nous:      return "Nous Portal"
        case .meta:      return "Meta (Muse)"
        }
    }

    /// The server root the external-engine route appends `v1/chat/completions`
    /// (and `v1/models`) to, for providers whose OpenAI-compatible API lives
    /// there — how a NON-native agent reaches them (Codex on OpenRouter, Kimi
    /// on xAI…): the guest talks to the host's repair proxy, which translates
    /// the agent's wire and holds the key. nil: no such route (Anthropic and
    /// OpenAI are only reached natively; z.ai's compatible API isn't under
    /// `/v1` — Claude Code reaches it via `anthropicGatewayBase`; Bedrock has
    /// its own `Bedrock` helper).
    public var openAICompatibleBase: String? {
        switch self {
        case .openrouter: return "https://openrouter.ai/api"
        case .xai:        return "https://api.x.ai"
        case .moonshot:   return "https://api.moonshot.ai"
        case .meta:       return MuseCode.apiBase
        // Nous: only Hermes, natively — its sign-in never powers another agent.
        case .anthropic, .openai, .zai, .bedrock, .custom, .nous: return nil
        }
    }

    /// The omp provider that is this one: omp reaches Anthropic, OpenAI,
    /// xAI and z.ai natively with their API keys, and any OpenAI-compatible
    /// server as `custom` (its base URL). nil = not one of omp's.
    public var ompProvider: Profile.OmpProvider? {
        switch self {
        case .anthropic: return .anthropic
        case .openai:    return .openai
        case .xai:       return .xai
        case .zai:       return .zai
        case .custom:    return .custom
        // Hermes's own provider list (`switchesProvider`) — omp has no Nous;
        // `canRoute` keeps it to Hermes.
        case .nous:      return .nous
        case .moonshot, .bedrock, .openrouter, .meta: return nil
        }
    }

    /// Claude Code's direct gateway route: OpenRouter serves the Anthropic
    /// Messages API at `/api/v1/messages` and z.ai at
    /// `/api/anthropic/v1/messages`, so Claude points ANTHROPIC_BASE_URL there
    /// and sends its (stand-in) key as a bearer — no proxy translation.
    /// (z.ai's OpenAI-compatible API is `/api/paas/v4`, not under `/v1`, so it
    /// has no `openAICompatibleBase`: besides Claude Code, only omp switched
    /// to z.ai natively reaches it.)
    public var anthropicGatewayBase: String? {
        switch self {
        case .openrouter: return "https://openrouter.ai/api"
        case .zai:        return "https://api.z.ai/api/anthropic"
        default:          return nil
        }
    }

    /// Whether the launch overlay can route `agent` to this provider — the
    /// single source of truth shared by the Models pane's menus and
    /// `Profile.overlaidWithGlobalModels`. `native` is the provider the agent
    /// reaches on its own (omp: the one it's switched to). Besides its own
    /// provider, an agent reaches Bedrock (Claude natively, the others via
    /// its OpenAI-compatible surface), and then Claude Code only an
    /// Anthropic-compatible gateway, every other agent only a provider with an
    /// OpenAI-compatible base (the external-engine route).
    public func canRoute(_ agent: ModelAgent, native: ModelProvider) -> Bool {
        // Nous Portal powers Hermes alone: omp has no Nous provider, and
        // no other agent has a route to it.
        if self == .nous { return agent == .hermes }
        // Muse Code runs on Meta's models only (Muse Spark): its client
        // speaks Meta's API and nothing else.
        if !agent.runsOtherProviders { return self == native }
        if self == native || self == .bedrock { return true }
        // omp speaks to every provider it has built in, each with its own
        // key — switching it is a setting, not a route (the launch overlay
        // switches it). Judging it by its default provider alone made a
        // z.ai key "unable to power omp".
        if agent == .omp || agent == .hermes, ompProvider != nil { return true }
        return agent == .claude ? anthropicGatewayBase != nil : openAICompatibleBase != nil
    }

    /// The upstream API host the MITM scopes a fake→real key swap to (empty for
    /// `.custom`, whose host is derived from the user's base URL, and for
    /// `.bedrock`, which has no key at all — the proxy SigV4-signs each request
    /// with the workspace's AWS credentials).
    public var apiHost: String {
        switch self {
        case .anthropic: return "api.anthropic.com"
        case .openai:    return "api.openai.com"
        case .xai:       return "api.x.ai"
        case .zai:       return "api.z.ai"
        case .moonshot:  return "api.moonshot.ai"
        case .meta:      return MuseCode.apiHost
        case .bedrock:   return ""
        case .openrouter: return "openrouter.ai"
        case .custom:    return ""
        // Its inference hosts are swapped by the subscription path
        // (`NousRegion.isInferenceHost`), never by a key swap.
        case .nous:      return ""
        }
    }

    /// The wire dialect the provider speaks — decides how the agent is pointed at
    /// it and how the proxy translates.
    public enum Wire: String, Codable, Sendable { case anthropic, openaiChat, openaiResponses }
    public var wire: Wire {
        switch self {
        case .anthropic, .bedrock:   return .anthropic
        case .openai:                return .openaiResponses
        case .xai, .zai, .moonshot,
             .openrouter, .custom, .nous, .meta: return .openaiChat
        }
    }

    /// Amazon Bedrock is Claude Code's own alternative route (its
    /// `CLAUDE_CODE_USE_BEDROCK` mode): it carries no key or login of its own
    /// — every workspace authenticates with the AWS credentials in its own
    /// Credentials → AWS section — and it can power no other agent.
    public var isBedrock: Bool { self == .bedrock }

    /// Whether an interactive subscription (OAuth) login can be captured for
    /// this provider (a throwaway-VM `<tool> login`, stored host-side). Anthropic
    /// (Claude), OpenAI (ChatGPT), xAI (Grok) and Moonshot (Kimi) each have a
    /// capture flow. z.ai's coding plan is delivered as an API key — no OAuth to
    /// capture — so it stays key-only; `.custom` never has one.
    /// A sign-in and nothing else: no API key to paste (Nous Portal — Hermes
    /// reaches it with its device-code login only).
    public var isSignInOnly: Bool { self == .nous }

    public var supportsSubscription: Bool {
        switch self {
        case .anthropic, .openai, .xai, .moonshot, .nous: return true
        case .zai, .bedrock, .openrouter, .custom, .meta: return false
        }
    }
}

/// A coding agent whose per-tier models can be configured independently of the
/// global default. `ModelSettings.tiers` is the default that applies to every
/// agent; `ModelSettings.agentTiers[agent]` overrides it for one agent.
public enum ModelAgent: String, Codable, CaseIterable, Sendable {
    case claude, codex, grok, kimi, omp, hermes, muse

    public var displayName: String {
        switch self {
        case .claude: return "Claude Code"
        case .codex:  return "Codex"
        case .grok:   return "Grok"
        case .kimi:   return "Kimi"
        case .omp:    return "omp"
        case .hermes: return "Hermes"
        case .muse:   return "Muse"
        }
    }

    /// Whether this agent can be pointed at another provider, a custom
    /// server or an on-device model. Muse Code can't: it runs Meta's models
    /// on Meta's API only.
    public var runsOtherProviders: Bool { self != .muse }

    /// Only Claude Code resolves three distinct tiers (haiku/sonnet/opus). Every
    /// other agent is single-model and uses `medium` alone.
    public var usesAllTiers: Bool { self == .claude }

    /// The provider this agent reaches on its own (no translation, no
    /// gateway). With no model chosen, the agent runs on that provider with
    /// its OWN default model — what its `/model` "Default" means — so picking
    /// one is optional. nil for omp, whose provider is switchable.
    public var nativeCloudProvider: ModelProvider? {
        switch self {
        case .claude: return .anthropic
        case .codex:  return .openai
        case .grok:   return .xai
        case .kimi:   return .moonshot
        case .muse:   return .meta
        case .omp, .hermes: return nil
        }
    }
}

/// A registered provider credential (global). Exactly one of an API key or a
/// subscription is the active auth; a `.custom` provider also carries a baseURL.
public struct ProviderCredential: Codable, Equatable, Sendable {
    public var provider: ModelProvider
    /// Cleartext API key (extracted to the encrypted secrets vault on persist,
    /// like the old per-tool keys). Empty/nil when using a subscription.
    public var apiKey: String?
    /// Use the provider's interactive subscription (OAuth) instead of an API key.
    public var useSubscription: Bool
    /// OpenAI-compatible base URL — `.custom` only.
    public var baseURL: String?
    /// AWS region — `.bedrock` only. Empty/nil: each workspace's own AWS
    /// region (Credentials → AWS), else `Bedrock.defaultRegion`.
    public var region: String?

    public init(provider: ModelProvider, apiKey: String? = nil,
                useSubscription: Bool = false, baseURL: String? = nil,
                region: String? = nil) {
        self.provider = provider
        self.apiKey = apiKey
        self.useSubscription = useSubscription
        self.baseURL = baseURL
        self.region = region
    }

    /// Bedrock: an API key was pasted (bearer auth); otherwise the workspace's
    /// AWS credentials sign each request (SigV4, host-side).
    public var bedrockUsesAPIKey: Bool {
        provider == .bedrock && !(apiKey ?? "").trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// Configured enough to use: a subscription, an API key, or (custom) a URL.
    /// Bedrock is usable as soon as it's registered — its credentials are each
    /// workspace's own AWS ones.
    public var isUsable: Bool {
        if provider == .bedrock { return true }
        if useSubscription { return true }
        if let k = apiKey, !k.trimmingCharacters(in: .whitespaces).isEmpty { return true }
        if provider == .custom, let u = baseURL, !u.trimmingCharacters(in: .whitespaces).isEmpty {
            return true
        }
        return false
    }
}

/// Amazon Bedrock endpoints (verified against the Bedrock user guide,
/// "Endpoints supported by Amazon Bedrock"): the `bedrock-runtime` endpoint
/// serves the OpenAI-compatible Chat Completions / Responses APIs under
/// `/openai/v1` and the Anthropic Messages API, with SigV4 (service `bedrock`)
/// or a Bedrock API key as `Authorization: Bearer`. It has no `GET /models`.
public enum Bedrock {
    public static let defaultRegion = "us-east-1"

    public static func runtimeHost(region: String) -> String {
        "bedrock-runtime.\(region).amazonaws.com"
    }
    /// The base the external-engine route appends `v1/chat/completions` to.
    public static func openAIBase(region: String) -> String {
        "https://\(runtimeHost(region: region))/openai"
    }
    public static func isRuntimeHost(_ host: String) -> Bool {
        let h = host.lowercased()
        return h.hasPrefix("bedrock-runtime.") && h.hasSuffix(".amazonaws.com")
    }
    /// `bedrock-runtime.eu-west-1.amazonaws.com` → `eu-west-1`.
    public static func region(fromHost host: String) -> String? {
        guard isRuntimeHost(host) else { return nil }
        let parts = host.lowercased().split(separator: ".")
        return parts.count >= 4 ? String(parts[1]) : nil
    }
    /// The region a workspace uses: the provider's, else the workspace's AWS
    /// region, else the default.
    public static func region(credential: ProviderCredential?, workspaceRegion: String) -> String {
        let fromCred = (credential?.region ?? "").trimmingCharacters(in: .whitespaces)
        if !fromCred.isEmpty { return fromCred }
        let ws = workspaceRegion.trimmingCharacters(in: .whitespaces)
        return ws.isEmpty ? defaultRegion : ws
    }
}

/// The recommended local route: a user-run OpenAI-compatible server
/// (vLLM / Ollama / LM Studio / …). Preferred over the built-in on-device engine.
public struct LocalServer: Codable, Equatable, Sendable {
    public var baseURL: String
    public var apiKey: String?
    public init(baseURL: String, apiKey: String? = nil) {
        self.baseURL = baseURL
        self.apiKey = apiKey
    }
}

/// Which configuration a fat client's custom-server "Test Connection" is for
/// (POST /models/probe-server): the host resolves a redacted key from that
/// configuration only, so one server URL configured with different keys in
/// global settings and a workspace tests the right one.
enum EngineProbeScope: Equatable, Sendable {
    /// The global model settings.
    case global
    /// A workspace (nil, or an id the host doesn't have: one not saved yet,
    /// a copy of the template).
    case workspace(UUID?)
    /// A client older than the scope.
    case unspecified

    /// From the request body: `"scope": "global" | "workspace"`, plus
    /// `"profileId"` for a workspace.
    init(wire body: [String: Any]) {
        switch body["scope"] as? String {
        case "global": self = .global
        case "workspace": self = .workspace((body["profileId"] as? String).flatMap(UUID.init(uuidString:)))
        default: self = .unspecified
        }
    }

    /// The request body's fields for this scope.
    var wire: [String: String] {
        switch self {
        case .global: return ["scope": "global"]
        case .workspace(let id?): return ["scope": "workspace", "profileId": id.uuidString]
        case .workspace(nil): return ["scope": "workspace"]
        case .unspecified: return [:]
        }
    }
}

/// A model's capabilities. Every field is fetched from the serving endpoint
/// (`/v1/models`, Ollama `/api/show`) when available and is user-overridable;
/// `nil` means "unknown / not yet probed", never "no".
public struct ModelCapabilities: Codable, Equatable, Sendable {
    public enum Input: String, Codable, CaseIterable, Sendable { case text, image, audio, video }

    public var contextWindow: Int?
    public var reasoning: Bool?
    public var inputs: [Input]?

    public init(contextWindow: Int? = nil, reasoning: Bool? = nil, inputs: [Input]? = nil) {
        self.contextWindow = contextWindow
        self.reasoning = reasoning
        self.inputs = inputs
    }

    /// "1M", "128k", "200,000", "131072" → tokens; nil for anything else.
    public static func parseTokens(_ raw: String) -> Int? {
        var s = raw.trimmingCharacters(in: .whitespaces).lowercased()
            .replacingOccurrences(of: ",", with: "").replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: " ", with: "")
        if s.hasSuffix("tokens") { s = String(s.dropLast(6)) }
        var scale = 1.0
        if s.hasSuffix("m") { scale = 1_000_000; s.removeLast() }
        else if s.hasSuffix("k") { scale = 1_000; s.removeLast() }
        guard let n = Double(s), n > 0 else { return nil }
        let tokens = Int((n * scale).rounded())
        return tokens >= 1_000 ? tokens : nil
    }

    /// 1000000 → "1M", 131072 → "131K", 128000 → "128K".
    public static func formatTokens(_ n: Int) -> String {
        if n >= 1_000_000, n % 100_000 == 0 {
            let m = Double(n) / 1_000_000
            return m == m.rounded() ? "\(Int(m))M" : String(format: "%.1fM", m)
        }
        if n >= 1_000 { return "\(Int((Double(n) / 1_000).rounded()))K" }
        return "\(n)"
    }

    /// True when at least one field is known (so the UI can show "not probed").
    public var isKnown: Bool { contextWindow != nil || reasoning != nil || inputs != nil }
    public var acceptsImages: Bool { inputs?.contains(.image) ?? false }
}

/// Where a tier's model is served from, and which model it is.
public struct ModelRef: Codable, Equatable, Sendable {
    /// The backend serving this model.
    public enum Source: Codable, Equatable, Sendable {
        case provider(ModelProvider)     // a registered cloud provider
        case localServer                 // the user's custom OpenAI-compatible server
        case localRun(catalogID: String) // an on-device model from the catalog
    }

    public var source: Source
    /// The model id as the backend names it (e.g. "claude-sonnet-4",
    /// "glm-5.3-flash", "qwen3-coder-next").
    public var modelID: String
    /// Fetched-then-editable capabilities.
    public var capabilities: ModelCapabilities
    /// True once the user has hand-edited `capabilities`, so a re-probe won't
    /// clobber their overrides.
    public var capabilitiesOverridden: Bool

    public init(source: Source, modelID: String,
                capabilities: ModelCapabilities = .init(),
                capabilitiesOverridden: Bool = false) {
        self.source = source
        self.modelID = modelID
        self.capabilities = capabilities
        self.capabilitiesOverridden = capabilitiesOverridden
    }

    public var isLocal: Bool {
        switch source { case .provider: return false; case .localServer, .localRun: return true }
    }
}

/// The three capability tiers a user assigns models to. They map onto each
/// agent's model slots: Claude Code uses all three (small→haiku/small-fast,
/// medium→sonnet, large→opus); every single-model agent uses `medium`.
public enum ModelTier: String, Codable, CaseIterable, Sendable {
    case small, medium, large

    public var displayName: String {
        switch self {
        case .small:  return "Small"
        case .medium: return "Medium"
        case .large:  return "Large"
        }
    }
    /// The Claude Code tier this maps to, for the label users recognize.
    public var claudeTierHint: String {
        switch self {
        case .small:  return "haiku"
        case .medium: return "sonnet"
        case .large:  return "opus"
        }
    }
}

/// The global, app-wide model configuration. Persisted once (not per workspace);
/// a workspace only chooses WHICH agent to run — its models + auth come from here.
public struct ModelSettings: Codable, Equatable, Sendable {
    /// Registered provider credentials, keyed by provider (at most one each).
    public var providers: [ProviderCredential]
    /// The recommended local route.
    public var localServer: LocalServer?
    /// On-device models (catalog ids) kept ready as the fallback for the lazy.
    public var localRunModels: [String]
    /// The DEFAULT model chosen for each tier — applies to every agent unless
    /// overridden in `agentTiers`. A tier may be unset (nil) until configured.
    public var tiers: [ModelTier: ModelRef]
    /// Per-agent tier overrides. `agentTiers[.codex][.medium]` wins over
    /// `tiers[.medium]` for Codex only; an unset entry inherits the default.
    public var agentTiers: [ModelAgent: [ModelTier: ModelRef]]
    /// The user's description of their environment — organization, repos,
    /// domains, services — for the agents' safety checks (Claude's auto-mode
    /// classifier). Global only: a workspace override never carries it.
    public var agentEnvironment: String = ""

    public init(providers: [ProviderCredential] = [],
                localServer: LocalServer? = nil,
                localRunModels: [String] = [],
                tiers: [ModelTier: ModelRef] = [:],
                agentTiers: [ModelAgent: [ModelTier: ModelRef]] = [:]) {
        self.providers = providers
        self.localServer = localServer
        self.localRunModels = localRunModels
        self.tiers = tiers
        self.agentTiers = agentTiers
    }

    // Tolerant decoding so a `models.enc` written by an earlier build (before a
    // field existed, e.g. `agentTiers`) still loads — a missing key defaults
    // rather than throwing and wiping the user's saved settings.
    enum CodingKeys: String, CodingKey {
        case providers, localServer, localRunModels, tiers, agentTiers, agentEnvironment
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        providers = try c.decodeIfPresent([ProviderCredential].self, forKey: .providers) ?? []
        localServer = try c.decodeIfPresent(LocalServer.self, forKey: .localServer)
        localRunModels = try c.decodeIfPresent([String].self, forKey: .localRunModels) ?? []
        tiers = try c.decodeIfPresent([ModelTier: ModelRef].self, forKey: .tiers) ?? [:]
        agentTiers = try c.decodeIfPresent([ModelAgent: [ModelTier: ModelRef]].self,
                                           forKey: .agentTiers) ?? [:]
        agentEnvironment = try c.decodeIfPresent(String.self, forKey: .agentEnvironment) ?? ""
    }

    // MARK: Lookups

    public func credential(_ provider: ModelProvider) -> ProviderCredential? {
        providers.first { $0.provider == provider }
    }
    /// The DEFAULT ref for a tier (agent-agnostic).
    public func ref(for tier: ModelTier) -> ModelRef? { tiers[tier] }

    /// The ref an agent actually uses for a tier: its own override, else the
    /// default.
    public func ref(for agent: ModelAgent, tier: ModelTier) -> ModelRef? {
        agentTiers[agent]?[tier] ?? tiers[tier]
    }

    /// The context window set for a model the agents reach locally (a
    /// custom server's, entered by the user when the server doesn't
    /// advertise it, or probed): the first assignment of `modelID` that
    /// carries one. nil when none does.
    public func localContextWindow(forModel modelID: String) -> Int? {
        let refs = Array(tiers.values) + agentTiers.values.flatMap { Array($0.values) }
        return refs.first { $0.isLocal && $0.modelID == modelID && ($0.capabilities.contextWindow ?? 0) > 0 }?
            .capabilities.contextWindow
    }

    /// The tiers an agent effectively runs with (overrides merged onto default).
    public func effectiveTiers(for agent: ModelAgent) -> [ModelTier: ModelRef] {
        var merged = tiers
        for (t, r) in agentTiers[agent] ?? [:] { merged[t] = r }
        return merged
    }

    /// The single model an agent uses (medium → large → small), honoring its
    /// per-agent overrides.
    public func primaryRef(for agent: ModelAgent) -> ModelRef? {
        ref(for: agent, tier: .medium) ?? ref(for: agent, tier: .large) ?? ref(for: agent, tier: .small)
    }

    // MARK: Mutations

    /// Set (or clear) a tier's model — the default (nil `agent`) or one agent's
    /// override. Clearing an agent override lets that tier inherit the default.
    public mutating func setTier(_ tier: ModelTier, _ ref: ModelRef?, for agent: ModelAgent? = nil) {
        guard let agent else { tiers[tier] = ref; return }
        var t = agentTiers[agent] ?? [:]
        t[tier] = ref
        agentTiers[agent] = t.isEmpty ? nil : t
    }

    /// Drop every override for an agent so it inherits the default entirely.
    public mutating func resetAgentOverrides(_ agent: ModelAgent) {
        agentTiers[agent] = nil
    }

    /// Drop every per-agent model that names the agent's own cloud provider
    /// (Claude ← Anthropic, Codex ← OpenAI, …). Earlier builds pre-filled
    /// these on sign-in, but the launch ignored them — a native agent always
    /// ran its own default. Now that an explicit Claude choice is pinned at
    /// launch, the stale pre-fills must go so upgrading changes nothing.
    public mutating func dropNativeCloudAgentRefs() {
        for agent in ModelAgent.allCases {
            guard let native = agent.nativeCloudProvider, var t = agentTiers[agent] else { continue }
            for (tier, ref) in t where ref.source == .provider(native) { t[tier] = nil }
            agentTiers[agent] = t.isEmpty ? nil : t
        }
    }

    /// The medium tier is the default any single-model agent uses; fall back to
    /// large then small so a partially-configured setup still resolves.
    public func primaryRef() -> ModelRef? {
        tiers[.medium] ?? tiers[.large] ?? tiers[.small]
    }

    /// Distinct on-device catalog ids the local engine must be able to serve —
    /// any `.localRun` tier model plus the explicit `localRunModels` list.
    public var distinctLocalRunModelIDs: [String] {
        var out = localRunModels
        let allRefs = tiers.values + agentTiers.values.flatMap { $0.values }
        for ref in allRefs {
            if case .localRun(let id) = ref.source, !out.contains(id) { out.append(id) }
        }
        return out
    }

    public var usesLocalServer: Bool {
        if localServer != nil, tiers.values.contains(where: { if case .localServer = $0.source { return true } else { return false } }) {
            return true
        }
        return false
    }

    /// The base URL + optional key that actually serves a ref, resolving the
    /// provider host / local server / built-in engine sentinel.
    public func endpoint(for ref: ModelRef, builtInEngineBase: String) -> (base: String, apiKey: String?)? {
        switch ref.source {
        case .provider(let p):
            guard let cred = credential(p), cred.isUsable else { return nil }
            let base = (p == .custom ? cred.baseURL : "https://\(p.apiHost)") ?? ""
            return base.isEmpty ? nil : (base, cred.apiKey)
        case .localServer:
            guard let s = localServer else { return nil }
            return (s.baseURL, s.apiKey)
        case .localRun:
            return (builtInEngineBase, nil)
        }
    }
}

// MARK: - Per-workspace override, layered over the global settings

public extension ModelSettings {
    /// The stand-in a redacted document carries for a stored API key (a
    /// remote's `/models/settings`, a workspace export): non-empty, so the
    /// credential still reads as usable, and recognisable, so a save that
    /// carries it back means "keep the stored key".
    static let redactedSecret = "••••••••"

    /// True for a value that must NOT replace a stored secret: empty (the
    /// field was left blank) or the redaction stand-in.
    static func isRedactedSecret(_ value: String?) -> Bool {
        let v = (value ?? "").trimmingCharacters(in: .whitespaces)
        return v.isEmpty || v == redactedSecret
    }

    /// A copy with every API key replaced by `redactedSecret` — what leaves
    /// the host over the control API. `restoringSecrets(from:)` reverses it.
    func redacted() -> ModelSettings {
        var s = self
        for i in s.providers.indices where !(s.providers[i].apiKey ?? "").isEmpty {
            s.providers[i].apiKey = Self.redactedSecret
        }
        if s.localServer != nil, !(s.localServer?.apiKey ?? "").isEmpty {
            s.localServer?.apiKey = Self.redactedSecret
        }
        return s
    }

    /// The counterpart of `redacted()`: a document round-tripped through an
    /// editor comes back with blank / stand-in keys for everything the user
    /// didn't retype. Put the stored ones back; a typed key replaces it.
    func restoringSecrets(from stored: ModelSettings) -> ModelSettings {
        var s = self
        for i in s.providers.indices where Self.isRedactedSecret(s.providers[i].apiKey) {
            let kept = stored.credential(s.providers[i].provider)?.apiKey
            s.providers[i].apiKey = (kept ?? "").isEmpty ? nil : kept
        }
        if s.localServer != nil, Self.isRedactedSecret(s.localServer?.apiKey) {
            let kept = stored.localServer?.apiKey
            s.localServer?.apiKey = (kept ?? "").isEmpty ? nil : kept
        }
        return s
    }
}

/// A workspace's model settings relative to the global ones (Preferences →
/// Models). Two shapes:
///
///   • **layered** (`inheritsGlobal == true`, the default for a new override):
///     the workspace starts from the global settings and changes only what it
///     sets here — its own credential for a provider (`settings.providers`),
///     a provider it must NOT use (`excludedProviders`), its own custom
///     server, its own model choice for a tier / an agent. Everything else
///     inherits, live: a provider registered globally later shows up here too.
///   • **standalone** (`inheritsGlobal == false`): the global settings are
///     ignored entirely and `settings` is the whole configuration — the
///     original "custom model settings for this workspace".
///
/// `ModelProvider.custom` in `excludedProviders` means "don't inherit the
/// global custom server" (the custom server is that provider's UI form).
public struct ModelOverride: Codable, Equatable, Sendable {
    public var inheritsGlobal: Bool
    /// This workspace's own layer (layered) or its whole configuration (standalone).
    public var settings: ModelSettings
    /// Global providers this workspace must not use (layered mode only).
    public var excludedProviders: [ModelProvider]

    public init(inheritsGlobal: Bool = true,
                settings: ModelSettings = ModelSettings(),
                excludedProviders: [ModelProvider] = []) {
        self.inheritsGlobal = inheritsGlobal
        self.settings = settings
        self.excludedProviders = excludedProviders
    }

    /// The original all-or-nothing override: `settings` is everything.
    public static func standalone(_ settings: ModelSettings) -> ModelOverride {
        ModelOverride(inheritsGlobal: false, settings: settings)
    }

    /// The settings the workspace actually runs with.
    public func resolved(over global: ModelSettings) -> ModelSettings {
        guard inheritsGlobal else { return settings }
        var out = global
        out.providers.removeAll { excludedProviders.contains($0.provider) }
        for own in settings.providers {
            out.providers.removeAll { $0.provider == own.provider }
            out.providers.append(own)
        }
        if let own = settings.localServer {
            out.localServer = own
        } else if excludedProviders.contains(.custom) {
            out.localServer = nil
        }
        for id in settings.localRunModels where !out.localRunModels.contains(id) {
            out.localRunModels.append(id)
        }
        for (tier, ref) in settings.tiers { out.tiers[tier] = ref }
        for (agent, tiers) in settings.agentTiers {
            var merged = out.agentTiers[agent] ?? [:]
            for (tier, ref) in tiers { merged[tier] = ref }
            out.agentTiers[agent] = merged.isEmpty ? nil : merged
        }
        return out
    }

    /// How the workspace treats one global provider (layered mode).
    public enum ProviderStatus: Equatable, Sendable { case inherited, overridden, excluded, unset }
    public func providerStatus(_ provider: ModelProvider, global: ModelSettings) -> ProviderStatus {
        if settings.credential(provider) != nil { return .overridden }
        if excludedProviders.contains(provider) { return .excluded }
        if !inheritsGlobal { return .unset }
        return global.credential(provider) != nil ? .inherited : .unset
    }

    // Tolerant decoding: a document written before layering existed is a bare
    // `ModelSettings` (the full override) — read it as standalone.
    enum CodingKeys: String, CodingKey { case inheritsGlobal, settings, excludedProviders }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if c.contains(.inheritsGlobal) || c.contains(.settings) {
            inheritsGlobal = try c.decodeIfPresent(Bool.self, forKey: .inheritsGlobal) ?? true
            settings = try c.decodeIfPresent(ModelSettings.self, forKey: .settings) ?? ModelSettings()
            excludedProviders = try c.decodeIfPresent([ModelProvider].self, forKey: .excludedProviders) ?? []
        } else {
            inheritsGlobal = false
            settings = try ModelSettings(from: decoder)
            excludedProviders = []
        }
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(inheritsGlobal, forKey: .inheritsGlobal)
        try c.encode(settings, forKey: .settings)
        try c.encode(excludedProviders, forKey: .excludedProviders)
    }
}
