import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

/// Finding: "Journal replay appends old repeat batches after newer
/// shared-log events". The app and the login agent share the timeline's day
/// logs. Process A dies with repeats journaled; process B logs a later event
/// to the same day; A's journal is replayed after it. `load` folded lines in
/// file order, so A's older repeats showed after B's event -- and, sharing a
/// coalescing key, merged into it across more than the 10-minute window: a
/// wrong count, a distinct decision gone. Now a day folds in time order.
@Suite("Security Timeline: a replayed journal folds in time order, not file order")
struct SecurityTimelineReplayOrderTests {
    let pid = UUID()

    private func event(_ t: Date, key: String = "egress_allow|api.example.com:443") -> SecurityTimeline.Event {
        var e = SecurityTimeline.Event(time: t, engine: "Firewall", condition: "api.example.com:443",
                                       decision: "allowed", kind: .allowed, profileID: pid)
        e.coalesceKey = key
        e.rowID = UUID()
        return e
    }

    @Test("an older replayed repeat line after a newer event: rows in time order, counted right")
    func replayedAfterNewer() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tl-order-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let t0 = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 - 3600).rounded(.down))   // whole seconds: exact through the log
        // A's first event; B's event 20 minutes on (same key, outside the
        // window: its own row); then A's journal, replayed: three repeats of
        // A's row, a few seconds after it.
        let a = event(t0)
        let b = event(t0.addingTimeInterval(20 * 60))
        var replay = SecurityTimeline.repeatLine(event(t0.addingTimeInterval(5)), first: t0.addingTimeInterval(1), count: 3)
        replay.rowID = UUID()
        var log = Data()
        for e in [a, b] { log.append(try #require(SecurityTimeline.line(e))) }
        log.append(try #require(SecurityTimeline.line(replay, batch: UUID())))
        try log.write(to: dir.appendingPathComponent(SecurityTimeline.dayFormatter.string(from: t0) + ".jsonl"))

        let rows = SecurityTimeline.load(from: dir, limit: 100, after: 0)
        #expect(rows.count == 2)
        #expect(rows.map(\.time) == rows.map(\.time).sorted(), "a row shows after a newer one")
        // A's row took its repeats; B's stayed one distinct decision.
        #expect(rows.first?.count == 4)
        #expect(rows.last?.time == b.time && (rows.last?.count ?? 1) == 1)
    }

    @Test("chronological: file order kept when in order or tied, time order otherwise")
    func ordering() throws {
        let t = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 - 600).rounded(.down))
        let e1 = event(t, key: "a"), e2 = event(t, key: "b"), e3 = event(t.addingTimeInterval(5), key: "c")
        var inOrder = Data(), shuffled = Data()
        for e in [e1, e2, e3] { inOrder.append(try #require(SecurityTimeline.line(e))) }
        for e in [e3, e1, e2] { shuffled.append(try #require(SecurityTimeline.line(e))) }
        #expect(SecurityTimeline.chronological(inOrder, after: 0).map(\.coalesceKey) == ["a", "b", "c"])
        #expect(SecurityTimeline.chronological(shuffled, after: 0).map(\.coalesceKey) == ["a", "b", "c"])
        #expect(SecurityTimeline.chronological(shuffled, after: t.timeIntervalSince1970).map(\.coalesceKey) == ["c"])
    }
}
