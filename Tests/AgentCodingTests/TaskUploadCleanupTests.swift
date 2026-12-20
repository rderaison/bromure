import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

/// Finding CWE-459, "Abandoned task uploads can remain on disk indefinitely
/// after host restart": a restart mid-transfer forgot the upload but left
/// its `.upload-*` bytes, swept only by the next upload to that same task;
/// an idle upload expired only on later upload traffic. Now the staged
/// bytes of every task are swept at launch, and idle uploads expire on
/// their own.
@Suite("Task uploads: abandoned bytes are reclaimed with no further upload")
@MainActor
struct TaskUploadCleanupTests {
    private func dir() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("upload-cleanup-\(UUID().uuidString)", isDirectory: true)
    }

    @Test("the finding: a restart mid-upload leaves nothing behind, on any task, started or not")
    func restartSweeps() throws {
        let d = dir()
        defer { try? FileManager.default.removeItem(at: d) }
        let url = d.appendingPathComponent("tasks.json")
        let store = CodingTaskStore(fileURL: url)
        let a = CodingTask(title: "Waiting", profileID: UUID())
        var b = CodingTask(title: "Started since", profileID: UUID())
        store.upsert(a); store.upsert(b)
        let ua = try store.beginUpload(to: a.id, name: "a.bin", isImage: false, expected: 8, first: Data("abcd".utf8))
        let ub = try store.beginUpload(to: b.id, name: "b.bin", isImage: false, expected: 8, first: Data("abcd".utf8))
        let kept = try store.addAttachment(to: a.id, name: "kept.txt", data: Data("k".utf8), isImage: false)
        b.stage = .inProgress
        store.upsert(b)
        let fa = store.uploadURL(taskID: a.id, uploadID: ua.id), fb = store.uploadURL(taskID: b.id, uploadID: ub.id)
        #expect(FileManager.default.fileExists(atPath: fa.path) && FileManager.default.fileExists(atPath: fb.path))

        // The host restarts: a new store on the same files, no upload since.
        let again = CodingTaskStore(fileURL: url)
        #expect(!FileManager.default.fileExists(atPath: fa.path))
        #expect(!FileManager.default.fileExists(atPath: fb.path))
        // Finished attachments stay.
        #expect(FileManager.default.fileExists(atPath: again.attachmentURL(taskID: a.id, attachmentID: kept.id).path))
        #expect(again.task(a.id)?.attachments?.count == 1)
    }

    /// Finding CWE-59, "Startup cleanup follows linked folders and deletes
    /// unrelated .upload-* entries": the launch sweep listed and removed by
    /// path, so a task folder that's a link took it into the link's target,
    /// and any `.upload-*` there went -- directories recursively.
    @Test("the finding: the sweep never goes through a link, and removes only staging files")
    func sweepStaysHome() throws {
        let fm = FileManager.default
        let d = dir()
        defer { try? fm.removeItem(at: d) }
        let url = d.appendingPathComponent("tasks.json")
        let store = CodingTaskStore(fileURL: url)
        let t = CodingTask(title: "Waiting", profileID: UUID())
        store.upsert(t)
        try fm.createDirectory(at: store.attachmentsFolder(t.id), withIntermediateDirectories: true)

        // Elsewhere: a folder with entries that look like staging.
        let outside = d.appendingPathComponent("outside", isDirectory: true)
        try fm.createDirectory(at: outside.appendingPathComponent(".upload-backup/keep", isDirectory: true),
                               withIntermediateDirectories: true)
        let outsideFile = outside.appendingPathComponent(".upload-" + UUID().uuidString)
        try Data("theirs".utf8).write(to: outsideFile)
        // A "task folder" that's a link to it.
        let linked = store.attachmentsDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createSymbolicLink(at: linked, withDestinationURL: outside)

        // In the real task folder: a stray staging file (goes), and what
        // isn't one (stays): a directory, an odd name, a link.
        let home = store.attachmentsFolder(t.id)
        let stray = home.appendingPathComponent(".upload-" + UUID().uuidString)
        try Data("stray".utf8).write(to: stray)
        let dirNamed = home.appendingPathComponent(".upload-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dirNamed, withIntermediateDirectories: true)
        let odd = home.appendingPathComponent(".upload-backup")
        try Data("odd".utf8).write(to: odd)
        let linkNamed = home.appendingPathComponent(".upload-" + UUID().uuidString)
        try fm.createSymbolicLink(at: linkNamed, withDestinationURL: outsideFile)

        _ = CodingTaskStore(fileURL: url)          // the launch sweep
        #expect(!fm.fileExists(atPath: stray.path))
        #expect(fm.fileExists(atPath: outsideFile.path))
        #expect(fm.fileExists(atPath: outside.appendingPathComponent(".upload-backup/keep").path))
        #expect(fm.fileExists(atPath: dirNamed.path))
        #expect(fm.fileExists(atPath: odd.path))
        #expect((try? fm.destinationOfSymbolicLink(atPath: linkNamed.path)) != nil)

        // A task whose folder is the link: its own sweep doesn't follow it.
        let linkedID = try #require(UUID(uuidString: linked.lastPathComponent))
        store.sweepStrayUploads(linkedID)
        #expect(fm.fileExists(atPath: outsideFile.path))
    }

    @Test("an upload left idle expires by itself, without another upload")
    func idleExpires() async throws {
        let d = dir()
        defer { try? FileManager.default.removeItem(at: d) }
        let store = CodingTaskStore(fileURL: d.appendingPathComponent("tasks.json"))
        store.uploadIdleLimit = 0.3
        let t = CodingTask(title: "Waiting", profileID: UUID())
        store.upsert(t)
        let u = try store.beginUpload(to: t.id, name: "a.bin", isImage: false, expected: 8, first: Data("abcd".utf8))
        let f = store.uploadURL(taskID: t.id, uploadID: u.id)
        #expect(FileManager.default.fileExists(atPath: f.path))
        let end = Date().addingTimeInterval(5)
        while store.pendingUploads[u.id] != nil, Date() < end { try? await Task.sleep(nanoseconds: 50_000_000) }
        #expect(store.pendingUploads[u.id] == nil)
        #expect(!FileManager.default.fileExists(atPath: f.path))
    }

    @Test("an upload still getting pieces isn't expired")
    func activeKept() async throws {
        let d = dir()
        defer { try? FileManager.default.removeItem(at: d) }
        let store = CodingTaskStore(fileURL: d.appendingPathComponent("tasks.json"))
        store.uploadIdleLimit = 2   // well past the pieces' gaps, even under load
        let t = CodingTask(title: "Waiting", profileID: UUID())
        store.upsert(t)
        // Three gaps of 0.8 s: the whole upload outlasts the limit, no gap does.
        let u = try store.beginUpload(to: t.id, name: "a.bin", isImage: false, expected: 8, first: Data("ab".utf8))
        for piece in ["cd", "ef", "gh"] {
            try? await Task.sleep(nanoseconds: 800_000_000)
            _ = try store.continueUpload(taskID: t.id, uploadID: u.id, data: Data(piece.utf8))
        }
        #expect(store.task(t.id)?.attachments?.map(\.id) == [u.id])
    }
}
