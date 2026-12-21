import Foundation
import Testing
@testable import bromure_ac

/// Finding: "Failed full download leaves the resting chat showing only its
/// last page without warning". A cold fat client shows the last page, then
/// reads the whole conversation; when that read failed, the page stayed on
/// screen as if it were all of it, with no retry.
@Suite("Resting chat: a failed whole read behind its last page")
struct RestEarlierMissingTests {
    @Test("nothing on screen: unavailable; only the last page: earlier messages missing; a whole copy: stands")
    func outcomes() {
        #expect(SessionRestView.wholeReadMiss(loading: true, partial: false) == .unavailable)
        #expect(SessionRestView.wholeReadMiss(loading: false, partial: true) == .earlierMissing)
        #expect(SessionRestView.wholeReadMiss(loading: false, partial: false) == .stands)
    }

    /// Finding: "Retry hides the missing-history warning when an
    /// unreadable full response repeats". Behind a readable last page, the
    /// whole read brought bytes that parse to no rows (metadata only): the
    /// note showed; its retry read the same, merged nothing new, and
    /// returned before the miss -- the page stayed, with no note or retry.
    @Test("the finding: the same unreadable whole read twice behind a last page: the note each time")
    func repeatedUnreadable() {
        let page = [TranscriptItem(id: 0, kind: .assistantText("the last answer"), timestamp: nil)]
        var earlierMissing = false
        for read in [[TranscriptItem](), nil] as [[TranscriptItem]?] {   // unreadable, then nothing new
            for _ in 0..<2 {
                earlierMissing = false                                  // a retry clears it
                if !SessionRestView.wholeReadReplaces(read, shown: page.count, partial: true) {
                    earlierMissing = SessionRestView.wholeReadMiss(loading: false, partial: true) == .earlierMissing
                }
                #expect(earlierMissing)
            }
        }
        // A whole copy on screen: nothing new leaves it as it is.
        #expect(!SessionRestView.wholeReadReplaces(nil, shown: 40, partial: false))
        #expect(SessionRestView.wholeReadMiss(loading: false, partial: false) == .stands)
        // The whole conversation replaces a last page, even in fewer rows.
        let whole = (0..<3).map { TranscriptItem(id: $0, kind: .assistantText("\($0)"), timestamp: nil) }
        #expect(SessionRestView.wholeReadReplaces(whole, shown: 5, partial: true))
        #expect(!SessionRestView.wholeReadReplaces(whole, shown: 5, partial: false))
    }

    @Test("the view says so with a retry, keeps the page while retrying, and clears it once replaced")
    func wiring() throws {
        let top = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let src = try String(contentsOf: top.appendingPathComponent("Sources/AgentCoding/SessionStageViews.swift"), encoding: .utf8)
        #expect(src.contains("load = .loaded(items); partial = true"))
        #expect(src.contains("if earlierMissing { earlierMissingNote(s, bucket: bucket) }"))
        #expect(src.contains("await loadTranscript(s, bucket: bucket, retry: true)"))
        #expect(src.contains("} else if !partial {\n            load = .loading"))
        #expect(src.contains("load = .loaded(items)\n            partial = false"))
        // The local copy is whole: it ends a last page too.
        #expect(src.contains("load = .loaded(items); partial = false\n                StageTranscriptMemo.put"))
        // Nothing new merged goes through the miss, not around it.
        #expect(!src.contains("guard let items = parsed else { return }"))
        // Every miss of the whole read goes through the one decision.
        #expect(!src.contains("showingTail"))
        for l in ["en", "de", "es", "fr", "ja", "pt", "zh-Hans", "zh-Hant"] {
            let s = try String(contentsOf: top.appendingPathComponent("Sources/AgentCoding/\(l).lproj/Localizable.strings"), encoding: .utf8)
            #expect(s.contains("\"Earlier messages couldn't be loaded.\" ="), "\(l)")
        }
    }
}
