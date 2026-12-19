import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

/// Board task "A coding task must have the ability to have attached files":
/// files attached to a task are kept on the host, listed on the card, and
/// copied into the workspace when the task runs.
@Suite("Coding task attachments")
@MainActor
struct TaskAttachmentsTests {

    private func makeStore() -> (CodingTaskStore, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("task-attach-\(UUID().uuidString)", isDirectory: true)
        return (CodingTaskStore(fileURL: dir.appendingPathComponent("tasks.json")), dir)
    }

    private func backlogTask(_ store: CodingTaskStore) -> CodingTask {
        let t = CodingTask(title: "Implement the spec", details: "See the PDF.", profileID: UUID())
        store.upsert(t)
        return t
    }

    @Test("names: last path component, no control characters, no leading dots, never empty")
    func sanitize() {
        #expect(TaskAttachment.sanitizedName("report.pdf") == "report.pdf")
        #expect(TaskAttachment.sanitizedName("../../etc/passwd") == "passwd")
        #expect(TaskAttachment.sanitizedName("C:\\Users\\me\\notes.txt") == "notes.txt")
        #expect(TaskAttachment.sanitizedName(".env") == "env")
        #expect(TaskAttachment.sanitizedName("...") == "file")
        #expect(TaskAttachment.sanitizedName("a\u{1b}[31mb\n.txt") == "a[31mb.txt")
        #expect(TaskAttachment.sanitizedName("  ") == "file")
        #expect(TaskAttachment.sanitizedName("dir/") == "file")
        let long = String(repeating: "x", count: 500) + ".csv"
        let cut = TaskAttachment.sanitizedName(long)
        #expect(cut.count == 200 && cut.hasSuffix(".csv"))
    }

    /// Finding CWE-459, "Interrupted chunk uploads leave truncated files
    /// ready for dispatch": a file whose size was announced is attached only
    /// once all of it is in.
    @Test("an upload in pieces is attached only when whole; cut off, it's never on the task")
    func piecesPublishedWhole() throws {
        let (store, dir) = makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let t = backlogTask(store)
        let r = try store.beginUpload(to: t.id, name: "big.bin", isImage: false, expected: 6, first: Data("abc".utf8))
        #expect(r.attachment == nil)
        #expect(store.task(t.id)?.attachments == nil)          // nothing a start would stage
        #expect(store.attachedFiles(for: t.id).files.isEmpty)
        let more = try store.continueUpload(taskID: t.id, uploadID: r.id, data: Data("de".utf8))
        #expect(more.attachment == nil && more.received == 5)
        let done = try #require(try store.continueUpload(taskID: t.id, uploadID: r.id, data: Data("f".utf8)).attachment)
        #expect(done.id == r.id && done.size == 6 && done.name == "big.bin")
        #expect(store.task(t.id)?.attachments?.map(\.id) == [r.id])
        #expect(try Data(contentsOf: store.attachmentURL(taskID: t.id, attachmentID: r.id)) == Data("abcdef".utf8))
        #expect(!FileManager.default.fileExists(atPath: store.uploadURL(taskID: t.id, uploadID: r.id).path))
        #expect(store.pendingUploads.isEmpty)
    }

    @Test("an upload given up, overrun, abandoned or overtaken by the start leaves nothing behind")
    func piecesCleanedUp() throws {
        let (store, dir) = makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let t = backlogTask(store)
        // Given up (the client's remove).
        let a = try store.beginUpload(to: t.id, name: "a", isImage: false, expected: 4, first: Data("ab".utf8))
        try store.removeAttachment(taskID: t.id, attachmentID: a.id)
        #expect(store.pendingUploads[a.id] == nil)
        #expect(!FileManager.default.fileExists(atPath: store.uploadURL(taskID: t.id, uploadID: a.id).path))
        // More than announced.
        let b = try store.beginUpload(to: t.id, name: "b", isImage: false, expected: 3, first: Data("ab".utf8))
        #expect(throws: TaskAttachmentError.sizeMismatch) {
            try store.continueUpload(taskID: t.id, uploadID: b.id, data: Data("cd".utf8))
        }
        #expect(store.pendingUploads[b.id] == nil)
        #expect(throws: TaskAttachmentError.sizeMismatch) {
            try store.beginUpload(to: t.id, name: "c", isImage: false, expected: 1, first: Data("ab".utf8))
        }
        // Abandoned: expired after a while without a piece.
        let now = Date()
        let c = try store.beginUpload(to: t.id, name: "c", isImage: false, expected: 4, first: Data("ab".utf8), now: now)
        store.expireUploads(now: now.addingTimeInterval(CodingTaskStore.uploadExpiry + 1))
        #expect(store.pendingUploads[c.id] == nil)
        #expect(!FileManager.default.fileExists(atPath: store.uploadURL(taskID: t.id, uploadID: c.id).path))
        // The task started meanwhile: refused, dropped.
        let d = try store.beginUpload(to: t.id, name: "d", isImage: false, expected: 4, first: Data("ab".utf8))
        store.mutate(t.id) { $0.stage = .inProgress }
        #expect(throws: TaskAttachmentError.started) {
            try store.continueUpload(taskID: t.id, uploadID: d.id, data: Data("cd".utf8))
        }
        #expect(store.pendingUploads.isEmpty)
        #expect(store.task(t.id)?.attachments == nil)
        // A host restart forgot one under way: the next upload sweeps it.
        store.mutate(t.id) { $0.stage = .backlog }
        let e = try store.beginUpload(to: t.id, name: "e", isImage: false, expected: 4, first: Data("ab".utf8))
        let stray = store.uploadURL(taskID: t.id, uploadID: UUID())
        try Data("x".utf8).write(to: stray)
        _ = try store.beginUpload(to: t.id, name: "f", isImage: false, expected: 4, first: Data("ab".utf8))
        #expect(!FileManager.default.fileExists(atPath: stray.path))
        #expect(FileManager.default.fileExists(atPath: store.uploadURL(taskID: t.id, uploadID: e.id).path))
        // A whole file in one piece sweeps too.
        let stray2 = store.uploadURL(taskID: t.id, uploadID: UUID())
        try Data("x".utf8).write(to: stray2)
        _ = try store.beginUpload(to: t.id, name: "g", isImage: false, expected: 1, first: Data("g".utf8))
        #expect(!FileManager.default.fileExists(atPath: stray2.path))
    }

    @Test("over the control verbs: a first piece with its size answers pending, the last one attaches")
    func piecesOverCommands() throws {
        let (store, dir) = makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let t = backlogTask(store)
        let first = try #require(store.attachmentCommand(t.id, action: "attachments", body: [
            "name": "x.txt", "isImage": false, "size": 4, "data": Data("ab".utf8).base64EncodedString()]))
        #expect(first["pending"] as? Bool == true)
        #expect((first["attachments"] as? [[String: Any]])?.isEmpty == true)
        let id = try #require((first["attachment"] as? [String: Any])?["id"] as? String)
        let last = try #require(store.attachmentCommand(t.id, action: "attachments", body: [
            "append": id, "data": Data("cd".utf8).base64EncodedString()]))
        #expect(last["pending"] == nil)
        #expect((last["attachments"] as? [[String: Any]])?.count == 1)
        #expect(store.task(t.id)?.attachments?.first?.size == 4)
        // Whole in one piece: attached at once. No size: as before.
        let one = try #require(store.attachmentCommand(t.id, action: "attachments", body: [
            "name": "y.txt", "size": 1, "data": Data("y".utf8).base64EncodedString()]))
        #expect(one["pending"] == nil && (one["attachments"] as? [[String: Any]])?.count == 2)
        let legacy = try #require(store.attachmentCommand(t.id, action: "attachments", body: [
            "name": "z.txt", "data": Data("z".utf8).base64EncodedString()]))
        #expect((legacy["attachments"] as? [[String: Any]])?.count == 3)
    }

    /// Finding CWE-391, "Delegated tasks silently omit unreadable
    /// attachments": a file whose stored copy is gone is named, by
    /// attachment -- one sharing its name with a readable one included.
    @Test("an attachment whose stored copy is gone is reported by name, not dropped")
    func unreadableReported() throws {
        let (store, _) = makeStore()
        let t = backlogTask(store)
        let a = try store.addAttachment(to: t.id, name: "spec.md", data: Data("v1".utf8), isImage: false)
        _ = try store.addAttachment(to: t.id, name: "spec.md", data: Data("v2".utf8), isImage: false)
        _ = try store.addAttachment(to: t.id, name: "notes.txt", data: Data("n".utf8), isImage: false)
        var got = store.attachedFiles(for: t.id)
        #expect(got.files.count == 3 && got.unreadable.isEmpty)
        try FileManager.default.removeItem(at: store.attachmentURL(taskID: t.id, attachmentID: a.id))
        got = store.attachedFiles(for: t.id)
        #expect(got.files.map(\.name).sorted() == ["notes.txt", "spec.md"])
        #expect(got.unreadable == ["spec.md"])
        let why = TaskDispatcher.unreadableAttachments(got.unreadable)
        #expect(why.contains("spec.md"))
    }

    @Test("add keeps the bytes on the host, the metadata on the task; remove deletes both")
    func addRemove() throws {
        let (store, dir) = makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let t = backlogTask(store)
        let a = try store.addAttachment(to: t.id, name: "../spec.pdf", data: Data("pdf".utf8), isImage: false)
        #expect(a.name == "spec.pdf" && a.size == 3)
        #expect(store.task(t.id)?.attachments == [a])
        let url = store.attachmentURL(taskID: t.id, attachmentID: a.id)
        #expect(url.path.hasPrefix(dir.appendingPathComponent("task-attachments").path))
        #expect(try Data(contentsOf: url) == Data("pdf".utf8))
        #expect(store.attachedFiles(for: t.id).files == [DroppedFile(name: "spec.pdf", data: Data("pdf".utf8), isImage: false)])
        // Persisted: a reload sees it.
        let reloaded = CodingTaskStore(fileURL: dir.appendingPathComponent("tasks.json"))
        #expect(reloaded.task(t.id)?.attachments == [a])

        try store.removeAttachment(taskID: t.id, attachmentID: a.id)
        #expect(store.task(t.id)?.attachments == nil)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(throws: TaskAttachmentError.unknownAttachment) {
            try store.removeAttachment(taskID: t.id, attachmentID: a.id)
        }
    }

    @Test("limits: count, size; refused once the task has started; unknown task")
    func limits() throws {
        let (store, dir) = makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let t = backlogTask(store)
        #expect(TaskAttachment.maxBytes == DroppedFile.maxBytes)
        for i in 0..<TaskAttachment.maxCount {
            try store.addAttachment(to: t.id, name: "f\(i).txt", data: Data([1]), isImage: false)
        }
        #expect(throws: TaskAttachmentError.tooMany) {
            try store.addAttachment(to: t.id, name: "one-more.txt", data: Data([1]), isImage: false)
        }
        // A piece that would take a file past the cap is refused.
        let first = try #require(store.task(t.id)?.attachments?.first)
        store.mutate(t.id) { $0.attachments?[0].size = TaskAttachment.maxBytes }
        #expect(throws: TaskAttachmentError.tooLarge) {
            try store.appendAttachment(taskID: t.id, attachmentID: first.id, data: Data([1]))
        }
        store.mutate(t.id) { $0.stage = .inProgress }
        #expect(throws: TaskAttachmentError.started) {
            try store.addAttachment(to: t.id, name: "late.txt", data: Data([1]), isImage: false)
        }
        #expect(throws: TaskAttachmentError.started) {
            try store.removeAttachment(taskID: t.id, attachmentID: first.id)
        }
        #expect(throws: TaskAttachmentError.unknownTask) {
            try store.addAttachment(to: UUID(), name: "x", data: Data(), isImage: false)
        }
    }

    @Test("pieces append to an attachment; its size follows")
    func append() throws {
        let (store, dir) = makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let t = backlogTask(store)
        let a = try store.addAttachment(to: t.id, name: "log.txt", data: Data("abc".utf8), isImage: false)
        let b = try store.appendAttachment(taskID: t.id, attachmentID: a.id, data: Data("def".utf8))
        #expect(b.size == 6 && store.task(t.id)?.attachments?.first?.size == 6)
        #expect(try Data(contentsOf: store.attachmentURL(taskID: t.id, attachmentID: a.id)) == Data("abcdef".utf8))
    }

    @Test("deleting the task deletes its files")
    func deleteWithTask() throws {
        let (store, dir) = makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let t = backlogTask(store)
        try store.addAttachment(to: t.id, name: "a.txt", data: Data([1, 2]), isImage: false)
        #expect(FileManager.default.fileExists(atPath: store.attachmentsFolder(t.id).path))
        store.remove(t.id)
        #expect(!FileManager.default.fileExists(atPath: store.attachmentsFolder(t.id).path))
    }

    @Test("an upsert never changes attachments: a stale editor copy or a client's echo")
    func upsertKeepsAttachments() throws {
        let (store, dir) = makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let t = backlogTask(store)          // the editor's copy, from before the file
        let a = try store.addAttachment(to: t.id, name: "a.txt", data: Data([1]), isImage: false)
        var edited = t
        edited.title = "Renamed"
        store.upsert(edited)
        #expect(store.task(t.id)?.attachments == [a] && store.task(t.id)?.title == "Renamed")
        // A new task can't arrive with metadata for files that aren't here.
        var forged = CodingTask(title: "New", profileID: UUID())
        forged.attachments = [TaskAttachment(name: "ghost", size: 9, isImage: false)]
        store.upsert(forged)
        #expect(store.task(forged.id)?.attachments == nil)
    }

    @Test("the editor's save: the task, files removed, files added; refusals said")
    func editorSave() throws {
        let (store, dir) = makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let t = CodingTask(title: "New", profileID: UUID())
        #expect(store.save(t, adding: [DroppedFile(name: "a.txt", data: Data([1]), isImage: false)],
                           removing: []) == nil)
        let a = try #require(store.task(t.id)?.attachments?.first)
        #expect(store.save(t, adding: [DroppedFile(name: "b.png", data: Data([2]), isImage: true)],
                           removing: [a.id]) == nil)
        #expect(store.task(t.id)?.attachments?.map(\.name) == ["b.png"])
        var started = t
        started.stage = .inProgress
        store.upsert(started)
        let why = store.save(started, adding: [DroppedFile(name: "c.txt", data: Data([3]), isImage: false)], removing: [])
        #expect(why?.contains("c.txt") == true)
    }

    private static func decode(_ doc: [String: Any]) -> CodingTask? {
        guard let data = try? JSONSerialization.data(withJSONObject: doc) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(CodingTask.self, from: data)
    }

    private static func doc(_ t: CodingTask) -> [String: Any] {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        let data = try! enc.encode(t)
        return try! JSONSerialization.jsonObject(with: data) as! [String: Any]
    }

    @Test("POST /tasks doc: files with bytes are attached, echoed metadata ignored, bad data refused")
    func upsertDoc() throws {
        let (store, dir) = makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let t = CodingTask(title: "From a client", profileID: UUID())
        var d = Self.doc(t)
        d["attachments"] = [["name": "notes.md", "data": Data("# hi".utf8).base64EncodedString(), "isImage": false]]
        guard case .success(let saved) = store.upsert(doc: d, decode: Self.decode) else {
            Issue.record("refused"); return
        }
        #expect(saved.attachments?.map(\.name) == ["notes.md"])
        // The client's next save echoes the metadata back: nothing changes.
        var again = Self.doc(saved)
        again["title"] = "Renamed"
        guard case .success(let resaved) = store.upsert(doc: again, decode: Self.decode) else {
            Issue.record("refused"); return
        }
        #expect(resaved.attachments == saved.attachments && resaved.title == "Renamed")
        var bad = Self.doc(t)
        bad["attachments"] = [["name": "x", "data": "%%%not base64"]]
        #expect(throws: Never.self) { _ = store.upsert(doc: bad, decode: Self.decode) }
        if case .success = store.upsert(doc: bad, decode: Self.decode) { Issue.record("bad base64 taken") }
        #expect(store.task(t.id)?.attachments?.count == 1)
    }

    @Test("/tasks/<id>/attachments verbs: add, append, remove; started tasks refuse")
    func commands() throws {
        let (store, dir) = makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let t = backlogTask(store)
        #expect(store.attachmentCommand(t.id, action: "start", body: [:]) == nil)
        let added = try #require(store.attachmentCommand(t.id, action: "attachments", body: [
            "name": "big.bin", "data": Data([1, 2]).base64EncodedString(), "isImage": false]))
        let a = try #require(added["attachment"] as? [String: Any])
        let aid = try #require(a["id"] as? String)
        #expect(a["name"] as? String == "big.bin" && a["size"] as? Int == 2)
        let more = try #require(store.attachmentCommand(t.id, action: "attachments", body: [
            "append": aid, "data": Data([3]).base64EncodedString()]))
        #expect((more["attachment"] as? [String: Any])?["size"] as? Int == 3)
        #expect(store.attachmentCommand(t.id, action: "attachments", body: ["name": "x"])?["error"] != nil)
        #expect(store.attachmentCommand(t.id, action: "attachments/not-a-uuid", body: [:])?["error"] != nil)
        // The bare item names the file, it doesn't take it off (a GET's path).
        #expect(store.attachmentCommand(t.id, action: "attachments/\(aid)", body: [:])?["error"] != nil)
        let removed = try #require(store.attachmentCommand(t.id, action: "attachments/\(aid)/remove", body: [:]))
        #expect(removed["ok"] as? Bool == true && (removed["attachments"] as? [Any])?.isEmpty == true)
        store.mutate(t.id) { $0.stage = .testing }
        let late = store.attachmentCommand(t.id, action: "attachments", body: [
            "name": "late", "data": Data([1]).base64EncodedString()])
        #expect(late?["error"] as? String == TaskAttachmentError.started.message)
    }

    @Test("the run's brief lists where the files are, after the description")
    func prompt() {
        let task = CodingTask(title: "Fix it", details: "Details here.", profileID: UUID())
        let p = CodingTaskEngine.prompt(for: task, attached: ["/home/ubuntu/.bromure/drops/0_x_log.txt"],
                                        notAttached: ["gone.bin"])
        #expect(p.contains("Attached files (copied onto your machine for this task):\n- /home/ubuntu/.bromure/drops/0_x_log.txt"))
        #expect(p.contains("couldn't be copied onto your machine: gone.bin"))
        #expect(p.range(of: "Details here.")!.lowerBound < p.range(of: "Attached files")!.lowerBound)
        #expect(p.range(of: "Attached files")!.lowerBound < p.range(of: "Operating notes")!.lowerBound)
        #expect(!CodingTaskEngine.prompt(for: task).contains("Attached files"))
        #expect(CodingTask.attachedFilesSection([]) == nil)
        // The launch hands the brief to the guest's worktree run.
        let args = CodingTaskEngine.launchArgs(guestPath: "~/r", slug: "s", task: task, brief: p)
        #expect(args == ["~/r", "s", "Fix it", task.tool.rawValue, p, "task"])
    }

    @Test("staging copies files into the drop folder and says which didn't land")
    func stage() async {
        var writes: [String] = []
        let staged = await AgentSessionEngine.stage([
            DroppedFile(name: "a.txt", data: Data("a".utf8), isImage: false),
            DroppedFile(name: "b.txt", data: Data("b".utf8), isImage: false),
        ]) { op, _ in
            if op["op"] as? String == "write", let path = op["path"] as? String {
                if path.hasSuffix("b.txt") { throw GuestExecError.connectionFailed }
                writes.append(path)
            }
            return [:]
        }
        #expect(staged.paths.count == 1 && staged.paths[0].hasPrefix(GuestDrop.baseDir + "/0_"))
        #expect(staged.paths[0].hasSuffix("_a.txt") && writes == staged.paths)
        #expect(staged.failed == ["b.txt"])
    }

    #if !canImport(ACLinux)   // the fat client and the Mac's server (Linux: TaskBoardRouteLinuxTests)
    @Test("a fat client uploads a file in pieces that fit the host's request cap")
    func chunks() {
        #expect(RemoteHostController.attachmentChunks(0) == [0..<0])
        #expect(RemoteHostController.attachmentChunks(10, chunk: 4) == [0..<4, 4..<8, 8..<10])
        // A piece's base64 stays under the 16 MB request body.
        #expect(DroppedFile.encodedLength(RemoteHostController.attachmentChunk) < 12 * 1024 * 1024)
    }

    /// One request over the control socket: status and JSON body.
    nonisolated private static func call(_ socketPath: String, _ method: String, _ path: String,
                                         _ body: [String: Any]? = nil) throws -> (Int, [String: Any]) {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            socketPath.utf8CString.withUnsafeBytes { raw.copyMemory(from: UnsafeRawBufferPointer(rebasing: $0.prefix(raw.count))) }
        }
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        try #require(ok == 0)
        let json = try body.map { try JSONSerialization.data(withJSONObject: $0) } ?? Data()
        let head = "\(method) \(path) HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\nContent-Length: \(json.count)\r\nConnection: close\r\n\r\n"
        let req = Data(head.utf8) + json
        _ = req.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        var reply = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(fd, &buf, buf.count)
            if n <= 0 { break }
            reply.append(contentsOf: buf[0..<n])
        }
        let text = String(decoding: reply, as: UTF8.self)
        let status = Int(text.split(separator: " ").dropFirst().first ?? "") ?? 0
        let bodyText = text.range(of: "\r\n\r\n").map { String(text[$0.upperBound...]) } ?? ""
        let obj = (try? JSONSerialization.jsonObject(with: Data(bodyText.utf8))) as? [String: Any] ?? [:]
        return (status, obj)
    }

    /// Finding CWE-362, "Final assignment POST can resurrect a deleted task
    /// or revert concurrent edits": after the files went up, the client
    /// POSTed the whole pre-upload document again. Now only the assignment
    /// goes, onto the task as it is.
    @Test("after the uploads only the assignment is sent: edits made meanwhile stay, a task deleted meanwhile stays gone")
    func finalAssignOnly() async throws {
        let (store, dir) = makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sock = NSTemporaryDirectory() + "tf-\(UUID().uuidString.prefix(6)).sock"
        let server = ACAutomationServer(unixSocketPath: sock)
        nonisolated(unsafe) var upserts = 0
        // What another client does while the first file goes up.
        nonisolated(unsafe) var meanwhile: ((UUID) -> Void)?
        server.onUpsertTask = { doc in
            MainActor.assumeIsolated {
                upserts += 1
                if case .success = store.upsert(doc: doc, decode: Self.decode) { return true }
                return false
            }
        }
        server.onTaskCommand = { id, action, body in
            MainActor.assumeIsolated {
                // As the app: an unknown task first, then the routes.
                guard let t = store.task(id) else { return ["error": "unknown task"] }
                if action == "assign" {
                    guard t.stage == .backlog || t.stage == .planning else {
                        return ["error": TaskDispatcher.assignRefusal]
                    }
                    let a = TaskAssignment(kind: .session, id: UUID(uuidString: body["id"] as? String ?? "") ?? UUID(),
                                           label: body["label"] as? String ?? "")
                    store.mutate(id) { $0.assignment = a }
                    return ["ok": true]
                }
                let r = store.attachmentCommand(id, action: action, body: body) ?? ["error": "unknown action"]
                if let m = meanwhile { meanwhile = nil; m(id) }
                return r
            }
        }
        server.start()
        defer { server.stop(); unlink(sock) }
        try await Task.sleep(for: .milliseconds(200))
        let client = ControlClient(socketPath: sock)
        let file = DroppedFile(name: "spec.md", data: Data("spec".utf8), isImage: false)

        // Edited by someone else while the file went up.
        var t = CodingTask(title: "Mine", profileID: UUID())
        t.assignment = TaskAssignment(kind: .session, id: UUID(), label: "@hot")
        meanwhile = { id in store.mutate(id) { $0.title = "Theirs"; $0.details = "edited" } }
        let doc1 = Self.doc(t), task1 = t
        let why1 = await Task.detached {
            RemoteHostController.sendTask(task1, doc: doc1, adding: [file], removing: [], client: client)
        }.value
        #expect(why1 == nil)
        #expect(upserts == 1)   // the document once, before the files
        #expect(store.task(t.id)?.title == "Theirs")
        #expect(store.task(t.id)?.details == "edited")
        #expect(store.task(t.id)?.assignment?.label == "@hot")
        #expect(store.task(t.id)?.attachments?.count == 1)

        // Deleted while the file went up: not brought back.
        upserts = 0
        var u = CodingTask(title: "Gone", profileID: UUID())
        u.assignment = TaskAssignment(kind: .session, id: UUID(), label: "@hot")
        meanwhile = { id in store.remove(id) }
        let doc2 = Self.doc(u), task2 = u
        let why2 = await Task.detached {
            RemoteHostController.sendTask(task2, doc: doc2, adding: [file], removing: [], client: client)
        }.value
        #expect(why2 == "unknown task")
        #expect(upserts == 1)
        #expect(store.task(u.id) == nil)

        // Started meanwhile: the host says so, the task keeps its state.
        var v = CodingTask(title: "Started", profileID: UUID())
        v.assignment = TaskAssignment(kind: .session, id: UUID(), label: "@hot")
        meanwhile = { id in store.mutate(id) { $0.stage = .inProgress } }
        let doc3 = Self.doc(v), task3 = v
        let why3 = await Task.detached {
            RemoteHostController.sendTask(task3, doc: doc3, adding: [file], removing: [], client: client)
        }.value
        #expect(why3 == TaskDispatcher.assignRefusal)
        #expect(store.task(v.id)?.stage == .inProgress)
        #expect(store.task(v.id)?.assignment == nil)
    }
    #endif

    /// Finding CWE-650, "GET requests delete task attachments": the method
    /// and the path name the command together.
    @Test("a task route's command needs its method: GET/PUT run nothing, DELETE only the task or a file")
    func routeActions() {
        let id = UUID().uuidString, aid = UUID().uuidString
        #expect(CodingTaskStore.routeAction(method: "POST", rest: "\(id)/start") == "start")
        #expect(CodingTaskStore.routeAction(method: "POST", rest: "\(id)/attachments") == "attachments")
        #expect(CodingTaskStore.routeAction(method: "POST", rest: "\(id)/attachments/\(aid)/remove") == "attachments/\(aid)/remove")
        #expect(CodingTaskStore.routeAction(method: "DELETE", rest: id) == "delete")
        #expect(CodingTaskStore.routeAction(method: "DELETE", rest: "\(id)/attachments/\(aid)") == "attachments/\(aid)/remove")
        for (m, r) in [("GET", "\(id)/attachments/\(aid)"), ("GET", "\(id)/attachments/\(aid)/remove"),
                       ("GET", "\(id)/start"), ("GET", id), ("HEAD", "\(id)/start"), ("PUT", "\(id)/attachments"),
                       ("DELETE", "\(id)/start"), ("DELETE", "\(id)/attachments"),
                       ("DELETE", "\(id)/attachments/\(aid)/remove"), ("DELETE", "\(id)/attachments/")] {
            #expect(CodingTaskStore.routeAction(method: m, rest: r) == nil, "\(m) \(r)")
        }
    }

    #if !canImport(ACLinux)
    @Test("over the API: a GET of an attachment leaves it, a POST without /remove leaves it")
    func getDoesNotDelete() async throws {
        let (store, dir) = makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sock = NSTemporaryDirectory() + "tg-\(UUID().uuidString.prefix(6)).sock"
        let server = ACAutomationServer(unixSocketPath: sock)
        server.onTaskCommand = { id, action, body in
            MainActor.assumeIsolated {
                store.attachmentCommand(id, action: action, body: body) ?? ["error": "unknown action"]
            }
        }
        server.start()
        defer { server.stop(); unlink(sock) }
        try await Task.sleep(for: .milliseconds(200))
        let t = backlogTask(store)
        let a = try store.addAttachment(to: t.id, name: "spec.md", data: Data("s".utf8), isImage: false)
        let item = "/tasks/\(t.id.uuidString)/attachments/\(a.id.uuidString)"
        let got = try await Task.detached { try Self.call(sock, "GET", item) }.value
        #expect(got.0 == 405)
        let posted = try await Task.detached { try Self.call(sock, "POST", item) }.value
        #expect(posted.0 == 400)
        #expect(store.task(t.id)?.attachments?.count == 1)
        #expect(FileManager.default.fileExists(atPath: store.attachmentURL(taskID: t.id, attachmentID: a.id).path))
        // The two ways that do take it off.
        let deleted = try await Task.detached { try Self.call(sock, "DELETE", item) }.value
        #expect(deleted.0 == 200 && store.task(t.id)?.attachments == nil)
        let b = try store.addAttachment(to: t.id, name: "b", data: Data("b".utf8), isImage: false)
        let removed = try await Task.detached {
            try Self.call(sock, "POST", "/tasks/\(t.id.uuidString)/attachments/\(b.id.uuidString)/remove")
        }.value
        #expect(removed.0 == 200 && store.task(t.id)?.attachments == nil)
    }

    @Test("over the API: create with a file, add one, take one off (POST …/remove), the list in GET /tasks")
    func apiRoundTrip() async throws {
        let (store, dir) = makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sock = NSTemporaryDirectory() + "ta-\(UUID().uuidString.prefix(6)).sock"
        let server = ACAutomationServer(unixSocketPath: sock)
        // As the app wires them (ACAppDelegate.wireAutomationCallbacks).
        server.onUpsertTask = { doc in
            MainActor.assumeIsolated {
                if case .success = store.upsert(doc: doc, decode: Self.decode) { return true }
                return false
            }
        }
        server.onTaskCommand = { id, action, body in
            MainActor.assumeIsolated {
                store.attachmentCommand(id, action: action, body: body) ?? ["error": "unknown action"]
            }
        }
        server.onListTasks = {
            MainActor.assumeIsolated { ["tasks": store.tasks.map(Self.doc)] }
        }
        server.start()
        defer { server.stop(); unlink(sock) }
        try await Task.sleep(for: .milliseconds(200))

        let t = CodingTask(title: "Over the API", profileID: UUID())
        var d = Self.doc(t)
        d["attachments"] = [["name": "a.txt", "data": Data("a".utf8).base64EncodedString(), "isImage": false]]
        let created = try await Task.detached { try Self.call(sock, "POST", "/tasks", d) }.value
        #expect(created.0 == 200 && created.1["ok"] as? Bool == true)

        let base = "/tasks/\(t.id.uuidString)/attachments"
        let added = try await Task.detached {
            try Self.call(sock, "POST", base, ["name": "shot.png", "data": Data([9, 9]).base64EncodedString(), "isImage": true])
        }.value
        #expect(added.0 == 200)
        let list = try #require(added.1["attachments"] as? [[String: Any]])
        #expect(list.map { $0["name"] as? String } == ["a.txt", "shot.png"])
        let first = try #require(list.first?["id"] as? String)

        let listed = try await Task.detached { try Self.call(sock, "GET", "/tasks") }.value
        let tasks = try #require(listed.1["tasks"] as? [[String: Any]])
        let meta = try #require(tasks.first?["attachments"] as? [[String: Any]])
        #expect(meta.count == 2 && meta.allSatisfy { $0["data"] == nil && $0["size"] != nil })

        // The form clients send (an older host answers it "unknown action";
        // a DELETE there would delete the whole task).
        let removed = try await Task.detached { try Self.call(sock, "POST", base + "/" + first + "/remove") }.value
        #expect(removed.0 == 200 && (removed.1["attachments"] as? [[String: Any]])?.count == 1)
        #expect(store.task(t.id) != nil)    // the remove took the file off, not the task
        #expect(store.task(t.id)?.attachments?.map(\.name) == ["shot.png"])

        store.mutate(t.id) { $0.stage = .inProgress }
        let late = try await Task.detached {
            try Self.call(sock, "POST", base, ["name": "late", "data": Data([1]).base64EncodedString()])
        }.value
        #expect(late.0 == 400 && late.1["error"] as? String == TaskAttachmentError.started.message)
    }
    #endif

    @Test("an older tasks.json (no attachments key) still loads")
    func backCompat() throws {
        let (store, dir) = makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let t = backlogTask(store)
        var d = Self.doc(t)
        d.removeValue(forKey: "attachments")
        #expect(Self.decode(d)?.attachments == nil)
        #expect(Self.decode(d)?.id == t.id)
    }
}

#if !canImport(ACLinux)
/// What a remote board offers: attaching only on a host that takes it, and a
/// picked file's bytes mapped from a copy, not read into memory.
@Suite("Coding task attachments: remote clients")
@MainActor
struct TaskAttachmentsRemoteTests {
    static func snapshot(_ extra: [String: Any] = [:]) -> [String: Any] {
        ["workspaces": [] as [[String: Any]], "vms": [] as [[String: Any]], "workspacesListed": true]
            .merging(extra) { $1 }
    }

    @Test("a host offers attachments only when its /state says so, and stops when an older one answers")
    func hostFlag() {
        let c = RemoteHostController(host: RemoteHost(name: "h", address: "127.0.0.1", port: 1, user: "nobody"))
        #expect(c.hostTakesAttachments == false)
        c.applyPushedSnapshot(Self.snapshot())
        #expect(c.hostTakesAttachments == false)
        c.applyPushedSnapshot(Self.snapshot(["taskAttachments": true]))
        #expect(c.hostTakesAttachments == true)
        // An older build on the same address.
        c.applyPushedSnapshot(Self.snapshot())
        #expect(c.hostTakesAttachments == false)
    }

    @Test("a picked file is mapped from a copy that's gone at once; its bytes stay readable")
    func mappedCopy() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("attach-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = dir.appendingPathComponent("a.bin")
        let bytes = Data((0..<300_000).map { UInt8($0 % 251) })
        try bytes.write(to: src)
        let before = Set((try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? [])
        let d = try #require(TaskEditorSheet.mappedCopy(of: src))
        let after = Set((try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? [])
        #expect(after.subtracting(before).filter { $0.hasPrefix("attach-") && !$0.hasPrefix("attach-test-") }.isEmpty)
        #expect(d == bytes)
        #expect(TaskEditorSheet.mappedCopy(of: dir.appendingPathComponent("missing")) == nil)
    }
}
#endif
