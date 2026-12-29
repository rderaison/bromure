import Foundation

/// What a task may spend, in dollars at the models' list prices, and what it
/// spent. The user sets `dollars`; the rest is the engine's
/// (CodingTaskBudget.swift), kept through an editor's save.
struct TaskBudget: Codable, Equatable, Sendable {
    var dollars: Double
    var spend = ModelSpend()
    /// The agents' conversations counted for the task, one that was cleared
    /// or replaced included.
    var conversations: [String] = []
    /// Used up since: the agent's next turn is refused until the user adds
    /// to it. nil: not.
    var stoppedAt: Date?
    /// Its agent's spending doesn't come by here (a Mac's own agents, a
    /// session that also does other work): shown, never enforced.
    var uncounted: Bool?
    /// Its model costs nothing (the user's own server, on-device): nothing
    /// to hold it to.
    var free: Bool?

    static let presets: [Double] = [1, 2, 5, 10, 20, 50]
    static let range: ClosedRange<Double> = 0.01...10_000
    static let warnAt = 0.8

    init(dollars: Double) { self.dollars = dollars }

    var fraction: Double { dollars > 0 ? min(1, max(0, spend.dollars / dollars)) : 1 }
    var isNearlyUsed: Bool { fraction >= Self.warnAt }
    /// What "Add" adds: the preset nearest below the limit, so $5 gets $5
    /// more however often it was raised past that.
    var step: Double { Self.presets.last { $0 <= dollars } ?? dollars }
    var isStopped: Bool { stoppedAt != nil }

    /// "$1.24 of $5.00 (310k tokens)"
    var text: String {
        if uncounted == true {
            return NSLocalizedString("Spending can't be counted here, so the budget won't stop it", comment: "task budget")
        }
        return String(format: NSLocalizedString("%1$@ of %2$@ (%3$@ tokens)", comment: "task budget: spent, limit, a short token count"),
                      ModelSpend.dollarText(spend.dollars), ModelSpend.dollarText(dollars), ModelSpend.short(spend.usage.total))
    }

    /// What part of it no dollar limit can hold; nil: none.
    var unpricedText: String? {
        guard uncounted != true, free != true, spend.unpricedTokens > 0 else { return nil }
        return String(format: NSLocalizedString("%@ tokens have no known price and don't count toward the budget", comment: "task budget"),
                      ModelSpend.short(spend.unpricedTokens))
    }

    /// A limit set on what's counted so far; nil: none, or not a limit.
    static func merged(edited: TaskBudget?, stored: TaskBudget?) -> TaskBudget? {
        guard let edited, range.contains(edited.dollars) else { return nil }
        var b = stored ?? TaskBudget(dollars: edited.dollars)
        b.dollars = edited.dollars
        return b
    }
}
