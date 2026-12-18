import Foundation
import Testing
@testable import bromure_ac

/// Finding (CWE-362): "Pending session start can deliver dropped files to a
/// newly selected machine". Start pressed while a drop loaded waited for the
/// file, then built its request from the view's selection AS IT WAS THEN —
/// a recent start picked meanwhile got the session and the files.
@Suite("A start waiting on a drop launches what Start was pressed for")
@MainActor
struct PendingStartTests {
    @Test("the machine, agent, folder and words are Start's; only the landed files are added")
    func frozenAtStart() async throws {
        let pressedFor = UUID(), pickedLater = UUID()
        var selection = (profile: pressedFor, folder: "/work/api")
        var attachments: [DroppedFile] = []
        var launched: [AgentSessionRequest] = []
        let drops = DropLoads()
        let (gate, open) = AsyncStream<Void>.makeStream()
        let load = drops.track({
            for await _ in gate { break }
            return [DroppedFile(name: "spec.pdf", data: Data([1]), isImage: false)]
        }, into: { attachments.append(contentsOf: $0) })

        // Start: the request is made now (as NewSessionView.start does).
        let frozen = AgentSessionRequest(profileID: selection.profile, tool: .claude,
                                         cwd: selection.folder, openingMessage: "Fix the build")
        drops.whenSettled { launched.append(NewSessionView.launching(frozen, with: attachments)) }
        // A recent start picked while the file loads.
        selection = (pickedLater, "/other")
        open.yield()
        await try #require(load).value

        let r = launched.first
        #expect(launched.count == 1)
        #expect(r?.profileID == pressedFor && r?.cwd == "/work/api" && r?.openingMessage == "Fix the build")
        #expect(r?.attachments.map(\.name) == ["spec.pdf"])
        #expect(selection.profile == pickedLater)
    }
}
