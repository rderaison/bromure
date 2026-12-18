import AppKit
import SwiftUI
import Testing
@testable import bromure_ac

/// Finding (CWE-362): "Pending Start sends files added after a machine
/// switch to the previous machine". A Start waiting on a drop locks the
/// new-session composer with `.disabled` — but the AppKit text view ignored
/// it: still editable, it took a pasted file (and typing) while another
/// machine was picked, and the queued Start sent that file to the first.
@MainActor
@Suite("A composer locked with .disabled takes no typing and no pasted file")
struct LockedComposerTests {
    private func textView(disabled: Bool) -> NSTextView? {
        let view = ComposerTextView(text: .constant(""), placeholder: "", height: .constant(40),
                                    focused: .constant(false), onPasteFiles: { _ in })
            .disabled(disabled)
        let host = NSHostingView(rootView: view.frame(width: 300, height: 60))
        host.frame = NSRect(x: 0, y: 0, width: 300, height: 60)
        host.layoutSubtreeIfNeeded()
        func find(_ v: NSView) -> NSTextView? {
            if let t = v as? NSTextView { return t }
            for s in v.subviews { if let t = find(s) { return t } }
            return nil
        }
        return find(host)
    }

    @Test("SwiftUI's .disabled reaches the text view")
    func disabledReachesAppKit() throws {
        #expect(try #require(textView(disabled: false)).isEditable)
        #expect(try #require(textView(disabled: true)).isEditable == false)
        #expect(ComposerTextView.editable(disabled: false, enabled: true))
        #expect(!ComposerTextView.editable(disabled: false, enabled: false))
        #expect(!ComposerTextView.editable(disabled: true, enabled: true))
    }

    @Test("While a Start waits, a second file isn't taken; the one loading still goes")
    func secondFileAfterSwitch() async throws {
        let a = UUID()
        var attachments: [DroppedFile] = []
        var launched: [AgentSessionRequest] = []
        let drops = DropLoads()
        let (gate, open) = AsyncStream<Void>.makeStream()
        let load = drops.track({
            for await _ in gate { break }
            return [DroppedFile(name: "first.pdf", data: Data([1]), isImage: false)]
        }, into: { attachments.append(contentsOf: $0) })
        let frozen = AgentSessionRequest(profileID: a, tool: .claude, cwd: "~", openingMessage: "go")
        drops.whenSettled { launched.append(NewSessionView.launching(frozen, with: attachments)) }
        // Machine B picked, then another file dropped: refused while queued
        // (and the field, under .disabled, no longer takes a paste).
        #expect(drops.sendQueued)
        #expect(drops.track({ [DroppedFile(name: "private.key", data: Data([2]), isImage: false)] },
                           into: { attachments.append(contentsOf: $0) }) == nil)
        open.yield()
        await try #require(load).value
        #expect(launched.count == 1)
        #expect(launched.first?.profileID == a)
        #expect(launched.first?.attachments.map(\.name) == ["first.pdf"])
    }
}
