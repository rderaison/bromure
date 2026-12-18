import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

@Suite("Resuming another machine's sleeping session with files")
struct ResumeDeliveryTests {
    @Test("The host's reply says whether the files got there")
    func reply() {
        // Regression: the route sent the message alone and the composer had
        // already cleared the files — they vanished. Now the files go, and
        // only a host that counts them back has them.
        #expect(ResumeDelivery.from(status: 200, json: ["ok": true, "attachments": 2], files: 2) == .sent)
        #expect(ResumeDelivery.from(status: 200, json: ["ok": true], files: 0) == .sent)
        // An older app: resumed with the message, ignored the files.
        #expect(ResumeDelivery.from(status: 200, json: ["ok": true], files: 1) == .filesRefused)
        // A host that counts fewer read a cut body (over its size cap): the
        // message didn't get there either.
        #expect(ResumeDelivery.from(status: 200, json: ["ok": true, "attachments": 0], files: 2) == .failed)
        // Refused, or no answer: nothing went.
        #expect(ResumeDelivery.from(status: 200, json: ["error": "unknown session"], files: 1) == .failed)
        #expect(ResumeDelivery.from(status: nil, json: [:], files: 1) == .failed)
    }

    @Test("Files cross the wire whole")
    func wire() async throws {
        let files = [DroppedFile(name: "shot.png", data: Data([1, 2, 3]), isImage: true),
                     DroppedFile(name: "notes.txt", data: Data("hi".utf8), isImage: false)]
        let wire = try #require(await DroppedFile.wire(files))
        #expect(wire.compactMap(DroppedFile.init(wire:)) == files)
    }

    @Test("The size budget is checked before encoding: base64 of the raw lengths, all files together")
    func budget() async throws {
        // Regression (CWE-789): every file was base64-encoded (and a folder's
        // whole archive read in) before the 15 MiB check — a 512 MiB drop
        // held ~683 MiB of base64 for a request bound to fail.
        #expect(DroppedFile.encodedLength(0) == 0 && DroppedFile.encodedLength(1) == 4)
        #expect(DroppedFile.encodedLength(3) == 4 && DroppedFile.encodedLength(4) == 8)
        let a = DroppedFile(name: "a.bin", data: Data(count: 300), isImage: false)   // 400 encoded
        let b = DroppedFile(name: "b.bin", data: Data(count: 300), isImage: false)
        #expect(await DroppedFile.wire([a, b], maxEncoded: 800)?.count == 2)
        #expect(await DroppedFile.wire([a, b], maxEncoded: 799) == nil, "together over")
        await #expect(throws: DroppedFile.WireError.self) {
            try await DroppedFile.wireChecked([a], maxEncoded: 399)
        }
        #expect(await DroppedFile.wire([a, b])?.count == 2, "no budget: as before")
    }

    @Test("What the host reads (16 MiB) is the limit, not a margin under it")
    func hostCap() async throws {
        // Regression: starts and resumes budgeted 15 MiB, so an 11.5 MiB file
        // (15.33 MiB of base64) was refused, though with a short message the
        // request fits the host's 16 MiB read.
        let mib = 1024 * 1024
        let message = "look at this"
        let file = DroppedFile(name: "big.bin", data: Data(count: mib * 23 / 2), isImage: false)
        let budget = ResumeDelivery.encodedBudget(message: message)
        let wire = try #require(await DroppedFile.wire([file], maxEncoded: budget))
        var body: [String: Any] = ["profile": UUID().uuidString, "tool": "claude", "cwd": "~",
                                   "message": message, "attachments": wire]
        #expect(ResumeDelivery.fitsHost(body))
        // Over the cap for sure: refused before encoding.
        let huge = DroppedFile(name: "huge.bin", data: Data(count: mib * 25 / 2), isImage: false)
        #expect(await DroppedFile.wire([huge], maxEncoded: budget) == nil)
        // Within the early budget but over once serialized (a long message
        // and JSON's escaping on top): the request check refuses it.
        body["message"] = String(repeating: "/", count: mib)   // "\/" each when serialized
        #expect(!ResumeDelivery.fitsHost(body))
    }

    @Test("A packed folder's archive is checked before it's read in")
    func folderCap() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fold-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        // Random bytes: gzip can't shrink them below the cap.
        var rng = SystemRandomNumberGenerator()
        try Data((0..<20_000).map { _ in UInt8.random(in: 0...255, using: &rng) })
            .write(to: dir.appendingPathComponent("blob"))
        await #expect(throws: FolderUpload.TooLarge.self) { try await FolderUpload.packed(dir, maxBytes: 1_000) }
        let whole = try await FolderUpload.packed(dir, maxBytes: 1_000_000)
        #expect(whole.count > 20_000)
        #if os(macOS)   // wire packs a dropped folder on the Mac only
        // Through wire: over the budget, refused as too large.
        let folder = DroppedFile(name: "fold", data: Data(), isImage: false, folder: dir)
        await #expect(throws: DroppedFile.WireError.self) {
            try await DroppedFile.wireChecked([folder], maxEncoded: 4_000)
        }
        #expect(await DroppedFile.wire([folder], maxEncoded: 100_000)?.first?["folder"] as? Bool == true)
        #endif
    }

    @Test("A resume's request carries the composer's files, counted; one too large isn't built")
    func requestBody() async {
        // Regression: the fat client's sleeping-session composer took files
        // (pasted, or brought from the live chat when the session paused)
        // but resumed through a text-only command — the files were cleared
        // and never sent. It now builds this body, like an attached machine.
        let files = [DroppedFile(name: "shot.png", data: Data([1, 2, 3]), isImage: true),
                     DroppedFile(name: "notes.txt", data: Data("hi".utf8), isImage: false)]
        let b = await ResumeDelivery.body(message: "look", files: files)
        #expect(b?.json["message"] as? String == "look")
        #expect(b?.files == 2)
        let wire = (b?.json["attachments"] as? [[String: Any]]) ?? []
        #expect(wire.compactMap(DroppedFile.init(wire:)) == files)
        // No files: the message alone, no attachments key.
        let plain = await ResumeDelivery.body(message: "hi", files: [])
        #expect(plain?.files == 0 && plain?.json["attachments"] == nil)
        // Over the host's read: nothing to send (the composer keeps it all).
        let big = DroppedFile(name: "big.bin", data: Data(count: ResumeDelivery.hostReadBytes), isImage: false)
        #expect(await ResumeDelivery.body(message: "x", files: [big]) == nil)
    }
}
