import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

/// Finding (CWE-362): "Paste placeholder can cause a newly typed draft to be
/// submitted". Any paste stand-in in the box was taken for the message just
/// sent; the user's own paste, made after ours went, drew the same kind of
/// chip and got the Enter. Then (re-reported) a matching line count was
/// still only a look-alike. A stand-in is tied to the send now only by the
/// guest's word that the screen never moved after our Enter (no turn was
/// taken), and only with one paste and the message's line count; any other
/// stand-in gets no Enter, and the message is not known delivered.
@Suite("A paste stand-in gets an Enter only when it is ours")
struct PasteStandInOwnershipTests {
    private static let rule = String(repeating: "─", count: 40)
    private static func box(_ s: String) -> String { "\(rule)\n❯ \(s)\n\(rule)\n  ? for shortcuts" }
    private static let empty = "\(rule)\n❯ \n\(rule)\n  ? for shortcuts"
    /// 41 lines: 40 line breaks, then a last line.
    private static let ours = (1...41).map { "line \($0)" }.joined(separator: "\n")

    private final class Guest: @unchecked Sendable {
        var screens: [String]; var enters = 0
        init(_ s: [String]) { screens = s }
        func exec(_ cmd: String) -> String? {
            if cmd.contains("capture-pane -p -e") { return screens.count > 1 ? screens.removeFirst() : screens.first }
            if cmd.contains("send-keys") { enters += 1; return PaneTypeGuard.typedMarker }
            return ""
        }
    }

    /// `moved`: the guest saw the screen move after our Enter ("typed");
    /// otherwise it never did ("unconfirmed": no turn was taken).
    private func confirm(_ screens: [String], text: String = ours, moved: Bool = false) async -> (String, Int) {
        let g = Guest(screens)
        let verdict = moved ? PaneTypeGuard.typedMarker : PaneTypeGuard.unconfirmedMarker
        let out = await PaneTypeGuard.confirmTaken(target: .index(0), out: verdict,
                                                   text: text, exec: { g.exec($0) }, pause: 0)
        return (out, g.enters)
    }

    @Test("our paste's stand-in on a screen that never moved gets its Enter")
    func oursPressed() async {
        let (out, enters) = await confirm([Self.box("[Pasted text #1 +40 lines]"), Self.empty])
        #expect(enters == 1)
        #expect(ChatQueueStore.Outcome.of(out) == .typed)
    }

    @Test("the finding: ours went, the user pasted a draft of the same length: no Enter, not known delivered")
    func lookAlikeAfterTurn() async {
        let (out, enters) = await confirm([Self.box("[Pasted text #1 +40 lines]")], moved: true)
        #expect(enters == 0)
        #expect(ChatQueueStore.Outcome.of(out) == .unconfirmed)
    }

    @Test("ours went; the user then pasted another draft: no Enter, the verdict stands")
    func usersPasteLeftAlone() async {
        let (out, enters) = await confirm([Self.box("[Pasted text #2 +7 lines]")], moved: true)
        #expect(enters == 0)
        #expect(ChatQueueStore.Outcome.of(out) == .typed)
        // Finding (CWE-362) "A second paste can falsely mark an unsent
        // message delivered": the screen moved (a chip settling), ours is
        // still in the box and the user pasted after it. Two pastes say
        // nothing of delivery: no Enter, and not delivered.
        for box in ["[Pasted text #1 +40 lines] [Pasted text #2 +40 lines]",
                    "[Pasted text #1 +40 lines] [Pasted text #2 +7 lines]",
                    "[Pasted text #1 +3 lines] [Pasted text #2 +7 lines]"] {
            let (two, twoEnters) = await confirm([Self.box(box)], moved: true)
            #expect(twoEnters == 0)
            #expect(ChatQueueStore.Outcome.of(two) == .unconfirmed, "\(box)")
        }
        // Screen still, but plainly not ours: no Enter either.
        #expect(await confirm([Self.box("[Pasted text #2 +7 lines]")]).1 == 0)
    }

    @Test("the user's typed text is still left with the verdict, as before")
    func userTextLeftAlone() async {
        let (out, enters) = await confirm([Self.box("and now fix the tests")], moved: true)
        #expect(enters == 0)
        #expect(ChatQueueStore.Outcome.of(out) == .typed)
    }

    @Test("after our second Enter moved the screen, a stand-in still there gets no third")
    func noEnterAfterMove() async {
        // Unconfirmed: ours is tied, Enter (the guest answers "typed"); the
        // stand-in is still there: no longer tied to us.
        let (out, enters) = await confirm([Self.box("[Pasted text #1 +40 lines]")])
        #expect(enters == 1)
        #expect(ChatQueueStore.Outcome.of(out) == .unconfirmed)
    }

    @Test("a stand-in with no line count can't be told ours: no Enter")
    func noCount() async {
        let (_, enters) = await confirm([Self.box("[Pasted text #2]")])
        #expect(enters == 0)
    }

    @Test("two pastes in the box (ours and the user's): no Enter")
    func twoPastes() async {
        let (_, enters) = await confirm([Self.box("[Pasted text #1 +40 lines] [Pasted text #2 +40 lines]")])
        #expect(enters == 0)
    }

    // omp: the chip in the band under its status bar, its preview above.
    private static let bar = " π > ⬢ model > 📁 ~/x > ⑂ main ▶──────────15%─────────────────╎──────┃─────────128K─"
    private static let ompEmpty = "\(bar)\n╰─"
    private static func ompStuck(lines: Int) -> String {
        "╭── 📄 #1 ───╮\n│line 1…│\n╰ +\(lines) lines ╯\n\(bar)\n╰─ 📄 #1"
    }

    @Test("omp: its chip, the preview showing our count, gets its Enter; another count doesn't")
    func ompChip() async {
        #expect(await confirm([Self.ompStuck(lines: 40), Self.ompEmpty]).1 == 1)
        #expect(await confirm([Self.ompStuck(lines: 40)], moved: true).1 == 0, "the screen moved: not tied")
        #expect(await confirm([Self.ompStuck(lines: 3)]).1 == 0)
        #expect(await confirm(["\(Self.bar)\n╰─ 📄 #1 +41 lines", Self.ompEmpty]).1 == 1)
        #expect(await confirm(["\(Self.bar)\n╰─ 📄 #1"]).1 == 0, "no count anywhere: not ours")
    }

    @Test("line counts: breaks or lines, CRLF as one, a trailing break either way")
    func counts() {
        #expect(PaneTypeGuard.standInLineCounts("a\nb\nc") == [2, 3])
        #expect(PaneTypeGuard.standInLineCounts("a\r\nb\r\nc") == [2, 3])
        #expect(PaneTypeGuard.standInLineCounts("a\nb\n").isSuperset(of: [1, 2, 3]))
        #expect(PaneTypeGuard.standInIsOwn("[Pasted text #3 +2 lines]", of: "a\nb\nc"))
        #expect(PaneTypeGuard.standInRuledOut("[Pasted text #3 +9 lines]", of: "a\nb\nc"))
        #expect(!PaneTypeGuard.standInRuledOut("[Pasted text #3 +2 lines] [Pasted text #4 +9 lines]", of: "a\nb\nc"))
        #expect(!PaneTypeGuard.standInRuledOut("[Pasted text #3]", of: "a\nb\nc"))
        #expect(!PaneTypeGuard.standInRuledOut("📄 +7 lines 📄 +9 lines", of: "a\nb\nc"), "two pastes without ids")
        #expect(PaneTypeGuard.standInRuledOut("╰─ 📄 #1 +9 lines\n╰ +9 lines ╯", of: "a\nb\nc"), "omp: one paste, its count twice")
        #expect(!PaneTypeGuard.standInIsOwn("[Pasted text #3 +9 lines]", of: "a\nb\nc"))
    }

    private func typeWhenFree(_ screens: [String]) async -> (CodingTaskEngine.TypeResult, Int) {
        // Round 1 types, its Enter unconfirmed; the probes then see `screens`.
        let g = Guest([Self.empty] + screens)
        let typing = Guest([])   // counts the sends (a captured var isn't Sendable)
        let r = await CodingTaskEngine.typeWhenFreeResult(exec: { cmd in
            if cmd.contains("capture-pane -p -e") { return g.exec(cmd) ?? "" }
            if cmd.contains("send-keys") {
                typing.enters += 1
                return typing.enters == 1 ? PaneTypeGuard.unconfirmedMarker : PaneTypeGuard.typedMarker
            }
            return ""
        }, target: .index(0), text: Self.ours, patience: 3)
        return (r, typing.enters)
    }

    @Test("typeWhenFree: after an unconfirmed round, a paste it can't tie is left alone; ours (screen still) gets its Enter")
    func typeWhenFreeTies() async {
        let (held, heldSends) = await typeWhenFree([Self.box("[Pasted text #2 +7 lines]")])
        #expect(heldSends == 1)
        #expect(held == .draftInBox)
        let (sent, sentSends) = await typeWhenFree([Self.box("[Pasted text #1 +40 lines]"), Self.empty])
        #expect(sentSends == 2)
        #expect(sent == .typed)
    }
}
