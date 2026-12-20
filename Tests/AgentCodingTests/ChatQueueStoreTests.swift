import Foundation
import SwiftUI
import Testing
@testable import bromure_ac

/// Messages queued in a chat while its agent works outlive the chat's view
/// model: a session switch used to drop them (and nothing said so).
@Suite("Chat queue store")
@MainActor
struct ChatQueueStoreTests {

    /// A chat's provider: records what it types, reports a scripted status.
    private final class Provider: BeautifiedTranscriptProvider {
        var accent: Color { .blue }
        var window: Int? = 3
        var working = true
        /// What a typing command prints back ("" = typed).
        var typeReply = PaneTypeGuard.typedMarker
        var typed: [String] = []
        func activeTabIndex() -> Int? { window }
        func execGuest(_ command: String, timeout: Int) async -> String? {
            if command.contains("base64 -d") { typed.append(command) ; return typeReply }
            if command.contains("display-message -p -t bromure:") { return "@41\n" }
            return ""
        }
        func isWorking() -> Bool { working }
        func guestFileOp(_ op: [String: Any]) async -> [String: Any]? { nil }
    }

    private func held(_ text: String, target: PaneTarget? = .chat(window: 3, windowID: "@41", display: nil, worktree: nil))
        -> QueuedMessage {
        QueuedMessage(text: text, held: true, editable: true, baseline: 0, target: target)
    }

    private func fastStore(_ url: URL? = nil) -> ChatQueueStore {
        let s = ChatQueueStore(fileURL: url)
        s.pollInterval = 0.02
        s.idleBeforeDelivery = 0.05
        return s
    }

    private func waitUntil(_ cond: () -> Bool, timeout: TimeInterval = 30) async {
        let end = Date().addingTimeInterval(timeout)
        while !cond(), Date() < end { try? await Task.sleep(nanoseconds: 20_000_000) }
    }

    @Test("a held message survives the chat going away and is typed once the agent is idle")
    func deliveredOffScreen() async {
        let store = fastStore()
        let p = Provider()
        let chat = BeautifiedSessionModel(provider: p)
        chat.queueStore = store
        chat.draftKey = "local:ws:3"
        chat.start()
        store.update("local:ws:3") { $0.append(held("Q2: then reply exactly Q2-OK")) }
        #expect(chat.queued.count == 1)
        // The user selects another session: the chat model is torn down.
        chat.stop()
        #expect(store.isDraining("local:ws:3"))
        // Still working: nothing typed, the message waits.
        try? await Task.sleep(nanoseconds: 200_000_000)
        #expect(p.typed.isEmpty)
        #expect(store.messages("local:ws:3").count == 1)
        // The turn ends: typed into the window it was queued for, guarded.
        p.working = false
        await waitUntil { store.messages("local:ws:3").allSatisfy(\.isDelivered) }
        // Typed: kept, "Delivered", until the transcript carries the turn.
        #expect(store.messages("local:ws:3").map(\.isDelivered) == [true])
        #expect(p.typed.count == 1)
        let cmd = p.typed.first ?? ""
        #expect(cmd.contains("'@41'"))                           // the window's own id
        #expect(cmd.contains(PaneTypeGuard.refusedMarker))       // identity + foreground guard
        #expect(cmd.contains(Data("Q2: then reply exactly Q2-OK".utf8).base64EncodedString()))
    }

    @Test("a chat shown again lists what is still queued, and takes delivery back")
    func shownAgain() async {
        let store = fastStore()
        let p = Provider()
        let first = BeautifiedSessionModel(provider: p)
        first.queueStore = store
        first.draftKey = "local:ws:3"
        first.start()
        store.update("local:ws:3") { $0.append(held("later")) }
        first.stop()
        #expect(store.isDraining("local:ws:3"))
        let again = BeautifiedSessionModel(provider: p)
        again.queueStore = store
        again.draftKey = "local:ws:3"
        #expect(again.queued.map(\.text) == ["later"])
        again.start()
        #expect(!store.isDraining("local:ws:3"))      // the chat on screen delivers
        #expect(store.isOwner("local:ws:3", again))
        again.stop()
    }

    @Test("a refused delivery keeps the message, says why, and stops trying")
    func refusedIsShown() async {
        let store = fastStore()
        let p = Provider()
        p.working = false
        p.typeReply = PaneTypeGuard.refusedMarker + " identity"
        store.attach("k", owner: p, driver: nil)
        store.update("k") { $0.append(held("for the old tab")) }
        store.setDriver("k", ChatQueueStore.Driver(isWorking: { p.isWorking(window: 3) },
                                                   deliver: { await p.deliverQueued($0, target: $1) }))
        store.detach("k", owner: p)
        await waitUntil { store.messages("k").first?.failure != nil }
        let q = store.messages("k").first
        #expect(q?.failure == ChatQueueStore.failureText(.identity))
        #expect(q?.sending == false)
        #expect(!ChatQueueStore.deliverable(q!))
        try? await Task.sleep(nanoseconds: 150_000_000)
        #expect(p.typed.count == 1)                   // not retried into a stranger
    }

    @Test("a menu up in the tab holds the message for the next try")
    func heldByMenu() async {
        let store = fastStore()
        let p = Provider()
        p.working = false
        p.typeReply = CodingTaskEngine.typeHeldMarker
        let driver = ChatQueueStore.Driver(isWorking: { false }, deliver: { await p.deliverQueued($0, target: $1) })
        store.update("k") { $0.append(held("wait for the menu")) }
        let outcome = await store.deliverHeld("k", driver: driver, fallback: nil)
        #expect(outcome == .held)
        #expect(store.messages("k").count == 1)
        #expect(store.messages("k").first?.sending == false)
        #expect(store.messages("k").first?.failure == nil)
        // And its row says why: the agent is asking something.
        #expect(store.messages("k").first?.waitingOnDialog == true)
    }

    @Test("J1: a composer send while an approval card is up is held, never typed")
    func composerHoldsOnCard() async {
        let store = fastStore()
        let p = Provider()
        p.working = false
        let chat = BeautifiedSessionModel(provider: p)
        chat.queueStore = store
        chat.draftKey = "local:ws:j1a"
        chat.prompt = TerminalPrompt(kind: .picker, title: "Run this command?",
                                     options: [LoginOption(index: 1, label: "Approve once"),
                                               LoginOption(index: 2, label: "Reject")],
                                     selectedOption: 1)
        chat.composerText = "QH1-Q2: after counting, reply QUEUED-ONE-OK"
        chat.send()
        await waitUntil { !store.messages("local:ws:j1a").isEmpty }
        #expect(p.typed.isEmpty)                         // not one keystroke into the picker
        let q = store.messages("local:ws:j1a").first
        #expect(q?.text == "QH1-Q2: after counting, reply QUEUED-ONE-OK")
        #expect(q?.held == true && q?.waitingOnDialog == true)
        #expect(chat.prompt != nil)                      // the card stays up to be answered
        #expect(!chat.items.contains { if case .userText = $0.kind { true } else { false } })
    }

    @Test("J1: a dialog the host didn't see yet: the guest holds it, the message lands on the strip")
    func composerHeldByGuest() async {
        let store = fastStore()
        let p = Provider()
        p.working = false
        p.typeReply = PaneTypeGuard.heldMarker
        let chat = BeautifiedSessionModel(provider: p)
        chat.queueStore = store
        chat.draftKey = "local:ws:j1b"
        chat.composerText = "zz while picker up say PICKERTEXT"
        chat.send()
        await waitUntil { !store.messages("local:ws:j1b").isEmpty }
        #expect(p.typed.count == 1)
        #expect(p.typed.first?.contains("_bm()") == true)   // the screen check is in the typing command
        let q = store.messages("local:ws:j1b").first
        #expect(q?.waitingOnDialog == true && q?.held == true)
        // No optimistic bubble for a message that never went in.
        await waitUntil { !chat.items.contains { if case .userText = $0.kind { true } else { false } } }
        #expect(!chat.items.contains { if case .userText = $0.kind { true } else { false } })
    }

    @Test("A queue saved before the dialog flag existed still loads")
    func legacyQueueDecodes() throws {
        let json = #"{"id":"7B1E5B4E-1C33-4D2B-9F62-0C2F7B1D7E11","text":"x","queuedAt":0,"held":true,"editable":true,"baseline":0,"offset":0,"sending":false}"#
        let q = try JSONDecoder().decode(QueuedMessage.self, from: Data(json.utf8))
        #expect(!q.waitingOnDialog)
    }

    @Test("two held messages go in one at a time, in order, never merged")
    func oneAtATime() async {
        let store = fastStore()
        var got: [String] = []
        let driver = ChatQueueStore.Driver(isWorking: { false }, deliver: { t, _ in got.append(t); return .typed })
        store.update("k") { $0 += [held("3"), held("4")] }
        _ = await store.deliverHeld("k", driver: driver, fallback: nil)
        #expect(got == ["3"])
        #expect(store.messages("k").filter { !$0.isDelivered }.map(\.text) == ["4"])
        _ = await store.deliverHeld("k", driver: driver, fallback: nil)
        #expect(got == ["3", "4"])
        #expect(store.messages("k").allSatisfy { $0.isDelivered })
    }

    @Test("the next held message waits while an earlier one is being typed")
    func keepsOrderWhileSending() {
        var first = held("3")
        first.sending = true
        #expect(ChatQueueStore.nextHeld([first, held("4")]) == nil)
        first.sending = false
        #expect(ChatQueueStore.nextHeld([first, held("4")])?.text == "3")
        var failed = held("x")
        failed.failure = "nope"
        #expect(ChatQueueStore.nextHeld([failed, held("4")])?.text == "4")
    }

    @Test("off screen, held messages drain one turn at a time")
    func drainsSeparately() async {
        let store = fastStore()
        let p = Provider()
        p.working = false
        var got: [String] = []
        store.update("k") { $0 += [held("3"), held("4")] }
        store.setDriver("k", ChatQueueStore.Driver(isWorking: { p.working }, deliver: { t, _ in
            got.append(t)
            return .typed
        }))
        store.attach("k", owner: p, driver: nil)
        store.detach("k", owner: p)
        await waitUntil { store.messages("k").allSatisfy(\.isDelivered) }
        #expect(got == ["3", "4"])
    }

    @Test("the queue persists across a relaunch: held kept, stale native and mid-send reset")
    func persists() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cq-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let a = ChatQueueStore(fileURL: url)
        var sending = held("mid-send")
        sending.sending = true
        a.update("local:ws:3") { $0 += [held("keep me"), sending] }
        a.update("ephemeral:x") { $0.append(held("demo only")) }
        let b = ChatQueueStore(fileURL: url)
        #expect(b.messages("local:ws:3").map(\.text) == ["keep me", "mid-send"])
        #expect(b.messages("local:ws:3").allSatisfy { !$0.sending })
        #expect(b.messages("local:ws:3").first?.target?.expectWindowID == "@41")
        #expect(b.messages("ephemeral:x").isEmpty)

        let now = Date()
        var oldNative = QueuedMessage(text: "in the agent's queue", held: false, editable: true, baseline: 0)
        oldNative.queuedAt = now.addingTimeInterval(-7_200)
        var oldHeld = held("ancient")
        oldHeld.queuedAt = now.addingTimeInterval(-8 * 86_400)
        let r = ChatQueueStore.restored(["k": [oldNative, oldHeld, held("fresh")]], now: now)
        #expect(r["k"]?.map(\.text) == ["fresh"])
    }
    @Test("S1-6: a typed held message stays on the strip, Delivered, until it is a turn")
    func deliveredStaysUntilTurn() async {
        let store = fastStore()
        let driver = ChatQueueStore.Driver(isWorking: { false }, deliver: { _, _ in .typed })
        store.update("k") { $0.append(held("steer me")) }
        _ = await store.deliverHeld("k", driver: driver, fallback: nil)
        let q = store.messages("k").first
        #expect(q?.isDelivered == true)
        #expect(q?.held == false)
        let again = q.map { ChatQueueStore.deliverable($0) } ?? true
        #expect(!again)   // never typed twice
        #expect(ChatQueueStore.nextHeld(store.messages("k")) == nil)
        // An older saved queue (no flag) still decodes.
        let json = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","text":"x","queuedAt":0,"held":true,"editable":true,"baseline":0,"offset":0,"sending":false}"#
        let old = try? JSONDecoder().decode(QueuedMessage.self, from: Data(json.utf8))
        #expect(old?.isDelivered == false)
    }

    // MARK: S1-1 — a new session reusing the tab never gets the old one's messages

    @Test("S1-1: a tab key's messages go to the session they were written in")
    func claimSortsByOwner() {
        let store = fastStore()
        let old = UUID(), new = UUID()
        let agentStart = Date().addingTimeInterval(-60)
        var stale = held("from the old session"); stale.sessionID = old
        stale.failure = ChatQueueStore.notTypedText
        var legacyOld = held("legacy, before this agent"); legacyOld.queuedAt = agentStart.addingTimeInterval(-600)
        var legacyNew = held("legacy, while this agent ran"); legacyNew.queuedAt = agentStart.addingTimeInterval(10)
        store.update("local:ws:1") { $0 += [stale, legacyOld, legacyNew] }
        store.claim(tabKey: "local:ws:1", session: new, agentStarted: agentStart,
                    chatSince: Date())
        #expect(store.messages("local:ws:1").isEmpty)
        // The old session's keeps under its own key (its paused view shows it).
        #expect(store.messages(ChatQueueStore.sessionKey(old)).map(\.text) == ["from the old session"])
        // The new one gets only what was written while its agent ran.
        let mine = store.messages(ChatQueueStore.sessionKey(new))
        #expect(mine.map(\.text) == ["legacy, while this agent ran"])
        #expect(mine.first?.sessionID == new)
    }

    @Test("S1-1: an unattributed message is left alone until the agent's start is known")
    func claimWaitsForAgentStart() {
        let store = fastStore()
        var legacy = held("legacy"); legacy.queuedAt = Date().addingTimeInterval(-3600)
        store.update("local:ws:1") { $0.append(legacy) }
        store.claim(tabKey: "local:ws:1", session: UUID(), agentStarted: nil, chatSince: Date())
        #expect(store.messages("local:ws:1").count == 1)
    }

    @Test("S1-1: the store never types a message into a tab another session now holds")
    func driverRefusesOtherSession() async {
        let store = fastStore()
        let old = UUID()
        var q = held("old session's"); q.sessionID = old
        let key = ChatQueueStore.sessionKey(old)
        store.update(key) { $0.append(q) }
        var typed: [String] = []
        let driver = ChatQueueStore.Driver(
            isWorking: { false },
            deliver: { text, _ in typed.append(text); return .typed },
            accepts: { $0.sessionID == UUID() })   // the tab holds someone else
        let out = await store.deliverHeld(key, driver: driver, fallback: nil)
        #expect(out == nil)
        #expect(typed.isEmpty)
        #expect(store.messages(key).count == 1)
    }

    @Test("S1-1: a new session's chat in a reused tab shows none of the old session's held messages")
    func newSessionInReusedTab() async {
        let store = fastStore()
        let p = Provider()
        p.working = true
        let ws = UUID()
        var oldSession = AgentSession(profileID: ws, tool: .claude, title: "old")
        oldSession.id = UUID()
        let newSession = AgentSession(profileID: ws, tool: .claude, title: "new")
        var stale = held("old held"); stale.sessionID = oldSession.id
        stale.failure = ChatQueueStore.notTypedText
        store.update("local:ws:1") { $0.append(stale) }
        let chat = BeautifiedSessionModel(provider: p)
        chat.queueStore = store
        chat.draftKey = "local:ws:1"
        chat.currentSession = { newSession }
        // Not bound yet: the tab key's stale message isn't shown as this one's.
        #expect(chat.queued.isEmpty)
        chat.start()
        await waitUntil { chat.queueKey == ChatQueueStore.sessionKey(newSession.id) }
        #expect(chat.queueKey == ChatQueueStore.sessionKey(newSession.id))
        #expect(chat.queued.isEmpty)
        #expect(store.messages(ChatQueueStore.sessionKey(oldSession.id)).count == 1)
        chat.stop()
        #expect(p.typed.isEmpty)
    }
}

@Suite("Chat typing targets")
struct ChatTypingTargetTests {
    @Test("a chat's target pins the window id and the markers it carries")
    func chatTarget() {
        let t = PaneTarget.chat(window: 4, windowID: "@17", display: "K2", worktree: "wt/k2")
        #expect(t.ref == .windowID("@17"))
        #expect(t.expectWindowID == "@17")
        #expect(t.expectDisplay == "K2")
        #expect(t.expectWorktree == "wt/k2")
        #expect(t.foreground == .agent)
        let g = PaneTypeGuard.guardFunction(t)
        #expect(g.contains("'@17'") && g.contains("'K2'") && g.contains("'wt/k2'"))
        // No id known: the index, still checked against the markers.
        let byIndex = PaneTarget.chat(window: 4, windowID: nil, display: "", worktree: nil)
        #expect(byIndex.ref == .index(4))
        #expect(byIndex.expectDisplay == nil && byIndex.expectWindowID == nil)
        // A malformed id is never spliced.
        #expect(PaneTarget.chat(window: 4, windowID: "@1; rm", display: nil, worktree: nil).ref == .index(4))
    }

    @Test("keys and picker answers go through the guard, and nothing else is spliced")
    func guardedKeys() {
        let t = PaneTarget.chat(window: 2, windowID: "@9", display: nil, worktree: nil)
        let keys = PaneTypeGuard.keysCommand(target: t, keys: ["Down", "Enter", "; rm -rf /"])
        #expect(keys.hasPrefix(PaneTypeGuard.prelude(t)))
        #expect(keys.contains("_bg && tmux send-keys -t \"$_bt\" Down"))
        #expect(!keys.contains("rm -rf"))
        #expect(!keys.contains("bromure:2"))
        let answer = PaneTypeGuard.answerKeysCommand(target: t, keys: ["1", "Right", "Enter", "; rm -rf /"])
        #expect(answer.hasPrefix(PaneTypeGuard.prelude(t)))
        #expect(answer.contains("{ _bg || exit 1; if \(PaneTypeGuard.pickerVisibleInTarget); then tmux send-keys -t \"$_bt\" -l 1 || exit 1; _dg=1; _dk='1'; elif [ -z \"$_dg\" ]; then exit 1; fi; }"))
        #expect(answer.contains("{ _bg || exit 1; tmux send-keys -t \"$_bt\" Enter || exit 1; }"))
        #expect(!answer.contains("rm -rf"))
        #expect(PaneTypeGuard.answerKeysCommand(target: t, keys: ["; rm -rf /"]).isEmpty)
        // The board's by-index entry point is guarded the same way.
        #expect(CodingTaskEngine.answerKeysCommand(tabIndex: 3, keys: ["1"])
                == PaneTypeGuard.answerKeysCommand(target: .index(3), keys: ["1"]))
    }

    @Test("a target round-trips through JSON (a queued message persists it)")
    func codable() throws {
        let t = PaneTarget.chat(window: 1, windowID: "@3", display: "x", worktree: nil)
        let back = try JSONDecoder().decode(PaneTarget.self, from: JSONEncoder().encode(t))
        #expect(back == t)
    }

}
