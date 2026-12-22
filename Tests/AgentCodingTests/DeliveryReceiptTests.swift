import Foundation
import Testing
@testable import bromure_ac

/// A message goes in once and whole, whatever happens to the answer or to
/// whoever else types into the pane.
@Suite("A send is typed once")
struct DeliveryReceiptTests {
    /// A private tmux whose window 0 runs an "agent" that files every byte
    /// it gets, and moves its screen on Return.
    private final class Rig: @unchecked Sendable {
        let dir: URL
        let env: [String: String]
        let out: URL

        init?() throws {
            let candidates = ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux",
                              NSHomeDirectory() + "/Library/Application Support/BromureSidecar/bin/tmux"]
            guard let tmux = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return nil }
            dir = FileManager.default.temporaryDirectory.appendingPathComponent("dr-\(UUID().uuidString.prefix(8))")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            out = dir.appendingPathComponent("out")
            env = ["TMUX_TMPDIR": dir.path, "LC_ALL": "en_US.UTF-8",
                   "PATH": (tmux as NSString).deletingLastPathComponent + ":/usr/bin:/bin"]
            let script = dir.appendingPathComponent("agent.pl")
            try #"""
            binmode STDIN; $| = 1;
            open(my $o, ">>", $ARGV[0]) or die; binmode $o; select((select($o), $| = 1)[0]);
            while (sysread(STDIN, my $b, 65536)) { print $o $b; print STDOUT "\r\nRECEIVED\r\n" if $b =~ /\r/; }
            """#.write(to: script, atomically: true, encoding: .utf8)
            sh("tmux new-session -d -s bromure -x 120 -y 30 \"bash -c 'stty raw -echo; exec -a kimi perl \(script.path) \(out.path)'\"")
            Thread.sleep(forTimeInterval: 0.6)
        }

        @discardableResult
        func sh(_ command: String) -> String {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", command]
            var e = ProcessInfo.processInfo.environment
            e.removeValue(forKey: "TMUX")
            p.environment = e.merging(env) { $1 }
            let o = Pipe()
            p.standardOutput = o; p.standardError = FileHandle.nullDevice
            try? p.run()
            let d = o.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return String(decoding: d, as: UTF8.self)
        }

        /// The messages the agent got: what came before each Return.
        var messages: [String] {
            Thread.sleep(forTimeInterval: 0.3)
            return String(decoding: (try? Data(contentsOf: out)) ?? Data(), as: UTF8.self)
                .components(separatedBy: "\r").filter { !$0.isEmpty }
        }

        func close() {
            sh("tmux kill-server")
            try? FileManager.default.removeItem(at: dir)
        }
    }

    private func target(_ id: String) -> PaneTarget {
        var t = PaneTarget.index(0)
        t.sendID = id
        return t
    }

    @Test("Live tmux: asked twice, typed once, the same answer")
    func sameSendTwice() throws {
        guard let rig = try Rig() else { return }
        defer { rig.close() }
        let t = target(UUID().uuidString), receipt = try #require(PaneTypeGuard.receiptPath(t))
        defer { try? FileManager.default.removeItem(atPath: receipt) }
        for _ in 0..<2 {
            #expect(PaneTypeGuard.typed(in: rig.sh(PaneTypeGuard.typeCommand(target: t, text: "hello"))))
        }
        #expect(rig.messages == ["hello"])
        // Cut short after the paste: known to be in the box, never pasted again.
        try PaneTypeGuard.unconfirmedMarker.write(toFile: receipt, atomically: true, encoding: .utf8)
        #expect(PaneTypeGuard.unconfirmed(in: rig.sh(PaneTypeGuard.typeCommand(target: t, text: "hello"))))
        #expect(rig.messages == ["hello"])
        // Another send of the same words is another message.
        let u = target(UUID().uuidString)
        defer { _ = PaneTypeGuard.receiptPath(u).map { try? FileManager.default.removeItem(atPath: $0) } }
        _ = rig.sh(PaneTypeGuard.typeCommand(target: u, text: "hello"))
        #expect(rig.messages == ["hello", "hello"])
    }

    @Test("Live tmux: an answer lost on the way back is asked for again, not typed again")
    func lostAnswer() async throws {
        guard let rig = try Rig() else { return }
        defer { rig.close() }
        var lost = false
        let t = target(UUID().uuidString)
        defer { _ = PaneTypeGuard.receiptPath(t).map { try? FileManager.default.removeItem(atPath: $0) } }
        let out = await PaneTypeGuard.runType(target: t, text: "only once") { cmd in
            let answer = rig.sh(cmd)
            if !lost, cmd.contains("base64 -d") { lost = true; return nil }
            return answer
        }
        #expect(lost && out.map(PaneTypeGuard.typed(in:)) == true)
        #expect(rig.messages == ["only once"])
    }

    @Test("Live tmux: two senders at once make two messages; a lane left behind is taken over")
    func lanes() async throws {
        guard let rig = try Rig() else { return }
        defer { rig.close() }
        async let a = Task.detached { rig.sh(PaneTypeGuard.typeCommand(target: .index(0), text: "from the chat")) }.value
        async let b = Task.detached { rig.sh(PaneTypeGuard.typeCommand(target: .index(0), text: "from a notice")) }.value
        let outs = await [a, b]
        #expect(outs.allSatisfy(PaneTypeGuard.typed(in:)))
        #expect(rig.messages.sorted() == ["from a notice", "from the chat"])
        // Its lane was given back.
        let lane = "/tmp/bromure-lane-" + rig.sh("tmux display-message -p -t bromure:0 '#{pid}-#{window_id}'")
            .filter { $0.isNumber || $0 == "-" }
        #expect(!FileManager.default.fileExists(atPath: lane))
        // One whose command was killed, over a minute ago.
        _ = rig.sh("mkdir \(lane) && touch -t 202001010000 \(lane)")
        #expect(PaneTypeGuard.typed(in: rig.sh(PaneTypeGuard.typeCommand(target: .index(0), text: "third"))))
        #expect(!FileManager.default.fileExists(atPath: lane))
    }

    @Test("Only a plain id names a receipt, and it travels with the target")
    func receiptIDs() throws {
        #expect(PaneTypeGuard.receiptPath(.index(0)) == nil)
        for bad in ["", "../x", "a b", "$(id)", String(repeating: "a", count: 81)] {
            #expect(PaneTypeGuard.receiptPath(target(bad)) == nil, "\(bad)")
        }
        let t = target("A1-0")
        #expect(PaneTypeGuard.receiptPath(t) == "/tmp/bromure-sent-A1-0")
        #expect(try JSONDecoder().decode(PaneTarget.self, from: JSONEncoder().encode(t)) == t)
        // From a client that doesn't know the field.
        let old = try JSONEncoder().encode(PaneTarget.index(3))
        #expect(!String(decoding: old, as: UTF8.self).contains("sendID"))
        var q = QueuedMessage(text: "x", held: true, editable: true, baseline: 0)
        let first = q.deliveryID
        #expect(q.deliveryID == first)
        q.redeliveries = 1
        #expect(q.deliveryID != first)
    }

    @Test("A few words of the user's that open our text too are never sent for them")
    func shortDraftIsTheUsers() async {
        let rule = String(repeating: "─", count: 60)
        func box(_ s: String) -> String { "\(rule)\n❯ \(s)\n\(rule)\n" }
        var typed = 0
        let r = await CodingTaskEngine.typeWhenFreeResult(exec: { cmd in
            if cmd.contains("send-keys") || cmd.contains("paste-buffer") { typed += 1; return PaneTypeGuard.typedMarker }
            return box("Please")
        }, target: .index(0), text: "Please find the session best placed to fix this finding", patience: 0)
        #expect(r == .draftInBox && typed == 0)
    }

    @Test("A box that can't be read isn't called empty")
    func unreadableBox() async {
        let out = await PaneTypeGuard.confirmTaken(target: .index(0), out: PaneTypeGuard.unconfirmedMarker, text: "hi",
                                                   exec: { _ in "some TUI\nwith no input box\n" }, pause: 0)
        #expect(PaneTypeGuard.unconfirmed(in: out) && !PaneTypeGuard.dropped(in: out))
    }

    @Test("A slash command typed in is done with; a path is a message")
    @MainActor
    func slashCommands() async {
        func q(_ s: String) -> QueuedMessage {
            QueuedMessage(text: s, held: true, editable: true, baseline: 0, target: .index(0))
        }
        #expect(q("/status").isCommand && q("/model opus").isCommand)
        #expect(!q("/tmp/x.png look").isCommand && !q("hi /status").isCommand && !q("/a\nb").isCommand)
        let store = ChatQueueStore(fileURL: nil)
        let d = ChatQueueStore.Driver(isWorking: { false }, deliver: { _, _ in .typed })
        store.update("k") { $0 = [q("/status")] }
        _ = await store.deliverHeld("k", driver: d, fallback: nil)
        #expect(store.messages("k").isEmpty)
        store.update("k") { $0 = [q("hello")] }
        _ = await store.deliverHeld("k", driver: d, fallback: nil)
        #expect(store.messages("k").first?.isDelivered == true)
    }

    @Test("A way to the agent left by a chat that is gone gives way to a current one")
    @MainActor
    func staleDriver() async {
        let store = ChatQueueStore(fileURL: nil)
        store.pollInterval = 0.02; store.idleBeforeDelivery = 0.05
        let chat = NSObject()
        store.attach("k", owner: chat, driver: .init(isWorking: { false }, deliver: { _, _ in .typed }, accepts: { _ in false }))
        store.detach("k", owner: chat)
        var typed = 0
        store.provideDriver("k", .init(isWorking: { false }, deliver: { _, _ in typed += 1; return .typed }))
        store.update("k") { $0.append(QueuedMessage(text: "hi", held: true, editable: true, baseline: 0, target: .index(5))) }
        let end = Date().addingTimeInterval(20)
        while typed == 0, Date() < end { try? await Task.sleep(nanoseconds: 20_000_000) }
        #expect(typed == 1)
    }
}
