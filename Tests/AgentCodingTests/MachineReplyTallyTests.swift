import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

/// Board task "Two bugs with the inbox": an agent on a Sidecar that had just
/// finished its turn never showed in the inbox's For you. A session is
/// unread when it has more replies than reads, and a Sidecar kept no reply
/// count, so its sessions never read unread. This host counts them now.
@Suite("Attached machines: replies counted here when the machine keeps none")
struct MachineReplyTallyTests {
    typealias Tally = AttachedMachine.MachineReplyTally

    private func session(_ id: UUID, window: Int = 1, activeAt: Date? = nil) -> AgentSession {
        var s = AgentSession(profileID: UUID(), tool: .claude, title: "Agent", cwd: "~/x", windowIndex: window)
        s.id = id
        s.activeAt = activeAt
        return s
    }

    private func poll(_ s: AgentSession, _ status: AgentStatus?, counts: Bool = false,
                      lastReply: Date? = nil, _ tallies: inout [UUID: Tally]) -> AgentSession {
        var d: [String: Any] = ["id": s.id.uuidString]
        if counts { d["replies"] = 7 }
        let tabs: [Int: AgentStatus] = status.flatMap { st in s.windowIndex.map { [$0: st] } } ?? [:]
        // As the poll does: the transcript is read only for a stamp the
        // tally would take for a start.
        let ask = AttachedMachine.stampsToConfirm([s], listed: [d], tabs: tabs, tallies: tallies)
        let replies = lastReply.flatMap { r in ask.isEmpty ? nil : [s.id: r] } ?? [:]
        return AttachedMachine.tallyReplies([s], listed: [d], tabs: tabs, lastReply: replies, tallies: &tallies)[0]
    }

    @Test("the finding: a turn that ends on a Sidecar reads unread; first sight doesn't")
    func turnEndsUnread() {
        let id = UUID()
        var t: [UUID: Tally] = [:]
        var s = poll(session(id), .done, &t)
        #expect(!s.isUnread, "first sight is a baseline")
        s = poll(session(id), .working, &t)
        #expect(!s.isUnread)
        s = poll(session(id), .done, &t)
        #expect(s.isUnread && s.replies == 1)
        // A question counts too, once.
        s = poll(session(id), .needsInput, &t)
        s = poll(session(id), .needsInput, &t)
        #expect(s.replies == 2)
    }

    @Test("a turn too quick for a poll to see it working counts by its stamp; an agent's start doesn't")
    func stampCounts() {
        let id = UUID(), t0 = Date()
        var t: [UUID: Tally] = [:]
        _ = poll(session(id, activeAt: nil), nil, &t)                 // no agent yet
        var s = poll(session(id, activeAt: t0), .done, &t)           // the agent started: stamp, not a reply
        #expect(s.replies == 0)
        s = poll(session(id, activeAt: t0.addingTimeInterval(5)), .done, &t)
        #expect(s.replies == 1)
        s = poll(session(id, activeAt: t0.addingTimeInterval(9)), .working, &t)
        #expect(s.replies == 1, "a stamp while it works is the next turn starting")
        s = poll(session(id, activeAt: t0.addingTimeInterval(20)), nil, &t)
        #expect(s.replies == 1, "its tab gone from the listing: no turn to count")
    }

    /// Finding: "Claude startup can create an unread reply before any turn".
    /// The agent's tab reads done before any hook, so the first poll is a
    /// baseline; SessionStart then stamped the window, and the next poll
    /// counted a turn the user never asked for.
    @Test("the finding: a fresh agent's start stamp, before any turn, isn't a reply")
    func startStampBeforeFirstTurn() {
        let id = UUID(), t0 = Date()
        var t: [UUID: Tally] = [:]
        var s = poll(session(id, activeAt: nil), .done, &t)              // running, no hook yet: done
        s = poll(session(id, activeAt: t0), .done, &t)                   // SessionStart's stamp
        #expect(s.replies == 0 && !s.isUnread)
        // The first real turn still counts, by its stamp.
        s = poll(session(id, activeAt: t0.addingTimeInterval(30)), .done, &t)
        #expect(s.replies == 1)
        // The folder-trust dialog first (a question on screen), then start.
        let id2 = UUID()
        var t2: [UUID: Tally] = [:]
        _ = poll(session(id2, activeAt: nil), .needsInput, &t2)
        s = poll(session(id2, activeAt: t0), .done, &t2)
        #expect(s.replies == 0)
    }

    /// Finding: "Attached machines can lose the first completed Claude
    /// reply between polls". No poll saw the start: startup, the first
    /// prompt and its Stop all came while the link was down, and the next
    /// poll's only stamp is the Stop's.
    @Test("the finding: a missed startup, then a first prompt answered: one reply, by the transcript")
    func missedStartupFirstReply() {
        let id = UUID(), created = Date()
        var t: [UUID: Tally] = [:]
        var fresh = session(id, activeAt: nil); fresh.createdAt = created
        _ = poll(fresh, .done, &t)                                       // running, no hook yet
        var stop = fresh; stop.activeAt = created.addingTimeInterval(40)  // the Stop's stamp
        #expect(AttachedMachine.stampsToConfirm([stop], listed: [["id": id.uuidString]],
                                                tabs: [1: .done], tallies: t).map(\.id) == [id])
        let s = poll(stop, .done, lastReply: created.addingTimeInterval(38), &t)
        #expect(s.replies == 1 && s.isUnread)
        // Its next turn counts by its stamp, with no read.
        var next = stop; next.activeAt = created.addingTimeInterval(90)
        #expect(AttachedMachine.stampsToConfirm([next], listed: [["id": id.uuidString]],
                                                tabs: [1: .done], tallies: t).isEmpty)
        #expect(poll(next, .done, &t).replies == 2)
    }

    @Test("a start stamp with no reply in the transcript, or only a resumed conversation's old ones, isn't a reply")
    func startStampNoNewReply() {
        let id = UUID(), created = Date()
        var t: [UUID: Tally] = [:]
        var fresh = session(id, activeAt: nil); fresh.createdAt = created
        _ = poll(fresh, .done, &t)
        var start = fresh; start.activeAt = created.addingTimeInterval(5)
        #expect(poll(start, .done, &t).replies == 0)
        // Resumed in a new tab: the conversation's replies predate it.
        var resumed = start
        resumed.windowIndex = 4; resumed.resumedAt = created.addingTimeInterval(300)
        resumed.activeAt = created.addingTimeInterval(302)
        #expect(poll(resumed, .done, lastReply: created.addingTimeInterval(200), &t).replies == 0)
        // ... and one after the resume does count.
        var answered = resumed; answered.windowIndex = 6
        answered.resumedAt = created.addingTimeInterval(400); answered.activeAt = created.addingTimeInterval(460)
        #expect(poll(answered, .done, lastReply: created.addingTimeInterval(455), &t).replies == 1)
    }

    @Test("the transcript's last reply is its last timed assistant text")
    func lastReplyInTranscript() {
        let t0 = Date()
        let items = [TranscriptItem(id: 0, kind: .userText("go"), timestamp: t0),
                     TranscriptItem(id: 1, kind: .assistantText("done"), timestamp: t0.addingTimeInterval(5)),
                     TranscriptItem(id: 2, kind: .userText("more"), timestamp: t0.addingTimeInterval(9)),
                     TranscriptItem(id: 3, kind: .assistantText("untimed"), timestamp: nil)]
        #expect(AttachedMachine.lastReply(items) == t0.addingTimeInterval(5))
        #expect(AttachedMachine.lastReply(Array(items.prefix(1))) == nil)
    }

    @Test("a resumed agent's start in a new tab isn't a reply")
    func resumeStartInNewTab() {
        let id = UUID(), t0 = Date()
        var t: [UUID: Tally] = [:]
        _ = poll(session(id, window: 1, activeAt: t0), .done, &t)
        var s = poll(session(id, window: 4, activeAt: t0.addingTimeInterval(60)), .done, &t)
        #expect(s.replies == 0)
        // Its turns in that tab count again.
        s = poll(session(id, window: 4, activeAt: t0.addingTimeInterval(90)), .done, &t)
        #expect(s.replies == 1)
    }

    @Test("a machine that counts its own replies is left to it")
    func machineCounts() {
        let id = UUID()
        var t: [UUID: Tally] = [:]
        var s = session(id); s.replies = 7; s.readReplies = 7
        _ = poll(s, .working, counts: true, &t)
        let out = poll(s, .done, counts: true, &t)
        #expect(out.replies == 7)
        #expect(t[id] == nil)
    }

    @Test("a session no longer listed drops its tally; the listing carries the counts to clients")
    func pruneAndCounts() {
        let a = UUID(), b = UUID()
        var t: [UUID: Tally] = [a: Tally(replies: 3, read: 1), b: Tally(replies: 1, read: 1)]
        _ = AttachedMachine.tallyReplies([session(a)], listed: [["id": a.uuidString]], tabs: [:], tallies: &t)
        #expect(t[b] == nil && t[a]?.replies == 3)
        let listed = AttachedMachine.withCounts([["id": a.uuidString], ["id": b.uuidString]], t)
        #expect(listed[0]["replies"] as? Int == 3 && listed[0]["readReplies"] as? Int == 1)
        #expect(listed[1]["replies"] == nil)
    }
}
