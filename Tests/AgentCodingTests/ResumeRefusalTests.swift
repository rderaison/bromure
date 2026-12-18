import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

/// Regression: the resume routes answered `attachments: <decoded count>`
/// whatever the engine did — a resume turned away on the spot (its folder
/// gone, its checkout being removed) read as delivered, and the sender
/// dropped its only copy. Files that fail to land later (staging runs once
/// the machine is up, after the answer) are named in the agent's message.
@MainActor
@Suite("A resume says when it was turned away, and which files didn't land")
struct ResumeRefusalTests {
    @Test("Turned away on the spot: the reason, nothing started")
    func refused() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sessions-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = AgentSessionStore(fileURL: url)
        let engine = AgentSessionEngine(store: store, delegate: nil)
        #expect(engine.resume(UUID(), message: "hi") != nil, "unknown session")
        var s = AgentSession(profileID: UUID(), tool: .claude, title: "t", cwd: "/w/gone", windowIndex: nil)
        s.endedAt = Date(); s.folderMissing = true
        store.upsert(s)
        let file = DroppedFile(name: "a.png", data: Data([1]), isImage: true)
        let why = engine.resume(s.id, message: "hi", attachments: [file])
        #expect(why == NSLocalizedString("The folder no longer exists on the machine.", comment: "session resume"))
        #expect(store.session(s.id)?.isLaunching == false)
    }

    @Test("Files that didn't land are named in the message; the words still go once")
    func partial() {
        typealias E = AgentSessionEngine
        let all = E.StagedFiles(paths: ["/d/1_a.png", "/d/2_b.txt"])
        #expect(E.message("look", with: all) == "look /d/1_a.png /d/2_b.txt")
        let some = E.StagedFiles(paths: ["/d/1_a.png"], failed: ["b.txt"])
        let m = E.message("look", with: some)
        #expect(m?.hasPrefix("look /d/1_a.png ") == true)
        #expect(m?.contains("b.txt") == true && m?.contains("Not delivered") == true)
        // None landed, no words: the agent still hears that files were meant.
        #expect(E.message(nil, with: E.StagedFiles(failed: ["a.png"]))?.contains("a.png") == true)
        #expect(E.message(nil, with: E.StagedFiles()) == nil)
        #expect(E.message("hi", with: E.StagedFiles()) == "hi")
    }

    @Test("A failed file's name, or a relaunch line, reaches no terminal as keys (CWE-150)")
    func controlsWrittenOut() {
        // Regression: a dropped item's name went into the message verbatim
        // when it failed to stage, and an in-place relaunch types the
        // message, quoted, into a shell: ESC ends the bracketed paste, ^U
        // and a CR then edit and run a line of the attacker's.
        typealias E = AgentSessionEngine
        let evil = "x\u{1B}[201~\u{15}touch /tmp/pwned\r\n\u{9B}.zip"
        let m = E.message("look", with: E.StagedFiles(failed: [evil])) ?? ""
        #expect(!m.unicodeScalars.contains { $0.value < 0x20 || (0x7F...0x9F).contains($0.value) })
        #expect(m.contains("x\\x1B[201~\\x15touch /tmp/pwned\\x0D\\x0A\\x9B.zip"))
        // The relaunch line itself: a newline inside the quoted message
        // stays (shell continuation); every other control is written out.
        #expect(CodingTaskEngine.visibleControls("claude 'a\nb\u{1B}c\u{7F}'", keepNewlines: true)
                == "claude 'a\nb\\x1Bc\\x7F'")
        let target = PaneTarget.index(3, foreground: .shell)
        #expect(CodingTaskEngine.shellLineCommand(target: target, line: "claude 'a\u{1B}b'")
                == CodingTaskEngine.shellLineCommand(target: target, line: "claude 'a\\x1Bb'"))
        #expect(CodingTaskEngine.visibleControls("plain — ünïcode ✓", keepNewlines: false) == "plain — ünïcode ✓")
        // Regression: a CRLF prompt's CR was written out too (`a\x0D` +
        // LF) — its line breaks are LF, as the typed text's always were.
        #expect(CodingTaskEngine.shellLineCommand(target: target, line: "claude 'a\r\nb\rc'")
                == CodingTaskEngine.shellLineCommand(target: target, line: "claude 'a\nb\nc'"))
    }
}
