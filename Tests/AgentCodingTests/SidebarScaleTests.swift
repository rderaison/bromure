import AppKit
import SwiftUI
import Testing
@testable import bromure_ac

/// A server with thousands of put-away sessions: the Archived fold open.
@Suite("The sidebar with thousands of archived sessions", .serialized) @MainActor
struct SidebarScaleTests {
    @Test("Opening and scrolling 2,500 archived sessions stays quick")
    func scroll() throws {
        let key = "sessions.archivedExpanded", old = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(true, forKey: key)
        defer { UserDefaults.standard.set(old, forKey: key) }
        let store = AgentSessionStore(mirror: true), model = SessionListModel()
        let ws = UUID()
        store.applyMirror((0..<2500).map { i in
            var s = AgentSession(profileID: ws, tool: .claude, title: "Session \(i % 2000)", cwd: "~/p\(i)")
            s.archivedAt = Date(timeIntervalSinceNow: -Double(i))
            return s
        })
        let view = NSHostingView(rootView: ScrollView {
            VStack { SessionSectionsView(store: store, model: model, onSelect: { _ in }) }
        }.frame(width: 280, height: 800))
        view.frame = NSRect(x: 0, y: 0, width: 280, height: 800)
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        let clock = ContinuousClock()
        func settle() { view.layoutSubtreeIfNeeded(); view.display(); RunLoop.main.run(until: Date()) }
        let open = clock.measure { settle() }
        func find(_ v: NSView) -> NSScrollView? { (v as? NSScrollView) ?? v.subviews.lazy.compactMap(find).first }
        let sv = try #require(find(view)), doc = try #require(sv.documentView)
        let height = doc.frame.height
        #expect(height > 2500 * 48)
        var worst = Duration.zero
        for i in 1...40 {
            let t = clock.measure {
                sv.contentView.scroll(to: NSPoint(x: 0, y: CGFloat(i) * 2500)); sv.reflectScrolledClipView(sv.contentView); settle()
            }
            worst = max(worst, t)
            #expect(sv.documentView?.frame.height == height)
        }
        let change = clock.measure { model.selectedSessionID = store.sessions[3].id; settle() }
        print("SIDEBAR open \(open) worst step \(worst) selection \(change)")
        // 2.9 s and 2.3 s when every row was built; loose, for a busy machine.
        #expect(open < .seconds(1.4))
        #expect(change < .seconds(1))
        #expect(sv.contentView.bounds.origin.y > 90_000)   // still where it was scrolled to
    }
}
