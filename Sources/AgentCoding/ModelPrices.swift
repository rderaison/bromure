import Foundation

/// What the makers charge for their models through their API, in US dollars
/// per million tokens. A task's budget is counted at these: exact enough
/// with an API key, a yardstick on a subscription (nothing is billed then).
///
/// Read 2026-12-28 from the makers' own pages; check them when a model is
/// added:
///  - https://platform.claude.com/docs/en/about-claude/pricing
///  - https://developers.openai.com/docs/pricing (standard speed)
///  - https://docs.grok.com/docs/models
/// Kimi's page shows no figures to a plain fetch, so its models have no
/// price here (nil: never guessed).
struct ModelPrice: Equatable, Sendable {
    var input: Double
    var cacheRead: Double
    var cacheWrite: Double
    var cacheWriteLong: Double
    var output: Double
    /// Prompts longer than this many tokens (cached ones included) pay
    /// `long` for the whole request.
    var longAbove: Int?
    /// `long`'s prices over the ordinary ones: the prompt's, the output's.
    var longPrompt = 1.0
    var longOutput = 1.0

    /// Dollars for one request.
    func cost(_ u: ModelUsage) -> Double {
        let long = longAbove.map { u.prompt > $0 } ?? false
        let prompt = Double(u.input) * input + Double(u.cacheRead) * cacheRead
            + Double(u.cacheWrite - u.cacheWriteLong) * cacheWrite + Double(u.cacheWriteLong) * cacheWriteLong
        return (prompt * (long ? longPrompt : 1) + Double(u.output) * output * (long ? longOutput : 1)) / 1_000_000
    }

    /// The list price of `model` as a request or a reply names it: with a
    /// date, a cloud's prefix ("us.anthropic.…-v1:0") or a context mark
    /// ("[1m]") too. nil: not known.
    static func of(_ model: String) -> ModelPrice? {
        var m = model.lowercased()
        for mark in ["[1m]", "-latest"] where m.hasSuffix(mark) { m.removeLast(mark.count) }
        for p in ["claude-", "gpt-", "grok-"] {
            if let r = m.range(of: p) { m = String(m[r.lowerBound...]); break }
        }
        if let known = table[m] { return known }
        // A dated snapshot, or a cloud's version suffix: same model.
        let bare = m.replacingOccurrences(of: #"([-@]20\d{2}-?\d{2}-?\d{2})?(-v\d+(:\d+)?)?$"#,
                                          with: "", options: .regularExpression)
        return bare == m ? nil : table[bare]
    }

    /// Anthropic's: writes cost 1.25x (5 minutes) and 2x (1 hour) the input.
    private static func claude(_ input: Double, read: Double, _ output: Double) -> ModelPrice {
        ModelPrice(input: input, cacheRead: read, cacheWrite: input * 1.25, cacheWriteLong: input * 2, output: output)
    }

    /// OpenAI's: writes the same way where they're charged, and past 272,000
    /// tokens twice the prompt's price and 1.5 times the output's.
    private static func gpt(_ input: Double, read: Double, _ output: Double, writes: Bool = true,
                            long: Bool = true) -> ModelPrice {
        ModelPrice(input: input, cacheRead: read, cacheWrite: writes ? input * 1.25 : input,
                   cacheWriteLong: writes ? input * 2 : input, output: output,
                   longAbove: long ? 272_000 : nil, longPrompt: 2, longOutput: 1.5)
    }

    /// xAI's: twice everything from 200,000 tokens.
    private static func grok(_ input: Double, read: Double, _ output: Double) -> ModelPrice {
        ModelPrice(input: input, cacheRead: read, cacheWrite: input, cacheWriteLong: input, output: output,
                   longAbove: 199_999, longPrompt: 2, longOutput: 2)
    }

    private static let table: [String: ModelPrice] = {
        var haiku = claude(0.10, read: 0.01, 0.50)
        haiku.longAbove = 100_000; haiku.longPrompt = 5; haiku.longOutput = 5
        return [
            "claude-fable-5-2": claude(8, read: 0.20, 40),
            "claude-mythos-5-2": claude(8, read: 0.20, 40),
            "claude-fable-5-1": claude(10, read: 0.25, 50),
            "claude-mythos-5-1": claude(10, read: 0.25, 50),
            "claude-fable-5": claude(10, read: 1, 50),
            "claude-mythos-5": claude(10, read: 1, 50),
            "claude-opus-5-6": claude(4, read: 0.20, 20),
            "claude-opus-5-5": claude(4, read: 0.20, 20),
            "claude-opus-5": claude(5, read: 0.50, 25),
            "claude-opus-4-8": claude(5, read: 0.50, 25),
            "claude-opus-4-7": claude(5, read: 0.50, 25),
            "claude-opus-4-6": claude(5, read: 0.50, 25),
            "claude-opus-4-5": claude(5, read: 0.50, 25),
            "claude-opus-4-1": claude(15, read: 1.50, 75),
            "claude-sonnet-5-6": claude(2, read: 0.10, 10),
            "claude-sonnet-5-5": claude(2, read: 0.10, 10),
            "claude-sonnet-5": claude(2, read: 0.20, 10),
            "claude-sonnet-4-6": claude(3, read: 0.30, 15),
            "claude-sonnet-4-5": claude(3, read: 0.30, 15),
            "claude-haiku-5-5": haiku,
            "claude-haiku-4-5": claude(1, read: 0.10, 5),

            "gpt-6.3-astra": gpt(8, read: 0.40, 40),
            "gpt-6.2-astra": gpt(8, read: 0.40, 40),
            "gpt-6-astra": gpt(10, read: 1, 50),
            "gpt-6.2-sol": gpt(2, read: 0.10, 10),
            "gpt-6.1-sol": gpt(2, read: 0.10, 10),
            "gpt-6-sol": gpt(2, read: 0.20, 10),
            "gpt-6.1-terra": gpt(1, read: 0.05, 5),
            "gpt-6-luna": gpt(0.10, read: 0.01, 0.50),
            "gpt-5.6-sol": gpt(5, read: 0.50, 30),
            "gpt-5.6-terra": gpt(2, read: 0.20, 12),
            "gpt-5.6-luna": gpt(0.20, read: 0.02, 1.20),
            "gpt-5.5": gpt(5, read: 0.50, 30, writes: false),
            "gpt-5.4": gpt(2.50, read: 0.25, 15, writes: false),
            "gpt-5.4-mini": gpt(0.75, read: 0.075, 4.50, writes: false, long: false),
            "gpt-5.4-nano": gpt(0.20, read: 0.02, 1.25, writes: false, long: false),
            "gpt-5.3-codex": gpt(1.75, read: 0.175, 14, writes: false, long: false),
            "gpt-5.2": gpt(1.75, read: 0.175, 14, writes: false, long: false),
            "gpt-5.1": gpt(1.25, read: 0.125, 10, writes: false, long: false),

            "grok-4.7": grok(2, read: 0.50, 6),
            "grok-4.6": grok(2, read: 0.50, 6),
            "grok-4.5": grok(2, read: 0.30, 6),
            "grok-4.3": grok(1.25, read: 0.20, 2.50),
        ]
    }()
}

/// What a conversation, or a task, has used and what that costs at list price.
struct ModelSpend: Codable, Equatable, Sendable {
    var usage = ModelUsage()
    var dollars = 0.0
    /// Tokens of models without a known price: not in `dollars`.
    var unpricedTokens = 0

    init() {}
    /// `cost`: what its seller said it cost; else by the model's list price.
    init(_ u: ModelUsage, model: String?, cost: Double? = nil) {
        usage = u
        if let cost { dollars = cost } else if let p = model.flatMap(ModelPrice.of) { dollars = p.cost(u) } else { unpricedTokens = u.total }
    }

    var isEmpty: Bool { usage.isEmpty }

    static func + (a: Self, b: Self) -> Self {
        var s = Self()
        s.usage = a.usage + b.usage
        s.dollars = a.dollars + b.dollars
        s.unpricedTokens = a.unpricedTokens + b.unpricedTokens
        return s
    }

    /// "$1.24 (310k tokens)"; without a price, the tokens alone.
    var text: String {
        let tokens = String(format: NSLocalizedString("%@ tokens", comment: "a task's spend; %@ = a short count, 310k"),
                            Self.short(usage.total))
        return dollars == 0 && unpricedTokens > 0 ? tokens : "\(Self.dollarText(dollars)) (\(tokens))"
    }

    static func dollarText(_ d: Double) -> String {
        d > 0 && d < 0.01 ? "<$0.01" : String(format: "$%.2f", d)
    }

    static func short(_ n: Int) -> String {
        switch n {
        case ..<1000: return "\(n)"
        case ..<999_500: return "\(Int((Double(n) / 1000).rounded()))k"
        default: return String(format: "%.1fM", Double(n) / 1_000_000)
        }
    }
}
