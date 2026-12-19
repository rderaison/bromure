import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

/// Finding (CWE-362): "Bulk Switchboard routing can mark a finding delivered
/// without sending its brief". Routing several findings at once started one
/// typing per finding into the same Switchboard pane. While the first one's
/// paste sat in the input box settling, the second probed the box, took
/// that text for its own (the two requests open with the same words), sent
/// its Enter, and reported its own brief delivered without typing it.
/// Typings into one pane now take turns (`lane`).
@Suite("Typings into one pane take turns")
struct PaneTypingLaneTests {
    private static let rule = String(repeating: "─", count: 40)
    private static func screen(_ s: String) -> String { "\(rule)\n❯ \(s)\n\(rule)\n  ? for shortcuts" }

    /// A pane whose paste stays in the box for `settle` before its Enter
    /// takes it. Records what was submitted, and what Enter-only commands
    /// sent (a bare Enter submits whatever the box holds).
    private actor Pane {
        var box = ""
        var submitted: [String] = []
        let settle: UInt64
        init(settle: UInt64) { self.settle = settle }

        func exec(_ cmd: String) async -> String {
            if cmd.contains("load-buffer") {
                let text = Self.pasted(cmd)
                box = text
                try? await Task.sleep(nanoseconds: settle)   // the paste settling, still in the box
                submitted.append(box)
                box = ""
                return PaneTypeGuard.typedMarker
            }
            if cmd.contains("send-keys") {
                submitted.append(box)
                box = ""
                return PaneTypeGuard.typedMarker
            }
            // A probe (the paste and Enter commands read the pane too, for
            // a menu: matched above).
            if cmd.contains("capture-pane") { return PaneTypingLaneTests.screen(box) }
            return ""
        }

        /// The text a paste command carries (`echo <base64> | base64 -d`).
        static func pasted(_ cmd: String) -> String {
            guard let end = cmd.range(of: " | base64 -d"),
                  let r = cmd.range(of: "echo ", options: .backwards, range: cmd.startIndex..<end.lowerBound),
                  let data = Data(base64Encoded: String(cmd[r.upperBound..<end.lowerBound])) else { return "?" }
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        }
    }

    private static func request(_ file: String) -> String {
        "Please find the session best placed to fix a medium-severity code-review finding in rderaison/bromure. "
            + "The details are in \(file) — output of an automated scan."
    }

    private func typeBoth(lane: String?) async -> (CodingTaskEngine.TypeResult, CodingTaskEngine.TypeResult, [String]) {
        let pane = Pane(settle: 300_000_000)
        let a = Self.request("/home/ubuntu/.bromure/inbox/finding-aaaa/finding.md")
        let b = Self.request("/home/ubuntu/.bromure/inbox/finding-bbbb/finding.md")
        let first = Task {
            await CodingTaskEngine.typeWhenFreeResult(exec: { await pane.exec($0) }, target: .index(1),
                                                      text: a, patience: 5, lane: lane)
        }
        // The second starts while the first's paste is in the box.
        try? await Task.sleep(nanoseconds: 100_000_000)
        let second = Task {
            await CodingTaskEngine.typeWhenFreeResult(exec: { await pane.exec($0) }, target: .index(1),
                                                      text: b, patience: 5, lane: lane)
        }
        let ra = await first.value, rb = await second.value
        return (ra, rb, await pane.submitted)
    }

    @Test("the finding: two requests to one pane at once both get their own text submitted")
    func bothBriefsSent() async {
        let key = PaneTypingLanes.key(profileID: UUID(), target: .index(1))
        let (ra, rb, submitted) = await typeBoth(lane: key)
        #expect(ra == .typed && rb == .typed)
        #expect(submitted.count == 2)
        #expect(submitted.contains { $0.contains("finding-aaaa") })
        #expect(submitted.contains { $0.contains("finding-bbbb") }, "the second brief was never typed: \(submitted)")
    }

    @Test("unqueued (the old way), the second takes the first's paste for its own")
    func withoutLaneTheBugShows() async {
        let (_, rb, submitted) = await typeBoth(lane: nil)
        #expect(rb == .typed)
        #expect(!submitted.contains { $0.contains("finding-bbbb") }, "the reproduction no longer shows the race: \(submitted)")
    }

    @Test("other panes don't wait")
    func otherPanesFree() async {
        let held = PaneTypingLanes.key(profileID: UUID(), target: .index(1))
        await PaneTypingLanes.shared.acquire(held)
        let pane = Pane(settle: 0)
        let r = await CodingTaskEngine.typeWhenFreeResult(
            exec: { await pane.exec($0) }, target: .index(2), text: "hello there", patience: 5,
            lane: PaneTypingLanes.key(profileID: UUID(), target: .index(2)))
        #expect(r == .typed)
        await PaneTypingLanes.shared.release(held)
    }

    @Test("a lane passes to each waiter in turn and is free after the last")
    func laneOrder() async {
        let key = "test-\(UUID().uuidString)"
        let lanes = PaneTypingLanes.shared
        await lanes.acquire(key)
        actor Log { var order: [Int] = []; func add(_ i: Int) { order.append(i) } }
        let log = Log()
        let waiters = (1...3).map { i in
            Task {
                await lanes.acquire(key)
                await log.add(i)
                await lanes.release(key)
            }
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(await log.order.isEmpty, "nobody runs while the lane is held")
        await lanes.release(key)
        for w in waiters { await w.value }
        #expect(await log.order.count == 3)
        // Free again: taken at once.
        await lanes.acquire(key)
        await lanes.release(key)
    }

    @Test("a pane's key names the machine and the pane")
    func keys() {
        let id = UUID()
        #expect(PaneTypingLanes.key(profileID: id, target: .index(1)) == PaneTypingLanes.key(profileID: id, target: .index(1)))
        #expect(PaneTypingLanes.key(profileID: id, target: .index(1)) != PaneTypingLanes.key(profileID: id, target: .index(2)))
        #expect(PaneTypingLanes.key(profileID: id, target: .index(1)) != PaneTypingLanes.key(profileID: UUID(), target: .index(1)))
    }
}
