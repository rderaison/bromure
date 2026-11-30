import Foundation
import Testing
@testable import bromure_ac

/// Finding: "Deduplicated allowed connections evict distinct timeline events
/// on restart". Every repeat of a folded row (a busy client's connections to
/// one allowed host) wrote a raw line, and `load` stopped after `cap` LINES
/// before folding them: thousands of repeats of one row filled the window and
/// the distinct decisions before them didn't come back. Now the limit counts
/// rows, and repeats go down as one line with their count.
@Suite("Security Timeline: repeats don't crowd out distinct rows on disk")
@MainActor
struct SecurityTimelineRepeatLogTests {
    let pid = UUID()

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tl-rep-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func event(_ t: Date, _ condition: String, key: String? = nil) -> SecurityTimeline.Event {
        var e = SecurityTimeline.Event(time: t, engine: "Firewall", condition: condition, decision: "allowed",
                                       kind: .allowed, profileID: pid)
        e.coalesceKey = key
        return e
    }

    private func lines(_ dir: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".jsonl") }.sorted()
            .flatMap { try String(contentsOf: dir.appendingPathComponent($0), encoding: .utf8)
                .split(separator: "\n").map(String.init) }
    }

    @Test("the load limit counts folded rows, not lines: a flood of one row's repeats keeps the rows before it")
    func limitCountsRows() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date()
        var raw: [SecurityTimeline.Event] = [
            event(now.addingTimeInterval(-7200), "denied a"),
            event(now.addingTimeInterval(-7100), "denied b"),
            event(now.addingTimeInterval(-7000), "denied c"),
        ]
        // 6,000 raw repeat lines of one allowed destination, a second apart
        // (as the log was written before the fix).
        for i in 0..<6000 {
            raw.append(event(now.addingTimeInterval(-6000 + Double(i)), "api.example.com:443", key: "egress_allow|x"))
        }
        var data = Data()
        for e in raw { data.append(SecurityTimeline.line(e)!) }
        try data.write(to: dir.appendingPathComponent(SecurityTimeline.dayFormatter.string(from: now) + ".jsonl"))

        let rows = SecurityTimeline.load(from: dir, limit: 5000, after: 0)
        #expect(rows.map(\.condition) == ["denied a", "denied b", "denied c", "api.example.com:443"])
        #expect(rows.last?.count == 6000)
        // The limit still holds, on rows.
        #expect(SecurityTimeline.load(from: dir, limit: 2, after: 0).map(\.condition)
            == ["denied c", "api.example.com:443"])
    }

    @Test("the limit counts rows across days: an older day's distinct rows load behind today's repeats")
    func limitAcrossDays() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let today = Date()
        let yesterday = today.addingTimeInterval(-86400 * 2)
        var old = Data()
        for i in 0..<3 { old.append(SecurityTimeline.line(event(yesterday.addingTimeInterval(Double(i)), "old \(i)"))!) }
        try old.write(to: dir.appendingPathComponent(SecurityTimeline.dayFormatter.string(from: yesterday) + ".jsonl"))
        var flood = Data()
        for i in 0..<300 {
            flood.append(SecurityTimeline.line(event(today.addingTimeInterval(-300 + Double(i)), "flood", key: "k"))!)
        }
        try flood.write(to: dir.appendingPathComponent(SecurityTimeline.dayFormatter.string(from: today) + ".jsonl"))

        let rows = SecurityTimeline.load(from: dir, limit: 100, after: 0)
        #expect(rows.map(\.condition) == ["old 0", "old 1", "old 2", "flood"])
        #expect(rows.last?.count == 300)
    }

    @Test("repeats are written as one line with their count, and load back as the row they folded into")
    func repeatsLogOnce() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let tl = SecurityTimeline(directory: dir)
        let now = Date()
        tl.append(event(now.addingTimeInterval(-100), "api.example.com:443", key: "egress_allow|x"))
        for i in 0..<1000 {
            tl.append(event(now.addingTimeInterval(-99 + Double(i) * 0.05), "api.example.com:443", key: "egress_allow|x"))
        }
        #expect(tl.events.count == 1)
        #expect(tl.events.last?.count == 1001)
        tl.flushForQuit()
        #expect(try lines(dir).count == 2)

        let rows = SecurityTimeline.load(from: dir, limit: 5000, after: 0)
        #expect(rows.count == 1)
        #expect(rows.first?.count == 1001)
        #expect(rows.first?.stableID == tl.events.first?.stableID)
    }

    @Test("a new row writes the repeats held before it first, so they fold into their own row")
    func newRowFlushesFirst() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let tl = SecurityTimeline(directory: dir)
        let now = Date()
        tl.append(event(now.addingTimeInterval(-60), "a:443", key: "a"))
        tl.append(event(now.addingTimeInterval(-50), "a:443", key: "a"))
        tl.append(event(now.addingTimeInterval(-40), "a:443", key: "a"))
        // A distinct decision: the held repeats of "a" go down before it.
        tl.append(event(now.addingTimeInterval(-30), "denied b"))
        tl.append(event(now.addingTimeInterval(-20), "a:443", key: "a"))
        tl.flushForQuit()
        #expect(try lines(dir).count == 4)   // a, a ×2, b, a

        let rows = SecurityTimeline.load(from: dir, limit: 5000, after: 0)
        #expect(rows.map(\.condition) == tl.events.map(\.condition))
        #expect(rows.map(\.count) == tl.events.map(\.count))
        #expect(rows.map(\.stableID) == tl.events.map(\.stableID))
    }

    @Test("a logged batch folds by its first repeat's time, as its raw repeats would")
    func batchFoldsByFirstTime() {
        let t0 = Date()
        let w = SecurityTimeline.coalesceWindow
        // A row, then repeats from 0.9 to 1.5 windows later, each well
        // within a window of the one before: raw, they fold.
        var rows = [event(t0, "x", key: "k")]
        let batch = SecurityTimeline.repeatLine(event(t0.addingTimeInterval(w * 1.5), "x", key: "k"),
                                                first: t0.addingTimeInterval(w * 0.9), count: 7)
        #expect(SecurityTimeline.coalesce(batch, into: &rows))
        #expect(rows.count == 1)
        #expect(rows.first?.count == 8)
        // A batch whose first repeat came a window too late is its own row.
        let late = SecurityTimeline.repeatLine(event(t0.addingTimeInterval(w * 4), "x", key: "k"),
                                               first: t0.addingTimeInterval(w * 3), count: 2)
        #expect(!SecurityTimeline.coalesce(late, into: &rows))
        #expect(rows.count == 2)
        // The first time survives the log.
        let back = SecurityTimeline.event(fromLine: SecurityTimeline.line(batch)!)
        // (to the millisecond: a Double through JSON can lose the last digits)
        #expect(abs((back?.firstTime?.timeIntervalSince1970 ?? 0) - batch.firstTime!.timeIntervalSince1970) < 0.001)
        #expect(back?.count == 7)
        // One repeat is a plain line.
        let one = SecurityTimeline.repeatLine(event(t0, "x", key: "k"), first: t0, count: 1)
        #expect(one.firstTime == nil && one.count == nil)
    }
}
