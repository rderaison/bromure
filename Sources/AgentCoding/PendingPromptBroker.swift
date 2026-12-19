import Foundation

// MARK: - Remote decision prompts (fat client)

/// The one decision of a question asked on several surfaces at once (this
/// Mac's panel and every client): the first answer SUBMITTED wins, on every
/// surface. A client's answer takes it in `PendingPromptBroker.answer`, the
/// moment it arrives (not when the asking task next polls); the local panel
/// takes it as it accepts its answer (`ConsentPanelPresenter.Reply`), not
/// when the racing task gets round to it. Whoever comes second gets the
/// winner's answer: an earlier "Don't allow" from a client is never
/// overturned by a later "Allow" here, and a client answering after the
/// local user is told the prompt is no longer open.
final class SurfaceClaim: @unchecked Sendable {
    private let lock = NSLock()
    private var won: (remote: Bool, choice: Int?)?

    /// Take the decision for `choice`; false if another surface has it.
    @discardableResult
    func take(remote: Bool, choice: Int?) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard won == nil else { return false }
        won = (remote, choice)
        return true
    }

    /// The winning answer, once there is one.
    var winner: (remote: Bool, choice: Int?)? {
        lock.lock(); defer { lock.unlock() }
        return won
    }
}

/// Routes lifecycle decision prompts (storage upgrade, drift reset, compromise
/// wipe, …) to the interface that initiated the action. A locally-initiated
/// launch keeps its NSAlert; a remote-initiated one (fat client, over the
/// control socket) queues the prompt here instead — the client sees it in
/// `/state`'s `pendingPrompts`, renders it as a local alert, and answers via
/// `POST /prompts/{id}/answer`.
///
/// The asking code waits by pumping the main run loop, the same semantics as
/// `NSAlert.runModal()` — dispatch-main work (including the control-socket
/// handler delivering the answer) keeps running. On timeout the prompt
/// resolves to its `fallback` — always the SAFE choice (cancel / not-now),
/// never the destructive one.
@MainActor
final class PendingPromptBroker {
    static let shared = PendingPromptBroker()

    struct Prompt {
        let id: UUID
        let profileID: UUID?
        let title: String
        let message: String
        /// Button labels; the answer is an index into this array.
        let buttons: [String]
        /// Index returned when nobody answers before the timeout.
        let fallback: Int
        var answer: Int?
        /// Shared with the other surfaces asking the same question.
        var claim: SurfaceClaim? = nil
        let askedAt = Date()
        /// When it resolves to `fallback` unanswered.
        var deadline: Date? = nil
    }

    private(set) var prompts: [UUID: Prompt] = [:]

    /// When `/state` was last polled — a live fat client polls sub-second, so
    /// a stale value means nobody is listening. Kept in a lock-protected static
    /// (not just on the main actor) because the MITM consent brokers ask,
    /// off-main from their actors, whether a fat client is watching — see
    /// `hasLiveListener()`.
    nonisolated private static let pollLock = NSLock()
    nonisolated(unsafe) private static var lastPollAt: Date?
    /// A recent `/state` poll means a fat client is watching, so consent
    /// prompts should route to its NSAlert. Window matches `ask`'s own guard.
    nonisolated private static let listenerWindow: TimeInterval = 10

    /// A FAT CLIENT was in touch: a `/state` poll stamped with its console
    /// idle time (`X-Bromure-Console-Idle-Ms`, which only the mirror sends),
    /// or a wake of its `/state/subscribe` push stream. NOT any `/state`
    /// read: a script or `curl` polling `/state` made every consent prompt
    /// route to `pendingPrompts`, no local panel appeared, and the prompt
    /// expired to a block with the user never asked.
    nonisolated static func recordFatClientContact() {
        pollLock.lock(); lastPollAt = Date(); pollLock.unlock()
    }

    /// Tests: forget any fat-client contact.
    nonisolated static func resetFatClientContact() {
        pollLock.lock(); lastPollAt = nil; pollLock.unlock()
    }

    /// True when a fat client was in touch within the last few seconds (see
    /// `recordFatClientContact`) — a rich GUI client is connected and can
    /// render a consent alert on its own screen. Thread-safe: the MITM
    /// consent brokers call this from their actors.
    nonisolated static func hasLiveListener() -> Bool {
        pollLock.withLock {
            guard let t = lastPollAt else { return false }
            return Date().timeIntervalSince(t) < listenerWindow
        }
    }

    /// Unanswered prompts, for `/state`. Reading them says nothing about who
    /// is listening — see `recordFatClientContact`.
    func pendingList() -> [[String: Any]] {
        return prompts.values.filter { $0.answer == nil }.map {
            [
                "id": $0.id.uuidString,
                "profileID": $0.profileID?.uuidString ?? "",
                "title": $0.title,
                "message": $0.message,
                "buttons": $0.buttons,
                // For a client's decisions inbox: its safe choice, when it
                // was asked and until when (older clients ignore these).
                "fallback": $0.fallback,
                "askedAt": $0.askedAt.timeIntervalSince1970,
                "deadline": $0.deadline?.timeIntervalSince1970 ?? 0,
            ]
        }
    }

    /// True while a prompt about this workspace is still waiting for its
    /// answer — a boot's watchdog holds off while the user reads it.
    func hasPending(profileID: UUID) -> Bool {
        prompts.values.contains { $0.profileID == profileID && $0.answer == nil }
    }

    /// Deliver a client's answer. False for unknown/expired prompts, an
    /// out-of-range choice, or a question another surface already answered.
    func answer(id: String, choice: Int) -> Bool {
        guard let uuid = UUID(uuidString: id), var p = prompts[uuid], p.answer == nil,
              choice >= 0, choice < p.buttons.count else { return false }
        // Decided here and now, not at the asker's next poll: a local click
        // in between can't overturn it.
        if let claim = p.claim, !claim.take(remote: true, choice: choice) { return false }
        p.answer = choice
        prompts[uuid] = p
        return true
    }

    /// Queue a prompt and wait for a remote answer. Returns the chosen button
    /// index, or `fallback` after `timeout`. When no client has polled `/state`
    /// recently (nobody is listening — e.g. a local CLI drove the action),
    /// returns `fallback` immediately instead of stalling the caller.
    func ask(profileID: UUID?, title: String, message: String,
             buttons: [String], fallback: Int, timeout: TimeInterval = 180) -> Int {
        guard Self.hasLiveListener() else { return fallback }
        let p = Prompt(id: UUID(), profileID: profileID, title: title,
                       message: message, buttons: buttons, fallback: fallback,
                       deadline: Date().addingTimeInterval(timeout))
        prompts[p.id] = p
        defer { prompts[p.id] = nil }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let a = prompts[p.id]?.answer { return a }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.1))
        }
        return fallback
    }

    /// Async twin of `ask`, for the MITM consent path where prompts fire
    /// autonomously and CONCURRENTLY (four independent broker actors). It waits
    /// by suspending on `Task.sleep` rather than pumping `RunLoop.main.run`, so:
    ///  • concurrent consents don't nest main-thread run loops (the sync `ask`
    ///    pump can only unwind LIFO, which would withhold an already-answered
    ///    prompt behind an unrelated open one); each `askAsync` yields the main
    ///    actor between polls, so every waiter observes its own answer at once.
    ///  • it fails fast (~within the listener window) if the fat client stops
    ///    polling `/state` — the client disconnected — instead of stalling the
    ///    whole timeout, mirroring how the tmux consent gate denies on detach.
    /// The sync `ask` above stays for the lifecycle prompts, which are user-
    /// initiated, sequential, and called from synchronous @MainActor code.
    func askAsync(profileID: UUID?, title: String, message: String,
                  buttons: [String], fallback: Int, timeout: TimeInterval = 120) async -> Int {
        await answerAsync(profileID: profileID, title: title, message: message,
                          buttons: buttons, fallback: fallback, timeout: timeout) ?? fallback
    }

    /// `askAsync`, telling an answer from none: nil when nobody answered —
    /// no client, the client went away, the timeout, or the asking task was
    /// cancelled (another surface got the answer first; the prompt leaves
    /// `/state` at once).
    ///
    /// `holdWithoutListener`: another surface (this Mac's own panel) is
    /// asking too, so the prompt stays in `/state` whether or not a client is
    /// connected right now — a client that attaches later still gets it, and
    /// one that leaves doesn't end the question. It ends on an answer, the
    /// timeout, or cancellation (the local panel answered first).
    ///
    /// `claim`: the decision shared with the other surfaces (`SurfaceClaim`):
    /// a client's answer takes it the moment it arrives.
    func answerAsync(profileID: UUID?, title: String, message: String,
                     buttons: [String], fallback: Int, timeout: TimeInterval = 120,
                     holdWithoutListener: Bool = false, claim: SurfaceClaim? = nil) async -> Int? {
        guard holdWithoutListener || Self.hasLiveListener(), !Task.isCancelled else { return nil }
        let id = UUID()
        prompts[id] = Prompt(id: id, profileID: profileID, title: title,
                             message: message, buttons: buttons, fallback: fallback, claim: claim,
                             deadline: Date().addingTimeInterval(timeout))
        defer { prompts[id] = nil }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let a = prompts[id]?.answer { return a }
            if Task.isCancelled { return nil }
            if !holdWithoutListener, !Self.hasLiveListener() { return nil }   // client gone → fail fast
            try? await Task.sleep(nanoseconds: 100_000_000)  // 0.1s; yields the main actor
        }
        return nil
    }
}
