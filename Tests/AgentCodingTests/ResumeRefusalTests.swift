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
}
