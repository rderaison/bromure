import Foundation
import SwiftUI
import Testing
@testable import bromure_ac

@MainActor
@Suite("A send's words and files put back follow the session, not the view")
struct RestoredDraftTests {
    private final class Provider: BeautifiedTranscriptProvider {
        var accent: Color { .blue }
        func activeTabIndex() -> Int? { nil }
        func isWorking() -> Bool { false }
        func guestFileOp(_ op: [String: Any]) async -> [String: Any]? { nil }
        func execGuest(_ command: String, timeout: Int) async -> String? { nil }
    }

    let file = DroppedFile(name: "shot.png", data: Data([1, 2, 3]), isImage: true)

    @Test("Files an older host refused reach the live chat, before or after it took over")
    func followsTheSession() {
        // Regression: the sleeping composer put refused files back into its
        // own @State; the session woke, the view was replaced by the live
        // chat, and the files were gone.
        let id = UUID()
        let live = "machine:\(UUID().uuidString):3:\(id.uuidString)"
        #expect(ComposerDrafts.session(of: live) == id)

        // The answer comes after the live chat took over.
        ComposerDrafts.attachLive(live)
        ComposerDrafts.restore(id, text: "", files: [file], notice: "n")
        #expect(ComposerDrafts[live].attachments == [file])
        #expect(ComposerDrafts[live].notice == "n")
        #expect(ComposerDrafts[ComposerDrafts.restingKey(id)].attachments.isEmpty)
        ComposerDrafts[live] = .init()
        ComposerDrafts.detachLive(live)

        // The answer comes first: kept at rest, the live chat brings it in.
        let id2 = UUID()
        let live2 = "local:\(UUID().uuidString):1:\(id2.uuidString)"
        ComposerDrafts.restore(id2, text: "hello", files: [file], notice: nil)
        #expect(ComposerDrafts[ComposerDrafts.restingKey(id2)].text == "hello")
        ComposerDrafts.attachLive(live2)
        #expect(ComposerDrafts[live2].text == "hello" && ComposerDrafts[live2].attachments == [file])
        #expect(ComposerDrafts[ComposerDrafts.restingKey(id2)].attachments.isEmpty)

        // Back to rest (the machine slept again): the draft comes along.
        ComposerDrafts.attachRest(id2)
        #expect(ComposerDrafts[ComposerDrafts.restingKey(id2)].attachments == [file])
        #expect(ComposerDrafts[live2].attachments.isEmpty)
        ComposerDrafts[ComposerDrafts.restingKey(id2)] = .init()
    }

    @Test("A resume turned away at once puts back exactly one copy (CWE-362)")
    func immediateRefusal() {
        // Regression: the resting composer's send cleared only its view;
        // the shared draft kept the outgoing words and files until the
        // view's next update, and a resume refused before it put them back
        // in front of that copy — a retry sent both.
        let id = UUID()
        let rest = ComposerDrafts.restingKey(id)
        ComposerDrafts[rest] = .init(text: "do it", attachments: [file])
        // send: the draft is taken, the resume is refused at once.
        ComposerDrafts.takeRest(id)
        ComposerDrafts.restore(id, text: "do it", files: [file], notice: ComposerNotice.notSent)
        #expect(ComposerDrafts[rest].text == "do it")
        #expect(ComposerDrafts[rest].attachments == [file])
        ComposerDrafts[rest] = .init()
    }

    @Test("Put back in front of what was typed since; another session's draft untouched")
    func merges() {
        let a = UUID(), b = UUID()
        ComposerDrafts[ComposerDrafts.restingKey(a)].text = "typed since"
        ComposerDrafts[ComposerDrafts.restingKey(b)].text = "b's"
        ComposerDrafts.restore(a, text: "sent", files: [file], notice: nil)
        #expect(ComposerDrafts[ComposerDrafts.restingKey(a)].text == "sent\n\ntyped since")
        #expect(ComposerDrafts[ComposerDrafts.restingKey(b)].text == "b's")
        #expect(ComposerDrafts[ComposerDrafts.restingKey(b)].attachments.isEmpty)
        // A chat key without a session (a tab not bound yet) takes nothing.
        let unbound = "local:\(UUID().uuidString):2"
        #expect(ComposerDrafts.session(of: unbound) == nil)
        ComposerDrafts.attachLive(unbound)
        #expect(ComposerDrafts[unbound].text.isEmpty)
        ComposerDrafts[ComposerDrafts.restingKey(a)] = .init()
        ComposerDrafts[ComposerDrafts.restingKey(b)] = .init()
    }

    @Test("A live chat model shows what was put back while it's on screen")
    func liveModelReloads() {
        let id = UUID()
        let m = BeautifiedSessionModel(provider: Provider())
        m.draftKey = "machine:\(UUID().uuidString):1:\(id.uuidString)"
        ComposerDrafts.restore(id, text: "", files: [file], notice: "refused")
        #expect(m.pendingAttachments == [file])
        #expect(m.composerNotice == "refused")
        m.draftKey = nil
    }
}
