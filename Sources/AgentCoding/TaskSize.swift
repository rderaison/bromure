import Foundation

/// How much model a task needs. The user says which model each size means,
/// per agent (`TaskModels`); the agent is started on it. nil on a task: the
/// model its agent uses anyway.
public enum TaskSize: String, Codable, CaseIterable, Sendable {
    case small, medium, large

    var label: String {
        switch self {
        case .small: return NSLocalizedString("Small", comment: "task size")
        case .medium: return NSLocalizedString("Medium", comment: "task size")
        case .large: return NSLocalizedString("Large", comment: "task size")
        }
    }
    var larger: TaskSize? { self == .small ? .medium : self == .medium ? .large : nil }
    var smaller: TaskSize? { self == .large ? .medium : self == .medium ? .small : nil }

    static var explanation: String {
        NSLocalizedString("The model a task's agent starts on, by the task's size. Leave one empty to use the agent's own model.", comment: "task size preference")
    }
}

/// Which model each size means, by agent (`Profile.Tool`'s raw value) and
/// size. What isn't set is `defaults`; set but empty: the agent's own model.
public struct TaskModels: Equatable, Sendable {
    public var chosen: [String: [String: String]]

    /// UserDefaults key mirroring the Preferences template's choice.
    static let appDefaultKey = "codingTasks.models"
    static var appDefault: TaskModels {
        get { TaskModels(UserDefaults.standard.dictionary(forKey: appDefaultKey) as? [String: [String: String]]) }
        set { UserDefaults.standard.set(newValue.chosen, forKey: appDefaultKey) }
    }

    /// The agents started with a model of our choosing.
    static let tools: [Profile.Tool] = [.claude, .codex]
    /// Claude's own names for its newest model of each kind. Codex has none:
    /// its sizes are its own model until the user picks.
    static let defaults = ["claude": ["small": "haiku", "medium": "sonnet", "large": "opus"]]

    init(_ chosen: [String: [String: String]]? = nil) { self.chosen = chosen ?? [:] }

    func model(_ tool: Profile.Tool, _ size: TaskSize) -> String? {
        guard Self.tools.contains(tool) else { return nil }
        let m = chosen[tool.rawValue]?[size.rawValue] ?? Self.defaults[tool.rawValue]?[size.rawValue] ?? ""
        return Self.isModel(m) || TaskRoute(m) != nil ? m : nil
    }

    mutating func set(_ tool: Profile.Tool, _ size: TaskSize, _ model: String) {
        chosen[tool.rawValue, default: [:]][size.rawValue] = model.trimmingCharacters(in: .whitespaces)
    }

    /// It becomes a word of the agent's command line: a name, never an
    /// option, a pattern or two words.
    static func isModel(_ s: String) -> Bool {
        guard let first = s.unicodeScalars.first, s.count <= 80 else { return false }
        func plain(_ c: Unicode.Scalar) -> Bool { c.isASCII && c.properties.isAlphabetic || ("0"..."9").contains(c) }
        return plain(first) && s.unicodeScalars.allSatisfy { plain($0) || "._:/-".unicodeScalars.contains($0) }
    }

    /// Every model by agent and size, for clients (`Profile.taskRowFields`).
    var row: [String: [String: String]] {
        Dictionary(uniqueKeysWithValues: Self.tools.map { t in
            (t.rawValue, Dictionary(uniqueKeysWithValues: TaskSize.allCases.map { ($0.rawValue, model(t, $0) ?? "") }))
        })
    }

    /// "Small (haiku)"; without a model, the size alone.
    func label(_ tool: Profile.Tool, _ size: TaskSize) -> String {
        model(tool, size).map { "\(size.label) (\(TaskRoute.name($0)))" } ?? size.label
    }

    /// A size and its model, as a card's button offers it.
    struct Choice: Equatable { var size: TaskSize; var model: String }

    /// A size down for a task that ran out of budget (from the agent's own
    /// model: medium), when it means another model.
    func cheaper(for t: CodingTask) -> Choice? {
        guard let s = t.size == nil ? .medium : t.size?.smaller, let m = model(t.tool, s), m != t.launchedModel else { return nil }
        return Choice(size: s, model: m)
    }

    /// A size up for a task whose checks used up their rounds, while its
    /// budget lasts.
    func stronger(for t: CodingTask) -> Choice? {
        guard let c = t.check, c.phase == .failed, c.sentBack >= TaskCheck.maxSendBacks, t.landing == nil,
              t.budget?.isStopped != true, let s = t.size?.larger, let m = model(t.tool, s), m != t.launchedModel else { return nil }
        return Choice(size: s, model: m)
    }
}
