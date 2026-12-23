import Foundation
import Observation

// MARK: - Decisions inbox: what takes the same answer, answered at once
//
// Many agents make many messages but few decisions: five approvals of the
// same kind, six turns that end on "shall I go on?". Messages one answer
// settles fold into one row of the list; opened, the row shows every
// message in it, and its bar answers them all. Nothing goes out for a few
// seconds (Undo), and each answer is then given the way the reader gives
// it: only while that agent still asks what was on show.
//
// Told apart by what the app knows (the kind, the dialog's title, the
// question and its options, whether a turn ends on a question), never by
// the words of a message. A question Bromure itself asks (`.consent`) and a
// board task's are always answered one by one.

/// Messages one answer settles.
struct DecisionGroup: Identifiable, Equatable {
    enum Kind: String {
        case approval, question, signIn, limit, unreachable, goAhead, finished

        var title: String {
            switch self {
            case .approval:    return NSLocalizedString("Approvals", comment: "inbox group")
            case .question:    return NSLocalizedString("Same question", comment: "inbox group: several agents ask the same thing")
            case .signIn:      return NSLocalizedString("Signed out", comment: "inbox group: agents whose sign-in expired")
            case .limit:       return NSLocalizedString("Usage limit reached", comment: "inbox group")
            case .unreachable: return NSLocalizedString("Provider unreachable", comment: "inbox group")
            case .goAhead:     return NSLocalizedString("Waiting for your go-ahead", comment: "inbox group: turns that ended on a question")
            case .finished:    return NSLocalizedString("Finished", comment: "inbox group")
            }
        }
    }

    /// What the bar's buttons do to every message of the group.
    enum Action: Equatable {
        /// The dialog's highlighted option, by its words.
        case pick(String)
        /// Option `index` of the question, by its words.
        case answer(index: Int, label: String)
        case reply(String)
        case done
    }

    /// Stable while its kind of message waits: "g:<kind>:<what they share>".
    let id: String
    let kind: Kind
    var members: [Decision]
    /// What the bar offers first, in order (empty: only Reply and Done).
    var actions: [Action]

    var unread: Bool { members.contains(where: \.unread) }
    var at: Date { members.map(\.at).max() ?? .distantPast }
    var priority: Decision.Priority { members.map(\.priority).max() ?? .normal }
    /// One written answer makes sense for all.
    var takesReply: Bool { [.goAhead, .finished, .limit, .unreachable].contains(kind) }

    /// Fewer than this are listed one by one. Finished turns are worth
    /// reading: they fold later.
    static func least(_ k: Kind) -> Int { k == .finished ? 3 : 2 }

    /// What `d` shares with the messages the same answer would settle;
    /// nil: it's answered on its own.
    static func key(_ d: Decision, _ detail: DecisionDetail?) -> (kind: Kind, key: String)? {
        let tool = d.tool?.rawValue ?? ""
        let read = detail.flatMap { $0.signature == d.readKey && !$0.screenMissed ? $0 : nil }
        switch d.kind {
        case .consent, .taskAsk:
            return nil
        case .signIn:
            return (.signIn, tool)
        case .failure:
            switch d.cause {
            case .limit?: return (.limit, tool)
            case .unreachable?: return (.unreachable, tool)
            case nil: return nil
            }
        case .question, .approval:
            guard let read else { return nil }
            if read.questions.count == 1, let q = read.questions.first, !q.multiSelect, (2...4).contains(q.options.count) {
                return (.question, ([q.question] + q.options.map(\.label)).joined(separator: "\u{1F}"))
            }
            guard read.questions.isEmpty, let p = read.prompt, p.kind == .picker, !p.detail.isEmpty,
                  let label = highlighted(p) else { return nil }
            return (.approval, [tool, p.title, label].joined(separator: "\u{1F}"))
        case .turnDone:
            guard let message = read?.message else { return nil }
            return (endsAsking(message) ? .goAhead : .finished, "")
        }
    }

    /// The words of the option Return picks.
    static func highlighted(_ p: TerminalPrompt) -> String? {
        p.cardHighlight.flatMap { h in p.options.first { $0.index == h }?.label }
    }

    /// The message's last line of prose ends on a question mark, of any
    /// script (Greek's ";" aside: it's also a semicolon).
    static func endsAsking(_ message: String) -> Bool { closingQuestion(message) != nil }

    /// The question a message ends on, one line.
    static func closingQuestion(_ message: String) -> String? {
        let marks: Set<Character> = ["?", "？", "؟"]
        guard let line = message.split(whereSeparator: \.isNewline)
            .last(where: { !$0.allSatisfy { $0.isWhitespace } }) else { return nil }
        let text = line.trimmingCharacters(in: CharacterSet(charactersIn: " \t*_`\"”»)"))
        guard let last = text.last, marks.contains(last) else { return nil }
        // Its last sentence only.
        let stops: Set<Character> = [".", "!", "。", "！"]
        let body = text.dropLast()
        var start = body.startIndex
        for i in body.indices {
            guard stops.contains(body[i]) || marks.contains(body[i]) else { continue }
            let next = body.index(after: i)
            // "v5.8" and "app.ts" hold no sentence's end.
            if next < body.endIndex, body[next].isWhitespace || !body[i].isASCII { start = next }
        }
        return DecisionInboxModel.oneLine(String(text[start...]))
    }

    /// The list's rows: groups where their first message stood, the rest as
    /// they were.
    static func rows(_ list: [Decision], details: [String: DecisionDetail]) -> [InboxRow] {
        var byID: [String: (kind: Kind, members: [Decision])] = [:]
        var ids: [String?] = []
        for d in list {
            let k = key(d, details[d.id]).map { ("g:\($0.kind.rawValue):\($0.key)", $0.kind) }
            ids.append(k?.0)
            if let k { byID[k.0, default: (k.1, [])].members.append(d) }
        }
        var out: [InboxRow] = []
        var placed: Set<String> = []
        for (d, id) in zip(list, ids) {
            guard let id, let g = byID[id], g.members.count >= least(g.kind) else { out.append(.one(d)); continue }
            guard placed.insert(id).inserted else { continue }
            out.append(.group(DecisionGroup(id: id, kind: g.kind, members: g.members,
                                            actions: actions(g.kind, details[g.members[0].id]))))
        }
        return out
    }

    private static func actions(_ kind: Kind, _ first: DecisionDetail?) -> [Action] {
        switch kind {
        case .approval:
            return first?.prompt.flatMap(highlighted).map { [.pick($0)] } ?? []
        case .question:
            return (first?.questions.first?.options ?? []).enumerated().map { .answer(index: $0.offset, label: $0.element.label) }
        case .limit, .unreachable:
            return [.reply(NSLocalizedString("Please try again.", comment: "inbox quick reply sent to the agent"))]
        case .goAhead:
            return [.reply(NSLocalizedString("Yes, go ahead.", comment: "inbox: sent to every agent of the group"))]
        case .finished:
            return [.done]
        case .signIn:
            return []
        }
    }
}

/// A row of the inbox's list.
enum InboxRow: Identifiable, Equatable {
    case one(Decision)
    case group(DecisionGroup)

    var id: String {
        switch self { case .one(let d): return d.id; case .group(let g): return g.id }
    }
    var isAsk: Bool {
        switch self { case .one(let d): return d.isAsk; case .group(let g): return g.members.contains(where: \.isAsk) }
    }
}

/// One answer on its way to several messages, held for its Undo first.
struct InboxBatch: Identifiable, Equatable {
    let id = UUID()
    /// As they stood when the user answered: each is answered only while it
    /// still says that.
    let members: [Decision]
    let action: DecisionGroup.Action
    /// Undo is over: the answers are going out.
    var sending = false
    /// Not answered yet.
    var left: Int
    var failed = 0

    var said: String {
        let n = members.count
        if failed > 0, left == 0 {
            return String(format: NSLocalizedString("%d not answered. They are back in the list.", comment: "inbox: answers of a group that failed"), failed)
        }
        switch action {
        case .done: return String(format: NSLocalizedString("%d marked as done", comment: "inbox: a group put away"), n)
        case .reply: return String(format: NSLocalizedString("Reply to %d agents", comment: "inbox: one reply sent to a group"), n)
        case .pick(let label), .answer(_, let label):
            return String(format: NSLocalizedString("“%1$@” to %2$d agents", comment: "inbox: an option picked for a group; the option, then how many"), label, n)
        }
    }
}
