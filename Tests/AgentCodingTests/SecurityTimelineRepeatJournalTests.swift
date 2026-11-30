import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

/// Finding CWE-778: "Buffered security timeline repeats disappear on an
/// unclean exit". A folded repeat waits up to five seconds in memory to go
/// down as one line, and only a normal quit flushed it: a crash, a force
/// quit or a power cut lost those repeats from the audit log. Now the held
/// repeats are journaled as they come, and the next launch logs what of the
/// journal the log lacks.
@Suite("Security Timeline: held repeats survive an unclean exit")
@MainActor
struct SecurityTimelineRepeatJournalTests {
    let pid = UUID()

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tl-jrn-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func event(_ t: Date, _ condition: String, key: String? = nil) -> SecurityTimeline.Event {
        var e = SecurityTimeline.Event(time: t, engine: "Firewall", condition: condition, decision: "allowed",
                                       kind: .allowed, profileID: pid)
        e.coalesceKey = key
        return e
    }

    private func journal(_ dir: URL) -> URL { dir.appendingPathComponent(SecurityTimeline.journalName) }

    /// A row and `n` repeats of it, the repeats left held (no flush, no quit).
    private func busy(_ tl: SecurityTimeline, repeats n: Int, at now: Date) {
        tl.append(event(now.addingTimeInterval(-100), "api.example.com:443", key: "egress_allow|x"))
        for i in 0..<n { tl.append(event(now.addingTimeInterval(-99 + Double(i)), "api.example.com:443", key: "egress_allow|x")) }
        tl.waitForDisk()
    }

    @Test("repeats held when the app dies come back at the next launch, counted")
    func crashKeepsRepeats() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let tl = SecurityTimeline(directory: dir)
        busy(tl, repeats: 40, at: Date())
        #expect(FileManager.default.fileExists(atPath: journal(dir).path), "the held repeats weren't journaled")
        // Without the journal the log has only the first line: the 40 are gone.
        #expect(SecurityTimeline.load(from: dir, limit: 5000, after: 0).first?.count == nil)

        // The app dies here: no flush. The next launch (this pid's journal is
        // a previous run's to it) logs them.
        let next = SecurityTimeline(directory: dir)
        #expect(next.events.count == 1)
        #expect(next.events.first?.count == 41)
        #expect(!FileManager.default.fileExists(atPath: journal(dir).path))
        // In the log now, not just in memory: a third launch finds them too.
        #expect(SecurityTimeline.load(from: dir, limit: 5000, after: 0).first?.count == 41)
    }

    @Test("a crash after the repeats were written but before the journal went counts them once")
    func crashAfterWrite() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let tl = SecurityTimeline(directory: dir)
        busy(tl, repeats: 7, at: Date())
        let left = try Data(contentsOf: journal(dir))
        tl.flushForQuit()
        #expect(!FileManager.default.fileExists(atPath: journal(dir).path), "a normal write leaves no journal")
        try left.write(to: journal(dir))            // as if it died before removing it
        let next = SecurityTimeline(directory: dir)
        #expect(next.events.first?.count == 8)
        #expect(!FileManager.default.fileExists(atPath: journal(dir).path))
    }

    @Test("the journal follows the count, and empties when they're written")
    func journalFollows() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let tl = SecurityTimeline(directory: dir)
        let now = Date()
        busy(tl, repeats: 3, at: now)
        func journaledCount() throws -> Int? {
            let line = try Data(contentsOf: journal(dir)).split(separator: 0x0A).first.map { Data($0) }
            return line.flatMap(SecurityTimeline.event(fromLine:))?.count
        }
        #expect(try journaledCount() == 3)
        tl.append(event(now.addingTimeInterval(-50), "api.example.com:443", key: "egress_allow|x"))
        tl.waitForDisk()
        #expect(try journaledCount() == 4)
        // A new row writes the held repeats first; the journal goes with them.
        tl.append(event(now.addingTimeInterval(-40), "denied b"))
        tl.waitForDisk()
        tl.waitForDisk()   // the journal rewrite the logged batch queued
        #expect(!FileManager.default.fileExists(atPath: journal(dir).path))
    }

    @Test("another running process's journal is its own: left alone")
    func liveProcessJournal() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        // launchd's pid: alive, and not ours.
        let other = dir.appendingPathComponent(SecurityTimeline.journalPrefix + "1")
        var e = SecurityTimeline.repeatLine(event(Date(), "x:443", key: "k"), first: Date().addingTimeInterval(-5), count: 3)
        e.rowID = UUID()
        try SecurityTimeline.line(e, batch: UUID())!.write(to: other)
        let tl = SecurityTimeline(directory: dir)
        #expect(tl.events.isEmpty)
        #expect(FileManager.default.fileExists(atPath: other.path))
    }

    @Test("a flush while a journal write is queued: the journal goes only after the repeats are in the log")
    func flushBehindQueuedJournal() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let tl = SecurityTimeline(directory: dir)
        final class Trace: @unchecked Sendable { let lock = NSLock(); var ops: [String] = [] }
        let trace = Trace()
        tl.diskTrace = { op in trace.lock.lock(); trace.ops.append(op); trace.lock.unlock() }
        let now = Date()
        tl.pauseDisk()
        tl.append(event(now.addingTimeInterval(-60), "a:443", key: "a"))
        tl.append(event(now.addingTimeInterval(-50), "a:443", key: "a"))   // held: a journal write queued
        tl.append(event(now.addingTimeInterval(-40), "denied b"))          // flushes the held repeat
        tl.resumeDisk()
        tl.waitForDisk()
        tl.waitForDisk()   // the journal rewrite the logged batch queued
        let ops = trace.ops
        let logged = try #require(ops.firstIndex(of: "log-repeats"), "\(ops)")
        // Before the fix the queued journal write ran first, saw nothing held,
        // and removed the journal: a crash there lost the repeat.
        #expect(!ops[..<logged].contains("journal-removed"), "\(ops)")
        #expect(ops.last == "log" || ops.contains("journal-removed"), "\(ops)")
        #expect(!FileManager.default.fileExists(atPath: journal(dir).path))
    }

    @Test("flushes overlapping on the disk queue: every batch is in the log or the journal at each write")
    func overlappingFlushes() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let tl = SecurityTimeline(directory: dir)
        let journalURL = journal(dir)
        /// The repeat batches on disk, journal and logs together.
        @Sendable func batches() -> (journal: Set<String>, logs: Set<String>) {
            func ids(_ data: Data?) -> Set<String> {
                Set((data ?? Data()).split(separator: 0x0A).compactMap {
                    (try? JSONSerialization.jsonObject(with: Data($0)) as? [String: Any])?["b"] as? String
                })
            }
            let logs = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
                .filter { $0.hasSuffix(".jsonl") }
                .reduce(into: Set<String>()) { $0.formUnion(ids(try? Data(contentsOf: dir.appendingPathComponent($1)))) }
            return (ids(try? Data(contentsOf: journalURL)), logs)
        }
        final class Seen: @unchecked Sendable { let lock = NSLock(); var ops: [String] = []; var bad: [String] = [] }
        let seen = Seen()
        tl.diskTrace = { op in
            let b = batches()
            seen.lock.lock(); defer { seen.lock.unlock() }
            seen.ops.append(op)
            // From the first write that concerns them, both batches must be
            // somewhere a crash leaves them: the log, or the journal.
            if seen.ops.contains(where: { $0 != "log" }), b.journal.union(b.logs).count < 2 {
                seen.bad.append("\(op): journal \(b.journal.count), logs \(b.logs.count)")
            }
        }
        let now = Date()
        tl.pauseDisk()
        tl.append(event(now.addingTimeInterval(-90), "a:443", key: "a"))
        tl.append(event(now.addingTimeInterval(-80), "a:443", key: "a"))   // held A
        tl.append(event(now.addingTimeInterval(-70), "denied x"))          // flush A
        tl.append(event(now.addingTimeInterval(-60), "c:443", key: "c"))
        tl.append(event(now.addingTimeInterval(-50), "c:443", key: "c"))   // held C
        tl.append(event(now.addingTimeInterval(-40), "denied y"))          // flush C, A's lines still queued
        tl.resumeDisk()
        tl.waitForDisk()
        tl.waitForDisk()   // the journal rewrite each logged batch queues
        #expect(seen.bad.isEmpty, "\(seen.bad) in \(seen.ops)")
        #expect(batches().logs.count == 2)
        #expect(!FileManager.default.fileExists(atPath: journalURL.path))
    }

    @Test("two launches recovering the same dead run's journal log it once")
    func concurrentRecovery() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        // A dead run: a pid that no process has (and one past the usual range).
        let dead = dir.appendingPathComponent(SecurityTimeline.journalPrefix + "99999")
        #expect(kill(99999, 0) != 0)
        let now = Date()
        var e = SecurityTimeline.repeatLine(event(now, "x:443", key: "k"), first: now.addingTimeInterval(-5), count: 3)
        e.rowID = UUID()
        try SecurityTimeline.line(e, batch: UUID())!.write(to: dead)
        await withTaskGroup(of: Void.self) { g in
            for _ in 0..<4 { g.addTask { SecurityTimeline.recoverJournal(in: dir) } }
        }
        let rows = SecurityTimeline.load(from: dir, limit: 5000, after: 0)
        #expect(rows.count == 1)
        #expect(rows.first?.count == 3)
        #expect(!FileManager.default.fileExists(atPath: dead.path))
    }
}
