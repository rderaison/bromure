import Foundation

/// Copies a folder from this Mac into a guest folder over the guest file
/// service — for the file pane, a chat and the composer alike. It travels as
/// one gzipped tar the guest unpacks (`untar`, see `_untar_confined` in
/// bromure-agentd.py: any entry that would land outside the target is
/// skipped): a file-op round trip per file was minutes for a node_modules
/// over a remote link. A guest too old to unpack gets it file by file.
enum FolderUpload {
    /// Leave out extended attributes and macOS metadata (AppleDouble files):
    /// bsdtar on macOS takes --no-mac-metadata, GNU tar (Linux) only --no-xattrs.
    #if os(macOS)
    static let tarNoMetadataFlags = ["--no-mac-metadata", "--no-xattrs"]
    #else
    static let tarNoMetadataFlags = ["--no-xattrs"]
    #endif

    typealias FileOp = ([String: Any]) async throws -> [String: Any]

    /// Raw bytes per write, at most — the base64 stays under the guest's
    /// request cap. A copy starts smaller and grows with the link (`Pace`).
    private static let chunkBytes = 6 * 1024 * 1024

    /// How far a copy is.
    struct Progress: Equatable, Sendable {
        enum Phase: Sendable { case packing, copying, unpacking, waiting }
        var phase: Phase
        var done: Int64 = 0
        var total: Int64 = 0
        /// 0…1; nil while there's nothing to count.
        var fraction: Double? {
            guard phase == .copying || phase == .waiting else { return nil }
            return total > 0 ? min(1, Double(done) / Double(total)) : nil
        }
    }
    typealias OnProgress = @MainActor (Progress) -> Void

    /// Seconds a file op may take: the size of a file or a folder decides,
    /// not how long an answer usually takes. A piece on a slow uplink, an
    /// archive of many gigabytes to unpack.
    static func seconds(for op: [String: Any]) -> Int {
        // The machine may have to start first (AgentSessionEngine.ensureUp).
        if op["wake"] as? Bool == true { return 600 }
        switch op["op"] as? String {
        case "write": return 180
        case "untar", "rename", "remove": return 3600
        default: return 30
        }
    }

    /// `op` for one copy: its first request asks the host to start the
    /// workspace when it's off or suspended ("wake"), as a message does.
    /// Only until one is answered: a workspace the user stops in the middle
    /// of a copy stays stopped, and nothing is started to clean up in.
    static func waking(_ op: @escaping FileOp) -> FileOp {
        final class First: @unchecked Sendable { var done = false }
        let first = First()
        return { spec in
            guard !first.done, spec["op"] as? String != "remove" else { return try await op(spec) }
            var spec = spec
            spec["wake"] = true
            let r = try await op(spec)
            first.done = true
            return r
        }
    }

    /// How long a copy waits for a link that dropped. Counted in tries, not
    /// by the clock: a laptop that slept, or a phone app that was in the
    /// background, still gets all of them.
    struct Patience: Sendable {
        /// Seconds before each new try.
        var pauses: [Double]
        static let standard = Patience(pauses: [1, 2, 4, 8] + Array(repeating: 15, count: 19))   // 5 minutes
    }
    @TaskLocal static var patience = Patience.standard

    /// The link's trouble, not an answer: the same request may succeed in a
    /// moment. What the guest itself refused (a full disk, no permission)
    /// never is.
    static func isTransient(_ error: Error) -> Bool {
        #if !BROMURE_LINUX
        if error is ControlClient.ClientError { return true }
        #endif
        switch error as? GuestExecError {
        case .connectionFailed, .busy: return true
        case .commandFailed(_, let said):
            // The same, met by the server on its side of the link.
            let said = said.trimmingCharacters(in: .whitespacesAndNewlines)
            return [GuestExecError.connectionFailed, .busy].contains { $0.errorDescription == said }
        default: return false
        }
    }

    /// Raw bytes per piece, following the link: on a slow one a piece must
    /// not take minutes (nothing would move on screen, and a cut would lose
    /// more), on a fast one small pieces waste round trips.
    struct Pace {
        private(set) var bytes = 1024 * 1024
        mutating func took(_ seconds: Double) {
            if seconds < 1.5 { bytes = min(FolderUpload.chunkBytes, bytes * 2) }
            else if seconds > 8 { bytes = max(256 * 1024, bytes / 2) }
        }
    }

    /// The machine hasn't the room: said before the copy, not hours into it.
    struct NoRoom: LocalizedError {
        let name: String, need: Int64, free: Int64
        var errorDescription: String? {
            func size(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
            return String(format: NSLocalizedString("Not enough room for “%@”: it needs %@, and the machine has %@ free.",
                                                    comment: "file upload: name, size, free space"), name, size(need), size(free))
        }
    }
    /// Smaller copies aren't worth asking about.
    private static let roomCheckBytes: Int64 = 64 * 1024 * 1024

    private static func checkRoom(_ need: Int64, in dir: String, name: String, op: FileOp) async throws {
        // An agent without `space` can't say: the copy finds out.
        guard need >= roomCheckBytes, let r = try? await op(["op": "space", "path": dir]),
              let free = (r["free"] as? NSNumber)?.int64Value, free < need else { return }
        throw NoRoom(name: name, need: need, free: free)
    }

    /// `path` removed, also when the copy was cancelled.
    private static func discard(_ path: String, op: @escaping FileOp) async {
        await Task { _ = try? await op(["op": "remove", "path": path]) }.value
    }

    private static func size(of url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// Files that go ahead of a session's start or resume, whose own request
    /// they don't fit: into the drop folder, their guest paths back.
    static func landAhead(_ files: [DroppedFile], op: @escaping FileOp) async throws -> [String] {
        let op = waking(op)
        _ = try await op(["op": "mkdir", "path": GuestDrop.baseDir])
        let stamp = GuestDrop.stamp()
        var paths: [String] = []
        for (i, f) in files.enumerated() {
            let path = GuestDrop.path(index: i, name: "\(stamp)_\(f.name)")
            try await land(f, at: path, op: op)
            if f.isImage { DropImageStore.store(f.data, for: path) }
            paths.append(path)
        }
        return paths
    }

    /// Whether `files` need that: a big one, a folder (its size isn't known
    /// until it's packed), or too much together.
    static func goAhead(_ files: [DroppedFile], message: String?) -> Bool {
        files.contains { $0.file != nil || $0.folder != nil }
            || files.reduce(0) { $0 + DroppedFile.encodedLength(Int($1.byteCount)) } > ResumeDelivery.encodedBudget(message: message)
    }

    /// A dropped file at `path`, a name of its own nothing else uses: read
    /// from where it is a piece at a time, whatever its size. What a failed
    /// copy left is removed.
    static func land(_ f: DroppedFile, at path: String, op: @escaping FileOp,
                     progress: OnProgress? = nil) async throws {
        #if os(macOS) || BROMURE_LINUX
        if let folder = f.folder { try await upload(folder, into: path, op: op, progress: progress); return }
        if f.packedFolder { try await unpack(f.data, into: path, op: op); return }
        #endif
        do {
            if let file = f.file {
                try await checkRoom(size(of: file), in: (path as NSString).deletingLastPathComponent, name: f.name, op: op)
                try await writeChunks(.file(file), to: path, op: op, progress: progress)
            } else {
                try await writeChunks(.data(f.data), to: path, op: op, progress: progress)
            }
        } catch {
            await discard(path, op: op)
            throw error
        }
    }

#if os(macOS) || BROMURE_LINUX   // tar runs as a Process: the iOS/visionOS clients share only write()
    /// The contents of `src` into `guestDir` (created if need be). Returns
    /// how many entries the guest refused to unpack (links pointing outside
    /// the folder, devices…). `progress` gets a line to show while it runs.
    @discardableResult
    static func upload(_ src: URL, into guestDir: String, op: @escaping FileOp,
                       progress: OnProgress? = nil) async throws -> Int {
        let name = src.lastPathComponent
        await progress?(Progress(phase: .packing))
        let archive = try await tarball(of: src)
        defer { try? FileManager.default.removeItem(at: archive) }
        let guestArchive = "/tmp/bromure-drop-\(UUID().uuidString).tgz"
        // A fresh name, owner-only while it fills and until it's unpacked
        // (CWE-200): nothing to stage it beside.
        do {
            let need = size(of: archive)
            try await checkRoom(need, in: "/tmp", name: name, op: op)
            try await checkRoom(need, in: (guestDir as NSString).deletingLastPathComponent, name: name, op: op)
            try await writeChunks(.file(archive), to: guestArchive, op: op, progress: progress, staged: true)
        } catch {
            await discard(guestArchive, op: op)
            throw error
        }
        await progress?(Progress(phase: .unpacking))
        do {
            let resp = try await op(["op": "untar", "path": guestDir, "archive": guestArchive])
            return resp["skippedCount"] as? Int ?? 0
        } catch {
            // An agent without `untar` (a server not yet updated) — or one
            // that failed to unpack: copy it the slow way.
            await discard(guestArchive, op: op)
            try Task.checkCancellation()
            try await loose(src, to: guestDir, op: op, progress: progress)
            return 0
        }
    }

    /// `src` packed, as bytes — a folder dropped on a remote new-session
    /// screen travels to the server this way (`unpack` there).
    /// `maxBytes`: the archive's size is checked before it's read —
    /// `TooLarge.archive` past it, never loaded.
    static func packed(_ src: URL, maxBytes: Int? = nil) async throws -> Data {
        let archive = try await tarball(of: src)
        defer { try? FileManager.default.removeItem(at: archive) }
        if let maxBytes {
            let size = (try? FileManager.default.attributesOfItem(atPath: archive.path)[.size] as? Int) ?? nil
            guard let size, size <= maxBytes else { throw TooLarge.archive }
        }
        return try Data(contentsOf: archive)
    }

    enum TooLarge: Error { case archive }

    /// A folder `packed` elsewhere, unpacked into `guestDir`.
    static func unpack(_ archive: Data, into guestDir: String, op: @escaping FileOp) async throws {
        let guestArchive = "/tmp/bromure-drop-\(UUID().uuidString).tgz"
        do { try await writeChunks(.data(archive), to: guestArchive, op: op, progress: nil, staged: true) } catch {
            await discard(guestArchive, op: op)
            throw error
        }
        _ = try await op(["op": "untar", "path": guestDir, "archive": guestArchive])
    }

    /// `src`'s contents as a gzipped tar in a temporary file: links kept as
    /// links, no Finder metadata (no `._` files).
    private static func tarball(of src: URL) async throws -> URL {
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("bromure-drop-\(UUID().uuidString).tgz")
        // Cancelled while it packs a big folder: tar stops too.
        let p = Process()
        return try await withTaskCancellationHandler {
          try await Task.detached(priority: .userInitiated) {
            p.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            p.arguments = ["-czf", out.path] + Self.tarNoMetadataFlags + ["-C", src.path, "."]
            var env = ProcessInfo.processInfo.environment
            env["COPYFILE_DISABLE"] = "1"
            p.environment = env
            p.standardOutput = FileHandle.nullDevice
            let errPipe = Pipe()
            p.standardError = errPipe
            try p.run()
            let err = errPipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            guard p.terminationStatus == 0 else {
                try? FileManager.default.removeItem(at: out)
                if p.terminationReason == .uncaughtSignal { throw CancellationError() }
                throw GuestExecError.commandFailed(
                    exitCode: Int(p.terminationStatus), stderr: String(decoding: err, as: UTF8.self))
            }
            return out
          }.value
        } onCancel: {
            if p.isRunning { p.terminate() }
        }
    }
#endif

    /// One file onto `guestPath`, never left half-written: the bytes go to a
    /// hidden temp file beside it, which replaces `guestPath` in one atomic
    /// step (the guest's `rename`) only once all of it was read and written.
    /// A copy that fails part-way leaves a file already there untouched and
    /// removes the temp file. A guest agent too old for `rename` is refused
    /// (GuestTooOld) without `guestPath` ever being written; a destination
    /// whose DIRECTORY we may not write gets a direct write — see below.
    static func write(_ src: URL, to guestPath: String, label: String, op: @escaping FileOp,
                      progress: OnProgress?) async throws {
        let dir = (guestPath as NSString).deletingLastPathComponent
        try await checkRoom(size(of: src), in: dir, name: label, op: op)
        // Fixed length, whatever the destination's name: a name near the
        // 255-byte component limit is valid, and must not become an invalid
        // temp name (ENAMETOOLONG).
        let tmp = (dir as NSString).appendingPathComponent(".bromure-\(UUID().uuidString).part")
        // Did the guest accept a write to `tmp`? Only a write that SUCCEEDED
        // counts, so a refusal of the very first one — the create — leaves
        // this false.
        var tmpCreated = false
        var viaTmp = true
        do {
            // Owner-only while it fills (CWE-200): the file it replaces may
            // be private. `rename` gives it its final mode.
            try await writeChunks(.file(src), to: tmp, op: { spec in
                let result = try await op(spec)
                if (spec["op"] as? String) == "write" { tmpCreated = true }
                return result
            }, progress: progress, staged: true)
        } catch {
            await discard(tmp, op: op)
            // Writing a file does not need write access to its directory, but
            // CREATING a sibling of it does. A group-writable file in someone
            // else's directory is the ordinary case: the direct write this
            // replaced worked there, so refusing the upload is a regression.
            //
            // Narrow on purpose. Only when the guest refused AND nothing was
            // written: a denial part-way through must never become a direct
            // write, which is not atomic and would leave `guestPath` in
            // whatever state the failure left it.
            guard !tmpCreated, Self.refusedByFilesystem(error) else { throw error }
            NSLog("[upload] %@: cannot create a temp file in its directory (%@) — writing straight to it. NOT atomic: a copy that fails part-way leaves the destination incomplete.",
                  guestPath, "\(error)")
            viaTmp = false
        }
        if viaTmp {
            do {
                try await putInPlace(tmp, guestPath, op: op)
                return
            } catch {
                await discard(tmp, op: op)
                guard ("\(error) " + error.localizedDescription).localizedCaseInsensitiveContains("unknown file op") else { throw error }
            }
            throw GuestTooOld(name: (guestPath as NSString).lastPathComponent)
        }
        try await writeChunks(.file(src), to: guestPath, op: op, progress: progress)
    }

    /// The last step of a copy. The answer may be lost to the link after the
    /// guest did it: asked again, it then finds no temp file — which is its
    /// own doing, so the file is in place.
    private static func putInPlace(_ tmp: String, _ dest: String, op: FileOp) async throws {
        var pauses = patience.pauses[...], asked = false
        while true {
            do {
                _ = try await op(["op": "rename", "path": tmp, "dest": dest])
                return
            } catch {
                if asked, !isTransient(error), isMissing(error) { return }
                guard isTransient(error), let pause = pauses.popFirst() else { throw error }
                asked = true
                try await Task.sleep(nanoseconds: UInt64(pause * 1e9))
            }
        }
    }

    /// "No such file", as bromure-agentd.py (Python), a Mac Sidecar
    /// (strerror) or a Windows one says it — read from the start, before any
    /// path in it.
    private static func isMissing(_ error: Error) -> Bool {
        // (A Windows one names the step before: "chmod: The system cannot…".)
        let said = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: "^(chmod|rename): ", with: "", options: .regularExpression)
        return ["[errno 2]", "no such file", "the system cannot find"].contains { said.hasPrefix($0) }
    }

    /// A guest without `rename` (its agent predates it: a Bromure host older
    /// than 2026-11-25 serves it): the upload is refused before anything is
    /// written to the destination. Such a guest can only write it in place,
    /// and a copy that failed part-way would leave a truncated file under the
    /// final name that looks like a finished upload (CWE-459); its path-only
    /// `remove` can't clean that up safely either, since another drop may have
    /// finished at the same name meanwhile (CWE-362). The user is told to
    /// update Bromure where the VM runs (its agent is re-staged at each
    /// start). Mirrors GuestTooOld in web-client/src/core/remote/chunkedWrite.ts.
    struct GuestTooOld: LocalizedError {
        let name: String
        var errorDescription: String? {
            "Couldn't upload \(name): the Bromure running this workspace is too old to replace files safely, so nothing was changed. Update Bromure on that Mac, restart the workspace's VM, and try again."
        }
    }

    /// The filesystem refused: EPERM (1) or EACCES (13), read from the
    /// error's own shape, never from text that may hold a filename (CWE-20).
    /// - bromure-agentd.py's file ops end in `except Exception as e: return
    ///   {"error": str(e)}`, so an OSError arrives as Python's own text, which
    ///   STARTS with its errno: `[Errno 13] Permission denied: '/d/.f…'`. The
    ///   path after it is quoted with ' or " (Python picks " when the name
    ///   holds an apostrophe) and may say anything.
    /// - A Sidecar Mac (HostExec.swift) answers with strerror's text alone,
    ///   `Permission denied` / `Operation not permitted`, no path.
    /// A remote Mac relays the guest's message as is (automationGuestFileOp);
    /// an older one wrapped it in an enum dump, whose fixed prefix is skipped.
    /// Anything else is not a refusal: the direct-write fallback truncates the
    /// destination, so it must never run on a guess. Only the guest's message
    /// is read (`commandFailed`'s stderr, which is its localizedDescription),
    /// not `"\(error)"`, whose enum dump puts it mid-string. Mirrors
    /// permissionDenied() in web-client/src/core/remote/chunkedWrite.ts; keep
    /// the two in step.
    static func refusedByFilesystem(_ error: Error) -> Bool {
        let text = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        // A remote Mac older than this check relays the guest's error as the
        // enum dump `commandFailed(exitCode: 1, stderr: "[Errno 13] …")`: a
        // fixed prefix, after which the guest's message starts as above.
        let guest = text.replacingOccurrences(of: #"^commandFailed\(exitCode: -?\d+, stderr: ""#, with: "",
                                              options: .regularExpression)
        return guest.range(of: #"^\[errno (1|13)\] "#, options: [.regularExpression, .caseInsensitive]) != nil
            || text.range(of: #"^(permission denied|operation not permitted)$"#,
                          options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Foundation's copies of a piece go at once: kept until the task next
    /// waits, a big file's added up to all of it in memory.
    private static func drained<T>(_ work: () throws -> T) rethrows -> T {
        #if canImport(ObjectiveC)
        return try autoreleasepool(invoking: work)
        #else
        return try work()
        #endif
    }

    /// Where the bytes come from.
    private enum Source {
        case file(URL), data(Data)
    }

    /// One file, a piece at a time: a truncating first write, then each piece
    /// at its place (`offset`). Only one piece is in memory, whatever the
    /// size. A piece whose answer never came is sent again — once the guest
    /// has shown it takes a place (`size` in its answers): one that only
    /// appends would hold it twice, so there the copy fails, as it did.
    /// `staged`: an upload's staging file, created owner-only.
    private static func writeChunks(_ src: Source, to guestPath: String, op: FileOp,
                                    progress: OnProgress?, staged: Bool = false) async throws {
        var handle: FileHandle?
        let total: Int64
        switch src {
        case .file(let url):
            // Not readable is an error, never an empty file.
            handle = try FileHandle(forReadingFrom: url)
            total = size(of: url)
        case .data(let d): total = Int64(d.count)
        }
        defer { try? handle?.close() }
        var sent: Int64 = 0
        var pace = Pace()
        var first = true, placed = false
        await progress?(Progress(phase: .copying, total: total))
        while true {
            try Task.checkCancellation()
            let (count, encoded) = try drained { () throws -> (Int, String) in
                let data: Data
                switch src {
                case .file: data = try handle?.read(upToCount: pace.bytes) ?? Data()
                case .data(let d):
                    let from = d.startIndex + Int(sent)
                    data = d.subdata(in: from..<min(d.endIndex, from + pace.bytes))
                }
                return (data.count, data.base64EncodedString())
            }
            if count == 0 && !first { break }
            var w: [String: Any] = ["op": "write", "path": guestPath, "data": encoded, "append": !first]
            if first { if staged { w["staged"] = true } } else { w["offset"] = sent }
            var pauses = patience.pauses[...]
            while true {
                let begun = ProcessInfo.processInfo.systemUptime
                do {
                    let reply = try await op(w)
                    if first { placed = reply["size"] != nil }
                    pace.took(ProcessInfo.processInfo.systemUptime - begun)
                    break
                } catch {
                    guard first || placed, isTransient(error), let pause = pauses.popFirst() else { throw error }
                    await progress?(Progress(phase: .waiting, done: sent, total: total))
                    try await Task.sleep(nanoseconds: UInt64(pause * 1e9))
                }
            }
            sent += Int64(count)
            await progress?(Progress(phase: .copying, done: sent, total: max(total, sent)))
            first = false
        }
    }

#if os(macOS) || BROMURE_LINUX
    /// The file-by-file copy: a folder per mkdir, a file per write.
    private static func loose(_ src: URL, to guestDir: String, op: @escaping FileOp,
                              progress: OnProgress?) async throws {
        _ = try await op(["op": "mkdir", "path": guestDir])
        let children = (try? FileManager.default.contentsOfDirectory(
            at: src, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        for child in children {
            let dest = (guestDir as NSString).appendingPathComponent(child.lastPathComponent)
            if (try? child.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false {
                try await loose(child, to: dest, op: op, progress: progress)
            } else {
                try await write(child, to: dest, label: child.lastPathComponent, op: op, progress: progress)
            }
        }
    }
#endif
}
