import Foundation

/// What typing a message needs of the session's tab (`SessionTab`; a fake in
/// tests). Every look is fresh: the tab may close, its agent leave, a dialog
/// open between two of them.
protocol TypingTab {
    /// The session's own tab, by a name never reused (tmux's window id).
    func find() -> TypingTabState
    func front() -> TypingFront
    /// What the tab shows; nil when tmux doesn't answer.
    func screen() -> TypingScreen?
    /// Whether `text` would itself be taken for a menu on a screen.
    func readsAsMenu(_ text: String) -> Bool
    func paste(_ body: String) -> Bool
    func enter() -> Bool
    /// The agent was opened moments ago and may not show up yet.
    var isStarting: Bool { get }
    /// It may not have drawn its input box yet: a TUI loses what is typed
    /// before that.
    var isFresh: Bool { get }
}

enum TypingTabState: Equatable { case open(String), gone, unknown }

/// Who holds the tab's foreground (its tty's foreground process group).
enum TypingFront: Equatable { case agent, other, unknown }

struct TypingScreen: Equatable {
    var text: String
    /// A menu, picker or approval dialog is up.
    var menu: Bool
    /// What the input box holds ("" when empty); nil: no box recognized.
    var box: String?
}

/// Types a message into a session's agent, then Enter -- split like the
/// client's own `typeCommand`, so a TUI sees a paste followed by a key.
///
/// Never while the agent has a menu or approval dialog up (a digit or
/// Return would answer it): the text waits, up to `patience`, and `waiting`
/// is told why. Only into the session's own agent: looked at before the
/// paste and again before the Enter, which the shell an agent left would
/// run (CWE-863). One message at a time per tab: two pasted into the same
/// input box would go in as one.
struct MessageTyping {
    enum Result: Equatable {
        case typed
        /// Nothing went in.
        case notTyped(String)
        /// The text is in the agent's input box, not sent.
        case leftInBox(String)
        var problem: String? {
            switch self {
            case .typed: return nil
            case .notTyped(let w), .leftInBox(let w): return w
            }
        }
    }

    var tab: any TypingTab
    var lanes: TypingLanes
    var patience: TimeInterval
    var waiting: (String) -> Void = { _ in }
    /// Pauses and limits are divided by this (tests).
    var hurry: Double = 1

    static let dialog = "The agent is waiting for an answer to a question or approval, so the message wasn't typed. Answer it, then send again."
    static let noAgent = "The agent isn't in front in its tab (it exited, or another program is running there), so the message wasn't typed."
    static let tabGone = "The session's tab is gone, so the message wasn't typed."
    static let noTmux = "tmux isn't answering, so the message wasn't typed."
    static let laneBusy = "Another message is still being typed into this session, so this one wasn't."
    static let pasteFailed = "The message couldn't be pasted into the agent's terminal."
    static let starting = "The agent is still starting, so the message wasn't typed."
    static let inBox = " The message is in its input box, not sent."

    /// How long an agent that was just started may take to show up and draw
    /// its input box.
    static let startupGrace: TimeInterval = 30
    private static let tmuxGrace: TimeInterval = 10

    private func pause(_ s: TimeInterval) { Thread.sleep(forTimeInterval: s / hurry) }

    func type(_ body: String) -> Result {
        let start = Date()
        func after(_ s: TimeInterval) -> Date { start.addingTimeInterval(s / hurry) }
        let deadline = after(patience), grace = after(Self.startupGrace), tmuxBack = after(Self.tmuxGrace)

        /// The tab, when the message may be typed now; else why not, and
        /// until when waiting may help (nil: it can't).
        func ready() -> (id: String?, why: String, until: Date?) {
            let id: String
            switch tab.find() {
            case .open(let i): id = i
            case .gone: return (nil, Self.tabGone, nil)
            case .unknown: return (nil, Self.noTmux, tmuxBack)
            }
            switch tab.front() {
            case .agent: break
            case .other: return (nil, Self.noAgent, tab.isStarting ? grace : nil)
            case .unknown: return (nil, Self.noTmux, tmuxBack)
            }
            guard let s = tab.screen() else { return (nil, Self.noTmux, tmuxBack) }
            if s.menu { return (nil, Self.dialog, deadline) }
            // One whose box we can't read goes ahead once it holds still.
            if tab.isFresh, Date() < grace, s.box == nil {
                pause(2)
                if s.text.allSatisfy(\.isWhitespace) || tab.screen() != s { return (nil, Self.starting, grace) }
            }
            return (id, "", nil)
        }

        var id = ""
        var lane: DispatchSemaphore?
        while lane == nil {
            var r = ready()
            if let found = r.id {
                let l = lanes.lane(found)
                guard l.wait(timeout: .now() + max(0, deadline.timeIntervalSinceNow)) == .success else {
                    return .notTyped(Self.laneBusy)
                }
                // The one before us may have left a dialog up.
                r = ready()
                if let still = r.id, still == found {
                    id = still
                    lane = l
                    continue
                }
                l.signal()
                if r.id != nil { continue }
            }
            guard let until = r.until, Date() < until else { return .notTyped(r.why) }
            waiting(r.why)
            pause(2)
        }
        defer { lane?.signal() }

        let before = tab.screen()
        guard tab.paste(body) else { return .notTyped(Self.pasteFailed) }
        // Enter only once the paste is on screen (a TUI that is still busy
        // reading it would take the Return as part of it).
        pause(0.6)
        for _ in 0..<12 where tab.screen() == before { pause(0.25) }

        // The text is in: from here only the Enter may be tried again.
        func mayEnter() -> (why: String?, dialog: Bool) {
            switch tab.find() {
            case .open(id): break
            case .unknown: return ("tmux stopped answering." + Self.inBox, false)
            default: return ("The session's tab closed before the message was sent.", false)
            }
            switch tab.front() {
            case .agent: break
            case .other: return ("The agent left its tab before the message was sent.", false)
            case .unknown: return ("tmux stopped answering." + Self.inBox, false)
            }
            guard let s = tab.screen() else { return ("tmux stopped answering." + Self.inBox, false) }
            return s.menu && !isOurs(s)
                ? ("The agent opened a question or approval while the message was going in." + Self.inBox, true)
                : (nil, false)
        }
        /// A message like "1. Fix the login" in the input box reads as a
        /// menu's first row.
        func isOurs(_ s: TypingScreen) -> Bool {
            guard let box = s.box, !box.hasPrefix("[Pasted") else { return false }
            return Self.holds(box, body) && tab.readsAsMenu("❯ " + body)
        }
        while case let (why?, dialog) = mayEnter() {
            guard dialog, Date() < deadline else { return .leftInBox(why) }
            waiting("The message is in the agent's input box; it goes once the open question or approval is answered.")
            pause(2)
        }
        for attempt in 0..<2 {
            if attempt > 0, mayEnter().why != nil { break }
            let shown = tab.screen()
            guard tab.enter() else { return .leftInBox("tmux stopped answering." + Self.inBox) }
            for _ in 0..<8 {
                pause(0.3)
                // A working agent's screen moves by itself: the text must be
                // out of the box too, when the box can be read.
                if let now = tab.screen(), now != shown, !Self.holds(now.box, body) { return .typed }
            }
        }
        return .leftInBox("The agent didn't react to Enter." + Self.inBox)
    }

    /// The input box still shows `body` (or a paste folded into a
    /// "[Pasted text ...]" note).
    static func holds(_ box: String?, _ body: String) -> Bool {
        guard let box, !box.isEmpty else { return false }
        if box.hasPrefix("[Pasted") { return true }
        func squash(_ s: some StringProtocol) -> String { s.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        let first = squash(body.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "\n", maxSplits: 1).first ?? "").prefix(24)
        return !first.isEmpty && squash(box).hasPrefix(first)
    }
}

/// The turn to type into each tab, by its window id.
final class TypingLanes: @unchecked Sendable {
    private let lock = NSLock()
    private var lanes: [String: DispatchSemaphore] = [:]
    func lane(_ window: String) -> DispatchSemaphore {
        lock.lock(); defer { lock.unlock() }
        if let l = lanes[window] { return l }
        let l = DispatchSemaphore(value: 1)
        lanes[window] = l
        return l
    }
}
