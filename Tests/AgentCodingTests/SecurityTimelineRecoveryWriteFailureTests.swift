import Foundation
import Darwin
import Testing
@testable import bromure_ac

/// Finding CWE-778: "Recovery deletes buffered repeat journal after a failed
/// log write". Replaying a dead run's journal ignored a day log that
/// wouldn't open or take the write, and deleted the journal -- the only copy
/// -- anyway: those security events never reached the audit log. A write cut
/// short left a torn line that still "had" its batch, and the next line ran
/// into it. Now the journal goes only once every line is whole in its log.
@Suite("Security Timeline: a journal outlives a failed recovery write", .serialized)
struct SecurityTimelineRecoveryWriteFailureTests {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tl-rec-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// A dead run's journal (pid 99999) holding one repeat row's line.
    private func deadJournal(in dir: URL, at t: Date, batch: UUID = UUID()) throws -> (url: URL, line: Data, day: URL) {
        #expect(kill(99999, 0) != 0)
        var e = SecurityTimeline.Event(time: t, engine: "Firewall", condition: "api.example.com:443",
                                       decision: "allowed", kind: .allowed, profileID: UUID())
        e.coalesceKey = "egress_allow|x"
        e = SecurityTimeline.repeatLine(e, first: t.addingTimeInterval(-5), count: 4)
        e.rowID = UUID()
        let line = try #require(SecurityTimeline.line(e, batch: batch))
        let url = dir.appendingPathComponent(SecurityTimeline.journalPrefix + "99999")
        try line.write(to: url)
        let day = dir.appendingPathComponent(SecurityTimeline.dayFormatter.string(from: t) + ".jsonl")
        return (url, line, day)
    }

    @Test("a day log that can't be written: the journal stays, and a later launch logs it")
    func unwritableKeepsJournal() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date()
        let j = try deadJournal(in: dir, at: now)
        // The day log won't open (a directory in its place).
        try FileManager.default.createDirectory(at: j.day, withIntermediateDirectories: true)
        SecurityTimeline.recoverJournal(in: dir)
        #expect(FileManager.default.fileExists(atPath: j.url.path), "the journal went with its line unlogged")
        // Storage back: the next launch logs it, then drops the journal.
        try FileManager.default.removeItem(at: j.day)
        SecurityTimeline.recoverJournal(in: dir)
        #expect(!FileManager.default.fileExists(atPath: j.url.path))
        let rows = SecurityTimeline.load(from: dir, limit: 100, after: 0)
        #expect(rows.count == 1 && rows.first?.count == 4)
    }

    @Test("a torn line naming the batch isn't the batch logged; the whole line goes in after it")
    func tornLine() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date()
        let j = try deadJournal(in: dir, at: now)
        // A write cut short: half the line, no newline (the batch id is in it).
        try j.line.prefix(j.line.count - 8).write(to: j.day)
        #expect(SecurityTimeline.loggedBatches(in: j.day).isEmpty)
        SecurityTimeline.recoverJournal(in: dir)
        #expect(!FileManager.default.fileExists(atPath: j.url.path))
        let rows = SecurityTimeline.load(from: dir, limit: 100, after: 0)
        #expect(rows.count == 1 && rows.first?.count == 4, "the recovered line ran into the torn one")
        // And once whole, it isn't logged twice.
        try j.line.write(to: j.url)
        SecurityTimeline.recoverJournal(in: dir)
        #expect(SecurityTimeline.load(from: dir, limit: 100, after: 0).count == 1)
        #expect(!FileManager.default.fileExists(atPath: j.url.path))
    }

    /// Finding CWE-682: "Recovery counts a newline-truncated batch twice".
    @Test("a whole record whose newline didn't make it is logged: recovery doesn't add it again")
    func newlineTruncated() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date()
        let batch = UUID()
        let j = try deadJournal(in: dir, at: now, batch: batch)
        // The record went in whole; only its newline didn't.
        try j.line.dropLast().write(to: j.day)
        #expect(SecurityTimeline.loggedBatches(in: j.day) == [batch.uuidString])
        SecurityTimeline.recoverJournal(in: dir)
        #expect(!FileManager.default.fileExists(atPath: j.url.path))
        let rows = SecurityTimeline.load(from: dir, limit: 100, after: 0)
        #expect(rows.count == 1 && rows.first?.count == 4, "the batch was counted twice")
    }

    @Test("only what the loader shows counts as logged: a line it can't read is replayed")
    func loaderConsistent() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date()
        let batch = UUID()
        let j = try deadJournal(in: dir, at: now, batch: batch)
        // JSON naming the batch, newline and all, but no event the loader keeps.
        try Data("{\"b\":\"\(batch.uuidString)\"}\n".utf8).write(to: j.day)
        #expect(SecurityTimeline.loggedBatches(in: j.day).isEmpty)
        SecurityTimeline.recoverJournal(in: dir)
        let rows = SecurityTimeline.load(from: dir, limit: 100, after: 0)
        #expect(rows.count == 1 && rows.first?.count == 4, "the batch never reached the timeline")
    }

    @Test("appendLines: whole lines only, a newline after a torn one, false when it can't write")
    func appendLines() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let log = dir.appendingPathComponent("2026-01-01.jsonl")
        #expect(SecurityTimeline.appendLines(Data("{\"a\":1}\n".utf8), to: log, durable: true))
        try Data("{\"a\":1}\n{\"torn".utf8).write(to: log)
        #expect(SecurityTimeline.appendLines(Data("{\"b\":2}\n".utf8), to: log, durable: false))
        #expect(try String(contentsOf: log, encoding: .utf8) == "{\"a\":1}\n{\"torn\n{\"b\":2}\n")
        // Can't be opened: false, nothing pretended.
        let blocked = dir.appendingPathComponent("blocked.jsonl")
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        #expect(!SecurityTimeline.appendLines(Data("{}\n".utf8), to: blocked, durable: true))
        // A read-only folder: no log file can be created.
        let ro = dir.appendingPathComponent("ro")
        try FileManager.default.createDirectory(at: ro, withIntermediateDirectories: true)
        chmod(ro.path, 0o555); defer { chmod(ro.path, 0o755) }
        #expect(!SecurityTimeline.appendLines(Data("{}\n".utf8), to: ro.appendingPathComponent("x.jsonl"), durable: true))
    }

    @Test("appends racing on one log (the app's and the login agent's) all land whole")
    func concurrentAppends() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let log = dir.appendingPathComponent("2026-01-02.jsonl")
        let e = SecurityTimeline.Event(time: Date(), engine: "Firewall", condition: "x:443",
                                       decision: "allowed", kind: .allowed, profileID: UUID())
        let batches = (0..<200).map { _ in UUID() }
        let lines = batches.map { SecurityTimeline.line(e, batch: $0)! }
        DispatchQueue.concurrentPerform(iterations: 200) { i in
            _ = SecurityTimeline.appendLines(lines[i], to: log, durable: i % 10 == 0)
        }
        #expect(SecurityTimeline.loggedBatches(in: log) == Set(batches.map(\.uuidString)))
    }

    private func src(_ path: String) throws -> String {
        try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(path), encoding: .utf8)
    }

    @Test("recovery and the live log write both go through appendLines; the journal goes only when all is in")
    func wired() throws {
        let tl = try src("Sources/AgentCoding/SecurityTimeline.swift")
        #expect(tl.contains("if allIn { try? FileManager.default.removeItem(at: url) }"))
        #expect(tl.contains("if appendLines(out, to: file, durable: true) {"))
        #expect(tl.contains("let wrote = Self.appendLines(data, to: file, durable: batch != nil)"))
        #expect(!tl.contains("try? h.write(contentsOf: out)"))
        // Shared with the other process's appends: never cut back.
        #expect(!tl.contains("ftruncate("))
        #expect(tl.contains("open(file.path, O_RDWR | O_APPEND | O_CREAT | O_CLOEXEC, 0o644)"))
    }
}
