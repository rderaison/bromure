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
}
