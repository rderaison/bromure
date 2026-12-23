import Foundation
import Observation
import SwiftUI

// MARK: - Decisions inbox: the model
//
// The main window's home. Every moment an agent waits on the user (a
// question, an approval, a sign-in, an error, a finished turn, a task's ask,
// one of Bromure's own consent prompts) is one message in a ranked list,
// read and answered like mail — the conversation it came from stays out of
// sight (it's one click away, and still answers the old way).
//
// Nothing here owns state the app didn't already have: decisions are
// derived from the session store, the task board and the consent panels on
// every refresh, and answered through the same view-free paths the
// Switchboard uses (`DecisionInboxHost`). What the inbox adds is the
// question's detail (read on demand from the transcript and the screen),
// what the user put away ("Done"), and the ranking.

/// One thing waiting on the user.
struct Decision: Identifiable, Equatable {
    enum Kind: String, Equatable, CaseIterable {
        /// An AskUserQuestion round.
        case question
        /// A dialog on the agent's screen: a tool approval, a picker, a trust prompt.
        case approval
        /// The agent's account needs signing in again.
        case signIn
        /// It couldn't go on: a provider error, a quota, a Bromure block, a failed start.
        case failure
        /// It finished its turn and waits for what's next.
        case turnDone
        /// A board task's agent asked the user something.
        case taskAsk
        /// Bromure itself asks (guardrails, supply chain, a lifecycle prompt).
        case consent

        var label: String {
            switch self {
            case .question: return NSLocalizedString("Asks you", comment: "inbox kind")
            case .approval: return NSLocalizedString("Approval", comment: "inbox kind")
            case .signIn:   return NSLocalizedString("Sign in", comment: "inbox kind")
            case .failure:  return NSLocalizedString("Blocked", comment: "inbox kind")
            case .turnDone: return NSLocalizedString("Finished", comment: "inbox kind: the agent finished its turn")
            case .taskAsk:  return NSLocalizedString("Task question", comment: "inbox kind")
            case .consent:  return NSLocalizedString("Security", comment: "inbox kind")
            }
        }

        var symbol: String {
            switch self {
            case .question: return "questionmark.bubble"
            case .approval: return "hand.raised"
            case .signIn:   return "person.badge.key"
            case .failure:  return "exclamationmark.octagon"
            case .turnDone: return "checkmark.seal"
            case .taskAsk:  return "checklist"
            case .consent:  return "lock.shield"
            }
        }
    }

    /// An agent waits on the user (a question, a dialog, a failure, a
    /// sign-in, a task's or Bromure's ask), not a finished turn.
    var isAsk: Bool { kind != .turnDone }

    enum Priority: Int, Comparable {
        case low = 1, normal, high, urgent
        static func < (a: Priority, b: Priority) -> Bool { a.rawValue < b.rawValue }
        var label: String {
            switch self {
            case .low:    return NSLocalizedString("Low", comment: "inbox priority")
            case .normal: return NSLocalizedString("Normal", comment: "inbox priority")
            case .high:   return NSLocalizedString("High", comment: "inbox priority")
            case .urgent: return NSLocalizedString("Urgent", comment: "inbox priority")
            }
        }
    }

    /// "s:<session>", "t:<task>", "c:<consent request>".
    let id: String
    var kind: Kind
    var priority: Priority
    /// What the row leads with: the session's or task's title.
    var subject: String
    /// One line: the question, the error, the agent's last words.
    var preview: String
    /// Who's asking (nil: Bromure itself).
    var tool: Profile.Tool?
    /// The session's @nickname, when it has one.
    var nickname: String?
    var workspace: String
    var at: Date
    /// Not opened since it came in.
    var unread: Bool
    var sessionID: UUID?
    var taskID: UUID?
    var askID: UUID?
    /// Consent: the request, its choices, the one that denies, when no
    /// answer becomes that one.
    var consentID: UUID?
    var choices: [String] = []
    var denyIndex: Int?
    var deadline: Date?
    /// What the user put away: the same signature is never shown again;
    /// a new one (another reply, another question) is a new message.
    var signature: String
    /// What the detail is read for: a new key reads it again. Without the
    /// detail's own content, which the signature carries.
    var readKey: String = ""
    /// Why it failed, when trying again may be all it takes.
    var cause: Cause?
    enum Cause: String, Equatable { case limit, unreachable }

    /// "@nick" when the session has one, else its agent.
    var sender: String {
        if let nickname, !nickname.isEmpty { return "@" + nickname }
        if let tool { return tool.displayName }
        return kind == .taskAsk ? NSLocalizedString("Task board", comment: "inbox sender") : "Bromure"
    }
}

/// What a decision says, read when it's opened (or ahead of time for the
/// top of the list): the conversation's last turns, the question round, the
/// dialog on screen.
struct DecisionDetail: Equatable {
    /// User and agent turns before the one that asks, oldest first.
    var earlier: [TranscriptItem] = []
    /// The agent's message that asks (or that ended its turn), whole.
    var message: String?
    var messageAt: Date?
    /// The charts it drew in that turn (`show_chart`), oldest first.
    var charts: [DisplayRequest] = []
    /// The AskUserQuestion round waiting, in order.
    var questions: [TranscriptQuestion] = []
    /// When the round was asked (its first question's time), if known.
    var askedAt: Date?
    /// The turn answered a line the host typed (another agent's request, a
    /// Switchboard or policy notice), not the user: it isn't theirs to read.
    var answeredHost = false
    /// The dialog on the agent's screen.
    var prompt: TerminalPrompt?
    var failure: SessionFailure?
    /// Its screen was to be read and couldn't be (nothing known from
    /// before): what it asks isn't known yet, and it's read again in a while.
    var screenMissed = false
    /// The decision's read key this was read for.
    var signature: String
    var readAt = Date()

    /// What it asks, in a few bytes: another question or another dialog
    /// in the same turn is another message (dismissing one hides only it).
    var fingerprint: String {
        var parts: [String] = []
        for q in questions {
            parts.append(q.question)
            parts.append(contentsOf: q.options.map(\.label))
        }
        if let p = prompt {
            parts += ["\(p.kind)", p.title, p.detail] + p.options.map(\.label)
        }
        guard !parts.isEmpty else { return "" }
        var h: UInt64 = 0xcbf29ce484222325
        for b in parts.joined(separator: "\u{1F}").utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return String(h, radix: 36)
    }
}

/// What the inbox needs from the app: the records, and the view-free ways
/// to answer them. `ACAppDelegate` implements it; the tests fake it.
@MainActor
protocol DecisionInboxHost: AnyObject {
    var inboxSessions: [AgentSession] { get }
    func inboxBucket(_ s: AgentSession) -> SessionBucket
    func inboxWorkspaceName(_ profileID: UUID) -> String
    var inboxTasks: [CodingTask] { get }
    var inboxConsents: [DecisionConsent] { get }
    func inboxLastReply(_ id: UUID) -> String?
    func inboxTranscript(_ s: AgentSession) async -> [TranscriptItem]
    func inboxScreen(_ s: AgentSession) async -> String?
    func inboxSend(_ s: AgentSession, _ text: String) async throws
    func inboxPressKeys(_ s: AgentSession, _ keys: [String]) async throws
    func inboxAnswerQuestions(_ s: AgentSession, _ keys: [String]) async throws
    func inboxMarkRead(_ id: UUID)
    func inboxAnswerTask(_ taskID: UUID, askID: UUID?, text: String) async -> Bool
    func inboxAnswerConsent(_ id: UUID, choice: Int) -> Bool
    func inboxOpenChat(_ sessionID: UUID)
    func inboxOpenTask(_ taskID: UUID)
}

/// A question Bromure itself is asking, from wherever it's on record.
struct DecisionConsent: Equatable {
    let id: UUID
    let profileID: UUID?
    let title: String
    var message: String
    let choices: [String]
    let denyIndex: Int?
    let deadline: Date?
    var askedAt: Date
    /// What the question is about, shown in full before its choices: a
    /// prompt-injection consent's flagged text ("review it below"). An
    /// inbox that showed only the message offered Allow on content it never
    /// showed (Finding CWE-451, "Local inbox allows prompt-injection
    /// approval without showing flagged content").
    var detail: String? = nil

    /// The detail, if it says anything.
    static func shownDetail(_ text: String?) -> String? {
        guard let t = text, !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return t
    }
}

enum InboxError: LocalizedError {
    case refused(String)
    var errorDescription: String? { if case .refused(let s) = self { return s }; return nil }
}

@MainActor
@Observable
final class DecisionInboxModel {
    enum Tab: String, CaseIterable, Identifiable {
        case needsYou, inProgress, done
        var id: String { rawValue }
        var title: String {
            switch self {
            case .needsYou:   return NSLocalizedString("For you", comment: "inbox tab: what waits on the user, and turns that just finished")
            case .inProgress: return NSLocalizedString("In progress", comment: "inbox tab")
            case .done:       return NSLocalizedString("Done", comment: "inbox tab")
            }
        }
    }

    @ObservationIgnored weak var host: (any DecisionInboxHost)?

    var tab: Tab = .needsYou
    /// The agent the list is narrowed to (nil: all).
    var toolFilter: Profile.Tool?
    /// The message open in the reader (nil: the list).
    var openID: String?
    /// The row the keyboard is on.
    var focusID: String?
    /// Replies being written, by decision: they outlive the reader (Esc, the
    /// next message, an agent that went on by itself).
    var drafts: [String: String] = [:]

    /// Messages one answer settles fold into one row (`DecisionGroup`).
    var grouping: Bool {
        didSet { defaults.set(grouping, forKey: Self.groupingKey) }
    }
    /// The groups open in the list.
    var expanded: Set<String> = []
    /// Members left out of their group's answer.
    var skipped: Set<String> = []
    /// The group a reply to all is being written for, and the reply.
    var groupReply: (id: String, text: String)?
    /// The last answer given to a group: held for its Undo, then going out.
    private(set) var batch: InboxBatch?
    @ObservationIgnored private var batchTask: Task<Void, Never>?
    /// The messages answers are held or on their way for, as they stand now:
    /// out of the list, and back in it if the answer didn't go.
    private var held: [String: Decision?] = [:]
    /// How long an answer to a group can be undone.
    @ObservationIgnored var undoWindow: TimeInterval = 6

    private(set) var needsYou: [Decision] = []
    private(set) var inProgress: [Decision] = []
    private(set) var done: [Decision] = []
    private(set) var details: [String: DecisionDetail] = [:]
    private(set) var loading: Set<String> = []
    /// An answer on its way, per decision.
    private(set) var sending: Set<String> = []
    /// The last failure to answer, per decision, said in the reader.
    var errors: [String: String] = [:]

    /// Signatures put away ("Done", answered): never back for the same one.
    @ObservationIgnored private var dismissed: [String: String] = [:]
    /// Opened: read, whatever the session's own unread count says.
    @ObservationIgnored private var seen: [String: String] = [:]
    /// Answered here lately — Done lists them, newest first.
    @ObservationIgnored private var resolved: [(decision: Decision, at: Date)] = []
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var prefetching = false

    static let dismissedKey = "decisionInbox.dismissed"
    static let seenKey = "decisionInbox.seen"
    static let groupingKey = "decisionInbox.grouping"

    init(host: (any DecisionInboxHost)?, defaults: UserDefaults = .standard) {
        self.host = host
        self.defaults = defaults
        grouping = defaults.object(forKey: Self.groupingKey) as? Bool ?? true
        dismissed = defaults.dictionary(forKey: Self.dismissedKey) as? [String: String] ?? [:]
        seen = defaults.dictionary(forKey: Self.seenKey) as? [String: String] ?? [:]
    }

    // MARK: Lists

    var visibleList: [Decision] {
        let l: [Decision]
        switch tab {
        case .needsYou: l = needsYou
        case .inProgress: l = inProgress
        case .done: l = done
        }
        guard let toolFilter else { return l }
        return l.filter { $0.tool == toolFilter }
    }

    /// The list as it's drawn: what takes the same answer in one row.
    var rows: [InboxRow] {
        guard grouping, tab == .needsYou else { return visibleList.map { .one($0) } }
        return DecisionGroup.rows(visibleList, details: details)
    }

    /// What the keyboard steps through: the rows, and an open group's own.
    private func rowIDs(_ rows: [InboxRow]) -> [String] {
        rows.flatMap { row -> [String] in
            guard case .group(let g) = row, expanded.contains(g.id) else { return [row.id] }
            return [g.id] + g.members.map(\.id)
        }
    }

    /// The messages in the order the list shows them.
    private var ordered: [Decision] {
        rows.flatMap { row -> [Decision] in
            switch row { case .one(let d): return [d]; case .group(let g): return g.members }
        }
    }

    func group(_ id: String) -> DecisionGroup? {
        for case .group(let g) in rows where g.id == id { return g }
        return nil
    }

    func toggle(group id: String) {
        if expanded.remove(id) == nil { expanded.insert(id) }
        focusID = id
    }

    /// The agents in the current tab, with how many each has.
    var toolCounts: [(tool: Profile.Tool, count: Int)] {
        let l: [Decision]
        switch tab {
        case .needsYou: l = needsYou
        case .inProgress: l = inProgress
        case .done: l = done
        }
        var counts: [Profile.Tool: Int] = [:]
        for d in l { if let t = d.tool { counts[t, default: 0] += 1 } }
        return Profile.Tool.allCases.compactMap { t in counts[t].map { (t, $0) } }
    }

    var unreadCount: Int { needsYou.filter(\.unread).count }
    /// What waits on the user (the badge); finished turns aside.
    var askCount: Int { needsYou.filter(\.isAsk).count }
    /// Turns that finished in the last day, unread.
    var freshCount: Int { needsYou.count - askCount }

    func decision(_ id: String) -> Decision? {
        needsYou.first { $0.id == id } ?? inProgress.first { $0.id == id } ?? done.first { $0.id == id }
            ?? heldUnread[id] ?? (held[id] ?? nil)
    }

    /// Put away before they were read, so in no list — but still to read
    /// (what they ask decides whether they stay away).
    private var heldUnread: [String: Decision] = [:]
    /// Put away, read, and still waiting on the user: read again every
    /// little while like what's on show (`prefetch`). A second question or
    /// a dialog in the same turn changes no reply count: only a new reading
    /// tells it from the one put away, and nothing else read these.
    private var putAway: [String: Decision] = [:]
    /// How old a reading of what waits gets before it's read again.
    @ObservationIgnored var rereadInterval: TimeInterval = DecisionInboxModel.rereadAfter

    /// Conversations that couldn't be read, for which read key, and when to
    /// try again: after 4 s, then twice as long each time, up to a minute.
    @ObservationIgnored private var missed: [String: (key: String, tries: Int, until: Date)] = [:]
    @ObservationIgnored var retryAfter: TimeInterval = 4

    func start() {
        refresh()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    /// Rebuild the lists from the records.
    func refresh(now: Date = Date()) {
        guard let host else { return }
        var needs: [Decision] = []
        var working: [Decision] = []
        var finished: [Decision] = []
        // A Done card's session is the user's again.
        let tasksBySession = Dictionary(host.inboxTasks.filter { $0.stage != .done }
                                            .compactMap { t in t.sessionID.map { ($0, t) } },
                                        uniquingKeysWith: { a, _ in a })
        for s in host.inboxSessions where !s.isDeleted && !s.isArchived && !s.isSwitchboard {
            let bucket = host.inboxBucket(s)
            let ws = host.inboxWorkspaceName(s.profileID)
            // A board task's agent asks through the board: that's the
            // message (below), not its session's state.
            if let t = tasksBySession[s.id], t.pendingQuestion != nil { continue }
            switch bucket {
            case .needsYou:
                needs.append(sessionDecision(s, workspace: ws, now: now))
            case .working:
                working.append(Decision(
                    id: "s:" + s.id.uuidString, kind: .turnDone, priority: .low,
                    subject: s.title, preview: host.inboxLastReply(s.id) ?? NSLocalizedString("Working…", comment: "inbox"),
                    tool: s.tool, workspace: ws, at: s.activeAt ?? s.createdAt, unread: false,
                    sessionID: s.id, signature: "working"))
            case .idle, .asleep:
                let d = turnDecision(s, workspace: ws)
                let age = now.timeIntervalSince(d.at)
                let unread = s.isUnread && dismissed[d.id] != d.signature
                if unread, age < Self.freshWindow,
                   !Self.turnForSomeoneElse(s, task: tasksBySession[s.id], read: details[d.id], key: d.readKey) {
                    needs.append(d)
                } else if age < Self.doneWindow {
                    // Done; never read keeps its dot (an agent's turn that
                    // went stale, or that answered someone else).
                    var r = d
                    r.unread = unread && d.unread
                    finished.append(r)
                }
            case .ended:
                continue
            }
        }
        for t in host.inboxTasks {
            guard let q = t.pendingQuestion, !q.isEmpty else { continue }
            let sid = "t:" + t.id.uuidString
            let sig = "ask:" + (t.pendingAskID?.uuidString ?? q)
            needs.append(Decision(
                id: sid, kind: .taskAsk, priority: .high, subject: t.title,
                preview: Self.oneLine(q), tool: t.sessionID.flatMap { id in host.inboxSessions.first { $0.id == id } }?.tool,
                workspace: host.inboxWorkspaceName(t.profileID), at: t.updatedAt ?? now,
                unread: seen[sid] != sig, sessionID: t.sessionID, taskID: t.id, askID: t.pendingAskID,
                signature: sig))
        }
        for c in host.inboxConsents {
            let id = "c:" + c.id.uuidString
            needs.append(Decision(
                id: id, kind: .consent, priority: .urgent, subject: c.title, preview: Self.oneLine(c.message),
                tool: nil, workspace: c.profileID.map(host.inboxWorkspaceName) ?? "",
                at: c.askedAt, unread: seen[id] != "c", consentID: c.id, choices: c.choices,
                denyIndex: c.denyIndex, deadline: c.deadline, signature: "c"))
        }
        // Put away: gone until it changes. A question, an approval, a
        // sign-in can be put away too (the user will answer in the chat).
        // Put away before it was read: the first reading says what was put
        // away — unless what it reads was asked after (that's new).
        for d in needs {
            guard let mark = dismissed[d.id], mark.hasPrefix(Self.unreadMark + d.readKey + "@"),
                  let read = details[d.id], read.signature == d.readKey, !read.screenMissed else { continue }
            let at = Double(mark.split(separator: "@").last ?? "").map(Date.init(timeIntervalSince1970:))
            if let asked = read.askedAt, let at, asked > at {
                dismissed[d.id] = nil
            } else {
                dismissed[d.id] = d.signature
            }
            defaults.set(dismissed, forKey: Self.dismissedKey)
        }
        heldUnread = [:]
        putAway = [:]
        needs.removeAll { d in
            guard let mark = dismissed[d.id] else { return false }
            if mark.hasPrefix(Self.unreadMark + d.readKey + "@") {
                // Still unread (a relaunch, a reading that missed it):
                // out of the list nothing else reads it, so read it here.
                heldUnread[d.id] = d
                let read = details[d.id]
                let stale = read == nil || read?.signature != d.readKey
                    || (read?.screenMissed == true && Date().timeIntervalSince(read!.readAt) > rereadInterval)
                if stale, !loading.contains(d.id) {
                    let id = d.id
                    Task { await self.load(id, force: true) }
                }
                return true
            }
            // A screen that couldn't be read (a relaunch: nothing kept) can't
            // tell the dialog put away from none: held for this read key, and
            // read again with the rest put away.
            let blind = details[d.id].map { $0.screenMissed && $0.signature == d.readKey } == true
                && Self.signatureKey(mark) == d.readKey
            guard mark == d.signature || blind else { return false }
            if d.sessionID != nil, d.kind != .turnDone, d.kind != .taskAsk { putAway[d.id] = d }
            return true
        }
        if !held.isEmpty {
            // Gone from the records meanwhile: nothing left to answer.
            let now = Dictionary(needs.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            for id in held.keys { held[id] = .some(now[id]) }
            needs.removeAll { held[$0.id] != nil }
        }
        needs.sort(by: Self.ranked)
        working.sort { $0.at > $1.at }
        // Answered here: on top of Done until it reads as something else.
        let liveIDs = Set(needs.map(\.id))
        resolved.removeAll { liveIDs.contains($0.decision.id) || now.timeIntervalSince($0.at) > Self.doneWindow }
        let resolvedIDs = Set(resolved.map(\.decision.id))
        finished.removeAll { resolvedIDs.contains($0.id) }
        finished.sort { $0.at > $1.at }
        finished = resolved.map { var d = $0.decision; d.at = $0.at; d.unread = false; return d } + finished
        // Its session's @nickname, by whom the user knows it.
        let nicks = Dictionary(host.inboxSessions.compactMap { s in s.nickname.map { (s.id, $0) } },
                               uniquingKeysWith: { a, _ in a })
        func named(_ l: [Decision]) -> [Decision] {
            l.map { d in var d = d; d.nickname = d.sessionID.flatMap { nicks[$0] }; return d }
        }
        needs = named(needs); working = named(working); finished = named(finished)
        if needs != needsYou { needsYou = needs }
        if working != inProgress { inProgress = working }
        if finished != done { done = finished }
        // Dropped from under the reader: back to the list unless it's
        // still somewhere to read.
        if let o = openID, decision(o) == nil { openID = nil }
        let shown = rows
        let ids = rowIDs(shown)
        if focusID.map({ !ids.contains($0) }) ?? true {
            // Folded into a group since: the group's row.
            let f = focusID
            focusID = shown.first { if case .group(let g) = $0 { return g.members.contains { $0.id == f } }; return false }?.id
                ?? ids.first
        }
        let waiting = Set(needsYou.map(\.id))
        if !skipped.isSubset(of: waiting) { skipped.formIntersection(waiting) }
        prefetch()
    }

    /// How long a finished turn waits in Needs you ("Just finished") before
    /// it goes to Done by itself: finished overnight still waits in the
    /// morning.
    static let freshWindow: TimeInterval = 24 * 3600
    /// How long Done keeps a finished turn: a week. Older ones are only in
    /// the Sessions list.
    static let doneWindow: TimeInterval = 7 * 24 * 3600

    /// A finished turn that waits on someone other than the user: a board
    /// task's agent (the board is where its work comes back — it asks
    /// through the task), an agent started for a delegation (its delegator
    /// reads the answer), or a turn that answered a line the host typed
    /// (another agent's request, a notice). Done, not Needs you.
    static func turnForSomeoneElse(_ s: AgentSession, task: CodingTask?, read: DecisionDetail?, key: String) -> Bool {
        if task != nil || s.delegationID != nil { return true }
        guard let read, read.signature == key else { return false }
        return read.answeredHost
    }

    /// A line the host typed at the agent's prompt, not the user's words.
    static func isHostLine(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return [DelegationNotice.prefix, DelegationNotice.switchboardPrefix, DelegationNotice.policyPrefix]
            .contains { t.hasPrefix($0) }
    }
    static let rereadAfter: TimeInterval = 15
    static let unreadMark = "~"
    /// The read key in a session decision's signature, "kind:replies:error:count:fingerprint".
    static func signatureKey(_ sig: String) -> String? {
        let parts = sig.split(separator: ":", omittingEmptySubsequences: false)
        return parts.count == 5 ? parts[1...3].joined(separator: ":") : nil
    }

    /// Most pressing first; among equals, the newest.
    /// What blocks an agent (asked, failed, a dialog) before what just
    /// finished; then by priority, newest first.
    static func ranked(_ a: Decision, _ b: Decision) -> Bool {
        if a.isAsk != b.isAsk { return a.isAsk }
        if a.priority != b.priority { return a.priority > b.priority }
        return a.at > b.at
    }

    private func sessionDecision(_ s: AgentSession, workspace: String, now: Date) -> Decision {
        let base = "s:" + s.id.uuidString
        let kind: Decision.Kind
        let priority: Decision.Priority
        var preview: String
        var cause: Decision.Cause?
        if s.needsSignIn == true || s.providerError == "auth" {
            kind = .signIn; priority = .high
            preview = NSLocalizedString("Its sign-in expired. Sign in again to let it carry on.", comment: "inbox preview")
        } else if let e = s.lastError, !e.isEmpty {
            kind = .failure; priority = .high
            preview = Self.oneLine(e)
        } else if let pe = s.providerError {
            kind = .failure; priority = .high
            switch pe {
            case "quota": cause = .limit; preview = NSLocalizedString("It reached its usage limit.", comment: "inbox preview")
            case "blocked": preview = NSLocalizedString("Bromure blocked one of its requests.", comment: "inbox preview")
            default: cause = .unreachable; preview = NSLocalizedString("Its model provider can't be reached.", comment: "inbox preview")
            }
        } else {
            // A question or a dialog: which one is in the detail, once read.
            let d = details[base]
            if let d, !d.questions.isEmpty {
                kind = .question
                preview = d.questions.first.map { Self.oneLine($0.question) } ?? ""
            } else if let p = d?.prompt {
                kind = .approval
                // What it would do says more than "Do you want to proceed?".
                preview = Self.oneLine(p.detail.isEmpty ? p.headline : p.detail)
            } else {
                kind = .question
                preview = details[base]?.message.map(Self.oneLine)
                    ?? host?.inboxLastReply(s.id).map(Self.oneLine)
                    ?? NSLocalizedString("Waiting for your answer.", comment: "inbox preview")
            }
            priority = .high
        }
        // The read key: the session's own state. The signature adds what
        // the detail says it asks, so the next ask — even in the same turn —
        // is a new message.
        let key = "\(s.replies ?? 0):\(s.providerError ?? ""):\(s.lastError?.count ?? 0)"
        let read = details[base].flatMap { $0.signature == key ? $0 : nil }
        let sig = "\(kind.rawValue):\(key):\(read?.fingerprint ?? "")"
        return Decision(id: base, kind: kind, priority: priority, subject: s.title, preview: preview,
                        tool: s.tool, workspace: workspace, at: s.activeAt ?? s.createdAt,
                        unread: seen[base] != sig && (s.isUnread || seen[base] == nil),
                        sessionID: s.id, signature: sig, readKey: key, cause: cause)
    }

    private func turnDecision(_ s: AgentSession, workspace: String) -> Decision {
        let id = "s:" + s.id.uuidString
        let sig = "turn:\(s.replies ?? 0)"
        return Decision(id: id, kind: .turnDone, priority: .normal, subject: s.title,
                        preview: details[id]?.message.map(Self.oneLine)
                            ?? host?.inboxLastReply(s.id).map(Self.oneLine)
                            ?? NSLocalizedString("Finished. What's next?", comment: "inbox preview"),
                        tool: s.tool, workspace: workspace, at: s.activeAt ?? s.createdAt,
                        unread: seen[id] != sig, sessionID: s.id, signature: sig, readKey: sig)
    }

    nonisolated static func oneLine(_ s: String) -> String {
        // A fence's insides (code, a diagram's source) aren't words, unless
        // there's nothing else.
        var fenced = false, outside: [Substring] = [], inside: [Substring] = []
        for line in s.split(whereSeparator: \.isNewline) {
            let l = line.drop { $0 == " " || $0 == "\t" }
            if l.hasPrefix("```") || l.hasPrefix("~~~") { fenced.toggle(); continue }
            if fenced { inside.append(line) } else { outside.append(line) }
        }
        let flat = (outside.isEmpty ? inside : outside)
            .map { line -> String in
                var l = line.trimmingCharacters(in: .whitespaces)
                // A table's row: its cells; the rule under its header: nothing.
                if l.hasPrefix("|") {
                    let cells = l.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                    return cells.allSatisfy { $0.allSatisfy { "-: ".contains($0) } } ? "" : cells.joined(separator: " · ")
                }
                // Markdown's line marks read as noise on one line.
                for mark in ["- ", "* ", "• ", "> ", "### ", "## ", "# "] where l.hasPrefix(mark) {
                    l = String(l.dropFirst(mark.count)); break
                }
                return l
            }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let plain = flat.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
        return plain.count > 220 ? String(plain.prefix(219)) + "…" : plain
    }

    // MARK: Reading

    func open(_ id: String) {
        openID = id
        focusID = id
        if let d = decision(id) { markSeen(d) }
        Task { await load(id, force: true) }
    }

    func close() { openID = nil }

    /// The message after (or before) the open one in the list on show.
    func step(_ delta: Int) {
        let l = openID != nil ? ordered.map(\.id) : rowIDs(rows)
        guard !l.isEmpty else { return }
        let current = openID ?? focusID
        let i = current.flatMap { l.firstIndex(of: $0) } ?? (delta > 0 ? -1 : l.count)
        let j = min(max(i + delta, 0), l.count - 1)
        if openID != nil { open(l[j]) } else { focusID = l[j] }
    }

    private func markSeen(_ d: Decision) {
        guard seen[d.id] != d.signature else { return }
        seen[d.id] = d.signature
        defaults.set(seen, forKey: Self.seenKey)
        // Opened is read here; a turn stays in Needs you until it's
        // answered or put away (the session's own unread mark goes then).
        refresh()
    }

    /// Read a decision's detail (the transcript, the screen) — on open, and
    /// ahead of time for the top of the list so its preview is the question.
    func load(_ id: String, force: Bool = false) async {
        guard let host, let d = decision(id) ?? putAway[id], let sid = d.sessionID,
              let s = host.inboxSessions.first(where: { $0.id == sid }) else { return }
        if !force, details[id]?.signature == d.readKey { return }
        guard loading.insert(id).inserted else { return }
        defer { loading.remove(id) }
        let items = await host.inboxTranscript(s)
        let was = details[id].flatMap { $0.signature == d.readKey ? $0 : nil }
        var detail = Self.detail(from: items, signature: d.readKey)
        if items.isEmpty {
            // Not read: a conversation that asks or answered something has
            // words in it. A connection still coming up is the usual reason,
            // and "it says nothing" would stand for good for a finished turn.
            let tries = missed[id].flatMap { $0.key == d.readKey ? $0.tries : nil } ?? 0
            missed[id] = (d.readKey, tries + 1, Date().addingTimeInterval(retryAfter * pow(2, Double(min(tries, 4)))))
            guard d.kind != .turnDone else { return }
            // What the last reading said of it stands; its screen is asked anew.
            if var was {
                was.readAt = Date()
                guard was.questions.isEmpty else { details[id] = was; return }
                was.prompt = nil
                was.failure = nil
                was.screenMissed = false
                detail = was
            }
        } else {
            missed[id] = nil
        }
        if d.kind != .turnDone, d.kind != .taskAsk, detail.questions.isEmpty {
            if let screen = await host.inboxScreen(s) {
                switch TerminalScan.classify(screen, agent: s.tool.rawValue) {
                case .prompt(let p)? where p.kind != .notice: detail.prompt = p
                case .failure(let f)?
                    where f.stands(in: items, busy: TerminalScan.showsBusy(screen), settled: true):
                    detail.failure = f
                default: break
                }
            } else if let was, was.questions.isEmpty {
                // A capture that failed (a timeout) says nothing changed:
                // keep what the last reading of this key saw. Otherwise its
                // signature drops the dialog and a dismissal of it no longer
                // matches.
                detail.prompt = was.prompt
                detail.failure = was.failure
                detail.screenMissed = was.screenMissed
            } else {
                detail.screenMissed = true
            }
        }
        details[id] = detail
        refresh()
        // Read while open: what it says now is what the user has seen.
        if openID == id, let now = decision(id) { markSeen(now) }
    }

    /// The last turns, the message that asks, and a question round still
    /// open at the end.
    static func detail(from items: [TranscriptItem], signature: String, earlierTurns: Int = 6) -> DecisionDetail {
        var d = DecisionDetail(signature: signature)
        // The open round: trailing unresolved questions.
        var tail = items[...]
        var round: [TranscriptQuestion] = []
        while let last = tail.last {
            if case .question(let q) = last.kind, !q.isResolved {
                round.insert(q, at: 0); d.askedAt = last.timestamp ?? d.askedAt
                tail = tail.dropLast(); continue
            }
            if case .thinking = last.kind { tail = tail.dropLast(); continue }
            if case .todo = last.kind { tail = tail.dropLast(); continue }
            break
        }
        d.questions = round
        // The agent's message: its last words in this turn (after the last
        // user turn).
        let lastUser = tail.lastIndex { if case .userText = $0.kind { return true }; return false }
        let turn = tail[(lastUser.map { tail.index(after: $0) } ?? tail.startIndex)...]
        // Only when the agent answered that line: a notice typed after the
        // user's own finished turn, not answered yet, leaves it theirs.
        if let i = lastUser, case .userText(let t) = tail[i].kind,
           turn.contains(where: { if case .assistantText = $0.kind { return true }; return false }) {
            d.answeredHost = isHostLine(t)
        }
        if let m = turn.last(where: { if case .assistantText = $0.kind { return true }; return false }),
           case .assistantText(let text) = m.kind {
            d.message = text
            d.messageAt = m.timestamp
        }
        d.charts = Array(turn.compactMap { item -> DisplayRequest? in
            guard case .toolUse(let name, _, let detail) = item.kind,
                  let shown = DisplayRequest.parse(name: name, detail: detail), case .chart = shown else { return nil }
            return shown
        }.suffix(4))
        // Before it: the conversation, user and agent turns only.
        let before = lastUser.map { tail[...$0] } ?? tail[tail.startIndex..<tail.startIndex]
        let convo = before.filter {
            switch $0.kind {
            // Notices the host typed aren't the user's turns.
            case .userText(let t): return !t.hasPrefix(DelegationNotice.switchboardPrefix)
                && !t.hasPrefix(DelegationNotice.prefix)
            case .assistantText: return true
            default: return false
            }
        }
        // Each user turn and the agent's last words after it.
        var turns: [TranscriptItem] = []
        var pendingAgent: TranscriptItem?
        for it in convo {
            if case .userText = it.kind {
                if let a = pendingAgent { turns.append(a); pendingAgent = nil }
                turns.append(it)
            } else {
                pendingAgent = it
            }
        }
        if let a = pendingAgent { turns.append(a) }
        d.earlier = Array(turns.suffix(earlierTurns * 2))
        return d
    }

    private func prefetch() {
        guard !prefetching else { return }
        // A question or a dialog can change without a reply (another round
        // in the same turn): what waits is read again every little while.
        // Put away is read again too: the next ask in its turn is new.
        let now = Date()
        let away = putAway.values.sorted { $0.at > $1.at }
        // Read once further down than what's read again: what groups them is
        // in what they say.
        let unread = needsYou.dropFirst(8).prefix(60).filter { details[$0.id]?.signature != $0.readKey }
        let todo = (Array(needsYou.prefix(8)) + away + unread).filter { d in
            guard d.sessionID != nil, d.kind != .taskAsk, !loading.contains(d.id) else { return false }
            if let m = missed[d.id], m.key == d.readKey, now < m.until { return false }
            guard let read = details[d.id], read.signature == d.readKey else { return true }
            return d.kind != .turnDone && now.timeIntervalSince(read.readAt) > rereadInterval
        }
        // The one read longest ago (unread first): always the first in line
        // came round again before the last had its turn, and an older put-
        // away session's next question stayed hidden (Finding: "Fixed
        // polling order can indefinitely hide follow-up questions in older
        // dismissed sessions").
        func lastRead(_ d: Decision) -> Date {
            guard let read = details[d.id], read.signature == d.readKey else { return .distantPast }
            return read.readAt
        }
        guard let first = todo.min(by: { lastRead($0) < lastRead($1) }) else { return }
        prefetching = true
        Task {
            await load(first.id, force: true)
            prefetching = false
            // The next one not read yet, at once: rows folding one a second
            // would never sit still.
            if details[first.id]?.signature == first.readKey, unread.contains(where: { $0.id != first.id }) { prefetch() }
        }
    }

    // MARK: Answering

    /// Put it away: out of Needs you until something new comes in.
    func dismiss(_ id: String) {
        guard let d = decision(id), d.kind != .consent else { return }
        // Not read yet: what it asks isn't known, so the dismissal holds for
        // this read key and takes the first reading's signature.
        let unread = d.sessionID != nil && d.kind != .turnDone && details[id]?.signature != d.readKey
        dismissed[id] = unread ? Self.unreadMark + d.readKey + "@\(Date().timeIntervalSince1970)" : d.signature
        defaults.set(dismissed, forKey: Self.dismissedKey)
        if let sid = d.sessionID { host?.inboxMarkRead(sid) }
        resolve(d)
        // Read it now: out of the list, nothing else would, and the mark
        // must become what it asked (or the turn's next ask stays hidden).
        if unread { Task { await load(id, force: true) } }
    }

    private func resolve(_ d: Decision) {
        resolved.removeAll { $0.decision.id == d.id }
        resolved.insert((d, Date()), at: 0)
        let next = nextAfter(d.id)
        if openID == d.id { openID = next }
        refresh()
    }

    /// What opens after `id` is handled: the next one down, else the one above.
    private func nextAfter(_ id: String) -> String? {
        let l = ordered
        guard let i = l.firstIndex(where: { $0.id == id }) else { return nil }
        if i + 1 < l.count { return l[i + 1].id }
        return i > 0 ? l[i - 1].id : nil
    }

    /// Whether decision `id`'s questions can be answered in words.
    func takesWords(_ id: String) -> Bool {
        guard let sid = decision(id)?.sessionID, let s = host?.inboxSessions.first(where: { $0.id == sid }) else { return false }
        return TranscriptQuestion.takesWords(agent: s.tool.rawValue)
    }

    /// Reply in words (a finished turn, an error's "try again", a task's question).
    func reply(_ id: String, _ text: String) async -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, let host, let d = decision(id) else { return false }
        return await act(d) {
            if let task = d.taskID {
                guard await host.inboxAnswerTask(task, askID: d.askID, text: t) else {
                    throw InboxError.refused(NSLocalizedString("The task's agent didn't take the answer — it may have asked again.", comment: "inbox error"))
                }
                return
            }
            guard let sid = d.sessionID, let s = host.inboxSessions.first(where: { $0.id == sid }) else {
                throw InboxError.refused(NSLocalizedString("That session is gone.", comment: "inbox error"))
            }
            try await host.inboxSend(s, t)
            host.inboxMarkRead(sid)
        }
    }

    /// Answer a question round: `picks[i]` the options chosen for question i.
    /// `texts[i]`: question i answered in words instead (`takesWords`).
    /// `round`: the questions the picks were made on. A reading since that
    /// brought another round (as many questions) refuses them: an option's
    /// number means another answer there.
    func answer(_ id: String, picks: [[Int]], texts: [String?] = [], round: [TranscriptQuestion]? = nil) async -> Bool {
        guard let host, let d = decision(id), let sid = d.sessionID,
              let s = host.inboxSessions.first(where: { $0.id == sid }),
              let qs = details[id]?.questions, !qs.isEmpty else { return false }
        if let round, !Self.sameRound(round, qs) {
            errors[id] = NSLocalizedString("The agent asked something else since — here is what it asks now.", comment: "inbox error")
            return false
        }
        let words = TranscriptQuestion.takesWords(agent: s.tool.rawValue) ? texts : []
        // Too long to type: said, nothing sent, the words kept to shorten.
        if let why = words.lazy.compactMap({ $0.flatMap(SwitchboardKeys.overLimit) }).first {
            errors[id] = why
            return false
        }
        let keys = TranscriptQuestion.answerKeys(qs, picks: picks, texts: words)
        guard !keys.isEmpty else { return false }
        return await act(d) {
            // The keys are the round the user read: only while that round
            // is still the one waiting, and its picker is what's on screen
            // (a dialog that replaced it shows the same footer).
            let changed = InboxError.refused(NSLocalizedString("The agent asked something else since — here is what it asks now.", comment: "inbox error"))
            let still = Self.detail(from: await host.inboxTranscript(s), signature: d.readKey).questions
            guard Self.sameRound(still, qs) else {
                Task { await self.load(id, force: true) }
                throw changed
            }
            guard let screen = await host.inboxScreen(s), Self.pickerShows(qs[0], on: screen, agent: s.tool.rawValue) else {
                Task { await self.load(id, force: true) }
                throw changed
            }
            try await AnswerHolds.holding(sid) { try await host.inboxAnswerQuestions(s, keys) }
            host.inboxMarkRead(sid)
        }
    }

    static func sameRound(_ a: [TranscriptQuestion], _ b: [TranscriptQuestion]) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy { x, y in
            x.question == y.question && x.multiSelect == y.multiSelect && x.options.map(\.label) == y.options.map(\.label)
        }
    }

    /// The question's own options are on screen (each label's start: long
    /// ones wrap), and no dialog with other options sits in front of them.
    static func pickerShows(_ q: TranscriptQuestion, on screen: String, agent: String? = nil) -> Bool {
        func norm(_ t: String) -> String {
            t.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        // The numbered rows on screen ("❯ 2. 24 hours", "│ [ ] 3. …"), as text.
        let rows: [String] = screen.split(whereSeparator: \.isNewline).compactMap { line in
            var l = Substring(line).drop { " │|❯›>*☐☒✔[]".contains($0) }
            let digits = l.prefix { $0.isNumber }
            guard !digits.isEmpty else { return nil }
            l = l.dropFirst(digits.count)
            guard l.first == "." else { return nil }
            l = l.dropFirst().drop { " []✔☐☒".contains($0) }
            return norm(String(l))
        }
        let labels = q.options.map { norm(String($0.label.prefix(24))) }
        // A row is the label itself ("No" is not "No, and tell Claude…");
        // a long label may be cut by the pane, so its start will do.
        let whole = q.options.map { norm($0.label) }
        guard !labels.isEmpty, zip(labels, whole).allSatisfy({ lab, full in
            !lab.isEmpty && rows.contains { full.count > 24 ? $0.hasPrefix(lab) : $0 == full }
        }) else { return false }
        // Claude's question picker reads as no dialog (its footer says so).
        // Any dialog on screen is something else — a permission box's
        // "Yes" / "No, and tell Claude…" rows would pass for a Yes/No
        // question's — save a multi-select round drawn as a checklist whose
        // rows are exactly the question's.
        switch TerminalScan.classify(screen, agent: agent) {
        case .prompt(let p)? where p.kind == .notice: break
        case .prompt(let p)? where p.kind == .checklist:
            let mine = Set(q.options.map { norm($0.label) })
            guard q.multiSelect, Set(p.options.map { norm($0.label) }).isSubset(of: mine) else { return false }
        case .prompt?: return false
        default: break
        }
        return true
    }

    /// Pick option `index` (its on-screen number) of the dialog on screen —
    /// read again first: keys for a dialog that changed would answer another.
    func pick(_ id: String, option index: Int) async -> Bool {
        guard let host, let d = decision(id), let sid = d.sessionID,
              let s = host.inboxSessions.first(where: { $0.id == sid }),
              let shown = details[id]?.prompt else { return false }
        return await act(d) {
            guard let screen = await host.inboxScreen(s),
                  case .prompt(let now)? = TerminalScan.classify(screen, agent: s.tool.rawValue),
                  Self.sameDialog(now, shown) else {
                Task { await self.load(id, force: true) }
                throw InboxError.refused(NSLocalizedString("The agent's screen changed — here is what it shows now.", comment: "inbox error"))
            }
            let keys = now.kind == .trust ? now.trustKeys : now.keys(picking: index)
            try await AnswerHolds.holding(sid) { try await host.inboxPressKeys(s, keys) }
            host.inboxMarkRead(sid)
        }
    }

    /// The same dialog: what it does (the command, the folder) as well as
    /// how it asks — Claude's every permission box is "Do you want to
    /// proceed?" with Yes/No. A trust box without its folder can't be told
    /// from the next one, so it never matches.
    static func sameDialog(_ a: TerminalPrompt, _ b: TerminalPrompt) -> Bool {
        if a.kind == .trust, a.detail.isEmpty { return false }
        return a.kind == b.kind && a.title == b.title && a.detail == b.detail
            && a.options.map(\.label) == b.options.map(\.label)
            && a.options.map(\.detail) == b.options.map(\.detail)
    }

    /// Dismiss the dialog on screen (Esc) — the one the user read, still.
    func decline(_ id: String) async -> Bool {
        guard let host, let d = decision(id), let sid = d.sessionID,
              let s = host.inboxSessions.first(where: { $0.id == sid }) else { return false }
        guard let shown = details[id]?.prompt else { return false }
        return await act(d) {
            guard let screen = await host.inboxScreen(s),
                  case .prompt(let now)? = TerminalScan.classify(screen, agent: s.tool.rawValue),
                  Self.sameDialog(now, shown) else {
                Task { await self.load(id, force: true) }
                throw InboxError.refused(NSLocalizedString("The agent's screen changed — here is what it shows now.", comment: "inbox error"))
            }
            try await host.inboxPressKeys(s, ["Escape"])
        }
    }

    func choose(_ id: String, choice: Int) -> Bool {
        guard let host, let d = decision(id), let cid = d.consentID else { return false }
        guard host.inboxAnswerConsent(cid, choice: choice) else {
            errors[id] = NSLocalizedString("That question was already answered, or its time ran out.", comment: "inbox error")
            refresh()
            return false
        }
        errors[id] = nil
        resolve(d)
        return true
    }

    private func act(_ d: Decision, _ body: () async throws -> Void) async -> Bool {
        guard sending.insert(d.id).inserted else { return false }
        defer { sending.remove(d.id) }
        do {
            try await body()
            errors[d.id] = nil
            dismissed[d.id] = d.signature
            defaults.set(dismissed, forKey: Self.dismissedKey)
            resolve(d)
            return true
        } catch {
            errors[d.id] = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            return false
        }
    }

    // MARK: Answering a group

    /// The messages of `g` its answer goes to.
    func chosen(_ g: DecisionGroup) -> [Decision] { g.members.filter { !skipped.contains($0.id) } }

    /// Give `action` to every chosen message of `g`, once Undo has had its
    /// time. An answer still held from before goes out now.
    func answer(group g: DecisionGroup, _ action: DecisionGroup.Action) {
        let members = chosen(g).filter { !sending.contains($0.id) }
        guard !members.isEmpty else { return }
        if let b = batch, !b.sending { batchTask?.cancel(); commit(b) }
        let b = InboxBatch(members: members, action: action, left: members.count)
        batch = b
        for d in members { held[d.id] = .some(d) }
        groupReply = nil
        refresh()
        batchTask = Task { [weak self, undoWindow] in
            try? await Task.sleep(nanoseconds: UInt64(undoWindow * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.commit(b)
        }
    }

    /// Take back the answer that's still held.
    func undoBatch() {
        guard let b = batch, !b.sending else { return }
        batchTask?.cancel()
        for d in b.members { held.removeValue(forKey: d.id) }
        batch = nil
        refresh()
    }

    func clearBatch() { if batch.map({ $0.left == 0 }) == true { batch = nil } }

    private func commit(_ b: InboxBatch) {
        guard b.members.contains(where: { held[$0.id] != nil }) else { return }
        if batch?.id == b.id { batch?.sending = true }
        refresh()
        for d in b.members {
            Task { [weak self] in await self?.give(b, to: d) }
        }
    }

    private func give(_ b: InboxBatch, to d: Decision) async {
        var ok = true
        // Gone meanwhile (it went on by itself): nothing to answer.
        if let now = held[d.id] ?? nil {
            if now.signature != d.signature {
                errors[d.id] = NSLocalizedString("The agent asked something else since — here is what it asks now.", comment: "inbox error")
                ok = false
            } else {
                switch b.action {
                case .done:
                    dismiss(d.id)
                case .reply(let text):
                    ok = await reply(d.id, text)
                case .answer(let i, _):
                    ok = await answer(d.id, picks: [[i]], round: details[d.id]?.questions)
                case .pick(let label):
                    // Its own number for the same words.
                    if let p = details[d.id]?.prompt, let o = p.options.first(where: { $0.label == label }) {
                        ok = await pick(d.id, option: o.index)
                    } else { ok = false }
                }
            }
        }
        held.removeValue(forKey: d.id)
        refresh()
        guard batch?.id == b.id else { return }
        batch?.left -= 1
        if !ok { batch?.failed += 1 }
        guard batch?.left == 0 else { return }
        // Said, then out of the way (a failure stays longer).
        let hold: UInt64 = (batch?.failed ?? 0) > 0 ? 8 : 1
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: hold * 1_000_000_000)
            if self?.batch?.id == b.id { self?.clearBatch() }
        }
    }
}
