import Foundation

/// Owns the sessions and keeps them bound to tmux windows. A window we open
/// carries `@bromure_session = <id>`, so a binding survives index reuse and
/// app restarts (the tmux server outlives the app). An agent the user starts
/// by hand in the `bromure` session is adopted the same way.
final class SessionEngine: @unchecked Sendable {
    static let shared = SessionEngine()

    /// The one pseudo-machine this host presents ("This Mac").
    let hostID: UUID
    static let tools = AgentProgram.tools

    private let queue = DispatchQueue(label: "agent-host.sessions")
    private var sessions: [HostSession] = []
    private var file = RecordFile(AgentHostPaths.sessionsFile)
    private var lastWindows: [Tmux.Window] = []
    private var lastAgents: [Int: String] = [:]   // window index → running tool
    private var lastPrompting: Set<Int> = []
    private var lastRefresh = Date.distantPast
    private var tmuxUp = false
    /// Each session's agent status at the last refresh ("" = no agent) —
    /// what `countsReply` compares against. In memory only: a session seen
    /// for the first time since launch is a baseline, never a reply.
    private var replyBaseline: [UUID: String] = [:]
    /// Messages on their way to an agent, and the turn to type into a tab
    /// (Delivery.swift).
    let ops = SendOps()
    let lanes = TypingLanes()
    /// Held while a session's tab is looked for and opened.
    let launchLock = NSLock()

    /// Posted on the main queue when the session list changes.
    static let didChange = Notification.Name("AgentHostSessionsDidChange")

    private init() {
        let known = try? String(contentsOf: AgentHostPaths.hostIDFile, encoding: .utf8)
        if let known, let id = UUID(uuidString: known.trimmingCharacters(in: .whitespacesAndNewlines)) {
            hostID = id
        } else {
            hostID = UUID()
            // A new id is a new machine to every client: a file that only
            // couldn't be read this time is left for the next start.
            if known != nil || !FileManager.default.fileExists(atPath: AgentHostPaths.hostIDFile.path) {
                try? hostID.uuidString.write(to: AgentHostPaths.hostIDFile, atomically: true, encoding: .utf8)
            }
        }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        let (list, problem) = file.load(HostSession.self, decoder: dec)
        sessions = list
        if let problem { AgentHostLog.log("sessions: \(file.url.lastPathComponent): \(problem)") }
    }

    // MARK: Snapshot

    struct Snapshot {
        var sessions: [HostSession]
        var windows: [Tmux.Window]
        var agents: [Int: String]
        /// Agents on a screen that waits for the user before any hook ran
        /// (Claude's folder-trust dialog runs before its hooks exist).
        var prompting: Set<Int>
        var tmuxUp: Bool
    }

    /// Sessions reconciled against the live windows — at most every half
    /// second, however many clients poll.
    func snapshot() -> Snapshot {
        queue.sync {
            if Date().timeIntervalSince(lastRefresh) > 0.5 { refreshLocked() }
            return Snapshot(sessions: sessions, windows: lastWindows, agents: lastAgents,
                            prompting: lastPrompting, tmuxUp: tmuxUp)
        }
    }

    func session(_ id: UUID) -> HostSession? {
        queue.sync { sessions.first { $0.id == id } }
    }

    private func refreshLocked() {
        lastRefresh = Date()
        guard let windows = Tmux.listWindows() else {
            tmuxUp = false
            lastWindows = []
            lastAgents = [:]
            lastPrompting = []
            return
        }
        tmuxUp = true
        // `ps` failed (or timed out): what ran a moment ago still does.
        let agents = Self.runningAgents(in: windows) ?? lastAgents
        lastWindows = windows
        lastAgents = agents
        lastPrompting = Set(windows.filter { agents[$0.index] != nil && $0.status.isEmpty && Self.waitsOnUser($0.index) }
            .map(\.index))
        reconcileLocked(windows: windows, agents: agents)
    }

    static let seenStride: TimeInterval = 30
    static func restamp(_ stamp: Date?, _ now: Date, since: Date = .distantPast) -> Bool {
        guard let stamp else { return true }
        return stamp < since || now.timeIntervalSince(stamp) >= seenStride
    }

    /// The agent status a client is told for window `w` (the tab's
    /// `agentStatus`): needsInput on a picker, else the hook's last word —
    /// done for an agent that just started and has none yet. Nil: no agent.
    static func agentStatus(_ w: Tmux.Window, agents: [Int: String], prompting: Set<Int>) -> String? {
        guard agents[w.index] != nil else { return nil }
        if prompting.contains(w.index) { return "needsInput" }
        return ["working", "done", "needsInput"].contains(w.status) ? w.status : "done"
    }

    /// Bromure AC's `isReply(from:to:)` on status strings ("" = no agent):
    /// a turn that ended, or a question that is new.
    static func isReply(from before: String, to now: String) -> Bool {
        switch now {
        case "done": return before == "working"
        case "needsInput": return before != "needsInput"
        default: return false
        }
    }

    /// Whether this refresh counts a reply for a session — at most one.
    /// `previous`: its status at the last refresh, nil when first seen
    /// (since launch, or a new session): a baseline. Counts on a status
    /// move the `isReply` way, or when the hook's activity stamp moved
    /// while it isn't working — a whole turn between two polls looks
    /// done → done. Not out of "no agent": the hook stamps an agent's
    /// start too.
    static func countsReply(previous: String?, now: String, activeAdvanced: Bool) -> Bool {
        guard let previous else { return false }
        if isReply(from: previous, to: now) { return true }
        return activeAdvanced && !previous.isEmpty && now != "working"
    }

    /// How far a session is read after `POST …/read {seen}`: never back,
    /// never past what it has.
    static func readUpTo(read: Int, seen: Int, replies: Int) -> Int {
        max(read, min(seen, replies))
    }

    private func reconcileLocked(windows: [Tmux.Window], agents: [Int: String]) {
        let before = sessions
        let now = Date()
        let byID = Dictionary(windows.map { ($0.sessionID, $0) }, uniquingKeysWith: { a, _ in a })
        var baseline: [UUID: String] = [:]
        for i in sessions.indices {
            var s = sessions[i]
            var status = ""
            if let w = byID[s.id.uuidString] {
                let tool = agents[w.index]
                status = Self.agentStatus(w, agents: agents, prompting: lastPrompting) ?? ""
                let advanced = w.activeAt.map { $0 > (s.activeAt ?? .distantPast) } ?? false
                if Self.countsReply(previous: replyBaseline[s.id], now: status, activeAdvanced: advanced) {
                    s.replies += 1
                }
                s.windowIndex = w.index
                s.endedAt = nil
                // Restamped every 30 s, not every pass: a store that changed
                // on every pass made each attached server rebuild its sidebar
                // once a second.
                if Self.restamp(s.lastSeenAt, now) { s.lastSeenAt = now }
                s.agentAlive = tool != nil
                if tool != nil {
                    if Self.restamp(s.agentSeenAt, now, since: max(s.createdAt, s.resumedAt ?? .distantPast)) {
                        s.agentSeenAt = now
                    }
                    s.launchingSince = nil
                }
                if !w.agentSessionID.isEmpty { s.agentTranscriptID = w.agentSessionID }
                if !w.transcriptPath.isEmpty { s.transcriptPath = w.transcriptPath }
                if let a = w.activeAt, a > (s.activeAt ?? .distantPast) { s.activeAt = a }
                if s.launchDisplay == nil { s.launchDisplay = w.title }
                // Renamed (or resumed) by an older build, which rewrote the
                // tab's @display but kept the old launchDisplay: clients
                // refused every typed message as another tab's. The tab
                // carries the session's own title — that's its name now.
                else if !w.display.isEmpty, w.display == s.title, s.launchDisplay != w.display {
                    s.launchDisplay = w.display
                }
                // Give up on "starting" after a minute: the tab is a shell.
                if let since = s.launchingSince, now.timeIntervalSince(since) > 60 { s.launchingSince = nil }
            } else if s.windowIndex != nil || s.launchingSince != nil {
                s.windowIndex = nil
                s.launchingSince = nil
                s.agentAlive = false
                if s.endedAt == nil { s.endedAt = now }
            }
            baseline[s.id] = status
            sessions[i] = s
        }
        replyBaseline = baseline
        // A deleted session goes once its tab is gone.
        sessions.removeAll { $0.deletedAt != nil && $0.windowIndex == nil }

        // Adopt agents running in windows nobody claims (started by hand in
        // the `bromure` session, or by `bromure-sidecar claude`).
        for w in windows where w.sessionID.isEmpty {
            guard let tool = agents[w.index] else { continue }
            var s = HostSession(id: UUID(), profileID: hostID, tool: tool,
                                title: Self.defaultTitle(tool: tool, cwd: w.cwd),
                                cwd: w.cwd, createdAt: now)
            s.windowIndex = w.index
            s.agentAlive = true
            s.agentSeenAt = now
            s.lastSeenAt = now
            s.activeAt = w.activeAt
            s.launchDisplay = w.title
            Tmux.setWindowOption(w.index, "@bromure_session", s.id.uuidString)
            sessions.append(s)
            AgentHostLog.log("sessions: adopted \(tool) in window \(w.index) (\(w.cwd))")
        }
        if sessions != before { saveLocked(); notify() }
    }

    /// Which agent runs in each window: the pane's process tree searched for
    /// a known agent binary; nil when `ps` failed. The pane's foreground command name is no good —
    /// Claude's native build runs as `…/claude/versions/2.1.3`.
    static func runningAgents(in windows: [Tmux.Window]) -> [Int: String]? {
        let r = HostProcess.run(executable: "/bin/ps", args: ["-A", "-o", "pid=,ppid=,args="],
                                env: ["PATH": "/usr/bin:/bin"], timeout: 5)
        guard r.status == 0 else { return nil }
        var children: [Int32: [Int32]] = [:]
        var argsOf: [Int32: String] = [:]
        for line in r.stdout.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard parts.count >= 2, let pid = Int32(parts[0]), let ppid = Int32(parts[1]) else { continue }
            children[ppid, default: []].append(pid)
            argsOf[pid] = parts.count > 2 ? String(parts[2]) : ""
        }
        var out: [Int: String] = [:]
        for w in windows where w.panePID > 0 {
            var stack = [w.panePID]
            var seen = Set<Int32>()
            search: while let pid = stack.popLast() {
                guard seen.insert(pid).inserted else { continue }
                if pid != w.panePID, let tool = AgentProgram.tool(argsOf[pid] ?? "") {
                    out[w.index] = tool
                    break search
                }
                stack += children[pid] ?? []
            }
        }
        return out
    }

    /// Whether an agent holds a terminal's foreground: a process in its
    /// foreground group (tpgid == pgid) runs one. An agent elsewhere in the
    /// window (suspended, backgrounded) doesn't count: the shell reads then.
    static func front(tty: String) -> TypingFront {
        guard tty.hasPrefix("/dev/") else { return .unknown }
        let r = HostProcess.run(executable: "/bin/ps", args: ["-A", "-o", "tty=", "-o", "tpgid=", "-o", "pgid=", "-o", "args="],
                                env: ["PATH": "/usr/bin:/bin"], timeout: 5)
        guard r.status == 0 else { return .unknown }
        return ForegroundGroup.agent(ps: r.stdout, tty: String(tty.dropFirst("/dev/".count))) != nil ? .agent : .other
    }

    /// A picker on screen ("Enter to confirm", Claude's trust dialog).
    static func waitsOnUser(_ idx: Int) -> Bool {
        let screen = Tmux.run(["capture-pane", "-p", "-J", "-t", "\(Tmux.session):\(idx)"], timeout: 3).out
        return screen.contains("Enter to confirm") || screen.contains("trust this folder")
            || screen.contains("trust this workspace")
    }

    static func defaultTitle(tool: String, cwd: String) -> String {
        let name = tool.prefix(1).uppercased() + tool.dropFirst()
        let folder = (cwd as NSString).lastPathComponent
        return folder.isEmpty ? name : "\(name) in \(folder)"
    }

    // MARK: Commands

    struct StartRequest {
        var tool: String
        var cwd: String
        var cloneURL: String?
        var message: String?
        var attachments: [[String: Any]] = []
        /// More arguments for the agent (the terminal launcher's own).
        var extraArgs: [String] = []
    }

    /// The refusal for an agent this Mac doesn't have, else nil.
    static func notInstalled(_ tool: String) -> HostError? {
        guard AgentInstaller.isKnownMissing(tool) else { return nil }
        let name = AgentSpec.spec(tool)?.name ?? tool
        return .bad(EmbeddedHost.isEmbedded
            ? "\(name) isn't installed on this Mac yet. Install it from “Manage Agents…” on This Mac in Bromure."
            : "\(name) isn't installed on this Mac. Install it from Manage Agents… in the Bromure Sidecar menu.")
    }

    /// Start an agent in a new window; its session id and window index.
    func start(_ req: StartRequest) -> Result<(id: UUID, window: Int), HostError> {
        guard Self.tools.contains(req.tool) else { return .failure(.bad("unknown agent \(req.tool)")) }
        if let missing = Self.notInstalled(req.tool) { return .failure(missing) }
        let dir = Self.expand(req.cwd)
        var isDir: ObjCBool = false
        let clone = req.cloneURL.flatMap { $0.isEmpty ? nil : $0 }
        if clone == nil {
            guard FileManager.default.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else {
                return .failure(.bad("No folder \(dir) on this Mac"))
            }
        } else {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        }
        let message: String
        switch Self.stage(req.attachments) {
        case .success(let staged): message = Self.withFiles(req.message ?? "", staged)
        case .failure(let e): return .failure(e)
        }
        let id = UUID()
        let title = Self.title(for: message, tool: req.tool, cwd: dir)
        let line: String
        switch Self.launchLine(tool: req.tool, message: message.isEmpty ? nil : message,
                               resume: nil, cloneURL: clone, extraArgs: req.extraArgs) {
        case .success(let l): line = l
        case .failure(let e): return .failure(e)
        }
        guard let idx = Tmux.newWindow(cwd: dir, name: req.tool, command: line,
                                       options: ["@display": title, "@bromure_session": id.uuidString])
        else { return .failure(.failed("Couldn't open a tmux window")) }
        var s = HostSession(id: id, profileID: hostID, tool: req.tool, title: title,
                            cwd: dir, createdAt: Date())
        s.cloneURL = clone
        s.openingMessage = req.message
        s.windowIndex = idx
        s.launchingSince = Date()
        s.launchDisplay = title
        add(s)
        AgentHostLog.log("sessions: started \(req.tool) \(id) in window \(idx) (\(dir))")
        return .success((id, idx))
    }

    /// A session verb (`POST /agent-sessions/<id>/<action>`).
    func command(_ id: UUID, _ action: String, _ body: [String: Any]) -> Result<[String: Any], HostError> {
        guard let s = session(id) else { return .failure(.notFound("unknown session")) }
        let live = s.windowIndex
        func text(_ key: String) -> String {
            ((body[key] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        switch action {
        case "resume": return resumeCommand(id, body)
        case "send": return sendCommand(id, body["text"] as? String)
        case "send-status": return ops.status(id, op: body["op"] as? String)
        case "keys":
            let keys = (body["keys"] as? [String]) ?? []
            guard let live, !keys.isEmpty, keys.count <= 12 else { return .failure(.bad("keys required on a live session")) }
            guard Tmux.sendKeys(live, keys) else { return .failure(.failed("The session's tab didn't take the keys.")) }
        case "close":
            closeTab(s) { if $0.endedAt == nil { $0.endedAt = Date() } }
        case "archive":
            closeTab(s) {
                if $0.endedAt == nil { $0.endedAt = Date() }
                $0.archivedAt = Date()
            }
        case "unarchive":
            update(id) { $0.archivedAt = nil }
        case "delete":
            closeTab(s) { $0.deletedAt = Date() }
        case "forget":
            if let live { Tmux.killWindow(live) }
            queue.sync {
                sessions.removeAll { $0.id == id }
                saveLocked()
            }
            notify()
        case "rename":
            let t = text("title")
            guard !t.isEmpty else { return .failure(.bad("title required")) }
            // The tab is known by this name from now on: a client checks
            // `launchDisplay` against the tab's `@display` before it types
            // (PaneTypeGuard) — left at the old name, every chat send to a
            // renamed session was refused as another's tab.
            update(id) { $0.title = t; $0.userTitled = true; $0.launchDisplay = t }
            if let live { Tmux.setWindowOption(live, "@display", t) }
        case "worktree":
            // {name, tool?, message?, initGit?, base?}: a new session on a
            // branch of this one's folder.
            var name = text("name")
            if name.isEmpty {
                // No name: after the message's first words.
                let words = ((body["message"] as? String) ?? "").split(whereSeparator: \.isWhitespace).prefix(6)
                name = words.isEmpty ? "branch" : words.joined(separator: " ")
            }
            return startWorktree(from: s, name: name, tool: (body["tool"] as? String) ?? s.tool,
                                 message: body["message"] as? String,
                                 initGit: body["initGit"] as? Bool ?? false, base: body["base"] as? String)
                .map { ["ok": true, "id": $0.id.uuidString, "window": $0.window] }
        case "branch-request", "branch-merge", "branch-decline", "branch-pr", "branch-discard", "branch-keep":
            return branchCommand(s, action, body)
        case "review":
            return reviewCommand(id, body)
        case "signin":
            // The agent's account sign-in, headless (see AgentLogin).
            return AgentLogin.shared.start(s.tool)
        case "signin-state":
            return .success(AgentLogin.shared.state(s.tool))
        case "signin-code":
            return AgentLogin.shared.submit(s.tool, code: body["code"] as? String ?? "")
        case "signin-cancel":
            AgentLogin.shared.cancel(s.tool)
            return .success(AgentLogin.shared.state(s.tool))
        case "restart":
            // After a sign-in: the agent again, on the new credential — its
            // own conversation when it had one, else its opening message.
            // {ifIdle}: only an agent whose hooks say it's at rest, on the
            // conversation they name (an agent update).
            launchLock.lock(); defer { launchLock.unlock() }
            let transcript = s.agentTranscriptID.flatMap { $0.isEmpty ? nil : $0 }
            if body["ifIdle"] as? Bool == true {
                let w = Tmux.listWindows()?.first { $0.index == live && $0.sessionID == s.id.uuidString }
                guard transcript != nil, w?.status == "done" else { return .failure(.busy("The agent isn't idle.")) }
            }
            if let live { Tmux.killWindow(live) }
            if case .failure(let e) = openTab(s, message: transcript == nil ? s.openingMessage : nil, resume: transcript) {
                return .failure(e)
            }
        case "delegation-link":
            update(id) {
                $0.parentSessionID = (body["parentSessionID"] as? String).flatMap(UUID.init(uuidString:))
                $0.delegationID = (body["delegationID"] as? String).flatMap(UUID.init(uuidString:))
            }
        case "nickname":
            let n = text("nickname").trimmingCharacters(in: CharacterSet(charactersIn: "@"))
            update(id) { $0.nickname = n.isEmpty ? nil : n }
        default:
            return .failure(.notSupported("\(action) isn't available on a native machine"))
        }
        return .success(["ok": true])
    }

    /// Kill the session's tab and record what became of it.
    func closeTab(_ s: HostSession, _ change: (inout HostSession) -> Void) {
        if let w = s.windowIndex { Tmux.killWindow(w) }
        update(s.id) {
            $0.windowIndex = nil
            $0.launchingSince = nil
            $0.agentAlive = false
            change(&$0)
        }
    }

    /// The review window's comments (Bromure AC's verbs): add / remove /
    /// viewed, and send — the drafts go to the agent as one message.
    private func reviewCommand(_ id: UUID, _ body: [String: Any]) -> Result<[String: Any], HostError> {
        switch body["op"] as? String {
        case "add":
            let text = ((body["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return .failure(.bad("text required")) }
            let comment = ReviewComment(id: UUID(), text: text, file: body["file"] as? String,
                                        line: body["line"] as? Int, createdAt: Date(), sentAt: nil)
            update(id) { $0.reviewComments = ($0.reviewComments ?? []) + [comment] }
        case "remove":
            guard let cid = (body["comment"] as? String).flatMap(UUID.init(uuidString:)) else {
                return .failure(.bad("comment required"))
            }
            update(id) {
                $0.reviewComments?.removeAll { $0.id == cid }
                if $0.reviewComments?.isEmpty == true { $0.reviewComments = nil }
            }
        case "viewed":
            guard let path = body["path"] as? String else { return .failure(.bad("path required")) }
            update(id) {
                var v = $0.reviewViewed ?? [:]
                v[path] = body["fingerprint"] as? String
                $0.reviewViewed = v.isEmpty ? nil : v
            }
        case "send":
            return reviewSend(id)
        default:
            return .failure(.bad("op must be add, remove, viewed or send"))
        }
        return .success(["ok": true])
    }

    /// A client read the session up to `seen` replies (`POST …/read`).
    func markRead(_ id: UUID, seen: Int) -> Result<[String: Any], HostError> {
        let changed: Bool? = queue.sync {
            guard let i = sessions.firstIndex(where: { $0.id == id }) else { return nil }
            let upTo = Self.readUpTo(read: sessions[i].readReplies, seen: seen, replies: sessions[i].replies)
            guard upTo != sessions[i].readReplies else { return false }
            sessions[i].readReplies = upTo
            saveLocked()
            return true
        }
        guard let changed else { return .failure(.notFound("unknown session")) }
        if changed { notify() }
        return .success(["ok": true])
    }

    /// The session's transcript (Claude's JSONL): the path its hook reported,
    /// else the newest one in the folder's project directory.
    /// `exact`: only the conversation the session's own hooks named (its
    /// transcript path, or its Claude session id) -- never the folder's
    /// newest, which may be another conversation (an automation run's
    /// archive takes nothing rather than someone else's).
    func transcript(_ id: UUID, exact: Bool = false) -> Data? {
        guard let s = session(id) else { return nil }
        let path = TranscriptFile.pick(hookPath: s.transcriptPath, agentID: s.agentTranscriptID,
                                       cwd: s.cwd, home: NSHomeDirectory(), tool: s.tool, exact: exact)
        guard let path, let h = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? h.close() }
        // The tail, like bromure-ac's host-held history (24 MB).
        let cap: UInt64 = 24 << 20
        let size = (try? h.seekToEnd()) ?? 0
        try? h.seek(toOffset: size > cap ? size - cap : 0)
        return try? h.readToEnd()
    }

    /// A session just started.
    func add(_ s: HostSession) {
        queue.sync {
            sessions.append(s)
            saveLocked()
            lastRefresh = .distantPast
        }
        notify()
    }

    /// Every session, as last read (no look at tmux).
    var known: [HostSession] { queue.sync { sessions } }

    /// Change a session's stored record, field by field: a copy written back
    /// whole undid what a refresh or another request changed meanwhile.
    func update(_ id: UUID, _ change: (inout HostSession) -> Void) {
        queue.sync {
            guard let i = sessions.firstIndex(where: { $0.id == id }) else { return }
            let before = sessions[i]
            change(&sessions[i])
            if sessions[i] != before { saveLocked() }
            lastRefresh = .distantPast
        }
        notify()
    }

    /// Bromure AC's AgentSessionEngine.reviewMessage, word for word.
    static func reviewMessage(_ comments: [ReviewComment]) -> String {
        var lines = [comments.count == 1
            ? "A review comment on your changes — address it, then reply briefly with what you changed:"
            : "Review comments on your changes — address each one, then reply briefly with what you changed:"]
        lines.append("")
        for (i, c) in comments.enumerated() {
            let at: String
            switch (c.file, c.line) {
            case let (f?, l?): at = "`\(f)` line \(l): "
            case let (f?, nil): at = "`\(f)`: "
            default: at = ""
            }
            lines.append("\(i + 1). \(at)\(c.text)")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: Persistence

    private func saveLocked() {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        do { try file.save(enc.encode(sessions)) } catch {
            AgentHostLog.log("sessions: couldn't save the sessions: \(error.localizedDescription)")
        }
    }

    private func notify() {
        DispatchQueue.main.async { NotificationCenter.default.post(name: Self.didChange, object: nil) }
    }
}
