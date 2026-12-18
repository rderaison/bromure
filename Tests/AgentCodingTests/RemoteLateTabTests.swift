import Foundation
import Testing
@testable import bromure_ac

/// Finding (CWE-362): "Delayed remote tab opening can route the next New
/// Tab to a different machine". A tab asked for on machine A, its roster
/// late, must not be mounted over what the user went to meanwhile.
@MainActor @Suite("Remote window: a late new tab only lands on the stage it was asked from")
struct RemoteLateTabTests {
    let a = UUID(), b = UUID()
    typealias Snap = RemoteHostWindow.StageSnapshot

    @Test("A's terminal, then B's resting session selected before A's roster updates: not shown")
    func navigatedToAnotherMachinesSession() {
        let asked = Snap(session: nil, room: nil, newSession: false, shown: a, dashboard: nil)
        // B's resting session: selected, overlay, no terminal mounted.
        let now = Snap(session: UUID(), room: nil, newSession: false, shown: nil, dashboard: nil)
        #expect(!RemoteHostWindow.stillOnStage(asked, now: now))
    }

    @Test("a dashboard, a room or the composer taken meanwhile: not shown")
    func otherNavigation() {
        let asked = Snap(session: nil, room: nil, newSession: false, shown: a, dashboard: nil)
        #expect(!RemoteHostWindow.stillOnStage(asked, now: Snap(session: nil, room: nil, newSession: false, shown: nil, dashboard: b)))
        #expect(!RemoteHostWindow.stillOnStage(asked, now: Snap(session: nil, room: UUID(), newSession: false, shown: a, dashboard: nil)))
        #expect(!RemoteHostWindow.stillOnStage(asked, now: Snap(session: nil, room: nil, newSession: true, shown: nil, dashboard: nil)))
    }

    @Test("nothing navigated: the new tab is shown")
    func stayed() {
        let s = UUID()
        let asked = Snap(session: s, room: nil, newSession: false, shown: a, dashboard: nil)
        #expect(RemoteHostWindow.stillOnStage(asked, now: asked))
    }
}
