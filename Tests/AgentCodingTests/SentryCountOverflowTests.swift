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

    private func row(_ denials: Int) throws -> SecurityTimeline.Event {
        var e = try #require(SecurityTimeline.map(profileID: UUID(), eventType: "sentry.event", eventData: [
            "kind": .string("file_open_denied"), "category": .string("sandbox_denial"), "weight": .int(1),
            "comm": .string("x"), "path": .string("/p"), "count": .int(5)], now: Date()))
        e.denials = denials   // as an older journal could hold it
        return e
    }

    @Test("rows an older journal holds unclamped still add up, in the totals and the Overview")
    func unclamped() throws {
        let big = try row(.max)
        #expect(SecurityTimeline.Totals.of([big, big]).blocked == Int.max)
        #expect(SecurityOverview.blockGroups([big, big]).first?.count == Int.max)
    }

    @Test("a transcript's token counts can't overflow")
    func transcriptTokens() {
        let m = Int.max
        for line in [
            #"{"type":"assistant","message":{"usage":{"input_tokens":\#(m),"cache_creation_input_tokens":\#(m),"cache_read_input_tokens":\#(m),"output_tokens":\#(m)}}}"#,
            #"{"usage":{"inputOther":\#(m),"inputCacheCreation":\#(m),"inputCacheRead":\#(m),"output":\#(m)}}"#,
            #"{"usage":{"input":\#(m),"cacheWrite":\#(m),"cacheRead":\#(m),"output":\#(m)}}"#,
            #"{"last_token_usage":{"input_tokens":\#(m),"cached_input_tokens":0,"output_tokens":\#(m)}}"#,
        ] {
            #expect(TranscriptSearchIndex.tokens(in: Data(line.utf8)).total > 0, "\(line)")
        }
    }

    @Test("a log's absurd time is no date, and no interval traps")
    func times() {
        for bad in [1e300, -1, .infinity, .nan, 253_402_300_800] as [Double] { #expect(loggedDate(epoch: bad) == nil, "\(bad)") }
        #expect(loggedDate(epoch: 1_798_000_000) == Date(timeIntervalSince1970: 1_798_000_000))
        #expect(wholeSeconds(1e300) == 1_000_000_000_000_000 && wholeSeconds(-.infinity) < 0 && wholeSeconds(.nan) == 0 && wholeSeconds(61.9) == 61)
        _ = SessionHome.elapsed(since: Date(timeIntervalSince1970: -1e300))
        _ = TranscriptSearchIndex.duration(1e300)
    }

    @Test("a model server's token counts can't overflow")
    func engineTokens() {
        let stats = EngineProxyStats()
        for _ in 0..<2 { stats.record(engineID: "e", promptTokens: .max, completionTokens: .max, e2eSeconds: 1, ttfbSeconds: 1) }
        #expect(stats.snapshot(engineID: "e")?.promptTokens == Int.max)
        #expect(saturatingSum(.max, 1) == .max && saturatingSum(.min, -1) == .min && saturatingSum(2, 3) == 5)
    }

    @Test("folded network flows with an Int.max count add up without trapping")
    func foldedFlows() async throws {
        let sink = LineageSink(), l = NetworkLineage(), pid = UUID()
        l.decisionWait = 0.01
        l.emit = { _, t, d in sink.add(t, d) }
        l.noteExec(profileID: pid, ["pid": 9, "ppid": 1, "start_ns": 1, "comm": "x", "argv": "x"])
        for _ in 0..<5 {
            l.noteFlow(profileID: pid, ["pid": 9, "start_ns": 1, "proto": "tcp", "dst": "10.0.0.1", "dport": 80, "count": Int.max])
        }
        for _ in 0..<100 where sink.flows.isEmpty { try? await Task.sleep(nanoseconds: 10_000_000) }
        try await Task.sleep(for: .milliseconds(500))   // the four folded behind the first
        #expect(NetworkLineageTests.I(try #require(sink.flows.first)["count"]) == 1_000_000_000)
    }
}
