import Foundation
import Testing
@testable import bromure_ac
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#endif

/// File transfer improvements: a download keeps several chunks in flight
/// instead of one round trip per chunk.
@Suite("Chunked downloads")
struct ChunkedDownloadTests {
    /// A fake guest file: answers reads after `latency`, tracking how many
    /// are outstanding at once.
    final class FakeFile: @unchecked Sendable {
        private let lock = NSLock()
        var bytes: Data
        let latency: UInt64
        let cap: Int?
        private(set) var inFlight = 0
        private(set) var maxInFlight = 0
        private(set) var reads = 0
        /// Called (under no lock) before answering a read at an offset.
        var onRead: ((Int64) -> Void)?
        /// Extra delay (ns) for a read at an offset.
        var delayFor: ((Int64) -> UInt64)?

        init(size: Int, latencyMs: UInt64 = 0, cap: Int? = nil) {
            bytes = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
            latency = latencyMs * 1_000_000
            self.cap = cap
        }

        func read(_ offset: Int64, _ length: Int) async throws -> ChunkedDownload.Chunk {
            lock.lock(); inFlight += 1; maxInFlight = max(maxInFlight, inFlight); reads += 1; lock.unlock()
            defer { lock.lock(); inFlight -= 1; lock.unlock() }
            if latency > 0 { try await Task.sleep(nanoseconds: latency) }
            if let d = delayFor?(offset), d > 0 { try await Task.sleep(nanoseconds: d) }
            onRead?(offset)
            lock.lock(); defer { lock.unlock() }
            let n = min(cap ?? length, length)
            let start = Int(min(offset, Int64(bytes.count)))
            let end = min(start + n, bytes.count)
            let size = Int64(bytes.count)
            return .init(data: bytes.subdata(in: start..<end), size: size, eof: Int64(end) >= size)
        }
    }

    /// Run a download into memory; returns the bytes.
    private func download(_ f: FakeFile, chunk: Int, parallel: Int = 4) async throws -> Data {
        var out = Data()
        try await ChunkedDownload.run(
            chunk: chunk, parallel: parallel,
            read: { try await f.read($0, $1) },
            write: { offset, data in
                let end = Int(offset) + data.count
                if out.count < end { out.append(Data(count: end - out.count)) }
                out.replaceSubrange(Int(offset)..<end, with: data)
            },
            progress: { _, _ in })
        return out
    }

    @Test("the file arrives byte for byte, with several reads in flight")
    func correctAndParallel() async throws {
        let f = FakeFile(size: 10 * 1000 + 123, latencyMs: 5)
        let got = try await download(f, chunk: 1000)
        #expect(got == f.bytes)
        #expect(f.maxInFlight == 4)
    }

    @Test("several chunks in flight beat one round trip per chunk")
    func faster() async throws {
        let serial = FakeFile(size: 16 * 1000, latencyMs: 30)
        var t = Date()
        _ = try await download(serial, chunk: 1000, parallel: 1)
        let serialTime = Date().timeIntervalSince(t)
        let piped = FakeFile(size: 16 * 1000, latencyMs: 30)
        t = Date()
        _ = try await download(piped, chunk: 1000)
        let pipedTime = Date().timeIntervalSince(t)
        #expect(serial.maxInFlight == 1)
        #expect(pipedTime < serialTime / 2, "\(pipedTime) vs \(serialTime)")
    }

    @Test("a guest that returns less than asked sets the chunk size")
    func cappedReads() async throws {
        let f = FakeFile(size: 5000, cap: 700)
        #expect(try await download(f, chunk: 2000) == f.bytes)
    }

    @Test("small and empty files take one read")
    func small() async throws {
        let one = FakeFile(size: 10)
        #expect(try await download(one, chunk: 1000) == one.bytes)
        #expect(one.reads == 1)
        let empty = FakeFile(size: 0)
        #expect(try await download(empty, chunk: 1000).isEmpty)
    }

    @Test("a file that grows meanwhile is read to its end")
    func grows() async throws {
        let f = FakeFile(size: 3000)
        var grown = false
        f.onRead = { offset in
            if offset >= 2000, !grown { grown = true; f.bytes.append(Data(repeating: 9, count: 1500)) }
        }
        let got = try await download(f, chunk: 1000, parallel: 1)
        #expect(got == f.bytes && got.count == 4500)
    }

    /// Finding (CWE-362): the read ending at the first size answered "eof"
    /// before an append; an earlier read, answered after it, saw the file
    /// bigger — and the download stopped without the appended bytes.
    @Test("an append seen by any read is read, even when the last chunk said end-of-file first")
    func appendRacesTheEnd() async throws {
        let f = FakeFile(size: 4000)
        // The read at 1000 answers last, after the file grew; the one at
        // 3000 (the end) answers first, before it did.
        f.delayFor = { $0 == 1000 ? 50_000_000 : 0 }
        f.onRead = { offset in
            if offset == 1000 { f.bytes.append(Data(repeating: 0xAB, count: 700)) }
        }
        let got = try await download(f, chunk: 1000, parallel: 4)
        #expect(got.count == 4700)
        #expect(got == f.bytes)
    }

    @Test("a file that shrinks or changes size under the reads fails instead of coming out stitched")
    func changes() async throws {
        let f = FakeFile(size: 8000)
        f.onRead = { offset in if offset == 3000 { f.bytes.removeLast(4000) } }
        await #expect(throws: ChunkedDownload.Failure.self) {
            _ = try await download(f, chunk: 1000, parallel: 1)
        }
    }
}

#if os(macOS)
/// Dragging a file out of the Files pane: the drop is a file promise the
/// Finder fulfils by asking for the file at a path of its choosing.
@MainActor
@Suite("Files pane drag-out")
struct FileDragOutTests {
    /// Finding (CWE-662): a receiver asking for the promised file's name
    /// from a background queue hit `MainActor.assumeIsolated` and crashed.
    @Test("the promised file's name can be asked for from a background queue")
    func nameOffMain() async {
        let drag = FilePromiseDrag(name: "report.pdf", fetch: { URL(fileURLWithPath: "/dev/null") })
        let provider = NSFilePromiseProvider(fileType: UTType.pdf.identifier, delegate: drag)
        let name = await withCheckedContinuation { (cont: CheckedContinuation<String, Never>) in
            DispatchQueue.global().async {
                precondition(!Thread.isMainThread)
                cont.resume(returning: drag.filePromiseProvider(provider, fileNameForType: UTType.pdf.identifier))
            }
        }
        #expect(name == "report.pdf")
    }

    @Test("a drop downloads the file from the machine to where it was dropped")
    func deliversToDrop() async throws {
        let blob = Data((0..<(13 * 1024 * 1024 + 5)).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        let m = FileExplorerModel()
        m.execProvider = { _, _, _ in "" }
        m.fileOpProvider = { _, op in
            guard op["op"] as? String == "read" else { return [:] }
            let off = Int((op["offset"] as? Int64) ?? Int64((op["offset"] as? Int) ?? 0))
            let len = min((op["length"] as? Int) ?? 0, blob.count - off)
            return ["data": blob.subdata(in: off..<(off + len)).base64EncodedString(),
                    "size": blob.count, "eof": off + len >= blob.count]
        }
        m.setLocation(profileID: UUID(), cwd: "/home/ubuntu/proj", repoRoot: nil)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("drop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dest = dir.appendingPathComponent("config.yaml")
        let fetch = try #require(m.downloader(for: "deploy/config.yaml"))
        try await FilePromiseDrag.deliver(fetch, to: dest)
        #expect(try Data(contentsOf: dest) == blob)
    }

    @Test("two saves of one file at once land under two names")
    func freeNames() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("save-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = FileManager.default.temporaryDirectory.appendingPathComponent("report-\(UUID().uuidString).txt")
        try Data("x".utf8).write(to: src)
        defer { try? FileManager.default.removeItem(at: src) }
        try Data("old".utf8).write(to: dir.appendingPathComponent(src.lastPathComponent))
        async let a = OffMainCopy.copyToFreeName(src, in: dir)
        async let b = OffMainCopy.copyToFreeName(src, in: dir)
        let (ua, ub) = try await (a, b)
        #expect(ua != ub)
        // Three visible files, no partial left.
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).count == 3)
        #expect(try Data(contentsOf: dir.appendingPathComponent(src.lastPathComponent)) == Data("old".utf8))
    }

    /// Finding: the copy to the drop's destination ran on the main actor —
    /// a big file or a slow volume froze the app for the whole copy.
    @Test("the copy to the destination runs off the main thread, and the main actor stays free meanwhile")
    func copyOffMain() async throws {
        final class Probe: @unchecked Sendable {
            var onMain: Bool?
            var copying = false
            /// The main actor answered while the copy was in progress.
            let mainAnswered = DispatchSemaphore(value: 0)
            var mainRanDuringCopy = false
            var done = false
        }
        let probe = Probe()
        // A slow volume: the copy waits (bounded) for the main actor to run
        // while it is in progress — which it never could if the copy held
        // the main thread.
        let slowCopier: @Sendable (URL, URL) throws -> Void = { src, dst in
            probe.onMain = Thread.isMainThread
            probe.copying = true
            probe.mainRanDuringCopy = probe.mainAnswered.wait(timeout: .now() + 5) == .success
            probe.copying = false
            try FileManager.default.copyItem(at: src, to: dst)
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("drop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = dir.appendingPathComponent("src.bin")
        try Data("payload".utf8).write(to: src)
        let ticker = Task { @MainActor in
            for _ in 0..<1000 where !probe.done {
                if probe.copying { probe.mainAnswered.signal(); return }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
        }
        try await OffMainCopy.$copier.withValue(slowCopier) {
            try await FilePromiseDrag.deliver({ src }, to: dir.appendingPathComponent("out.bin"))
        }
        probe.done = true
        await ticker.value
        #expect(probe.onMain == false)
        #expect(probe.mainRanDuringCopy)
        #expect(try Data(contentsOf: dir.appendingPathComponent("out.bin")) == Data("payload".utf8))
    }

    /// Finding (CWE-362): the file was fetched from whatever machine the
    /// pane showed when the receiver asked — possibly long after the drop.
    @Test("a drag's file comes from the machine it was dragged from, even after the pane moves on")
    func pinnedAtDragStart() async throws {
        let a = UUID(), b = UUID()
        final class Seen: @unchecked Sendable { var machines: [UUID] = [] }
        let seen = Seen()
        let m = FileExplorerModel()
        m.execProvider = { _, _, _ in "" }
        m.fileOpProvider = { pid, op in
            seen.machines.append(pid)
            let body = Data((pid == a ? "from A" : "from B").utf8)
            return ["data": body.base64EncodedString(), "size": body.count, "eof": true]
        }
        m.setLocation(profileID: a, cwd: "/home/ubuntu/proj", repoRoot: nil)
        let fetch = try #require(m.downloader(for: "notes.txt"))   // the drag starts
        m.setLocation(profileID: b, cwd: "/home/ubuntu/proj", repoRoot: nil)   // the pane moves on
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("drop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dest = dir.appendingPathComponent("notes.txt")
        try await FilePromiseDrag.deliver(fetch, to: dest)         // the receiver asks
        #expect(String(decoding: try Data(contentsOf: dest), as: UTF8.self) == "from A")
        #expect(seen.machines.allSatisfy { $0 == a })
    }
}
#endif

/// Finding (CWE-362): two Files-pane downloads of one file shared one cache
/// path — they wrote into each other, and a failed one deleted the copy the
/// other had returned.
@MainActor
@Suite("Files pane downloads of the same file")
struct FilesPaneConcurrentDownloadTests {
    final class Switch: @unchecked Sendable { var failing = false }

    private func model(blob: Data, fail: Switch) -> FileExplorerModel {
        let m = FileExplorerModel()
        m.execProvider = { _, _, _ in "" }
        m.fileOpProvider = { _, op in
            guard op["op"] as? String == "read" else { return [:] }
            let off = Int((op["offset"] as? Int64) ?? Int64((op["offset"] as? Int) ?? 0))
            if fail.failing, off > 0 { throw CocoaError(.fileReadUnknown) }
            let len = min((op["length"] as? Int) ?? 0, blob.count - off)
            try await Task.sleep(nanoseconds: 2_000_000)
            return ["data": blob.subdata(in: off..<(off + len)).base64EncodedString(),
                    "size": blob.count, "eof": off + len >= blob.count]
        }
        m.setLocation(profileID: UUID(), cwd: "/home/ubuntu/proj", repoRoot: nil)
        return m
    }

    @Test("a failed download leaves the copy another download returned")
    func failureKeepsOthersCopy() async throws {
        let blob = Data((0..<(13 * 1024 * 1024)).map { UInt8(truncatingIfNeeded: $0 &* 13) })
        let fail = Switch()
        let m = model(blob: blob, fail: fail)
        let first = try await m.download("big.bin")
        fail.failing = true
        await #expect(throws: (any Error).self) { _ = try await m.download("big.bin") }
        #expect(try Data(contentsOf: first) == blob)
        // No partial files left beside it.
        let siblings = try FileManager.default.contentsOfDirectory(atPath: first.deletingLastPathComponent().path)
        #expect(siblings == ["big.bin"])
    }

    /// Finding (CWE-362): a save's copy, now off the main actor, reads the
    /// cache file while a second download of the same file may run — which
    /// used to truncate and rewrite that file in place. Downloads now fill a
    /// file of their own and rename it over the cache entry: the copy in
    /// progress keeps reading the file it opened.
    @Test("a second download of the file doesn't disturb a slow copy of the first")
    func copyReadsAStableFile() async throws {
        let first = Data((0..<(7 * 1024 * 1024)).map { UInt8(truncatingIfNeeded: $0 &* 3) })
        let second = Data((0..<(7 * 1024 * 1024)).map { UInt8(truncatingIfNeeded: $0 &* 5 &+ 1) })
        final class Current: @unchecked Sendable { var blob = Data() }
        let current = Current()
        current.blob = first
        let m = FileExplorerModel()
        m.execProvider = { _, _, _ in "" }
        m.fileOpProvider = { _, op in
            guard op["op"] as? String == "read" else { return [:] }
            let blob = current.blob
            let off = Int((op["offset"] as? Int64) ?? Int64((op["offset"] as? Int) ?? 0))
            let len = min((op["length"] as? Int) ?? 0, blob.count - off)
            return ["data": blob.subdata(in: off..<(off + len)).base64EncodedString(),
                    "size": blob.count, "eof": off + len >= blob.count]
        }
        m.setLocation(profileID: UUID(), cwd: "/home/ubuntu/proj", repoRoot: nil)
        let local = try await m.download("shared.bin")

        // A slow destination: the copy opens its source, then takes its time.
        final class Gate: @unchecked Sendable { let opened = DispatchSemaphore(value: 0) }
        let gate = Gate()
        let slowCopier: @Sendable (URL, URL) throws -> Void = { src, dst in
            let h = try FileHandle(forReadingFrom: src)
            defer { try? h.close() }
            gate.opened.signal()
            Thread.sleep(forTimeInterval: 0.3)
            let data = try h.readToEnd() ?? Data()
            try data.write(to: dst)
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("save-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        async let saved1 = OffMainCopy.$copier.withValue(slowCopier) {
            try await OffMainCopy.copyToFreeName(local, in: dir)
        }
        // While it copies, the same file is downloaded again (changed meanwhile).
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async { gate.opened.wait(); c.resume() }
        }
        current.blob = second
        let again = try await m.download("shared.bin")
        let out = try await saved1
        #expect(try Data(contentsOf: out) == first)      // whole, unmixed
        #expect(try Data(contentsOf: again) == second)
    }

    @Test("two downloads of one file at once both deliver the whole file")
    func concurrentDownloads() async throws {
        let blob = Data((0..<(13 * 1024 * 1024)).map { UInt8(truncatingIfNeeded: $0 &* 29) })
        let m = model(blob: blob, fail: Switch())
        async let a = m.download("same.bin")
        async let b = m.download("same.bin")
        let (ua, ub) = try await (a, b)
        #expect(try Data(contentsOf: ua) == blob)
        #expect(try Data(contentsOf: ub) == blob)
    }
}

/// Finding: a file whose name is valid but long (241–255 bytes) couldn't be
/// saved — the transfer's temporary name was built from it, 15 bytes longer,
/// past the 255-byte limit of a path component.
@MainActor
@Suite("Long file names")
struct LongFileNameTests {
    private let longName = String(repeating: "n", count: 246) + ".txt"   // 250 bytes

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("long-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("a long name is saved, and a taken one gets a numbered name that still fits")
    func save() async throws {
        let src = try tempDir(), dst = try tempDir()
        defer { try? FileManager.default.removeItem(at: src); try? FileManager.default.removeItem(at: dst) }
        let file = src.appendingPathComponent(longName)
        try Data("x".utf8).write(to: file)
        let a = try await OffMainCopy.copyToFreeName(file, in: dst)
        #expect(a.lastPathComponent == longName)
        let b = try await OffMainCopy.copyToFreeName(file, in: dst)
        #expect(b.lastPathComponent != longName)
        #expect(b.lastPathComponent.utf8.count <= 255)
        #expect(b.lastPathComponent.hasSuffix(" 2.txt"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: dst.path).count == 2)
    }

    @Test("a numbered name is cut on whole characters, keeping the extension")
    func candidate() {
        let multibyte = String(repeating: "é", count: 125) + ".md"     // 253 bytes
        let c = DisplayDownloads.candidate(multibyte, 12)
        #expect(c.utf8.count <= 255)
        #expect(c.hasSuffix(" 12.md"))
        #expect(c.hasPrefix("é"))
        #expect(DisplayDownloads.candidate("short.txt", 3) == "short 3.txt")
        #expect(DisplayDownloads.candidate("short.txt", 1) == "short.txt")
    }

    @Test("a taken 255-byte name whose extension fills it still gets a numbered name that fits")
    func longExtension() async throws {
        let name = "a." + String(repeating: "x", count: 253)              // 255 bytes
        for n in [2, 10, 1000] {
            let c = DisplayDownloads.candidate(name, n)
            #expect(c.utf8.count <= 255)
            #expect(c.contains(" \(n)."))
        }
        let noExt = String(repeating: "z", count: 255)
        #expect(DisplayDownloads.candidate(noExt, 7).utf8.count == 255)
        #expect(DisplayDownloads.candidate(noExt, 7).hasSuffix(" 7"))
        #expect(DisplayDownloads.numbered(name, tag: " (1)").utf8.count <= 255)

        let src = try tempDir(), dst = try tempDir()
        defer { try? FileManager.default.removeItem(at: src); try? FileManager.default.removeItem(at: dst) }
        let file = src.appendingPathComponent(name)
        try Data("x".utf8).write(to: file)
        let a = try await OffMainCopy.copyToFreeName(file, in: dst)
        #expect(a.lastPathComponent == name)
        let b = try await OffMainCopy.copyToFreeName(file, in: dst)
        #expect(b.lastPathComponent != name)
        #expect(b.lastPathComponent.utf8.count <= 255)
        let c = try await OffMainCopy.copyToFreeName(file, in: dst)
        #expect(c.lastPathComponent.utf8.count <= 255)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dst.path).count == 3)
    }

    @Test("a long-named file sent by an agent downloads under its name")
    func sentFile() async throws {
        let blob = Data("payload".utf8)
        let reader = DisplayFileReader(read: { _, _ in nil }, op: { _ in
            ["data": blob.base64EncodedString(), "size": blob.count, "eof": true]
        })
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let dest = try await reader.download("/x", to: .unique(folder: dir, name: longName)) { _, _ in }
        #expect(dest.lastPathComponent == longName)
        #expect(try Data(contentsOf: dest) == blob)
    }

    @Test("a long-named file downloads from the machine")
    func download() async throws {
        let blob = Data("payload".utf8)
        let m = FileExplorerModel()
        m.execProvider = { _, _, _ in "" }
        m.fileOpProvider = { _, op in
            ["data": blob.base64EncodedString(), "size": blob.count, "eof": true]
        }
        m.setLocation(profileID: UUID(), cwd: "/home/ubuntu/proj", repoRoot: nil)
        let local = try await m.download(longName)
        #expect(local.lastPathComponent == longName)
        #expect(try Data(contentsOf: local) == blob)
    }
}
