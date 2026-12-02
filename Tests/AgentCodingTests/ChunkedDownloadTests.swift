import Foundation
import Testing
@testable import bromure_ac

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

        init(size: Int, latencyMs: UInt64 = 0, cap: Int? = nil) {
            bytes = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
            latency = latencyMs * 1_000_000
            self.cap = cap
        }

        func read(_ offset: Int64, _ length: Int) async throws -> ChunkedDownload.Chunk {
            lock.lock(); inFlight += 1; maxInFlight = max(maxInFlight, inFlight); reads += 1; lock.unlock()
            defer { lock.lock(); inFlight -= 1; lock.unlock() }
            if latency > 0 { try await Task.sleep(nanoseconds: latency) }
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

    @Test("a file that shrinks or changes size under the reads fails instead of coming out stitched")
    func changes() async throws {
        let f = FakeFile(size: 8000)
        f.onRead = { offset in if offset == 3000 { f.bytes.removeLast(4000) } }
        await #expect(throws: ChunkedDownload.Failure.self) {
            _ = try await download(f, chunk: 1000, parallel: 1)
        }
    }
}
