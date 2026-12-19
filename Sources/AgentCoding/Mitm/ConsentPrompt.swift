import AppKit
import Foundation

/// Where and how a MITM consent prompt (credential use, guardrail write,
/// supply-chain bypass, prompt injection) is asked — without ever blocking
/// the app.
///
/// The old prompts were `NSAlert.runModal()` with no timeout: while one was
/// open the main thread sat in a modal loop, the control socket stopped
/// answering, every other workspace's boots and automations stalled, and an
/// unattended Mac waited forever. Now:
///
///  • remote (fat client / attached terminal): unchanged — `RemoteConsent`;
///  • local: a NON-modal floating panel. The asking broker awaits a
///    continuation; the main thread keeps running everything else;
///  • every prompt has a deadline (default 2 minutes, `consent.timeoutSeconds`
///    in the app's defaults). No answer means no: it resolves to the deny
///    choice, like closing the panel;
///  • prompts are queued per workspace — one question per workspace at a
///    time, the next shows when it's answered — so a chatty agent can't bury
///    the screen, and one workspace's open prompt never holds up another's.
///    Its one-button acknowledgements queue apart, one at a time too, so an
///    OK nobody clicked never holds a question back.
///
/// Returns the chosen index, or nil for deny / timeout / dismissal, the same
/// mapping `RemoteConsent` uses.
enum ConsentPrompt {
    static var defaultTimeout: TimeInterval {
        let v = UserDefaults.standard.double(forKey: "consent.timeoutSeconds")
        return v >= 10 ? v : 120
    }

    static func choose(profileID: UUID, title: String, message: String,
                       choices: [String], denyIndex: Int,
                       style: NSAlert.Style = .informational,
                       detailText: String? = nil,
                       timeout: TimeInterval = ConsentPrompt.defaultTimeout,
                       token: UUID = UUID()) async -> Int? {
        // `token`: the caller's handle to take the question back
        // (`ConsentPanelPresenter.withdraw(token:)`) — it then returns nil.
        // ONE deadline for every surface and for the held request: fixed
        // here, when the question is asked. The panel counts down to it, the
        // watchdog denies at it, the remote surfaces get what's left of it —
        // so "No answer within N s" is exactly when the request is refused.
        let deadline = Date().addingTimeInterval(max(1, timeout))
        switch RemoteConsent.route(for: profileID) {
        case .fatClient, .localAlert:
            // Here AND on every client, connected now or attaching before the
            // deadline: whoever answers first wins, the other surfaces are
            // withdrawn (the panel closes; the prompt leaves `/state`, and
            // each client takes its copy down). A local user is never left
            // without a prompt because a mirror happens to be connected, and
            // a client is never left out because none was connected when the
            // question was asked.
            let body = detailText.map { message + "\n\n" + String($0.prefix(1500)) } ?? message
            let idx = await race(
                token: token,
                remote: { claim in
                    await PendingPromptBroker.shared.answerAsync(
                        profileID: profileID, title: title, message: body,
                        buttons: choices, fallback: denyIndex,
                        timeout: max(1, deadline.timeIntervalSinceNow),
                        holdWithoutListener: true, claim: claim)
                },
                local: { token, claim in
                    await ConsentPanelPresenter.shared.presentOffMain(
                        profileID: profileID, title: title, message: message, choices: choices,
                        denyIndex: denyIndex, style: style, detailText: detailText, timeout: timeout,
                        token: token, deadline: deadline, claim: claim)
                }) ?? denyIndex
            return idx == denyIndex ? nil : idx
        case .terminalPump:
            let body = detailText.map { message + "\n\n" + String($0.prefix(1500)) } ?? message
            let idx = await Task.detached {
                RemoteConsent.choose(profileID: profileID, title: title, message: body,
                                     choices: choices,
                                     timeoutSeconds: max(1, deadline.timeIntervalSinceNow),
                                     token: token)
            }.value
            return idx == denyIndex ? nil : idx
        }
    }
}

extension ConsentPrompt {
    /// A one-button notice (nothing to decide): a non-modal warning panel
    /// here, or the connected fat client's prompt; a headless terminal
    /// session gets none (the caller logs it).
    static func notice(profileID: UUID, title: String, message: String) {
        switch RemoteConsent.route(for: profileID) {
        case .localAlert, .fatClient:
            // A non-modal panel here and the prompt on every client (a
            // runModal here froze the main thread and the control socket
            // until someone clicked OK). Acknowledged on one, gone from all.
            let ok = [NSLocalizedString("OK", comment: "")]
            Task {
                _ = await race(
                    remote: { claim in
                        await PendingPromptBroker.shared.answerAsync(
                            profileID: profileID, title: title, message: message,
                            buttons: ok, fallback: 0, timeout: 600, holdWithoutListener: true,
                            claim: claim)
                    },
                    local: { token, claim in
                        await ConsentPanelPresenter.shared.presentOffMain(
                            profileID: profileID, title: title, message: message,
                            choices: ok, denyIndex: 0, style: .warning, detailText: nil,
                            timeout: 600, isNotice: true, isAcknowledgement: true, token: token,
                            claim: claim)
                    })
            }
        case .terminalPump:
            break
        }
    }

    /// Takes back the local panel asked under `token` (its asker gets nil).
    /// The Linux daemon's ConsentPrompt has no local panel: a no-op there.
    static func withdrawLocal(token: UUID) {
        Task { @MainActor in ConsentPanelPresenter.shared.withdraw(token: token) }
    }

    /// The first answer of two surfaces. `remote` gives nil when nobody
    /// answered there (no client, the client left, its timeout) — that
    /// never ends the race: the local panel still stands. `local` always
    /// answers (a dismissal or its deadline is its deny). The loser is
    /// withdrawn: the remote task is cancelled (its prompt leaves `/state`),
    /// the local panel closed (`withdraw(token:)`).
    ///
    /// The winner is the first answer SUBMITTED, not the first task to
    /// return: both surfaces get the shared `SurfaceClaim` and take it as
    /// their answer arrives — the broker (`answerAsync(claim:)`) as the
    /// client's answer comes in, the panel (`present…(claim:)`) as it
    /// accepts a click or its deadline. Whichever took it first is the
    /// answer, whatever order the tasks then return in.
    static func race(token: UUID = UUID(), remote: @escaping @Sendable (SurfaceClaim) async -> Int?,
                     local: @escaping @Sendable (UUID, SurfaceClaim) async -> Int?) async -> Int? {
        let claim = SurfaceClaim()
        return await withTaskGroup(of: (Bool, Int?).self) { group in
            group.addTask { (true, await remote(claim)) }
            group.addTask { (false, await local(token, claim)) }
            var localDone = false
            while let (isRemote, idx) = await group.next() {
                if isRemote, idx == nil { continue }
                // A no-op when a surface's answer already took it.
                claim.take(remote: isRemote, choice: idx)
                localDone = !isRemote
                break
            }
            group.cancelAll()
            if !localDone { await ConsentPanelPresenter.shared.withdraw(token: token) }
            return claim.winner?.choice
        }
    }
}

/// The local, non-modal consent panels: a per-workspace queue, a deadline per
/// prompt, and a continuation the asking actor awaits.
@MainActor
final class ConsentPanelPresenter {
    static let shared = ConsentPanelPresenter()

    struct Request {
        let id = UUID()
        let askedAt = Date()
        let profileID: UUID
        let title: String
        let message: String
        let choices: [String]
        let denyIndex: Int
        let style: NSAlert.Style
        let detailText: String?
        let timeout: TimeInterval
        /// A notice, not a question: no "counts as Don't allow" countdown.
        var isNotice = false
        /// A one-button acknowledgement ("OK"): shown in its workspace's own
        /// lane, so a question asked after it (a compromise wipe, an image
        /// upgrade, a consent) is never held behind an OK nobody clicked.
        var isAcknowledgement = false
        /// The caller's handle for `withdraw(token:)`.
        var token: UUID? = nil
        /// When no answer becomes the deny answer — fixed when the question
        /// is asked (`ConsentPrompt.choose`), never reset when the panel goes
        /// on screen: the panel's countdown, the watchdog and the held
        /// request all read this one value. (A panel that showed late — a
        /// busy main thread, a prompt queued behind another — counts down
        /// the time really left instead of a fresh full timeout the request
        /// didn't have.)
        var deadline: Date? = nil
        /// The consent panels already on screen when this one shows (set by
        /// the presenter): it's placed clear of them, and an OK arriving
        /// while a question is up stays behind it, without the keyboard.
        var onScreen: [ConsentPanelPlacement.Shown] = []
        /// The deadline in force (`deadline`, else `timeout` from now).
        func effectiveDeadline(now: Date = Date()) -> Date {
            deadline ?? now.addingTimeInterval(max(1, timeout))
        }
    }

    /// The asking caller's continuation, resumed exactly once from whichever
    /// side gets there first: an answer on the main thread, or the deadline
    /// watchdog, which runs OFF the main thread. The old backstop was a
    /// main-actor Task: while the main thread was stalled (a long layout
    /// pass), the countdown froze — "47 s" stayed up ~79 s — and the agent's
    /// request waited for the main thread to recover. Now the deadline holds
    /// to the second regardless; the panel closes once the main thread is back.
    final class Reply: @unchecked Sendable {
        private let lock = NSLock()
        private var cont: CheckedContinuation<Int?, Never>?
        /// The race's shared decision (`ConsentPrompt.race`): taken for this
        /// panel's answer the moment the panel accepts it — a click, its
        /// deadline — not when the racing task gets round to it. A client's
        /// answer arriving in between found the claim free and won, though
        /// the Mac user had already said Block.
        private let claim: SurfaceClaim?
        init(_ cont: CheckedContinuation<Int?, Never>, claim: SurfaceClaim? = nil) {
            self.cont = cont
            self.claim = claim
        }
        /// False when it was already answered.
        @discardableResult
        func resume(_ value: Int?) -> Bool {
            lock.lock()
            let c = cont
            cont = nil
            // Under the lock, before the asker resumes: a no-op when the
            // other surface already has it (the withdrawal of a loser).
            if c != nil { claim?.take(remote: false, choice: value) }
            lock.unlock()
            guard let c else { return false }
            c.resume(returning: value)
            return true
        }
        var isAnswered: Bool { lock.lock(); defer { lock.unlock() }; return cont == nil }
    }

    /// Builds and shows the UI for a request; calls `answer` (index, or nil
    /// for dismissed) at most once; returns a handle closed by `dismiss`.
    /// Replaceable so tests can drive the queue without windows.
    var makeUI: (Request, @escaping (Int?) -> Void) -> ConsentPanelUI? = { req, answer in
        ConsentPanelWindow(request: req, answer: answer)
    }

    /// One panel on screen at a time per workspace and lane: its questions
    /// in one, its acknowledgements in the other.
    private struct Slot: Hashable {
        let profileID: UUID
        let acknowledgement: Bool
        init(_ req: Request) { self.init(req.profileID, req.isAcknowledgement) }
        init(_ profileID: UUID, _ acknowledgement: Bool) {
            self.profileID = profileID
            self.acknowledgement = acknowledgement
        }
    }

    private var queues: [Slot: [(Request, Reply)]] = [:]
    private var active: [Slot: (request: Request, cont: Reply, ui: ConsentPanelUI?)] = [:]

    /// Prompts currently on screen or waiting (all workspaces) — for tests and
    /// the debug state.
    var openCount: Int { active.count + queues.values.reduce(0) { $0 + $1.count } }
    var shownTitles: [String] { active.values.map(\.request.title) }

    /// The questions waiting on the user — on screen or queued behind
    /// another — for the decisions inbox. Notices and acknowledgements
    /// aren't decisions.
    var openQuestions: [Request] {
        (active.values.map(\.request) + queues.values.flatMap { $0.map(\.0) })
            .filter { !$0.isNotice && !$0.isAcknowledgement }
    }

    /// Answer one question by its id (the decisions inbox), on screen or
    /// still queued. False when it's no longer open.
    @discardableResult
    func answer(requestID: UUID, choice: Int) -> Bool {
        if let (slot, a) = active.first(where: { $0.value.request.id == requestID }) {
            guard choice >= 0, choice < a.request.choices.count else { return false }
            resolve(slot, requestID: requestID, choice: choice)
            return true
        }
        for (slot, q) in queues {
            guard let i = q.firstIndex(where: { $0.0.id == requestID }) else { continue }
            let (req, cont) = q[i]
            guard choice >= 0, choice < req.choices.count else { return false }
            var rest = q
            rest.remove(at: i)
            queues[slot] = rest.isEmpty ? nil : rest
            return cont.resume(choice)
        }
        return false
    }

    func present(profileID: UUID, title: String, message: String, choices: [String],
                 denyIndex: Int, style: NSAlert.Style, detailText: String?,
                 timeout: TimeInterval, isNotice: Bool = false, isAcknowledgement: Bool = false,
                 token: UUID? = nil, deadline: Date? = nil, claim: SurfaceClaim? = nil) async -> Int? {
        let req = Self.request(profileID: profileID, title: title, message: message, choices: choices,
                               denyIndex: denyIndex, style: style, detailText: detailText,
                               timeout: timeout, isNotice: isNotice, isAcknowledgement: isAcknowledgement,
                               token: token, deadline: deadline)
        return await withCheckedContinuation { cont in
            let reply = Reply(cont, claim: claim)
            armWatchdog(req, reply)
            enqueue(req, reply)
        }
    }

    /// `present` for callers off the main actor (the consent brokers): the
    /// caller's continuation lives off the main actor, so the deadline
    /// watchdog's answer reaches the caller — the agent's held request —
    /// even while the main thread is stalled. (`present` itself is
    /// main-actor: its epilogue would wait for the main thread.)
    nonisolated func presentOffMain(profileID: UUID, title: String, message: String, choices: [String],
                                    denyIndex: Int, style: NSAlert.Style, detailText: String?,
                                    timeout: TimeInterval, isNotice: Bool = false,
                                    isAcknowledgement: Bool = false,
                                    token: UUID? = nil, deadline: Date? = nil,
                                    claim: SurfaceClaim? = nil) async -> Int? {
        let req = Self.request(profileID: profileID, title: title, message: message, choices: choices,
                               denyIndex: denyIndex, style: style, detailText: detailText,
                               timeout: timeout, isNotice: isNotice, isAcknowledgement: isAcknowledgement,
                               token: token, deadline: deadline)
        return await withCheckedContinuation { cont in
            let reply = Reply(cont, claim: claim)
            // The deadline holds even when the main thread is wedged before
            // the panel could be put up, or the prompt waits in the queue.
            armWatchdog(req, reply)
            DispatchQueue.main.async {
                // Answered meanwhile (the main thread was wedged past the
                // deadline): nothing to show.
                guard !reply.isAnswered else { return }
                MainActor.assumeIsolated { self.enqueue(req, reply) }
            }
        }
    }

    /// The one deadline's backstop, off the main thread (wall clock): at the
    /// request's deadline the caller gets its deny — on screen, queued or
    /// not yet enqueued — then the panel/queue entry is tidied up once the
    /// main thread runs again.
    nonisolated private func armWatchdog(_ req: Request, _ reply: Reply) {
        guard !req.isNotice || req.deadline != nil else { return }
        let wait = max(0, req.effectiveDeadline().timeIntervalSinceNow)
        let pid = req.profileID
        let slot = Slot(req)
        let reqID = req.id
        DispatchQueue.global(qos: .userInitiated).asyncAfter(wallDeadline: .now() + wait) { [weak self] in
            guard !reply.isAnswered else { return }
            FileHandle.standardError.write(Data(
                "[consent] prompt for \(pid.uuidString.prefix(8)) timed out after \(Int(max(1, req.timeout)))s — denied\n".utf8))
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.expire(slot, requestID: reqID) }
            }
            // A responsive main thread resolves (and closes the panel) first;
            // the background answer is the backstop a quarter second later.
            DispatchQueue.global(qos: .userInitiated).asyncAfter(wallDeadline: .now() + 0.25) {
                if reply.resume(req.denyIndex) {
                    FileHandle.standardError.write(Data(
                        "[consent] main thread busy — prompt for \(pid.uuidString.prefix(8)) denied from the watchdog\n".utf8))
                }
            }
        }
    }

    /// The deadline passed: close the panel (deny), or drop the request from
    /// the queue (deny) if it never showed.
    private func expire(_ slot: Slot, requestID: UUID) {
        if let a = active[slot], a.request.id == requestID {
            resolve(slot, requestID: requestID, choice: nil)
            return
        }
        if var q = queues[slot], let i = q.firstIndex(where: { $0.0.id == requestID }) {
            let (req, reply) = q.remove(at: i)
            queues[slot] = q.isEmpty ? nil : q
            reply.resume(req.denyIndex)
        }
    }


    nonisolated private static func request(profileID: UUID, title: String, message: String,
                                            choices: [String], denyIndex: Int, style: NSAlert.Style,
                                            detailText: String?, timeout: TimeInterval,
                                            isNotice: Bool, isAcknowledgement: Bool = false,
                                            token: UUID?, deadline: Date? = nil) -> Request {
        var req = Request(profileID: profileID, title: title, message: message, choices: choices,
                          denyIndex: denyIndex, style: style, detailText: detailText, timeout: timeout)
        req.isNotice = isNotice
        req.isAcknowledgement = isAcknowledgement
        req.token = token
        // Fixed now, at the ask — not when the panel shows (see `deadline`).
        req.deadline = isNotice ? nil : (deadline ?? Date().addingTimeInterval(max(1, timeout)))
        return req
    }

    private func enqueue(_ req: Request, _ reply: Reply) {
        if let token = req.token, withdrawn.remove(token) != nil {
            reply.resume(req.denyIndex)
            return
        }
        queues[Slot(req), default: []].append((req, reply))
        pump(Slot(req))
    }

    /// Tokens withdrawn before their request arrived (the race's other
    /// surface answered first).
    private var withdrawn: Set<UUID> = []

    /// Take back the request presented with `token` — answered elsewhere
    /// first: its panel closes (or it leaves the queue) and its caller gets
    /// the deny index (ignored by a caller that already has its answer).
    func withdraw(token: UUID) {
        for (slot, a) in active where a.request.token == token {
            resolve(slot, requestID: a.request.id, choice: nil)
            return
        }
        for (slot, q) in queues {
            if let i = q.firstIndex(where: { $0.0.token == token }) {
                let (req, cont) = q[i]
                var rest = q
                rest.remove(at: i)
                queues[slot] = rest.isEmpty ? nil : rest
                cont.resume(req.denyIndex)
                return
            }
        }
        withdrawn.insert(token)
    }

    /// Answer the prompt on screen for `profileID` (tests / automation): its
    /// question, else its acknowledgement (`acknowledgement: true`: only that).
    @discardableResult
    func answer(profileID: UUID, choice: Int?, acknowledgement: Bool? = nil) -> Bool {
        let lanes = acknowledgement.map { [$0] } ?? [false, true]
        for ack in lanes {
            let slot = Slot(profileID, ack)
            guard let a = active[slot] else { continue }
            resolve(slot, requestID: a.request.id, choice: choice)
            return true
        }
        return false
    }

    private func pump(_ slot: Slot) {
        guard active[slot] == nil, var q = queues[slot], !q.isEmpty else { return }
        let (queued, cont) = q.removeFirst()
        var req = queued
        queues[slot] = q.isEmpty ? nil : q
        // Already answered (its deadline passed while it waited): next.
        if cont.isAnswered { pump(slot); return }
        // Its deadline is up, its watchdog not run yet (questions asked
        // together share a deadline: the first one's expiry pumps the next
        // at the same instant). Deny without a panel: one built now would
        // answer itself from its first tick, before it's on record here, and
        // stay on screen at "0 s" for good — a stack of them, one per package.
        if !req.isNotice, req.effectiveDeadline() <= Date() {
            cont.resume(req.denyIndex)
            pump(slot)
            return
        }
        if req.deadline == nil {
            // A notice: its (display-only) time runs from when it shows.
            req.deadline = Date().addingTimeInterval(max(1, req.timeout))
            armWatchdog(req, cont)
        }
        // A question keeps the deadline fixed when it was asked — the
        // panel, the watchdog (armed then) and the held request share it.
        // The panels already up (every workspace's): the new one goes clear
        // of them, and an OK yields to a question.
        req.onScreen = active.values.compactMap { $0.ui?.shownPanel }
        active[slot] = (req, cont, nil)
        let ui = makeUI(req) { [weak self] choice in
            self?.resolve(slot, requestID: req.id, choice: choice)
        }
        // Answered while being built: nothing will close it but this.
        if active[slot]?.request.id == req.id { active[slot]?.ui = ui } else { ui?.dismiss() }
    }

    private func resolve(_ slot: Slot, requestID: UUID, choice: Int?) {
        guard let a = active[slot], a.request.id == requestID else { return }
        active[slot] = nil
        a.ui?.dismiss()
        a.cont.resume(choice.map { $0 >= 0 && $0 < a.request.choices.count ? $0 : a.request.denyIndex }
                      ?? a.request.denyIndex)
        pump(slot)
    }
}

@MainActor
protocol ConsentPanelUI: AnyObject {
    func dismiss()
    /// Where the panel is on screen (nil: no window — stubs).
    var shownPanel: ConsentPanelPlacement.Shown? { get }
}

extension ConsentPanelUI {
    var shownPanel: ConsentPanelPlacement.Shown? { nil }
}

/// Where a consent panel goes, given the ones already up. Each centred on
/// the key window, an OK opening while a question of the same workspace was
/// up (a Depi sign-in failure during a credential consent) landed 36 pt off
/// it, on top and key: it covered the question's text and buttons, and a
/// time-limited question could run out unseen — to Don't allow.
enum ConsentPanelPlacement {
    struct Shown: Equatable {
        var frame: NSRect
        var windowNumber: Int
        /// A question (anything but an OK acknowledgement): what an OK
        /// yields to.
        var isQuestion: Bool
    }

    static let gap: CGFloat = 12

    /// The origin for a panel of `size`: centred on `anchor` when that's
    /// clear of `avoiding`; else beside one of them (right, left, below,
    /// above) — the first spot inside `visible` that overlaps none; else,
    /// with no room for that, the spot overlapping them least.
    static func origin(size: NSSize, anchor: NSRect, visible: NSRect, avoiding: [NSRect]) -> NSPoint {
        func clamp(_ p: NSPoint) -> NSPoint {
            NSPoint(x: min(max(p.x, visible.minX), visible.maxX - size.width),
                    y: min(max(p.y, visible.minY), visible.maxY - size.height))
        }
        func overlap(_ p: NSPoint) -> CGFloat {
            let r = NSRect(origin: p, size: size)
            return avoiding.reduce(0) { acc, o in
                let i = r.intersection(o)
                return acc + (i.isNull ? 0 : i.width * i.height)
            }
        }
        let centred = clamp(NSPoint(x: anchor.midX - size.width / 2, y: anchor.midY - size.height / 2))
        if overlap(centred) == 0 { return centred }
        var candidates: [NSPoint] = []
        for o in avoiding {
            let midY = o.midY - size.height / 2, midX = o.midX - size.width / 2
            candidates += [NSPoint(x: o.maxX + gap, y: midY), NSPoint(x: o.minX - gap - size.width, y: midY),
                           NSPoint(x: midX, y: o.minY - gap - size.height), NSPoint(x: midX, y: o.maxY + gap)]
        }
        // Kept on screen: a spot the screen's edge pushes back may still be
        // clear of the others.
        let onScreen = candidates.map(clamp)
        if let clear = onScreen.first(where: { overlap($0) == 0 }) { return clear }
        return ([centred] + onScreen).min { overlap($0) < overlap($1) } ?? centred
    }

    /// An OK shown while a question is up stays behind it and doesn't take
    /// the keyboard (a Return meant for the question would dismiss the OK).
    static func yields(isQuestion: Bool, to shown: [Shown]) -> Shown? {
        isQuestion ? nil : shown.first(where: \.isQuestion)
    }
}

/// One floating, non-modal consent panel with a live countdown.
///
/// Sized to its content, never past ~80 % of the screen's visible height: the
/// title, countdown and buttons always show in full, and the long parts — the
/// message (which carries the guarded operation: a full path, an AWS action, a
/// whole SQL statement) and the flagged/detail text — get scroll views that
/// shrink to fit. Buttons sit in one row when they fit, else stack full-width
/// (wrapping a label that is wider than the panel).
@MainActor
final class ConsentPanelWindow: NSObject, ConsentPanelUI, NSWindowDelegate {
    let panel: NSPanel
    /// The choice buttons, by choice index (tests).
    private(set) var buttons: [NSButton] = []
    /// True when the buttons are stacked vertically (tests).
    private(set) var buttonsStacked = false
    private let answer: (Int?) -> Void
    private var answered = false
    private var timer: Timer?
    private var activity: NSObjectProtocol?
    private let countdown = NSTextField(labelWithString: "")
    private let deadline: Date
    private let req: Request

    /// Layout constants.
    static let inset: CGFloat = 16
    static let iconColumn: CGFloat = 28 + 12
    static let spacing: CGFloat = 8
    static let buttonSpacing: CGFloat = 8
    static let regularTextWidth: CGFloat = 460
    static let wideTextWidth: CGFloat = 560
    static let heightFraction: CGFloat = 0.8

    /// `show: false` builds and lays out the panel without putting it on
    /// screen (tests, offscreen shots); `screenFrame` overrides the visible
    /// frame the panel must fit in.
    init(request req: Request, answer: @escaping (Int?) -> Void,
         show: Bool = true, screenFrame: NSRect? = nil) {
        self.answer = answer
        self.req = req
        // The presenter's deadline (shared with its watchdog); a panel built
        // outside the presenter (tests, shots) starts its own.
        self.deadline = req.deadline ?? Date().addingTimeInterval(req.timeout)
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 480, height: 200),
                        styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        panel.title = NSLocalizedString("Bromure — approval needed", comment: "Consent panel window title")
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.delegate = self

        // The window that asked: the key window, else the main one — never
        // a consent panel already up (its screen and centre both).
        let panels = Set(req.onScreen.map(\.windowNumber))
        let anchorWindow = (show ? [NSApp.keyWindow, NSApp.mainWindow] : []).compactMap { $0 }
            .first { !panels.contains($0.windowNumber) }
        let visible = screenFrame
            ?? (anchorWindow?.screen ?? NSScreen.main)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1366, height: 768)

        let message = req.message.trimmingCharacters(in: .whitespacesAndNewlines)
        let detail = (req.detailText?.isEmpty == false) ? req.detailText : nil
        let longContent = message.count > 280 || (detail?.count ?? 0) > 280
            || message.split(separator: "\n").contains { $0.count > 70 }
        let textW = min(longContent ? Self.wideTextWidth : Self.regularTextWidth,
                        max(300, visible.width - 2 * Self.inset - Self.iconColumn - 80))

        let icon = NSImageView(image: NSImage(systemSymbolName: req.style == .critical
                                                ? "exclamationmark.octagon.fill" : "lock.shield",
                                              accessibilityDescription: nil) ?? NSImage())
        icon.symbolConfiguration = .init(pointSize: 28, weight: .regular)
        icon.contentTintColor = req.style == .informational ? .controlAccentColor : .systemOrange
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.setContentHuggingPriority(.required, for: .horizontal)

        let title = NSTextField(wrappingLabelWithString: req.title)
        title.font = .boldSystemFont(ofSize: NSFont.systemFontSize + 1)
        title.preferredMaxLayoutWidth = textW
        title.translatesAutoresizingMaskIntoConstraints = false

        countdown.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        countdown.textColor = .secondaryLabelColor
        countdown.lineBreakMode = .byTruncatingTail
        countdown.translatesAutoresizingMaskIntoConstraints = false
        // The real remaining time from the first frame (it used to be blank
        // for the first second, then a tick-late number).
        if !req.isNotice {
            countdown.stringValue = Self.countdownLine(
                secondsLeft: Self.secondsLeft(until: deadline), request: req)
        }

        // Buttons: one row if they fit, else a full-width stack (index 0 on
        // top, like NSAlert), wrapping any label wider than the panel.
        var made: [NSButton] = []
        for (i, label) in req.choices.enumerated() {
            let b = NSButton(title: label, target: self, action: #selector(choose(_:)))
            b.tag = i
            b.bezelStyle = .rounded
            if i == 0 { b.keyEquivalent = "\r" }
            if i == req.denyIndex { b.keyEquivalent = "\u{1b}" }
            b.translatesAutoresizingMaskIntoConstraints = false
            made.append(b)
        }
        buttons = made
        let rowWidth = made.reduce(0) { $0 + $1.fittingSize.width }
            + Self.buttonSpacing * CGFloat(max(0, made.count - 1))
        buttonsStacked = rowWidth > textW
        let buttonBox = NSStackView()
        buttonBox.translatesAutoresizingMaskIntoConstraints = false
        if buttonsStacked {
            buttonBox.orientation = .vertical
            buttonBox.alignment = .leading
            buttonBox.spacing = 6
            for b in made {
                let natural = b.fittingSize.width
                buttonBox.addArrangedSubview(b)
                b.widthAnchor.constraint(equalToConstant: textW).isActive = true
                if natural > textW {
                    b.bezelStyle = .flexiblePush
                    b.usesSingleLineMode = false
                    b.lineBreakMode = .byWordWrapping
                    b.cell?.wraps = true
                    b.cell?.truncatesLastVisibleLine = false
                    let h = b.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: textW, height: 10_000)).height ?? 32
                    b.heightAnchor.constraint(equalToConstant: ceil(max(h + 6, 28))).isActive = true
                }
            }
        } else {
            buttonBox.orientation = .horizontal
            buttonBox.alignment = .centerY
            buttonBox.spacing = Self.buttonSpacing
            let spacer = NSView()
            spacer.setContentHuggingPriority(.init(1), for: .horizontal)
            buttonBox.addArrangedSubview(spacer)
            for b in made.reversed() { buttonBox.addArrangedSubview(b) }   // index 0 rightmost
        }

        // Scrollable sections, measured at the column width.
        var messageView = message.isEmpty ? nil
            : Self.textSection(message, width: textW, monospaced: false, bordered: false)
        let detailView = detail.map { Self.textSection($0, width: textW, monospaced: true, bordered: true) }

        // Heights: everything but the scroll sections is fixed; those split
        // what's left under the cap (detail capped at a comfortable size
        // first, the message gets the rest, each keeps a readable minimum).
        let titleH = ceil(title.fittingSize.height)
        let countdownH = req.isNotice ? 0 : ceil(countdown.fittingSize.height + 2)
        buttonBox.layoutSubtreeIfNeeded()
        let buttonsH = ceil(buttonBox.fittingSize.height)
        let rows = 2 + (messageView == nil ? 0 : 1) + (detailView == nil ? 0 : 1) + (req.isNotice ? 0 : 1)
        let fixed = 2 * Self.inset + titleH + countdownH + buttonsH + Self.spacing * CGFloat(rows - 1)
        let titleBar = panel.frame.height - panel.contentRect(forFrameRect: panel.frame).height
        let maxContentH = floor(visible.height * Self.heightFraction) - titleBar
        var avail = max(0, maxContentH - fixed)
        var detailH: CGFloat = 0, messageH: CGFloat = 0
        if let d = detailView {
            let want = min(d.natural, messageView == nil ? avail : max(260, avail * 0.6))
            detailH = max(min(want, avail), min(d.natural, 80))
            avail -= detailH
        }
        if let m = messageView {
            messageH = max(min(m.natural, avail), min(m.natural, 60))
            if m.natural > messageH + 0.5 {
                // Clipped: frame it so it reads as a scrollable box, not as
                // text cut off mid-line.
                messageView = Self.textSection(message, width: textW, monospaced: false, bordered: true)
            }
        }

        var column: [NSView] = [title]
        var messageHeight: NSLayoutConstraint?, detailHeight: NSLayoutConstraint?
        if let m = messageView {
            messageHeight = m.scroll.heightAnchor.constraint(equalToConstant: messageH)
            messageHeight?.isActive = true
            m.scroll.hasVerticalScroller = m.natural > messageH + 0.5
            column.append(m.scroll)
        }
        if let d = detailView {
            detailHeight = d.scroll.heightAnchor.constraint(equalToConstant: detailH)
            detailHeight?.isActive = true
            column.append(d.scroll)
        }
        if !req.isNotice { column.append(countdown) }
        column.append(buttonBox)

        let text = NSStackView(views: column)
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = Self.spacing
        text.translatesAutoresizingMaskIntoConstraints = false
        for v in column { v.widthAnchor.constraint(equalToConstant: textW).isActive = true }

        // Explicit margins: a top-aligned horizontal NSStackView doesn't
        // hold its bottom edge inset, so the buttons sat flush against the
        // panel's bottom edge.
        let content = NSView()
        content.addSubview(icon)
        content.addSubview(text)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: Self.inset),
            icon.topAnchor.constraint(equalTo: content.topAnchor, constant: Self.inset),
            icon.widthAnchor.constraint(equalToConstant: 28),
            icon.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -Self.inset),
            text.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 12),
            text.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -Self.inset),
            text.topAnchor.constraint(equalTo: content.topAnchor, constant: Self.inset),
            text.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -Self.inset),
        ])
        panel.contentView = content
        if !req.isNotice {
            countdown.stringValue = Self.countdownLine(secondsLeft: Self.secondsLeft(until: deadline), request: req)
        }
        content.layoutSubtreeIfNeeded()
        var size = content.fittingSize
        // The estimate above can run a few points over (a wrapped title or
        // countdown): take the overrun out of the scroll sections — never
        // clip the panel, which cut off the bottom margin under the buttons.
        var over = size.height - maxContentH
        for c in [detailHeight, messageHeight].compactMap({ $0 }) where over > 0 {
            let cut = min(over, max(0, c.constant - 40))
            c.constant -= cut
            over -= cut
        }
        if size.height > maxContentH {
            content.layoutSubtreeIfNeeded()
            size = content.fittingSize
        }
        panel.setContentSize(size)
        panel.contentMinSize = size
        panel.contentMaxSize = size
        content.layoutSubtreeIfNeeded()
        for section in [messageView?.scroll, detailView?.scroll].compactMap({ $0 }) {
            section.contentView.scroll(to: .zero)   // start at the top
            section.reflectScrolledClipView(section.contentView)
        }

        // Centred on the window that asked (the key window — not another
        // consent panel), else the screen; clear of the consent panels
        // already up; always inside the visible frame.
        let f = panel.frame
        let shown = req.onScreen
        let anchor = anchorWindow?.frame ?? visible
        panel.setFrameOrigin(ConsentPanelPlacement.origin(
            size: f.size, anchor: anchor, visible: visible, avoiding: shown.map(\.frame)))

        guard show else { return }
        if !req.isNotice {
            // In the common run-loop modes (a default-mode timer stops while
            // a menu is open or the mouse tracks) and with no slack; and the
            // app is held out of App Nap while the panel is up — a panel
            // over a background app saw its seconds stretch (14 → 8 in
            // ~20 s) and its deadline slip by minutes.
            let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            t.tolerance = 0.05
            RunLoop.main.add(t, forMode: .common)
            timer = t
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                reason: "Bromure approval countdown")
        }
        if let question = ConsentPanelPlacement.yields(isQuestion: !req.isAcknowledgement, to: shown) {
            // Behind the question, which keeps the keyboard.
            panel.order(.below, relativeTo: question.windowNumber)
            return
        }
        panel.orderFrontRegardless()
        panel.makeKey()
        NSApp.requestUserAttention(.criticalRequest)
    }

    var shownPanel: ConsentPanelPlacement.Shown? {
        panel.isVisible
            ? .init(frame: panel.frame, windowNumber: panel.windowNumber, isQuestion: !req.isAcknowledgement) : nil
    }

    /// A read-only, selectable text block in a scroll view, with its natural
    /// (unscrolled) height at `width`.
    private static func textSection(_ string: String, width: CGFloat, monospaced: Bool,
                                    bordered: Bool) -> (scroll: NSScrollView, natural: CGFloat) {
        let border: NSBorderType = bordered ? .bezelBorder : .noBorder
        let contentW = NSScrollView.contentSize(
            forFrameSize: NSSize(width: width, height: 100), horizontalScrollerClass: nil,
            verticalScrollerClass: NSScroller.self, borderType: border, controlSize: .regular,
            scrollerStyle: NSScroller.preferredScrollerStyle).width
        let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: contentW, height: 10))
        tv.isEditable = false
        tv.isSelectable = true
        tv.isRichText = false
        tv.font = monospaced ? .monospacedSystemFont(ofSize: 11, weight: .regular)
                             : .systemFont(ofSize: NSFont.smallSystemFontSize + 1)
        tv.textColor = .labelColor
        tv.drawsBackground = bordered
        if bordered { tv.backgroundColor = .textBackgroundColor }
        tv.textContainerInset = bordered ? NSSize(width: 2, height: 4) : .zero
        tv.textContainer?.lineFragmentPadding = bordered ? 4 : 0
        tv.textContainer?.widthTracksTextView = true
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.string = string
        var textH: CGFloat = 16
        if let lm = tv.layoutManager, let tc = tv.textContainer {
            lm.ensureLayout(for: tc)
            textH = ceil(lm.usedRect(for: tc).height + 2 * tv.textContainerInset.height)
        }
        tv.frame.size.height = textH
        let scroll = NSScrollView()
        scroll.documentView = tv
        scroll.borderType = border
        scroll.drawsBackground = bordered
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let frameH = NSScrollView.frameSize(
            forContentSize: NSSize(width: contentW, height: textH), horizontalScrollerClass: nil,
            verticalScrollerClass: NSScroller.self, borderType: border, controlSize: .regular,
            scrollerStyle: NSScroller.preferredScrollerStyle).height
        return (scroll, ceil(frameH))
    }

    /// Whole seconds left before `deadline`, from the wall clock (never a
    /// count of ticks: a late tick can't stretch the countdown).
    nonisolated static func secondsLeft(until deadline: Date, now: Date = Date()) -> Int {
        max(0, Int(deadline.timeIntervalSince(now).rounded(.up)))
    }

    /// The countdown line, refreshed each second; at zero the panel answers
    /// "Don't allow" itself (the presenter's own deadline is the backstop).
    func tick(now: Date = Date()) {
        let left = Self.secondsLeft(until: deadline, now: now)
        countdown.stringValue = Self.countdownLine(secondsLeft: left, request: req)
        if left == 0, !req.isNotice { finish(nil) }
    }

    /// The countdown in the words of the button it stands for: "No answer
    /// within 9 s means “Block this request”." — never a fixed "Don't
    /// allow" next to buttons that say something else.
    nonisolated static func countdownLine(secondsLeft left: Int, request req: ConsentPanelPresenter.Request) -> String {
        let deny = req.choices.indices.contains(req.denyIndex) ? req.choices[req.denyIndex] : ""
        guard !deny.isEmpty else {
            return String(format: NSLocalizedString(
                "No answer within %d s counts as Don't allow.",
                comment: "Consent panel countdown: seconds left before the prompt auto-denies"), left)
        }
        return String(format: NSLocalizedString(
            "No answer within %1$d s means “%2$@”.",
            comment: "Consent panel countdown: seconds left, then the deny button's own label (e.g. “Block this request”) — what no answer amounts to"),
                      left, deny)
    }

    /// The countdown line as shown (tests).
    var countdownText: String { countdown.stringValue }

    @objc private func choose(_ sender: NSButton) {
        finish(sender.tag)
    }

    nonisolated func windowWillClose(_ notification: Notification) {
        MainActor.assumeIsolated { finish(nil) }
    }

    private func finish(_ choice: Int?) {
        guard !answered else { return }
        answered = true
        answer(choice)
    }

    func dismiss() {
        answered = true
        timer?.invalidate()
        timer = nil
        if let a = activity { ProcessInfo.processInfo.endActivity(a); activity = nil }
        panel.delegate = nil
        panel.orderOut(nil)
        panel.close()
    }
}

extension ConsentPanelWindow {
    typealias Request = ConsentPanelPresenter.Request
}
