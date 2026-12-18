import Foundation
import Testing
@testable import bromure_ac

/// Finding: "Remote menu reuses the previous workspace for a resting or
/// launching session". With a session selected, the menu's New Tab and
/// tab actions mean that session's machine -- not the list's stale
/// selection, left on the machine of the session shown before.
@MainActor @Suite("Remote window: the workspace the stage is about")
struct RemoteStageScopeTests {
    let a = UUID(), b = UUID()

    @Test("a resting session in B after a live one in A: B, with no tabs on stage")
    func restingSession() {
        let s = RemoteHostWindow.stageScope(sessionSelected: true, sessionProfile: b,
                                            shown: nil, dashboard: nil, selected: a)
        #expect(s.workspace == b)
        #expect(!s.tabsOnStage)
    }

    @Test("a live session: its machine, its tabs on stage")
    func liveSession() {
        let s = RemoteHostWindow.stageScope(sessionSelected: true, sessionProfile: b,
                                            shown: b, dashboard: nil, selected: b)
        #expect(s.workspace == b)
        #expect(s.tabsOnStage)
    }

    @Test("no session selected: the shown terminal, else the dashboard, else the list's selection")
    func noSession() {
        #expect(RemoteHostWindow.stageScope(sessionSelected: false, sessionProfile: nil,
                                            shown: a, dashboard: b, selected: b).workspace == a)
        #expect(RemoteHostWindow.stageScope(sessionSelected: false, sessionProfile: nil,
                                            shown: nil, dashboard: b, selected: a).workspace == b)
        let s = RemoteHostWindow.stageScope(sessionSelected: false, sessionProfile: nil,
                                            shown: nil, dashboard: nil, selected: a)
        #expect(s.workspace == a && s.tabsOnStage)
    }
}
