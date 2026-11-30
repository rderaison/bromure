import Foundation
import Testing
@testable import bromure_ac

/// Finding: "Pending session sends are discarded before their final outcome
/// is checked". A send whose inbox write outlasted the endpoint's budget was
/// answered 200 `ok: true, delivery: pending`; the fat client's
/// `sessionCommand` dropped the reply, the iOS room composer cleared its
/// draft, and nothing asked `send-status` -- so a send that then failed lost
/// the message without a word. Now pending is answered 202 and not "ok", and
/// a client send follows it to its outcome.
@Suite("Session sends: pending is followed to its outcome, never taken for delivered")
struct SessionSendFollowTests {
    typealias Reply = (status: Int, json: [String: Any])

    /// Runs `followSessionSend` against scripted replies: `send` first, then
    /// one per `send-status`. Returns the outcome and the actions asked.
    /// On a fake clock: a wait takes its time, a request `took` (at most the
    /// time it was given).
    private func follow(_ replies: [Reply?], deadline: TimeInterval = 10,
                        took: TimeInterval = 0) async -> (RemoteHostController.SessionSendResult, [String]) {
        var queue = replies
        var asked: [String] = []
        var clock: TimeInterval = 0
        let result = await RemoteHostController.followSessionSend(text: "hi", request: { action, body, within in
            asked.append(action)
            if action == "send-status" { #expect(body["op"] as? String == "OP") }
            clock += min(took, within)
            return queue.isEmpty ? nil : queue.removeFirst()
        }, wait: { clock += $0 }, now: { clock }, deadline: deadline, interval: 1)
        return (result, asked)
    }

    private let pending: Reply = (202, ["ok": false, "delivery": "pending", "op": "OP"])

    @Test("a pending send that later fails is a failure, not a delivery")
    func lateFailure() async {
        let (r, asked) = await follow([pending, pending, (400, ["error": "Couldn't write to the inbox"])])
        #expect(r == .failed("Couldn't write to the inbox"))
        #expect(asked == ["send", "send-status", "send-status"])
    }

    @Test("a pending send that goes in is delivered with how it went")
    func lateSuccess() async {
        let (r, _) = await follow([pending, nil, (200, ["ok": true, "delivery": "queued"])])
        #expect(r == .delivered("queued"))
    }

    @Test("pending past the deadline, or forgotten by the host, is unknown -- never delivered")
    func neverSettles() async {
        let (stuck, asked) = await follow([pending] + Array(repeating: pending, count: 20), deadline: 3)
        if case .unknown = stuck {} else { Issue.record("still pending read as \(stuck)") }
        #expect(asked.count == 3)   // the send, then checks at 1 s and 2 s
        let (forgot, _) = await follow([pending, (400, ["error": "unknown send"])])
        if case .unknown = forgot {} else { Issue.record("a forgotten send read as \(forgot)") }
        let (noOp, _) = await follow([(202, ["delivery": "pending"])])
        if case .unknown = noOp {} else { Issue.record("pending without an op read as \(noOp)") }
    }

    /// Finding CWE-400: "Session send follow-up can block the composer far
    /// past its 120-second deadline". Only the 2 s waits counted toward it:
    /// status checks that each ran out a 12 s timeout kept it going ~14 min.
    @Test("the deadline is wall-clock: status checks that hang use it up, and each gets only what's left")
    func wallClockDeadline() async {
        var clock: TimeInterval = 0
        var given: [TimeInterval] = []
        let result = await RemoteHostController.followSessionSend(text: "hi", request: { action, _, within in
            if action == "send" { return (202, ["ok": false, "delivery": "pending", "op": "OP"]) }
            given.append(within)
            clock += min(12, within)   // no answer: the request runs out its time
            return nil
        }, wait: { clock += $0 }, now: { clock })
        if case .unknown = result {} else { Issue.record("a follow-up that never heard back read as \(result)") }
        #expect(clock <= 120, "followed for \(clock) s")
        #expect(given.count < 60 && given.count >= 8, "\(given.count) checks")
        // Each check is bounded by the time left, never past the deadline.
        var t: TimeInterval = 0
        for w in given { t += 2; #expect(w <= 120 - t + 0.001); t += min(12, w) }
    }

    @Test("a check bounded by the time left: one that would answer too late counts as none")
    func racing() async {
        let quick = await RemoteHostController.racing(1) { () -> Int? in 7 }
        #expect(quick == 7)
        let t = Date()
        let late = await RemoteHostController.racing(0.2) { () -> Int? in
            try? await Task.sleep(nanoseconds: 3_000_000_000); return 7
        }
        #expect(late == nil)
        #expect(Date().timeIntervalSince(t) < 2, "waited for the late answer")
        #expect(await RemoteHostController.racing(0) { () -> Int? in 7 } == nil)
    }

    @Test("answered at once: typed, an older host's plain ok, an error, no answer")
    func immediate() async {
        #expect(await follow([(200, ["ok": true, "delivery": "typed"])]).0 == .delivered("typed"))
        #expect(await follow([(200, ["ok": true])]).0 == .delivered("sent"))
        #expect(await follow([(400, ["error": "unknown session"])]).0 == .failed("unknown session"))
        if case .unknown = await follow([nil]).0 {} else { Issue.record("no answer read as an outcome") }
    }

    @Test("the endpoint answers pending 202 and not ok; done 200; an error 400")
    func endpoint() {
        let op = UUID()
        let pending = SwitchboardEngine.endpointReply(.pending, op: op)
        #expect(pending["ok"] as? Bool == false)
        #expect(SwitchboardEngine.httpStatus(pending) == 202)
        #expect(SwitchboardEngine.httpStatus(SwitchboardEngine.endpointReply(.done(.typed), op: op)) == 200)
        #expect(SwitchboardEngine.httpStatus(SwitchboardEngine.endpointReply(.failed("no"), op: op)) == 400)
        #expect(SwitchboardEngine.httpStatus(["ok": true]) == 200)
    }

    private func src(_ path: String) throws -> String {
        try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(path), encoding: .utf8)
    }

    @Test("the room composer follows the send and clears its draft only once it's delivered")
    func composerWired() throws {
        let room = try src("ios/BromureRemote/Sources/BromureRemote/RoomScreens.swift")
        #expect(!room.contains("sessionCommand(id, \"send\""))
        #expect(room.contains("switch await controller.sendToSession(id, text: message)"))
        let delivered = try #require(room.range(of: "case .delivered:"))
        let failed = try #require(room.range(of: "case .failed(let why):"))
        let clear = try #require(room.range(of: "draft = \"\"", range: delivered.upperBound..<room.endIndex))
        #expect(clear.lowerBound < failed.lowerBound)
        let server = try src("Sources/AgentCoding/AutomationServer.swift")
        #expect(server.contains("sendResponse(fd: fd, status: SwitchboardEngine.httpStatus(r), body: r)"))
        // No other client sends to a session fire-and-forget.
        let fat = try src("Sources/AgentCoding/FatClientController.swift")
        #expect(!fat.contains("sessionCommand(id, \"send\""))
    }
}
