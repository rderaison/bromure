import Foundation

// The host side of a delegation (see AgentDelegation.swift for the words
// and the records). The engine starts the child session, moves each message
// between the two ends — scanned, audited, and only ever within the pair —
// and gets it heard: a blocked `wait` on the recipient's side is resumed at
// once; otherwise a one-line notice is typed at the recipient's prompt when
// it is idle, held until it is, or handed to a resume when the agent has
// ended. It also watches over the children: one that ends without
// delivering fails its delegation, and the parent hears about it.
//
// Sessions reach each other across workspaces on this host — every one by
// default; a workspace's settings can name the only ones its agents may
// reach. Machines share no filesystem, so files a message carries are
// copied by the host into the recipient's inbox.

struct DelegationRefusal: Error, CustomStringConvertible {
    let why: String
    init(_ why: String) { self.why = why }
    var description: String { why }
}

/// A connected Bromure Agent Host (agents in tmux on a plain Mac, mirrored
/// through a fat-client window): its sessions take part in delegation as
/// fully as this Mac's own — the records live here, and what the engine
/// would do in a guest (run a command, move a file, type a notice, resume,
/// archive, start a delegate) goes to that Mac over its link.
@MainActor
protocol AgentHostLink: AnyObject {
    /// The machine id its sessions carry as `profileID`.
    var agentHostID: UUID? { get }
    var hostName: String { get }
    var hostSessions: AgentSessionStore { get }
    /// Where the Linux guest's /home/ubuntu lives on this host (an attached
    /// Mac's own home); nil when paths are the guest's as is.
    var hostHome: String? { get }
    func hostExec(_ command: String, timeout: Int) async throws -> String
    func hostFileOp(_ op: [String: Any], timeout: Int) async throws -> [String: Any]
    func hostTabStatus(window: Int) -> AgentStatus?
    func hostSessionCommand(_ id: UUID, _ action: String, _ body: [String: Any])
    /// Any other call to the host's control API (branches: git-state,
    /// worktree, branch-*), with its reply.
    func hostControl(_ method: String, _ path: String, _ body: [String: Any]?) async -> (status: Int, json: [String: Any])?
    func hostStartSession(tool: Profile.Tool, cwd: String, message: String) async -> UUID?
}

struct HostRefusal: Error { let message: String }

extension AgentHostLink {
    /// A branch session off `parent` on the host (its Worktrees.make).
    func hostStartWorktree(from parent: UUID, name: String, tool: Profile.Tool, message: String?,
                           initGit: Bool = false, base: String? = nil) async -> Result<UUID, HostRefusal> {
        var body: [String: Any] = ["name": name, "tool": tool.rawValue, "initGit": initGit]
        if let message, !message.isEmpty { body["message"] = message }
        if let base, !base.isEmpty { body["base"] = base }
        guard let r = await hostControl("POST", "/agent-sessions/\(parent.uuidString)/worktree", body) else {
            return .failure(HostRefusal(message: "\(hostName) didn't answer"))
        }
        if let id = (r.json["id"] as? String).flatMap(UUID.init(uuidString:)) { return .success(id) }
        return .failure(HostRefusal(message: r.json["error"] as? String ?? "status \(r.status)"))
    }

    /// The host's GitFolderState for a session's folder.
    func hostGitState(_ session: UUID) async -> GitFolderState? {
        guard let r = await hostControl("POST", "/agent-sessions/git-state", ["id": session.uuidString]),
              r.status == 200 else { return nil }
        return GitFolderState(json: r.json)
    }
}

/// This Mac's sessions and the connected agent hosts', as one set — what
/// the engine (and the MCP server, through `engine.sessions`) looks up.
@MainActor
struct DelegationSessions {
    let local: AgentSessionStore
    let hosts: [AgentHostLink]

    var sessions: [AgentSession] { local.sessions + hosts.flatMap(\.hostSessions.sessions) }

    func session(_ id: UUID) -> AgentSession? {
        local.session(id) ?? hosts.lazy.compactMap { $0.hostSessions.session(id) }.first
    }

    func session(profileID: UUID, windowIndex: Int) -> AgentSession? {
        if let h = host(for: profileID) { return h.hostSessions.session(profileID: profileID, windowIndex: windowIndex) }
        return local.session(profileID: profileID, windowIndex: windowIndex)
    }

    /// One of ours whose workspace was deleted: as good as archived — no
    /// peer reaches it, nothing an agent or the board sends wakes it.
    /// (A host's sessions are its host's to judge.)
    func isOrphan(_ s: AgentSession) -> Bool {
        local.session(s.id) != nil && local.workspaceGone(s.profileID)
    }

    func host(for profileID: UUID) -> AgentHostLink? {
        hosts.first { $0.agentHostID == profileID }
    }

    /// A host's session is its host's record: the delegation links it
    /// carries are sent there (the mirror catches up on the next poll).
    func mutate(_ id: UUID, _ change: (inout AgentSession) -> Void) {
        if local.session(id) != nil { local.mutate(id, change); return }
        guard let h = hosts.first(where: { $0.hostSessions.session(id) != nil }),
              var s = h.hostSessions.session(id) else { return }
        change(&s)
        var body: [String: Any] = [:]
        if let p = s.parentSessionID { body["parentSessionID"] = p.uuidString }
        if let d = s.delegationID { body["delegationID"] = d.uuidString }
        h.hostSessionCommand(id, "delegation-link", body)
    }

    /// Nicknames are unique across this host and its machines: `raw` for
    /// `id`, checked against every store.
    func checkNickname(_ id: UUID, _ raw: String) -> AgentSessionStore.NicknameVerdict {
        let here = local.checkNickname(id, raw)
        if here != .ok { return here }
        for h in hosts {
            let there = h.hostSessions.checkNickname(id, raw)
            if there != .ok { return there }
        }
        return .ok
    }

    /// Name a session wherever it lives (a machine's is named on the
    /// machine). The refusal, else nil.
    @discardableResult
    func setNickname(_ id: UUID, _ raw: String?, reclaim: Bool = false) -> String? {
        // Taken on a machine (a name there can't be reclaimed from here).
        if let raw {
            for h in hosts where h.hostSessions.session(id) == nil {
                switch h.hostSessions.checkNickname(id, raw) {
                case .ok: break
                case .refused(let why), .reclaim(let why): return why
                }
            }
        }
        if local.session(id) != nil { return local.setNickname(id, raw, reclaim: reclaim) }
        guard let h = hosts.first(where: { $0.hostSessions.session(id) != nil }) else {
            return NSLocalizedString("Unknown session.", comment: "nickname")
        }
        if let raw, case .refused(let why) = local.checkNickname(id, raw) { return why }
        h.hostSessionCommand(id, "nickname", ["nickname": raw ?? "", "reclaim": reclaim])
        h.hostSessions.mutate(id) { $0.nickname = raw.flatMap(DelegationNotice.normalizeNickname) }
        return nil
    }
}

@MainActor
final class DelegationEngine {
    let store: DelegationStore
    let localSessions: AgentSessionStore
    let sessionEngine: AgentSessionEngine
    /// The connected Bromure Agent Hosts (see AgentHostLink).
    var agentHostLinks: @MainActor () -> [AgentHostLink] = { [] }
    var sessions: DelegationSessions { DelegationSessions(local: localSessions, hosts: agentHostLinks()) }
    private weak var delegate: (any AgentSessionHost)?

    /// Scans a text crossing between agents; a non-nil return is the snippet
    /// that tripped the detector and the message is withheld. Injected so
    /// the tests run without the model.
    var scan: @MainActor (String) async -> String? = { text in await DelegationEngine.classifierScan(text) }

    /// The on-device prompt-injection classifier's verdict on `text`. Where
    /// the ONNX runtime isn't (the Linux server), nothing is withheld here:
    /// the host sets `scan` to its own screen.
    static func classifierScan(_ text: String) async -> String? {
#if canImport(OnnxRuntimeBindings)
        let t0 = Date()
        let hit = await PromptInjectionClassifier.shared.detect(spans: [(id: nil, content: text)])
        BACDebug.log("delegation", "scan \(text.count) chars took=\(BACDebug.ms(t0))")
        return hit
#else
        return nil
#endif
    }
    /// Every message, delivered or withheld, goes to the Security Timeline
    /// (and the cloud audit for enrolled installs).
    var audit: @MainActor (UUID, [String: AnyJSON]) -> Void = { pid, data in
        BACEventEmitter.shared.emitDetached(profileID: pid, eventType: "agent.delegation", eventData: data)
    }
    /// The workspaces: their names, and each one's reach policy.
    var profiles: @MainActor () -> [Profile] = { [] }
    /// The remote hosts a fat client here is connected to: their sessions
    /// are peers too, reached through the tunnel.
    var remoteLinks: @MainActor () -> [RemoteDelegationLink] = { [] }
    /// How this host is called on the far side ("@dev on Renaud's Mac").
    var hostLabel: @MainActor () -> String = { Host.current().localizedName ?? "a client" }

    /// Files a remote parent uploaded for a record here, waiting for the
    /// message they belong to (send / steer / answer).
    private var pendingRemoteFiles: [UUID: [String]] = [:]
    /// The folder a remote parent's batch of files lands in, one per message
    /// (`~/.bromure/inbox/<id>/<batch>/`): never an earlier message's file
    /// overwritten, nor removed with a message that isn't delivered.
    private var pendingRemoteDir: [UUID: String] = [:]

    /// The files a remote parent landed for the message it now sends; the
    /// next batch gets a folder of its own.
    private func takeRemoteBatch(_ delegationID: UUID) -> [String] {
        pendingRemoteDir[delegationID] = nil
        return pendingRemoteFiles.removeValue(forKey: delegationID) ?? []
    }

    /// A batch no message will carry (the request was cancelled, the answer
    /// refused before it was posted): its folder goes.
    private func dropRemoteBatch(_ delegationID: UUID) async {
        let dir = pendingRemoteDir[delegationID]
        _ = takeRemoteBatch(delegationID)
        guard let dir, let d = store.delegation(delegationID),
              let peer = sessions.session(d.childSessionID) else { return }
        await discardCopies([(peer.profileID, [dir])])
    }
    /// Files a remote peer attached, once copied onto the local parent's
    /// machine: message id → local paths (the record's paths are the far
    /// host's).
    private var remoteLanded: [UUID: [String]] = [:]
    /// Sessions a notice is being typed into right now.
    private var typingNotice: Set<UUID> = []
    private var landing: Set<UUID> = []

    /// The Coding Tasks board as a requester: it hands a task to a session
    /// that already exists (or to a room's Switchboard) as a request. It
    /// has no session; what comes back to it goes to `onBoardMessage`.
    static let boardSessionID = UUID(uuidString: "B0A2D000-0000-4000-8000-00000000B0A2")!
    static let boardLabel = "the Coding Tasks board"
    /// A message for the board (an ask, a report, a delivery, a host note).
    var onBoardMessage: (@MainActor (Delegation, DelegationMessage) -> Void)?
    /// Whether the board still wants this delegation of its own back when its
    /// session returns — not when the card was deleted or is done meanwhile
    /// (the board's sync then cancels or closes it).
    var boardWantsRevival: (@MainActor (Delegation) -> Bool)?

    /// A child may delegate in turn, this deep.
    static let maxDepth = 3
    /// Open delegations one session may have at once.
    static let maxOpenChildren = 64
    static let defaultWait: TimeInterval = 50
    /// A blocking call (wait, request, ask) returns by this, empty-handed
    /// if nothing came, for the agent to call again: MCP clients give up
    /// on a call at 60 s (Kimi, Codex) — a message a given-up call took
    /// was marked read and never seen.
    static let waitCap: TimeInterval = 50
    /// Files a message may carry between machines: this many, this big
    /// all together. They stream through the host a chunk at a time, so the
    /// cap is about disk and patience, not memory: a 2 GB video travels.
    static let transferMaxFiles = 20
    static let transferCap: Int64 = 4 * 1024 * 1024 * 1024
    /// Copying, tarring or unpacking that much on a guest disk.
    static let bulkTimeout = 1800
    static let transferChunk = 6 * 1024 * 1024
    /// Where the host lands files on the recipient's machine.
    static let inboxBase = "/home/ubuntu/.bromure/inbox"

    private var waiters: [UUID: [Waiter]] = [:]
    /// For the debug hooks: what the host still owes each session, and why
    /// its prompt read busy.
    var debugState: [String: Any] {
        var held: [String: Any] = [:]
        for sid in recipientsOwed() {
            let s = sessions.session(sid)
            held[sid.uuidString] = ["count": store.unnoticed(for: sid).count,
                                    "idle": s.map(isIdle) ?? false,
                                    "status": s.flatMap(tabStatus)?.rawValue ?? "none"]
        }
        return ["unnoticed": held, "waiting": waiters.filter { !$0.value.isEmpty }.keys.map(\.uuidString)]
    }
    private var ticker: Task<Void, Never>?

    init(store: DelegationStore, sessions: AgentSessionStore,
         sessionEngine: AgentSessionEngine, delegate: (any AgentSessionHost)?) {
        self.store = store
        self.localSessions = sessions
        self.sessionEngine = sessionEngine
        self.delegate = delegate
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                self?.tick()
            }
        }
    }

    deinit { ticker?.cancel() }

    /// For a test driving `tick()` itself: the 4 s ticker, firing between two of
    /// its steps on a loaded machine, is a tick the test didn't ask for.
    func stopTicking() {
        ticker?.cancel()
        ticker = nil
    }

    // MARK: Reach

    /// May agents in workspace `from` reach sessions in workspace `to`?
    /// Open by default; a workspace's `agentReach` names the only ones.
    func canReach(from: UUID, to: UUID) -> Bool {
        if from == to { return true }
        guard let p = profiles().first(where: { $0.id == from }), let only = p.agentReach else { return true }
        return only.contains(to)
    }

    /// What a reach refusal tells the agent to pass on: where the user
    /// opens it. A workspace whose reach the user narrowed reaches only the
    /// ones ticked.
    nonisolated static func howToReach(_ target: String, from mine: String) -> String {
        "Ask the user to open “\(mine)” settings › General › Reach and tick “\(target)” "
            + "(or turn on “Every workspace”), then try again."
    }

    func workspaceName(_ id: UUID) -> String {
        if let h = sessions.host(for: id) { return h.hostName }
        return profiles().first { $0.id == id }?.name ?? ""
    }

    // MARK: Machines (a workspace's VM, or an agent host)

    func guestExec(profileID: UUID, command: String, timeout: Int = 30) async throws -> String {
        if let h = sessions.host(for: profileID) { return try await h.hostExec(command, timeout: timeout) }
        guard let delegate else { throw GuestExecError.connectionFailed }
        return try await delegate.guestExec(profileID: profileID, command: command, timeout: timeout)
    }

    func guestFileOp(profileID: UUID, op: [String: Any], timeout: Int = 30) async throws -> [String: Any] {
        if let h = sessions.host(for: profileID) { return try await h.hostFileOp(op, timeout: timeout) }
        guard let delegate else { throw GuestExecError.connectionFailed }
        return try await delegate.guestFileOp(profileID: profileID, op: op, timeout: timeout)
    }

    /// An agent host is up while its link is (it has no VM to boot).
    func ensureUp(_ profileID: UUID, quietly: Bool) async -> Bool {
        if sessions.host(for: profileID) != nil { return true }
        return await sessionEngine.ensureUp(profileID, quietly: quietly)
    }

    /// Resume session `id`; why it was refused at once (nil: under way, or
    /// asked of the machine that holds it, which answers later).
    @discardableResult
    func resume(_ id: UUID, message: String?, quietly: Bool) -> String? {
        let all = sessions
        if let s = all.session(id), let h = all.host(for: s.profileID) {
            var body: [String: Any] = [:]
            if let message { body["message"] = message }
            h.hostSessionCommand(id, "resume", body)
            return nil
        }
        return sessionEngine.resume(id, message: message, quietly: quietly)
    }

    /// Messages a wake carried whole, per session, and when it was asked,
    /// until the wake is known to have worked -- read then -- or failed --
    /// left unread, owed again.
    private var wakesInFlight: [UUID: (ids: Set<UUID>, at: Date)] = [:]
    /// Sessions whose last wake was cut short -- the workspace came down
    /// again with no error (Memory saver's shutdown, a stop) -- owed the
    /// next one at once (`wakeRetryDue`). A refused or failed boot (a model
    /// still downloading, a start that timed out: `lastError`) isn't: its
    /// retry waits `renoticeAfter`, or the three tries went in a minute and
    /// the message was never noticed again once the boot could work.
    private var interruptedWakes: Set<UUID> = []
    /// Before this, a session not launching yet reads as the wake not having
    /// begun (an attached machine's mirror lags the resume), not as failed.
    var wakeGrace: TimeInterval = 30
    /// Past this, a wake never seen to work or fail is let go (unread).
    static let wakeGiveUp: TimeInterval = 15 * 60

    /// Back with its agent (alive in its tab, no longer launching): the
    /// resume's opening message carried the line, its messages are read.
    /// Failed (not launching, an error, no agent) or gone: they stay unread.
    private func settleWakes(now: Date = Date()) {
        for (sid, wake) in wakesInFlight {
            guard let s = sessions.session(sid), !s.isDeleted, !s.isArchived,
                  now.timeIntervalSince(wake.at) < Self.wakeGiveUp else {
                wakesInFlight[sid] = nil; continue
            }
            if s.isLaunching { continue }
            if s.agentAlive == true, s.windowIndex != nil, !s.hasEnded {
                store.markRead(Array(wake.ids))
                wakesInFlight[sid] = nil
                interruptedWakes.remove(sid)
            } else if now.timeIntervalSince(wake.at) >= wakeGrace,
                      s.lastError != nil || s.hasEnded || s.agentAlive == false
                        || delegate?.workspaceUp(s.profileID) == false {
                // Off again, by the host's own word (Memory saver shut it
                // down before the agent took the message, a stop): failed
                // now, not at `wakeGiveUp` -- the message is woken for again
                // at once. Not a rest flag alone: an attached machine's
                // workspace (up unknown) still booting would read as failed
                // and be woken again, its tries spent on a slow boot.
                BACDebug.log("delegation", "wake of “\(s.title)” failed: \(s.lastError ?? "no agent") — its message stays unread")
                wakesInFlight[sid] = nil
                if s.lastError == nil { interruptedWakes.insert(sid) } else { interruptedWakes.remove(sid) }
            }
        }
    }

    func archive(_ id: UUID) {
        let all = sessions
        if let s = all.session(id), let h = all.host(for: s.profileID) {
            h.hostSessionCommand(id, "archive", [:])
            return
        }
        sessionEngine.archive(id)
    }

    func keepBranchQuietly(_ id: UUID) {
        let all = sessions
        if let s = all.session(id), let h = all.host(for: s.profileID) {
            h.hostSessionCommand(id, "branch-keep", [:])
            return
        }
        sessionEngine.keepBranchQuietly(id)
    }

    /// The sessions `me` may talk to: not put away, in a workspace the
    /// policy allows — asleep or ended ones included (a message wakes them).
    func reachableSessions(from me: AgentSession) -> [AgentSession] {
        sessions.sessions.filter { s in
            s.id != me.id && !s.isArchived && !s.isDeleted && s.folderMissing != true
                && !sessions.isOrphan(s) && canReach(from: me.profileID, to: s.profileID)
        }
    }

    /// "@nick", "nick", or an id prefix → the peer, among the reachable.
    func resolvePeer(_ key: String, from me: AgentSession) throws -> AgentSession {
        let raw = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let nick = DelegationNotice.normalizeNickname(raw)?.lowercased()
        let candidates = reachableSessions(from: me)
        if let nick, let s = candidates.first(where: { $0.nickname?.lowercased() == nick }) { return s }
        if raw.count >= 6 {
            let k = raw.lowercased()
            let hits = candidates.filter { $0.id.uuidString.lowercased().hasPrefix(k) }
            if hits.count == 1 { return hits[0] }
        }
        if let nick, let other = sessions.sessions.first(where: { $0.nickname?.lowercased() == nick && !$0.isDeleted }) {
            if other.id == me.id { throw DelegationRefusal("@\(other.nickname ?? nick) is you.") }
            if other.isArchived || sessions.isOrphan(other) {
                throw DelegationRefusal("@\(other.nickname ?? nick) is archived — the user has to bring it back first.")
            }
            throw DelegationRefusal("@\(other.nickname ?? nick) is in workspace “\(workspaceName(other.profileID))”, which isn't reachable from this workspace. "
                + Self.howToReach(workspaceName(other.profileID), from: workspaceName(me.profileID)))
        }
        throw DelegationRefusal("No session named “\(raw)” — list_peers shows who you can reach.")
    }

    /// The workspace `key` names (name or id), reachable from `me`.
    func resolveWorkspace(_ key: String, from me: AgentSession) throws -> Profile {
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let all = profiles()
        let hit = all.first { $0.id.uuidString.lowercased() == k }
            ?? all.first { $0.name.lowercased() == k }
            ?? { () -> Profile? in
                let c = all.filter { $0.name.lowercased().hasPrefix(k) }
                return c.count == 1 ? c[0] : nil
            }()
        guard let hit else { throw DelegationRefusal("No workspace named “\(key)” — list_peers names the ones you can reach.") }
        guard canReach(from: me.profileID, to: hit.id) else {
            throw DelegationRefusal("Workspace “\(hit.name)” isn't reachable from this workspace. "
                + Self.howToReach(hit.name, from: workspaceName(me.profileID)))
        }
        return hit
    }

    /// How a session is named in the other end's notices.
    func label(_ s: AgentSession) -> String {
        if let n = s.nickname, !n.isEmpty { return "@" + n }
        return "“" + DelegationNotice.oneLine(s.title, max: 60) + "”"
    }

    // MARK: Peers on other hosts

    /// A peer, here or on a remote host reached through a fat client.
    enum ResolvedPeer {
        case local(AgentSession)
        case remote(RemoteDelegationLink, AgentSession)
    }

    /// Remote hosts are reachable while the workspace's policy is "every
    /// workspace"; a workspace that names the only ones stays on this host.
    func remotePeersAllowed(from me: AgentSession) -> Bool {
        profiles().first(where: { $0.id == me.profileID })?.agentReach == nil
    }

    /// The remote sessions `me` may talk to, per host.
    func remotePeers(from me: AgentSession) -> [(RemoteDelegationLink, AgentSession)] {
        guard remotePeersAllowed(from: me) else { return [] }
        var out: [(RemoteDelegationLink, AgentSession)] = []
        // A session this host already has (its own, an attached machine's —
        // a host mirroring itself, or a remote that mirrors this one) is
        // reached here, not twice through a tunnel; nor listed twice.
        var seen = Set(sessions.sessions.map(\.id))
        seen.insert(me.id)
        for link in remoteLinks() {
            for s in link.remoteSessions.sessions where !s.isArchived && !s.isDeleted && s.folderMissing != true {
                guard seen.insert(s.id).inserted else { continue }
                out.append((link, s))
            }
        }
        return out
    }

    /// "@nick" or an id prefix → the peer, here first, then on the remote
    /// hosts. The refusals say why when the name exists but is out of reach.
    func resolveAnyPeer(_ key: String, from me: AgentSession) throws -> ResolvedPeer {
        do { return .local(try resolvePeer(key, from: me)) } catch let local {
            let raw = key.trimmingCharacters(in: .whitespacesAndNewlines)
            let nick = DelegationNotice.normalizeNickname(raw)?.lowercased()
            let candidates = remotePeers(from: me)
            if let nick, let hit = candidates.first(where: { $0.1.nickname?.lowercased() == nick }) {
                return .remote(hit.0, hit.1)
            }
            if raw.count >= 6 {
                let hits = candidates.filter { $0.1.id.uuidString.lowercased().hasPrefix(raw.lowercased()) }
                if hits.count == 1 { return .remote(hits[0].0, hits[0].1) }
            }
            if let nick, !remotePeersAllowed(from: me),
               let far = remoteLinks().first(where: { l in l.remoteSessions.sessions.contains { $0.nickname?.lowercased() == nick && !$0.isDeleted } }) {
                throw DelegationRefusal("@\(nick) is on “\(far.hostName)” — this workspace's settings keep its agents to the workspaces they name, so other hosts are out of reach. Tell the user: in the settings of workspace “\(workspaceName(me.profileID))”, General › Reach, turning on “Every workspace” lets its agents reach other hosts too.")
            }
            throw local
        }
    }

    // MARK: Delegating

    /// Start a child session for `parentID` with the brief as its opening
    /// message — a worktree off the parent's folder unless told otherwise,
    /// or a fresh folder in another workspace — and record the delegation.
    /// Files come along into the child's inbox. Refuses past the depth and
    /// fan-out limits, and a brief the scan flags.
    @discardableResult
    func delegate(from parentID: UUID, title: String, brief: String, contract: String?,
                  scope: [String], tool: Profile.Tool?, worktree: Bool?,
                  workspace: String? = nil, files: [String] = []) async throws -> Delegation {
        guard let parent = sessions.session(parentID) else {
            throw DelegationRefusal("Your session isn't known to Bromure.")
        }
        let title = DelegationNotice.oneLine(title, max: 80)
        let brief = brief.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, !brief.isEmpty else {
            throw DelegationRefusal("A delegation needs a title and a brief.")
        }
        guard depth(of: parentID) < Self.maxDepth else {
            throw DelegationRefusal("Delegations can't nest deeper than \(Self.maxDepth) levels — do this part yourself.")
        }
        let open = store.delegations(parent: parentID).filter { $0.status.isOpen }.count
        guard open < Self.maxOpenChildren else {
            throw DelegationRefusal("You already have \(open) open delegations — close or cancel some first.")
        }
        let scope = scope.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let scanned = [brief, contract ?? ""].joined(separator: "\n")
        if let snippet = await scan(scanned) {
            audit(parent.profileID, auditData(title: title, kind: .brief, from: .parent, to: .child,
                                              text: brief, blocked: snippet))
            throw DelegationRefusal("The brief was withheld: it reads like a prompt injection (“\(DelegationNotice.oneLine(snippet, max: 120))”). Say what to do in plain terms.")
        }
        let target = try workspace.map { try resolveWorkspace($0, from: parent) }
        let targetProfileID = target?.id ?? parent.profileID
        let elsewhere = targetProfileID != parent.profileID
        let tool = tool ?? parent.tool

        var d = Delegation(profileID: parent.profileID, parentSessionID: parentID, childSessionID: parentID,
                           title: title, brief: brief, contract: contract, scope: scope)
        // Files first: they must be on the child's machine before it reads
        // its brief.
        var landed: [String] = []
        if !files.isEmpty {
            landed = try await transfer(files, from: parent, toProfile: targetProfileID,
                                        inbox: DelegationNotice.shortID(d.id))
        }
        let opening = DelegationNotice.opening(title: title, brief: brief, contract: contract,
                                               scope: scope, parentTitle: label(parent), files: landed)
        // A worktree by default — when there is a repository to branch. A
        // plain folder runs the delegate in place rather than failing the
        // delegation on a technicality; an explicit worktree: true still
        // insists (and fails with the reason). Another workspace has no
        // folder of the parent's to branch: the child gets one of its own.
        // A native machine makes its worktrees itself (Worktrees.swift).
        let targetHost = sessions.host(for: targetProfileID)
        let useWorktree: Bool
        if elsewhere {
            useWorktree = false
        } else if let worktree {
            useWorktree = worktree
        } else if SessionHome.hasFolder(parent) {
            useWorktree = await isGitRepository(parent)
        } else {
            useWorktree = false
        }
        let childID: UUID?
        if let targetHost, useWorktree {
            switch await targetHost.hostStartWorktree(from: parentID, name: title, tool: tool, message: opening) {
            case .success(let id): childID = id
            case .failure(let why): throw DelegationRefusal("“\(targetHost.hostName)” couldn't branch your folder: \(why.message)")
            }
        } else if let targetHost {
            childID = await targetHost.hostStartSession(tool: tool, cwd: elsewhere ? "~" : parent.cwd, message: opening)
            guard childID != nil else {
                throw DelegationRefusal("“\(targetHost.hostName)” couldn't start the delegate.")
            }
        } else if useWorktree {
            childID = sessionEngine.startWorktree(from: parentID, name: title, tool: tool, message: opening)
        } else {
            childID = sessionEngine.start(.init(profileID: targetProfileID, tool: tool,
                                                cwd: elsewhere ? "~" : parent.cwd,
                                                openingMessage: opening, title: title))
        }
        guard let childID else {
            throw DelegationRefusal("Your session has no folder to branch a worktree from — pass worktree: false to run the delegate in the same folder.")
        }
        d.childSessionID = childID
        d.parentLabel = label(parent)
        d.childLabel = "“\(title)”"
        var briefMessage = DelegationMessage(kind: .brief, from: .parent, to: .child, text: brief,
                                             files: landed.isEmpty ? nil : landed)
        briefMessage.readAt = briefMessage.at      // the child opens with it
        d.messages = [briefMessage]
        store.upsert(d)
        if let targetHost {
            // Not in the mirror yet: tell the host directly.
            targetHost.hostSessionCommand(childID, "delegation-link", [
                "parentSessionID": parentID.uuidString, "delegationID": d.id.uuidString])
        } else {
            sessions.mutate(childID) { $0.parentSessionID = parentID; $0.delegationID = d.id }
        }
        audit(parent.profileID, auditData(title: title, kind: .brief, from: .parent, to: .child, text: brief))
        BACDebug.log("delegation", "“\(parent.title)” delegated “\(title)” (\(tool.rawValue)\(useWorktree ? ", worktree" : "")\(elsewhere ? ", in \(target?.name ?? "")" : ""))")
        return d
    }

    /// Ask a session that already exists — a peer by nickname, here or in
    /// a reachable workspace — for something. The text reaches it as a
    /// notice (files in its inbox); its `deliver` is the reply.
    @discardableResult
    func request(from parentID: UUID, to key: String, text: String, files: [String] = []) async throws -> Delegation {
        guard let me = sessions.session(parentID) else {
            throw DelegationRefusal("Your session isn't known to Bromure.")
        }
        let resolved = try resolveAnyPeer(key, from: me)
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw DelegationRefusal("Nothing to ask.") }
        let open = delegationsAsParent(parentID).filter { $0.0.status.isOpen }.count
        guard open < Self.maxOpenChildren else {
            throw DelegationRefusal("You already have \(open) open delegations and requests — close some first.")
        }
        if let snippet = await scan(text) {
            audit(me.profileID, auditData(title: DelegationNotice.oneLine(text, max: 60), kind: .brief,
                                          from: .parent, to: .child, text: text, blocked: snippet))
            throw DelegationRefusal("Your request was withheld: it reads like a prompt injection (“\(DelegationNotice.oneLine(snippet, max: 120))”). Say what you need in plain terms.")
        }
        guard case .local(let peer) = resolved else {
            if case .remote(let link, let peer) = resolved {
                return try await requestRemote(from: me, link: link, peer: peer, text: text, files: files)
            }
            throw DelegationRefusal("No such peer.")
        }
        var d = Delegation(profileID: me.profileID, parentSessionID: me.id, childSessionID: peer.id,
                           title: DelegationNotice.oneLine(text, max: 60), brief: text, kind: .request)
        d.parentLabel = label(me)
        d.childLabel = label(peer)
        d.status = .working
        var landed: [String] = []
        if !files.isEmpty {
            landed = try await transfer(files, from: me, toProfile: peer.profileID,
                                        inbox: DelegationNotice.shortID(d.id))
        }
        let m = DelegationMessage(kind: .brief, from: .parent, to: .child, text: text,
                                  files: landed.isEmpty ? nil : landed)
        d.messages = [m]
        store.upsert(d)
        audit(me.profileID, auditData(title: d.title, kind: .brief, from: .parent, to: .child, text: text))
        BACDebug.log("delegation", "\(label(me)) asked \(label(peer)): \(DelegationNotice.oneLine(text, max: 80))")
        notify(peer.id, d, m)
        return d
    }

    /// The board hands a coding task to `peerID` — an existing session or a
    /// room's Switchboard. Same record and notice as an agent's request; the
    /// replies come back through `onBoardMessage`. Scanned like any text
    /// crossing to an agent.
    ///
    /// `attachments`: the task's attached files, copied into the peer's
    /// inbox for this request (~/.bromure/inbox/<id>/<name>) before it hears
    /// of it; `withFiles` writes the brief knowing their paths there (nil:
    /// `text`, with the list appended).
    func requestFromBoard(to peerID: UUID, title: String, text: String,
                          attachments: [DroppedFile] = [],
                          withFiles: (([String]) -> String)? = nil,
                          stillWanted: (() -> Bool)? = nil) async throws -> Delegation {
        guard let peer = sessions.session(peerID), !peer.isDeleted else {
            throw DelegationRefusal("That session no longer exists.")
        }
        guard !sessions.isOrphan(peer) else {
            throw DelegationRefusal("That session's workspace was deleted.")
        }
        guard attachments.count <= Self.transferMaxFiles else {
            throw DelegationRefusal("At most \(Self.transferMaxFiles) files per message — send a folder, or an archive.")
        }
        let id = UUID()
        // Where the files will be: known before they're copied, so the brief
        // that names them is scanned before anything lands.
        let inbox = "\(Self.inboxBase)/\(DelegationNotice.shortID(id))"
        let paths = Self.attachmentNames(attachments.map(\.name)).map { inbox + "/" + $0 }
        var text = text
        if !attachments.isEmpty {
            text = withFiles?(paths)
                ?? text + "\n\n" + (CodingTask.attachedFilesSection(paths) ?? "")
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw DelegationRefusal("Nothing to ask.") }
        if let snippet = await scan(text) {
            audit(peer.profileID, auditData(title: title, kind: .brief, from: .user, to: .child,
                                            text: text, blocked: snippet))
            throw DelegationRefusal("The task was withheld: it reads like a prompt injection (“\(DelegationNotice.oneLine(snippet, max: 120))”). Reword the brief.")
        }
        var landed: [String] = []
        if !attachments.isEmpty {
            landed = try await landBoardAttachments(attachments, in: inbox, profileID: peer.profileID)
        }
        // The board took the task back while the scan and the copy ran (a
        // stop): nothing is opened or sent for it.
        if let stillWanted, !stillWanted() {
            // Its files don't stay in the assignee's inbox either.
            if !landed.isEmpty { await discardCopies([(peer.profileID, [inbox])]) }
            throw DelegationRefusal("The task was taken back before it was handed over.")
        }
        var d = Delegation(profileID: peer.profileID, parentSessionID: Self.boardSessionID,
                           childSessionID: peer.id,
                           title: DelegationNotice.oneLine(title, max: 60), brief: text, kind: .request)
        d.id = id
        d.parentLabel = Self.boardLabel
        d.childLabel = label(peer)
        d.status = .working
        let m = DelegationMessage(kind: .brief, from: .user, to: .child, text: text,
                                  files: landed.isEmpty ? nil : landed)
        d.messages = [m]
        store.upsert(d)
        audit(peer.profileID, auditData(title: d.title, kind: .brief, from: .user, to: .child, text: text))
        BACDebug.log("delegation", "the board asked \(label(peer)): \(d.title)")
        notify(peer.id, d, m)
        return d
    }

    /// A request to a session on another host: the record is opened THERE
    /// (where the peer's tools run), files go up through the tunnel into
    /// the peer's inbox, then the host hands the brief to the peer. What
    /// comes back arrives in that host's mirror; `remoteMirrorChanged`
    /// picks it up.
    private func requestRemote(from me: AgentSession, link: RemoteDelegationLink, peer: AgentSession,
                               text: String, files: [String]) async throws -> Delegation {
        let to = peer.nickname.map { "@" + $0 } ?? peer.id.uuidString
        let id: UUID
        do {
            id = try await link.remoteRequest(parentSessionID: me.id, parentLabel: label(me),
                                              parentHost: hostLabel(), to: to, text: text)
        } catch {
            throw DelegationRefusal("“\(link.hostName)” didn't take the request: \(error.localizedDescription)")
        }
        do {
            for path in files { try await uploadToRemote(link, delegation: id, from: me, path: path) }
            try await link.remoteCommand(delegation: id, action: "send", body: [:])
        } catch let r as DelegationRefusal {
            _ = try? await link.remoteCommand(delegation: id, action: "cancel", body: ["reason": "the files couldn't be sent"])
            throw r
        } catch {
            _ = try? await link.remoteCommand(delegation: id, action: "cancel", body: ["reason": "the files couldn't be sent"])
            throw DelegationRefusal("“\(link.hostName)” didn't take the request: \(error.localizedDescription)")
        }
        audit(me.profileID, auditData(title: DelegationNotice.oneLine(text, max: 60), kind: .brief,
                                      from: .parent, to: .child, text: text))
        BACDebug.log("delegation", "\(label(me)) asked \(label(peer)) on “\(link.hostName)”: \(DelegationNotice.oneLine(text, max: 80))")
        // The record as the mirror will show it; until the next poll, a
        // stand-in with the same id so the caller can wait on it.
        if let d = link.remoteDelegations.delegation(id) { return d }
        var d = Delegation(profileID: me.profileID, parentSessionID: me.id, childSessionID: peer.id,
                           title: DelegationNotice.oneLine(text, max: 60), brief: text, kind: .request)
        d.id = id
        d.status = .working
        d.parentLabel = label(me)
        d.childLabel = label(peer)
        return d
    }

    /// A file (a folder as a tarball) from `from`'s machine into the peer's
    /// inbox on a remote host, chunk by chunk through the tunnel.
    private func uploadToRemote(_ link: RemoteDelegationLink, delegation id: UUID,
                                from: AgentSession, path raw: String) async throws {
        guard delegate != nil else { throw DelegationRefusal("Files can't travel without the machines.") }
        let src = Self.resolve(raw, cwd: from.cwd)
        let name = (src as NSString).lastPathComponent
        guard !name.isEmpty, name != ".", name != ".." else { throw DelegationRefusal("Can't send “\(raw)”.") }
        let probe = ((try? await self.guestExec(
            profileID: from.profileID,
            command: "if [ -d \(Self.q(src)) ]; then echo dir; elif [ -f \(Self.q(src)) ]; then stat -c %s \(Self.q(src)); else echo missing; fi",
            timeout: 15)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !probe.isEmpty, probe != "missing" else { throw DelegationRefusal("No such file on your machine: \(raw)") }
        var readPath = src
        var sendName = name
        var extract = false
        if probe == "dir" {
            if let size = await folderBytes(from.profileID, src), size > Self.transferCap {
                throw refuseFolder(raw, size)
            }
            readPath = "/tmp/bromure-xfer-\(DelegationNotice.shortID(UUID())).tgz"
            sendName = name + ".tgz"
            extract = true
            _ = try await self.guestExec(
                profileID: from.profileID,
                command: "tar -C \(Self.q((src as NSString).deletingLastPathComponent)) -czf \(Self.q(readPath)) \(Self.q(name))",
                timeout: Self.bulkTimeout)
        }
        defer {
            if extract {
                Task { _ = try? await self.guestExec(profileID: from.profileID, command: "rm -f \(Self.q(readPath))", timeout: 10) }
            }
        }
        var offset: Int64 = 0
        var first = true
        while true {
            let resp = try await self.guestFileOp(
                profileID: from.profileID,
                op: ["op": "read", "path": readPath, "offset": offset, "length": Self.remoteChunk], timeout: 60)
            guard let b64 = resp["data"] as? String, let data = Data(base64Encoded: b64) else {
                throw DelegationRefusal("Couldn't read \(raw) on your machine.")
            }
            let size = (resp["size"] as? Int64) ?? Int64((resp["size"] as? Int) ?? 0)
            guard size <= Self.transferCap else {
                throw DelegationRefusal("\(raw) is \(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) — up to \(ByteCountFormatter.string(fromByteCount: Self.transferCap, countStyle: .file)) travels per message.")
            }
            if first || !data.isEmpty {
                try await link.remoteUpload(delegation: id, name: sendName, data: data, append: !first, extract: extract)
            }
            offset += Int64(data.count)
            first = false
            if (resp["eof"] as? Bool) == true || data.isEmpty { break }
        }
    }

    /// Chunks through the tunnel: base64 on the wire, well under the API's
    /// body limit.
    static let remoteChunk = 4 * 1024 * 1024

    // MARK: Serving a remote parent (this host holds the record)

    /// A fat client's session asks one of ours: the record opens here with
    /// the parent marked remote, holding the brief until `sendRemote`.
    @discardableResult
    func requestFromRemote(parentSessionID: UUID, parent: RemoteParty, to key: String, text: String) async throws -> Delegation {
        let raw = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let nick = DelegationNotice.normalizeNickname(raw)?.lowercased()
        let candidates = sessions.sessions.filter {
            !$0.isArchived && !$0.isDeleted && $0.folderMissing != true && !sessions.isOrphan($0)
        }
        var peer = candidates.first { nick != nil && $0.nickname?.lowercased() == nick }
        if peer == nil, raw.count >= 6 {
            let hits = candidates.filter { $0.id.uuidString.lowercased().hasPrefix(raw.lowercased()) }
            if hits.count == 1 { peer = hits[0] }
        }
        guard let peer else { throw DelegationRefusal("No session named “\(raw)” here.") }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw DelegationRefusal("Nothing to ask.") }
        if let snippet = await scan(text) {
            audit(peer.profileID, auditData(title: DelegationNotice.oneLine(text, max: 60), kind: .brief,
                                            from: .parent, to: .child, text: text, blocked: snippet))
            throw DelegationRefusal("The request was withheld: it reads like a prompt injection (“\(DelegationNotice.oneLine(snippet, max: 120))”).")
        }
        var d = Delegation(profileID: peer.profileID, parentSessionID: parentSessionID, childSessionID: peer.id,
                           title: DelegationNotice.oneLine(text, max: 60), brief: text, kind: .request)
        d.parentRemote = parent
        d.parentLabel = "\(parent.label) on \(parent.host)"
        d.childLabel = label(peer)
        d.status = .starting
        store.upsert(d)
        BACDebug.log("delegation", "\(d.parentLabel ?? "?") is asking \(label(peer)) (request \(DelegationNotice.shortID(d.id)))")
        return d
    }

    /// A chunk of a file the remote parent sends for `delegationID`, into
    /// the peer's inbox; `extract` unpacks a tarball once complete.
    func receiveRemoteFile(delegationID: UUID, name: String, data: Data, append: Bool, extract: Bool) async throws {
        guard let d = store.delegation(delegationID), d.parentRemote != nil,
              let peer = sessions.session(d.childSessionID), delegate != nil else {
            throw DelegationRefusal("Unknown request.")
        }
        let safe = (name as NSString).lastPathComponent
        guard !safe.isEmpty, safe != ".", safe != "..", !name.contains("/") else { throw DelegationRefusal("Bad file name.") }
        guard await ensureUp(peer.profileID, quietly: true) else {
            throw DelegationRefusal("The peer's workspace didn't start in time.")
        }
        let dest: String
        if let dir = pendingRemoteDir[delegationID] {
            dest = dir
        } else {
            dest = "\(Self.inboxBase)/\(DelegationNotice.shortID(d.id))/\(DelegationNotice.shortID(UUID()))"
            pendingRemoteDir[delegationID] = dest
        }
        let target = dest + "/" + safe
        if !append {
            _ = try await self.guestExec(profileID: peer.profileID, command: "mkdir -p \(Self.q(dest))", timeout: 15)
        }
        let soFar = (pendingRemoteFiles[delegationID] ?? []).reduce(Int64(0)) { $0 + Int64($1.utf8.count) }
        _ = soFar
        _ = try await self.guestFileOp(
            profileID: peer.profileID,
            op: ["op": "write", "path": target, "data": data.base64EncodedString(), "append": append], timeout: 60)
        if extract, data.count < Self.remoteChunk {
            // The last chunk of a tarball: unpack it where it landed.
            _ = try await self.guestExec(
                profileID: peer.profileID,
                command: "tar -xzf \(Self.q(target)) -C \(Self.q(dest)) && rm -f \(Self.q(target))", timeout: Self.bulkTimeout)
            let unpacked = dest + "/" + String(safe.dropLast(4))
            if !(pendingRemoteFiles[delegationID] ?? []).contains(unpacked) {
                pendingRemoteFiles[delegationID, default: []].append(unpacked)
            }
        } else if !extract, !(pendingRemoteFiles[delegationID] ?? []).contains(target) {
            pendingRemoteFiles[delegationID, default: []].append(target)
        }
    }

    /// The remote parent's brief is complete (files and all): hand it to the peer.
    func sendRemote(delegationID: UUID) throws {
        guard let d = store.delegation(delegationID), d.parentRemote != nil, d.status == .starting else {
            throw DelegationRefusal("Unknown request, or already sent.")
        }
        let landed = takeRemoteBatch(delegationID)
        let m = DelegationMessage(kind: .brief, from: .parent, to: .child, text: d.brief,
                                  files: landed.isEmpty ? nil : landed)
        store.mutate(d.id) { $0.messages.append(m); $0.status = .working }
        audit(d.profileID, auditData(title: d.title, kind: .brief, from: .parent, to: .child, text: d.brief))
        if let fresh = store.delegation(d.id) { notify(d.childSessionID, fresh, m) }
    }

    /// What a remote parent may do to its record here, by verb.
    func remoteCommand(delegationID: UUID, action: String, body: [String: Any]) async throws -> [String: Any] {
        guard let d = store.delegation(delegationID), d.parentRemote != nil else {
            throw DelegationRefusal("Unknown request.")
        }
        let parentID = d.parentSessionID
        let key = d.id.uuidString
        switch action {
        case "send":
            try sendRemote(delegationID: d.id)
        case "answer":
            guard let ask = body["ask_id"] as? String, let text = body["text"] as? String else {
                throw DelegationRefusal("ask_id and text are required")
            }
            let mine = store.delegations(parent: parentID)
            guard let (dd, askMsg) = store.message(matching: ask, in: mine), askMsg.kind == .ask, dd.id == d.id else {
                await dropRemoteBatch(d.id)
                throw DelegationRefusal("No question “\(ask)” waiting for you.")
            }
            let landed = takeRemoteBatch(d.id)
            try await post(d.id, from: .parent, kind: .answer, text: text, answering: askMsg.id, landed: landed)
        case "steer":
            guard let text = body["text"] as? String else { throw DelegationRefusal("text is required") }
            let landed = takeRemoteBatch(d.id)
            try await post(d.id, from: .parent, kind: .steer, text: text, landed: landed)
        case "close":
            try await close(from: parentID, delegationKey: key,
                            verdict: body["verdict"] as? String ?? "accepted", note: body["note"] as? String)
        case "cancel":
            try await cancel(from: parentID, delegationKey: key, reason: body["reason"] as? String ?? "")
            await dropRemoteBatch(d.id)
        case "read":
            let ids = ((body["ids"] as? [String]) ?? []).compactMap(UUID.init(uuidString:))
                .filter { id in d.messages.contains { $0.id == id && $0.to == .parent } }
            store.markRead(ids)
        case "noticed":
            let ids = ((body["ids"] as? [String]) ?? []).compactMap(UUID.init(uuidString:))
                .filter { id in d.messages.contains { $0.id == id && $0.to == .parent } }
            store.markNoticed(ids)
        default:
            throw DelegationRefusal("Unknown action “\(action)”.")
        }
        return ["ok": true, "status": store.delegation(d.id)?.status.rawValue ?? ""]
    }

    /// A chunk of a file the peer attached to a message for its remote
    /// parent, read off the peer's machine — only paths a message names.
    func readRemoteFile(delegationID: UUID, path: String, offset: Int64, length: Int) async throws -> [String: Any] {
        guard let d = store.delegation(delegationID), d.parentRemote != nil,
              let peer = sessions.session(d.childSessionID), delegate != nil else {
            throw DelegationRefusal("Unknown request.")
        }
        guard d.messages.contains(where: { $0.to == .parent && ($0.files ?? []).contains(path) }) else {
            throw DelegationRefusal("Not a file of this request.")
        }
        return try await self.guestFileOp(
            profileID: peer.profileID,
            op: ["op": "read", "path": path, "offset": offset, "length": min(max(length, 1), Self.remoteChunk)],
            timeout: 60)
    }

    // MARK: What a remote peer sent, landing here

    /// The mirror of a remote host changed: anything addressed to a session
    /// of ours — a peer's reply, an ask — is taken from there. Files it
    /// names are copied onto the parent's machine first; then waiters wake
    /// and the notice is typed, exactly as for a local record.
    func remoteMirrorChanged(_ link: RemoteDelegationLink) {
        for d in link.remoteDelegations.delegations where sessions.session(d.parentSessionID) != nil {
            var owed = false
            for m in d.messages where m.to == .parent && m.readAt == nil && m.isDelivered {
                if let files = m.files, !files.isEmpty, remoteLanded[m.id] == nil {
                    guard !landing.contains(m.id) else { continue }
                    landing.insert(m.id)
                    Task { [weak self] in
                        guard let self else { return }
                        let local = await self.landRemoteFiles(link, d, m)
                        self.remoteLanded[m.id] = local
                        self.landing.remove(m.id)
                        self.remoteMirrorChanged(link)
                    }
                    continue
                }
                owed = true
            }
            if owed { wake(d.parentSessionID) }
        }
        for sid in Set(link.remoteDelegations.delegations.filter { sessions.session($0.parentSessionID) != nil }.map(\.parentSessionID)) {
            deliverNotices(to: sid)
        }
    }

    /// Copy the files a remote peer attached onto the parent's machine, into
    /// the parent's inbox for that request; the local paths (the far ones
    /// where a copy failed, so nothing is silently lost).
    private func landRemoteFiles(_ link: RemoteDelegationLink, _ d: Delegation, _ m: DelegationMessage) async -> [String] {
        guard delegate != nil, let parent = sessions.session(d.parentSessionID), let files = m.files else { return m.files ?? [] }
        let dest = "\(Self.inboxBase)/\(DelegationNotice.shortID(d.id))"
        guard await ensureUp(parent.profileID, quietly: true),
              (try? await self.guestExec(profileID: parent.profileID, command: "mkdir -p \(Self.q(dest))", timeout: 15)) != nil
        else { return files }
        var out: [String] = []
        for far in files {
            let name = (far as NSString).lastPathComponent
            let target = dest + "/" + name
            var offset: Int64 = 0
            var first = true
            var ok = true
            while true {
                guard let chunk = try? await link.remoteDownload(delegation: d.id, path: far, offset: offset, length: Self.remoteChunk) else { ok = false; break }
                if first || !chunk.data.isEmpty {
                    guard (try? await self.guestFileOp(
                        profileID: parent.profileID,
                        op: ["op": "write", "path": target, "data": chunk.data.base64EncodedString(), "append": !first],
                        timeout: 60)) != nil else { ok = false; break }
                }
                offset += Int64(chunk.data.count)
                first = false
                if chunk.eof || chunk.data.isEmpty { break }
            }
            out.append(ok ? target : far)
            BACDebug.log("delegation", ok ? "landed \(name) from “\(link.hostName)” (\(offset) bytes)" : "couldn't land \(name) from “\(link.hostName)”")
        }
        return out
    }

    /// A message with the files as this host sees them.
    private func localized(_ m: DelegationMessage) -> DelegationMessage {
        guard let local = remoteLanded[m.id] else { return m }
        var m = m
        m.files = local
        return m
    }

    /// Every delegation a session is the parent of — here, and on the
    /// remote hosts (with the host's name).
    func delegationsAsParent(_ sessionID: UUID) -> [(Delegation, String?)] {
        var out: [(Delegation, String?)] = store.delegations(parent: sessionID).map { ($0, nil) }
        for link in remoteLinks() {
            out += link.remoteDelegations.delegations(parent: sessionID).map { ($0, link.hostName) }
        }
        return out.sorted { $0.0.createdAt < $1.0.createdAt }
    }

    /// A delegation `key` names with `sessionID` as its parent: here, or on
    /// a remote host (which the link then acts on).
    func parentHandle(_ key: String, for sessionID: UUID) throws -> (Delegation, RemoteDelegationLink?) {
        if let d = store.delegation(matching: key), d.party(of: sessionID) == .parent { return (d, nil) }
        for link in remoteLinks() {
            if let d = link.remoteDelegations.delegation(matching: key), d.parentSessionID == sessionID {
                return (d, link)
            }
        }
        throw DelegationRefusal("No delegation “\(key)” of yours.")
    }

    /// Is the session's folder inside a git checkout? Unknowable without
    /// the machine (no delegate, in tests): then no.
    private func isGitRepository(_ s: AgentSession) async -> Bool {
        guard delegate != nil || sessions.host(for: s.profileID) != nil else { return false }
        let path = ScheduledAutomationEngine.guestPath(s.cwd)
        let out = (try? await self.guestExec(
            profileID: s.profileID,
            command: "git -C \(Self.q(path)) rev-parse --is-inside-work-tree 2>/dev/null", timeout: 15)) ?? ""
        return out.trimmingCharacters(in: .whitespacesAndNewlines) == "true"
    }

    /// How many delegators sit above a session.
    func depth(of sessionID: UUID) -> Int {
        var n = 0
        var cursor = sessions.session(sessionID)?.parentSessionID
        while let p = cursor, n < 16 {
            n += 1
            cursor = sessions.session(p)?.parentSessionID
        }
        return n
    }

    // MARK: Messages

    /// The delegation `key` names, as long as `sessionID` is the `party`
    /// asked for — anything else reads as not found.
    func delegation(_ key: String, as party: DelegationMessage.Party, for sessionID: UUID) throws -> Delegation {
        guard let d = store.delegation(matching: key), d.party(of: sessionID) == party else {
            throw DelegationRefusal("No delegation “\(key)” of yours.")
        }
        return d
    }

    /// The delegation a child-side tool means: the one named, or the only
    /// open one the session is the child of.
    func childDelegation(_ key: String?, for sessionID: UUID) throws -> Delegation {
        if let key, !key.isEmpty { return try delegation(key, as: .child, for: sessionID) }
        // A delegation failed only for this session's absence is still its
        // own: the session back and calling without an id (one delegation:
        // the id is optional) revives it in `post`, not "nobody to answer".
        let open = store.openAsChild(sessionID)
            + store.delegations(child: sessionID).filter { $0.goneFrom != nil }
        // One still waiting on a delivery is the one meant; a delivered
        // one only when it's the only one left (a follow-up after a steer).
        let undelivered = open.filter { $0.status != .delivered }
        if undelivered.count == 1 { return undelivered[0] }
        switch open.count {
        case 0: throw DelegationRefusal("You aren't anyone's delegate right now — nobody to answer.")
        case 1: return open[0]
        default:
            let list = open.map { "\(DelegationNotice.shortID($0.id)) (\($0.isRequest ? "request from " + ($0.parentLabel ?? "?") : "delegation “\($0.title)”"))" }
                .joined(separator: ", ")
            throw DelegationRefusal("Which one? Pass delegation_id: \(list).")
        }
    }

    /// Record a message and get it to the other end. Throws when the
    /// delegation is closed, the kind isn't the party's to send, or the scan
    /// withholds it (the message stays on the record, marked blocked).
    /// Files are copied into the recipient's inbox first.
    @discardableResult
    /// `attachments`: files the user dropped (an answer from the board),
    /// landed in the recipient's inbox once the text has passed the scan.
    func post(_ delegationID: UUID, from: DelegationMessage.Party, kind: DelegationMessage.Kind,
              text: String, answering: UUID? = nil, files: [String] = [],
              landed: [String] = [], attachments: [DroppedFile] = []) async throws -> DelegationMessage {
        guard var d = store.delegation(delegationID) else { throw DelegationRefusal("Unknown delegation.") }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw DelegationRefusal("Nothing to say.") }
        // Failed only for being out of view, and its session speaks: it's
        // back (a delivery after a Sidecar restart was refused as "failed").
        if from == .child, d.goneFrom != nil, sessions.session(d.childSessionID)?.isDeleted != true {
            revive(d)
            if let fresh = store.delegation(delegationID) { d = fresh }
        }
        // Still failed for its absence (its session put away as it came
        // back): its delivery lands all the same — delivered stays open on
        // an archived session, and the parent closes it.
        let deliversBack = from == .child && kind == .deliver && d.goneFrom != nil
            && sessions.session(d.childSessionID)?.isDeleted != true
        guard d.status.isOpen || kind == .note || deliversBack else {
            throw DelegationRefusal("Delegation “\(d.title)” is \(d.status.rawValue).")
        }
        let to: DelegationMessage.Party
        switch (from, kind) {
        case (.child, .ask), (.child, .report), (.child, .deliver): to = .parent
        case (.parent, .answer), (.parent, .steer), (.parent, .cancel),
             (.user, .answer), (.user, .steer), (.user, .cancel): to = .child
        case (.host, .note): to = .parent
        default: throw DelegationRefusal("A \(from.rawValue) can't send a \(kind.rawValue).")
        }
        // A session the user archived is done: nothing an agent sends may
        // bring it back (a follow-up on an old thread used to resume it).
        // A cancel is still recorded — it asks nothing of it.
        if kind != .cancel, kind != .note,
           let recipient = sessions.session(to == .parent ? d.parentSessionID : d.childSessionID),
           recipient.isArchived || recipient.isDeleted || sessions.isOrphan(recipient) {
            let name = recipient.nickname.map { "@" + $0 } ?? "“\(recipient.title)”"
            throw DelegationRefusal("\(name) is \(recipient.isDeleted ? "deleted" : "archived") — the user has to bring it back first.")
        }
        var m = DelegationMessage(kind: kind, from: from, to: to, text: text, answers: answering)
        if from != .host, let snippet = await scan(text) {
            m.blocked = snippet
            store.mutate(delegationID) { $0.messages.append(m) }
            audit(d.profileID, auditData(title: d.title, kind: kind, from: from, to: to, text: text, blocked: snippet))
            BACDebug.log("delegation", "withheld a \(kind.rawValue) from \(from.rawValue) on “\(d.title)”")
            throw DelegationRefusal("Your message was withheld: it reads like a prompt injection (“\(DelegationNotice.oneLine(snippet, max: 120))”). Rephrase it as plain facts about the work.")
        }
        // What this message put in an inbox, by machine: removed if it isn't
        // recorded after all (closed while the files were copied, the next
        // copy failed) -- nobody is told of them, and a retry copies again.
        var copied: [(profileID: UUID, paths: [String])] = []
        let recipientSession = sessions.session(to == .parent ? d.parentSessionID : d.childSessionID)
        // Each set is in a folder of its own (`transfer`, `receiveRemoteFile`):
        // the folder goes, and nothing another message put in the inbox.
        func folders(_ paths: [String]) -> [String] {
            Array(Set(paths.map { ($0 as NSString).deletingLastPathComponent })).sorted()
        }
        if !landed.isEmpty, let r = recipientSession { copied.append((r.profileID, folders(landed))) }
        do {
            if !files.isEmpty, let sender = sessions.session(to == .parent ? d.childSessionID : d.parentSessionID) {
                if let recipient = recipientSession {
                    let moved = try await transfer(files, from: sender, toProfile: recipient.profileID,
                                                   inbox: DelegationNotice.shortID(d.id))
                    copied.append((recipient.profileID, folders(moved)))
                    m.files = moved
                } else {
                    // The other end is on another host: it fetches the files off
                    // the sender's machine through its tunnel — the record names
                    // them as they are here.
                    m.files = files.map { Self.resolve($0, cwd: sender.cwd) }
                }
            }
            // Files a remote parent already landed here for this message.
            if !landed.isEmpty { m.files = (m.files ?? []) + landed }
            // The user's own files: after the scan, like a sender's files above --
            // a withheld message must not have left them in the inbox.
            if !attachments.isEmpty {
                let got = try await landAttachments(attachments, for: d)
                if let dir = got.dir { copied.append((got.profileID, [dir])) }
                m.files = (m.files ?? []) + got.paths
            }
            // Cancelled or closed while the scan or the copy ran: it stays so —
            // a deliver recorded now made it delivered again.
            if kind != .note, let now = store.delegation(delegationID),
               !(now.status.isOpen || (deliversBack && now.goneFrom != nil)) {
                throw DelegationRefusal("Delegation “\(d.title)” is \(now.status.rawValue).")
            }
        } catch {
            await discardCopies(copied)
            throw error
        }
        store.mutate(delegationID) { d in
            // A child that speaks has read its brief (a request's, typed as a
            // notice) — it mustn't come back out of its inbox as news.
            if from == .child {
                for i in d.messages.indices where d.messages[i].kind == .brief && d.messages[i].readAt == nil {
                    d.messages[i].readAt = Date()
                }
            }
            d.messages.append(m)
            switch kind {
            case .ask: d.status = .waitingForParent
            case .answer, .steer: if d.status == .waitingForParent || d.status == .starting { d.status = .working }
            case .deliver: d.status = .delivered; d.goneFrom = nil; d.failure = nil
            case .cancel: d.status = .cancelled
            case .report: if d.status == .starting { d.status = .working }
            case .brief, .note: break
            }
        }
        audit(d.profileID, auditData(title: d.title, kind: kind, from: from, to: to, text: text))
        let recipient = to == .parent ? d.parentSessionID : d.childSessionID
        if let fresh = store.delegation(delegationID) { notify(recipient, fresh, m) }
        return m
    }

    /// The parent (or the user, for it) answers a child's question.
    @discardableResult
    /// `attachments`: files the user dropped on the answer (the board's
    /// sheet), landed in the asker's inbox and named in the answer's notice.
    func answer(from parentID: UUID, askKey: String, text: String,
                by party: DelegationMessage.Party = .parent,
                attachments: [DroppedFile] = []) async throws -> DelegationMessage {
        let mine = store.delegations(parent: parentID)
        if let (d, ask) = store.message(matching: askKey, in: mine), ask.kind == .ask {
            return try await post(d.id, from: party, kind: .answer, text: text, answering: ask.id,
                                  attachments: attachments)
        }
        // A question from a peer on another host: answered there.
        for link in remoteLinks() {
            let theirs = link.remoteDelegations.delegations(parent: parentID)
            if let (d, ask) = link.remoteDelegations.message(matching: askKey, in: theirs), ask.kind == .ask {
                guard attachments.isEmpty else {
                    throw DelegationRefusal("Files can't go with an answer to an agent on another host yet — answer in words, or remove the attachments.")
                }
                try await remoteAct(link, d, action: "answer", body: ["ask_id": ask.id.uuidString, "text": text])
                var m = DelegationMessage(kind: .answer, from: party, to: .child, text: text, answers: ask.id)
                m.readAt = m.at
                return m
            }
        }
        throw DelegationRefusal("No question “\(askKey)” waiting for you.")
    }

    func steer(from parentID: UUID, delegationKey: String, text: String, files: [String] = [],
               by party: DelegationMessage.Party = .parent) async throws {
        let (d, link) = try parentHandle(delegationKey, for: parentID)
        if let link {
            guard let me = sessions.session(parentID) else { throw DelegationRefusal("Your session isn't known to Bromure.") }
            for path in files { try await uploadToRemote(link, delegation: d.id, from: me, path: path) }
            try await remoteAct(link, d, action: "steer", body: ["text": text])
            return
        }
        try await post(d.id, from: party, kind: .steer, text: text, files: files)
    }

    /// A parent-side verb on a record another host holds; the mirror is
    /// nudged so the panel doesn't lag a poll.
    private func remoteAct(_ link: RemoteDelegationLink, _ d: Delegation, action: String, body: [String: Any]) async throws {
        do {
            try await link.remoteCommand(delegation: d.id, action: action, body: body)
        } catch let r as DelegationRefusal {
            throw r
        } catch {
            throw DelegationRefusal("“\(link.hostName)” refused: \(error.localizedDescription)")
        }
        BACDebug.log("delegation", "\(action) on “\(d.title)” at “\(link.hostName)”")
    }

    /// The parent's own words riding on a cancel or a close — typed into a
    /// peer's prompt like any message: scanned as `post` scans one, and a
    /// hit withheld the same way (recorded blocked, audited, refused), before
    /// anything is stored or sent. A close's note skipped it, so text a
    /// steer would have withheld reached the peer as a host notice.
    private func screen(_ text: String, on d: Delegation, kind: DelegationMessage.Kind,
                        from party: DelegationMessage.Party) async throws {
        guard party != .host, !text.isEmpty, let snippet = await scan(text) else { return }
        var m = DelegationMessage(kind: kind, from: party, to: .child, text: text)
        m.blocked = snippet
        m.readAt = m.at
        store.mutate(d.id) { $0.messages.append(m) }
        audit(d.profileID, auditData(title: d.title, kind: kind, from: party, to: .child, text: text, blocked: snippet))
        BACDebug.log("delegation", "withheld a \(kind.rawValue) from \(party.rawValue) on “\(d.title)”")
        throw DelegationRefusal("Your message was withheld: it reads like a prompt injection (“\(DelegationNotice.oneLine(snippet, max: 120))”). Rephrase it as plain facts about the work.")
    }

    /// Still open (or failed only for its session's absence) after the scan
    /// — which leaves the main actor, so the ticker, a deliver or another
    /// cancel/close can end it meanwhile: then nothing is recorded or sent
    /// (the last one in overwrote the ending, and typed a close notice
    /// after a recall, or over a failure).
    private func stillEndable(_ d: Delegation) throws {
        guard let now = store.delegation(d.id) else { throw DelegationRefusal("Unknown delegation.") }
        guard now.status.isOpen || now.goneFrom != nil else {
            throw DelegationRefusal("Delegation “\(d.title)” is already \(now.status.rawValue).")
        }
    }

    /// Stop the child: the record says why; a delegate's session is put
    /// away (a peer's is its own business).
    func cancel(from parentID: UUID, delegationKey: String, reason: String,
                by party: DelegationMessage.Party = .parent) async throws {
        let (d, link) = try parentHandle(delegationKey, for: parentID)
        if let link {
            try await remoteAct(link, d, action: "cancel", body: ["reason": reason])
            link.remoteDelegations.mutate(d.id) { $0.status = .cancelled }
            return
        }
        // A delegation failed only for its session's absence can still be
        // cancelled — else its revival undid a cancel the parent was told of.
        guard d.status.isOpen || d.goneFrom != nil else { throw DelegationRefusal("Delegation “\(d.title)” is already \(d.status.rawValue).") }
        let trimmedReason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        try await screen(trimmedReason, on: d, kind: .cancel, from: party)
        try stillEndable(d)
        let why = trimmedReason.isEmpty ? "no longer needed" : trimmedReason
        var m = DelegationMessage(kind: .cancel, from: party, to: .child, text: why)
        m.readAt = m.at
        store.mutate(d.id) { $0.messages.append(m); $0.status = .cancelled; $0.goneFrom = nil; $0.failure = nil }
        audit(d.profileID, auditData(title: d.title, kind: .cancel, from: party, to: .child, text: why))
        wake(d.childSessionID)
        if d.isRequest {
            // The peer hears it stopped, and goes on with its own life.
            if let fresh = store.delegation(d.id) {
                store.mutate(d.id) { $0.messages[$0.messages.count - 1].readAt = nil }
                notify(d.childSessionID, fresh, m)
            }
        } else {
            retireChild(d)
        }
        BACDebug.log("delegation", "“\(d.title)” cancelled: \(why)")
    }

    /// The parent closes a delivered delegation with its verdict; the child
    /// hears it and, for a delegate, its session ends.
    func close(from parentID: UUID, delegationKey: String, verdict: String, note: String?,
               by party: DelegationMessage.Party = .parent) async throws {
        let (d, link) = try parentHandle(delegationKey, for: parentID)
        if let link {
            var body: [String: Any] = ["verdict": verdict]
            if let note { body["note"] = note }
            try await remoteAct(link, d, action: "close", body: body)
            link.remoteDelegations.mutate(d.id) { $0.status = .done; $0.verdict = verdict.lowercased() == "rejected" ? "rejected" : "accepted" }
            return
        }
        guard d.status.isOpen || d.goneFrom != nil else { throw DelegationRefusal("Delegation “\(d.title)” is already \(d.status.rawValue).") }
        let v = verdict.lowercased() == "rejected" ? "rejected" : "accepted"
        let trimmedNote = note?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        try await screen(trimmedNote, on: d, kind: .note, from: party)
        try stillEndable(d)
        let text = (d.isRequest ? "Request closed (\(v))." : "Delivery \(v).") + (trimmedNote.isEmpty ? "" : " " + trimmedNote)
        var m = DelegationMessage(kind: .note, from: party, to: .child, text: text)
        m.readAt = m.at
        store.mutate(d.id) { $0.messages.append(m); $0.status = .done; $0.verdict = v; $0.goneFrom = nil; $0.failure = nil }
        audit(d.profileID, auditData(title: d.title, kind: .note, from: party, to: .child, text: text))
        wake(d.childSessionID)
        if d.isRequest {
            // The peer hears it ended (now, or when its session is back),
            // as a cancelled request's does.
            if let fresh = store.delegation(d.id) {
                store.mutate(d.id) { $0.messages[$0.messages.count - 1].readAt = nil }
                notify(d.childSessionID, fresh, m)
            }
        } else {
            retireChild(d)
        }
        BACDebug.log("delegation", "“\(d.title)” closed: \(v)")
    }

    /// The delegation is over: the child's agent ends and its session is
    /// put away (the Archived fold, readable as ever) rather than left
    /// under Ended. A request's peer is left alone. A delegate's worktree
    /// keeps its checkout and branch, but the machine stops reopening it
    /// at boot — else every closed delegation comes back as a live agent
    /// tab after a reboot (a resume opens it again).
    /// Out of view (its Mac asleep, reconnecting): done when it's back.
    private func retireChild(_ d: Delegation) {
        guard !d.isRequest else { return }
        // What it was still owed (a steer typed nowhere while its Mac was
        // away) is moot now: left owed, the next notice pass resumed the
        // session with it — relaunching a delegate that was being put away.
        if let fresh = store.delegation(d.id) {
            let owed = fresh.messages.filter { $0.to == .child && ($0.readAt == nil || $0.noticedAt == nil) }.map(\.id)
            if !owed.isEmpty { store.markNoticed(owed); store.markRead(owed) }
        }
        guard let child = sessions.session(d.childSessionID) else {
            store.mutate(d.id) { $0.retireWhenBack = true }
            return
        }
        guard !child.isDeleted, !child.isArchived else { return }
        if child.worktreeBranch != nil { keepBranchQuietly(d.childSessionID) }
        archive(d.childSessionID)
        endOthers(on: d.childSessionID, except: d.id)
    }

    /// Bromure just put this session away, its delegation over: a request
    /// another session had on it can't go on (nothing may reach it now),
    /// so it ends here, its parent told — rather than waiting for ever.
    /// Only here: a session the user archives (Undo, or a message brings
    /// it back) or the 3-day sweep puts away is a pause, not an end — its
    /// delegations stay open, the "bring it back first" refusal holds, and
    /// the work carries on once it's back.
    private func endOthers(on childID: UUID, except id: UUID) {
        for o in store.delegations where o.childSessionID == childID && o.id != id {
            let why = o.isRequest ? "the peer's session was put away" : "the delegate's session was put away"
            if o.goneFrom != nil {
                endGone(o, why)          // waiting for it to come back: it won't
            } else if o.status.isOpen, o.status != .delivered {
                fail(o, why)
            }
        }
    }

    // MARK: Inbox

    /// What's waiting for a session, taken (marked read) — here, and in the
    /// records remote hosts hold for it (their files once landed).
    func inbox(for sessionID: UUID, in delegationID: UUID? = nil) -> [(Delegation, DelegationMessage)] {
        var items = store.unread(for: sessionID, in: delegationID)
        store.markRead(items.map { $0.1.id })
        for link in remoteLinks() {
            let theirs = link.remoteDelegations.unread(for: sessionID, in: delegationID)
                .filter { $0.0.parentSessionID == sessionID }
                .filter { ($0.1.files ?? []).isEmpty || remoteLanded[$0.1.id] != nil }
            guard !theirs.isEmpty else { continue }
            // Taken in the mirror now (so the next look doesn't repeat them)
            // and on the host as soon as it answers.
            link.remoteDelegations.markRead(theirs.map { $0.1.id })
            for (d, ids) in Dictionary(grouping: theirs, by: { $0.0.id }).mapValues({ $0.map { $0.1.id.uuidString } }) {
                Task { _ = try? await link.remoteCommand(delegation: d, action: "read", body: ["ids": ids]) }
            }
            items += theirs.map { ($0.0, localized($0.1)) }
        }
        return items.sorted { $0.1.at < $1.1.at }
    }

    /// Block until something is waiting for the session (in one delegation,
    /// or any of its), at most `timeout`; what arrived, taken. Empty on a
    /// timeout.
    func wait(for sessionID: UUID, in delegationID: UUID? = nil,
              timeout: TimeInterval,
              stillWanted: @MainActor () -> Bool = { true }) async -> [(Delegation, DelegationMessage)] {
        guard stillWanted() else { return [] }
        let now = inbox(for: sessionID, in: delegationID)
        if !now.isEmpty { return now }
        let t = min(max(timeout, 1), Self.waitCap)
        let deadline = Date().addingTimeInterval(t)
        // A wake with nothing to take (a message another waiter of this
        // session already took — a `request` still running alongside this
        // `wait`; one for a delegation this call isn't watching) is not a
        // timeout: keep waiting for what's left of the budget.
        while true {
            let waiter = Waiter()
            waiters[sessionID, default: []].append(waiter)
            let left = deadline.timeIntervalSinceNow
            guard left > 0 else { waiters[sessionID]?.removeAll { $0 === waiter }; return [] }
            let timer = Task { [weak waiter] in
                try? await Task.sleep(nanoseconds: UInt64(left * 1_000_000_000))
                waiter?.resume()
            }
            await waiter.wait()
            timer.cancel()
            waiters[sessionID]?.removeAll { $0 === waiter }
            // Its client gave up on the call: take nothing for it.
            guard stillWanted() else { return [] }
            let got = inbox(for: sessionID, in: delegationID)
            if !got.isEmpty || Date() >= deadline { return got }
        }
    }

    /// Messages a call took that never reached the agent (its client gave
    /// up on the call, or the connection was gone): unread again, for the
    /// next read_inbox or wait. Only this host's records — a remote host's
    /// copy was already told.
    /// Wake the session's blocked waits (one was abandoned: it ends now,
    /// taking nothing).
    func interruptWaits(for sessionID: UUID) { wake(sessionID) }

    func untake(_ ids: [UUID]) {
        guard !ids.isEmpty else { return }
        store.markUnread(ids)
        BACDebug.log("delegation", "\(ids.count) message(s) back to unread: their call was abandoned")
    }

    private func wake(_ sessionID: UUID) {
        guard let ws = waiters[sessionID], !ws.isEmpty else { return }
        for w in ws { w.resume() }
    }

    // MARK: Files between machines

    /// Files the user attached to an answer, written straight into the
    /// asker's inbox (where `transfer` lands a sender's files), in a folder of
    /// this answer's own so an earlier file of the same name stays as it was:
    /// their paths there, for the message's `files`, and that folder (to
    /// remove if the message isn't recorded).
    func landAttachments(_ files: [DroppedFile], for d: Delegation) async throws
        -> (profileID: UUID, dir: String?, paths: [String]) {
        guard !files.isEmpty else { return (d.profileID, nil, []) }
        guard files.count <= Self.transferMaxFiles else {
            throw DelegationRefusal("At most \(Self.transferMaxFiles) files per message — send a folder, or an archive.")
        }
        guard let recipient = sessions.session(d.childSessionID) else {
            throw DelegationRefusal("The agent's session isn't on this Mac.")
        }
        // This Mac's VMs need the app; a machine on a link only its link.
        guard delegate != nil || sessions.host(for: recipient.profileID) != nil else {
            throw DelegationRefusal("Files can't travel without the machines.")
        }
        guard await ensureUp(recipient.profileID, quietly: true) else {
            throw DelegationRefusal("The agent's workspace didn't start in time.")
        }
        let dest = "\(Self.inboxBase)/\(DelegationNotice.shortID(d.id))/answer-\(DelegationNotice.shortID(UUID()))"
        _ = try await guestExec(profileID: recipient.profileID, command: "mkdir -p \(Self.q(dest))", timeout: 15)
        do {
            return (recipient.profileID, dest, try await landAttachments(files, in: dest, profileID: recipient.profileID))
        } catch {
            // None of a half-landed answer stays: the agent is never told of it.
            _ = try? await guestExec(profileID: recipient.profileID, command: "rm -rf \(Self.q(dest))", timeout: 30)
            throw error
        }
    }

    /// A board task's files into the peer's inbox for its request: the
    /// workspace started if it's off; nothing of a copy that fails stays.
    private func landBoardAttachments(_ files: [DroppedFile], in dest: String, profileID: UUID) async throws -> [String] {
        guard delegate != nil || sessions.host(for: profileID) != nil else {
            throw DelegationRefusal("Files can't travel without the machines.")
        }
        guard await ensureUp(profileID, quietly: true) else {
            throw DelegationRefusal("The agent's workspace didn't start in time.")
        }
        do {
            _ = try await guestExec(profileID: profileID, command: "mkdir -p \(Self.q(dest))", timeout: 15)
            return try await landAttachments(files, in: dest, profileID: profileID)
        } catch {
            _ = try? await guestExec(profileID: profileID, command: "rm -rf \(Self.q(dest))", timeout: 30)
            if let r = error as? DelegationRefusal { throw r }
            throw DelegationRefusal("Couldn't copy the task's files to the agent's machine: \(error.localizedDescription)")
        }
    }

    private func landAttachments(_ files: [DroppedFile], in dest: String, profileID: UUID) async throws -> [String] {
        let op: FolderUpload.FileOp = { [weak self] dict in
            guard let self else { throw DelegationRefusal("Files can't travel without the machines.") }
            return try await self.guestFileOp(profileID: profileID, op: dict, timeout: 600)
        }
        var out: [String] = []
        for (f, name) in zip(files, Self.attachmentNames(files.map(\.name))) {
            let target = dest + "/" + name
            do {
                #if os(macOS)
                if let folder = f.folder {
                    try await FolderUpload.upload(folder, into: target, op: op)
                    out.append(target)
                    continue
                }
                #endif
                if f.packedFolder {
                    try await FolderUpload.unpack(f.data, into: target, op: op)
                } else {
                    for w in GuestDrop.writeOps(guestPath: target, data: f.data) { _ = try await op(w) }
                }
            } catch let r as DelegationRefusal {
                throw r
            } catch {
                throw DelegationRefusal("Couldn't copy “\(f.name)” to the agent's machine: \(error.localizedDescription)")
            }
            out.append(target)
        }
        return out
    }

    /// File names as they land: no path in them, never "." or "..", and two
    /// of the same name told apart ("2-log.txt").
    static func attachmentNames(_ names: [String]) -> [String] {
        var used = Set<String>()
        return names.enumerated().map { i, raw in
            var name = (raw as NSString).lastPathComponent
                .replacingOccurrences(of: "/", with: "-")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if name.isEmpty || name == "." || name == ".." { name = "file-\(i + 1)" }
            var candidate = name
            var n = 2
            while used.contains(candidate) { candidate = "\(n)-\(name)"; n += 1 }
            used.insert(candidate)
            return candidate
        }
    }

    /// Copy files (a folder travels as a tarball) from `from`'s machine
    /// into a folder of its own under `inbox` on `toProfile`'s:
    /// ~/.bromure/inbox/<id>/<transfer>/<name>. Paths relative to the
    /// sender's folder are resolved there; "~" is its home. Returns the paths
    /// as the recipient sees them. On one machine it is a plain copy. The
    /// recipient's workspace is started if it's off. A copy that fails
    /// partway removes its folder: only what it put there -- never an earlier
    /// message's file of the same name (Finding: "Failed transfer deletes an
    /// earlier inbox file with the same name").
    func transfer(_ paths: [String], from: AgentSession, toProfile: UUID, inbox: String) async throws -> [String] {
        // This Mac's VMs need the app; machines on a link only their links.
        guard delegate != nil || (sessions.host(for: from.profileID) != nil && sessions.host(for: toProfile) != nil) else {
            throw DelegationRefusal("Files can't travel without the machines.")
        }
        guard paths.count <= Self.transferMaxFiles else {
            throw DelegationRefusal("At most \(Self.transferMaxFiles) files per message — send a folder, or an archive.")
        }
        guard await ensureUp(toProfile, quietly: true) else {
            throw DelegationRefusal("The recipient's workspace didn't start in time.")
        }
        let dest = "\(Self.inboxBase)/\(inbox)/\(DelegationNotice.shortID(UUID()))"
        _ = try await self.guestExec(profileID: toProfile, command: "mkdir -p \(Self.q(dest))", timeout: 15)
        var out: [String] = []
        var total: Int64 = 0
        do {
        for raw in paths {
            let src = Self.resolve(raw, cwd: from.cwd)
            let name = (src as NSString).lastPathComponent
            guard !name.isEmpty, name != ".", name != ".." else { throw DelegationRefusal("Can't send “\(raw)”.") }
            let target = dest + "/" + name
            let probe = ((try? await self.guestExec(
                profileID: from.profileID,
                command: "if [ -d \(Self.q(src)) ]; then echo dir; elif [ -f \(Self.q(src)) ]; then stat -c %s \(Self.q(src)); else echo missing; fi",
                timeout: 15)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !probe.isEmpty, probe != "missing" else {
                throw DelegationRefusal("No such file on your machine: \(raw)")
            }
            if from.profileID == toProfile {
                _ = try await self.guestExec(profileID: toProfile,
                                                 command: "cp -a \(Self.q(src)) \(Self.q(target))", timeout: Self.bulkTimeout)
                out.append(target)
                continue
            }
            if probe == "dir" {
                if let size = await folderBytes(from.profileID, src), size > Self.transferCap - total {
                    throw refuseFolder(raw, size)
                }
                let tgz = "/tmp/bromure-xfer-\(DelegationNotice.shortID(UUID())).tgz"
                let parent = (src as NSString).deletingLastPathComponent
                _ = try await self.guestExec(
                    profileID: from.profileID,
                    command: "tar -C \(Self.q(parent)) -czf \(Self.q(tgz)) \(Self.q(name))", timeout: Self.bulkTimeout)
                total += try await copyFile(from: from.profileID, path: tgz, to: toProfile, path: target + ".tgz",
                                            budgetLeft: Self.transferCap - total)
                _ = try? await self.guestExec(profileID: from.profileID, command: "rm -f \(Self.q(tgz))", timeout: 10)
                _ = try await self.guestExec(
                    profileID: toProfile,
                    command: "tar -xzf \(Self.q(target + ".tgz")) -C \(Self.q(dest)) && rm -f \(Self.q(target + ".tgz"))",
                    timeout: Self.bulkTimeout)
            } else {
                total += try await copyFile(from: from.profileID, path: src, to: toProfile, path: target,
                                            budgetLeft: Self.transferCap - total)
            }
            out.append(target)
        }
        } catch {
            await discardCopies([(toProfile, [dest])])
            throw error
        }
        BACDebug.log("delegation", "moved \(out.count) file(s), \(total) bytes, into \(dest)")
        return out
    }

    /// Remove what a message copied into an inbox and won't deliver. Best
    /// effort: a machine that's gone keeps them, as it keeps everything else.
    func discardCopies(_ copies: [(profileID: UUID, paths: [String])]) async {
        for (profileID, paths) in copies where !paths.isEmpty {
            let quoted = paths.map(Self.q).joined(separator: " ")
            _ = try? await guestExec(profileID: profileID, command: "rm -rf -- \(quoted)", timeout: 60)
            BACDebug.log("delegation", "discarded \(paths.count) undelivered file(s)")
        }
    }

    /// One file, chunk by chunk through the host; the bytes moved. The next
    /// chunk is read while this one is written, so a big file moves at
    /// the slower of the two sides rather than their sum.
    private func copyFile(from srcProfile: UUID, path src: String, to dstProfile: UUID, path dst: String,
                          budgetLeft: Int64) async throws -> Int64 {
        guard delegate != nil else { throw DelegationRefusal("Files can't travel without the machines.") }
        func read(_ offset: Int64) async throws -> (b64: String, count: Int, size: Int64, eof: Bool) {
            let resp = try await self.guestFileOp(
                profileID: srcProfile,
                op: ["op": "read", "path": src, "offset": offset, "length": Self.transferChunk], timeout: 60)
            // Counted from the encoding: decoding megabytes just to count
            // them is main-actor time wasted, chunk after chunk.
            guard let b64 = resp["data"] as? String, let count = Self.decodedCount(b64) else {
                throw DelegationRefusal("Couldn't read \(src) on your machine.")
            }
            let size = (resp["size"] as? Int64) ?? Int64((resp["size"] as? Int) ?? 0)
            return (b64, count, size, (resp["eof"] as? Bool) == true || count == 0)
        }
        var chunk = try await read(0)
        // Refuse before moving a byte: too big for the message, or for
        // the recipient's disk.
        guard chunk.size <= budgetLeft else {
            throw DelegationRefusal("\(src) is \(ByteCountFormatter.string(fromByteCount: chunk.size, countStyle: .file)) — up to \(ByteCountFormatter.string(fromByteCount: Self.transferCap, countStyle: .file)) travels per message.")
        }
        let dir = (dst as NSString).deletingLastPathComponent
        if let free = Int64(((try? await self.guestExec(
                profileID: dstProfile,
                command: "df -Pk \(Self.q(dir)) 2>/dev/null | awk 'NR==2{printf \"%.0f\\n\", $4*1024}'", timeout: 15)) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)),
           free < chunk.size + 64 * 1024 * 1024 {
            throw DelegationRefusal("The recipient's machine has \(ByteCountFormatter.string(fromByteCount: free, countStyle: .file)) free — not enough for \(ByteCountFormatter.string(fromByteCount: chunk.size, countStyle: .file)).")
        }
        var offset: Int64 = 0
        var first = true
        while true {
            let at = offset + Int64(chunk.count)
            let next: Task<(b64: String, count: Int, size: Int64, eof: Bool), Error>? =
                chunk.eof ? nil : Task { try await read(at) }
            if first || chunk.count > 0 {
                do {
                    _ = try await self.guestFileOp(
                        profileID: dstProfile,
                        op: ["op": "write", "path": dst, "data": chunk.b64, "append": !first], timeout: 60)
                } catch {
                    next?.cancel()
                    throw error
                }
            }
            offset = at
            first = false
            guard let next else { break }
            chunk = try await next.value
        }
        return offset
    }

    /// Bytes a padded base64 string decodes to; nil when it isn't one.
    static func decodedCount(_ b64: String) -> Int? {
        let n = b64.utf8.count
        guard n % 4 == 0 else { return nil }
        let pad = b64.utf8.suffix(2).filter { $0 == UInt8(ascii: "=") }.count
        return n / 4 * 3 - pad
    }

    /// A folder's size in bytes on a machine, before tarring it (nil: unknown).
    private func folderBytes(_ profile: UUID, _ path: String) async -> Int64? {
        guard delegate != nil else { return nil }
        // `du -sk` (KiB), not GNU's `-sb`: an attached Mac runs BSD du.
        let out = (try? await self.guestExec(
            profileID: profile,
            command: "du -sk \(Self.q(path)) 2>/dev/null | awk '{printf \"%.0f\\n\", $1*1024}'", timeout: 120)) ?? ""
        return Int64(out.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func refuseFolder(_ raw: String, _ size: Int64) -> DelegationRefusal {
        DelegationRefusal("\(raw) is \(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) — up to \(ByteCountFormatter.string(fromByteCount: Self.transferCap, countStyle: .file)) travels per message.")
    }

    /// A path as the sender means it: absolute as is, "~" its home, else
    /// under its folder.
    static func resolve(_ raw: String, cwd: String) -> String {
        let p = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if p.hasPrefix("/") { return p }
        if p.hasPrefix("~") { return ScheduledAutomationEngine.guestPath(p) }
        let base = ScheduledAutomationEngine.guestPath(cwd)
        var rel = p
        while rel.hasPrefix("./") { rel.removeFirst(2) }
        return base + "/" + rel
    }

    static func q(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: Getting heard

    /// A notice is held while the recipient is mid-turn — but not past
    /// this: agents queue typed text for their next turn, and a status
    /// that never came back to "done" mustn't hold a message forever. A
    /// TUI question up (needsInput) holds it as long as it takes.
    static let holdWhileWorking: TimeInterval = 90
    /// A TUI question up (needsInput) holds a notice longer — typing into a
    /// dialog could answer it — but not forever: a status that never came
    /// back (a hook that misfired, a dialog nobody will answer) was holding
    /// messages for hours. Past this the line is typed anyway; it queues.
    static let holdWhileNeedsInput: TimeInterval = 600

    /// A message reached the record; make sure its recipient hears it. A
    /// waiter takes it at once. Otherwise anything that interrupts is typed
    /// as a one-line notice — now if the prompt can take it, on a later
    /// tick if not, through a resume if the agent has ended.
    private func notify(_ sessionID: UUID, _ d: Delegation, _ m: DelegationMessage) {
        if sessionID == Self.boardSessionID {
            // The board has no prompt: its engine takes the message, and it
            // counts as read (nothing is owed to a session that isn't one).
            store.markNoticed([m.id])
            store.markRead([m.id])
            onBoardMessage?(d, m)
            return
        }
        if let ws = waiters[sessionID], !ws.isEmpty {
            for w in ws { w.resume() }
            return
        }
        guard DelegationNotice.interrupts(m.kind, request: d.isRequest) else { return }
        deliverNotices(to: sessionID)
    }

    /// Type every notice the session is owed, as one line, if its prompt
    /// can take it now. The messages stay unread — the notice points at
    /// read_inbox for the full text.
    private func deliverNotices(to sessionID: UUID) {
        let now = Date()
        var items = store.unnoticed(for: sessionID, now: now, interrupts: DelegationNotice.interrupts,
                                    wakeRetry: wakeRetryDue(sessionID))
        // What remote hosts hold for a session of ours (as its parent),
        // once any files have landed here.
        var remote: [(RemoteDelegationLink, Delegation, DelegationMessage)] = []
        for link in remoteLinks() {
            for (d, m) in link.remoteDelegations.unnoticed(for: sessionID, now: now, interrupts: DelegationNotice.interrupts)
            where d.parentSessionID == sessionID
                && ((m.files ?? []).isEmpty || remoteLanded[m.id] != nil) {
                remote.append((link, d, localized(m)))
                items.append((d, localized(m)))
            }
        }
        items.sort { $0.1.at < $1.1.at }
        // Archived: the user put it away — what it's owed waits on the record
        // and is never typed in or resumed for.
        guard !items.isEmpty, let s = sessions.session(sessionID), delegate != nil, !s.isDeleted, !s.isArchived
        else { return }
        // A quarantined workspace hears nothing (results of what it sent
        // elsewhere included): its notices wait on the record for a Release.
        if WorkspaceQuarantine.shared.contains(s.profileID) { return }
        // About to be put away (a delegate over while its Mac was away, back
        // now): never resumed or typed into first.
        if store.delegations.contains(where: { $0.childSessionID == sessionID && $0.retireWhenBack == true }) { return }
        if s.isLaunching { return }
        let lines = items.map { d, m in
            m.to == .parent ? DelegationNotice.toParent(m, in: d) : DelegationNotice.toChild(m, in: d)
        }
        let line = lines.count == 1 ? lines[0] : lines.joined(separator: DelegationNotice.joiner)
        // `confirmed` false: the line may have gone in, but its Enter wasn't
        // seen to take. Still counted, so a repeat waits `renoticeAfter`,
        // stops at `maxNotices`, and never comes once the delegation is
        // over; but not read, since the agent may not have it.
        func markNoticed(confirmed: Bool = true) {
            store.markNoticed(items.map { $0.1.id })
            // A request the line carried whole is read: no read_inbox needed,
            // no repeat notice later.
            if confirmed {
                store.markRead(items.filter { d, m in
                    DelegationNotice.carriesWhole(m) && remote.allSatisfy { $0.2.id != m.id }
                }.map { $0.1.id })
            }
            for (link, d, m) in remote {
                link.remoteDelegations.markNoticed([m.id])
                Task { _ = try? await link.remoteCommand(delegation: d.id, action: "noticed", body: ["ids": [m.id.uuidString]]) }
            }
        }
        // Its workspace off -- put to rest by Memory saver, shut down,
        // suspended -- keeps the tab it had, its agent's liveness unknown
        // (nil, not false): the wait below for a live tab never ended, and
        // the workspace never woke to the message. Asleep is gone too, as
        // the Switchboard has it: Memory saver's rest (mirrored from an
        // attached machine too), or the host saying the workspace is down.
        // The host saying it's UP wins over a rest flag not cleared yet.
        let asleep = workspaceAsleep(s)
        if s.windowIndex == nil || s.hasEnded || s.agentAlive == false || asleep {
            // The agent is gone: a resume brings it back with the notice —
            // an ended delegate picks its work back up on a steer, a peer
            // that was asleep wakes to the request.
            //
            // Noticed, not read: the wake may be refused (a model still
            // downloading) or the workspace not start in time, and the
            // message would be lost -- out of the retries and of the unread
            // inbox (Finding CWE-252, "Failed workspace wakes silently
            // consume unread delegation requests"). What the line carries
            // whole is read once the session is seen back with its agent
            // (`settleWakes`); a failed wake leaves it unread, for a repeat
            // at `renoticeAfter` and the inbox.
            markNoticed(confirmed: false)
            interruptedWakes.remove(sessionID)   // this wake is the retry
            BACDebug.log("delegation", "resuming “\(s.title)” with \(items.count) notice(s)")
            if let refused = resume(sessionID, message: line, quietly: true) {
                BACDebug.log("delegation", "wake of “\(s.title)” refused: \(refused)")
                return
            }
            let whole = items.filter { _, m in
                DelegationNotice.carriesWhole(m) && remote.allSatisfy { $0.2.id != m.id }
            }.map { $0.1.id }
            // Recorded even when it carries nothing whole: a wake under way
            // keeps Memory saver off the workspace (`holdsWorkspaceAwake`)
            // and is never doubled by a retry (`wakeRetryDue`).
            wakesInFlight[sessionID] = ((wakesInFlight[sessionID]?.ids ?? []).union(whole), now)
            return
        }
        // Typed only into a tab the liveness probe has seen this agent in:
        // unknown (nil) is the app just launched, or a machine just booted
        // with the session still holding an index from its last boot — a
        // tab somebody else may have opened since. The next tick retries.
        guard let w = s.windowIndex, s.agentAlive == true else { return }
        let status = tabStatus(s)
        // How long the oldest owed message has waited since it was posted
        // or last noticed — the hold is per attempt, not per message.
        let waited = items.map { now.timeIntervalSince($0.1.noticedAt ?? $0.1.at) }.max() ?? 0
        let canType = status == nil || status == .done
            || (status == .working && waited > Self.holdWhileWorking)
            || (status == .needsInput && waited > Self.holdWhileNeedsInput)
        guard canType, !typingNotice.contains(sessionID) else { return }
        typingNotice.insert(sessionID)
        Task {
            let t0 = Date()
            // Guarded: an Enter into a menu or dialog open in the tab would
            // answer it. Held, the notice stays owed and a later tick retries.
            // An attached Sidecar types it itself (`typeOnMachine`): step by
            // step over its exec is too slow on Windows for the 20 s exec.
            let target = AgentSessionEngine.paneTarget(s) ?? .index(w)
            var agentTarget = target
            agentTarget.foreground = .agent
            let out: String
            if await CodingTaskEngine.userDraft(in: agentTarget, besides: line, exec: {
                try? await self.guestExec(profileID: s.profileID, command: $0, timeout: 10)
            }) {
                out = PaneTypeGuard.heldMarker
            } else if let delegate = self.delegate,
               case .output(let typed) = await delegate.typeOnMachine(profileID: s.profileID, target: agentTarget, text: line) {
                out = typed ?? ""
            } else {
                out = await PaneTypeGuard.runType(target: agentTarget, text: line) {
                    try? await self.guestExec(profileID: s.profileID, command: $0, timeout: PaneTypeGuard.execTimeout)
                } ?? ""
            }
            typingNotice.remove(sessionID)
            switch DelegationNotice.typingVerdict(out) {
            case .refused(let r):
                BACDebug.log("delegation", "notice for “\(s.title)” NOT typed: \(r.rawValue)")
                return
            case .held:
                BACDebug.log("delegation", "held notice for “\(s.title)”: a menu or the user's draft is in its tab")
                return
            case .failed:
                BACDebug.log("delegation", "notice for “\(s.title)” NOT typed: the typing command failed")
                return
            case .unconfirmed:
                BACDebug.log("delegation", "notice for “\(s.title)” unconfirmed: \(out.suffix(80))")
                markNoticed(confirmed: false)
                return
            case .typed:
                break
            }
            markNoticed()
            BACDebug.log("delegation", "typed notice into “\(s.title)” took=\(BACDebug.ms(t0))")
        }
    }

    /// A tab's agent just finished its turn (its hook said so): what was
    /// held for it while it worked goes now, not on the next tick — the
    /// tick is only the fallback for what nothing else wakes.
    func promptFreed(profileID: UUID, window: Int) {
        guard let s = sessions.session(profileID: profileID, windowIndex: window),
              recipientsOwed().contains(s.id) else { return }
        deliverNotices(to: s.id)
    }

    /// The prompt is free: no turn under way, no TUI question up.
    private func isIdle(_ s: AgentSession) -> Bool {
        guard s.windowIndex != nil, delegate != nil else { return false }
        let status = tabStatus(s)
        return status == nil || status == .done
    }

    private func tabStatus(_ s: AgentSession) -> AgentStatus? {
        guard let w = s.windowIndex else { return nil }
        if let h = sessions.host(for: s.profileID) { return h.hostTabStatus(window: w) }
        guard let delegate else { return nil }
        return delegate.tabsModel(for: s.profileID)?.tabs.first { $0.index == w }?.agentStatus
    }

    /// Sessions the host still owes a notice — a first one, or a repeat
    /// for a message still unread (see `DelegationStore.owesNotice`).
    private func recipientsOwed() -> Set<UUID> {
        var out: Set<UUID> = []
        var retry: [UUID: Bool] = [:]
        let now = Date()
        for d in store.delegations {
            for m in d.messages {
                let to = m.to == .parent ? d.parentSessionID : d.childSessionID
                if out.contains(to) { continue }
                let wakeRetry = retry[to] ?? { let r = wakeRetryDue(to); retry[to] = r; return r }()
                if DelegationStore.owesNotice(m, in: d, interrupts: DelegationNotice.interrupts(m.kind, request: d.isRequest),
                                              now: now, wakeRetry: wakeRetry) {
                    out.insert(to)
                }
            }
        }
        return out
    }

    /// The session's workspace is off: shut down, suspended, put to rest by
    /// Memory saver (mirrored from an attached machine too), or the host
    /// saying it's down. The host saying it's UP wins over a rest flag not
    /// cleared yet.
    private func workspaceAsleep(_ s: AgentSession) -> Bool {
        let up = delegate?.workspaceUp(s.profileID)
        return up == false || (s.restingIdle == true && up != true)
    }

    /// A message a wake handed on, still unread, its session's workspace off
    /// again and no wake under way: woken for again now (see
    /// `DelegationStore.owesNotice(wakeRetry:)`) -- when that wake was cut
    /// short (`interruptedWakes`): a VM boots in well under a second, three
    /// minutes' wait was all delay. A boot that was refused or failed keeps
    /// the wait: tried again at once, it fails again the same way.
    private func wakeRetryDue(_ sessionID: UUID) -> Bool {
        guard interruptedWakes.contains(sessionID), wakesInFlight[sessionID] == nil,
              let s = sessions.session(sessionID), !s.isLaunching else { return false }
        return workspaceAsleep(s)
    }

    /// A session in workspace `profileID` is owed a message -- one not yet
    /// typed or handed to a wake, or a wake under way -- so Memory saver
    /// leaves the workspace up: it was shutting down a workspace woken for a
    /// message before its agent had taken it, and the message waited for
    /// the next wake. Bounded by `wakeGiveUp`: a message that can't get
    /// through doesn't keep a workspace up for good.
    func holdsWorkspaceAwake(_ profileID: UUID, now: Date = Date()) -> Bool {
        let here = Set(sessions.sessions.filter { $0.profileID == profileID }.map(\.id))
        guard !here.isEmpty else { return false }
        for (sid, wake) in wakesInFlight where here.contains(sid) && now.timeIntervalSince(wake.at) < Self.wakeGiveUp {
            return true
        }
        for d in store.delegations {
            for m in d.messages where m.noticedAt == nil {
                let to = m.to == .parent ? d.parentSessionID : d.childSessionID
                guard here.contains(to), now.timeIntervalSince(m.at) < Self.wakeGiveUp,
                      DelegationStore.owesNotice(m, in: d, interrupts: DelegationNotice.interrupts(m.kind, request: d.isRequest),
                                                 now: now) else { continue }
                return true
            }
        }
        return false
    }

    /// Every few seconds: type what a busy prompt couldn't take, look after
    /// the children, and take what remote hosts hold for our sessions.
    func tick() {
        settleWakes()
        for sid in recipientsOwed() { deliverNotices(to: sid) }
        for link in remoteLinks() { remoteMirrorChanged(link) }
        watchChildren()
    }

    /// A child that bound its tab is working. One that never started
    /// failed, and so did one whose session was deleted. One whose agent
    /// ended without delivering stays open — its parent hears once, and a
    /// steer or an answer resumes the agent right where it was. A request's
    /// peer is nobody's to watch: it lives its own life.
    /// Open delegations whose other session hasn't been found since when.
    private var missingSince: [UUID: Date] = [:]
    /// Gone delegations whose child is still absent although where it lived
    /// is reachable: since when (a machine just back lists its sessions on
    /// its next poll, not at once).
    private var vanishedSince: [UUID: Date] = [:]
    /// How long a reachable child's absence lasts before it reads as deleted.
    var vanishGrace: TimeInterval = 30
    /// How long a session may be out of view (its Mac restarting, asleep,
    /// reconnecting) before its delegations end.
    static let missingGrace: TimeInterval = 300
    /// `missingGrace`, for this engine (tests shorten it).
    var absenceGrace = DelegationEngine.missingGrace

    private func watchChildren() {
        let now = Date()
        // Over while its session was out of view, and back: put away now.
        var retiring = Set<UUID>()
        for d in store.delegations where d.retireWhenBack == true {
            guard sessions.session(d.childSessionID) != nil else { continue }
            store.mutate(d.id) { $0.retireWhenBack = nil }
            retiring.insert(d.childSessionID)
            if let fresh = store.delegation(d.id) { retireChild(fresh) }
        }
        // Gone too long, and back: on with it where it was. Back deleted:
        // that's the end (failed, as a deleted session's always is).
        for d in store.delegations where d.goneFrom != nil {
            let deleted = d.isRequest ? "the peer's session was deleted" : "the delegate's session was deleted"
            guard let child = sessions.session(d.childSessionID) else {
                // Not listed although where it lived answers (this Mac, or
                // its machine connected again): deleted there — a Sidecar's
                // /state simply drops the id, it never lists it deleted.
                guard Self.childHostReachable(d.childHost, sessions) else { vanishedSince[d.id] = nil; continue }
                let since = vanishedSince[d.id] ?? now
                vanishedSince[d.id] = since
                if now.timeIntervalSince(since) > vanishGrace { endGone(d, deleted) }
                continue
            }
            vanishedSince[d.id] = nil
            if child.isDeleted {
                endGone(d, deleted)
            } else if retiring.contains(child.id) || Self.putAwayForGood(child) {
                // Put away this very tick for another of its delegations (on
                // an attached Mac the archive is only queued, the mirror still
                // shows it live), or landed, its checkout gone: not back to work.
                // A delivery stands, though: the parent still closes it.
                if d.goneFrom == .delivered { keepDelivery(d) } else {
                    endGone(d, d.isRequest ? "the peer's session was put away" : "the delegate's session was put away")
                }
            } else if child.isArchived {
                // Archived by the user (or the 3-day sweep) while gone: still
                // waiting — it revives once the session is brought back. A
                // delivery is the parent's to close now.
                if d.goneFrom == .delivered { keepDelivery(d) }
            } else {
                revive(d)
            }
        }
        for d in store.delegations where d.status.isOpen {
            if let child = sessions.session(d.childSessionID), child.isDeleted {
                missingSince[d.id] = nil
                fail(d, d.isRequest ? "the peer's session was deleted" : "the delegate's session was deleted"); continue
            }
            guard let child = sessions.session(d.childSessionID) else {
                // Not found isn't deleted: an attached Mac restarting or
                // reconnecting takes all its sessions out of view for a
                // moment. Only a long absence ends the delegation.
                let since = missingSince[d.id] ?? now
                missingSince[d.id] = since
                if now.timeIntervalSince(since) > absenceGrace {
                    missingSince[d.id] = nil
                    markGone(d)
                }
                continue
            }
            missingSince[d.id] = nil
            if d.childHost == nil, let host = Self.childHost(of: child.id, sessions) {
                store.mutate(d.id) { $0.childHost = host }
            }
            // Landed — archived with its checkout removed — can't be
            // resumed: nothing it was asked will be done.
            if Self.putAwayForGood(child), d.status != .delivered {
                fail(d, d.isRequest ? "the peer's session was put away" : "the delegate's session was put away")
                continue
            }
            // Archived: paused, not over — Bromure's own put-away already
            // ended what it had to (`endOthers`); the user's archive, Undo
            // and the 3-day sweep only wait for the session to come back.
            if child.isArchived { continue }
            if d.isRequest { continue }
            if d.status == .starting {
                if child.windowIndex != nil, !child.isLaunching {
                    store.mutate(d.id) { $0.status = .working }
                } else if let err = child.lastError, child.windowIndex == nil, !child.isLaunching {
                    fail(d, err)
                }
                continue
            }
            guard d.status != .delivered, child.windowIndex == nil, !child.isLaunching else { continue }
            let since = child.endedAt ?? child.lastSeenAt ?? child.createdAt
            guard Date().timeIntervalSince(since) > 8, (d.childEndedNotedAt ?? .distantPast) < since else { continue }
            store.mutate(d.id) { $0.childEndedNotedAt = Date() }
            BACDebug.log("delegation", "“\(d.title)”: the delegate ended without delivering")
            Task { [weak self] in
                _ = try? await self?.post(d.id, from: .host, kind: .note,
                                          text: "the delegate's agent ended without delivering — steer it (it picks the work back up) or cancel")
            }
        }
    }

    nonisolated static let localChildHost = "local"

    /// Whether the place a gone child lived lists sessions now: this Mac's
    /// store always does; an attached machine only while connected. Unknown
    /// (a record from before `childHost`): no — it keeps waiting.
    static func childHostReachable(_ host: String?, _ sessions: DelegationSessions) -> Bool {
        guard let host else { return false }
        if host == localChildHost { return true }
        return sessions.hosts.contains { $0.agentHostID?.uuidString == host }
    }

    /// Where a visible session lives: "local" only when this Mac's own store
    /// holds it; else the link that lists it (an attached machine, a mirrored
    /// host — whose sessions keep their own workspace ids, so a profile
    /// lookup read them as local and ended them while the host was away).
    /// nil when the link has no identity: unknown, it keeps waiting.
    static func childHost(of sessionID: UUID, _ sessions: DelegationSessions) -> String? {
        if sessions.local.session(sessionID) != nil { return localChildHost }
        return sessions.hosts.first { $0.hostSessions.session(sessionID) != nil }?.agentHostID?.uuidString
    }

    /// A gone delegation whose session won't come back: failed for good, and
    /// the other end hears it (the card said it would carry on).
    private func endGone(_ d: Delegation, _ why: String) {
        vanishedSince[d.id] = nil
        store.mutate(d.id) { $0.goneFrom = nil; $0.failure = why }
        Task { [weak self] in
            _ = try? await self?.post(d.id, from: .host, kind: .note, text: "failed — \(why)")
        }
    }

    nonisolated static func goneText(_ d: Delegation) -> String {
        d.isRequest ? "the peer's session is gone" : "the delegate's session is gone"
    }

    /// Out of view past `missingGrace`: failed, but not over — its session
    /// isn't put away, and coming back revives it (`revive`).
    private func markGone(_ d: Delegation) {
        let why = Self.goneText(d)
        // A new absence: its "vanished" grace starts now, not at a date left
        // from an earlier one (revived, or delivered, by a message before the
        // roster caught up) — that ended it as deleted on the next tick.
        vanishedSince[d.id] = nil
        store.mutate(d.id) { $0.goneFrom = $0.status; $0.status = .failed; $0.failure = why }
        BACDebug.log("delegation", "“\(d.title)” failed: \(why) (revived if it comes back)")
        Task { [weak self] in
            guard let self, let fresh = self.store.delegation(d.id) else { return }
            _ = try? await self.post(fresh.id, from: .host, kind: .note,
                                     text: "failed — \(why); it carries on if the session comes back")
        }
    }

    /// A delegation failed for its session's absence, the session back:
    /// its status before, and the other end hears it.
    func revive(_ d: Delegation) {
        guard let was = store.delegation(d.id)?.goneFrom else { return }
        // Put away meanwhile (archived, or queued to be): it isn't back —
        // but a delivery stands (the parent still closes it).
        if sessions.session(d.childSessionID)?.isArchived == true
            || store.delegations.contains(where: { $0.childSessionID == d.childSessionID && $0.retireWhenBack == true }) {
            if was == .delivered { keepDelivery(d) }
            return
        }
        // A board task deleted or finished during the outage: no "the work
        // carries on" (which cleared the card's error), no tools again.
        if d.parentSessionID == Self.boardSessionID, let wants = boardWantsRevival, !wants(d) { return }
        store.mutate(d.id) { $0.status = was; $0.failure = nil; $0.goneFrom = nil }
        missingSince[d.id] = nil
        vanishedSince[d.id] = nil
        BACDebug.log("delegation", "“\(d.title)”: its session is back — \(was.rawValue) again")
        Task { [weak self] in
            _ = try? await self?.post(d.id, from: .host, kind: .note, text: Self.backText)
        }
    }

    /// Archived with no folder to resume in (a landed branch session, its
    /// checkout removed): unlike the user's archive, there's no way back.
    nonisolated static func putAwayForGood(_ s: AgentSession) -> Bool {
        s.isArchived && s.folderMissing == true
    }

    nonisolated static let backText = "the session is back — the work carries on"

    /// A delivered delegation failed for its session's absence, the session
    /// put away since: delivered again, for the parent to close with its
    /// verdict (an archived child's delivery is never failed). The work
    /// doesn't carry on, so no "back" note.
    private func keepDelivery(_ d: Delegation) {
        vanishedSince[d.id] = nil
        missingSince[d.id] = nil
        store.mutate(d.id) { $0.status = .delivered; $0.failure = nil; $0.goneFrom = nil }
        BACDebug.log("delegation", "“\(d.title)”: its session was put away — its delivery stands")
    }

    private func fail(_ d: Delegation, _ why: String) {
        store.mutate(d.id) { $0.status = .failed; $0.failure = why }
        BACDebug.log("delegation", "“\(d.title)” failed: \(why)")
        retireChild(d)
        Task { [weak self] in
            guard let self, let fresh = self.store.delegation(d.id) else { return }
            _ = try? await self.post(fresh.id, from: .host, kind: .note, text: "failed — \(why)")
        }
    }

    // MARK: Audit

    private func auditData(title: String, kind: DelegationMessage.Kind, from: DelegationMessage.Party,
                           to: DelegationMessage.Party, text: String, blocked: String? = nil) -> [String: AnyJSON] {
        var d: [String: AnyJSON] = [
            "delegation": .string(title),
            "kind": .string(kind.rawValue),
            "from": .string(from.rawValue),
            "to": .string(to.rawValue),
            "text": .string(DelegationNotice.oneLine(text, max: 200)),
            "verdict": .string(blocked == nil ? "clean" : "blocked"),
        ]
        if let blocked { d["snippet"] = .string(DelegationNotice.oneLine(blocked, max: 200)) }
        return d
    }

    /// One-shot continuation a `wait` parks on; resumed by a message or the
    /// timer, whichever comes first, never twice.
    private final class Waiter {
        private var continuation: CheckedContinuation<Void, Never>?
        private var done = false
        func wait() async {
            await withCheckedContinuation { c in
                if done { c.resume() } else { continuation = c }
            }
        }
        func resume() {
            guard !done else { return }
            done = true
            continuation?.resume()
            continuation = nil
        }
    }
}
