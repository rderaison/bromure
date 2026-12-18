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

    /// Raw bytes per write — the base64 stays under the guest's request cap.
    private static let chunkBytes = 6 * 1024 * 1024

#if os(macOS) || BROMURE_LINUX   // tar runs as a Process: the iOS/visionOS clients share only write()
    /// The contents of `src` into `guestDir` (created if need be). Returns
    /// how many entries the guest refused to unpack (links pointing outside
    /// the folder, devices…). `progress` gets a line to show while it runs.
    @discardableResult
    static func upload(_ src: URL, into guestDir: String, op: FileOp,
                       progress: ((String) -> Void)? = nil) async throws -> Int {
        let name = src.lastPathComponent
        progress?(String(format: NSLocalizedString("Packing %@…",
                                                   comment: "a dropped folder is being archived"), name))
        let archive = try await tarball(of: src)
        defer { try? FileManager.default.removeItem(at: archive) }
        let guestArchive = "/tmp/bromure-drop-\(UUID().uuidString).tgz"
        // A fresh name, owner-only while it fills and until it's unpacked
        // (CWE-200): nothing to stage it beside.
        do {
            try await writeChunks(archive, to: guestArchive, label: name, op: op, progress: progress, staged: true)
        } catch {
            _ = try? await op(["op": "remove", "path": guestArchive])
            throw error
        }
        progress?(String(format: NSLocalizedString("Unpacking %@…",
                                                   comment: "a dropped folder is being unpacked in the VM"), name))
        do {
            let resp = try await op(["op": "untar", "path": guestDir, "archive": guestArchive])
            return resp["skippedCount"] as? Int ?? 0
        } catch {
            // An agent without `untar` (a server not yet updated) — or one
            // that failed to unpack: copy it the slow way.
            _ = try? await op(["op": "remove", "path": guestArchive])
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
    static func unpack(_ archive: Data, into guestDir: String, op: FileOp) async throws {
        let guestArchive = "/tmp/bromure-drop-\(UUID().uuidString).tgz"
        for w in GuestDrop.writeOps(guestPath: guestArchive, data: archive, staged: true) { _ = try await op(w) }
        _ = try await op(["op": "untar", "path": guestDir, "archive": guestArchive])
    }

    /// `src`'s contents as a gzipped tar in a temporary file: links kept as
    /// links, no Finder metadata (no `._` files).
    private static func tarball(of src: URL) async throws -> URL {
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("bromure-drop-\(UUID().uuidString).tgz")
        return try await Task.detached(priority: .userInitiated) {
            let p = Process()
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
                throw GuestExecError.commandFailed(
                    exitCode: Int(p.terminationStatus), stderr: String(decoding: err, as: UTF8.self))
            }
            return out
        }.value
    }
#endif

    /// One file onto `guestPath`, never left half-written: the bytes go to a
    /// hidden temp file beside it, which replaces `guestPath` in one atomic
    /// step (the guest's `rename`) only once all of it was read and written.
    /// A copy that fails part-way leaves a file already there untouched and
    /// removes the temp file. A guest agent too old for `rename` is refused
    /// (GuestTooOld) without `guestPath` ever being written; a destination
    /// whose DIRECTORY we may not write gets a direct write — see below.
    static func write(_ src: URL, to guestPath: String, label: String, op: FileOp,
                      progress: ((String) -> Void)?) async throws {
        let dir = (guestPath as NSString).deletingLastPathComponent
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
            try await writeChunks(src, to: tmp, label: label, op: { spec in
                let result = try await op(spec)
                if (spec["op"] as? String) == "write" { tmpCreated = true }
                return result
            }, progress: progress, staged: true)
        } catch {
            _ = try? await op(["op": "remove", "path": tmp])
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
                _ = try await op(["op": "rename", "path": tmp, "dest": guestPath])
                return
            } catch {
                _ = try? await op(["op": "remove", "path": tmp])
                guard ("\(error) " + error.localizedDescription).localizedCaseInsensitiveContains("unknown file op") else { throw error }
            }
            throw GuestTooOld(name: (guestPath as NSString).lastPathComponent)
        }
        try await writeChunks(src, to: guestPath, label: label, op: op, progress: progress)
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

    /// One file, chunked: a truncating first write, then appends. `staged`:
    /// an upload's staging file, created owner-only.
    private static func writeChunks(_ src: URL, to guestPath: String, label: String, op: FileOp,
                                    progress: ((String) -> Void)?, staged: Bool = false) async throws {
        guard let handle = try? FileHandle(forReadingFrom: src) else { return }
        defer { try? handle.close() }
        var first = true
        var sent: Int64 = 0
        while true {
            let data = handle.readData(ofLength: chunkBytes)
            if data.isEmpty && !first { break }
            var w: [String: Any] = ["op": "write", "path": guestPath,
                                    "data": data.base64EncodedString(), "append": !first]
            if staged && first { w["staged"] = true }
            _ = try await op(w)
            sent += Int64(data.count)
            progress?(String(format: NSLocalizedString("Copying %@ in… %@", comment: ""), label,
                             ByteCountFormatter.string(fromByteCount: sent, countStyle: .file)))
            first = false
            if data.count < chunkBytes { break }
        }
    }

#if os(macOS) || BROMURE_LINUX
    /// The file-by-file copy: a folder per mkdir, a file per write.
    private static func loose(_ src: URL, to guestDir: String, op: FileOp,
                              progress: ((String) -> Void)?) async throws {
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
