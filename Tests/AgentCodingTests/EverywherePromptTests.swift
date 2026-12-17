import Foundation
import Testing
@testable import bromure_ac

/// Alerts asked on every surface (EverywherePrompt, and the MITM consent's
/// local route): this Mac's panel and `/state.pendingPrompts` (every client)
/// at once, whether or not a client is connected; the first answer wins and
/// the question leaves every other surface. In ConsentPromptTests' suite
/// (serialized): both drive the process-wide panel presenter.
extension ConsentPromptTests {

    private final class Stub: ConsentPanelUI { func dismiss() {} }

    /// Panels without windows; `shown` gets each request put on screen.
    private func stubPanels(_ shown: @escaping (ConsentPanelPresenter.Request) -> Void = { _ in }) {
        ConsentPanelPresenter.shared.makeUI = { req, _ in shown(req); return Stub() }
    }

    private func until(_ ok: () -> Bool) async {
        for _ in 0..<500 where !ok() { try? await Task.sleep(nanoseconds: 10_000_000) }
    }

    private func pending(_ title: String) -> [String: Any]? {
        PendingPromptBroker.shared.pendingList().first { $0["title"] as? String == title }
    }

    @Test("Asked with no client connected: on this Mac's panel AND in /state for a client that attaches later; a client's answer wins and the panel goes")
    func clientAnswerWins() async {
        stubPanels()
        PendingPromptBroker.resetFatClientContact()   // nobody connected
        EverywherePrompt.hasLocalSurface = true
        let pid = UUID()
        let title = "everywhere-\(pid)"
        let asked = Task { @MainActor in
            await EverywherePrompt.ask(profileID: pid, title: title, message: "m",
                                       buttons: ["Shut down", "Block", "Allow"],
                                       localOnlyButtons: ["Save"], fallback: 0)
        }
        let p = ConsentPanelPresenter.shared
        await until { pending(title) != nil && p.shownTitles.contains(title) }
        #expect(p.shownTitles.contains(title))
        let entry = pending(title)
        // Clients get the shared buttons only: the folder picker is this Mac's.
        #expect(entry?["buttons"] as? [String] == ["Shut down", "Block", "Allow"])
        // A client (any of them) answers.
        let id = entry?["id"] as? String ?? ""
        #expect(PendingPromptBroker.shared.answer(id: id, choice: 2))
        #expect(await asked.value == 2)
        await until { !p.shownTitles.contains(title) }
        #expect(!p.shownTitles.contains(title))     // the panel was withdrawn
        #expect(pending(title) == nil)              // gone from /state: every client dismisses
    }

    @Test("A client's earlier denial wins over a later Allow on this Mac clicked before the asker polled")
    func earlierClientDenialWins() async {
        stubPanels()
        PendingPromptBroker.resetFatClientContact()
        EverywherePrompt.hasLocalSurface = true
        let pid = UUID()
        let title = "everywhere-order-\(pid)"
        let asked = Task { @MainActor in
            await EverywherePrompt.ask(profileID: pid, title: title, message: "m",
                                       buttons: ["Shut down", "Block", "Allow"], fallback: 0)
        }
        let p = ConsentPanelPresenter.shared
        await until { pending(title) != nil && p.shownTitles.contains(title) }
        let id = pending(title)?["id"] as? String ?? ""
        // In one main-actor turn, inside the broker's 100 ms poll: the client
        // blocks, then the local user clicks Allow.
        #expect(PendingPromptBroker.shared.answer(id: id, choice: 1))
        #expect(p.answer(profileID: pid, choice: 2))
        #expect(await asked.value == 1)
        #expect(pending(title) == nil)
    }

    /// Finding (CWE-362): the panel's answer took the shared claim only
    /// when the race's task got round to it, so a client's Allow arriving in
    /// that gap won over the Block the Mac user had already clicked.
    @Test("A denial clicked on this Mac before a client's approval arrives is the answer")
    func earlierLocalDenialWins() async {
        stubPanels()
        PendingPromptBroker.resetFatClientContact()
        EverywherePrompt.hasLocalSurface = true
        let pid = UUID()
        let title = "everywhere-local-first-\(pid)"
        let asked = Task { @MainActor in
            await EverywherePrompt.ask(profileID: pid, title: title, message: "m",
                                       buttons: ["Shut down", "Block", "Allow"], fallback: 0)
        }
        let p = ConsentPanelPresenter.shared
        await until { pending(title) != nil && p.shownTitles.contains(title) }
        let id = pending(title)?["id"] as? String ?? ""
        // In one main-actor turn, before the race's task sees the panel's
        // answer: this Mac blocks, then the client's Allow comes in.
        #expect(p.answer(profileID: pid, choice: 1))
        #expect(!PendingPromptBroker.shared.answer(id: id, choice: 2))
        #expect(await asked.value == 1)
        await until { pending(title) == nil }
        #expect(pending(title) == nil)
    }

    @Test("The panel takes the shared decision as it accepts a click, before any task runs")
    func panelClaimsAtOnce() async {
        stubPanels()
        let p = ConsentPanelPresenter.shared
        let pid = UUID()
        let title = "claim-at-click-\(pid)"
        let claim = SurfaceClaim()
        let asked = Task { @MainActor in
            await p.present(profileID: pid, title: title, message: "", choices: ["Block", "Allow"],
                            denyIndex: 0, style: .warning, detailText: nil, timeout: 30, claim: claim)
        }
        await until { p.shownTitles.contains(title) }
        #expect(claim.winner == nil)
        #expect(p.answer(profileID: pid, choice: 0))
        // Same main-actor turn: the asker hasn't run, the click already won.
        #expect(claim.winner?.remote == false && claim.winner?.choice == 0)
        #expect(!claim.take(remote: true, choice: 1))
        #expect(await asked.value == 0)
    }

    @Test("A client answering after this Mac decided is told the prompt is no longer open")
    func lateClientAnswerRefused() async {
        let claim = SurfaceClaim()
        let asked = Task { @MainActor in
            await PendingPromptBroker.shared.answerAsync(
                profileID: nil, title: "claimed-\(UUID())", message: "", buttons: ["No", "Yes"],
                fallback: 0, timeout: 5, holdWithoutListener: true, claim: claim)
        }
        await until { PendingPromptBroker.shared.pendingList().contains { ($0["title"] as? String)?.hasPrefix("claimed-") == true } }
        let id = PendingPromptBroker.shared.pendingList()
            .first { ($0["title"] as? String)?.hasPrefix("claimed-") == true }?["id"] as? String ?? ""
        #expect(claim.take(remote: false, choice: 0))          // this Mac answered
        #expect(!PendingPromptBroker.shared.answer(id: id, choice: 1))
        asked.cancel()
        #expect(await asked.value == nil)
        #expect(claim.winner?.remote == false && claim.winner?.choice == 0)
    }

    @Test("Answered on this Mac: the prompt leaves /state, so every client takes its copy down")
    func localAnswerWins() async {
        stubPanels()
        PendingPromptBroker.resetFatClientContact()
        EverywherePrompt.hasLocalSurface = true
        let pid = UUID()
        let title = "everywhere-local-\(pid)"
        let asked = Task { @MainActor in
            await EverywherePrompt.ask(profileID: pid, title: title, message: "",
                                       buttons: ["Shut down", "Block", "Allow"],
                                       localOnlyButtons: ["Save"], fallback: 0)
        }
        let p = ConsentPanelPresenter.shared
        await until { pending(title) != nil && p.shownTitles.contains(title) }
        // The local-only button: index 3.
        #expect(p.answer(profileID: pid, choice: 3))
        #expect(await asked.value == 3)
        await until { pending(title) == nil }
        #expect(pending(title) == nil)
    }

    @Test("Cancelling the asker withdraws the question everywhere; it answers its fallback")
    func cancelWithdraws() async {
        stubPanels()
        PendingPromptBroker.resetFatClientContact()
        EverywherePrompt.hasLocalSurface = true
        let pid = UUID()
        let title = "everywhere-cancel-\(pid)"
        let asked = Task { @MainActor in
            await EverywherePrompt.ask(profileID: pid, title: title, message: "",
                                       buttons: ["Wipe", "Cancel"], fallback: 1)
        }
        let p = ConsentPanelPresenter.shared
        await until { pending(title) != nil && p.shownTitles.contains(title) }
        asked.cancel()
        #expect(await asked.value == 1)
        await until { pending(title) == nil && !p.shownTitles.contains(title) }
        #expect(pending(title) == nil)
        #expect(!p.shownTitles.contains(title))
    }

    @Test("No screen here (the headless agent) and no client: the fallback at once, nothing left behind")
    func headlessNobody() async {
        PendingPromptBroker.resetFatClientContact()
        EverywherePrompt.hasLocalSurface = false
        defer { EverywherePrompt.hasLocalSurface = true }
        let title = "everywhere-headless-\(UUID())"
        let t0 = Date()
        let r = await EverywherePrompt.ask(profileID: UUID(), title: title, message: "",
                                           buttons: ["A", "B"], fallback: 1)
        #expect(r == 1)
        #expect(Date().timeIntervalSince(t0) < 2)
        #expect(pending(title) == nil)
    }

    @Test("A consent asked with no client connected is in /state too; a client's answer closes the local panel")
    func consentReachesLateClient() async {
        stubPanels()
        PendingPromptBroker.resetFatClientContact()
        let pid = UUID()
        let title = "consent-everywhere-\(pid)"
        let asked = Task {
            await ConsentPrompt.choose(profileID: pid, title: title, message: "write?",
                                       choices: ["Allow once", "Don't allow"], denyIndex: 1, timeout: 30)
        }
        let p = ConsentPanelPresenter.shared
        await until { pending(title) != nil && p.shownTitles.contains(title) }
        let id = pending(title)?["id"] as? String ?? ""
        #expect(PendingPromptBroker.shared.answer(id: id, choice: 0))
        #expect(await asked.value == 0)
        await until { !p.shownTitles.contains(title) }
        #expect(!p.shownTitles.contains(title))
        #expect(pending(title) == nil)
    }
}
