import Foundation
import Testing
@testable import bromure_ac

/// Finding: "Streamed plan sessions now reject answers over the terminal
/// picker limit". Words past 2,000 characters can't be typed into the
/// picker, so the question card held Submit -- even in a streamed plan
/// session, whose structured answer carries them whole.
@Suite("Question card: long words go whole as a structured answer")
struct QuestionBatchStructuredTests {
    typealias Card = TranscriptQuestionBatchCard
    private let long = String(repeating: "a", count: 2_001)

    /// What the card does on Submit, for words `t`.
    private func submit(_ t: String, structured: Bool?, typing ok: Bool = true)
        async -> (Card.Delivery, structuredCalls: Int, typed: [[String]]) {
        var calls = 0, typed: [[String]] = []
        let q = TranscriptQuestion(question: "Which?", header: "", multiSelect: false, options: [])
        let keys = SwitchboardKeys.overLimit(t) == nil ? TranscriptQuestion.answerKeys([q], picks: [[]], texts: [t]) : nil
        let s: (() async -> Bool)? = structured.map { r in { calls += 1; return r } }
        let r = await Card.deliver(structured: s, keys: keys) { k in typed.append(k); return ok }
        return (r, calls, typed)
    }

    @Test("the finding: 2,001 letters can be submitted in a streamed session, and go structured")
    func longGoesStructured() async {
        #expect(Card.wordsSendable(long, structured: true))
        let (r, calls, typed) = await submit(long, structured: true)
        #expect(r == .sent && calls == 1 && typed.isEmpty)
    }

    @Test("2,001 letters with keystrokes only: Submit waits; the structured answer failing types nothing")
    func longRefusedForKeys() async {
        #expect(!Card.wordsSendable(long, structured: false))
        let (r, calls, typed) = await submit(long, structured: false)
        #expect(r == .tooLongToType && calls == 1 && typed.isEmpty)
    }

    @Test("words within the limit: structured first, keystrokes when it didn't go")
    func shortFallsBack() async {
        #expect(Card.wordsSendable("fine", structured: false))
        var (r, calls, typed) = await submit("fine", structured: false)
        #expect(r == .sent && calls == 1 && typed.count == 1)
        (r, calls, typed) = await submit("fine", structured: nil, typing: false)
        #expect(r == .failed && calls == 0 && typed.count == 1)
    }

    /// Finding: "Plan question card keeps the old length error after the
    /// answer is corrected". The footer is read from the answers as they
    /// are now, not saved at the refusal.
    @Test("the finding: after a refusal to type, shortening the words or picking instead clears the footer")
    func refusalFooterFollowsAnswers() async {
        let (r, _, _) = await submit(long, structured: false)
        #expect(r == .tooLongToType)
        let why = SwitchboardKeys.overLimit(long)
        #expect(why != nil)
        // Still too long: still said.
        #expect(Card.failureNote(failed: true, keysRefused: true, tooLongNow: why) == .tooLong(why!))
        // Shortened, or replaced by a pick: every answer fits, nothing said.
        #expect(Card.failureNote(failed: true, keysRefused: true, tooLongNow: SwitchboardKeys.overLimit("short")) == .none)
        #expect(Card.failureNote(failed: true, keysRefused: true, tooLongNow: nil) == .none)
        // A session out of reach: said as before.
        #expect(Card.failureNote(failed: true, keysRefused: false, tooLongNow: nil) == .unreachable)
        #expect(Card.failureNote(failed: false, keysRefused: false, tooLongNow: why) == .none)
    }
}
