import Foundation
import Testing
@testable import bromure_ac

// A Windows Sidecar's Claude Code pane, captured with `tmux capture-pane -p -e`
// through the Sidecar's tmux shim (Git Bash): the empty prompt is "❯" and a
// NO-BREAK SPACE, grey, between two 200-wide rules; a sent notice above it
// is "❯ " and the text on a grey background.
@Suite("Windows input box")
struct WindowsInputBoxTests {
    static let esc = "\u{1B}"
    static func rule() -> String { "\(esc)[38;2;136;136;136m" + String(repeating: "─", count: 200) + "\(esc)[39m" }
    static let screen = [
        "\(esc)[38;2;153;153;153;48;2;55;55;55m❯ \(esc)[38;2;255;255;255m[Delegation notice] @x says (request 70c0b406): Request closed (accepted).\(esc)[39m\(esc)[49m",
        "",
        "✻ Hullaballooing… (18s · ↓ 735 tokens)",
        "  ⎿  Tip: Run /install-slack-app to use Claude in Slack",
        String(repeating: " ", count: 160) + "✔ Update installed · Restart to update",
        rule(),
        "\(esc)[38;2;153;153;153m❯\u{00A0}\(esc)[39m",
        rule(),
        "  ⏵⏵ auto mode on (shift+tab to cycle) · esc to interrupt",
    ].joined(separator: "\n")

    @Test("the empty box reads empty, not as a draft")
    func emptyBox() {
        #expect(AgentInputBox.content(Self.screen) == .empty)
        #expect(!PaneTypeGuard.boxHolds(Self.screen))
    }

    @Test("a draft in it still reads as one")
    func draft() {
        let s = Self.screen.replacingOccurrences(of: "❯\u{00A0}\(Self.esc)[39m", with: "❯\u{00A0}\(Self.esc)[39mhello")
        #expect(AgentInputBox.content(s) == .text("hello"))
    }
}
