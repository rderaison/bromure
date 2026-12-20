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

    @Test("the view says so with a retry, keeps the page while retrying, and clears it once replaced")
    func wiring() throws {
        let top = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let src = try String(contentsOf: top.appendingPathComponent("Sources/AgentCoding/SessionStageViews.swift"), encoding: .utf8)
        #expect(src.contains("load = .loaded(items); partial = true"))
        #expect(src.contains("if earlierMissing { earlierMissingNote(s, bucket: bucket) }"))
        #expect(src.contains("await loadTranscript(s, bucket: bucket, retry: true)"))
        #expect(src.contains("} else if !partial {\n            load = .loading"))
        #expect(src.contains("load = .loaded(items)\n            partial = false"))
        // Every miss of the whole read goes through the one decision.
        #expect(!src.contains("showingTail"))
        for l in ["en", "de", "es", "fr", "ja", "pt", "zh-Hans", "zh-Hant"] {
            let s = try String(contentsOf: top.appendingPathComponent("Sources/AgentCoding/\(l).lproj/Localizable.strings"), encoding: .utf8)
            #expect(s.contains("\"Earlier messages couldn't be loaded.\" ="), "\(l)")
        }
    }
}
