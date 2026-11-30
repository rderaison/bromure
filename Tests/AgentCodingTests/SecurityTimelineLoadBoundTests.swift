import Foundation
import Testing
@testable import bromure_ac

/// Finding CWE-400: "Timeline startup replays unbounded historical repeat
/// logs". `load` kept every raw line of every day it read and refolded the
/// whole growing array after each day until it had `limit` rows. Logs from
/// before repeats were batched hold thousands of one row's lines a day, so
/// with 90 days kept and few distinct rows that was every line, refolded
/// ~90 times, at launch, on the main thread. Now each day folds once as it
/// is read, into the (bounded) rows of the newer days.
@Suite("Security Timeline: loading old repeat logs is bounded")
struct SecurityTimelineLoadBoundTests {
    let pid = UUID()

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tl-bound-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func event(_ t: Date, _ condition: String, key: String? = nil) -> SecurityTimeline.Event {
        var e = SecurityTimeline.Event(time: t, engine: "Firewall", condition: condition, decision: "allowed",
                                       kind: .allowed, profileID: pid)
        e.coalesceKey = key
        return e
    }

    /// Write `raw` (oldest first) into daily logs, as the app does.
    private func write(_ raw: [SecurityTimeline.Event], to dir: URL) throws {
        var days: [String: Data] = [:]
        for e in raw { days[SecurityTimeline.dayFormatter.string(from: e.time), default: Data()].append(SecurityTimeline.line(e)!) }
        for (day, data) in days { try data.write(to: dir.appendingPathComponent(day + ".jsonl")) }
    }

    /// Every line folded at once, oldest first: what the rows must be.
    private func reference(_ raw: [SecurityTimeline.Event], limit: Int) -> [SecurityTimeline.Event] {
        var rows: [SecurityTimeline.Event] = []
        for e in raw { SecurityTimeline.coalesce(e, into: &rows) }
        return Array(rows.suffix(limit))
    }

    private func same(_ a: [SecurityTimeline.Event], _ b: [SecurityTimeline.Event]) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy {
            $0.condition == $1.condition && ($0.count ?? 1) == ($1.count ?? 1)
                && abs($0.time.timeIntervalSince1970 - $1.time.timeIntervalSince1970) < 0.001
        }
    }

    @Test("a day at a time gives the rows folding every line at once does, across midnight too")
    func sameRows() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        // Five days ending today, UTC midnights in between.
        let midnight = SecurityTimeline.dayFormatter.date(from: SecurityTimeline.dayFormatter.string(from: Date()))!
        var raw: [SecurityTimeline.Event] = []
        for d in (0..<5).reversed() {
            let night = midnight.addingTimeInterval(-Double(d) * 86400)
            // A repeat run across the midnight: 23:52 to 00:08, one a minute.
            for m in -8...8 { raw.append(event(night.addingTimeInterval(Double(m) * 60), "api.example.com:443", key: "allow|api")) }
            // Distinct rows, and a run that stops (more than the window apart).
            raw.append(event(night.addingTimeInterval(3600), "denied d\(d)"))
            for m in 0..<5 { raw.append(event(night.addingTimeInterval(7200 + Double(m) * 30), "other:443", key: "allow|other")) }
            raw.append(event(night.addingTimeInterval(7200 + 3600), "other:443", key: "allow|other"))
        }
        try write(raw, to: dir)
        for limit in [1, 3, 7, 5000] {
            let rows = SecurityTimeline.load(from: dir, limit: limit, after: 0)
            #expect(same(rows, reference(raw, limit: limit)), "limit \(limit): \(rows.map { "\($0.condition)×\($0.count ?? 1)" })")
        }
        // The run across each midnight is one row.
        let all = SecurityTimeline.load(from: dir, limit: 5000, after: 0)
        #expect(all.filter { $0.condition == "api.example.com:443" }.map { $0.count ?? 1 } == [17, 17, 17, 17, 17])
    }

    @Test("half a year of one row's raw repeats: each line is read and folded once")
    func legacyFlood() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let midnight = SecurityTimeline.dayFormatter.date(from: SecurityTimeline.dayFormatter.string(from: Date()))!
        // Written straight to disk, a day at a time: 180 days (retention can
        // be "forever") x 1,000 raw lines of one allowed destination, as
        // logged before repeats were batched, and a distinct row each morning.
        let days = 180
        for d in 0..<days {
            let day = midnight.addingTimeInterval(-Double(d) * 86400)
            var data = SecurityTimeline.line(event(day.addingTimeInterval(60), "denied \(d)"))!
            for i in 0..<1000 { data.append(SecurityTimeline.line(event(day.addingTimeInterval(3600 + Double(i)), "api:443", key: "allow|api"))!) }
            try data.write(to: dir.appendingPathComponent(SecurityTimeline.dayFormatter.string(from: day) + ".jsonl"))
        }
        // The least it can cost: every line parsed, and folded, once.
        var t = Date()
        var once: [SecurityTimeline.Event] = []
        for name in try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() {
            let data = try Data(contentsOf: dir.appendingPathComponent(name))
            for line in data.split(separator: 0x0A) {
                if let e = SecurityTimeline.event(fromLine: Data(line)) { SecurityTimeline.coalesce(e, into: &once) }
            }
        }
        let floor = Date().timeIntervalSince(t)
        t = Date()
        let rows = SecurityTimeline.load(from: dir, limit: 5000, after: 0)
        let took = Date().timeIntervalSince(t)
        #expect(rows.count == 2 * days)
        #expect(rows.filter { $0.condition == "api:443" }.allSatisfy { $0.count == 1000 })
        #expect(same(rows, once))
        // Refolding everything read after every day (the old way) was over 10x
        // this here, growing with the square of the days kept.
        #expect(took < 3 * floor + 0.5, "load took \(took)s; reading and folding every line once took \(floor)s")
    }

    @Test("days before the window was cleared aren't read")
    func clearedDays() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date()
        try write([event(now.addingTimeInterval(-3 * 86400), "old"), event(now, "new")], to: dir)
        // An unreadable log three days back: reached, it would be read (and
        // skipped); the load stops at the cleared day before it.
        let old = SecurityTimeline.dayFormatter.string(from: now.addingTimeInterval(-3 * 86400)) + ".jsonl"
        try FileManager.default.removeItem(at: dir.appendingPathComponent(old))
        try FileManager.default.createDirectory(at: dir.appendingPathComponent(old), withIntermediateDirectories: true)
        let rows = SecurityTimeline.load(from: dir, limit: 5000, after: now.addingTimeInterval(-86400).timeIntervalSince1970)
        #expect(rows.map(\.condition) == ["new"])
    }
}
