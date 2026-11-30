import Foundation
import Testing
@testable import bromure_ac

/// Finding CWE-362: "Concurrent downloads of repeated send_file calls collide
/// on one temporary file". With each send its own download, two cards for the
/// same name could download at once: both picked the same "free" name before
/// either existed and wrote through the same `.<name>.bromure-download`, so
/// chunks interleaved, one deleted the other's partial file, or one replaced
/// the file the other card said was downloaded. Now each download writes a
/// temporary file of its own, created exclusively, and claims its final name
/// with an exclusive rename when it completes.
@Suite("Sent files: concurrent downloads of one name never collide")
struct DisplayDownloadCollisionTests {
    /// A reader serving `blob`, `chunk` bytes a call, yielding between calls
    /// so two downloads interleave; `onRead` runs before each read.
    private func reader(_ blob: Data, chunk: Int = 4096,
                        onRead: @escaping (Int) -> Void = { _ in }) -> DisplayFileReader {
        DisplayFileReader(read: { _, _ in nil }, op: { op in
            let off = (op["offset"] as? Int64).map(Int.init) ?? (op["offset"] as? Int) ?? 0
            onRead(off)
            await Task.yield()
            let len = min(chunk, blob.count - off)
            let data = blob.subdata(in: off..<(off + len))
            return ["data": data.base64EncodedString(), "size": blob.count, "eof": off + len >= blob.count]
        })
    }

    private func folder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func blob(_ seed: UInt8, _ count: Int = 64 * 1024) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 7) ^ seed })
    }

    @Test("two downloads of one name at once land intact under two names, nothing left behind")
    func concurrent() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = blob(0x11), b = blob(0x22, 80 * 1024)
        async let first = reader(a).download("/a", to: .unique(folder: dir, name: "TEST.json")) { _, _ in }
        async let second = reader(b).download("/b", to: .unique(folder: dir, name: "TEST.json")) { _, _ in }
        let (u1, u2) = try await (first, second)
        #expect(u1 != u2)
        #expect(try Data(contentsOf: u1) == a)
        #expect(try Data(contentsOf: u2) == b)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() == ["TEST 2.json", "TEST.json"])
    }

    @Test("a file that takes the name mid-download is never replaced")
    func nameTakenMeanwhile() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let taken = dir.appendingPathComponent("out.zip")
        let mine = blob(0x33)
        let landed = try await reader(mine, onRead: { off in
            if off > 0, !FileManager.default.fileExists(atPath: taken.path) {
                FileManager.default.createFile(atPath: taken.path, contents: Data("theirs".utf8))
            }
        }).download("/x", to: .unique(folder: dir, name: "out.zip")) { _, _ in }
        #expect(landed.lastPathComponent == "out 2.zip")
        #expect(try Data(contentsOf: taken) == Data("theirs".utf8))
        #expect(try Data(contentsOf: landed) == mine)
    }

    @Test("a failed download removes only its own partial file")
    func failureKeepsOthers() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let other = dir.appendingPathComponent(".out.zip.bromure-download")
        FileManager.default.createFile(atPath: other.path, contents: Data("another download".utf8))
        let failing = DisplayFileReader(read: { _, _ in nil }, op: { _ in ["error": "gone"] })
        await #expect(throws: DisplayFileReader.DownloadError.self) {
            try await failing.download("/x", to: .unique(folder: dir, name: "out.zip")) { _, _ in }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == [other.lastPathComponent])
        #expect(try Data(contentsOf: other) == Data("another download".utf8))
    }

    @Test("Save As (the user chose the name and agreed to replace it) replaces in one move")
    func exactReplaces() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("report.pdf")
        FileManager.default.createFile(atPath: url.path, contents: Data("old".utf8))
        let new = blob(0x44)
        let landed = try await reader(new).download("/x", to: .exact(url)) { _, _ in }
        #expect(landed == url)
        #expect(try Data(contentsOf: url) == new)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["report.pdf"])
    }

    @Test("candidate names: the name, then \"name 2\", keeping the extension")
    func candidates() {
        #expect(DisplayDownloads.candidate("TEST.json", 1) == "TEST.json")
        #expect(DisplayDownloads.candidate("TEST.json", 2) == "TEST 2.json")
        #expect(DisplayDownloads.candidate("Makefile", 3) == "Makefile 3")
    }
}
