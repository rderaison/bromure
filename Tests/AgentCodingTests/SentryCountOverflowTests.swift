import Foundation
import Testing
@testable import bromure_ac

/// Any guest process that reaches the sentry port first writes a denial's
/// count: an absurd one once trapped in the timeline's totals and took the
/// host app down.
@Suite("A guest's absurd denial count never overflows the host")
struct SentryCountOverflowTests {
    @Test("rows with an Int.max count add up without trapping")
    func totals() throws {
        let now = Date()
        let row = try #require(SecurityTimeline.map(profileID: UUID(), eventType: "sentry.event", eventData: [
            "kind": .string("file_open_denied"), "category": .string("sandbox_denial"), "weight": .int(1),
            "comm": .string("x"), "path": .string("/p"), "count": .int(Int.max)], now: now))
        let t = SecurityTimeline.Totals.of([row, row, row])
        #expect(t.sandboxSeen && t.blocked > 0 && t.sandbox == t.blocked)
        #expect(SecurityTimeline.Totals.byRange([row, row], now: now).values.contains { $0.blocked > 0 })
    }
}
