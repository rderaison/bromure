import Foundation
import Testing
@testable import bromure_ac

@Suite("The chat's small print")
struct ChatDetailTests {
    private func parse(_ s: String) -> [TranscriptItem] { ClaudeTranscriptParser.parse(Data(s.utf8)) }
    private func userTexts(_ items: [TranscriptItem]) -> [String] {
        items.compactMap { if case .userText(let t) = $0.kind { return t } else { return nil } }
    }

    @Test("A record holding U+2028, U+2029 or U+0085 is one record; CRLF ends one")
    func recordEnds() {
        for odd in ["\u{2028}", "\u{2029}", "\u{85}"] {
            let line = #"{"type":"user","message":{"role":"user","content":"a\#(odd)b"},"uuid":"1"}"#
            #expect(userTexts(parse(line + "\n")).count == 1, "U+\(String(odd.unicodeScalars.first!.value, radix: 16))")
        }
        let two = #"{"type":"user","message":{"role":"user","content":"one"},"uuid":"1"}"# + "\r\n"
            + #"{"type":"user","message":{"role":"user","content":"two"},"uuid":"2"}"# + "\r\n"
        #expect(userTexts(parse(two)) == ["one", "two"])
    }

    @Test("A finished background task is not something the user said")
    func taskNotification() {
        let line = #"{"type":"user","message":{"role":"user","content":"<task-notification>\n<task-id>b1</task-id>\n</task-notification>"},"uuid":"1"}"#
        #expect(userTexts(parse(line + "\n")).isEmpty)
        #expect(CodexTranscriptParser.isInjectedContext("<turn_aborted>\nThe user interrupted the previous turn.\n</turn_aborted>"))
    }

    @Test("A plan item takes its status from its own line, not a longer item's")
    func todoWholeItems() {
        let rows = ["Write tests", "Write tests for X"].map { TodoRowModel(text: $0, status: .pending, phase: nil) }
        #expect(TodoParse.merge(initRows: rows, resultText: "Remaining:\n- Write tests for X [in_progress]").map(\.status) == [.done, .active])
        #expect(TodoParse.merge(initRows: rows, resultText: "- [ ] Write tests\n- [X] Write tests for X").map(\.status) == [.pending, .done])
    }

    @Test("Taking a file out of a draft leaves its paragraphs and indentation alone")
    func absorbKeepsLayout() throws {
        let f = FileManager.default.temporaryDirectory.appendingPathComponent("cd-\(UUID().uuidString.prefix(8)).txt")
        try "x".write(to: f, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: f) }
        let draft = "First.\n\n    indented  code\n\nsee \(f.path) here\n\(f.path)\nlast"
        let r = DroppedFile.absorbHostPaths(in: draft, offered: [f.path])
        #expect(r.files.count == 1)
        #expect(r.text == "First.\n\n    indented  code\n\nsee here\nlast")
        #expect(DroppedFile.absorbHostPaths(in: f.path + "\n", offered: [f.path]).text == "")
    }

    @Test("A menu's footer quoted in the conversation is not a menu")
    func quotedFooter() {
        let rule = String(repeating: "─", count: 60)
        let quoted = "⏺ It says “Enter to confirm · Esc to cancel” at the bottom.\n\n\(rule)\n❯ \n\(rule)\n  ? for shortcuts"
        #expect(!BeautifiedSessionModel.looksLikeMenu(quoted, agent: "claude"))
        let open = "Select model\n❯ 1. Default\n  2. Opus\n\nEnter to confirm · Esc to cancel"
        #expect(BeautifiedSessionModel.looksLikeMenu(open, agent: "claude"))
    }

    @Test("The same path shown by two calls is two pictures")
    @MainActor
    func mediaKeys() {
        let r = DisplayFileReader(read: { _, _ in nil }, scope: "vm")
        #expect(r.cacheKey("/tmp/p.png", sendID: "a") != r.cacheKey("/tmp/p.png", sendID: "b"))
        let path = "/tmp/\(UUID().uuidString).png"
        DisplayMediaCache.store(image: Data([1]), for: r.cacheKey(path, sendID: "a"))
        DisplayMediaCache.store(image: Data([2]), for: r.cacheKey(path, sendID: "b"))
        #expect(DisplayMediaCache.image(anyScopeFor: "b\u{1}" + path) == Data([2]))
    }
}
