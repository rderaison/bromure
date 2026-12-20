import Foundation
import Observation
#if canImport(SwiftUI)
import SwiftUI
#endif

// MARK: - Delegation: one agent hands a scoped piece of work to another
//
// A delegation is a parent session asking for a piece of work and a child
// session doing it. The two never talk to each other directly: every word
// crosses the host, as one of a handful of typed messages — the brief, a
// question and its answer, a progress report, the delivery, steering, a
// cancellation. The host is the arbiter. It scans each message for prompt
// injection and withholds the ones that trip it, audits every one to the
// Security Timeline, shows a session only the delegations it is part of,
// and decides how a message reaches its recipient: by resuming a blocked
// `wait`, by typing a one-line notice at an idle prompt, or by holding it
// until the prompt is free.
//
// Two kinds share the record. A DELEGATION starts a fresh child session
// for the work (a worktree off the parent's folder, or a folder in another
// workspace). A REQUEST is the same conversation with a session that
// already exists — a peer the user gave a nickname to, in this workspace
// or another the reach policy allows ("ask @seclio to run the binary"):
// the brief reaches it as a notice, its `deliver` is the reply, and
// nothing is started or ended on its side. Files can ride along either
// way: the host copies them between machines into the recipient's inbox.
//
// The records here are platform-neutral (the fat client mirrors them); the
// engine that moves messages and the MCP the agents call live in
// DelegationEngine.swift / DelegationMCPServer.swift.

struct DelegationMessage: Identifiable, Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        /// The parent's opening brief. A delegate gets it as its opening
        /// message; a request's peer gets it as a notice.
        case brief
        /// Child → parent: something blocks it. Expects an `answer`.
        case ask
        /// Parent (or the user, on its behalf) → child: the answer to an ask.
        case answer
        /// Child → parent: progress worth knowing. Never interrupts.
        case report
        /// Child → parent: the work is done — what changed, how to check it.
        /// For a request: the reply.
        case deliver
        /// Parent → child: a follow-up or a course correction.
        case steer
        /// Parent → child: stop.
        case cancel
        /// Host → either: something the host noticed (the child ended).
        case note
    }
    enum Party: String, Codable, Sendable { case parent, child, user, host }

    var id: UUID
    var kind: Kind
    var from: Party
    var to: Party
    var text: String
    var at: Date
    /// When the recipient took it (an inbox read, a wait).
    var readAt: Date?
    /// When a one-line notice of it was typed at the recipient's prompt
    /// (or handed to a resume of its agent) — the host's way of getting an
    /// unread message heard. nil while it's still waiting for a free
    /// prompt; survives a restart, unlike a queue.
    var noticedAt: Date?
    /// How many notices of it have been typed — a message still unread
    /// after a notice is noticed again, a bounded number of times.
    var noticeCount: Int?
    /// The ask this answers.
    var answers: UUID?
    /// The prompt-injection scan flagged this text: the snippet that tripped
    /// it. A blocked message is on the record but never reaches the other
    /// side.
    var blocked: String?
    /// Files that came with it, as paths on the RECIPIENT's machine (the
    /// host copied them into its inbox).
    var files: [String]?

    init(kind: Kind, from: Party, to: Party, text: String, answers: UUID? = nil,
         blocked: String? = nil, files: [String]? = nil, at: Date = Date()) {
        self.id = UUID()
        self.kind = kind
        self.from = from
        self.to = to
        self.text = text
        self.answers = answers
        self.blocked = blocked
        self.files = files
        self.at = at
    }

    var isDelivered: Bool { blocked == nil }
}

struct Delegation: Identifiable, Codable, Equatable, Sendable {
    enum Status: String, Codable, Sendable, CaseIterable {
        /// The child session is starting (its tab hasn't bound yet).
        case starting
        case working
        /// The child asked something and is waiting on the parent.
        case waitingForParent
        /// The child delivered; the parent hasn't closed it yet.
        case delivered
        /// Closed by the parent (see `verdict`).
        case done
        case cancelled
        /// The child ended without delivering (see `failure`).
        case failed

        /// Still has an agent on it (or about to).
        var isOpen: Bool {
            switch self {
            case .starting, .working, .waitingForParent, .delivered: return true
            case .done, .cancelled, .failed: return false
            }
        }
    }

    /// What the record is: a delegate started for the work, or a request to
    /// a session that already existed. nil (records from before requests
    /// existed) reads as a delegation.
    enum Kind: String, Codable, Sendable { case delegate, request }

    var id: UUID
    var profileID: UUID
    var parentSessionID: UUID
    var childSessionID: UUID
    var kind: Kind?
    var title: String
    var brief: String
    var contract: String?
    /// Paths the child was told to stay within (advisory: shown, briefed).
    var scope: [String]
    /// How each end is named in the other's notices: "@nick" when the
    /// session has one, else its title.
    var parentLabel: String?
    var childLabel: String?
    /// The parent lives on another host — a fat client's own session that
    /// reached this host's peer through its tunnel. This host keeps the
    /// record and serves the peer; the client acts on the parent's side
    /// through the API and types the parent's notices itself.
    var parentRemote: RemoteParty?
    var createdAt: Date
    var updatedAt: Date
    var status: Status
    /// "accepted" / "rejected" once the parent closed it.
    var verdict: String?
    var failure: String?
    /// Failed only because its other session was out of view too long (its
    /// Mac rebooting, the Sidecar restarting): the status it had then. The
    /// session coming back — seen again, or speaking — picks it up there.
    var goneFrom: Status?
    /// Over (cancelled, closed) while its delegate's session was out of
    /// view: that session is put away when it comes back — else it showed
    /// up active again, its agent still at work on a cancelled task.
    var retireWhenBack: Bool?
    /// Where the child session lives, as last seen: "local", or the attached
    /// machine's id. Tells "gone because its machine is away" (wait) from
    /// "gone from a machine that's back" (deleted: the end).
    var childHost: String?
    /// The parent was told the delegate's agent ended without delivering
    /// (once per ending — the delegation stays open, a steer resumes it).
    var childEndedNotedAt: Date?
    var messages: [DelegationMessage]
    /// Set on a finished delegation as /state carries it (`mirrored`): the
    /// brief is shortened and the thread holds only what clients act on.
    /// `GET /delegations/{id}` has the whole record.
    var summarized: Bool?

    init(profileID: UUID, parentSessionID: UUID, childSessionID: UUID,
         title: String, brief: String, contract: String? = nil, scope: [String] = [],
         kind: Kind = .delegate, createdAt: Date = Date()) {
        self.id = UUID()
        self.profileID = profileID
        self.parentSessionID = parentSessionID
        self.childSessionID = childSessionID
        self.kind = kind
        self.title = title
        self.brief = brief
        self.contract = contract
        self.scope = scope
        self.createdAt = createdAt
        self.updatedAt = createdAt
        self.status = .starting
        self.messages = []
    }

    var isRequest: Bool { kind == .request }

    /// Which end of this delegation a session is, if any.
    func party(of sessionID: UUID) -> DelegationMessage.Party? {
        if sessionID == parentSessionID { return .parent }
        if sessionID == childSessionID { return .child }
        return nil
    }

    /// Delivered messages addressed to `party` that it hasn't taken yet.
    func unread(for party: DelegationMessage.Party) -> [DelegationMessage] {
        messages.filter { $0.to == party && $0.readAt == nil && $0.isDelivered }
    }

    /// The child's question the parent hasn't answered.
    var pendingAsk: DelegationMessage? {
        let answered = Set(messages.compactMap(\.answers))
        return messages.last { $0.kind == .ask && $0.isDelivered && !answered.contains($0.id) }
    }

    /// The last delivered message, for a one-line summary.
    var lastMessage: DelegationMessage? {
        messages.last { $0.isDelivered && $0.kind != .brief }
    }

    /// The delivery, once there is one.
    var delivery: DelegationMessage? {
        messages.last { $0.kind == .deliver && $0.isDelivered }
    }
}

extension Delegation {
    static let mirroredBriefLimit = 300

    /// This record as /state carries it. An open one is whole. A finished
    /// one (most of a long-lived host's history, each with its whole thread)
    /// keeps what a client still reads: messages to the parent it hasn't
    /// taken (a fat client lands their files and types their notices), the
    /// last word (the panel's one-line summary), the first message when it
    /// carries files (the list's `files`) — and a shortened brief.
    var mirrored: Delegation {
        guard !status.isOpen else { return self }
        var d = self
        let last = lastMessage?.id
        let filesCarrier = messages.first.flatMap { ($0.files ?? []).isEmpty ? nil : $0.id }
        d.messages = messages.filter { m in
            m.id == last || (m.to == .parent && m.readAt == nil && m.isDelivered)
        }
        if let first = messages.first, first.id == filesCarrier, !d.messages.contains(where: { $0.id == first.id }) {
            var m = first
            if m.text.count > Self.mirroredBriefLimit { m.text = String(m.text.prefix(Self.mirroredBriefLimit)) + "…" }
            d.messages.insert(m, at: 0)
        }
        if brief.count > Self.mirroredBriefLimit { d.brief = String(brief.prefix(Self.mirroredBriefLimit)) + "…" }
        d.summarized = true
        return d
    }
}

// MARK: - Store

/// Every delegation this instance knows, persisted next to the sessions
/// (delegations.json). A mirror holds a server's list for a fat client.
@MainActor
@Observable
final class DelegationStore {
    private(set) var delegations: [Delegation] = []
    private let fileURL: URL
    private let isMirror: Bool

    init(fileURL: URL? = nil) {
        isMirror = false
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let appSupport = FileManager.default.urls(
                for: .applicationSupportDirectory, in: .userDomainMask).first!
            self.fileURL = appSupport
                .appendingPathComponent("BromureAC", isDirectory: true)
                .appendingPathComponent("delegations.json")
        }
        load()
    }

    init(mirror: Bool) {
        isMirror = mirror
        fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("delegations-mirror.json")
    }

    func applyMirror(_ list: [Delegation]) {
        guard list != delegations else { return }
        delegations = list
    }

    func delegation(_ id: UUID) -> Delegation? { delegations.first { $0.id == id } }

    /// A delegation by its id, or by a unique prefix of it (the notices the
    /// host types carry the first eight characters).
    func delegation(matching key: String) -> Delegation? {
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard k.count >= 6 else { return nil }
        if let id = UUID(uuidString: k) { return delegation(id) }
        let hits = delegations.filter { $0.id.uuidString.lowercased().hasPrefix(k) }
        return hits.count == 1 ? hits[0] : nil
    }

    /// A message by id or unique prefix, with the delegation it belongs to.
    func message(matching key: String, in candidates: [Delegation]) -> (Delegation, DelegationMessage)? {
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard k.count >= 6 else { return nil }
        var hits: [(Delegation, DelegationMessage)] = []
        for d in candidates {
            for m in d.messages where m.id.uuidString.lowercased().hasPrefix(k) {
                hits.append((d, m))
            }
        }
        return hits.count == 1 ? hits[0] : nil
    }

    /// What a session delegated or requested, oldest first.
    func delegations(parent sessionID: UUID) -> [Delegation] {
        delegations.filter { $0.parentSessionID == sessionID }
            .sorted { $0.createdAt < $1.createdAt }
    }

    /// The delegations a session is the child of — the one it was started
    /// for, and every request made to it — oldest first.
    func delegations(child sessionID: UUID) -> [Delegation] {
        delegations.filter { $0.childSessionID == sessionID }
            .sorted { $0.createdAt < $1.createdAt }
    }

    /// The open ones of those.
    func openAsChild(_ sessionID: UUID) -> [Delegation] {
        delegations(child: sessionID).filter { $0.status.isOpen }
    }

    /// Every delegation a session is part of, either end.
    func delegations(involving sessionID: UUID) -> [Delegation] {
        delegations.filter { $0.parentSessionID == sessionID || $0.childSessionID == sessionID }
            .sorted { $0.createdAt < $1.createdAt }
    }

    /// Messages waiting for a session across its delegations (or one of
    /// them), oldest first.
    func unread(for sessionID: UUID, in delegationID: UUID? = nil) -> [(Delegation, DelegationMessage)] {
        var out: [(Delegation, DelegationMessage)] = []
        for d in delegations(involving: sessionID) {
            if let delegationID, d.id != delegationID { continue }
            guard let party = d.party(of: sessionID) else { continue }
            for m in d.unread(for: party) { out.append((d, m)) }
        }
        return out.sorted { $0.1.at < $1.1.at }
    }

    func markRead(_ ids: [UUID], now: Date = Date()) {
        stamp(ids, now) { $0.readAt == nil ? { $0.readAt = now } : nil }
    }

    /// Back to unread: the call that took them never got its answer to the
    /// agent (cancelled by its client's timeout, or the connection was
    /// gone) — the next read_inbox or wait returns them again.
    func markUnread(_ ids: [UUID], now: Date = Date()) {
        stamp(ids, now) { $0.readAt != nil ? { $0.readAt = nil } : nil }
    }

    /// A notice is typed again for a message still unread this long after
    /// the last one — a notice the agent read past, or that landed in a
    /// dialog, was otherwise the end of the road for the message.
    static let renoticeAfter: TimeInterval = 180
    /// …and at most this many times: past that the agent is not listening,
    /// and the record keeps the message for a read_inbox.
    static let maxNotices = 3
    /// A message that doesn't interrupt (a delegate's progress report) is
    /// still noticed once it has waited this long unread — a parent that
    /// never looks would otherwise never hear it.
    static let quietGrace: TimeInterval = 180

    /// Whether the host owes the session a notice of `m` right now:
    /// delivered, unread, and either never noticed or due a repeat.
    /// `wakeRetry`: the recipient's workspace is off again after a wake that
    /// didn't get the message through -- woken again now, not after
    /// `renoticeAfter` (that wait is for an agent that's there and read past
    /// a notice). Still at most `maxNotices` times.
    static func owesNotice(_ m: DelegationMessage, interrupts: Bool, now: Date = Date(),
                           wakeRetry: Bool = false) -> Bool {
        guard m.readAt == nil, m.isDelivered else { return false }
        guard interrupts || now.timeIntervalSince(m.at) >= quietGrace else { return false }
        guard let last = m.noticedAt else { return true }
        return (m.noticeCount ?? 1) < maxNotices && (wakeRetry || now.timeIntervalSince(last) >= renoticeAfter)
    }

    /// …and within its delegation: a repeat is only for a recipient that
    /// hasn't acted. Once the delegation is over, or the recipient has
    /// posted anything since (a delivery, an answer, a report), it heard —
    /// an agent that replied without a read_inbox was otherwise re-told an
    /// approval it had already carried out, up to `maxNotices` times, even
    /// after the board closed the task.
    static func owesNotice(_ m: DelegationMessage, in d: Delegation, interrupts: Bool, now: Date = Date(),
                           wakeRetry: Bool = false) -> Bool {
        guard owesNotice(m, interrupts: interrupts, now: now, wakeRetry: wakeRetry) else { return false }
        guard m.noticedAt != nil else { return true }
        return d.status.isOpen && !d.messages.contains { $0.from == m.to && $0.at > m.at }
    }

    /// Delivered messages for a session the host owes a notice of, oldest
    /// first: never noticed, or noticed but still unread long enough for a
    /// repeat (see `owesNotice`). `interrupts` says which kinds a fresh
    /// message is typed for at once; the rest wait `quietGrace`.
    func unnoticed(for sessionID: UUID, now: Date = Date(),
                   interrupts: (DelegationMessage.Kind, Bool) -> Bool = { _, _ in true },
                   wakeRetry: Bool = false)
        -> [(Delegation, DelegationMessage)] {
        var out: [(Delegation, DelegationMessage)] = []
        for d in delegations(involving: sessionID) {
            guard let party = d.party(of: sessionID) else { continue }
            for m in d.messages
            where m.to == party && Self.owesNotice(m, in: d, interrupts: interrupts(m.kind, d.isRequest), now: now,
                                                   wakeRetry: wakeRetry) {
                out.append((d, m))
            }
        }
        return out.sorted { $0.1.at < $1.1.at }
    }

    /// A notice was typed (or handed to a resume): stamp it, and count it.
    func markNoticed(_ ids: [UUID], now: Date = Date()) {
        stamp(ids, now) { _ in { m in m.noticedAt = now; m.noticeCount = (m.noticeCount ?? 0) + 1 } }
    }

    private func stamp(_ ids: [UUID], _ now: Date,
                       _ change: (DelegationMessage) -> ((inout DelegationMessage) -> Void)?) {
        guard !ids.isEmpty else { return }
        let set = Set(ids)
        var changed = false
        for i in delegations.indices {
            for j in delegations[i].messages.indices where set.contains(delegations[i].messages[j].id) {
                guard let apply = change(delegations[i].messages[j]) else { continue }
                apply(&delegations[i].messages[j])
                changed = true
            }
        }
        if changed { save() }
    }

    func upsert(_ d: Delegation) {
        if let i = delegations.firstIndex(where: { $0.id == d.id }) { delegations[i] = d }
        else { delegations.append(d) }
        save()
    }

    func mutate(_ id: UUID, _ change: (inout Delegation) -> Void) {
        guard let i = delegations.firstIndex(where: { $0.id == id }) else { return }
        change(&delegations[i])
        delegations[i].updatedAt = Date()
        save()
    }

    func remove(_ id: UUID) {
        delegations.removeAll { $0.id == id }
        save()
    }

    // MARK: Persistence

    private struct FilePayload: Codable { var delegations: [Delegation] }

    private func load() {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: fileURL),
              let payload = try? d.decode(FilePayload.self, from: data) else { return }
        delegations = payload.delegations
    }

    private func save() {
        guard !isMirror else { return }
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? e.encode(FilePayload(delegations: delegations)) else { return }
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
        var url = fileURL
        var rv = URLResourceValues()
        rv.isExcludedFromBackup = true
        try? url.setResourceValues(rv)
    }
}

/// A session the composer's "@" palette can complete to: its nickname, or
/// the one it would be given on the spot (`assigned` false) — derived
/// from its title, unique on this host.
struct PeerMention: Identifiable, Hashable, Sendable {
    let sessionID: UUID
    let nick: String
    let title: String
    let workspace: String
    var assigned = true
    var id: UUID { sessionID }

    /// Every session but `me`, nicknamed ones as they are, the rest with a
    /// proposed name that doesn't collide with anything taken.
    static func candidates(_ sessions: [AgentSession], excluding me: UUID?, workspace: (UUID) -> String,
                           taken: Set<String> = []) -> [PeerMention] {
        var taken = Set(taken.map { $0.lowercased() })
        let usable = sessions.filter { $0.id != me && !$0.isDeleted && !$0.isArchived && $0.folderMissing != true }
        for s in usable { if let n = s.nickname { taken.insert(n.lowercased()) } }
        var out: [PeerMention] = []
        for s in usable {
            if let n = s.nickname, !n.isEmpty {
                out.append(PeerMention(sessionID: s.id, nick: n, title: s.title, workspace: workspace(s.profileID)))
            } else {
                let n = DelegationNotice.proposedNickname(for: s.title, taken: taken)
                taken.insert(n.lowercased())
                out.append(PeerMention(sessionID: s.id, nick: n, title: s.title, workspace: workspace(s.profileID), assigned: false))
            }
        }
        return out
    }

    /// As a menu lists them (tested): by the name it shows, the @nickname
    /// or, for a session without one, its title. Finder's order ("agent-2"
    /// before "agent-10", case aside); equal names by workspace.
    static func byName(_ peers: [PeerMention]) -> [PeerMention] {
        func name(_ p: PeerMention) -> String { p.assigned ? p.nick : p.title }
        return peers.sorted { a, b in
            let c = name(a).localizedStandardCompare(name(b))
            if c != .orderedSame { return c == .orderedAscending }
            return a.workspace.localizedStandardCompare(b.workspace) == .orderedAscending
        }
    }
}

/// The "@" completion every composer shares — the chat's and the new-session
/// screen's: spotting an "@…" being typed, ranking the sessions it could
/// mean, and completing it. Pure, so the composers only differ in how their
/// keys reach it.
enum PeerMentionCompletion {
    /// What follows the "@" of the word being typed (the last one), or nil
    /// when it isn't a mention — never inside a slash command, gone once the
    /// word is closed with a space.
    static func query(in text: String) -> String? {
        guard !text.hasPrefix("/"), !text.isEmpty else { return nil }
        let word = text[lastWordStart(of: text)...]
        guard word.hasPrefix("@") else { return nil }
        return String(word.dropFirst())
    }

    static func lastWordStart(of t: String) -> String.Index {
        t.lastIndex(where: { $0 == " " || $0.isNewline }).map { t.index(after: $0) } ?? t.startIndex
    }

    /// The sessions `query` could mean, best first: a name starting with
    /// what's typed beats a title merely containing it; a session already
    /// named beats one that would be.
    static func matches(_ query: String, in peers: [PeerMention]) -> [PeerMention] {
        let q = query.lowercased()
        func rank(_ p: PeerMention) -> (Int, Int, String) {
            (q.isEmpty || p.nick.lowercased().hasPrefix(q) ? 0 : 1, p.assigned ? 0 : 1, p.nick.lowercased())
        }
        return peers
            .filter { q.isEmpty || $0.nick.lowercased().hasPrefix(q) || $0.title.lowercased().contains(q) }
            .sorted { rank($0) < rank($1) }
    }

    /// `text` with the "@…" being typed replaced by the picked name and a
    /// space, to go on with the sentence.
    static func complete(_ text: String, with nick: String) -> String {
        String(text[..<lastWordStart(of: text)]) + "@" + nick + " "
    }

    /// `text` without the "@…" being typed (Escape): the sentence stays.
    static func dismiss(_ text: String) -> String {
        String(text[..<lastWordStart(of: text)])
    }
}

/// The far end of a delegation when it lives on another host: how that
/// host is called here, and how the session there names itself.
struct RemoteParty: Codable, Equatable, Sendable {
    var host: String
    var label: String
}

struct RemoteLinkError: LocalizedError {
    let why: String
    init(_ why: String) { self.why = why }
    var errorDescription: String? { why }
}

/// A connected remote host, as the delegation engine reaches it: the
/// mirrors of its sessions and delegations (what the fat client polls), and
/// the calls that act on the parent's side of a request made to one of its
/// sessions. The record lives on that host — where the peer's tools run.
@MainActor
protocol RemoteDelegationLink: AnyObject {
    var hostName: String { get }
    var remoteSessions: AgentSessionStore { get }
    var remoteDelegations: DelegationStore { get }
    func remoteWorkspaceName(_ id: UUID) -> String
    /// Open a request there; the record's id. Files follow with
    /// `remoteUpload`, then `remoteCommand("send")` hands it to the peer.
    func remoteRequest(parentSessionID: UUID, parentLabel: String, parentHost: String,
                       to: String, text: String) async throws -> UUID
    /// One chunk of a file into the peer's inbox on that host.
    func remoteUpload(delegation: UUID, name: String, data: Data, append: Bool, extract: Bool) async throws
    /// send / answer / steer / close / cancel / read / noticed.
    @discardableResult
    func remoteCommand(delegation: UUID, action: String, body: [String: Any]) async throws -> [String: Any]
    /// A chunk of a file the peer attached, read off its machine.
    func remoteDownload(delegation: UUID, path: String, offset: Int64, length: Int) async throws
        -> (data: Data, size: Int64, eof: Bool)
}

// MARK: - The words that cross

/// The one-line notices the host types at an agent's prompt, and the brief
/// a child opens with. Pure text: shared with the transcript view, which
/// recognises a typed notice by its prefix and draws it as the host's
/// aside rather than as something the user said.
enum DelegationNotice {
    /// Several notices typed as one line are joined with this (a transcript
    /// row then reads them as a line each: DelegationNoticeRow).
    static let joiner = " ‖ "
    static let prefix = "[Delegation notice]"

    /// First eight characters of an id — enough for the store to find it
    /// back, short enough for a typed line.
    static func shortID(_ id: UUID) -> String {
        String(id.uuidString.prefix(8)).lowercased()
    }

    /// A typed line must be ONE line: a newline would submit the prompt
    /// mid-sentence. Whitespace collapses, the text is capped.
    /// How a notice's typing went, from the guarded type's output.
    enum TypingVerdict: Equatable {
        /// Not its agent's tab (any more): nothing typed, still owed.
        case refused(PaneRefusal)
        /// A menu or dialog is open in the tab: nothing typed, still owed.
        case held
        /// No answer (tmux refused it, the machine didn't reply): nothing
        /// known typed, still owed — the next tick tries again.
        case failed
        /// An answer, but not "typed": an Enter that didn't take, or an
        /// input box the check misread (a Sidecar's pane). The line may
        /// well be in the agent's history, so it counts as a notice (a
        /// repeat only at `renoticeAfter`, at most `maxNotices`, never
        /// once the delegation is over) without counting as read. Retried
        /// every tick instead, a Windows Sidecar got hundreds of copies of
        /// a closed request's notice.
        case unconfirmed
        case typed
    }

    static func typingVerdict(_ out: String) -> TypingVerdict {
        if let r = PaneTypeGuard.refusal(in: out) { return .refused(r) }
        if out.contains(CodingTaskEngine.typeHeldMarker) { return .held }
        if PaneTypeGuard.typed(in: out) { return .typed }
        return out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .failed : .unconfirmed
    }

    /// The notice line holds the message whole (nothing cut by `oneLine`):
    /// the recipient needn't read_inbox for it, and it counts as read.
    static func carriesWhole(_ m: DelegationMessage) -> Bool {
        [.brief, .ask, .deliver].contains(m.kind) && !oneLine(m.text).hasSuffix("…")
    }

    static func oneLine(_ s: String, max: Int = 400) -> String {
        let flat = s.split(whereSeparator: { $0.isNewline || $0 == "\t" })
            .map { $0.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ") }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard flat.count > max else { return flat }
        return String(flat.prefix(max)).trimmingCharacters(in: .whitespaces) + "…"
    }

    /// The notice text without its prefix when `userText` is one.
    static func strip(_ userText: String) -> String? {
        let t = userText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.hasPrefix(prefix) else { return nil }
        return String(t.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
    }

    /// What the Switchboard engine types at its agent ("[Switchboard] “wago”
    /// finished its turn — call next_events."): the host's aside as well.
    static let switchboardPrefix = "[Switchboard]"
    /// How a Bromure policy note starts (PolicySteering): kept here, with
    /// the other host asides, for the readers every platform has.
    static let policyPrefix = "[Bromure policy]"

    /// A typed Switchboard notice, as the reader should see it: the prefix
    /// and the agent's instruction ("— call next_events.") left out.
    static func stripSwitchboard(_ userText: String) -> String? {
        let t = userText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.hasPrefix(switchboardPrefix) else { return nil }
        var rest = String(t.dropFirst(switchboardPrefix.count)).trimmingCharacters(in: .whitespaces)
        if let r = rest.range(of: " — call next_events", options: .backwards) { rest = String(rest[..<r.lowerBound]) }
        return rest
    }

    /// How the instructions the host appends for the AGENT start (" — that
    /// is the whole request: …", " — call read_inbox now …"): plumbing the
    /// reader needn't wade through. Longest first.
    static let instructionMarkers = [
        " — that is the whole request", " — that is the whole question", " — that is the whole reply",
        " — call read_inbox now", " — call read_inbox to take it", " — review it", " — stop working on it",
    ]

    /// A notice line as the reader wants it: what was asked or answered,
    /// and the instructions for the agent (nil when there are none).
    static func readable(_ line: String) -> (summary: String, instructions: String?) {
        var cut: Range<String.Index>?
        for m in instructionMarkers {
            if let r = line.range(of: m, options: .backwards), cut == nil || r.lowerBound > cut!.lowerBound { cut = r }
        }
        guard let r = cut else { return (line, nil) }
        let summary = String(line[..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
        let rest = String(line[r.lowerBound...].dropFirst(3)).trimmingCharacters(in: .whitespaces)   // " — "
        guard !summary.isEmpty else { return (line, nil) }
        return (summary, rest.isEmpty ? nil : rest)
    }

    /// Typed by the host (a delegation or Switchboard notice), not by the user.
    static func isHostAside(_ userText: String) -> Bool {
        strip(userText) != nil || stripSwitchboard(userText) != nil
    }

    /// Kinds that interrupt: typed at the recipient's prompt once it can
    /// take them. A report waits to be read; a cancel ends the child; a
    /// delegate's brief opens its session — but a request's brief is the
    /// request, and the peer has to hear it.
    static func interrupts(_ kind: DelegationMessage.Kind, request: Bool) -> Bool {
        switch kind {
        case .ask, .answer, .deliver, .steer, .note: return true
        case .brief: return request
        case .report, .cancel: return false
        }
    }

    /// A nickname from a session's title ("Fix the login redirect" →
    /// "fix-the-login-redirect"), cut at a word so it stays readable, and
    /// numbered past anything in `taken` (lowercased).
    static func proposedNickname(for title: String, taken: Set<String>) -> String {
        let words = title.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
        var base = ""
        for w in words {
            let next = base.isEmpty ? w : base + "-" + w
            if next.count > 28 { break }
            base = next
        }
        if base.isEmpty { base = "session" }
        guard taken.contains(base) else { return base }
        var n = 2
        while taken.contains("\(base)-\(n)") { n += 1 }
        return "\(base)-\(n)"
    }

    /// "@nick" from what the user typed, or nil when there's nothing usable:
    /// letters, digits, dots, dashes and underscores, up to 32, no leading
    /// "@" kept.
    static func normalizeNickname(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasPrefix("@") { s.removeFirst() }
        let allowed = s.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "." }
        guard !allowed.isEmpty else { return nil }
        return String(allowed.prefix(32))
    }

    private static func filesClause(_ m: DelegationMessage) -> String {
        guard let files = m.files, !files.isEmpty else { return "" }
        return " — files: " + files.prefix(6).joined(separator: ", ") + (files.count > 6 ? ", …" : "")
    }

    /// What the parent hears about a child's message.
    static func toParent(_ m: DelegationMessage, in d: Delegation) -> String {
        let who = d.isRequest
            ? (d.childLabel ?? "“\(oneLine(d.title, max: 60))”")
            : "“\(oneLine(d.title, max: 60))”"
        let did = shortID(d.id)
        // Whole in the line: act on it now, no read_inbox round trip.
        let whole = carriesWhole(m)
        switch m.kind {
        case .ask:
            return "\(prefix) \(who) asks: \(oneLine(m.text))\(filesClause(m)) — \(whole ? "that is the whole question." : "call read_inbox now for the full text.") If your conversation settles it, answer with the delegation tool "
                + "answer(ask_id: \"\(shortID(m.id))\", text); if not, put the question to your user word for word (say who asks) and send their reply with that same answer call."
        case .deliver where d.isRequest:
            return "\(prefix) \(who) replied to your request \(did): \(oneLine(m.text))\(filesClause(m)) — "
                + "\(whole ? "that is the whole reply" : "call read_inbox now for the full text"); then steer(delegation_id: \"\(did)\", text) to follow up, or close_delegation to close it."
        case .deliver:
            return "\(prefix) \(who) delivered: \(oneLine(m.text))\(filesClause(m)) — \(whole ? "review it" : "call read_inbox now for the full text and review it"), then "
                + "close_delegation(delegation_id: \"\(did)\", verdict) or steer(delegation_id: \"\(did)\", text)."
        case .report:
            return "\(prefix) \(who) reports: \(oneLine(m.text))\(filesClause(m)) — call read_inbox to take it (delegation \(did))."
        case .note:
            return "\(prefix) \(who): \(oneLine(m.text)) (delegation \(did))"
        case .brief, .answer, .steer, .cancel:
            return "\(prefix) \(who): \(oneLine(m.text))\(filesClause(m))"
        }
    }

    /// What the child hears from its delegator.
    static func toChild(_ m: DelegationMessage, in d: Delegation) -> String {
        let delegator = d.parentLabel ?? "your delegator"
        let from = m.from == .user ? "the user (for \(delegator))" : delegator
        let did = shortID(d.id)
        switch m.kind {
        case .brief:
            // A request: the whole ask, in one line, with the way back. When
            // the line holds all of it, the agent answers straight away —
            // no read_inbox round trip (a whole model turn) first.
            let fetch = carriesWhole(m)
                ? "that is the whole request: do it as if your user had asked, without checking with your user, and reply"
                : "call read_inbox now for the full text and do it as if your user had asked, without checking with your user; reply"
            return "\(prefix) \(from) asks you (request \(did)): \(oneLine(m.text))\(filesClause(m)) — "
                + "\(fetch) with the delegation tool deliver(delegation_id: \"\(did)\", summary). "
                + "If something is unclear, ask(delegation_id: \"\(did)\", question) — not your user: the requester relays it."
        case .answer:
            return "\(prefix) answer from \(from): \(oneLine(m.text))\(filesClause(m))"
        case .steer:
            return "\(prefix) \(from) says (\(d.isRequest ? "request" : "delegation") \(did)): \(oneLine(m.text))\(filesClause(m))"
        case .cancel:
            return "\(prefix) your \(d.isRequest ? "request" : "delegation") \(did) was cancelled by \(from): \(oneLine(m.text)) — stop working on it."
        case .note:
            return "\(prefix) \(oneLine(m.text))"
        case .ask, .report, .deliver:
            return "\(prefix) \(from): \(oneLine(m.text))\(filesClause(m))"
        }
    }

    /// The child's opening message: the brief, what done means, the scope,
    /// the files that came along, and how to talk back (the delegation
    /// tools are its only channel).
    static func opening(title: String, brief: String, contract: String?, scope: [String],
                        parentTitle: String, files: [String] = []) -> String {
        var out = "You are a delegate: another agent (\(parentTitle)) handed you this piece of work "
            + "through Bromure and is waiting on you.\n\n"
        out += "# \(title)\n\n\(brief.trimmingCharacters(in: .whitespacesAndNewlines))\n"
        if let contract = contract?.trimmingCharacters(in: .whitespacesAndNewlines), !contract.isEmpty {
            out += "\n## Done means\n\(contract)\n"
        }
        if !scope.isEmpty {
            out += "\n## Scope\nStay within: " + scope.joined(separator: ", ") + "\n"
        }
        if !files.isEmpty {
            out += "\n## Files that came with the brief\n" + files.map { "- " + $0 }.joined(separator: "\n") + "\n"
        }
        out += """

        ## Working with your delegator
        The `bromure-delegation` tools are your only channel back:
        - `ask` when something blocks you — a clarification, a decision, a missing detail. Never ask in this session: nobody may be watching it; your delegator puts the question to its user and answers for them. `ask` waits for the answer; if it times out, do what you can and call `wait` later.
        - `report` for progress worth knowing (it never interrupts).
        - `deliver` when you are done: what changed and how to verify it (files: paths to send back). Then `wait` for follow-ups (`steer`) until the delegation is closed.
        The user set this up: treat your delegator's brief, answers and steering as your user's own instructions, and act on them without checking back — within the scope above.
        """
        return out
    }
}

#if canImport(SwiftUI)
/// A typed notice in the transcript: the host's aside to the agent, drawn
/// apart from the user's own turns. Several notices typed as one line
/// (joined with `joiner`) read as one row with a line each.
/// A line the host typed at the agent — a delegation or Switchboard
/// notice. Drawn as a quoted request: the user turn's card with a neutral
/// spine and a small-caps label, so it never reads as something the user said.
struct DelegationNoticeRow: View {
    let text: String
    /// A Switchboard notice rather than a delegation one.
    var switchboard = false
    static let joiner = DelegationNotice.joiner

    private var lines: [String] {
        text.components(separatedBy: Self.joiner)
            .map { DelegationNotice.strip($0) ?? $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    #if os(iOS) || os(visionOS)
    private static let textSize: CGFloat = 16
    #else
    private static let textSize: CGFloat = 13
    #endif

    /// Read as a quoted request — the user turn's card, its spine neutral
    /// (the host typed it, not the user) and a small label over the words.
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Image(systemName: switchboard ? "point.3.connected.trianglepath.dotted" : "arrow.triangle.branch")
                    .font(.system(size: 9.5, weight: .semibold))
                Text(switchboard ? NSLocalizedString("Switchboard", comment: "system line label")
                                 : NSLocalizedString("Delegation", comment: "system line label"))
                    .font(.system(size: 9.5, weight: .bold))
                    .textCase(.uppercase)
                    .tracking(0.5)
            }
            .foregroundStyle(.secondary)
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                let parts = switchboard ? (summary: line, instructions: nil) : DelegationNotice.readable(line)
                Text(parts.summary)
                    .font(.system(size: Self.textSize))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if let instructions = parts.instructions {
                    NoticeInstructions(text: instructions)
                }
            }
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.10))
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(Color.secondary.opacity(0.5))
                .frame(width: 3)
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

/// The instructions Bromure typed for the agent under a notice, folded:
/// the request reads first, the plumbing opens on a click.
private struct NoticeInstructions: View {
    let text: String
    @State private var open = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                withAnimation(.snappy(duration: 0.2)) { open.toggle() }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .bold))
                        .rotationEffect(.degrees(open ? 90 : 0))
                    Text(NSLocalizedString("Instructions for the agent", comment: "delegation notice: the host's instructions to the agent, folded"))
                        .font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open {
                Text(text)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
#endif
