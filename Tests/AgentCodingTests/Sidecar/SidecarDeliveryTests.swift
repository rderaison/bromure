import Foundation
import Testing

// The Mac Sidecar is an executable of its own: the sources beside this file
// are links into Sources/AgentHost, compiled into the tests.

/// A tab running a Claude-like agent: an input box, a dialog that can be up,
/// an Enter it may miss.
private final class FakeTab: TypingTab, @unchecked Sendable {
    private let lock = NSLock()
    var state = TypingTabState.open("@1")
    var fronts: [TypingFront] = [.agent]
    var dialog = false
    var dialogAfterPaste = false
    var deaf = 0
    var canPaste = true
    var spinning = false
    var isStarting = false
    var isFresh = false
    private(set) var box = ""
    private(set) var got: [String] = []
    private(set) var pastes = 0
    private(set) var overlapped = false
    private var ticks = 0

    private func locked<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }
    func find() -> TypingTabState { locked { state } }
    func front() -> TypingFront { locked { fronts.count > 1 ? fronts.removeFirst() : fronts[0] } }
    func screen() -> TypingScreen? {
        locked {
            if spinning { ticks += 1 }
            let numbered = readsAsMenu("❯ " + box)
            return TypingScreen(text: got.joined(separator: "\n") + "|\(ticks)|" + (dialog ? "?" : box),
                                menu: dialog || numbered, box: dialog ? nil : box)
        }
    }
    func readsAsMenu(_ text: String) -> Bool { text.hasPrefix("❯ 1.") }
    func paste(_ body: String) -> Bool {
        locked {
            guard canPaste else { return false }
            if !box.isEmpty { overlapped = true }
            box += body
            pastes += 1
            if dialogAfterPaste { dialog = true }
            return true
        }
    }
    func enter() -> Bool {
        locked {
            if deaf > 0 { deaf -= 1; return true }
            got.append(box); box = ""
            return true
        }
    }
    func answer() { locked { dialog = false } }
}

@Suite("Mac Sidecar: typing a message says what came of it")
struct MacSidecarTypingTests {
    private func typing(_ t: FakeTab, patience: TimeInterval = 90, lanes: TypingLanes = .init(),
                        waiting: @escaping (String) -> Void = { _ in }) -> MessageTyping {
        MessageTyping(tab: t, lanes: lanes, patience: patience, waiting: waiting, hurry: 100)
    }

    @Test("typed, once, and the box is empty")
    func plain() {
        let t = FakeTab()
        #expect(typing(t).type("hello") == .typed)
        #expect(t.got == ["hello"] && t.pastes == 1)
    }

    @Test("a dialog that stays up: not typed, with the reason; one that is answered: typed")
    func dialogs() {
        let t = FakeTab(); t.dialog = true
        #expect(typing(t).type("hello") == .notTyped(MessageTyping.dialog))
        #expect(t.pastes == 0)
        #expect(typing(t, waiting: { _ in t.answer() }).type("hello") == .typed)
        #expect(t.got == ["hello"])
    }

    @Test("a dialog after the paste holds the Enter, and says the text is in the box")
    func dialogAfterPaste() {
        let t = FakeTab(); t.dialogAfterPaste = true
        guard case .leftInBox(let why) = typing(t).type("hello") else { Issue.record("sent into a dialog"); return }
        #expect(why.contains("input box") && t.got.isEmpty)
        let u = FakeTab(); u.dialogAfterPaste = true
        #expect(typing(u, waiting: { _ in u.answer() }).type("hello") == .typed)
        #expect(u.pastes == 1)
    }

    @Test("a shell in front gets nothing, before the paste and before the Enter")
    func shellInFront() {
        let t = FakeTab(); t.fronts = [.other]
        #expect(typing(t).type("rm -rf x") == .notTyped(MessageTyping.noAgent))
        #expect(t.pastes == 0)
        let u = FakeTab(); u.fronts = [.agent, .agent, .other]
        guard case .leftInBox = typing(u).type("rm -rf x") else { Issue.record("the shell got an Enter"); return }
        #expect(u.got.isEmpty)
    }

    @Test("only the foreground group counts: an agent suspended behind a shell or an editor doesn't")
    func foregroundGroup() {
        let ps = """
        ttys003  400  300 /bin/zsh -l
        ttys003  400  400 vim notes
        ttys003  400  500 node /opt/homebrew/bin/codex
        ttys004  600  600 /Users/u/.local/share/claude/versions/2.1.3
        """
        #expect(ForegroundGroup.agent(ps: ps, tty: "ttys003") == nil)
        #expect(ForegroundGroup.agent(ps: ps, tty: "ttys004") == "claude")
    }

    @Test("an agent that is only starting is waited for")
    func starting() {
        let t = FakeTab(); t.isStarting = true; t.fronts = [.other, .other, .agent]
        #expect(typing(t).type("hello") == .typed)
    }

    @Test("an Enter the agent missed is pressed again; one it never takes is reported, spinner or not")
    func missedEnter() {
        let t = FakeTab(); t.deaf = 1
        #expect(typing(t).type("hello") == .typed)
        #expect(t.got == ["hello"])
        let u = FakeTab(); u.deaf = 9; u.spinning = true
        guard case .leftInBox = typing(u).type("hello") else { Issue.record("a moving screen passed for sent"); return }
    }

    @Test("a message that starts \"1.\" isn't a menu")
    func numbered() {
        let t = FakeTab()
        #expect(typing(t).type("1. Fix the login") == .typed)
    }

    @Test("a closed tab, a paste tmux refused")
    func failures() {
        let t = FakeTab(); t.state = .gone
        #expect(typing(t).type("hello") == .notTyped(MessageTyping.tabGone))
        let u = FakeTab(); u.canPaste = false
        #expect(typing(u).type("hello") == .notTyped(MessageTyping.pasteFailed))
    }

    @Test("messages to one tab take turns")
    func turns() async {
        let t = FakeTab(), lanes = TypingLanes()
        let m = typing(t, patience: 900, lanes: lanes)
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let g = DispatchGroup()
            for i in 0..<4 {
                g.enter()
                Thread.detachNewThread { _ = m.type("message \(i)"); g.leave() }
            }
            g.notify(queue: .global()) { c.resume() }
        }
        #expect(t.got.sorted() == (0..<4).map { "message \($0)" })
        #expect(!t.overlapped)
    }
}

@Suite("Mac Sidecar: a send's reply")
struct MacSidecarSendOpsTests {
    private let session = UUID()

    @Test("typed and failed answer at once; the failure carries its reason")
    func done() throws {
        let ops = SendOps()
        let r = try ops.start(session, deliver: { _ in .typed }).reply(within: 5).get()
        #expect(r["ok"] as? Bool == true && r["delivery"] as? String == "typed")
        guard case .failure(let e) = ops.start(session, deliver: { _ in .failed(.bad("no")) }).reply(within: 5) else {
            Issue.record("a failed send said ok"); return
        }
        #expect(e.status == 400 && e.message == "no")
    }

    @Test("still waiting: pending with the reason, and send-status tells the rest, to that session only")
    func pending() throws {
        let ops = SendOps(), go = DispatchSemaphore(value: 0), told = DispatchSemaphore(value: 0)
        let op = ops.start(session, deliver: { o in o.setWaiting("dialog"); told.signal(); go.wait(); return .resumed })
        told.wait()
        let r = try op.reply(within: 0.05).get()
        #expect(r["ok"] as? Bool == false && r["delivery"] as? String == "pending" && r["reason"] as? String == "dialog")
        let id = r["op"] as? String
        #expect(try ops.status(session, op: id).get()["delivery"] as? String == "pending")
        if case .success = ops.status(UUID(), op: id) { Issue.record("another session read the send") }
        go.signal()
        _ = op.reply(within: 5)
        #expect(try ops.status(session, op: id).get()["delivery"] as? String == "resumed")
        if case .success = ops.status(session, op: UUID().uuidString) { Issue.record("an unknown send has a status") }
    }

    @Test("review comments: one send at a time, and `after` runs before the reply")
    func reviews() throws {
        let ops = SendOps(), go = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var stamped = false
        nonisolated(unsafe) var begun = 0
        func send() -> (op: SendOps.Op, mine: Bool)? {
            ops.review(session) { done in
                begun += 1
                return ops.start(session, deliver: { _ in go.wait(); return .typed }, after: { _ in stamped = true; done() })
            }
        }
        let a = try #require(send()), b = try #require(send())
        #expect(a.mine && !b.mine && a.op === b.op && begun == 1)
        go.signal()
        _ = try b.op.reply(within: 5).get()
        #expect(stamped)
        go.signal()
        #expect(send()?.mine == true)
    }
}
