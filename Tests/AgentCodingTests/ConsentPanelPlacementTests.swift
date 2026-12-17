import AppKit
import Foundation
import Testing
@testable import bromure_ac

/// Finding: an OK (a Depi sign-in failure's notice) opening while a
/// question of the same workspace was up was centred on it, 36 pt off, then
/// put in front with the keyboard: it covered the question's text and
/// buttons, and a time-limited question could run out unseen.
@Suite("Consent panels: an OK never covers a question", .serialized)
@MainActor
struct ConsentPanelPlacementTests {
    static let screen = NSRect(x: 0, y: 0, width: 1440, height: 875)

    func request(_ title: String, ack: Bool, onScreen: [ConsentPanelPlacement.Shown] = []) -> ConsentPanelPresenter.Request {
        var req = ConsentPanelPresenter.Request(
            profileID: UUID(), title: title,
            message: ack ? "Depi couldn't sign in." : "The agent wants to use your GitHub token on api.github.com.",
            choices: ack ? ["OK"] : ["Allow for 1 hour", "Allow once", "Don't allow"],
            denyIndex: ack ? 0 : 2, style: .warning, detailText: nil, timeout: 120)
        req.isNotice = ack
        req.isAcknowledgement = ack
        req.onScreen = onScreen
        return req
    }

    /// Overlapping area (panels that only touch don't cover each other).
    func overlaps(_ a: NSRect, _ b: NSRect) -> Bool {
        let i = a.intersection(b)
        return !i.isNull && i.width * i.height > 0
    }

    func build(_ req: ConsentPanelPresenter.Request) -> ConsentPanelWindow {
        _ = NSApplication.shared
        return ConsentPanelWindow(request: req, answer: { _ in }, show: false, screenFrame: Self.screen)
    }

    @Test("both orders, real panels: the second goes clear of the first")
    func bothOrders() {
        // The question first, then the OK.
        let q = build(request("question", ack: false)); defer { q.dismiss() }
        let ok = build(request("ok", ack: true, onScreen: [.init(frame: q.panel.frame, windowNumber: 1, isQuestion: true)]))
        defer { ok.dismiss() }
        #expect(!overlaps(ok.panel.frame, q.panel.frame))
        #expect(Self.screen.contains(ok.panel.frame))

        // The OK first, then the question.
        let ok2 = build(request("ok2", ack: true)); defer { ok2.dismiss() }
        let q2 = build(request("question2", ack: false, onScreen: [.init(frame: ok2.panel.frame, windowNumber: 2, isQuestion: false)]))
        defer { q2.dismiss() }
        #expect(!overlaps(q2.panel.frame, ok2.panel.frame))
        #expect(Self.screen.contains(q2.panel.frame))
    }

    @Test("placement: centred when clear, beside when not, least overlap when the screen is too small")
    func origins() {
        let size = NSSize(width: 400, height: 250)
        let anchor = NSRect(x: 200, y: 200, width: 1000, height: 500)
        let centred = ConsentPanelPlacement.origin(size: size, anchor: anchor, visible: Self.screen, avoiding: [])
        #expect(centred == NSPoint(x: 500, y: 325))
        // Something where it would go: beside it, on screen, clear.
        let other = NSRect(origin: centred, size: size)
        let beside = ConsentPanelPlacement.origin(size: size, anchor: anchor, visible: Self.screen, avoiding: [other])
        #expect(!overlaps(NSRect(origin: beside, size: size), other))
        #expect(Self.screen.contains(NSRect(origin: beside, size: size)))
        // Two already up: clear of both.
        let third = ConsentPanelPlacement.origin(size: size, anchor: anchor, visible: Self.screen,
                                                 avoiding: [other, NSRect(origin: beside, size: size)])
        #expect(!overlaps(NSRect(origin: third, size: size), other))
        #expect(!overlaps(NSRect(origin: third, size: size), NSRect(origin: beside, size: size)))
        // No room anywhere: on screen, and not right on top of it.
        let tiny = NSRect(x: 0, y: 0, width: 600, height: 400)
        let big = NSRect(x: 0, y: 0, width: 600, height: 350)
        let squeezed = ConsentPanelPlacement.origin(size: size, anchor: tiny, visible: tiny, avoiding: [big])
        #expect(tiny.contains(NSRect(origin: squeezed, size: size)))
        let i = NSRect(origin: squeezed, size: size).intersection(big)
        #expect(i.width * i.height < size.width * size.height)
    }

    @Test("an OK yields to a question; a question never yields")
    func yields() {
        let q = ConsentPanelPlacement.Shown(frame: .zero, windowNumber: 7, isQuestion: true)
        let ok = ConsentPanelPlacement.Shown(frame: .zero, windowNumber: 8, isQuestion: false)
        #expect(ConsentPanelPlacement.yields(isQuestion: false, to: [ok, q]) == q)
        #expect(ConsentPanelPlacement.yields(isQuestion: false, to: [ok]) == nil)
        #expect(ConsentPanelPlacement.yields(isQuestion: true, to: [ok, q]) == nil)
    }
}

/// The presenter's part, in ConsentPromptTests' serialized suite: it drives
/// the process-wide panel presenter, like the other consent tests.
extension ConsentPromptTests {
    final class Placed: ConsentPanelUI {
        let shown: ConsentPanelPlacement.Shown
        init(_ s: ConsentPanelPlacement.Shown) { shown = s }
        func dismiss() {}
        var shownPanel: ConsentPanelPlacement.Shown? { shown }
    }

    @Test("the presenter tells a new panel which panels are up, in either order")
    func presenterPassesOnScreen() async throws {
        let p = ConsentPanelPresenter.shared
        var seen: [String: [ConsentPanelPlacement.Shown]] = [:]
        var n = 0
        p.makeUI = { req, _ in
            seen[req.title] = req.onScreen
            n += 1
            return Placed(.init(frame: NSRect(x: 100 * n, y: 0, width: 400, height: 200), windowNumber: 100 + n,
                                isQuestion: !req.isAcknowledgement))
        }
        func until(_ ok: () -> Bool) async throws {
            for _ in 0..<500 where !ok() { try await Task.sleep(nanoseconds: 10_000_000) }
        }
        let a = UUID()
        let q = Task { @MainActor in
            await p.present(profileID: a, title: "consent", message: "", choices: ["Allow", "Deny"], denyIndex: 1,
                            style: .warning, detailText: nil, timeout: 20)
        }
        try await until { p.shownTitles.contains("consent") }
        let ok = Task { @MainActor in
            await p.present(profileID: a, title: "depi failed", message: "", choices: ["OK"], denyIndex: 0,
                            style: .warning, detailText: nil, timeout: 20, isNotice: true, isAcknowledgement: true)
        }
        try await until { p.shownTitles.contains("depi failed") }
        #expect(seen["consent"]?.isEmpty == true)
        #expect(seen["depi failed"]?.map(\.windowNumber) == [101])
        #expect(seen["depi failed"]?.first?.isQuestion == true)
        #expect(p.answer(profileID: a, choice: 1))
        #expect(p.answer(profileID: a, choice: 0, acknowledgement: true))
        _ = (await q.value, await ok.value)

        // The other order: the question learns of the OK.
        let ok2 = Task { @MainActor in
            await p.present(profileID: a, title: "depi failed 2", message: "", choices: ["OK"], denyIndex: 0,
                            style: .warning, detailText: nil, timeout: 20, isNotice: true, isAcknowledgement: true)
        }
        try await until { p.shownTitles.contains("depi failed 2") }
        let q2 = Task { @MainActor in
            await p.present(profileID: a, title: "consent 2", message: "", choices: ["Allow", "Deny"], denyIndex: 1,
                            style: .warning, detailText: nil, timeout: 20)
        }
        try await until { p.shownTitles.contains("consent 2") }
        #expect(seen["consent 2"]?.count == 1 && seen["consent 2"]?.first?.isQuestion == false)
        #expect(p.answer(profileID: a, choice: 1))
        #expect(p.answer(profileID: a, choice: 0, acknowledgement: true))
        _ = (await q2.value, await ok2.value)
        #expect(p.openCount == 0)
    }
}
