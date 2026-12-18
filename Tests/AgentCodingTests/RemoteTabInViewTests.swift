import Foundation
import Testing
@testable import bromure_ac

/// Finding: "Remote worktree menu can target another tab while viewing a
/// live chat". The Workspaces menu's tab actions must act on the tab on
/// stage -- the chat's own window -- not the roster's active tab.
@MainActor @Suite("Remote window: the tab a Workspaces-menu action means")
struct RemoteTabInViewTests {
    let ws = UUID()
    let chat = TabsModel.Tab(label: "claude", index: 1, cwd: "/home/ubuntu/a")
    let other = TabsModel.Tab(label: "bash", index: 2, cwd: "/home/ubuntu/b")

    @Test("a chat on stage: its own window, even with another tab active")
    func chatOnStage() {
        let t = RemoteHostWindow.tabInView(ws, displayed: (ws, 1), tabs: [chat, other], active: other)
        #expect(t?.index == 1)
    }

    @Test("the tab on stage gone from the roster: no tab, not the active one")
    func goneTab() {
        let t = RemoteHostWindow.tabInView(ws, displayed: (ws, 7), tabs: [chat, other], active: other)
        #expect(t == nil)
    }

    @Test("nothing on stage for that workspace: the active tab")
    func nothingOnStage() {
        #expect(RemoteHostWindow.tabInView(ws, displayed: nil, tabs: [chat, other], active: other)?.index == 2)
        #expect(RemoteHostWindow.tabInView(ws, displayed: (UUID(), 1), tabs: [chat, other], active: other)?.index == 2)
    }
}
