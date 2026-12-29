import Foundation

/// The tokens one request used, each counted once: `input` leaves out what
/// the cache served or stored (OpenAI's `input_tokens` includes the cached
/// ones, Anthropic's doesn't).
struct ModelUsage: Codable, Equatable, Sendable {
    var input = 0
    var output = 0
    var cacheRead = 0
    var cacheWrite = 0
    /// Of `cacheWrite`, what was stored for longer (Anthropic: 1 hour).
    var cacheWriteLong = 0

    var prompt: Int { input + cacheRead + cacheWrite }
    var total: Int { prompt + output }
    var isEmpty: Bool { total == 0 }

    static func + (a: Self, b: Self) -> Self {
        Self(input: a.input + b.input, output: a.output + b.output,
             cacheRead: a.cacheRead + b.cacheRead, cacheWrite: a.cacheWrite + b.cacheWrite,
             cacheWriteLong: a.cacheWriteLong + b.cacheWriteLong)
    }
}

/// Reads the model and the token counts out of a model's reply as it goes
/// by: Anthropic Messages, OpenAI Chat Completions and Responses, streamed
/// or whole. Fed piece by piece, so a reply cut off midway still counts what
/// it said so far (Anthropic says what the prompt cost first).
struct ModelUsageMeter {
    private(set) var model: String?
    private(set) var usage = ModelUsage()
    private(set) var sawUsage = false
    /// What the seller says it cost, in dollars (OpenRouter does).
    private(set) var cost: Double?

    private var line = Data()
    /// The line is longer than `maxLine`: skipped to its end.
    private var skipping = false
    /// nil until the first byte that isn't white space: `{` = one JSON body.
    private var whole: Bool?
    private static let maxLine = 4 << 20

    init() {}

    mutating func feed(_ chunk: Data) {
        if whole == nil {
            guard let first = chunk.first(where: { !($0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09) }) else { return }
            whole = first == UInt8(ascii: "{")
        }
        if whole == true { append(chunk); return }
        var rest = chunk[...]
        while let nl = rest.firstIndex(of: 0x0A) {
            append(rest[rest.startIndex..<nl])
            endLine()
            rest = rest[rest.index(after: nl)...]
        }
        append(rest)
    }

    /// The reply ended (or was cut off).
    mutating func finish() { endLine() }

    private mutating func append(_ d: Data) {
        guard !skipping else { return }
        if line.count + d.count > Self.maxLine { skipping = true; line = Data(); return }
        line.append(d)
    }

    private mutating func endLine() {
        defer { line = Data(); skipping = false }
        guard !skipping, !line.isEmpty else { return }
        var json = line
        if whole != true {
            guard line.starts(with: Data("data:".utf8)) else { return }
            json = line.dropFirst(5)
        }
        // Most events carry text only: no need to parse those.
        guard json.range(of: Data("\"usage\"".utf8)) != nil || (model == nil && json.range(of: Data("\"model\"".utf8)) != nil),
              let o = (try? JSONSerialization.jsonObject(with: Data(json))) as? [String: Any] else { return }
        read(o)
    }

    /// One event, or a whole reply (a WebSocket message is one too).
    mutating func read(_ o: [String: Any]) {
        // Anthropic's `message_start` holds a message, Responses' events a response.
        let inner = o["message"] as? [String: Any] ?? o["response"] as? [String: Any]
        for part in [inner, o].compactMap({ $0 }) {
            if model == nil, let m = part["model"] as? String, !m.isEmpty { model = m }
            if let u = part["usage"] as? [String: Any] { take(u) }
        }
    }

    /// Each event carries running totals of the same reply: the latest wins,
    /// field by field (`message_delta` may name only the output).
    private mutating func take(_ u: [String: Any]) {
        func n(_ d: [String: Any]?, _ k: String) -> Int? { (d?[k] as? NSNumber).map { max(0, $0.intValue) } }
        if let c = (u["cost"] as? NSNumber)?.doubleValue, c.isFinite, c >= 0 { cost = c }
        if u["prompt_tokens"] != nil || u["input_tokens_details"] != nil {
            // OpenAI: the cached tokens are part of the input.
            let details = u["input_tokens_details"] as? [String: Any] ?? u["prompt_tokens_details"] as? [String: Any]
            let all = n(u, "prompt_tokens") ?? n(u, "input_tokens") ?? 0
            usage.cacheRead = min(all, n(details, "cached_tokens") ?? 0)
            // Not every API version says it; what it leaves out counts as input.
            usage.cacheWrite = min(all - usage.cacheRead, n(details, "cache_write_tokens") ?? 0)
            usage.input = all - usage.cacheRead - usage.cacheWrite
            usage.output = n(u, "completion_tokens") ?? n(u, "output_tokens") ?? usage.output
            sawUsage = true
            return
        }
        guard u["input_tokens"] != nil || u["output_tokens"] != nil else { return }
        usage.input = n(u, "input_tokens") ?? usage.input
        usage.output = n(u, "output_tokens") ?? usage.output
        usage.cacheRead = n(u, "cache_read_input_tokens") ?? usage.cacheRead
        usage.cacheWrite = n(u, "cache_creation_input_tokens") ?? usage.cacheWrite
        if let long = n(u["cache_creation"] as? [String: Any], "ephemeral_1h_input_tokens") { usage.cacheWriteLong = long }
        usage.cacheWriteLong = min(usage.cacheWriteLong, usage.cacheWrite)
        sawUsage = true
    }
}
