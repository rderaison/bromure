import Foundation

// MARK: - Agent session engine (macOS)
//
// Starts, resumes and closes agent sessions on the workspaces' VMs. The user
// never sees any of this: "start" boots the workspace when it's asleep,
// clones a repository when asked, and opens an interactive agent tab in the
// chosen folder through the guest's `agent-tab` action; "resume" reopens the
// agent's last conversation in the same folder (in the old tab when it's
// still there, else in a fresh one).

extension Profile.Tool {
    /// CLI flags that reopen the agent's most recent conversation in the
    /// current folder. Empty = the tool has no resume mode we know of; a
    /// plain relaunch starts fresh there.
    var resumeFlags: String {
        switch self {
        case .claude: return "--continue"
        case .codex:  return "resume --last"
        case .kimi:   return "-c"
        case .omp:    return "--continue"
        case .grok:   return "-c"
        case .hermes: return "-c"
        // `muse resume --last`: its root flags may follow the subcommand.
        case .muse:   return "resume --last"
        }
    }
}

@MainActor
final class AgentSessionEngine {
    weak var delegate: (any AgentSessionHost)?
    let store: AgentSessionStore

    private var pendingBoots: Set<UUID> = []
    private static let bootTimeout: TimeInterval = 180
    private static let bootPollInterval: UInt64 = 3_000_000_000

    init(store: AgentSessionStore, delegate: (any AgentSessionHost)?) {
        self.store = store
        self.delegate = delegate
        // A session that leaves the store takes its transcript copy along.
        store.onRemove = { [weak self] id in
            self?.transcripts.remove(id)
            TranscriptSearchIndex.shared.forget(id)   // its saved copy of the conversation too
        }
        // A new agent run in an ended session's tab became a session of its
        // own: the window showing the old one follows the run.
        store.onSucceeded = { [weak self] old, new in
            self?.delegate?.followSucceededSession(old: old, new: new)
        }
        // A merge that was being followed when the app quit.
        DispatchQueue.main.async { [weak self] in self?.resumeMergeWatches() }
    }

    // Worktree sessions (SessionBranches.swift).
    var branchProbing: Set<UUID> = []
    var branchProbeAt: [UUID: Date] = [:]
    var mergeWatching: Set<UUID> = []
    /// A merged session's pending checkout removal (scheduleCheckoutCleanup).
    struct CheckoutCleanup { let token: UUID; var removing = false }
    var checkoutCleanups: [UUID: CheckoutCleanup] = [:]
    /// Sessions to `git init` their folder for before branching.
    var initGitBeforeBranching: Set<UUID> = []
    /// Branch sessions asked to start from another branch than the
    /// folder's current one: session → base branch (read once at launch).
    var worktreeBase: [UUID: String] = [:]

    /// The platform-neutral request lives with the model (AgentSessions.swift)
    /// so the shared new-session screen can build one on every platform.
    typealias NewSessionRequest = AgentSessionRequest

    /// Create the session record and launch it. The record is on screen
    /// immediately (the chat surface with the opening message); the tab
    /// binds to it as soon as the workspace reports it.
    /// `remotely`: a fat client asked (over the control socket) — the boot
    /// this may need routes its decision prompts to that client.
    @discardableResult
    func start(_ req: NewSessionRequest, remotely: Bool = false) -> UUID {
        let message = req.openingMessage?.trimmingCharacters(in: .whitespacesAndNewlines)
        var cwd = req.cwd.trimmingCharacters(in: .whitespaces)
        // No folder named: every session gets a fresh one of its own in the
        // home, named after the title when there is one (a delegate's brief
        // opens with boilerplate), else the message — never the shared home
        // itself.
        if cwd.isEmpty || cwd == "~" || cwd == "~/" {
            let named = req.title?.trimmingCharacters(in: .whitespaces).nonEmpty
            // Two blank sessions in the same minute got the same folder
            // ("claude-260928-1830"): one chat then read the other's
            // transcript (a fresh agent isn't pinned to its own until its
            // first prompt), and a wake-up's --continue resumed it for real.
            let base = "~/" + Self.syntheticFolderName(message: named ?? message, tool: req.tool)
            let taken = Set(store.sessions.filter { $0.profileID == req.profileID && !$0.isDeleted }.map(\.cwd))
            cwd = base
            var n = 2
            while taken.contains(cwd) { cwd = "\(base)-\(n)"; n += 1 }
        }
        let title = req.title?.trimmingCharacters(in: .whitespaces).nonEmpty
            ?? (message?.nonEmpty).map(AgentSession.title(fromMessage:))
            ?? AgentSession.defaultTitle(tool: req.tool, cwd: cwd)
        var s = AgentSession(profileID: req.profileID, tool: req.tool, title: title,
                             cwd: cwd, cloneURL: req.cloneURL?.nonEmpty,
                             openingMessage: message?.nonEmpty)
        s.role = req.role
        s.roomID = req.roomID
        s.instructions = req.instructions?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
        s.launchingSince = Date()
        store.upsert(s)
        BACDebug.log("sessions", "start “\(title)” (\(req.tool.rawValue) in \(cwd))"
                     + (s.instructions == nil ? "" : " with instructions"))
        // Grok, Hermes and Muse Code have no way to take them for an
        // interactive session (no system-prompt flag: `instructionFlags`):
        // they open its first message instead (the session's own message
        // stays clean).
        var prompt = message ?? ""
        if [.grok, .hermes, .muse].contains(req.tool), let text = s.instructions {
            prompt = Self.openingWithInstructions(text, message: prompt)
        }
        launch(s.id, prompt: prompt, flags: "", attachments: req.attachments, remotely: remotely)
        return s.id
    }

    /// Stage the files dropped on the new-session composer in the machine
    /// (same folder and naming as a drop in the chat, so the chat shows their
    /// thumbnails), and give back their guest paths. Best effort: a file that
    /// fails to land is left out — named in `failed` — the rest still reach
    /// the agent.
    struct StagedFiles: Equatable { var paths: [String] = []; var failed: [String] = [] }
    private func stageAttachments(_ files: [DroppedFile], sessionID: UUID,
                                  profileID: UUID, delegate: any AgentSessionHost) async -> StagedFiles {
        guard !files.isEmpty else { return StagedFiles() }
        let staged = await Self.stage(files) { op, timeout in
            try await delegate.guestFileOp(profileID: profileID, op: op, timeout: timeout)
        }
        BACDebug.log("sessions", "staged \(staged.paths.count)/\(files.count) attachment(s) for \(sessionID)")
        return staged
    }

    /// Copy `files` into the machine's drop folder (`GuestDrop`) through
    /// `fileOp` (a guest file-service op, with its timeout): their guest
    /// paths, and the names of those that didn't land. A coding task's
    /// launch stages its attached files the same way.
    static func stage(_ files: [DroppedFile],
                      fileOp: @escaping ([String: Any], Int) async throws -> [String: Any]) async -> StagedFiles {
        guard !files.isEmpty else { return StagedFiles() }
        func op(_ dict: [String: Any]) async -> Bool {
            (try? await fileOp(dict, 60)) != nil
        }
        guard await op(["op": "mkdir", "path": GuestDrop.baseDir]) else {
            return StagedFiles(failed: files.map(\.name))
        }
        let stamp = GuestDrop.stamp()
        var paths: [String] = []
        var failed: [String] = []
        for (i, f) in files.enumerated() {
            let path = GuestDrop.path(index: i, name: "\(stamp)_\(f.name)")
            do {
                try await FolderUpload.land(f, at: path) { try await fileOp($0, FolderUpload.seconds(for: $0)) }
            } catch {
                BACDebug.log("sessions", "attachment \(f.name) failed: \(error)")
                failed.append(f.name)
                continue
            }
            if f.isImage { DropImageStore.store(f.data, for: path) }
            paths.append(path)
        }
        return StagedFiles(paths: paths, failed: failed)
    }

    /// The message the agent gets: the words, the staged files' paths, and
    /// — when some didn't land — which, so neither the agent nor the user
    /// (it's in the chat) takes the text for the whole delivery. nil: nothing
    /// to say. A failed file's name is the dropped item's own (not
    /// `GuestDrop.safeName`d like a path): its control characters are
    /// written out, so none reaches the agent's tab — or a shell's, on an
    /// in-place relaunch — as a key.
    static func message(_ text: String?, with staged: StagedFiles) -> String? {
        var parts = [text ?? ""] + staged.paths
        if !staged.failed.isEmpty {
            let names = staged.failed.map { CodingTaskEngine.visibleControls($0, keepNewlines: false) }
            parts.append("[Not delivered — couldn't be copied into the machine: "
                         + names.joined(separator: ", ") + "]")
        }
        return parts.filter { !$0.isEmpty }.joined(separator: " ").nonEmpty
    }

    /// A new session in a git worktree branched off `parentID`'s folder at
    /// its current commit: the record is on screen at once (launching), the
    /// guest's worktree-create makes the branch + checkout and opens the
    /// agent's tab, and the binder takes the worktree's path and branch
    /// from that tab. nil when the parent has no folder to branch.
    @discardableResult
    func startWorktree(from parentID: UUID, name: String, tool: Profile.Tool,
                       message: String?, initGit: Bool = false, base: String? = nil,
                       remotely: Bool = false) -> UUID? {
        guard let parent = store.session(parentID), SessionHome.hasFolder(parent) else { return nil }
        let message = message?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
        // No name: the message says what it's for.
        let title = name.trimmingCharacters(in: .whitespaces).nonEmpty
            ?? message.map { AgentSession.title(fromMessage: $0) }?.nonEmpty
            ?? String(format: NSLocalizedString("Worktree of %@", comment: "session title"), parent.title)
        var s = AgentSession(profileID: parent.profileID, tool: tool, title: title,
                             cwd: parent.cwd, openingMessage: message)
        s.worktreeOf = parentID
        s.userTitled = true          // the worktree's name is the session's name
        s.launchingSince = Date()
        store.upsert(s)
        if initGit { initGitBeforeBranching.insert(s.id) }
        if let base, !base.isEmpty { worktreeBase[s.id] = base }
        BACDebug.log("sessions", "start worktree “\(title)” off “\(parent.title)” (\(tool.rawValue))")
        launch(s.id, prompt: message ?? "", flags: "", worktreeSlug: Self.worktreeSlug(title),
               remotely: remotely)
        return s.id
    }

    /// A filesystem/branch-safe slug from a free-form name — the same rule
    /// the kanban's worktrees use.
    static func worktreeSlug(_ name: String) -> String { AgentSession.worktreeSlug(name) }

    /// "shell-command-1003-1204": the gist of the message — at most two
    /// words, filler and verbs like "run"/"please"/"this" dropped — plus the
    /// date, so folders stay short, never collide (the caller numbers a
    /// repeat) and still read at a glance. The agent's name when the message
    /// says nothing — or nothing in ASCII: the name is ASCII only (accents
    /// folded, other scripts dropped), since the agents' stores mangle the
    /// rest (Kimi's session bucket for "~/请用…-1004-2143" is
    /// "wd_1004-2143_…", and the transcript was never found).
    static func syntheticFolderName(message: String?, tool: Profile.Tool, now: Date = Date()) -> String {
        let words = AgentSession.asciiFolded(message ?? "").lowercased()
            .split(whereSeparator: { !($0.isASCII && ($0.isLetter || $0.isNumber)) })
            .map(String.init)
            .filter { $0.count > 1 && !folderNameFiller.contains($0) && !$0.allSatisfy(\.isNumber) }
        var slug = ""
        for w in words.prefix(2) {
            let next = slug.isEmpty ? w : slug + "-" + w
            if next.count > 20 { break }
            slug = next
        }
        if slug.isEmpty { slug = tool.rawValue }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MMdd-HHmm"
        return slug + "-" + f.string(from: now)
    }

    /// Words that never name what a session is about.
    static let folderNameFiller: Set<String> = [
        "a", "an", "the", "this", "that", "these", "those", "to", "of", "for", "in", "on", "at", "by",
        "with", "and", "or", "but", "from", "into", "about", "as", "is", "are", "be", "it", "its",
        "please", "pls", "can", "could", "would", "will", "you", "your", "me", "my", "i", "we", "our",
        "us", "let", "lets", "just", "now", "then", "some", "any", "all", "so", "do", "does", "did",
        "run", "make", "create", "write", "help", "want", "need", "use", "using", "try", "go", "get",
        "hi", "hello", "hey", "exact", "exactly", "following", "here", "there", "what", "how", "why",
    ]

    /// Reopen the agent's last conversation: in its tab when the tab is
    /// still there (a nudge if the agent is alive, the resume command if it
    /// exited), else a fresh tab in the same folder with the resume flags.
    /// Reopen the agent's last conversation — and say `message`, when there
    /// is one, the moment the agent can hear it: right away if it's alive,
    /// else once the relaunch has it running.
    /// `remotely`: a fat client asked — see `start`.
    /// `attachments`: files dropped or pasted on its composer while it was
    /// asleep — staged in the machine once it's up, and sent as paths with
    /// the message (as a drop in the live chat sends them).
    /// Returns why it was turned away on the spot (nothing started, the
    /// message and files not taken — a caller must not acknowledge them);
    /// nil when it's under way.
    @discardableResult
    func resume(_ id: UUID, message: String? = nil, attachments: [DroppedFile] = [],
                quietly: Bool = false, remotely: Bool = false) -> String? {
        guard let s = store.session(id) else { return "unknown session" }
        // Just merged, its checkout about to go: that's called off — or,
        // once the removal is running, the resume waits for it.
        if let busy = cancelCheckoutCleanup(id) {
            store.mutate(id) { $0.lastError = busy }
            return busy
        }
        // Its workspace was deleted: nothing to wake. It stays archived
        // (a resume used to clear that first, and a failed boot left it
        // un-archived — back in every peer's list).
        if refuseGoneWorkspace(s) { return store.session(id)?.lastError ?? "workspace deleted" }
        if s.folderMissing == true {
            let why = NSLocalizedString("The folder no longer exists on the machine.", comment: "session resume")
            store.mutate(id) { $0.lastError = why }
            return why
        }
        guard let delegate else { return "no workspace host" }
        var typed = message?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
        var attachments = attachments
        // What an earlier try couldn't deliver, files and all, goes first.
        if let left = undelivered.removeValue(forKey: id) {
            typed = [left.text, typed].compactMap { $0 }.joined(separator: "\n\n").nonEmpty
            attachments = left.attachments + attachments
        }
        var message = typed
        // Memory saver's wake, from wherever the message came (the composer,
        // the API, a delegation): in its chat from the first frame.
        if let typed, SessionHome.isQuiet(s) { SessionHome.quietEcho[id] = typed }
        // Picking it back up is what brings an archived conversation back.
        // And it is under way from this moment: while the machine wakes (a
        // fresh boot, often) the session reads "Waking up…" over its
        // conversation — not "Finished" because the boot dropped its tab
        // (see `AgentSessionStore.checkBoot`), not a bare launch screen.
        let wasLaunching = s.isLaunching
        store.mutate(id) {
            $0.lastError = nil; $0.archivedAt = nil; $0.providerError = nil
            if $0.launchingSince == nil { $0.launchingSince = Date(); $0.launchBaselineIndex = nil; $0.launchBaselineWindowID = nil }
        }
        BACDebug.log("sessions", "resume “\(s.title)”\(message == nil ? "" : " with a message")")
        // Turned away for lack of memory before it ever started: this is that
        // start again, opening message, attachments and all — a resume has no
        // conversation to pick up, and would lose them.
        if let refused = refusedLaunches.removeValue(forKey: id) {
            let opening = [refused.prompt, message ?? ""].filter { !$0.isEmpty }.joined(separator: "\n\n")
            launch(id, prompt: opening, flags: refused.flags, worktreeSlug: refused.worktreeSlug,
                   attachments: refused.attachments + attachments, remotely: remotely)
            return nil
        }
        /// The resume didn't open a tab of its own (the agent was there, or
        /// it was relaunched in its tab): no launch to wait for.
        func settled() {
            guard !wasLaunching else { return }
            store.mutate(id) { if $0.launchBaselineIndex == nil { $0.launchingSince = nil } }
        }
        Task { [weak self, typed, attachments] in
            guard let self else { return }
            guard await self.ensureUp(s.profileID, quietly: quietly, remotely: remotely) else {
                // What the user said is kept: on the session's strip, typed
                // once it's up; with files, for the next try.
                SessionHome.quietEcho[id] = nil
                if !attachments.isEmpty {
                    self.undelivered[id] = (typed, attachments)
                } else if let typed {
                    self.holdForAgent(id, typed, target: nil, window: nil)
                }
                self.store.mutate(id) {
                    $0.lastError = NSLocalizedString("The workspace did not start in time", comment: "session resume")
                    if !wasLaunching { $0.launchingSince = nil; $0.launchBaselineIndex = nil; $0.launchBaselineWindowID = nil }
                }
                return
            }
            // Its files, now that the machine is up: their paths ride with
            // the message — and a quiet (Memory saver) wake's chat shows the
            // message as it was sent, paths and all.
            var message = message
            if !attachments.isEmpty {
                let staged = await self.stageAttachments(attachments, sessionID: id,
                                                         profileID: s.profileID, delegate: delegate)
                message = Self.message(typed, with: staged)
            }
            if let message, SessionHome.isQuiet(self.store.session(id) ?? s) {
                SessionHome.quietEcho[id] = message
            }
            if let w = s.windowIndex, let tab = delegate.tabsModel(for: s.profileID)?.tabs
                .first(where: { $0.index == w }) {
                // Alive or not? A probe's verdict when there is one; before
                // the first probe (the app just launched) ask the guest now —
                // typing a relaunch command into a LIVE agent would send it
                // as a message.
                let alive: Bool
                if let known = s.agentAlive {
                    alive = known
                } else {
                    alive = await self.probeAlive(profileID: s.profileID, window: w)
                        ?? SessionHome.agentRunning(s, in: tab)
                }
                // The probe may just have found the binding stale (the tab
                // went with an earlier boot): that index is somebody else's
                // now — open a fresh tab instead of typing into it.
                if self.store.session(id)?.windowIndex != w {
                    self.relaunchInFreshTab(id, s, message: message)
                    return
                }
                settled()
                // A long one doesn't fit a command line.
                let inlineMessage = (s.tool == .claude || s.tool == .omp)
                    && !(message.map(PaneTypeGuard.needsStaging) ?? false)
                if alive {
                    // Alive: the conversation is simply back on stage. Only
                    // something the user actually said gets typed — through
                    // the session's guarded queue, held until the agent is
                    // idle (typed straight in, it landed during omp's own
                    // retry of an error and was lost — S3-3).
                    if let message {
                        let target = Self.paneTarget(self.store.session(id) ?? s) ?? .index(w)
                        self.holdForAgent(id, message, target: target, window: w)
                    }
                } else {
                    // Starting it again costs what any new agent does. What
                    // the user just said stays for their next try.
                    let message = message ?? self.refusedMessages.removeValue(forKey: id)
                    if let refusal = self.memoryRefusal(for: s) {
                        if let message { self.refusedMessages[id] = message }
                        self.store.mutate(id) { $0.lastError = refusal }
                        return
                    }
                    // The agent exited, its shell is still there: relaunch
                    // in place so the conversation history is right at hand.
                    // Codex without a known conversation: its exit line names
                    // it ("codex resume <uuid>") — read it off the tab.
                    // Grok's names its own the same way ("grok --resume <id>").
                    if s.tool == .codex || s.tool == .grok || s.tool == .omp,
                       s.agentTranscriptID.map(Self.isTranscriptID) != true,
                       let screen = try? await delegate.guestExec(
                           profileID: s.profileID,
                           command: "tmux capture-pane -p -J -S -300 -t bromure:\(w) 2>/dev/null; true",
                           timeout: 8),
                       let tid = s.tool == .codex ? Self.codexResumeID(inScreen: screen)
                                : s.tool == .grok ? Self.grokResumeID(inScreen: screen)
                                                  : Self.ompResumeID(inScreen: screen),
                       !self.store.conversationsClaimed(tool: s.tool, profileID: s.profileID, besides: id)
                           .contains(tid.lowercased()) {
                        self.store.setTranscriptID(id, tid)
                    }
                    let s = self.store.session(id) ?? s
                    let resume = Self.resumeFlags(for: s, sharedFolder: sharesFolder(s))
                    self.noteKimiRun(id, flags: resume)
                    let words: [String] = [s.tool.rawValue, resume, self.roleFlags(for: s)]
                    var cmd = words.filter { !$0.isEmpty }.joined(separator: " ")
                    // Claude and Oh My Pi take the message on the command
                    // line: typing it once the agent "looks alive" raced the
                    // resumed conversation loading — text typed before its
                    // input box is up is lost.
                    if let message, inlineMessage {
                        cmd += " '" + message.replacingOccurrences(of: "'", with: "'\\''") + "'"
                    }
                    // The Switchboard's brief is rewritten on every launch —
                    // an in-place relaunch too, so an app update reaches it.
                    if s.isSwitchboard {
                        _ = try? await delegate.guestExec(
                            profileID: s.profileID,
                            command: SwitchboardLaunch.briefCommand(
                                guestFolder: SessionHome.guestPath(s.cwd),
                                roomName: delegate.agentRoomStore.room(s.roomID)?.name,
                                token: SwitchboardToken.token(for: s.id)),
                            timeout: 15)
                    }
                    // Ours, from this moment: the agent process the probe is
                    // about to see start in this tab is this session's own
                    // restart, not a stranger's new run to hand the tab to
                    // (stamped after typing, a probe in between made a new
                    // session of it — titled after this one's first message).
                    self.store.mutate(id) { $0.resumedAt = Date() }
                    // Into the session's own window, and only while its shell
                    // (not an agent, which would take it as a message) is up.
                    let target = Self.paneTarget(self.store.session(id) ?? s, foreground: .shell)
                        ?? .index(w, foreground: .shell)
                    let answer = try? await delegate.guestExec(
                        profileID: s.profileID,
                        command: CodingTaskEngine.shellLineCommand(target: target, line: cmd),
                        timeout: 15)
                    let out = answer ?? ""
                    if let r = PaneTypeGuard.refusal(in: out) {
                        if r == .agent {
                            // It came back on its own: just the message, if any.
                            BACDebug.log("sessions", "“\(s.title)”: agent is up in tab \(w) — no relaunch")
                            if let message, let t = Self.paneTarget(self.store.session(id) ?? s) {
                                self.holdForAgent(id, message, target: t, window: w)
                            }
                            return
                        }
                        BACDebug.log("sessions", "relaunch of “\(s.title)” in tab \(w) refused (\(r.rawValue)) — fresh tab instead")
                        self.store.unbind(id)
                        self.relaunchInFreshTab(id, s, message: message)
                        return
                    }
                    if !PaneTypeGuard.typed(in: out) {
                        // Not typed, or the answer was lost: the agent being
                        // up tells which. Taken as relaunched, its message
                        // (on that command line) was gone.
                        var up = false
                        if answer == nil {
                            try? await Task.sleep(nanoseconds: 3_000_000_000)
                            up = await self.probeAlive(profileID: s.profileID, window: w) == true
                        }
                        if !up {
                            BACDebug.log("sessions", "relaunch of “\(s.title)” in tab \(w) wasn't typed — fresh tab instead")
                            self.store.unbind(id)
                            self.relaunchInFreshTab(id, s, message: message)
                            return
                        }
                    }
                }
                // A fresh start of the agent in the tab: the "exited" verdict
                // waits until it has been seen running again, and the status
                // the crash left behind (a nonzero exit reads as "needs
                // input") is cleared until the agent reports again.
                tab.agentStatus = .done
                self.store.mutate(id) {
                    $0.endedAt = nil; $0.lastSeenAt = Date()
                    $0.resumedAt = Date(); $0.agentAlive = nil
                    $0.changesSeenAt = nil
                }
                if !alive, !inlineMessage, let message { self.deliverWhenAlive(id, message) }
                return
            }
            self.relaunchInFreshTab(id, s, message: message)
        }
        return nil
    }

    /// Tab gone (or workspace was rebooted): a fresh tab in the same
    /// folder, resuming the last conversation there.
    private func relaunchInFreshTab(_ id: UUID, _ s: AgentSession, message: String?) {
        store.mutate(id) {
            $0.windowIndex = nil
            $0.endedAt = nil
            $0.launchingSince = Date()
            $0.launchBaselineIndex = nil; $0.launchBaselineWindowID = nil
            $0.resumedAt = Date()
            $0.agentAlive = nil
            $0.changesSeenAt = nil
        }
        // Claude and Oh My Pi take the message on the command line next
        // to their resume flag; Codex and Kimi don't, so it's typed once
        // they're up.
        let inline = message != nil && (s.tool == .claude || s.tool == .omp)
        launch(id, prompt: inline ? (message ?? "") : "", flags: Self.resumeFlags(for: s, sharedFolder: sharesFolder(s)), alreadyUp: true)
        if !inline, let message { deliverWhenAlive(id, message) }
    }

    /// The agent sat at its sign-in screen; the host now holds the account
    /// and the workspace env carries the stand-in key. Drop that tab and
    /// start the agent again in a fresh one on the new env: a conversation
    /// that had begun is resumed, one that never started gets its opening
    /// message for real.
    func relaunchAfterSignIn(_ id: UUID) {
        guard let s = store.session(id), let delegate else { return }
        store.mutate(id) { $0.needsSignIn = nil; $0.lastError = nil }
        BACDebug.log("sessions", "relaunch “\(s.title)” after sign-in")
        Task { [weak self] in
            // Codex reads its login from a file the host writes at boot: put
            // the fresh stand-in in before it starts again, or it comes back
            // on the stale one and asks to sign in all over.
            if s.tool == .codex { await delegate.pushCodexAuth(profileID: s.profileID) }
            if s.tool == .claude { await delegate.pushClaudeStandIn(profileID: s.profileID) }
            if let w = s.windowIndex {
                _ = try? await delegate.guestExec(
                    profileID: s.profileID,
                    command: "tmux kill-window -t bromure:\(w) 2>/dev/null; true", timeout: 10)
            }
            guard let self else { return }
            if s.agentSeenAt != nil {
                self.store.mutate(id) { $0.windowIndex = nil }
                self.resume(id)
            } else {
                self.store.mutate(id) {
                    $0.windowIndex = nil; $0.endedAt = nil
                    $0.launchingSince = Date(); $0.launchBaselineIndex = nil; $0.launchBaselineWindowID = nil
                    $0.resumedAt = Date(); $0.agentAlive = nil
                }
                self.launch(id, prompt: s.openingMessage ?? "", flags: "", alreadyUp: true)
            }
        }
    }

    /// Hand `text` to the session's agent as soon as it is seen running (a
    /// relaunch takes a few seconds; a wake-up, a minute) — through the
    /// session's guarded queue, which types it once the agent is idle.
    /// Never dropped: an agent that doesn't come up leaves it on the
    /// session's strip, "Not sent", to send again or edit.
    private func deliverWhenAlive(_ id: UUID, _ text: String) {
        Task { [weak self] in
            let deadline = Date().addingTimeInterval(Self.bootTimeout + 60)
            while Date() < deadline {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self, let s = self.store.session(id) else { return }
                guard let w = s.windowIndex else { continue }
                if await self.probeAlive(profileID: s.profileID, window: w) == true {
                    // Still this session's tab? (The probe may just have
                    // found the binding stale.) Then into ITS window only —
                    // its stamped id and launch name, an agent in front.
                    guard let now = self.store.session(id), now.windowIndex == w,
                          let target = Self.paneTarget(now) else { continue }
                    // Kimi's process is up seconds before its input box is
                    // (it connects its MCP servers first): text typed in
                    // that moment is lost. The beat the guest's own fallback
                    // gives it.
                    if now.tool == .kimi { try? await Task.sleep(nanoseconds: Self.kimiInputSettle) }
                    self.holdForAgent(id, text, target: target, window: w)
                    return
                }
            }
            guard let self, self.store.session(id) != nil else { return }
            BACDebug.log("sessions", "message for session \(id) NOT typed: the agent never came up")
            self.holdForAgent(id, text, target: nil, window: nil, failure: ChatQueueStore.notTypedText)
        }
    }

    /// How long after Kimi's process appears its input box takes to be up.
    static let kimiInputSettle: UInt64 = 4_000_000_000

    /// Put a message for session `id` on its chat queue, held by Bromure:
    /// the session's chat (or, with none on screen, the queue store in the
    /// background) types it — guarded: its window, an agent in front, no
    /// dialog open — once the agent has been idle a moment, never during a
    /// turn or the agent's own retry. Until then it shows on the session's
    /// strip; one that can't be typed stays there, saying why.
    func holdForAgent(_ id: UUID, _ text: String, target: PaneTarget?, window: Int?,
                      failure: String? = nil, queue: ChatQueueStore? = nil) {
        guard let s = store.session(id) else { return }
        let queue = queue ?? .shared
        let key = ChatQueueStore.sessionKey(id)
        let baseline = Self.userTurns(in: transcripts.load(id), agent: s.tool.rawValue)
        var q = QueuedMessage(text: text, held: true, editable: true, baseline: baseline,
                              path: nil, target: target, failure: failure)
        q.sessionID = id
        if let w = window { queue.provideDriver(key, queueDriver(id, profileID: s.profileID, window: w)) }
        queue.update(key) { $0.append(q) }
        BACDebug.log("sessions", "message for “\(s.title)” held until its agent is idle")
    }

    /// User turns in a saved transcript: a queued message is looked for
    /// only among the turns after it. A transcript too big to parse on the
    /// spot counts as "all of them" — the message is then found by the
    /// chat's later checks, never mistaken for an earlier identical turn.
    nonisolated static func userTurns(in data: Data?, agent: String) -> Int {
        guard let data, !data.isEmpty else { return 0 }
        guard data.count <= 2_000_000 else { return Int.max / 4 }
        return AgentTranscript.parse(data, agent: agent).reduce(0) { n, it in
            if case .userText = it.kind { return n + 1 }
            return n
        }
    }

    /// How the queue store reaches session `id`'s agent while no chat
    /// shows it: the tab's status, the guarded type, and only while the
    /// session still holds `window`.
    func queueDriver(_ id: UUID, profileID: UUID, window: Int) -> ChatQueueStore.Driver {
        ChatQueueStore.Driver(
            isWorking: { [weak self] in
                guard let self, self.store.session(id)?.windowIndex == window else { return nil }
                return self.delegate?.chatIsWorking(profileID: profileID, window: window)
            },
            deliver: { [weak self] text, target in
                guard let delegate = self?.delegate else { return .unreachable }
                var t = target
                t.foreground = .agent
                let out = await delegate.typeIntoPane(profileID: profileID, target: t, text: text)
                return ChatQueueStore.Outcome.of(out)
            },
            accepts: { [weak self] q in
                q.sessionID == id && self?.store.session(id)?.windowIndex == window
            })
    }

    /// Where text typed for session `s` may go: its window (by the id the
    /// probe stamped, else its index), still carrying the name we launched
    /// it under, with — by default — an agent in the foreground.
    /// `onMachine`: the session runs on an attached Bromure Sidecar (nil:
    /// ask the machine hub).
    static func paneTarget(_ s: AgentSession, foreground: PaneTarget.Foreground = .agent,
                           onMachine: Bool? = nil) -> PaneTarget? {
        .session(s, foreground: foreground, onMachine: onMachine ?? (MachineLinkHub.shared.name(s.profileID) != nil))
    }

    /// End the session: close its tab (the agent with it). The record stays
    /// under Ended so it can be resumed later.
    func close(_ id: UUID) {
        guard let s = store.session(id), let delegate else { return }
        if let w = s.windowIndex, delegate.tabsModel(for: s.profileID) != nil {
            delegate.requestCloseTab(index: w, profileID: s.profileID)
        }
        store.mutate(id) { $0.windowIndex = nil; $0.endedAt = Date(); $0.launchingSince = nil }
    }

    func rename(_ id: UUID, to title: String) {
        let t = title.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return }
        store.mutate(id) { $0.title = t; $0.userTitled = true }
    }

    /// Put the conversation away: the agent stops (now, if its tab is at
    /// hand; else the moment the workspace shows the tab again — see
    /// `probeLiveness`), the record moves to the Archived fold, readable as
    /// ever. Resume brings it back.
    func archive(_ id: UUID) {
        guard let s = store.session(id) else { return }
        BACDebug.log("sessions", "archive “\(s.title)”")
        if tabClosableNow(s), delegate?.tabsModel(for: s.profileID) != nil { close(id) }
        store.mutate(id) { $0.launchingSince = nil }
        store.setArchived(id, true)
    }

    /// A session whose workspace is gone can't be brought back: kept (or
    /// put) archived, with why. True when it refused.
    @discardableResult
    func refuseGoneWorkspace(_ s: AgentSession) -> Bool {
        guard store.workspaceGone(s.profileID) else { return false }
        BACDebug.log("sessions", "“\(s.title)”: its workspace was deleted — kept archived")
        store.mutate(s.id) { $0.lastError = NSLocalizedString(
            "Its workspace was deleted.", comment: "session resume") }
        store.setArchived(s.id, true)
        return true
    }

    func unarchive(_ id: UUID) {
        guard let s = store.session(id) else { return }
        if refuseGoneWorkspace(s) { return }
        BACDebug.log("sessions", "unarchive “\(s.title)”")
        store.setArchived(id, false)
        // Back from an archived room: the room comes back too (its other
        // sessions stay put away).
        if let rid = s.roomID { delegate?.agentRoomStore.setArchived(rid, false) }
    }

    /// Delete the session. No tab and no launch under way: the record (and
    /// its transcript copy) goes at once. Otherwise it's hidden and marked;
    /// its tab is killed — now, or when the machine wakes and shows it
    /// again (`probeLiveness`) — and the record is purged once the roster
    /// no longer lists the tab, so the dying tab can't be adopted as a
    /// session of its own in the meantime.
    func delete(_ id: UUID) {
        guard let s = store.session(id) else { return }
        BACDebug.log("sessions", "delete “\(s.title)”")
        if s.windowIndex == nil, s.launchingSince == nil {
            store.remove(id)
            return
        }
        store.setDeleted(id)
        if tabClosableNow(s) { killTabIfShown(store.session(id) ?? s) }
    }

    /// Whether a session's tab may be ended by its stored index right now:
    /// only when the liveness probe has seen this agent there (the same bar
    /// a notice is typed at). An index from before a reboot or a machine's
    /// return — a delegate retired the moment its Mac reconnects — may name
    /// somebody else's tab; that one is left to `reapArchived`, which ends a
    /// tab only once the probe proves it's this session's (boot, window id).
    nonisolated static func tabProvenHere(_ s: AgentSession) -> Bool {
        s.windowIndex != nil && s.agentAlive == true
    }

    /// `tabProvenHere`, or a tab bound from the live roster this run and not
    /// stamped yet (the probe is throttled, so Archive right after a launch
    /// lands before it): left to `reapArchived`, that one could never be
    /// proven — no window id is stamped once it's put away — so it was let
    /// go with its agent running, and adopted back as a new session.
    func tabClosableNow(_ s: AgentSession) -> Bool {
        Self.tabProvenHere(s) || store.boundThisRun(s)
    }

    /// Kill a deleted session's tab when its workspace is up — once per
    /// binding; the roster catching up is what ends the record.
    private var killSent: Set<String> = []
    private func killTabIfShown(_ s: AgentSession) {
        guard let w = s.windowIndex, let delegate, delegate.tabsModel(for: s.profileID) != nil else { return }
        let key = "\(s.id.uuidString)#\(w)"
        guard !killSent.contains(key) else { return }
        killSent.insert(key)
        delegate.requestCloseTab(index: w, profileID: s.profileID)
    }

    // MARK: Launch

    /// `worktreeSlug`: branch the folder into a worktree (the guest's
    /// worktree-create) instead of opening the agent in it (agent-tab).
    /// A start turned away for lack of memory, as asked for: what a retry needs.
    private struct RefusedLaunch {
        var prompt: String
        var flags: String
        var worktreeSlug: String?
        var attachments: [DroppedFile]
    }
    private var refusedLaunches: [UUID: RefusedLaunch] = [:]
    /// What the user said to an exited agent that couldn't be restarted.
    private var refusedMessages: [UUID: String] = [:]
    /// A message with files for a machine that didn't come up.
    private var undelivered: [UUID: (text: String?, attachments: [DroppedFile])] = [:]

    /// Why one more agent shouldn't start on `s`'s workspace, in the user's
    /// words; nil if it fits. Only a VM whose guest reported recently can say
    /// no: an attached machine, or one just booted, is let through as before.
    private func memoryRefusal(for s: AgentSession, now: Date = Date()) -> String? {
        let report = delegate?.guestMemoryReport(for: s.profileID)
        if report?.unresponsive == true {
            return NSLocalizedString("This workspace isn't responding", comment: "beautified: the guest has gone silent")
        }
        guard let report, let at = report.at, now.timeIntervalSince(at) < 15 else { return nil }
        let others = store.sessions.filter {
            $0.profileID == s.profileID && $0.id != s.id && !$0.isDeleted && !$0.hasEnded
                && ($0.windowIndex != nil || $0.isLaunching)
        }
        let verdict = MemoryAdmission.decide(
            report.snapshot,
            otherAgents: others.count,
            launchingNow: others.filter { $0.isLaunching }.count)
        return MemoryAdmission.refusal(verdict)
    }

    private func launch(_ id: UUID, prompt: String, flags: String, alreadyUp: Bool = false,
                        worktreeSlug: String? = nil, attachments: [DroppedFile] = [],
                        remotely: Bool = false) {
        noteKimiRun(id, flags: flags)
        Task { [weak self] in
            guard let self, let delegate = self.delegate, let s = self.store.session(id) else { return }
            @MainActor func fail(_ reason: String) {
                self.store.mutate(id) { $0.launchingSince = nil; $0.lastError = reason }
            }
            if !alreadyUp {
                // A delegate's workspace is booted by an agent, not by a
                // click: quietly, with the user's stage left where it is.
                let quietly = self.store.session(id)?.parentSessionID != nil
                guard await self.ensureUp(s.profileID, quietly: quietly, remotely: remotely) else {
                    fail(NSLocalizedString("The workspace did not start in time", comment: "session start"))
                    return
                }
            }
            if let refusal = self.memoryRefusal(for: s) {
                BACDebug.log("sessions", "“\(s.title)” not started: \(refusal)")
                self.refusedLaunches[id] = RefusedLaunch(prompt: prompt, flags: flags, worktreeSlug: worktreeSlug,
                                                         attachments: attachments)
                fail(refusal)
                return
            }
            // Dropped files land in the machine before the agent starts, and
            // ride along as paths — the same shape a drop in the chat sends,
            // so the opening turn shows their thumbnails too.
            var prompt = prompt
            let staged = await self.stageAttachments(attachments, sessionID: id,
                                                     profileID: s.profileID, delegate: delegate)
            if staged != StagedFiles() {
                prompt = Self.message(prompt, with: staged) ?? prompt
                let echoed = prompt
                self.store.mutate(id) { $0.openingMessage = echoed }
            }
            // Kimi takes no opening message on its command line but in its
            // one-shot `--prompt` mode, which exits when the turn ends — the
            // session went "Finished" after one answer. Start it
            // interactively and type the message once it's up (as a resume
            // already does).
            let typeOnceUp = Self.typesOpeningMessage(s.tool) && !prompt.isEmpty ? prompt : nil
            if typeOnceUp != nil { prompt = "" }
            let guestPath = SessionHome.guestPath(s.cwd)
            let q = "'" + guestPath.replacingOccurrences(of: "'", with: "'\\''") + "'"
            if let worktreeSlug {
                // The folder must be a git checkout; say so now rather than
                // waiting for a tab that never comes.
                let top = (try? await delegate.guestExec(
                    profileID: s.profileID,
                    command: "git -C \(q) rev-parse --show-toplevel 2>/dev/null", timeout: 15)) ?? ""
                if top.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   self.initGitBeforeBranching.remove(id) != nil {
                    // Asked for: make the folder a repository first.
                    _ = await self.initGitRepository(profileID: s.profileID, cwd: s.cwd)
                }
                let topNow = top.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? ((try? await delegate.guestExec(
                        profileID: s.profileID,
                        command: "git -C \(q) rev-parse --show-toplevel 2>/dev/null", timeout: 15)) ?? "")
                    : top
                guard !topNow.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    fail(String(format: NSLocalizedString("%@ isn't a git repository — a worktree needs one.", comment: "session start"),
                                prettyGuestPath(guestPath)))
                    return
                }
                // …with a commit to branch from. A folder Bromure made for a
                // session is a bare `git init` (unborn HEAD): give it an
                // empty root commit rather than have `worktree add` fail on
                // "invalid reference: HEAD". The identity fallback only
                // applies when the machine has none configured.
                func headCommit() async -> String {
                    ((try? await delegate.guestExec(
                        profileID: s.profileID,
                        command: "git -C \(q) rev-parse --verify -q HEAD 2>/dev/null; true", timeout: 15)) ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
                if await headCommit().isEmpty {
                    _ = try? await delegate.guestExec(
                        profileID: s.profileID,
                        command: "git -C \(q) commit -q --allow-empty -m 'Initial commit' 2>/dev/null "
                            + "|| git -C \(q) -c user.name=Bromure -c user.email=bromure@localhost "
                            + "commit -q --allow-empty -m 'Initial commit' 2>/dev/null; true",
                        timeout: 20)
                    guard await !headCommit().isEmpty else {
                        fail(String(format: NSLocalizedString("%@ has no commit to branch from yet.", comment: "session start"),
                                    prettyGuestPath(guestPath)))
                        return
                    }
                    BACDebug.log("sessions", "“\(s.title)”: gave \(guestPath) its root commit")
                }
                let display = s.title
                let baseline = await self.tabBaseline(profileID: s.profileID, delegate: delegate)
                self.store.mutate(id) {
                    $0.launchBaselineIndex = baseline.index; $0.launchBaselineWindowID = baseline.windowID
                    $0.launchDisplay = display
                }
                guard delegate.automationWorktreeCommand(
                    profileNameOrID: s.profileID.uuidString, action: "create",
                    args: Self.worktreeCreateArgs(
                        guestPath: guestPath, slug: worktreeSlug, display: display, session: s,
                        prompt: prompt, background: self.backgroundArg(id).first ?? "",
                        base: self.worktreeBase.removeValue(forKey: id) ?? "",
                        kimi: self.kimiApprovals(s.profileID))) else {
                    fail(NSLocalizedString("Couldn't reach the workspace — is it running?", comment: "task start"))
                    return
                }
                BACDebug.log("sessions", "“\(s.title)”: worktree-create sent (baseline \(baseline))")
                self.watchEarlyExit(id, display: display)
                if let typeOnceUp { self.deliverWhenAlive(id, typeOnceUp) }
                return
            }
            if let url = s.cloneURL, !url.isEmpty {
                let qu = "'" + url.replacingOccurrences(of: "'", with: "'\\''") + "'"
                BACDebug.log("sessions", "“\(s.title)”: cloning \(url) → \(s.cwd)")
                do {
                    _ = try await delegate.guestExec(
                        profileID: s.profileID,
                        command: "bash -c '" + CodingTaskEngine.cloneRepoCommand(quotedPath: q, quotedURL: qu)
                            .replacingOccurrences(of: "'", with: "'\\''") + "'",
                        timeout: 900)
                } catch {
                    fail(String(format: NSLocalizedString("Couldn't clone %@ — %@", comment: "task start"),
                                url, error.localizedDescription))
                    return
                }
            } else if s.isSwitchboard {
                // The Switchboard's folder holds its brief, rewritten on every
                // launch so an app update's brief reaches it. No repository:
                // it works on sessions, not on files.
                _ = try? await delegate.guestExec(
                    profileID: s.profileID,
                    command: SwitchboardLaunch.briefCommand(
                        guestFolder: guestPath, roomName: delegate.agentRoomStore.room(s.roomID)?.name,
                        token: SwitchboardToken.token(for: s.id)),
                    timeout: 15)
            } else {
                // A folder that doesn't exist yet is created — and starts as
                // a git repository, so the agent's work is versioned from the
                // first edit (branches, diffs, the kanban's worktrees all
                // assume one). A folder that already exists is left as it is.
                _ = try? await delegate.guestExec(
                    profileID: s.profileID,
                    command: "if [ ! -d \(q) ]; then mkdir -p \(q) && "
                        + "(git -C \(q) init -q -b main 2>/dev/null || git -C \(q) init -q); fi",
                    timeout: 15)
            }
            let baseline = await self.tabBaseline(profileID: s.profileID, delegate: delegate)
            let display = s.title
            self.store.mutate(id) {
                $0.launchBaselineIndex = baseline.index; $0.launchBaselineWindowID = baseline.windowID
                $0.launchDisplay = display
            }
            // The session's instructions, from a file rewritten on every
            // launch (a resume gives them again). Before the resume flags:
            // Codex resumes through a subcommand.
            var instructionFlags = ""
            // Bromure's own servers, unless one of the user's took the name.
            let profile = delegate.profile(for: s.profileID)
            func builtIn(_ name: String) -> Bool {
                profile?.mcpServers.contains { $0.enabled && $0.name == name } == false
            }
            if let text = Self.launchInstructions(
                s.instructions, tool: s.tool, builtInDisplay: builtIn("display"),
                builtInBrowser: builtIn("browser") && profile?.browserDisabled == false) {
                let path = Self.instructionsGuestPath(s.id)
                let dir = (path as NSString).deletingLastPathComponent
                let body = Data(Self.instructionsFile(text, tool: s.tool).utf8).base64EncodedString()
                if (try? await delegate.guestFileOp(profileID: s.profileID, op: ["op": "mkdir", "path": dir], timeout: 15)) != nil,
                   (try? await delegate.guestFileOp(profileID: s.profileID,
                                                    op: ["op": "write", "path": path, "data": body], timeout: 15)) != nil {
                    instructionFlags = Self.instructionFlags(tool: s.tool, text: text, path: path,
                                                             resuming: !flags.isEmpty)
                } else {
                    BACDebug.log("sessions", "“\(s.title)”: couldn't write its instructions to \(path)")
                }
            }
            let allFlags = [instructionFlags, flags, self.roleFlags(for: s)]
                .filter { !$0.isEmpty }.joined(separator: " ")
            guard delegate.automationWorktreeCommand(
                profileNameOrID: s.profileID.uuidString, action: "agent-tab",
                args: [guestPath, display, s.tool.rawValue, prompt, allFlags] + self.backgroundArg(id)) else {
                fail(NSLocalizedString("Couldn't reach the workspace — is it running?", comment: "task start"))
                return
            }
            BACDebug.log("sessions", "“\(s.title)”: agent-tab sent (baseline \(baseline))")
            self.watchEarlyExit(id, display: display)
            if let typeOnceUp { self.deliverWhenAlive(id, typeOnceUp) }
        }
    }

    /// Agents whose opening message is typed into the running TUI instead
    /// of riding on the launch command: Kimi's only command-line prompt is
    /// its one-shot mode (`kimi --prompt`, exits after the turn).
    nonisolated static func typesOpeningMessage(_ tool: Profile.Tool) -> Bool { tool == .kimi }

    /// The agent dying as it starts (a bad flag, a resume with nothing to
    /// resume, a config error): the launcher says so in the tab and drops
    /// to a shell, and the session sat on "Starting…". Watch the new tab —
    /// found by its name, straight from tmux — until the agent is seen
    /// running, and end the launch with the agent's own words if it dies.
    private func watchEarlyExit(_ id: UUID, display: String) {
        let q = "'" + display.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let screen = "for w in $(tmux list-windows -t bromure -F '#{window_index}' 2>/dev/null); do "
            + "[ \"$(tmux show-options -wqv -t bromure:$w @display)\" = \(q) ] && tmux capture-pane -p -J -t bromure:$w; "
            + "done; true"
        Task { [weak self] in
            let deadline = Date().addingTimeInterval(AgentSessionStore.launchTimeout)
            while Date() < deadline {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard let self, let s = self.store.session(id), let delegate = self.delegate else { return }
                // Up and running: the chat watches it from here. Ended or
                // failed some other way: nothing left to watch.
                if s.agentAlive == true { return }
                guard s.isLaunching || s.windowIndex != nil else { return }
                guard let out = try? await delegate.guestExec(profileID: s.profileID, command: screen, timeout: 8),
                      let reason = Self.earlyExitReason(out, tool: s.tool.rawValue) else { continue }
                BACDebug.log("sessions", "“\(s.title)”: \(s.tool.rawValue) died starting — \(reason)")
                self.store.mutate(id) {
                    $0.launchingSince = nil
                    $0.lastError = String(format: NSLocalizedString("%@ stopped as it started: %@", comment: "session launch"),
                                          s.tool.displayName, reason)
                }
                return
            }
        }
    }

    /// What a launcher's tab says when its agent died (TerminalScan's).
    nonisolated static func earlyExitReason(_ screen: String, tool: String? = nil) -> String? {
        TerminalScan.earlyExitReason(screen, tool: tool)
    }

    /// A delegate's tab opens behind the current one: another agent
    /// started it, and the user is looking at that agent, not at it. Read
    /// at launch time — the delegation engine links the child right after
    /// starting it.
    private func backgroundArg(_ id: UUID) -> [String] {
        store.session(id)?.parentSessionID != nil ? ["background"] : []
    }

    /// Which tabs are there before a launch, so the new one can be told
    /// apart — the roster may lag right after a boot, so ask tmux too.
    /// The highest window index, and window id number, in the workspace now:
    /// a launch's tab is one past them (`AgentSessionStore.isPastBaseline`).
    /// The id is nil when nothing reported one (an older guest agent).
    private func tabBaseline(profileID: UUID, delegate: any AgentSessionHost) async -> (index: Int, windowID: Int?) {
        // Mid in-place reboot the pane still shows the previous tmux
        // server's tabs, and the new server's ids start over: a baseline
        // taken from both would put every new tab behind the old ones. Wait
        // (bounded) for the reboot to finish, so the tabs are the new
        // server's; if it doesn't, leave the old ones out.
        for _ in 0..<Self.rebootSettleTicks where delegate.rebootInProgress(for: profileID) {
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        let tabs = Self.baselineTabs(delegate.tabsModel(for: profileID),
                                     rebooting: delegate.rebootInProgress(for: profileID))
        var model = (index: tabs.map(\.index).max() ?? -1,
                     windowID: tabs.compactMap { PaneTypeGuard.windowNumber($0.windowID) }.max())
        let out = try? await delegate.guestExec(
            profileID: profileID,
            command: "tmux list-windows -t bromure -F '#{window_index} #{window_id}' 2>/dev/null",
            timeout: 8)
        let probe = Self.parseTabBaseline(out ?? "")
        model.index = max(model.index, probe.index ?? -1)
        if let id = probe.windowID { model.windowID = max(model.windowID ?? id, id) }
        return model
    }

    /// How long `tabBaseline` waits for an in-place reboot to finish (×250 ms).
    static let rebootSettleTicks = 120

    /// The pane tabs a launch baseline may count: none while the pane is
    /// mid-reboot (they're the previous tmux server's).
    static func baselineTabs(_ model: TabsModel?, rebooting: Bool) -> [TabsModel.Tab] {
        guard let model, !rebooting else { return [] }
        return model.tabs
    }

    /// The highest index and window id number in `list-windows -F
    /// '#{window_index} #{window_id}'` output; nil for what it has none of.
    nonisolated static func parseTabBaseline(_ out: String) -> (index: Int?, windowID: Int?) {
        var index: Int?, windowID: Int?
        for line in out.split(whereSeparator: \.isNewline) {
            let f = line.split(separator: " ", omittingEmptySubsequences: true)
            guard let first = f.first, let i = Int(first) else { continue }
            index = max(index ?? i, i)
            if f.count > 1, let id = PaneTypeGuard.windowNumber(String(f[1])) {
                windowID = max(windowID ?? id, id)
            }
        }
        return (index, windowID)
    }

    // MARK: Liveness

    private var probing: Set<UUID> = []
    private var lastProbeAt: [UUID: Date] = [:]
    /// Each workspace's guest boot as the last probe read it.
    private var bootIDs: [UUID: String] = [:]

    // MARK: Local transcript copies

    /// Each session's conversation as last read from the machine, so an
    /// asleep session still reads back in full.
    let transcripts = SessionTranscriptCache.shared
    private var lastSnapshotAt: [UUID: Date] = [:]
    private var snapshotting: Set<UUID> = []
    /// Where each session's last snapshot read stopped: the file and the
    /// offset the next read continues from.
    private var snapshotCursor: [UUID: (path: String, end: Int)] = [:]
    /// A session's first snapshot (no cursor yet): this much of the file's
    /// end, aligned to a record — the copy may already hold what's before.
    static let snapshotFirstBytes = 8_000_000

    /// Copy the session's transcript from the machine (while it's alive, on
    /// a timer; and once more when the agent goes away). Incremental: whole
    /// records from where the last read stopped, in the file the tab's own
    /// agent named — a byte window of the tail used to REPLACE the history
    /// whenever it no longer overlapped what was held (one browser
    /// screenshot fills 300 KB).
    private func snapshot(_ s: AgentSession) {
        guard let delegate, !snapshotting.contains(s.id) else { return }
        snapshotting.insert(s.id)
        lastSnapshotAt[s.id] = Date()
        Task { [weak self] in
            defer { self?.snapshotting.remove(s.id) }
            guard let self else { return }
            // An attached Mac's agent: the one-shot tail (the chunk reader
            // needs python3, which a plain Mac may not have). The cache
            // keeps whole records and merges, so this can't shrink it.
            if delegate.isAttachedMachine(s.profileID) {
                guard let raw = await delegate.fetchSessionTranscript(s), !raw.isEmpty else { return }
                self.transcripts.save(s.id, Data(raw.utf8))
                return
            }
            var known = self.snapshotCursor[s.id]
            // Kimi's store is keyed by folder, not by tab: "the newest journal
            // in the folder" (floor 0) was the PREVIOUS conversation there
            // until this launch's own appeared — Kimi only creates it at the
            // first prompt — and the copy took that conversation in, then
            // the real one after it (B72). Read the session's pinned journal;
            // until there is one, only a journal begun by this run.
            var since = 0
            // Grok / Codex pinned to their own conversation: its file, by id
            // (a paused Grok read the folder's newest — an archived
            // session's — into its copy after a relaunch).
            var pin = TranscriptPin.conversation(tool: s.tool.rawValue, id: s.agentTranscriptID)
            if (s.tool == .grok && pin.grokSession == nil) || (s.tool == .codex && pin.codexSession == nil)
                || (s.tool == .omp && pin.ompSession == nil) {
                pin.foreignConversations = self.store.conversationsClaimed(
                    tool: s.tool, profileID: s.profileID, besides: s.id)
            }
            if s.tool == .grok, let id = pin.grokSession,
               let k = known, Self.grokConversationID(inPath: k.path)?.lowercased() != id.lowercased() { known = nil }
            if s.tool == .codex, let id = pin.codexSession,
               let k = known, Self.codexConversationID(inPath: k.path)?.lowercased() != id.lowercased() { known = nil }
            if s.tool == .omp, let id = pin.ompSession,
               let k = known, Self.ompConversationID(inPath: k.path)?.lowercased() != id.lowercased() { known = nil }
            // The tab's own Kimi session, learned from this read: by the id
            // its process names, or as the journal this run began.
            var learnsID = false
            if s.tool == .kimi {
                if let id = s.agentTranscriptID, AgentSessionLocator.isKimiSessionID(id) {
                    pin.kimiSession = id
                    if let k = known, AgentSessionLocator.kimiSessionID(inPath: k.path) != id { known = nil }
                } else {
                    guard let w = s.windowIndex,
                          let fp = AgentSessionLocator.parseFloorProbe(try? await delegate.guestExec(
                            profileID: s.profileID, command: AgentSessionLocator.floorProbeCommand(window: w),
                            timeout: 8)),
                          fp.since > 0 || fp.kimiSession != nil else { return }   // never unfloored
                    since = fp.since
                    // How the agent started: as the engine launched it, else
                    // (a tab started by hand, adopted; the app restarted
                    // under it) as its command line says.
                    let fresh = self.kimiFreshRun[s.id] ?? (fp.kimiSession == nil && !fp.resumed)
                    // A fresh start: a journal begun before the agent was is
                    // another conversation's, however recently it was written.
                    // A resume reattaches an older one, so mtime alone there —
                    // never one another session owns (two Kimi tabs in one
                    // folder: the second was adopted with the first's
                    // conversation and title).
                    pin = .kimiUnpinned(argsSession: fp.kimiSession, resumed: !fresh, since: fp.since,
                                        exclude: self.store.kimiSessionsClaimed(byAdoptee: s))
                    if let id = pin.kimiSession {
                        since = 0
                        if let k = known, AgentSessionLocator.kimiSessionID(inPath: k.path) != id { known = nil }
                    }
                    // A resumed agent (`kimi -c`: the folder's latest
                    // conversation) the engine didn't start in this app run
                    // — the app relaunched under it, or the roster adopted
                    // its tab — reads the newest journal nobody claims: its
                    // own, as long as no other live Kimi tab in the folder
                    // is still looking for its conversation too.
                    learnsID = pin.kimiSession != nil || pin.kimiCreatedSince != nil
                        || self.kimiFreshRun[s.id] != nil
                        || (!fresh && self.store.isSoleUnpinnedKimi(s))
                }
            }
            guard let cmd = CodingTaskEngine.transcriptChunkCommand(
                    guestCwd: SessionHome.guestPath(s.cwd), since: since,
                    agent: s.tool.rawValue, pinnedWindow: s.windowIndex, pin: pin,
                    knownPath: known?.path, knownOffset: known?.end ?? -1,
                    bytes: Self.snapshotFirstBytes, earlier: false),
                  let out = try? await delegate.guestExec(profileID: s.profileID, command: cmd, timeout: 30),
                  let f = TranscriptFetch.parse(Data(out.utf8)) else { return }
            // Another session's conversation (the folder's newest): not ours.
            if Self.isForeignConversation(path: f.path, agent: s.tool.rawValue, pin: pin) { return }
            // This run's journal: from now on the session reads it by id (and
            // a resume reopens it by id, never "the last one here").
            var newConversation = false
            if s.tool == .kimi, learnsID, s.agentTranscriptID.map(AgentSessionLocator.isKimiSessionID) != true,
               let id = AgentSessionLocator.kimiSessionID(inPath: f.path),
               !self.store.kimiSessionsClaimed(byAdoptee: s).contains(id) {
                self.store.setTranscriptID(s.id, id)
                // An adoptee reading its original's conversation was folded
                // back into it: the original's copy is the one to keep.
                guard self.store.session(s.id) != nil else { return }
                // Begun by this run (the creation floor held): the session's
                // next conversation, carried on after what the copy holds.
                newConversation = pin.kimiCreatedSince != nil && f.start == 0
            }
            // Codex whose hooks didn't name its rollout: a conversation this
            // session began (its first record is newer than the session) is
            // its own — resumed by id from now on, never "the last one here".
            if s.tool == .codex, s.agentTranscriptID.map(Self.isTranscriptID) != true, f.start == 0,
               let id = Self.codexConversationID(inPath: f.path),
               let meta = Self.codexSessionMeta(f.chunk), meta.id.lowercased() == id.lowercased(),
               let began = meta.started, began >= s.createdAt.addingTimeInterval(-120),
               !self.store.codexConversationsClaimed(profileID: s.profileID, besides: s.id).contains(id.lowercased()) {
                self.store.setTranscriptID(s.id, id)
            }
            // Grok: its session folder is named by a uuidv7, which carries
            // when it began — one begun since this session is its own.
            if s.tool == .grok, s.agentTranscriptID.map(Self.isTranscriptID) != true,
               let id = Self.grokConversationID(inPath: f.path),
               let began = Self.uuidV7Date(id), began >= s.createdAt.addingTimeInterval(-120),
               !self.store.grokConversationsClaimed(profileID: s.profileID, besides: s.id).contains(id.lowercased()) {
                self.store.setTranscriptID(s.id, id)
            }
            // omp: its session id is a uuidv7 (and its file name opens with
            // when it began) — one begun since this session is its own.
            if s.tool == .omp, s.agentTranscriptID.map(Self.isTranscriptID) != true,
               let id = Self.ompConversationID(inPath: f.path),
               let began = Self.ompConversationStart(inPath: f.path), began >= s.createdAt.addingTimeInterval(-120),
               !self.store.conversationsClaimed(tool: .omp, profileID: s.profileID, besides: s.id).contains(id.lowercased()) {
                self.store.setTranscriptID(s.id, id)
            }
            let continues = newConversation
                || (known.map { $0.path == f.path && $0.end == f.start } ?? false)
            self.snapshotCursor[s.id] = (f.path, f.end)
            if s.tool == .kimi { self.noteJournal(s.id, f.chunk, continues: continues && !newConversation) }
            guard !f.chunk.isEmpty else { return }
            if let m = TranscriptModelSniff.liveModel(in: f.chunk) { self.store.setLastModel(s.id, m) }
            if continues {
                self.transcripts.append(s.id, f.chunk)
            } else {
                self.transcripts.save(s.id, f.chunk)
            }
        }
    }
    private static let snapshotEvery: TimeInterval = 30
    /// Kimi sessions by how their agent last started: true = a new
    /// conversation (no resume flags), false = resumed. Unknown (the app
    /// restarted under a running agent) reads as resumed.
    private var kimiFreshRun: [UUID: Bool] = [:]

    /// Note how a Kimi session's agent is (re)started. A fresh start is a
    /// new conversation: whatever the session was pinned to is not it.
    private func noteKimiRun(_ id: UUID, flags: String) {
        guard store.session(id)?.tool == .kimi else { return }
        let fresh = !flags.split(separator: " ").contains { $0 == "-c" || $0 == "--continue" || $0 == "-S" || $0 == "--session" }
        kimiFreshRun[id] = fresh
        if fresh, store.session(id)?.agentTranscriptID != nil {
            store.mutate(id) { $0.agentTranscriptID = nil }
        }
    }
    private static let kimiSnapshotEvery: TimeInterval = 3

    /// The end of each Kimi session's journal (what `KimiTranscriptParser.
    /// turnInProgress` reads), kept from the snapshots' increments.
    private var journalTail: [UUID: Data] = [:]
    private static let journalTailBytes = 256_000

    /// Kimi: whether its journal says a turn is under way — the sidebar and
    /// header follow it (`AgentSession.transcriptWorking`).
    private func noteJournal(_ id: UUID, _ chunk: Data, continues: Bool) {
        var tail = continues ? (journalTail[id] ?? Data()) : Data()
        tail.append(chunk)
        if tail.count > Self.journalTailBytes { tail = Data(tail.suffix(Self.journalTailBytes)) }
        journalTail[id] = tail
        // A turn left open from before the agent was last (re)started was
        // interrupted (killed, the app relaunched and the session resumed):
        // not work under way.
        store.setTranscriptWorking(id, KimiTranscriptParser.turnInProgress(
            tail, notBefore: store.session(id)?.resumedAt))
    }

    /// The conversation to read back: the local copy, with what the
    /// machine's file says now merged in when it can be read. The live
    /// read is "the newest transcript in the folder" (it may be another
    /// session's), so it only counts when it shares records with the copy.
    func readableTranscript(_ s: AgentSession) async -> Data? {
        let cached = transcripts.load(s.id)
        guard let delegate, let live = await delegate.fetchSessionTranscript(s), !live.isEmpty else { return cached }
        guard let cached, !cached.isEmpty else { return Data(live.utf8) }
        return SessionTranscriptCache.merge(history: cached, incoming: Data(live.utf8), mode: .overlapOnly) ?? cached
    }

    /// The tty process probe, one window: is an agent in its foreground?
    /// nil when the guest can't be asked.
    static let agentNames = "(claude|codex|kimi|grok|omp|hermes|muse|aider|goose|amp|opencode|gemini|cursor)"
    private static let shellNames = "^-?(bash|sh|zsh|dash|login|tmux)( |$)"
    /// `shellNames` on a `pid args` line.
    private static let procShellNames = "^[0-9]+ -?(bash|sh|zsh|dash|login|tmux)( |$)"
    /// One line per window: `index<TAB>agent-or-none<TAB>transcript id<TAB>
    /// pane title`. The title is what the agent set on its terminal (OSC 2)
    /// — Claude Code and Oh My Pi both write a summary of the conversation
    /// there. The transcript id is the file the agent's own hook named for
    /// this window (agent-status.sh; Claude only), sans path and extension:
    /// what a resume targets.
    static func probeCommand(window: String) -> String {
        // A fresh shell's title is the hostname until the agent speaks up —
        // never a session name. The boot id leads (its own `boot` line):
        // window indices are only meaningful within one boot.
        "printf 'boot\\t%s\\n' \"$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)\"; "
            + "h=$(hostname 2>/dev/null); "
            // For the agent's start time (its `proc` line): boot time and
            // the clock tick, numbers or a safe default.
            + "bt=$(awk '/^btime/{print $2}' /proc/stat 2>/dev/null); "
            + "case \"$bt\" in ''|*[!0-9]*) bt=0;; esac; "
            + "hz=$(getconf CLK_TCK 2>/dev/null); case \"$hz\" in ''|0|*[!0-9]*) hz=100;; esac; "
            + "tmux list-panes -s -t bromure -F '#{window_index} #{window_id} #{pane_tty} #{pane_title}' 2>/dev/null "
            + "| while read -r i wid t title; do \(window.isEmpty ? "" : "[ \"$i\" = \(window) ] || continue; ")"
            // The window's stable id (its own line): an index is reused the
            // moment its tab closes, the id never is.
            + "printf 'win\\t%s\\t%s\\n' \"$i\" \"$wid\"; "
            + "[ \"$title\" = \"$h\" ] && title=''; "
            + "a=$(ps -t \"${t#/dev/}\" -o args= 2>/dev/null "
            + "| grep -v -E '\(shellNames)' "
            + "| grep -E -o -m1 '\(agentNames)' "
            + "| head -1); "
            // When the agent process started (epoch seconds, its own line),
            // its pid and its start in seconds since boot: a different
            // process later in the same tab is a new run — a new session
            // once the old one's agent had exited. The epoch start moves
            // when a restored guest resyncs its clock; pid + uptime don't.
            + "ap=$(ps -t \"${t#/dev/}\" -o pid=,args= 2>/dev/null | sed -E 's/^ +//' "
            + "| grep -v -E '\(procShellNames)' "
            + "| grep -E -m1 '\(agentNames)' | cut -d' ' -f1); "
            + "if [ -n \"$ap\" ]; then st=$(sed 's/.*) //' /proc/$ap/stat 2>/dev/null | cut -d' ' -f20); "
            + "case \"$st\" in ''|*[!0-9]*) ;; *) printf 'proc\\t%s\\t%s\\t%s\\t%s\\n' \"$i\" \"$(( bt + st / hz ))\" \"$ap\" \"$(( st / hz ))\";; esac; fi; "
            + AgentSessionLocator.pinnedTranscriptBlock(window: "$i", into: "tp")
            // Pinned at SessionStart before anything was said: no
            // conversation to resume by that id yet.
            + "[ -f \"$tp\" ] || tp=\"\"; "
            + "tid=\"${tp##*/}\"; tid=\"${tid%.jsonl}\"; "
            // Grok's transcript is `<session uuid>/updates.jsonl`.
            + "[ \"$tid\" = updates ] && { tid=\"${tp%/*}\"; tid=\"${tid##*/}\"; }; "
            + "printf '%s\\t%s\\t%s\\t%s\\n' \"$i\" \"${a:-none}\" \"$tid\" \"$title\"; done"
    }

    struct ProbeLine: Equatable {
        let index: Int
        let alive: Bool
        var transcriptID: String? = nil
        let title: String
        /// The transcript's bare name as the probe printed it: Hermes's
        /// session id (`local-<hex>`), which `transcriptID` (UUID-shaped
        /// ids) doesn't take — read for a Hermes tab (`transcriptID(for:)`).
        var rawTranscriptName: String = ""

        /// The conversation id this line names for a session of `tool`.
        func transcriptID(for tool: Profile.Tool) -> String? {
            if tool == .hermes {
                return AgentSessionLocator.isHermesSessionID(rawTranscriptName) ? rawTranscriptName : nil
            }
            return transcriptID
        }
    }
    /// index → when the tab's agent process started (guest epoch seconds),
    /// from the probe's `proc` lines.
    nonisolated static func parseAgentStarts(_ out: String) -> [Int: Int] {
        var starts: [Int: Int] = [:]
        for line in out.split(whereSeparator: \.isNewline) where line.hasPrefix("proc\t") {
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard parts.count >= 3, let i = Int(parts[1]),
                  let t = Int(parts[2].trimmingCharacters(in: .whitespaces)), t > 0 else { continue }
            if starts[i] == nil { starts[i] = t }
        }
        return starts
    }

    /// The agent process a probe's `proc` line describes: its start (guest
    /// epoch seconds), and — from this build's probe — its pid and its
    /// start in seconds since boot (both restore-stable).
    struct AgentProc: Equatable {
        let start: Int
        var pid: Int? = nil
        var uptime: Int? = nil
    }

    /// index → the tab's agent process, from the probe's `proc` lines.
    nonisolated static func parseAgentProcs(_ out: String) -> [Int: AgentProc] {
        var procs: [Int: AgentProc] = [:]
        for line in out.split(whereSeparator: \.isNewline) where line.hasPrefix("proc\t") {
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count >= 3, let i = Int(parts[1]), let t = Int(parts[2]), t > 0,
                  procs[i] == nil else { continue }
            let pid = parts.count > 3 ? Int(parts[3]).flatMap { $0 > 0 ? $0 : nil } : nil
            let up = parts.count > 4 ? Int(parts[4]).flatMap { $0 >= 0 ? $0 : nil } : nil
            procs[i] = AgentProc(start: t, pid: pid, uptime: pid == nil ? nil : up)
        }
        return procs
    }

    /// index → tmux window id, from the probe's `win` lines.
    nonisolated static func parseWindowIDs(_ out: String) -> [Int: String] {
        var ids: [Int: String] = [:]
        for line in out.split(whereSeparator: \.isNewline) where line.hasPrefix("win\t") {
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard parts.count >= 3, let i = Int(parts[1]) else { continue }
            let id = parts[2].trimmingCharacters(in: .whitespaces)
            if PaneTypeGuard.isWindowID(id), ids[i] == nil { ids[i] = id }
        }
        return ids
    }

    /// What becomes of an archived or deleted session's binding when the
    /// probe shows a tab at its index. Only a tab PROVABLY its own — same
    /// boot, same tmux window id as stamped while it was live, the name we
    /// gave it, and not a board task's live tab — is ended; anything else is
    /// a newcomer at the old index (a task resumed after Stop & Return to
    /// Backlog reuses the index and the title) and the session just lets go.
    enum ArchivedTabVerdict: Equatable { case end, unbind, wait }

    nonisolated static func archivedTabVerdict(sessionBoot: String?, probeBoot: String?,
                                   sessionWindowID: String?, probeWindowID: String?,
                                   sessionDisplay: String?, tabDisplay: String?,
                                   taskOwned: Bool) -> ArchivedTabVerdict {
        guard let probeBoot, let probeWindowID else { return .wait }
        guard sessionBoot == probeBoot else { return .unbind }
        if let mine = sessionDisplay, let d = tabDisplay, !d.isEmpty, d != mine { return .unbind }
        if taskOwned { return .unbind }
        guard let sessionWindowID, sessionWindowID == probeWindowID else { return .unbind }
        return .end
    }

    /// The guest boot id the probe leads with (nil from an older probe, or
    /// when the guest couldn't read it).
    static func parseBootID(_ out: String) -> String? {
        for line in out.split(whereSeparator: \.isNewline) where line.hasPrefix("boot\t") {
            let id = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            return id.isEmpty ? nil : id
        }
        return nil
    }

    static func parseProbe(_ out: String) -> [ProbeLine] {
        out.split(whereSeparator: \.isNewline).compactMap { line in
            let parts = line.split(separator: "\t", maxSplits: 3, omittingEmptySubsequences: false)
            guard parts.count >= 2, let idx = Int(parts[0]) else { return nil }
            // Older guests answer with three fields (no transcript id).
            let tid = parts.count == 4 ? String(parts[2]) : ""
            let title = parts.count == 4 ? String(parts[3]) : (parts.count == 3 ? String(parts[2]) : "")
            return ProbeLine(index: idx, alive: parts[1] != "none",
                             transcriptID: Self.transcriptID(fromFileName: tid), title: title,
                             rawTranscriptName: tid)
        }
    }

    /// A Claude session id as the transcript file is named: a UUID.
    static func isTranscriptID(_ s: String) -> Bool {
        s.count == 36 && UUID(uuidString: s) != nil
    }

    /// The conversation id a transcript's file name (minus `.jsonl`)
    /// carries: Claude's `<uuid>`, Codex's `rollout-<date>-<uuid>` (its hooks
    /// name the rollout like Claude's name the transcript). What `--resume`
    /// / `codex resume` take.
    static func transcriptID(fromFileName name: String) -> String? {
        if isTranscriptID(name) { return name }
        // omp: `<timestamp>_<uuidv7>`.
        if let id = ompConversationID(inFileName: name) { return id }
        guard name.hasPrefix("rollout-"), name.count > 36 else { return nil }
        let tail = String(name.suffix(36))
        return isTranscriptID(tail) ? tail : nil
    }

    /// The Codex conversation id in a rollout path
    /// (`…/rollout-2026-10-05T11-54-51-<uuid>.jsonl`), nil when it isn't one.
    /// A read that landed on another session's Grok / Codex conversation
    /// (`TranscriptPin.foreignConversations`): not this session's history.
    static func isForeignConversation(path: String, agent: String?, pin: TranscriptPin) -> Bool {
        guard !pin.foreignConversations.isEmpty else { return false }
        let id: String?
        switch agent {
        case "codex": id = codexConversationID(inPath: path)
        case "grok": id = grokConversationID(inPath: path)
        case "omp": id = ompConversationID(inPath: path)
        default: id = nil
        }
        guard let id else { return false }
        return pin.foreignConversations.contains(id.lowercased())
    }

    static func codexConversationID(inPath path: String) -> String? {
        var name = (path as NSString).lastPathComponent
        if name.hasSuffix(".jsonl") { name = String(name.dropLast(6)) }
        guard name.hasPrefix("rollout-") else { return nil }
        return transcriptID(fromFileName: name)
    }

    /// A Codex rollout's opening `session_meta` record: the conversation id
    /// and when it began. nil when the chunk doesn't start with one.
    static func codexSessionMeta(_ chunk: Data) -> (id: String, started: Date?)? {
        let end = chunk.firstIndex(of: UInt8(ascii: "\n")) ?? chunk.endIndex
        guard let obj = try? JSONSerialization.jsonObject(with: chunk[chunk.startIndex..<end]) as? [String: Any],
              obj["type"] as? String == "session_meta",
              let p = obj["payload"] as? [String: Any],
              let id = (p["id"] as? String) ?? (p["session_id"] as? String), isTranscriptID(id) else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let stamp = (p["timestamp"] as? String) ?? (obj["timestamp"] as? String)
        return (id, stamp.flatMap { iso.date(from: $0) ?? ISO8601DateFormatter().date(from: $0) })
    }

    /// The id Codex prints when it exits — "To continue this session, run
    /// codex resume <uuid>" — in a capture of its pane.
    static func codexResumeID(inScreen text: String) -> String? {
        guard let r = text.range(of: "codex resume ", options: .backwards) else { return nil }
        let id = String(text[r.upperBound...].prefix(36))
        return isTranscriptID(id) ? id : nil
    }

    /// The Grok conversation id in a session path
    /// (`~/.grok/sessions/<cwd>/<uuid>/updates.jsonl`, or the folder itself),
    /// nil when it isn't one.
    static func grokConversationID(inPath path: String) -> String? {
        var comps = path.split(separator: "/").map(String.init)
        if let last = comps.last, last.contains(".") { comps.removeLast() }
        guard let id = comps.last, isTranscriptID(id),
              comps.dropLast().contains(".grok") else { return nil }
        return id
    }

    /// omp's session id in a session file's name (`<timestamp>_<uuid>`,
    /// minus `.jsonl`), nil when it isn't one.
    static func ompConversationID(inFileName name: String) -> String? {
        guard let us = name.lastIndex(of: "_") else { return nil }
        let id = String(name[name.index(after: us)...])
        return isTranscriptID(id) ? id : nil
    }

    /// omp's session id in a session path
    /// (`~/.omp/agent/sessions/<cwd>/<ts>_<uuid>.jsonl`), nil when it isn't one.
    static func ompConversationID(inPath path: String) -> String? {
        var name = (path as NSString).lastPathComponent
        guard name.hasSuffix(".jsonl"), path.contains("/sessions/") else { return nil }
        name = String(name.dropLast(6))
        return ompConversationID(inFileName: name)
    }

    /// When an omp session began: its uuidv7, else the timestamp its file
    /// name opens with (`2026-10-05T12-34-56-789Z_…`).
    static func ompConversationStart(inPath path: String) -> Date? {
        guard let id = ompConversationID(inPath: path) else { return nil }
        if let d = uuidV7Date(id) { return d }
        let name = (path as NSString).lastPathComponent
        guard let us = name.lastIndex(of: "_") else { return nil }
        let ts = String(name[..<us])   // 2026-10-05T12-34-56-789Z
        let parts = ts.split(separator: "T", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return nil }
        let t = parts[1].split(separator: "-").map(String.init)   // 12 34 56 789Z
        guard t.count >= 3 else { return nil }
        let iso = "\(parts[0])T\(t[0]):\(t[1]):\(t[2])Z"
        return ISO8601DateFormatter().date(from: iso)
    }

    /// The id omp prints when it exits — "omp --resume <id>" (maybe with
    /// `--profile <name>` before it) — in a capture of its pane.
    static func ompResumeID(inScreen text: String) -> String? {
        for marker in ["--resume ", " -r "] {
            var search = text[...]
            while let r = search.range(of: marker, options: .backwards) {
                let id = String(search[r.upperBound...].prefix(36))
                let line = search[..<r.lowerBound].split(separator: "\n", omittingEmptySubsequences: false).last ?? ""
                if isTranscriptID(id), line.contains("omp") { return id }
                search = search[..<r.lowerBound]
            }
        }
        return nil
    }

    /// When a UUID version 7 was minted (its first 48 bits: Unix ms);
    /// nil for any other version.
    static func uuidV7Date(_ id: String) -> Date? {
        guard isTranscriptID(id) else { return nil }
        let hex = id.replacingOccurrences(of: "-", with: "")
        guard hex.count == 32, hex[hex.index(hex.startIndex, offsetBy: 12)] == "7",
              let ms = UInt64(hex.prefix(12), radix: 16) else { return nil }
        return Date(timeIntervalSince1970: Double(ms) / 1000)
    }

    /// The id Grok prints when it exits — "grok --resume <id>" (or `-r`) —
    /// in a capture of its pane.
    static func grokResumeID(inScreen text: String) -> String? {
        for marker in ["grok --resume ", "grok -r "] {
            guard let r = text.range(of: marker, options: .backwards) else { continue }
            let id = String(text[r.upperBound...].prefix(36))
            if isTranscriptID(id) { return id }
        }
        return nil
    }

    /// How the agent picks its conversation back up: by id when we know
    /// which conversation is this session's — two agents in one folder (a
    /// delegate beside its delegator) would otherwise `--continue` into
    /// each other's — else the tool's own "the latest".
    /// Flags a session's role adds to every launch of its agent (the
    /// Switchboard's MCP config), on top of any resume flags.
    // Claude's plugin-authoring skill also calls its terminal plugins “mods”.
    // Disambiguate before tool selection, even when MCP tools are deferred.
    // The browser: Claude otherwise installs Playwright, or settles for curl.
    // (Codex and the others read the same in the tools' descriptions: its
    // `developer_instructions` flag would replace the user's own.)
    static func launchInstructions(_ custom: String?, tool: Profile.Tool, builtInDisplay: Bool,
                                   builtInBrowser: Bool) -> String? {
        guard tool == .claude else { return custom?.nonEmpty }
        let mods = """
        In Bromure Agentic Coding, a request to create or update a mod means a native panel in this chat. \
        Use mcp__display__show_mod (find it with ToolSearch if deferred). Reuse the panel id for updates. \
        Only use Claude plugin-authoring or dev-mods if the user explicitly wants a Claude terminal plugin. \
        If publication fails or the tool is unavailable, say so.
        """
        let browser = """
        When a task needs a web browser, use the mcp__browser__ tools first (browser_navigate, \
        browser_screenshot, browser_click…): it is a real Chromium the user watches beside this chat. \
        Don't install or launch Playwright, Puppeteer or Chrome instead, unless the user asks or the \
        project's own tests use them.
        """
        return [builtInDisplay ? mods : nil, builtInBrowser ? browser : nil, custom?.nonEmpty].compactMap { $0 }
            .joined(separator: "\n\n").nonEmpty
    }

    /// Where a session's instructions live in its machine.
    static func instructionsGuestPath(_ id: UUID) -> String {
        "/home/ubuntu/.bromure/instructions/\(id.uuidString).md"
    }

    /// The instructions file for `tool`: the text itself, or for Kimi an
    /// agent file that keeps its default prompt (`${base_prompt}`) and adds
    /// the text after it (the body is a template: a literal "${" is broken up).
    static func instructionsFile(_ text: String, tool: Profile.Tool) -> String {
        guard tool == .kimi else { return text + "\n" }
        return "---\ndescription: Session instructions from Bromure\n---\n${base_prompt}\n\n"
            + text.replacingOccurrences(of: "${", with: "$ {") + "\n"
    }

    /// The launch flags that add the instructions to the agent's system
    /// prompt. Never a space in them: the launcher word-splits flags.
    /// Claude and Oh My Pi read the file; Codex takes the text as a config
    /// value; Kimi takes an agent file, on a fresh start only (it can't be
    /// combined with a resume). Grok: none — see `openingWithInstructions`.
    static func instructionFlags(tool: Profile.Tool, text: String, path: String, resuming: Bool) -> String {
        switch tool {
        case .claude: return "--append-system-prompt-file \(path)"
        case .omp:    return "--append-system-prompt \(path)"
        case .codex:  return "-c developer_instructions=" + tomlSpacelessString(text)
        case .kimi:   return resuming ? "" : "--agent-file \(path)"
        // Hermes: no system-prompt flag -- like Grok, the instructions ride
        // on the opening message.
        // Muse Code: no system-prompt flag either.
        case .grok, .hermes, .muse: return ""
        }
    }

    /// A TOML basic string with everything but letters, digits and a few
    /// safe marks escaped (`\uXXXX`): no spaces for the launcher to split
    /// on, nothing for the shell to glob.
    static func tomlSpacelessString(_ s: String) -> String {
        var out = "\""
        for u in s.unicodeScalars {
            if u.isASCII, u.properties.isAlphabetic || ("0"..."9").contains(Character(u)) || "-_.,:".unicodeScalars.contains(u) {
                out.unicodeScalars.append(u)
            } else if u.value <= 0xFFFF {
                out += String(format: "\\u%04X", u.value)
            } else {
                out += String(format: "\\U%08X", u.value)
            }
        }
        return out + "\""
    }

    /// Grok's first message when the session has instructions.
    static func openingWithInstructions(_ text: String, message: String) -> String {
        // Agent-facing, like the rest of what the agent is told: not localized.
        let body = "Instructions for this whole session:\n\n" + text
        return message.isEmpty ? body : body + "\n\n---\n\n" + message
    }

    /// The guest's `create` (a session on a branch of its own): where, the
    /// branch slug, the tab's name, the agent, its opening message, whether
    /// it opens behind, the base branch — and the same role/autonomy flags
    /// as a session in a plain folder (Codex's bypass, Kimi's approval
    /// mode). Launched without them, a branch session asked to approve
    /// every command.
    static func worktreeCreateArgs(guestPath: String, slug: String, display: String, session s: AgentSession,
                                   prompt: String, background: String, base: String,
                                   kimi: KimiApprovals = .neverAsk) -> [String] {
        [guestPath, slug, display, s.tool.rawValue, prompt, background, base,
         roleFlags(for: s, kimi: kimi)]
    }

    /// `kimi`: the workspace's Kimi approval mode (`Profile.kimiApprovals`).
    static func roleFlags(for s: AgentSession, kimi: KimiApprovals = .neverAsk) -> String {
        [s.isSwitchboard ? SwitchboardLaunch.launchFlags(for: s.tool) : "", autonomyFlags(for: s.tool, kimi: kimi)]
            .filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// The same, with the mode read from the session's workspace.
    func roleFlags(for s: AgentSession) -> String {
        Self.roleFlags(for: s, kimi: kimiApprovals(s.profileID))
    }

    /// The workspace's Kimi approval mode (the default when it's unknown).
    func kimiApprovals(_ profileID: UUID) -> KimiApprovals {
        delegate?.profile(for: profileID)?.kimiApprovals ?? .neverAsk
    }

    /// How an agent runs in a workspace: on its own, the VM (and the host's
    /// egress policy) being the sandbox. Claude gets there through its auto
    /// mode (settings.json); Codex has no such mode — without this it asked
    /// to approve every command, and its own sandbox fought the VM's. Kimi
    /// starts in "Always Ask" unless told otherwise, and a resume (`-c`,
    /// `-S <id>`) does NOT keep the mode it ran in — so every launch and
    /// every resume carries the workspace's mode (Never Ask by default).
    static func autonomyFlags(for tool: Profile.Tool, kimi: KimiApprovals = .neverAsk) -> String {
        switch tool {
        case .codex: return "--dangerously-bypass-approvals-and-sandbox"
        case .kimi:  return kimi.launchFlag
        default:     return ""
        }
    }

    // Codex's "Update available" dialog is turned off in ~/.codex/config.toml
    // (`check_for_update_on_startup = false`: agentd's _pretrust_codex, and
    // the local-inference config the guest .bashrc rewrites), NOT with a
    // `-c` override on the command line: any `-c` makes Codex 0.157 skip its
    // shared background server and show a permanent "1 warning: Running
    // without the shared background server" banner.

    /// `sharedFolder`: another session works in the same folder. With no
    /// transcript id of its own, the agent's "continue the last one here"
    /// would pick up THAT session's conversation — start fresh instead.
    static func resumeFlags(for s: AgentSession, sharedFolder: Bool = false) -> String {
        if s.tool == .claude, let id = s.agentTranscriptID, isTranscriptID(id) {
            return "--resume \(id)"
        }
        // Kimi: its own session, by id — `-c` takes the folder's latest,
        // which may be another session's.
        if s.tool == .kimi, let id = s.agentTranscriptID, AgentSessionLocator.isKimiSessionID(id) {
            return "-S \(id)"
        }
        // Codex: its own conversation, by id — `resume --last` takes the
        // folder's latest, which may be another session's.
        if s.tool == .codex, let id = s.agentTranscriptID, isTranscriptID(id) {
            return "resume \(id)"
        }
        // Grok: likewise — `-c` takes the folder's latest.
        if s.tool == .grok, let id = s.agentTranscriptID, isTranscriptID(id) {
            return "--resume \(id)"
        }
        // omp: likewise — `--continue` takes the folder's latest.
        if s.tool == .omp, let id = s.agentTranscriptID, isTranscriptID(id) {
            return "--resume \(id)"
        }
        // Hermes: likewise — its `-c` takes the newest session in the whole
        // Hermes home (outside a git repo), whichever tab or folder began it.
        if s.tool == .hermes, let id = s.agentTranscriptID, AgentSessionLocator.isHermesSessionID(id) {
            return "--resume \(id)"
        }
        // Muse: likewise — `resume --last` takes the folder's latest. Its
        // hook names the mirrored transcript after Muse's session UUID.
        if s.tool == .muse, let id = s.agentTranscriptID, isTranscriptID(id) {
            return "resume \(id)"
        }
        return sharedFolder ? "" : s.tool.resumeFlags
    }

    /// Whether a conversation id read off the tab's hook record is `s`'s.
    /// Codex runs its hooks in a background server shared by every Codex on
    /// the machine, with the tab of whichever one started it: its record
    /// for that tab may name ANOTHER Codex session's rollout. Not taken
    /// when another session owns it, nor — while a second, still unpinned
    /// Codex session runs beside it — over the session's own conversation.
    nonisolated static func acceptsProbedConversation(_ tid: String, for s: AgentSession,
                                                      sessions: [AgentSession]) -> Bool {
        guard s.tool == .codex else { return true }
        let t = tid.lowercased()
        let others = sessions.filter {
            $0.id != s.id && $0.profileID == s.profileID && $0.tool == .codex && !$0.isDeleted
        }
        if others.contains(where: { $0.agentTranscriptID?.lowercased() == t }) { return false }
        if let own = s.agentTranscriptID, AgentSessionLocator.isConversationUUID(own), own.lowercased() != t,
           others.contains(where: { $0.windowIndex != nil && !$0.isArchived
               && $0.agentTranscriptID.map(AgentSessionLocator.isConversationUUID) != true }) {
            return false
        }
        return true
    }

    /// Whether another (not deleted) session on the same machine works in
    /// `s`'s folder.
    func sharesFolder(_ s: AgentSession) -> Bool {
        store.sessions.contains {
            $0.id != s.id && !$0.isDeleted && $0.profileID == s.profileID && $0.cwd == s.cwd
        }
    }

    /// Apply one probe line to the session bound to that window.
    private func apply(_ p: ProbeLine, to s: AgentSession) {
        let wasAlive = s.agentAlive
        store.setLiveness(s.id, alive: p.alive)
        if p.alive, let title = AgentSession.title(fromAgent: p.title, of: s) {
            store.setAgentTitle(s.id, title)
        }
        if p.alive, let tid = p.transcriptID(for: s.tool),
           Self.acceptsProbedConversation(tid, for: s, sessions: store.sessions) {
            store.setTranscriptID(s.id, tid)
            // An adoptee that turned out to be an unbound session's own tab
            // was folded into it (`AgentSessionStore.foldTwin`).
            guard store.session(s.id) != nil else { return }
        }
        // Keep the local copy fresh while it runs; take its last words when
        // it stops.
        let now = Date()
        if p.alive {
            // Kimi's turn state is read off its journal (its hooks leave
            // "Ready" up while it works): at the probe's cadence, not 30 s.
            let every = s.tool == .kimi ? Self.kimiSnapshotEvery : Self.snapshotEvery
            if now.timeIntervalSince(lastSnapshotAt[s.id] ?? .distantPast) > every { snapshot(s) }
        } else {
            if wasAlive == true { snapshot(s) }
            journalTail[s.id] = nil
            store.setTranscriptWorking(s.id, nil)
        }
    }

    func probeAlive(profileID: UUID, window: Int) async -> Bool? {
        guard let delegate,
              let out = try? await delegate.guestExec(profileID: profileID,
                                                       command: Self.probeCommand(window: String(window)),
                                                       timeout: 10) else { return nil }
        guard let p = Self.parseProbe(out).first(where: { $0.index == window }) else { return nil }
        if let s = store.session(profileID: profileID, windowIndex: window) {
            if let boot = Self.parseBootID(out) {
                bootIDs[profileID] = boot
                // The session's tab went with an earlier boot: whatever
                // runs at this index now isn't its agent.
                guard store.checkBoot(s.id, bootID: boot) else { return nil }
            }
            // Same boot, but another window at the index: ours was closed.
            if let wid = Self.parseWindowIDs(out)[window],
               !store.checkWindow(s.id, windowID: wid) { return nil }
            // A new agent started in the tab after the session's had
            // exited: a new session's, not this one's.
            if p.alive, let pr = Self.parseAgentProcs(out)[window],
               !store.checkAgentProcess(s.id, start: pr.start, pid: pr.pid, uptime: pr.uptime) { return nil }
            apply(p, to: s)
        }
        return p.alive
    }

    /// Ask each running workspace which of its tabs has an agent in the
    /// foreground group of its tty (one shell round-trip per workspace,
    /// every few seconds). tmux's own `pane_current_command` can't tell:
    /// an agent under an interpreter (omp under bun) reads as "bash".
    /// Sessions that ended more than `autoArchiveAfter` ago are put away
    /// (Archived: still readable, back with one message) so the list stays
    /// about what's alive. At most once a minute; never a room's member
    /// or a Switchboard.
    static let autoArchiveAfter: TimeInterval = 3 * 86400
    private var lastSweep = Date.distantPast
    private func sweepEnded(now: Date = Date()) {
        guard now.timeIntervalSince(lastSweep) > 60 else { return }
        lastSweep = now
        for s in store.sessions where !s.isArchived && !s.isDeleted && !s.isSwitchboard && s.roomID == nil
            && s.hasEnded && now.timeIntervalSince(s.endedAt ?? now) > Self.autoArchiveAfter {
            store.setArchived(s.id, true)
        }
    }

    func probeLiveness(entries: [SessionListModel.VMEntry]) {
        guard let delegate else { return }
        sweepEnded()
        // A machine that went off (or to sleep) took its agents with it.
        store.clearLiveness(outside: Set(entries.map(\.id)))
        probeFolders(entries: entries)
        probeChanges(entries: entries)
        probeBranches(entries: entries)
        // An archived or deleted session whose tab is back (its workspace
        // was asleep when it was put away, and just woke): both meant "end
        // it". A deleted one keeps its binding until the roster drops the
        // tab — that's what purges it.
        // (Decided in the probe below, on that probe's fresh window ids —
        // see `reapArchived`.)
        let now = Date()
        for entry in entries {
            let bound = store.sessions.filter { $0.profileID == entry.id && $0.windowIndex != nil }
            guard !bound.isEmpty, !probing.contains(entry.id),
                  now.timeIntervalSince(lastProbeAt[entry.id] ?? .distantPast) > 4 else { continue }
            probing.insert(entry.id)
            lastProbeAt[entry.id] = now
            let profileID = entry.id
            Task { [weak self] in
                defer { self?.probing.remove(profileID) }
                let cmd = Self.probeCommand(window: "")
                guard let out = try? await delegate.guestExec(profileID: profileID, command: cmd, timeout: 10),
                      let self else { return }
                let lines = Dictionary(Self.parseProbe(out).map { ($0.index, $0) },
                                       uniquingKeysWith: { a, _ in a })
                let boot = Self.parseBootID(out)
                if let boot { self.bootIDs[profileID] = boot }
                let windowIDs = Self.parseWindowIDs(out)
                let procs = Self.parseAgentProcs(out)
                self.reapArchived(entry: entry, boot: boot, windowIDs: windowIDs)
                for s in self.store.sessions where s.profileID == profileID {
                    guard s.windowIndex != nil, !s.isArchived, !s.isDeleted else { continue }
                    // A binding from an earlier boot is unbound, not probed.
                    if let boot, !self.store.checkBoot(s.id, bootID: boot) { continue }
                    guard let w = s.windowIndex else { continue }
                    // Another window at the index (ours closed): unbound too.
                    if let wid = windowIDs[w], !self.store.checkWindow(s.id, windowID: wid) { continue }
                    guard let p = lines[w] else { continue }
                    // A new agent run in the tab of one that had exited:
                    // let go — the roster adopts it as a session of its own.
                    if p.alive, let pr = procs[w],
                       !self.store.checkAgentProcess(s.id, start: pr.start, pid: pr.pid, uptime: pr.uptime) {
                        BACDebug.log("sessions", "“\(s.title)”: a new agent was started in tab \(w) — a new session")
                        continue
                    }
                    self.apply(p, to: s)
                }
            }
        }
    }

    /// An archived or deleted session whose tab is back (its workspace was
    /// asleep when it was put away, and just woke): both meant "end it" —
    /// but only a tab provably its own (`archivedTabVerdict`), judged on
    /// the probe just taken, never a cached one: a tab killed and replaced
    /// at the same index between two probes is a newcomer. A deleted one
    /// keeps its binding until the roster drops the tab — that's what
    /// purges it.
    private func reapArchived(entry: SessionListModel.VMEntry, boot: String?, windowIDs: [Int: String]) {
        let profileID = entry.id
        guard let delegate, entry.model.rosterLive else { return }
        for s in store.sessions where s.profileID == profileID && (s.isArchived || s.isDeleted) {
            guard let w = s.windowIndex, let tab = entry.model.tabs.first(where: { $0.index == w })
            else { continue }
            let owned = tab.worktreeBranch.map {
                delegate.codingTaskOwnsLiveTab(profileID: profileID, branch: $0)
            } ?? false
            switch Self.archivedTabVerdict(sessionBoot: s.bootID, probeBoot: boot,
                                           sessionWindowID: s.windowID, probeWindowID: windowIDs[w],
                                           sessionDisplay: s.launchDisplay, tabDisplay: tab.display,
                                           taskOwned: owned) {
            case .wait:
                continue
            case .unbind:
                BACDebug.log("sessions", "\(s.isDeleted ? "deleted" : "archived") “\(s.title)”: tab \(w) is someone else's now — letting go")
                store.unbind(s.id)
            case .end:
                if s.isDeleted {
                    killTabIfShown(s)
                } else {
                    BACDebug.log("sessions", "archived “\(s.title)” is back — ending it")
                    close(s.id)
                }
            }
        }
    }

    // MARK: Folders

    private var lastFolderProbeAt: [UUID: Date] = [:]
    private var folderProbing: Set<UUID> = []
    private static let folderProbeEvery: TimeInterval = 30

    /// Every so often, ask each running workspace whether the folders its
    /// sessions live in are still there. A deleted folder greys the session
    /// out — readable, not resumable — until it shows up again.
    func probeFolders(entries: [SessionListModel.VMEntry]) {
        guard let delegate else { return }
        let now = Date()
        for entry in entries {
            let mine = store.sessions.filter { $0.profileID == entry.id && !$0.isLaunching && $0.cwd != "~" }
            let paths = Array(Set(mine.map { SessionHome.guestPath($0.cwd) })).sorted()
            guard !paths.isEmpty, !folderProbing.contains(entry.id),
                  now.timeIntervalSince(lastFolderProbeAt[entry.id] ?? .distantPast) > Self.folderProbeEvery
            else { continue }
            folderProbing.insert(entry.id)
            lastFolderProbeAt[entry.id] = now
            let profileID = entry.id
            let quoted = paths.map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }
                .joined(separator: " ")
            let cmd = "for p in \(quoted); do if [ -d \"$p\" ]; then printf '1\\t%s\\n' \"$p\"; "
                + "else printf '0\\t%s\\n' \"$p\"; fi; done"
            Task { [weak self] in
                defer { self?.folderProbing.remove(profileID) }
                guard let out = try? await delegate.guestExec(profileID: profileID, command: cmd, timeout: 10),
                      let self else { return }
                var exists: [String: Bool] = [:]
                for line in out.split(whereSeparator: \.isNewline) {
                    let parts = line.split(separator: "\t", maxSplits: 1)
                    guard parts.count == 2 else { continue }
                    exists[String(parts[1])] = parts[0] == "1"
                }
                guard !exists.isEmpty else { return }
                for s in self.store.sessions where s.profileID == profileID {
                    guard let there = exists[SessionHome.guestPath(s.cwd)] else { continue }
                    // Flip only on a change: gone → back, or here → gone.
                    if (s.folderMissing == true) == there {
                        self.store.mutate(s.id) { $0.folderMissing = there ? nil : true }
                    }
                }
            }
        }
    }

    // MARK: Changes in the folder

    private var lastChangesProbeAt: [UUID: Date] = [:]
    private var changesProbing: Set<UUID> = []
    private static let changesProbeEvery: TimeInterval = 10

    /// Every so often, ask each running workspace whether the folders of
    /// its live sessions carry changes: uncommitted work when the folder is
    /// in a git repository (untracked files included, ignored ones not),
    /// else any file written since the session began — this run of it, a
    /// resume starts over. Hidden folders and node_modules don't count:
    /// agents keep their own state in dotfolders, and dependency trees
    /// churn. The windows pop the Files pane the first time a session
    /// reads dirty; a folder that reads clean again (a commit) re-arms it.
    func probeChanges(entries: [SessionListModel.VMEntry]) {
        guard let delegate else { return }
        let now = Date()
        for entry in entries {
            let live = store.sessions.filter {
                $0.profileID == entry.id && $0.windowIndex != nil && !$0.isArchived && !$0.isDeleted
            }
            guard !live.isEmpty, !changesProbing.contains(entry.id),
                  now.timeIntervalSince(lastChangesProbeAt[entry.id] ?? .distantPast) > Self.changesProbeEvery
            else { continue }
            changesProbing.insert(entry.id)
            lastChangesProbeAt[entry.id] = now
            let profileID = entry.id
            let cmd = Self.changesProbeCommand(live.map { s in
                (key: s.id.uuidString, path: SessionHome.guestPath(s.cwd),
                 since: max(s.createdAt, s.resumedAt ?? .distantPast))
            })
            Task { [weak self] in
                defer { self?.changesProbing.remove(profileID) }
                guard let out = try? await delegate.guestExec(profileID: profileID, command: cmd, timeout: 20),
                      let self else { return }
                let verdicts = Self.parseChangesProbe(out)
                for s in self.store.sessions where s.profileID == profileID {
                    guard let dirty = verdicts[s.id.uuidString] else { continue }
                    if dirty, s.changesSeenAt == nil {
                        BACDebug.log("sessions", "“\(s.title)”: changes in \(s.cwd)")
                        self.store.mutate(s.id) { $0.changesSeenAt = Date() }
                    } else if !dirty, s.changesSeenAt != nil {
                        self.store.mutate(s.id) { $0.changesSeenAt = nil }
                    }
                }
            }
        }
    }

    /// One line per target: `key<TAB>1` when its folder carries changes,
    /// `key<TAB>` when it reads clean — or can't be read at all (a missing
    /// folder is no reason to pop anything). Inside a repository git has
    /// the say (`status` on the folder's subtree); elsewhere the first file
    /// newer than `since` settles it, hidden folders and node_modules
    /// pruned, with a cap so a huge tree can't hold the probe up.
    static func changesProbeCommand(_ targets: [(key: String, path: String, since: Date)]) -> String {
        targets.map { t in
            let q = "'" + t.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
            let epoch = Int(t.since.timeIntervalSince1970)
            return "p=\(q); if git -C \"$p\" rev-parse --is-inside-work-tree >/dev/null 2>&1; then "
                + "r=$( { \(RepoGitPrograms.off("\"$p\""))git -C \"$p\" status --porcelain --ignore-submodules=dirty -- . 2>/dev/null\(RepoGitPrograms.statusFailed); \(RepoGitPrograms.dirtySubmodules("\"$p\"")) } | head -c1); else "
                + "r=$(timeout 8 find \"$p\" -mindepth 1 \\( -name '.*' -o -name node_modules \\) -prune "
                + "-o -type f -newermt '@\(epoch)' -print -quit 2>/dev/null); fi; "
                + "printf '%s\\t%s\\n' '\(t.key)' \"${r:+1}\""
        }.joined(separator: "; ")
    }

    /// Key → dirty, for every line the probe answered.
    static func parseChangesProbe(_ out: String) -> [String: Bool] {
        var verdicts: [String: Bool] = [:]
        for line in out.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
            guard let key = parts.first, !key.isEmpty else { continue }
            verdicts[String(key)] = parts.count == 2 && parts[1] == "1"
        }
        return verdicts
    }

    /// A file on its way in ("wake", FolderUpload.waking: the first request
    /// of a copy) starts a workspace that is off or suspended, as a message
    /// does, and waits for its guest.
    func ensureUp(for op: [String: Any], in profileID: UUID, remotely: Bool = false) async throws {
        // (nil: not one of this host's workspaces — an attached machine.)
        guard op["wake"] as? Bool == true, delegate?.workspaceUp(profileID) != nil else { return }
        guard await ensureUp(profileID, remotely: remotely) else { throw DidNotStart() }
    }
    struct DidNotStart: LocalizedError {
        var errorDescription: String? {
            NSLocalizedString("The workspace did not start in time", comment: "session resume")
        }
    }

    /// The workspace is reachable — booting or resuming it first when it
    /// isn't. The interactive start, alerts and all, when this is the user's
    /// own click; `quietly` for what an agent set off (a delegate elsewhere,
    /// a peer woken for a notice): no prompts, and the booted workspace
    /// stays off the stage — the user is looking at something else;
    /// `remotely` for a fat client's click: the start's prompts go to that
    /// client (`PendingPromptBroker`), never a modal on this Mac. Time the
    /// client spends on such a prompt doesn't count against the boot.
    /// Whether a boot wait goes on: within its deadline; past it, while the
    /// guest's sentry was loading within `settleGrace`, up to the cap.
    static func bootGoesOn(now: Date, deadline: Date, sentryCap: Date, lastLoading: Date?) -> Bool {
        if now < deadline { return true }
        guard now < sentryCap, let last = lastLoading else { return false }
        return now < last.addingTimeInterval(BootBudget.settleGrace)
    }

    func ensureUp(_ profileID: UUID, quietly: Bool = false, remotely: Bool = false) async -> Bool {
        guard let delegate else { return false }
        // Being stopped (Memory saver's idle shutdown, most often): its guest
        // still answers for a few seconds, and what's typed then dies with
        // it. Wait the stop out, then boot it again below.
        let stopDeadline = Date().addingTimeInterval(90)
        while delegate.workspaceStopping(profileID), Date() < stopDeadline, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        if !delegate.workspaceStopping(profileID),
           (try? await delegate.guestExec(profileID: profileID, command: "true", timeout: 5)) != nil {
            return true
        }
        if !pendingBoots.contains(profileID) {
            pendingBoots.insert(profileID)
            if quietly {
                delegate.startProfileQuietly(profileID)
            } else if remotely {
                delegate.startProfileRemotely(profileID)
            } else {
                delegate.startProfile(profileID)
            }
        }
        defer { pendingBoots.remove(profileID) }
        var deadline = Date().addingTimeInterval(Self.bootTimeout)
        // A guest still loading a required kernel sentry is still booting:
        // waited out up to the sentry's worst case (BootBudget.workspace).
        let sentryCap = Date().addingTimeInterval(Self.bootTimeout + KernelSentryService.loadBudget)
        // Cancelled, the sleep throws at once: without this check the loop
        // execs into the machine back to back until the boot timeout.
        // When the guest last said its sentry was loading: past the deadline
        // the boot goes on while it does, and `settleGrace` after (the server
        // it then starts) — as BootBudget, sampled every turn.
        var lastLoading: Date?
        while !Task.isCancelled {
            let now = Date()
            if BootBudget.sentryLoading(profileID) { lastLoading = now }
            guard Self.bootGoesOn(now: now, deadline: deadline, sentryCap: sentryCap, lastLoading: lastLoading)
            else { break }
            try? await Task.sleep(nanoseconds: Self.bootPollInterval)
            if remotely, PendingPromptBroker.shared.hasPending(profileID: profileID) {
                deadline = Date().addingTimeInterval(Self.bootTimeout)
            }
            if (try? await delegate.guestExec(profileID: profileID, command: "true", timeout: 5)) != nil {
                return true
            }
            // A quiet start that hit a gate nobody's there to answer says so
            // at once rather than after the timeout.
            if quietly, delegate.unattendedLaunchRefusal(profileID) != nil { return false }
        }
        return false
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
