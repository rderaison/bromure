import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

/// Board task "Two bugs with the inbox", 2b: an answer sent from the inbox
/// (or the Switchboard, or the chat's question card) left the session in
/// "Needs you" -- its red dot, the inbox, the Switchboard -- for seconds,
/// until its keys had gone in and the agent's hooks said "working". It
/// reads as working from the moment it's answered now.
@MainActor
@Suite("An answered session isn't still waiting on the user")
struct AnswerHoldTests {
    private func setup() -> (AgentSessionStore, SessionListModel, TabsModel.Tab, UUID) {
        let store = AgentSessionStore(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("answer-hold-\(UUID().uuidString).json"))
        let ws = UUID()
        var s = AgentSession(profileID: ws, tool: .claude, title: "Asks", cwd: "~/x", windowIndex: 1)
        s.agentAlive = true
        store.upsert(s)
        let tab = TabsModel.Tab(label: "claude", index: 1, cwd: "/home/ubuntu/x")
        let tabs = TabsModel()
        tabs.tabs = [TabsModel.Tab(label: "bash", index: 0, cwd: "/home/ubuntu"), tab]
        tabs.rosterLive = true
        let model = SessionListModel()
        model.headlessEntries = [SessionListModel.VMEntry(id: ws, name: "ws", accentHex: "#000000", model: tabs)]
        model.profileRows = [SessionListModel.ProfileRow(id: ws, name: "ws", accentHex: "#000000",
                                                         state: .running, compromised: false)]
        return (store, model, tab, s.id)
    }

    @Test("the finding: answered, it reads as working at once -- not Needs you until its hooks catch up")
    func answeredReadsWorking() {
        let (store, model, tab, id) = setup()
        tab.agentStatus = .needsInput
        #expect(SessionHome.bucket(for: store.session(id)!, in: model) == .needsYou)
        AnswerHolds.shared.hold(id)
        #expect(SessionHome.bucket(for: store.session(id)!, in: model) == .working)
        // Its hooks: working, then a new question -- that one shows at once.
        tab.agentStatus = .working
        tab.agentStatus = .needsInput
        #expect(SessionHome.bucket(for: store.session(id)!, in: model) == .needsYou)
        AnswerHolds.shared.release(id)
    }

    @Test("an answer that didn't go in leaves it waiting")
    func failedAnswer() async {
        let (store, model, tab, id) = setup()
        tab.agentStatus = .needsInput
        struct Refused: Error {}
        await #expect(throws: Refused.self) {
            try await AnswerHolds.holding(id) { throw Refused() }
        }
        #expect(SessionHome.bucket(for: store.session(id)!, in: model) == .needsYou)
    }

    @Test("a dialog on screen (awaitingAnswer) answered reads working; the hold runs out")
    func dialogAndWindow() {
        let (store, model, tab, id) = setup()
        tab.agentStatus = .done
        _ = store.setAwaitingAnswer(id, true)
        #expect(SessionHome.bucket(for: store.session(id)!, in: model) == .needsYou)
        AnswerHolds.shared.hold(id)
        #expect(SessionHome.bucket(for: store.session(id)!, in: model) == .working)
        #expect(!AnswerHolds.shared.holds(id, waitingSince: nil, now: Date().addingTimeInterval(AnswerHolds.window + 1)))
        AnswerHolds.shared.release(id)
    }
}
