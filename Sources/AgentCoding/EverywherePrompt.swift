import AppKit
import Foundation

/// A question the server asks on EVERY surface at once: this Mac's own
/// non-modal panel and every connected client (the Mac remote mirror, the
/// web/Electron client, iOS — all read `/state.pendingPrompts`). The first
/// answer wins; the other surfaces are withdrawn: the panel closes, and the
/// prompt leaves `/state`, which every client takes as "answered elsewhere"
/// and dismisses its own copy.
///
/// It never blocks the main thread (the old compromise and watchdog alerts
/// were `NSAlert.runModal()` inside a main-actor Task: the modal held every
/// main-queue job, so `/state` stopped answering, no client could see or
/// answer the prompt, and the whole app looked frozen). It also never routes
/// to one surface only: a prompt raised while no client was connected stays
/// in `/state` for one that attaches later.
@MainActor
enum EverywherePrompt {
    /// "No deadline" for the local panel: a question about a paused or
    /// quarantined VM waits for its owner, as the old local alert did.
    static let untilAnswered: TimeInterval = 7 * 24 * 3600

    /// Whether this process can put a panel on screen (false for the headless
    /// login agent). Set once by the app delegate.
    static var hasLocalSurface = true

    /// Key for the panel queue when the question isn't about one workspace.
    private static let appKey = UUID(uuidString: "00000000-0000-0000-0000-00000000B0B0")!

    /// Ask `buttons` everywhere; returns the chosen index, or `fallback` when
    /// nobody answered (no surface at all, the local panel was closed, the
    /// timeout). `localOnlyButtons` are appended on this Mac's panel only
    /// (an action that needs this Mac, such as a folder picker): their indexes
    /// follow `buttons`'. Cancelling the asking task withdraws the question
    /// everywhere (it then returns `fallback`). `remoteTimeout` applies when there is no local
    /// surface (the headless agent): the clients are the only ones asked.
    static func ask(profileID: UUID?, title: String, message: String, buttons: [String],
                    localOnlyButtons: [String] = [], fallback: Int,
                    remoteTimeout: TimeInterval = 180,
                    style: NSAlert.Style = .warning,
                    acknowledgement: Bool = false) async -> Int {
        guard hasLocalSurface else {
            return await PendingPromptBroker.shared.askAsync(
                profileID: profileID, title: title, message: message,
                buttons: buttons, fallback: fallback, timeout: remoteTimeout)
        }
        let key = profileID ?? appKey
        let all = buttons + localOnlyButtons
        let token = UUID()
        // The asker's cancellation (the question was settled some other way)
        // takes it back everywhere: the remote side sees the cancellation,
        // the panel is withdrawn by its token.
        let idx = await withTaskCancellationHandler { await ConsentPrompt.race(
            token: token,
            remote: { claim in
                await PendingPromptBroker.shared.answerAsync(
                    profileID: profileID, title: title, message: message,
                    buttons: buttons, fallback: fallback,
                    timeout: untilAnswered, holdWithoutListener: true, claim: claim)
            },
            local: { token, claim in
                await ConsentPanelPresenter.shared.presentOffMain(
                    profileID: key, title: title, message: message, choices: all,
                    denyIndex: fallback, style: style, detailText: nil,
                    timeout: untilAnswered, isNotice: true,
                    isAcknowledgement: acknowledgement, token: token, claim: claim)
            }) } onCancel: { ConsentPrompt.withdrawLocal(token: token) }
        guard let idx, idx >= 0, idx < all.count else { return fallback }
        return idx
    }

    /// A one-button acknowledgement on every surface; returns when it's
    /// acknowledged somewhere (or dropped). Fire-and-forget callers wrap it
    /// in a Task. Shown in the workspace's acknowledgement lane: a question
    /// asked after it (a retried wipe, an upgrade) shows at once beside it
    /// instead of waiting for its OK.
    static func notice(profileID: UUID?, title: String, message: String) async {
        _ = await ask(profileID: profileID, title: title, message: message,
                      buttons: [NSLocalizedString("OK", comment: "")], fallback: 0, remoteTimeout: 120,
                      acknowledgement: true)
    }
}
