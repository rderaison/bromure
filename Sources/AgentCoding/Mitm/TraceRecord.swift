import Foundation

/// How aggressively bromure-ac records the proxy's traffic for a
/// profile. Higher levels store more — and bodies are AES-GCM-sealed
/// at rest with the SecretsVault master key, but they're still on
/// disk, so the user opts in.
public enum TraceLevel: String, Codable, CaseIterable, Sendable {
    /// Nothing recorded. Default.
    case off
    /// Per-request metadata only: timestamp, host, path, status,
    /// latency, bytes, swap report, leak warnings. No bodies.
    case activity
    /// Same as `.activity` plus full request + response bodies for
    /// well-known LLM hosts (Anthropic, OpenAI, Google AI, Cohere,
    /// Mistral, Perplexity, x.ai, Groq, Moonshot/Kimi, Replicate,
    /// HuggingFace).
    case aiDetails
    /// Same as `.aiDetails` plus bodies for every host. Eats space
    /// fastest — gated by per-session 100 MB / total 5 GB caps.
    case all

    public var displayName: String {
        switch self {
        case .off:        return NSLocalizedString("Off", comment: "")
        case .activity:   return NSLocalizedString("Activity only", comment: "")
        case .aiDetails:  return NSLocalizedString("AI request details", comment: "")
        case .all:        return NSLocalizedString("Everything", comment: "")
        }
    }

    /// Hosts whose bodies are captured at the `.aiDetails` level: each
    /// matches itself and its subdomains (`isAIHost`).
    public static let aiHosts: [String] = [
        "anthropic.com",
        "openai.com",
        "chatgpt.com",        // ChatGPT/Codex subscription backend
        "googleapis.com",     // Gemini
        "google.com",         // GenAI APIs sometimes route here
        "cohere.com",
        "mistral.ai",
        "perplexity.ai",
        "x.ai",
        "grok.com",           // Grok subscription backend (cli-chat-proxy)
        "groq.com",
        "moonshot.ai",        // Kimi open platform (api.moonshot.ai)
        "kimi.ai",            // Kimi Code subscription backend (api.kimi.ai/coding — international)
        "kimi.com",           // Kimi Code subscription backend (legacy China region)
        "replicate.com",
        "huggingface.co",
        InferenceService.localMitmHost,  // local-inference sentinel (routed via the MITM)
    ]

    /// Whether `host` is one of `aiHosts` or under one: the whole name, or
    /// a suffix on a label boundary (`api.x.ai`; never `relax.ai`, nor
    /// `google.com.evil.net`, which a substring match took). Case, a
    /// trailing dot and a port are ignored.
    public static func isAIHost(_ host: String) -> Bool {
        aiHosts.contains { self.host(host, isUnder: $0) }
    }

    /// Whether `host` is `domain` or a subdomain of it (a suffix on a label
    /// boundary). Case, a trailing dot and a port are ignored.
    public static func host(_ host: String, isUnder domain: String) -> Bool {
        var h = host.lowercased()
        if !h.hasPrefix("["), h.filter({ $0 == ":" }).count == 1, let colon = h.firstIndex(of: ":") {
            h = String(h[..<colon])
        }
        while h.hasSuffix(".") { h.removeLast() }
        return !h.isEmpty && (h == domain || h.hasSuffix("." + domain))
    }

    /// True if a request to `host` should have its body captured at
    /// this level.
    public func capturesBodyForHost(_ host: String) -> Bool {
        switch self {
        case .off, .activity: return false
        case .all:            return true
        case .aiDetails:      return Self.isAIHost(host)
        }
    }

    /// True if any record (metadata or otherwise) should be written
    /// at this level.
    public var recordsActivity: Bool { self != .off }
}

/// One MITM exchange — what `HTTPMitmConnection.run()` produces and
/// `TraceStore` records. Only carries previews of secret values; the
/// full real bytes never enter this struct.
public struct TraceRecord: Codable, Identifiable, Sendable {
    public let id: UUID
    public let sessionID: UUID
    public let profileID: UUID
    public let timestamp: Date
    public let host: String
    public let port: Int
    public let method: String
    public let path: String
    public let statusCode: Int
    /// Pre-swap request size in bytes (= what the VM sent before our
    /// substitution). Captures the user's actual outbound footprint.
    public let requestBytes: Int
    public let responseBytes: Int
    /// Wall-clock duration from CONNECT received to response sent
    /// back through the TLS server. Includes upstream RTT.
    public let latencyMs: Double
    /// Tokens we substituted on the wire. Each entry has previews
    /// only — the real values stay in the in-memory swap map.
    public let swaps: [SwapEntry]
    /// Bearer/x-api-key values in the pre-swap request that are NOT
    /// known fakes — i.e. potential leaks the user should know about.
    public let leaks: [LeakEntry]
    /// True if request + response body files exist on disk for this
    /// record (gated by the session's TraceLevel and the host).
    public let bodyStored: Bool
    /// True if `ConversationParser.parse(...)` succeeded on the
    /// captured bodies — i.e. this record is a real AI chat
    /// exchange, not just any request to an AI host. The proxy sets
    /// this at record time so the inspector's "Conversations only"
    /// filter is a cheap boolean check (no on-disk parsing).
    /// Defaults false so old JSONL records (pre-flag) decode cleanly.
    public let isConversation: Bool
    /// Which backend served this turn under transparent routing (§4.4):
    /// `"cloud"` or `"local-<model>"`. nil for non-LLM hosts and for
    /// records written before routing existed. Surfaced in the trace CLI.
    public let servedBy: String?
    /// The database protocol of a statement the database proxy recorded
    /// (`"postgres"`, `"mysql"`); nil for an HTTP exchange. Such a record
    /// carries the SQL statement as its `path` — this, not the path's text,
    /// says which it is (a request to `/*` is still HTTP). A statement stored
    /// before the field existed reads back as `"sql"` (legacyStatementWire).
    public let wire: String?

    /// The address the inspector's title shows: an HTTP exchange's URL, or a
    /// database statement as `host:port  SQL`.
    public var titleAddress: String {
        wire?.isEmpty == false ? "\(host):\(port)  \(path)" : "https://\(host)\(path)"
    }

    public init(id: UUID = UUID(), sessionID: UUID, profileID: UUID,
                timestamp: Date = Date(), host: String, port: Int,
                method: String, path: String, statusCode: Int,
                requestBytes: Int, responseBytes: Int, latencyMs: Double,
                swaps: [SwapEntry], leaks: [LeakEntry],
                bodyStored: Bool, isConversation: Bool = false,
                servedBy: String? = nil, wire: String? = nil) {
        self.id = id
        self.sessionID = sessionID
        self.profileID = profileID
        self.timestamp = timestamp
        self.host = host
        self.port = port
        self.method = method
        self.path = path
        self.statusCode = statusCode
        self.requestBytes = requestBytes
        self.responseBytes = responseBytes
        self.latencyMs = latencyMs
        self.swaps = swaps
        self.leaks = leaks
        self.bodyStored = bodyStored
        self.isConversation = isConversation
        self.servedBy = servedBy
        self.wire = wire
    }

    /// When the database proxy started recording statements (1ee5613f), and
    /// they didn't carry `wire` yet: no SQL record is older.
    static let statementsSince = Date(timeIntervalSince1970: 1_796_169_600)   // 2026-12-02T00:00:00Z

    /// `wire` for a record stored before the field existed. Such a database
    /// statement was written with a fixed shape no HTTP exchange has — no
    /// response bytes, zero latency, no swaps or leaks, 200 or 403 — and SQL,
    /// not a request target, as its path (a `/*` opens a SQL comment there:
    /// no HTTP record of that shape has one). The engine wasn't recorded:
    /// "sql". Any other record without the field is HTTP.
    static func legacyStatementWire(timestamp: Date, path: String, statusCode: Int,
                                    responseBytes: Int, latencyMs: Double,
                                    swaps: [SwapEntry], leaks: [LeakEntry],
                                    isConversation: Bool, servedBy: String?) -> String? {
        guard timestamp >= statementsSince, responseBytes == 0, latencyMs == 0,
              swaps.isEmpty, leaks.isEmpty, !isConversation, servedBy == nil,
              statusCode == 200 || statusCode == 403,
              !path.hasPrefix("/") || path.hasPrefix("/*") else { return nil }
        return "sql"
    }

    enum CodingKeys: String, CodingKey {
        case id, sessionID, profileID, timestamp, host, port, method, path
        case statusCode, requestBytes, responseBytes, latencyMs
        case swaps, leaks, bodyStored, isConversation, servedBy, wire
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        sessionID = try c.decode(UUID.self, forKey: .sessionID)
        profileID = try c.decode(UUID.self, forKey: .profileID)
        timestamp = try c.decode(Date.self, forKey: .timestamp)
        host = try c.decode(String.self, forKey: .host)
        port = try c.decode(Int.self, forKey: .port)
        method = try c.decode(String.self, forKey: .method)
        path = try c.decode(String.self, forKey: .path)
        statusCode = try c.decode(Int.self, forKey: .statusCode)
        requestBytes = try c.decode(Int.self, forKey: .requestBytes)
        responseBytes = try c.decode(Int.self, forKey: .responseBytes)
        latencyMs = try c.decode(Double.self, forKey: .latencyMs)
        swaps = try c.decode([SwapEntry].self, forKey: .swaps)
        leaks = try c.decode([LeakEntry].self, forKey: .leaks)
        bodyStored = try c.decode(Bool.self, forKey: .bodyStored)
        // Default false: pre-flag JSONL records won't have it.
        isConversation = try c.decodeIfPresent(Bool.self, forKey: .isConversation) ?? false
        servedBy = try c.decodeIfPresent(String.self, forKey: .servedBy)
        wire = try c.decodeIfPresent(String.self, forKey: .wire)
            ?? Self.legacyStatementWire(timestamp: timestamp, path: path, statusCode: statusCode,
                                        responseBytes: responseBytes, latencyMs: latencyMs,
                                        swaps: swaps, leaks: leaks, isConversation: isConversation,
                                        servedBy: servedBy)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(sessionID, forKey: .sessionID)
        try c.encode(profileID, forKey: .profileID)
        try c.encode(timestamp, forKey: .timestamp)
        try c.encode(host, forKey: .host)
        try c.encode(port, forKey: .port)
        try c.encode(method, forKey: .method)
        try c.encode(path, forKey: .path)
        try c.encode(statusCode, forKey: .statusCode)
        try c.encode(requestBytes, forKey: .requestBytes)
        try c.encode(responseBytes, forKey: .responseBytes)
        try c.encode(latencyMs, forKey: .latencyMs)
        try c.encode(swaps, forKey: .swaps)
        try c.encode(leaks, forKey: .leaks)
        try c.encode(bodyStored, forKey: .bodyStored)
        if isConversation { try c.encode(isConversation, forKey: .isConversation) }
        try c.encodeIfPresent(servedBy, forKey: .servedBy)
        try c.encodeIfPresent(wire, forKey: .wire)
    }
}

/// A token swap that fired on the wire. Previews only — the swap
/// engine kept the real bytes in memory.
public struct SwapEntry: Codable, Sendable {
    public let header: String           // e.g. "Authorization", "x-api-key"
    public let fakePreview: String      // kind + keyed fingerprint (SecretFingerprint), never token chars
    public let realPreview: String
    public init(header: String, fakePreview: String, realPreview: String) {
        self.header = header
        self.fakePreview = fakePreview
        self.realPreview = realPreview
    }

    enum CodingKeys: String, CodingKey { case header, fakePreview, realPreview }

    /// Records written before fingerprints hold "sk-a…bQAA" previews of the
    /// real secrets: never surface those characters (see
    /// `TraceStore.redactLegacyPreviews`, which also rewrites the files).
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        header = try c.decode(String.self, forKey: .header)
        fakePreview = legacyPreviewRedacted(try c.decode(String.self, forKey: .fakePreview))
        realPreview = legacyPreviewRedacted(try c.decode(String.self, forKey: .realPreview))
    }
}

/// A bearer-style token in the pre-swap request that bromure didn't
/// recognise — potentially a real secret the user pasted directly
/// into the VM, bypassing the swap system.
public struct LeakEntry: Codable, Sendable {
    public enum Suspicion: String, Codable, Sendable {
        /// Token has a recognised secret prefix (sk-ant-, ghp_, etc.)
        /// but isn't one we minted.
        case knownPrefix
        /// Long opaque value in an auth header that doesn't match a
        /// well-known fake-prefix shape but smells like a credential.
        case opaqueToken
    }
    public let header: String       // e.g. "Authorization"
    public let valuePreview: String // first/last few chars
    public let suspicion: Suspicion
    public init(header: String, valuePreview: String, suspicion: Suspicion) {
        self.header = header
        self.valuePreview = valuePreview
        self.suspicion = suspicion
    }

    enum CodingKeys: String, CodingKey { case header, valuePreview, suspicion }

    /// Legacy "first 4 … last 4" previews are redacted on load (see `SwapEntry`).
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        header = try c.decode(String.self, forKey: .header)
        valuePreview = legacyPreviewRedacted(try c.decode(String.self, forKey: .valuePreview))
        suspicion = try c.decode(Suspicion.self, forKey: .suspicion)
    }
}

/// `SecretFingerprint.redactLegacy` where it exists (the Mac app, which
/// holds the trace files). The iOS client only reads records the Mac
/// already served redacted.
private func legacyPreviewRedacted(_ s: String) -> String {
    #if os(macOS)
    SecretFingerprint.redactLegacy(s)
    #else
    s
    #endif
}

/// A workspace session's trace settings, as the proxy reads them per request
/// (MitmEngine.SessionTrace on macOS): which session its records file under,
/// and how much it records.
public struct TraceSession: Sendable {
    public let sessionID: UUID
    public let level: TraceLevel
    public init(sessionID: UUID, level: TraceLevel) {
        self.sessionID = sessionID
        self.level = level
    }
}
