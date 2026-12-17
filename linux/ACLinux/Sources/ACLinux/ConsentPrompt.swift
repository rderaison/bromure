import Foundation
import NIOConcurrencyHelpers

/// Where a MITM consent prompt (credential use, guardrail write, supply-chain
/// bypass, prompt injection) is asked on a Linux server (macOS:
/// Mitm/ConsentPrompt.swift, which also has a local panel). A server has no
/// screen: the question goes to the fat client (PendingPromptBroker, what
/// its mirror shows), or else to the user's terminal when a CLI/SSH session
/// is attached to the workspace (RemoteConsent's terminal route: the
/// daemon's interactive exec, ConsentPump). With neither, the question
/// waits in `/state` for a client that attaches before its deadline; no
/// answer by then means no, as when a macOS panel times out. Returns the
/// chosen index, or nil for deny / timeout.
// @port-skip linux-only: ConsentPrompt.swift is AppKit (its local panel); the routing below is the same
enum ConsentPrompt {
    /// macOS's NSAlert.Style, for the callers' `style:`; nothing is drawn here.
    enum Style { case informational, warning, critical }

    // @port ConsentPrompt.static var defaultTimeout h=0683ea023b0780a9 @9b4bd329
    static var defaultTimeout: TimeInterval {
        let v = UserDefaults.standard.double(forKey: "consent.timeoutSeconds")
        return v >= 10 ? v : 120
    }

    // partial: one surface per question (the clients or the terminal, never both), so no race and no SurfaceClaim: the broker keeps the first client's answer
    // @port ConsentPrompt.static choose(profileID: UUID, title: String, message: String, choices: [String], denyIndex: Int, style: NSAlert.Style, detailText: String?, timeout: TimeInterval, token: UUID) h=6a31f87f31c92636 @c60abd713
    static func choose(profileID: UUID, title: String, message: String,
                       choices: [String], denyIndex: Int,
                       style: Style = .informational,
                       detailText: String? = nil,
                       timeout: TimeInterval = ConsentPrompt.defaultTimeout,
                       token: UUID = UUID()) async -> Int? {
        if let hook = chooseForTesting.withLockedValue({ $0 }) { return await hook(profileID) }
        let timeout = timeoutForTesting.withLockedValue { $0[profileID] } ?? timeout
        let deadline = Date().addingTimeInterval(max(1, timeout))
        let body = detailText.map { message + "\n\n" + String($0.prefix(1500)) } ?? message
        let idx: Int?
        switch RemoteConsent.route(for: profileID) {
        case .fatClient, .localAlert:
            // Every client, connected now or attaching before the deadline
            // (one that leaves doesn't end the question).
            if !PendingPromptBroker.hasLiveListener() {
                FileHandle.standardError.write(Data("bromure-ac daemon: consent '\(title)': no fat client or terminal attached to answer it; denied unless one does within \(Int(max(1, timeout))) s\n".utf8))
            }
            idx = await PendingPromptBroker.shared.answerAsync(
                profileID: profileID, title: title, message: body,
                buttons: choices, fallback: denyIndex,
                timeout: max(1, deadline.timeIntervalSinceNow),
                holdWithoutListener: true)
        case .terminalPump:
            idx = await Task.detached {
                RemoteConsent.choose(profileID: profileID, title: title, message: body,
                                     choices: choices,
                                     timeoutSeconds: max(1, deadline.timeIntervalSinceNow),
                                     token: token)
            }.value
        }
        return idx == nil || idx == denyIndex ? nil : idx
    }

    /// Tests: the answer, by workspace (nil: asked as above).
    static let chooseForTesting = NIOLockedValueBox<(@Sendable (UUID) async -> Int?)?>(nil)

    /// Tests: how long a question of a workspace's waits (nil: as asked).
    static let timeoutForTesting = NIOLockedValueBox<[UUID: TimeInterval]>([:])

    /// A one-button notice (nothing to decide), on every client, connected
    /// now or within its 10 minutes; a headless terminal session gets none
    /// (the caller logs it), and there's no local panel to show it in.
    // partial: clients only (no local panel)
    // @port ConsentPrompt.static notice(profileID: UUID, title: String, message: String) h=046718525b9e20c0 @c60abd713
    static func notice(profileID: UUID, title: String, message: String) {
        if case .terminalPump = RemoteConsent.route(for: profileID) { return }
        Task { @MainActor in
            _ = await PendingPromptBroker.shared.answerAsync(
                profileID: profileID, title: title, message: message,
                buttons: [NSLocalizedString("OK", comment: "")],
                fallback: 0, timeout: 600, holdWithoutListener: true)
        }
    }

    /// There is no local panel to take back.
    // partial: no-op (no local panel)
    // @port ConsentPrompt.static withdrawLocal(token: UUID) h=66e8c5d1392066e0 @9b4bd329
    static func withdrawLocal(token: UUID) {}
}
