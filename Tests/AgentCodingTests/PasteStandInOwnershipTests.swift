import Foundation
import Testing
@testable import bromure_ac

/// Finding (CWE-362): "Paste placeholder can cause a newly typed draft to be
/// submitted". Any paste stand-in in the box was taken for the message just
/// sent; the user's own paste, made after ours went, drew the same kind of
/// chip and got the Enter. A stand-in is ours now only when it can be tied
/// to the message: one paste, and the line count the message would show.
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

    private func confirm(_ screens: [String], text: String = ours) async -> (String, Int) {
        let g = Guest(screens)
        let out = await PaneTypeGuard.confirmTaken(target: .index(0), out: PaneTypeGuard.typedMarker,
                                                   text: text, exec: { g.exec($0) }, pause: 0)
        return (out, g.enters)
    }

    @Test("our paste's stand-in (our line count) still gets its Enter")
    func oursPressed() async {
        let (out, enters) = await confirm([Self.box("[Pasted text #1 +40 lines]"), Self.empty])
        #expect(enters == 1)
        #expect(ChatQueueStore.Outcome.of(out) == .typed)
    }

    @Test("ours went; the user then pasted their own draft: no Enter, the verdict stands")
    func usersPasteLeftAlone() async {
        let (out, enters) = await confirm([Self.box("[Pasted text #2 +7 lines]")])
        #expect(enters == 0)
        #expect(ChatQueueStore.Outcome.of(out) == .typed)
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
        #expect(!PaneTypeGuard.standInIsOwn("[Pasted text #3 +9 lines]", of: "a\nb\nc"))
    }

    private func typeWhenFree(_ screens: [String]) async -> (CodingTaskEngine.TypeResult, Int) {
        // Round 1 types, its Enter unconfirmed; the probes then see `screens`.
        let g = Guest([Self.empty] + screens)
        var sends = 0
        let r = await CodingTaskEngine.typeWhenFreeResult(exec: { cmd in
            if cmd.contains("capture-pane -p -e") { return g.exec(cmd) ?? "" }
            if cmd.contains("send-keys") {
                sends += 1
                return sends == 1 ? PaneTypeGuard.unconfirmedMarker : PaneTypeGuard.typedMarker
            }
            return ""
        }, target: .index(0), text: Self.ours, patience: 3)
        return (r, sends)
    }

    @Test("typeWhenFree: after an unconfirmed round, the user's paste is held, ours gets its Enter")
    func typeWhenFreeTies() async {
        let (held, heldSends) = await typeWhenFree([Self.box("[Pasted text #2 +7 lines]")])
        #expect(heldSends == 1)
        #expect(held == .draftInBox)
        let (sent, sentSends) = await typeWhenFree([Self.box("[Pasted text #1 +40 lines]"), Self.empty])
        #expect(sentSends == 2)
        #expect(sent == .typed)
    }
}
