import Foundation

/// Reads a file off a machine in chunks with several reads in flight.
///
/// A file op is a round trip: client → server → guest and back, with the
/// chunk base64-encoded in JSON at every hop. One chunk at a time, the
/// transfer ran at one chunk per round trip (about 10 MB/s to a remote
/// server). With `parallel` reads outstanding, the hops of different chunks
/// overlap and the link stays busy.
///
/// The first read learns the file's size and how much one read returns (a
/// guest may cap it below what was asked). The rest of the file is read
/// `parallel` chunks at a time and written at its offset. A file that grows
/// meanwhile is read on to its end; one that changes size under the reads
/// fails rather than come out stitched together.
enum ChunkedDownload {
    struct Chunk: Sendable {
        var data: Data
        /// The file's size as the guest saw it, when it said.
        var size: Int64?
        var eof: Bool
    }

    enum Failure: Error, LocalizedError {
        case changedDuringDownload
        var errorDescription: String? {
            NSLocalizedString("The file changed while it was being copied. Try again.", comment: "download")
        }
    }

    /// The reads a download keeps in flight.
    static let defaultParallel = 4

    /// Read the whole file. `read(offset, length)` fetches one chunk;
    /// `write(offset, data)` stores it (called on the caller's task, in no
    /// particular order); `progress(done, total)` reports bytes stored.
    /// Returns the bytes read.
    @discardableResult
    static func run(chunk: Int, parallel: Int = defaultParallel,
                    read: @escaping @Sendable (Int64, Int) async throws -> Chunk,
                    write: (Int64, Data) throws -> Void,
                    progress: (Int64, Int64?) async -> Void) async throws -> Int64 {
        let first = try await read(0, chunk)
        // More than was asked for isn't a chunk of this file.
        guard first.data.count <= chunk else { throw CocoaError(.fileReadCorruptFile) }
        try write(0, first.data)
        var done = Int64(first.data.count)
        await progress(done, first.size)
        if first.eof || first.data.isEmpty { return done }

        // The rest of the file as the guest sized it, in chunks of what one
        // read actually returns.
        let step = Int64(first.data.count)
        let size = first.size ?? done
        // The read that ended at `size` said end-of-file: nothing past it —
        // unless another read, answered later, saw the file bigger (an
        // append between the two): then read on from `size` regardless.
        var sawEnd = false
        var largestSize = size
        if size > done {
            var next = done
            try await withThrowingTaskGroup(of: (Int64, Chunk).self) { group in
                func launch() {
                    guard next < size else { return }
                    let offset = next
                    let length = Int(min(step, size - offset))
                    next += Int64(length)
                    group.addTask { (offset, try await read(offset, length)) }
                }
                for _ in 0..<max(1, parallel) { launch() }
                while let (offset, c) = try await group.next() {
                    // A short read or a smaller size: the file shrank, and
                    // the pieces wouldn't make one file. (A bigger size is a
                    // file still growing: read on below.)
                    let expected = Int(min(step, size - offset))
                    guard c.data.count == expected, (c.size ?? size) >= size else {
                        group.cancelAll()
                        throw Failure.changedDuringDownload
                    }
                    try write(offset, c.data)
                    done += Int64(c.data.count)
                    if let seen = c.size { largestSize = max(largestSize, seen) }
                    if offset + Int64(c.data.count) == size, c.eof { sawEnd = true }
                    await progress(done, size)
                    launch()
                }
            }
        }

        // Past the size the first read saw: a file still growing (a log) is
        // read on to its end, one chunk at a time, as before.
        if largestSize > size { sawEnd = false }
        while !sawEnd {
            try Task.checkCancellation()
            let c = try await read(done, chunk)
            if !c.data.isEmpty {
                try write(done, c.data)
                done += Int64(c.data.count)
                await progress(done, c.size ?? done)
            }
            if c.eof || c.data.isEmpty { break }
        }
        return done
    }

    /// A file-op reply as a chunk (`{"data": base64, "size", "eof"}`).
    static func chunk(fromReply r: [String: Any]) throws -> Chunk {
        guard let b64 = r["data"] as? String, let data = Data(base64Encoded: b64) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let size = (r["size"] as? Int64) ?? (r["size"] as? Int).map(Int64.init)
            ?? (r["size"] as? NSNumber).map { $0.int64Value }
        let eof = (r["eof"] as? Bool) ?? (r["eof"] as? Int).map { $0 != 0 } ?? data.isEmpty
        return Chunk(data: data, size: size, eof: eof)
    }
}

extension FileHandle {
    /// Write `data` at `offset` (a chunk that arrived out of order).
    func write(_ data: Data, at offset: Int64) throws {
        try seek(toOffset: UInt64(offset))
        try write(contentsOf: data)
    }
}

/// Copying a downloaded file to where the user wants it — a drop's
/// destination, ~/Downloads — off the main actor: a large file, or a slow
/// external or network volume, would otherwise freeze the app for the
/// whole copy.
enum OffMainCopy {
    /// What does the copying (tests watch which thread it runs on).
    /// Task-local, so a test's override reaches only the copies it starts
    /// (suites run in parallel). Read before the copy leaves the task.
    @TaskLocal static var copier: @Sendable (URL, URL) throws -> Void = {
        try FileManager.default.copyItem(at: $0, to: $1)
    }

    static func copy(_ src: URL, to dst: URL) async throws {
        let copier = copier
        try await Task.detached(priority: .userInitiated) { try copier(src, dst) }.value
    }

    /// Copy `src` into `folder` under its name, or "name 2", "name 3" … if
    /// taken. The name is claimed by the copy itself (it never replaces a
    /// file), so two saves of one file at once land under two names.
    static func copyToFreeName(_ src: URL, in folder: URL) async throws -> URL {
        let copier = copier
        return try await Task.detached(priority: .userInitiated) {
            // Copy to a private name first, then claim the visible one with
            // an exclusive rename: a name another save took meanwhile is
            // never shared or replaced.
            let partial = folder.appendingPathComponent(
                "." + src.lastPathComponent + "." + UUID().uuidString.prefix(8) + ".part")
            try copier(src, partial)
            let stem = src.deletingPathExtension().lastPathComponent
            let ext = src.pathExtension
            for n in 1...10_000 {
                let name = n == 1 ? src.lastPathComponent : (ext.isEmpty ? "\(stem) \(n)" : "\(stem) \(n).\(ext)")
                let dst = folder.appendingPathComponent(name)
#if os(macOS) || os(iOS)
                if renamex_np(partial.path, dst.path, UInt32(RENAME_EXCL)) == 0 { return dst }
                if errno == EEXIST { continue }
#else
                if !FileManager.default.fileExists(atPath: dst.path), rename(partial.path, dst.path) == 0 { return dst }
                if FileManager.default.fileExists(atPath: dst.path) { continue }
#endif
                try? FileManager.default.removeItem(at: partial)
                throw CocoaError(.fileWriteUnknown)
            }
            try? FileManager.default.removeItem(at: partial)
            throw CocoaError(.fileWriteFileExists)
        }.value
    }
}

