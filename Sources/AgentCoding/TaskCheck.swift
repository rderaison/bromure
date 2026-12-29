import Foundation

// MARK: - The Checking step (model)
//
// A finished coding task can be looked at by a second agent before the user
// is asked to review it: it runs the project's tests, reads the change
// against the brief, and either lets the card through or sends it back with
// what it found. Off unless turned on (Preferences, a workspace, a task).
//
// The card stays in the Review stage meanwhile (`CodingTask.check`): a stage
// an older app or client doesn't know would make it drop the whole task.

/// Whether finished tasks are checked: the task's own choice, else its
/// workspace's, else the app's (off).
public enum TaskChecking {
    /// UserDefaults key mirroring the Preferences template's choice.
    public static let appDefaultKey = "codingTasks.check"

    public static var appDefault: Bool {
        get { UserDefaults.standard.bool(forKey: appDefaultKey) }
        set { UserDefaults.standard.set(newValue, forKey: appDefaultKey) }
    }

    static func label(_ on: Bool) -> String {
        on ? NSLocalizedString("On", comment: "task check preference") : NSLocalizedString("Off", comment: "task check preference")
    }

    static var explanation: String {
        NSLocalizedString("Before a finished task is yours to review, a second agent runs the project's tests and reads the change. What it finds goes back to the first agent, twice at most. It uses another agent than the one that did the work when the workspace has one. This uses more of your plan or API credit.",
                          comment: "task check preference")
    }

    public static func resolve(task: Bool?, workspace: Bool?, app: Bool) -> Bool {
        task ?? workspace ?? app
    }
}

/// The latest check of a task's work.
struct TaskCheck: Codable, Equatable, Sendable {
    enum Phase: String, Codable, Sendable {
        /// The second agent is at it.
        case running
        case passed
        /// It found something. Sent back to the agent, or (out of rounds, or
        /// the user has comments of their own waiting) left for the user.
        case failed
        /// No verdict: it couldn't start, ran out of time, or changed the
        /// files it was checking. Says nothing about the work.
        case unfinished
    }

    var phase: Phase
    /// Names the run's folder in the guest, and what its verdict is signed
    /// with; a late answer of an earlier run is told by it.
    var runID: UUID
    /// The agent that checks (`Profile.Tool`'s raw value).
    var checker: String
    var startedAt: Date
    var endedAt: Date?
    /// How many times a check has sent this work back since the user last
    /// had a say (`TaskCheck.maxSendBacks` is the limit).
    var sentBack: Int
    /// What it said, in a sentence or two; or why there's no verdict.
    var summary: String?

    static let maxSendBacks = 2
    /// How long a check may take before it's given up on.
    static let timeLimit: TimeInterval = 45 * 60

    var checkerName: String { Profile.Tool(rawValue: checker)?.displayName ?? checker }
}

extension CodingTask {
    /// In Review, but a second agent is still looking at it: not the user's
    /// turn yet (they may still open, approve or send it back).
    var isBeingChecked: Bool { stage == .testing && check?.phase == .running }

    /// A running check is over once the card left Review or is being landed:
    /// the user (or the agent) moved on without it.
    static func settleCheck(_ t: inout CodingTask) {
        guard t.check?.phase == .running, t.stage != .testing || t.landing != nil else { return }
        t.check = nil
    }
}

extension CodingTaskStore {
    /// A check runs in workspace `id`: Memory saver leaves it up meanwhile
    /// (the checker has no tab, and waits quietly on its model).
    func checksWork(in id: UUID) -> Bool { tasks.contains { $0.profileID == id && $0.isBeingChecked } }
}

extension Profile {
    /// How the workspace's tasks finish, in its `/state` row: its own choice,
    /// else the host's app default, which a remote client can't see. A row
    /// with `taskCheck` also says the host can check tasks at all.
    var taskRowFields: [String: Any] {
        ["taskFinish": (taskFinish ?? TaskFinish.appDefault).rawValue,
         "taskCheck": taskCheck ?? TaskChecking.appDefault,
         "taskModels": models.row]
    }

    /// The same, read back into a client's mirrored workspace. An older host
    /// sends neither: merge, and no checks (nil), whatever this device's own
    /// defaults are.
    mutating func applyTaskFields(from row: [String: Any]) {
        taskFinish = (row["taskFinish"] as? String).flatMap(TaskFinish.init(rawValue:)) ?? .merge
        taskCheck = row["taskCheck"] as? Bool
        taskModels = row["taskModels"] as? [String: [String: String]]
        taskModelGroups = (row["taskModelOptions"] as? [[String: Any]])?.compactMap(TaskModelGroup.init(row:))
    }

    /// The model of each task size here.
    var models: TaskModels { taskModels.map { TaskModels($0) } ?? .appDefault }
}

/// What a check answered.
struct TaskCheckVerdict: Equatable, Sendable {
    struct Issue: Equatable, Sendable {
        var file: String?
        var line: Int?
        var text: String
    }
    var passed: Bool
    var summary: String
    var issues: [Issue]

    static let maxIssues = 20
    static let maxText = 800

    /// The verdict in a checker's reply, or nil when it holds none. Lines
    /// are signed with the run's own word, so text the checker quotes from
    /// the repository isn't read as its answer; the last verdict counts.
    static func parse(_ out: String, word: String) -> TaskCheckVerdict? {
        var passed: Bool?
        var summary = ""
        var issues: [Issue] = []
        for raw in out.split(whereSeparator: \.isNewline) {
            // Markdown around a line (a bullet, bold, a code tick) is no part of it.
            let line = raw.trimmingCharacters(in: CharacterSet(charactersIn: " \t*`->"))
            func value(_ key: String) -> String? {
                let p = "\(key)-\(word):"
                guard line.hasPrefix(p) else { return nil }
                return clean(String(line.dropFirst(p.count)))
            }
            if let v = value("SUMMARY") {
                summary = v
            } else if let v = value("ISSUE"), !v.isEmpty {
                if issues.count < maxIssues { issues.append(issue(v)) }
            } else if let v = value("VERDICT") {
                switch v.uppercased() {
                case "PASS": passed = true
                case "FAIL": passed = false
                default: break
                }
            }
        }
        guard let passed else { return nil }
        // It found something it wants fixed and still said PASS: the word is
        // the verdict, the rest is for the user to read.
        if !passed, issues.isEmpty {
            guard !summary.isEmpty else { return nil }
            issues = [Issue(file: nil, line: nil, text: summary)]
        }
        return TaskCheckVerdict(passed: passed, summary: summary, issues: issues)
    }

    /// "Sources/App.swift:42 | the text", the place optional.
    private static func issue(_ s: String) -> Issue {
        guard let bar = s.range(of: " | ") else { return Issue(file: nil, line: nil, text: s) }
        let place = s[..<bar.lowerBound].trimmingCharacters(in: .whitespaces)
        let text = s[bar.upperBound...].trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, !place.isEmpty, !place.contains(" "), place != "-" else {
            return Issue(file: nil, line: nil, text: text.isEmpty ? s : text)
        }
        if let colon = place.lastIndex(of: ":"), let n = Int(place[place.index(after: colon)...]), n > 0 {
            return Issue(file: String(place[..<colon]), line: n, text: text)
        }
        return Issue(file: place, line: nil, text: text)
    }

    /// Typed into an agent and shown on a card: no control characters, and
    /// not without end.
    private static func clean(_ s: String) -> String {
        let t = String(String.UnicodeScalarView(s.unicodeScalars.filter {
            $0.value >= 0x20 && !(0x7F...0x9F).contains($0.value)
        })).trimmingCharacters(in: .whitespaces)
        return t.count > maxText ? String(t.prefix(maxText)) + "…" : t
    }
}
