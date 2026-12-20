import Foundation
import Testing
@testable import bromure_ac

/// Finding CWE-252, "Failed consent POST permanently hides a pending prompt
/// on the mirror": the mirror closed the sheet, marked the prompt answered
/// and reported success before its POST finished, and `send` dropped the
/// reply. A POST that failed kept the prompt hidden from every later
/// snapshot: no retry here, and the host timed out to its fallback.
@Suite("Fat client: a prompt answer that didn't go comes back")
struct PromptAnswerRetryTests {
    private static func src(_ path: String) throws -> String {
        let top = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: top.appendingPathComponent(path), encoding: .utf8)
    }

    @Test("the finding: only a reply that the host took it, or that it's gone, settles an answer")
    func settled() {
        #expect(RemoteHostController.promptAnswerSettled(status: 200))
        #expect(RemoteHostController.promptAnswerSettled(status: 204))
        // Answered on another surface, or timed out: nothing left to answer.
        #expect(RemoteHostController.promptAnswerSettled(status: 404))
        // No answer at all (the link dropped), refused, a server error: again.
        #expect(!RemoteHostController.promptAnswerSettled(status: nil))
        #expect(!RemoteHostController.promptAnswerSettled(status: 403))
        #expect(!RemoteHostController.promptAnswerSettled(status: 500))
        #expect(!RemoteHostController.promptAnswerSettled(status: 502))
    }

    @Test("every answer path -- the sheet, the alert, the inbox -- is followed to its reply, and a failed one is shown again")
    func wiring() throws {
        let fc = try Self.src("Sources/AgentCoding/FatClientController.swift")
        #expect(!fc.contains("send(\"POST\", \"/prompts/"))
        #expect(!fc.contains("self.send(\"POST\", \"/prompts/"))
        #expect(fc.components(separatedBy: "postPromptAnswer(").count - 1 == 4)   // definition + 3 callers
        #expect(fc.contains("if !Self.promptAnswerSettled(status: status) {"))
        #expect(fc.contains("self.answeredPromptIDs.remove(u)"))
        #expect(fc.contains("self.promptedIDs.remove(id)"))
        #expect(fc.contains("self.applyPendingPrompts(self.lastPendingPrompts)"))
    }

    @Test("the retry notice names the host, in every language")
    func notice() throws {
        #expect(RemoteHostController.promptRetryNotice("studio").contains("studio"))
        for l in ["en", "fr", "de", "es", "ja", "pt", "zh-Hans", "zh-Hant"] {
            let s = try Self.src("Sources/AgentCoding/\(l).lproj/Localizable.strings")
            #expect(s.contains("\"Your answer didn't reach %@. Choose again.\" = "), "\(l)")
        }
    }
}
