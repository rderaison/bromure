import Foundation
import Testing
@testable import bromure_ac

@Suite("Drops still loading")
@MainActor
struct DropLoadsTests {
    @Test("A send made while a drop loads waits for its file")
    func sendWaitsForDrop() async {
        // Regression: the drop handler returned at once and its file landed a
        // moment later; a quick send in between went without it.
        let drops = DropLoads()
        var attachments: [DroppedFile] = []
        var sent: [[DroppedFile]] = []
        let (gate, open) = AsyncStream<Void>.makeStream()
        let load = drops.track({
            for await _ in gate { break }
            return [DroppedFile(name: "shot.png", data: Data([1]), isImage: true)]
        }, into: { attachments.append(contentsOf: $0) })
        #expect(drops.isLoading)

        drops.whenSettled { sent.append(attachments) }
        drops.whenSettled { sent.append(attachments) }       // Return pressed again
        #expect(sent.isEmpty)

        open.yield()
        await load.value
        #expect(sent.count == 1)
        #expect(sent.first?.map(\.name) == ["shot.png"])
    }

    @Test("With nothing loading a send goes at once; a failed load releases it; a cancel drops it")
    func immediateAndFailed() async {
        let drops = DropLoads()
        var ran = 0
        drops.whenSettled { ran += 1 }
        #expect(ran == 1)

        let failed = drops.track({ [] }, into: { _ in Issue.record("nothing to deliver") })
        drops.whenSettled { ran += 1 }
        await failed.value
        #expect(ran == 2)

        // Cancelled (the sheet closed) while a drop loaded: no send.
        let (gate, open) = AsyncStream<Void>.makeStream()
        let cancelled = drops.track({ for await _ in gate { break }; return [] }, into: { _ in })
        drops.whenSettled { ran += 1 }
        drops.cancelWaiting()
        open.yield()
        await cancelled.value
        #expect(ran == 2)

        drops.end()                                           // unbalanced: ignored
        #expect(drops.pending == 0)
    }
}
