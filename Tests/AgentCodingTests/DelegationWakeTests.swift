import Foundation
import Testing
@testable import bromure_ac

// Board task: "Delegation doesn't start a workspace" -- a workspace Memory
// saver put to rest never woke to a message from another session. Its
// sessions keep the tab they had while it's off, their agents' liveness
// unknown (nil, not false), so the notice pass waited for a live tab that
// could never come. A workspace that's off is asleep: the notice resumes the
// session, which boots it, as a chat message does.

/// A host whose workspaces are up or down as the test says; records starts.
private final class WakeHost: AgentSessionHost {
    var up: [Profile.ID: Bool] = [:]
    var started: [Profile.ID] = []
    let agentRoomStore = AgentRoomStore(mirror: true)

    /// Its guest answers only once it was started (or is up).
    var answersOnceStarted = false
    func guestExec(profileID: Profile.ID, command: String, timeout: Int) async throws -> String {
        if answersOnceStarted, up[profileID] != true, !started.contains(profileID) { throw GuestExecError.vmOff }
        return ""
    }
    func guestFileOp(profileID: Profile.ID, op: [String: Any], timeout: Int) async throws -> [String: Any] { [:] }
    func fetchSessionTranscript(_ s: AgentSession) async -> String? { nil }
    func automationWorktreeCommand(profileNameOrID: String, action: String, args: [String]) -> Bool { false }
    func pushCodexAuth(profileID: UUID) async -> Bool { true }
    func pushClaudeStandIn(profileID: UUID) async -> Bool { true }
    func profile(for id: Profile.ID) -> Profile? { nil }
    func startProfile(_ id: Profile.ID) { started.append(id) }
    func startProfileQuietly(_ id: Profile.ID) { started.append(id) }
    func workspaceUp(_ id: Profile.ID) -> Bool? { up[id] }
    func startProfileRemotely(_ id: Profile.ID) { started.append(id) }
    func unattendedLaunchRefusal(_ id: Profile.ID) -> String? { nil }
    func tabsModel(for id: Profile.ID) -> TabsModel? { nil }
    func chatIsWorking(profileID: Profile.ID, window: Int) -> Bool? { nil }
    func requestCloseTab(index: Int, profileID: Profile.ID) {}
    func isAttachedMachine(_ id: Profile.ID) -> Bool { false }
    func sessionRecord(_ id: UUID) -> AgentSession? { nil }
    func attachedMachineExec(sessionID id: UUID, command: String, timeout: Int) async throws -> String? { nil }
    func codingTaskOwnsLiveTab(profileID: Profile.ID, branch: String) -> Bool { false }
    func followSucceededSession(old: UUID, new: UUID) {}
    func typeOnMachine(profileID: Profile.ID, target: PaneTarget, text: String) async -> RemoteTypeResult { .unsupported }
    func typeIntoPane(profileID: Profile.ID, target: PaneTarget, text: String, timeout: Int) async -> String? { nil }
}

@MainActor
@Suite("Delegation: a message wakes a workspace that's off")
struct DelegationWakeTests {
    @Test("a file copied in starts a workspace that's off, only when the copy asks")
    func copyWakes() async throws {
        let host = WakeHost(); host.answersOnceStarted = true
        let off = UUID(), on = UUID(), attached = UUID()
        host.up = [off: false, on: true]
        let engine = AgentSessionEngine(store: AgentSessionStore(fileURL: testTemp.appendingPathComponent("\(UUID()).json")), delegate: host)
        let write: [String: Any] = ["op": "write", "path": "/f"]
        let first = write.merging(["wake": true]) { $1 }
        try await engine.ensureUp(for: write, in: off)
        #expect(host.started.isEmpty)
        try await engine.ensureUp(for: first, in: on)
        try await engine.ensureUp(for: first, in: attached)     // not one of this host's
        #expect(host.started.isEmpty)
        try await engine.ensureUp(for: first, in: off, remotely: true)
        #expect(host.started == [off])
    }

    private struct Setup {
        let host: WakeHost
        let sessions: AgentSessionStore
        let store: DelegationStore
        let engine: DelegationEngine
        let sessionEngine: AgentSessionEngine
        let asker: AgentSession
        let peer: AgentSession
    }

    /// An asker in one workspace, a peer in another: the peer as Memory
    /// saver leaves it (its old tab, liveness unknown) unless `rest` is off.
    private func setup(rest: Bool, peerUp: Bool?) -> Setup {
        let tmp = testTemp
        let host = WakeHost()
        let sessions = AgentSessionStore(fileURL: tmp.appendingPathComponent("sessions-\(UUID().uuidString).json"))
        let store = DelegationStore(fileURL: tmp.appendingPathComponent("delegations-\(UUID().uuidString).json"))
        let sessionEngine = AgentSessionEngine(store: sessions, delegate: host)
        let engine = DelegationEngine(store: store, sessions: sessions, sessionEngine: sessionEngine, delegate: host)
        engine.stopTicking()
        engine.scan = { _ in nil }
        engine.audit = { _, _ in }
        var asker = AgentSession(profileID: UUID(), tool: .claude, title: "Asker", cwd: "~/a", windowIndex: 3)
        asker.agentAlive = true
        sessions.upsert(asker)
        var peer = AgentSession(profileID: UUID(), tool: .claude, title: "Peer", cwd: "~/p", windowIndex: 12)
        peer.nickname = "peer"
        peer.agentAlive = nil
        if rest { peer.restingIdle = true }
        sessions.upsert(peer)
        host.up[asker.profileID] = true
        if let peerUp { host.up[peer.profileID] = peerUp }
        return Setup(host: host, sessions: sessions, store: store, engine: engine,
                     sessionEngine: sessionEngine, asker: asker, peer: peer)
    }

    private func owed(_ s: Setup) -> Bool {
        !s.store.unnoticed(for: s.peer.id, now: Date(), interrupts: DelegationNotice.interrupts).isEmpty
    }

    @Test("a peer Memory saver put to rest is woken by a request, not waited on for ever")
    func restingPeerWakes() async throws {
        let s = setup(rest: true, peerUp: nil)
        _ = try await s.engine.request(from: s.asker.id, to: "@peer", text: "Can you check the build?")
        s.engine.tick()
        #expect(!owed(s))
        #expect(s.sessions.session(s.peer.id)?.isLaunching == true)
    }

    // Finding (CWE-252): the wake marked the request READ before it was
    // known to work -- a wake refused (a model downloading) or a workspace
    // that didn't start lost the message: out of the retries, out of the
    // unread inbox.

    private func unread(_ s: Setup, _ d: Delegation) -> Int {
        s.store.delegation(d.id)?.unread(for: .child).count ?? 0
    }

    @Test("a failed wake leaves the request unread and owed again; the next wake that works reads it")
    func failedWakeKeepsRequest() async throws {
        let s = setup(rest: true, peerUp: nil)
        s.engine.wakeGrace = 0
        let d = try await s.engine.request(from: s.asker.id, to: "@peer", text: "Can you check the build?")
        s.engine.tick()
        #expect(s.sessions.session(s.peer.id)?.isLaunching == true)
        #expect(unread(s, d) == 1)   // not read while the wake is under way
        // The workspace didn't start.
        s.sessions.mutate(s.peer.id) { $0.launchingSince = nil; $0.lastError = "The workspace did not start in time" }
        s.engine.tick()
        #expect(unread(s, d) == 1)
        // Owed again at the repeat.
        #expect(!s.store.unnoticed(for: s.peer.id, now: Date().addingTimeInterval(DelegationStore.renoticeAfter + 1),
                                   interrupts: DelegationNotice.interrupts).isEmpty)
        // The repeat comes due: a second wake, and this one works.
        s.store.mutate(d.id) { dd in
            for i in dd.messages.indices { dd.messages[i].noticedAt = Date().addingTimeInterval(-DelegationStore.renoticeAfter - 1) }
        }
        s.engine.tick()
        #expect(s.sessions.session(s.peer.id)?.isLaunching == true)
        #expect(unread(s, d) == 1)
        s.sessions.mutate(s.peer.id) { $0.launchingSince = nil; $0.lastError = nil; $0.agentAlive = true }
        s.engine.tick()
        #expect(unread(s, d) == 0)
    }

    @Test("a wake that brings the agent back reads what it carried")
    func workingWakeReads() async throws {
        let s = setup(rest: true, peerUp: nil)
        let d = try await s.engine.request(from: s.asker.id, to: "@peer", text: "Can you check the build?")
        s.engine.tick()
        #expect(unread(s, d) == 1)
        s.sessions.mutate(s.peer.id) { $0.launchingSince = nil; $0.agentAlive = true }
        s.engine.tick()
        #expect(unread(s, d) == 0)
    }

    @Test("a peer whose workspace the host says is down is woken too")
    func downPeerWakes() async throws {
        let s = setup(rest: false, peerUp: false)
        _ = try await s.engine.request(from: s.asker.id, to: "@peer", text: "Can you check the build?")
        s.engine.tick()
        #expect(!owed(s))
        #expect(s.sessions.session(s.peer.id)?.isLaunching == true)
    }

    @Test("a rest flag not yet cleared on a workspace the host says is up: waited for, not relaunched")
    func staleRestWaits() async throws {
        let s = setup(rest: true, peerUp: true)
        _ = try await s.engine.request(from: s.asker.id, to: "@peer", text: "Can you check the build?")
        s.engine.tick()
        #expect(owed(s))
        #expect(s.sessions.session(s.peer.id)?.isLaunching == false)
    }

    @Test("a peer whose workspace is up, its agent not yet probed, is waited for -- not relaunched")
    func upPeerWaits() async throws {
        let s = setup(rest: false, peerUp: true)
        _ = try await s.engine.request(from: s.asker.id, to: "@peer", text: "Can you check the build?")
        s.engine.tick()
        #expect(owed(s))
        #expect(s.sessions.session(s.peer.id)?.isLaunching == false)
    }

    // Memory saver shut a workspace woken for a request down before its
    // agent took it (Ark, codereview, 2026-12-18: three wakes cut short),
    // and the request then waited `renoticeAfter` -- or for some other boot
    // -- before the next wake. A VM boots in well under a second.

    private func noticeCount(_ s: Setup, _ d: Delegation) -> Int {
        s.store.delegation(d.id)?.messages.first?.noticeCount ?? 0
    }

    /// What Memory saver's shutdown leaves: the workspace off, the session
    /// resting, its launch over.
    private func shutDownByMemorySaver(_ s: Setup) {
        s.host.up[s.peer.profileID] = false
        s.sessions.mutate(s.peer.id) { $0.launchingSince = nil; $0.restingIdle = true; $0.agentAlive = nil }
    }

    @Test("the finding: a wake cut short by a shutdown is woken again at once, not three minutes later")
    func shutDownWakeRetriesAtOnce() async throws {
        let s = setup(rest: true, peerUp: nil)
        s.engine.wakeGrace = 0
        let d = try await s.engine.request(from: s.asker.id, to: "@peer", text: "Can you check the build?")
        s.engine.tick()
        #expect(noticeCount(s, d) == 1)
        shutDownByMemorySaver(s)
        s.engine.tick()   // the wake reads as failed, and the request is woken for again
        #expect(s.sessions.session(s.peer.id)?.isLaunching == true)
        #expect(noticeCount(s, d) == 2)
        #expect(unread(s, d) == 1)
        // This one works: read.
        s.host.up[s.peer.profileID] = true
        s.sessions.mutate(s.peer.id) { $0.launchingSince = nil; $0.restingIdle = nil; $0.agentAlive = true }
        s.engine.tick()
        #expect(unread(s, d) == 0)
    }

    @Test("retried wakes stop at maxNotices; the request stays unread for the inbox")
    func wakeRetriesCapped() async throws {
        let s = setup(rest: true, peerUp: nil)
        s.engine.wakeGrace = 0
        let d = try await s.engine.request(from: s.asker.id, to: "@peer", text: "Can you check the build?")
        for _ in 0..<6 {
            s.engine.tick()
            shutDownByMemorySaver(s)
        }
        s.engine.tick()
        #expect(noticeCount(s, d) == DelegationStore.maxNotices)
        #expect(unread(s, d) == 1)
    }

    // Finding: "Temporary boot refusals exhaust delegation retries before a
    // model finishes downloading". Every failed wake was retried at once:
    // a boot refused while a required model downloads failed each try the
    // same way, all three spent in about a minute, and once the download
    // finished nothing woke the session for the message again.

    /// What a refused boot leaves: its launch over, an error, the workspace off.
    private func bootRefused(_ s: Setup) {
        s.host.up[s.peer.profileID] = false
        s.sessions.mutate(s.peer.id) {
            $0.launchingSince = nil; $0.restingIdle = true; $0.agentAlive = nil
            $0.lastError = "The workspace did not start in time"
        }
    }

    @Test("the finding: a refused boot is retried after renoticeAfter, not at once; the retry then works")
    func refusedBootKeepsBackoff() async throws {
        let s = setup(rest: true, peerUp: nil)
        s.engine.wakeGrace = 0
        let d = try await s.engine.request(from: s.asker.id, to: "@peer", text: "Can you check the build?")
        s.engine.tick()
        #expect(noticeCount(s, d) == 1)
        // The model is still downloading: the boot is refused.
        bootRefused(s)
        for _ in 0..<5 { s.engine.tick() }
        #expect(noticeCount(s, d) == 1, "no try spent while the boot can't work")
        #expect(s.sessions.session(s.peer.id)?.isLaunching == false)
        #expect(unread(s, d) == 1)
        // The download finishes before the normal first retry comes due;
        // at renoticeAfter the message wakes the session, and this works.
        s.store.mutate(d.id) { dd in
            for i in dd.messages.indices { dd.messages[i].noticedAt = Date().addingTimeInterval(-DelegationStore.renoticeAfter - 1) }
        }
        s.engine.tick()
        #expect(noticeCount(s, d) == 2)
        #expect(s.sessions.session(s.peer.id)?.isLaunching == true)
        s.host.up[s.peer.profileID] = true
        s.sessions.mutate(s.peer.id) { $0.launchingSince = nil; $0.restingIdle = nil; $0.lastError = nil; $0.agentAlive = true }
        s.engine.tick()
        #expect(unread(s, d) == 0)
    }

    @Test("after a cut-short wake's retry is refused, the next waits renoticeAfter")
    func interruptedThenRefused() async throws {
        let s = setup(rest: true, peerUp: nil)
        s.engine.wakeGrace = 0
        let d = try await s.engine.request(from: s.asker.id, to: "@peer", text: "Can you check the build?")
        s.engine.tick()
        shutDownByMemorySaver(s)
        s.engine.tick()   // cut short: retried at once
        #expect(noticeCount(s, d) == 2)
        bootRefused(s)
        for _ in 0..<5 { s.engine.tick() }
        #expect(noticeCount(s, d) == 2)
    }

    @Test("a wake under way is not doubled while the workspace boots")
    func wakeNotDoubled() async throws {
        let s = setup(rest: true, peerUp: nil)
        s.engine.wakeGrace = 0
        let d = try await s.engine.request(from: s.asker.id, to: "@peer", text: "Can you check the build?")
        s.engine.tick()
        // Booting: the launch mark already gone (relaunched in its tab), the
        // host not yet saying it's up -- within the grace.
        s.engine.wakeGrace = 60
        s.sessions.mutate(s.peer.id) { $0.launchingSince = nil }
        s.engine.tick(); s.engine.tick()
        #expect(noticeCount(s, d) == 1)
    }

    @Test("a wake whose workspace's state is unknown (an attached machine) isn't failed by a rest flag while it boots")
    func unknownUpNotFailed() async throws {
        let s = setup(rest: true, peerUp: nil)
        s.engine.wakeGrace = 0
        let d = try await s.engine.request(from: s.asker.id, to: "@peer", text: "Can you check the build?")
        s.engine.tick()
        // Booting on the machine: the mirror's launch mark gone, its rest
        // flag still set, up unknown.
        s.sessions.mutate(s.peer.id) { $0.launchingSince = nil }
        s.engine.tick(); s.engine.tick()
        #expect(noticeCount(s, d) == 1)
    }

    @Test("a running agent that read past a notice still gets its repeat after renoticeAfter, not at once")
    func runningAgentWaitsForRepeat() async throws {
        let s = setup(rest: false, peerUp: true)
        s.sessions.mutate(s.peer.id) { $0.agentAlive = true }
        let d = try await s.engine.request(from: s.asker.id, to: "@peer", text: "Can you check the build?")
        // Typed (as if): noticed just now, unread.
        s.store.markNoticed(s.store.delegation(d.id)!.messages.map(\.id))
        #expect(s.store.unnoticed(for: s.peer.id, now: Date(), interrupts: DelegationNotice.interrupts).isEmpty)
        s.engine.tick()
        #expect(noticeCount(s, d) == 1)
    }

    @Test("Memory saver keeps a workspace up while a message is owed to a session there, or its wake is under way")
    func holdsWorkspaceAwake() async throws {
        let s = setup(rest: false, peerUp: true)
        #expect(!s.engine.holdsWorkspaceAwake(s.peer.profileID))
        let d = try await s.engine.request(from: s.asker.id, to: "@peer", text: "Can you check the build?")
        // Owed, not typed yet (its agent not seen yet).
        #expect(s.engine.holdsWorkspaceAwake(s.peer.profileID))
        #expect(!s.engine.holdsWorkspaceAwake(s.asker.profileID))
        #expect(!s.engine.holdsWorkspaceAwake(s.peer.profileID, now: Date().addingTimeInterval(DelegationEngine.wakeGiveUp + 1)))
        // Read: nothing holds it.
        s.store.markRead(s.store.delegation(d.id)!.messages.map(\.id))
        #expect(!s.engine.holdsWorkspaceAwake(s.peer.profileID))

        // A wake under way holds it until the agent is back.
        let r = setup(rest: true, peerUp: nil)
        let d2 = try await r.engine.request(from: r.asker.id, to: "@peer", text: "Can you check the build?")
        r.engine.tick()
        r.sessions.mutate(r.peer.id) { $0.launchingSince = nil }   // relaunched in its tab
        #expect(r.engine.holdsWorkspaceAwake(r.peer.profileID))
        r.host.up[r.peer.profileID] = true
        r.sessions.mutate(r.peer.id) { $0.restingIdle = nil; $0.agentAlive = true }
        r.engine.tick()
        #expect(unread(r, d2) == 0)
        #expect(!r.engine.holdsWorkspaceAwake(r.peer.profileID))
    }

    @Test("a message on its way keeps Memory saver from shutting the workspace down")
    func memorySaverBusyReason() {
        #expect(MemorySaver.busyReason(MemorySaver.Snapshot()) == nil)
        var snap = MemorySaver.Snapshot()
        snap.messageOwed = true
        #expect(MemorySaver.busyReason(snap) == "a message is on its way to a session here")
    }
}
