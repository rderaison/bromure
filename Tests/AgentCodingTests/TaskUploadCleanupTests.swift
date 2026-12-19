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
