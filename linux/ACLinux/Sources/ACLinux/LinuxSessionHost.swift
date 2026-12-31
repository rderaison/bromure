import Foundation
import NIOConcurrencyHelpers

/// The shared agent-session engine's host on a Linux server (macOS: the app
/// delegate). A workspace is a VM record with a Profile (DaemonProfiles);
/// its guest is reached through the daemon's GuestShell; its tab roster is
/// the one agentd writes to the outbox (tabs.txt), kept as a TabsModel per
/// running workspace whenever /state is built.
// @port-skip linux-only: ACAppDelegate's AgentSessionHost conformance, for the daemon
@MainActor
final class LinuxSessionHost: AgentSessionHost {
    /// Set once, at daemon start.
    static var shared: LinuxSessionHost?
    /// The running workspaces, kept by the daemon as VMs come and go (macOS:
    /// the app's running sessions).
    nonisolated static let running = NIOLockedValueBox<Set<UUID>>([])
    /// The workspaces mid in-place reboot (the daemon's reboots under way:
    /// Daemon.publishRebooting), and when each one's last reboot ended. One
    /// that ended counts until the new tmux server's roster arrives
    /// (rebootInProgress).
    nonisolated static let reboots = NIOLockedValueBox<(now: Set<UUID>, ended: [UUID: Date])>(([], [:]))
    /// The workspaces whose guest has stopped answering (Daemon.observeGuestLiveness).
    nonisolated static let unresponsive = NIOLockedValueBox<Set<UUID>>([])
    /// The workspaces whose stop is under way (Daemon.publishStopping).
    nonisolated static let stoppingNow = NIOLockedValueBox<Set<UUID>>([])

    private(set) weak var daemon: Daemon?
    /// The registration sign-in in flight (LinuxRegistration; macOS:
    /// ACAppDelegate.claudeRegistration).
    var registration: LinuxRegistrationState?
    let stateDir: String
    /// Running workspaces' rosters (nil: not running, as macOS's "attached").
    private(set) var tabs: [UUID: TabsModel] = [:]
    /// The proxy sign-ins in flight, one per workspace (ProxySignInHost).
    var proxySignIns: [UUID: ProxySignIn] = [:]
    /// The session list as macOS's window keeps it, without the window
    /// (refreshSidebar): what the Switchboard and the dispatcher read a
    /// session's state from.
    let listModel = SessionListModel()
    /// Tests: stands in for the guest (guestExec).
    var guestExecForTesting: ((String) async throws -> String)?

    // @port-skip linux-only: daemon wiring
    init(daemon: Daemon, stateDir: String) {
        self.daemon = daemon
        self.stateDir = stateDir
    }

    /// From the daemon, as it builds /state: a workspace's roster, or nil
    /// when it isn't running.
    // @port-skip linux-only: Linux keeps TabsModel from the outbox roster (macOS: the session's live model)
    func updateRoster(_ id: UUID, _ roster: [GuestTab]?) {
        guard let roster else { tabs[id] = nil; return }
        let model = tabs[id] ?? TabsModel()
        // Booting: agentd hasn't written its roster yet. macOS's session
        // model holds a placeholder shell pill then (window 0, not live), so
        // a launch's tab baseline is 0, never -1: the workspace's own shell
        // is never taken for the launch's tab (AgentSessionStore.launchTab).
        guard !roster.isEmpty else {
            if !model.rosterLive, model.tabs.isEmpty { model.tabs = [TabsModel.Tab(label: "shell")]; model.activeIndex = 0 }
            tabs[id] = model
            return
        }
        // A tab keeps its id while its index lives (macOS's sessionEntries):
        // reconcile tells tabs apart by it.
        let ids = Dictionary(model.tabs.map { ($0.index, $0.id) }, uniquingKeysWith: { a, _ in a })
        model.tabs = roster.map {
            TabsModel.Tab(label: $0.label, index: $0.index, containerID: $0.containerID, cwd: $0.cwd,
                          worktreeBranch: $0.worktreeBranch, parentBranch: $0.parentBranch,
                          rootRepo: $0.rootRepo, display: $0.display, repoRoot: $0.repoRoot,
                          windowID: $0.windowID, id: ids[$0.index] ?? UUID())
        }
        for tab in model.tabs { tab.agentStatus = agentStatus[id]?[tab.index] ?? .done }
        model.activeIndex = roster.firstIndex(where: \.active) ?? 0
        // Mid in-place reboot the roster is the previous tmux server's:
        // nothing to bind a session to, or judge one by, until the new server
        // reports (macOS: SessionPane.rebootRequested).
        model.rosterLive = !rebootInProgress(for: id)
        tabs[id] = model
    }

    /// The daemon's reboots under way now (a guest going down for one, or
    /// between its stop and its boot).
    // @port-skip linux-only: the daemon's side of SessionPane.rebootRequested
    nonisolated static func noteRebooting(_ ids: Set<UUID>) {
        reboots.withLockedValue { r in
            let now = Date()
            for id in r.now where !ids.contains(id) { r.ended[id] = now }
            r.now = ids
        }
    }

    /// Whether the workspace's guest is mid in-place reboot: the daemon's
    /// reboot is under way, or done but the new tmux server hasn't written its
    /// roster yet (the outbox keeps the previous boot's until agentd's next
    /// publish, every 0.7 s once it runs).
    // partial: the reboot's end is the first roster written after the daemon's reboot ended (macOS: applyTabList after relaunchVM)
    // @port ACAppDelegate.rebootInProgress(for: Profile.ID) h=477c46dea6f0565b @54d49a7bd
    func rebootInProgress(for id: Profile.ID) -> Bool {
        let (rebooting, ended) = Self.reboots.withLockedValue { ($0.now.contains(id), $0.ended[id]) }
        if rebooting { return true }
        guard let ended else { return false }
        let file = stateDir + "/vms/" + id.uuidString.lowercased() + "/outbox/tabs.txt"
        guard let m = (try? FileManager.default.attributesOfItem(atPath: file))?[.modificationDate] as? Date,
              m > ended, !GuestOutbox.parseRoster(GuestOutbox.read(file) ?? "").isEmpty else { return true }
        // The new server reported.
        Self.reboots.withLockedValue { r in if r.ended[id] == ended { r.ended[id] = nil } }
        return false
    }

    /// Bind launching sessions to their tabs, end those whose tab went away,
    /// adopt unregistered agent tabs (AgentSessionStore.reconcile), from the
    /// running workspaces' rosters; macOS does it from its session list.
    /// Then the liveness probe (which agent runs in which tab: what a
    /// delegation notice waits for before it's typed), as macOS's session
    /// list timer does (UnifiedSessionWindow.startSessionReconcile).
    // @port ACAppDelegate.sessionEntries(for: SessionListModel) h=d3d1be5481455960 @fd8ef06cc
    func reconcileSessions() {
        let all = ProfileStore().loadAll()
        let profiles = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let entries: [SessionListModel.VMEntry] = Self.running.withLockedValue { $0 }.sorted { $0.uuidString < $1.uuidString }
            .compactMap { id in
                guard let p = profiles[id], let model = tabsModel(for: id), !model.tabs.isEmpty else { return nil }
                return SessionListModel.VMEntry(id: id, name: p.name, accentHex: p.color.hexInUI, model: model)
            }
        SessionStores.shared?.sessions.reconcile(entries: entries)
        SessionStores.shared?.engine?.probeLiveness(entries: entries)
        scanLiveSessions()
        refreshSidebar(workspaces: entries, profiles: all)
    }

    /// The list model's rows (every workspace and its run state, and the
    /// attached machines, a row always) and its tab entries (the running
    /// workspaces', and a connected machine's roster). An entry keeps its
    /// object while its roster does.
    // partial: a workspace runs or it doesn't (no booting or suspended: both read as asleep); no window
    // @port ACAppDelegate.refreshSidebar() h=2f14e5f40d61b12c @a6207770d
    func refreshSidebar(workspaces: [SessionListModel.VMEntry], profiles: [Profile], machines: [AttachedMachine]? = nil) {
        let running = Self.running.withLockedValue { $0 }
        let machines = machines ?? (LinuxMachines.shared?.attached.values).map(Array.init) ?? []
        let sorted = machines.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let rows = profiles.map { p in
            SessionListModel.ProfileRow(id: p.id, name: p.name, accentHex: p.color.hexInUI,
                                        state: running.contains(p.id) && !LinuxMemorySaver.isShuttingDown(p.id) ? .running : .off,
                                        compromised: Daemon.isCompromised(p, store: ProfileStore()),
                                        squelch: p.squelch.enabled,
                                        squelchSummary: SquelchLedger.shared.summary(p.id),
                                        notes: p.comments)
        } + sorted.map { m in
            SessionListModel.ProfileRow(id: m.id, name: m.name, accentHex: m.accentHex,
                                        state: m.connected ? .running : .off, compromised: false)
        }
        if listModel.profileRows != rows { listModel.profileRows = rows }
        refreshShieldState(profiles)
        let ids = Set(sorted.map(\.id))
        if listModel.machineIDs != ids { listModel.machineIDs = ids }
        let old = Dictionary(listModel.entries.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let wanted = workspaces + sorted.filter(\.connected).map {
            SessionListModel.VMEntry(id: $0.id, name: $0.name, accentHex: $0.accentHex, model: $0.tabsModel)
        }
        let entries = wanted.map { e in old[e.id].flatMap { $0.model === e.model ? $0 : nil } ?? e }
        if listModel.entries.map(ObjectIdentifier.init) != entries.map(ObjectIdentifier.init) { listModel.entries = entries }
    }

    /// What the workspace's guest last said of its memory (`vmstat.txt` in its
    /// outbox, as GuestOutbox reads it for /state), when it said it (the
    /// file's date); nil while it isn't running here.
    // partial: mem_psi_some/full read from vmstat.txt on demand
    // @port ACAppDelegate.wireSandboxCallbacks(_: UbuntuSandboxVM) / sandbox.onVMMemoryPressure h=31997a9579511c59 @d3ebbda2
    // partial: read from outbox vmstat.txt on demand
    // @port ACAppDelegate.guestMemoryReport(for: Profile.ID) h=abd82d8412d93dfa @8b218a94
    func guestMemoryReport(for id: Profile.ID) -> GuestMemoryReport? {
        guard Self.running.withLockedValue({ $0.contains(id) }) else { return nil }
        let path = stateDir + "/vms/" + id.uuidString.lowercased() + "/outbox/vmstat.txt"
        guard let raw = GuestOutbox.read(path),
              let at = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date else { return nil }
        var used = 0, total = 0, some = 0.0, full = 0.0
        for line in raw.split(whereSeparator: \.isNewline) {
            let p = line.split(separator: " ")
            guard p.count == 2 else { continue }
            switch p[0] {
            case "mem_used_kb": used = Int(p[1]) ?? 0
            case "mem_total_kb": total = Int(p[1]) ?? 0
            case "mem_psi_some": some = GuestOutboxReports.vitalsNumber(String(p[1]), in: GuestOutboxReports.percentRange)
            case "mem_psi_full": full = GuestOutboxReports.vitalsNumber(String(p[1]), in: GuestOutboxReports.percentRange)
            default: break
            }
        }
        guard total > 0 else { return nil }
        return GuestMemoryReport(unresponsive: Self.unresponsive.withLockedValue { $0.contains(id) }, at: at,
                                 snapshot: GuestMemorySnapshot(availableKB: total - used, totalKB: total,
                                                               pressureSome: some, pressureFull: full))
    }

    /// Which workspaces run unsandboxed (no egress policy), for the list's
    /// shield (macOS: refreshShieldState, also on every governance change).
    // @port ACAppDelegate.refreshShieldState() h=906ffb641e9b8c4e @f127f8ab
    func refreshShieldState(_ profiles: [Profile]) {
        let unsandboxed = Self.unsandboxedIDs(profiles)
        if listModel.unsandboxedProfileIDs != unsandboxed { listModel.unsandboxedProfileIDs = unsandboxed }
    }

    // @port ACAppDelegate.static unsandboxedIDs(_: [Profile]) h=9612b35dbe87e5fd @f127f8ab
    nonisolated static func unsandboxedIDs(_ profiles: [Profile]) -> Set<Profile.ID> {
        Set(profiles.filter { !$0.restrictsEgress }.map(\.id))
    }

    /// What the guest's hooks last said per workspace and window (macOS:
    /// RunningSession.agentStatus).
    private var agentStatus: [UUID: [Int: AgentStatus]] = [:]
    /// Each running workspace's tool-call logs, by file (the outbox's and
    /// agent/'s same-named logs keep their own offsets).
    private var toolLogs: [UUID: [String: AgentToolLog]] = [:]
    /// Where the outbox poll is in each running guest's outbox.
    var outboxCursors: [UUID: GuestOutboxCursors] = [:]

    /// The guest's hook reports, `agent-status-<window>.txt` in the outbox or
    /// its hooks' folder (one-shot: read, then removed): line 1 the signal, line 2 the hook's
    /// conversation, which may move the report to its own tab (Codex's
    /// shared server). macOS: UbuntuSandboxVM's outbox poll + onAgentStatus.
    // @port UbuntuSandboxVM.static isAgentHookFile(_: String) h=e13963421f41cba6 @132bb730
    // @port ACAppDelegate.wireSandboxCallbacks(_: UbuntuSandboxVM) / sandbox.onAgentStatus h=45c2330337ef41e3 @3cef39a20
    func readAgentStatus(_ slices: [UUID: GuestOutboxSlice]? = nil) {
        guard let store = SessionStores.shared?.sessions else { return }
        let fm = FileManager.default
        for (id, slice) in slices ?? outboxSlices() {
            for (dir, name) in slice.hookFiles where name.hasPrefix("agent-status-") && name.hasSuffix(".txt") {
                let raw = GuestOutbox.read(dir + name)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                try? fm.removeItem(atPath: dir + name)
                // A hand-in's own file (agent-status-<win>-handin-<nonce>.txt) too.
                guard let index = AgentStatus.reportWindow(fileName: name), !raw.isEmpty,
                      let status = AgentStatus(signal: raw) else { continue }
                let lines = raw.split(whereSeparator: \.isNewline)
                let conversation = lines.count > 1 ? String(lines[1]).trimmingCharacters(in: .whitespaces) : nil
                guard let route = AgentSessionStore.statusRoute(index: index, conversation: conversation,
                                                                profileID: id, sessions: store.sessions) else { continue }
                let w = route.window
                let branch = Self.turnBranch(signal: raw, filedUnder: index, route: route)
                setTabAgentStatus(id, index: w, status, turnEnded: AgentStatus.endsTurn(signal: raw),
                                  reportedBranch: branch,
                                  routedTab: branch == nil && w != index ? route.owner.flatMap(TabIdentity.init) : nil,
                                  handIn: AgentStatus.handsIn(signal: raw))
                // Line 3, at a turn's end: the tab's /ship watch, if any.
                if case .some(let ref) = ClaudeShip.watch(inStatus: raw),
                   let s = store.session(profileID: id, windowIndex: w) {
                    store.setShipWatch(s.id, ref)
                    ShipWatchAwake.shared.refresh()
                }
            }
        }
    }

    /// The agents' PreToolUse hooks' reports, `agent-tool-<window>.jsonl` in
    /// the outbox or its hooks' folder: each tool call before it runs, with
    /// its provider id and the agent's pid, read a bounded window at a time
    /// (AgentToolLog). macOS: UbuntuSandboxVM's outbox poll + onAgentToolCall.
    // partial: passes SessionStores.sessions.hostLaunchedWindows to PolicySteering.noteAgent inline
    // @port ACAppDelegate.hostAgentWindows(profileID: UUID) h=d73139a6d6491a11 @a32a5505
    func readAgentToolCalls(_ slices: [UUID: GuestOutboxSlice]? = nil) {
        let running = Self.running.withLockedValue { $0 }
        for id in toolLogs.keys where !running.contains(id) { toolLogs[id] = nil }
        for (id, slice) in slices ?? outboxSlices() {
            var logs = toolLogs[id] ?? [:]
            for (dir, name) in slice.hookFiles where name.hasPrefix("agent-tool-") && name.hasSuffix(".jsonl") {
                let window = Int(name.dropFirst("agent-tool-".count).dropLast(".jsonl".count))
                let key = dir != slice.outbox ? SessionDisk.outboxAgentFolder + "/" + name : name
                var log = logs[key] ?? AgentToolLog()
                for line in log.read(URL(fileURLWithPath: dir + name)) {
                    Self.agentToolCall(line, window: window, profileID: id,
                                       hostWindows: SessionStores.shared?.sessions.hostLaunchedWindows(profileID: id) ?? [])
                }
                logs[key] = log
            }
            toolLogs[id] = logs
        }
    }

    /// One tool call an agent's hook reported: which tab the agent is (a
    /// policy note about a process in its tree goes to it; the host's own
    /// agent tabs come first when guest-written lines have filled every
    /// slot), and the call itself for the network lineage.
    // @port ACAppDelegate.wireSandboxCallbacks(_: UbuntuSandboxVM) / sandbox.onAgentToolCall h=df04b662320b9001 @2134fc7a
    nonisolated static func agentToolCall(_ line: Data, window: Int?, profileID pid: UUID, hostWindows: Set<Int>) {
        guard let o = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let id = o["tool_use_id"] as? String, !id.isEmpty else { return }
        if let window, let agentPid = o["pid"] as? Int {
            PolicySteering.shared.noteAgent(profileID: pid, pid: agentPid, window: window, hostWindows: hostWindows)
        }
        NetworkLineage.shared.noteToolCall(
            profileID: pid, id: String(id.prefix(128)), tool: o["tool"] as? String ?? "tool",
            command: (o["command"] as? String).map { String($0.prefix(4000)) }, reasoning: "",
            agentPid: o["pid"] as? Int, agent: o["agent"] as? String)
    }

    /// The provider refused a model call outright (401/402/403) for this VM:
    /// Codex fires no hook for a failed turn, so its tab sat "working"
    /// forever. Every Codex session mid-turn on the VM shares the refused
    /// credential: it needs the user. (The other agents report it themselves.)
    // partial: no pane on a server: the session records and their windows (macOS's no-pane branch)
    // @port ACAppDelegate.noteModelCallRefused(_: Profile.ID, status: Int) h=bf3156f72c8f0600 @d3ebbda2
    func noteModelCallRefused(_ id: UUID, status: Int) {
        guard [401, 402, 403].contains(status), let store = SessionStores.shared?.sessions else { return }
        let codexWindows = Set(store.sessions
            .filter { $0.profileID == id && !$0.hasEnded && $0.tool == .codex }
            .compactMap(\.windowIndex))
        for (index, st) in agentStatus[id] ?? [:] where st == .working && codexWindows.contains(index) {
            setTabAgentStatus(id, index: index, .needsInput)
        }
    }

    /// A tab's hook status, with what the macOS app delegate does around it:
    /// a turn that ended or a question is a reply (unread on clients), and a
    /// new turn means no dialog waits any more. `turnEnded` false: a done
    /// that is only the agent idle at its prompt (an interrupt, a session
    /// end, an idle notification): the tab shows it, no run or task finishes.
    /// `reportedBranch`: the branch the hook read from its own pane as the
    /// turn ended; it wins over the roster's (a tab closed since gave its
    /// index to the next, which the roster lists on its own branch).
    /// `routedTab`: a report re-routed here with no branch, the tab's own
    /// identity, to ask the guest when no roster has it.
    // partial: no pane on a server: the roster's tab model (macOS's no-pane branch)
    // @port ACAppDelegate.setTabAgentStatus(_: Profile.ID, index: Int, _: AgentStatus, turnEnded: Bool, reportedBranch: String?, routedTab: TabIdentity?, handIn: Bool) h=76b334bce650de87 @3cef39a20
    func setTabAgentStatus(_ id: UUID, index: Int, _ status: AgentStatus, turnEnded: Bool = true,
                           reportedBranch: String? = nil, routedTab: TabIdentity? = nil,
                           handIn: Bool = false) {
        guard let store = SessionStores.shared?.sessions else { return }
        let before = agentStatus[id]?[index]
        agentStatus[id, default: [:]][index] = status
        let s = store.session(profileID: id, windowIndex: index)
        if Self.isReply(from: before, to: status), let s { store.noteReply(s.id) }
        if status == .working, let s, s.awaitingAnswer == true { _ = store.setAwaitingAnswer(s.id, false) }
        // The phone's needs-input push (macOS: the detached session's path,
        // from the recorded status).
        reportPushTransition(id, index: index, from: before ?? .done, to: status)
        let tab = tabsModel(for: id)?.tabs.first(where: { $0.index == index })
        tab?.agentStatus = status
        guard status == .done else { return }
        // A finished tab may be an automation run (its transcript is saved,
        // its tab closed) or a coding task, which moves to Testing. A tab
        // the roster doesn't list yet (a turn that ended moments after the
        // tab opened) is still finished, on the branch the hook reported.
        if turnEnded {
            finishAgentTurn(id, index: index, branch: reportedBranch ?? tab?.worktreeBranch,
                            routedTab: routedTab, handIn: handIn)
        }
        // A request or a reply held while this agent worked goes now.
        if tab != nil { SessionStores.shared?.delegationEngine?.promptFreed(profileID: id, window: index) }
    }

    /// The branch a turn-end report names for the tab it is routed to. Not
    /// re-routed: the one the hook read from its own pane. Re-routed (Codex's
    /// shared server filed it under another tab): the hook's pane is that
    /// other tab, so its branch is not this one's -- the session the
    /// conversation picked has its own, set with its tab.
    // @port ACAppDelegate.static turnBranch(signal: String, filedUnder: Int, route: (window:Int,owner:AgentSession?)) h=f57872800ce68ab7 @a6207770d
    nonisolated static func turnBranch(signal: String, filedUnder index: Int,
                                       route: (window: Int, owner: AgentSession?)) -> String? {
        if route.window == index { return AgentStatus.reportedWorktree(signal: signal) }
        guard let b = route.owner?.worktreeBranch, b.hasPrefix("wt/") else { return nil }
        return b
    }

    /// A tab as the liveness probe last saw it: its tmux window id ("@12"),
    /// never reused while the tmux server lives, and the guest boot it was
    /// seen in. Both came from the guest: kept only in their own shapes.
    struct TabIdentity: Equatable, Sendable {
        let windowID: String, bootID: String
        // @port ACAppDelegate.TabIdentity.init(_: AgentSession) h=8d393855fbae20c5 @a6207770d
        init?(_ s: AgentSession) {
            guard let w = s.windowID, let b = s.bootID?.lowercased(),
                  w.range(of: #"^@[0-9]{1,9}$"#, options: .regularExpression) != nil,
                  b.range(of: #"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$"#,
                          options: .regularExpression) != nil else { return nil }
            windowID = w; bootID = b
        }
        /// Prints "<index> <@worktree>" for that window, in that boot only.
        // @port ACAppDelegate.TabIdentity.var lookup h=55889b178106e279 @a6207770d
        var lookup: String {
            "[ \"$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)\" = '\(bootID)' ] && "
                + "tmux display-message -p -t '\(windowID)' '#{window_index} #{@worktree}' 2>/dev/null"
        }
        /// The branch in `lookup`'s answer, when the window is still at `index`.
        // @port ACAppDelegate.TabIdentity.static branch(in: String, index: Int) h=b96a62e328fd701e @a6207770d
        static func branch(in answer: String, index: Int) -> String? {
            let parts = answer.trimmingCharacters(in: .whitespacesAndNewlines)
                .split(separator: " ", maxSplits: 1).map(String.init)
            guard parts.count == 2, Int(parts[0]) == index else { return nil }
            return AgentStatus.reportedWorktree(signal: "done\nworktree " + parts[1])
        }
    }

    /// A tab's turn ended: the automation run or coding task on its branch
    /// finishes. The branch is the one the hook read from its own pane as
    /// the turn ended, else the roster's (an older hook). Never what sits at
    /// the window index later: a tab that closed meanwhile gives its index
    /// to the next, and that tab's still-running run or task was finished
    /// (Finding CWE-362). A re-routed report (Codex's shared server) for a
    /// tab no roster lists yet asks the guest for the tab by its window id,
    /// only while it still sits at this index, in the same boot. No branch:
    /// nothing finishes.
    /// `askGuest`: runs a command in the workspace (tests stand in for the guest).
    // @port ACAppDelegate.finishAgentTurn(_: Profile.ID, index: Int, branch: String?, routedTab: TabIdentity?, handIn: Bool) h=8321edf2c68a6fbc @3cef39a20
    func finishAgentTurn(_ id: UUID, index: Int, branch: String?, routedTab: TabIdentity? = nil,
                         handIn: Bool = false,
                         askGuest: (@MainActor (String) async -> String?)? = nil) {
        func finish(_ branch: String) {
            SessionStores.shared?.automationEngine?.agentFinished(profileID: id, worktreeBranch: branch)
            SessionStores.shared?.codingTaskEngine?.agentFinished(profileID: id, worktreeBranch: branch,
                                                                  handIn: handIn)
        }
        if let branch { return finish(branch) }
        guard let tab = routedTab else {
            BACDebug.log("session", "turn ended in tab \(index) with no branch known: nothing finished")
            return
        }
        Task { @MainActor [weak self] in
            let out: String?
            if let askGuest { out = await askGuest(tab.lookup) }
            else { out = try? await self?.guestExec(profileID: id, command: tab.lookup, timeout: 8) }
            guard self != nil, let b = TabIdentity.branch(in: out ?? "", index: index) else { return }
            BACDebug.log("session", "routed turn end in tab \(index) (\(tab.windowID)): \(b)")
            finish(b)
        }
    }

    /// ACAppDelegate.isReply: a turn ended, or the agent started asking.
    // @port ACAppDelegate.static isReply(from: AgentStatus?, to: AgentStatus) h=6ddc87bfbf6acfe3 @d3ebbda2
    static func isReply(from before: AgentStatus?, to now: AgentStatus) -> Bool {
        switch now {
        case .done: return before == .working
        case .needsInput: return before != .needsInput
        case .working: return false
        }
    }

    /// Agents that report their own status through hooks; the others get it
    /// from the proxy's model traffic (macOS: ACAppDelegate.hookDrivenAgents).
    static let hookDrivenAgents: Set<String> = ["claude", "kimi", "codex", "grok", "omp", "hermes"]
    /// Each workspace's pending "done" after its model traffic went quiet.
    private var thinkingClearTasks: [UUID: Task<Void, Never>] = [:]
    /// When each workspace's tabs were last marked from its traffic: a busy
    /// stream re-reads the roster at most once a second (the clear still
    /// moves with every signal).
    private var lastActivityMark: [UUID: Date] = [:]

    /// Model traffic from a workspace (a request to a model host, a model
    /// WebSocket streaming): its hook-less agent tabs are working, and done
    /// once it's been quiet for 4 s.
    // partial: the roster re-read at most once a second per workspace (the outbox file, not a pane's model)
    // @port ACAppDelegate.noteAgentActivity(_: Profile.ID) h=919b14292ee9f216 @4237c02e
    func noteAgentActivity(_ id: UUID) {
        let now = Date()
        if now.timeIntervalSince(lastActivityMark[id] ?? .distantPast) >= 1 {
            lastActivityMark[id] = now
            setNonClaudeAgentTabs(id, .working)
        }
        thinkingClearTasks[id]?.cancel()
        thinkingClearTasks[id] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            self?.setNonClaudeAgentTabs(id, .done)   // only tabs still .working
            self?.thinkingClearTasks[id] = nil
            self?.lastActivityMark[id] = nil
        }
    }

    /// `status` on every hook-less agent tab of the workspace; a .done only
    /// on tabs still .working, which ends their turn (the card counts from
    /// now: no hook says so, and no reply to count).
    // @port ACAppDelegate.setNonClaudeAgentTabs(_: Profile.ID, _: AgentStatus) h=31ecc716d933f315 @4237c02e
    private func setNonClaudeAgentTabs(_ id: UUID, _ status: AgentStatus) {
        guard let model = tabsModel(for: id) else { return }
        let store = SessionStores.shared?.sessions
        for (tab, kind) in agentTabs(id, model) where !Self.hookDrivenAgents.contains(kind) {
            let current = agentStatus[id]?[tab.index] ?? tab.agentStatus
            if status == .done && current != .working { continue }
            if status == .done, let s = store?.session(profileID: id, windowIndex: tab.index) {
                store?.noteActive(s.id)
            }
            agentStatus[id, default: [:]][tab.index] = status
            tab.agentStatus = status
        }
    }

    /// The workspace's agent tabs with the tool each runs: its session's
    /// tool, else what the tab's labels name.
    // partial: no pane, so no agentHints (the tab labels are the fallback)
    // @port ACAppDelegate.agentTabs(of: SessionPane) h=9153af1f4d7d5d0d @4237c02e
    private func agentTabs(_ id: UUID, _ model: TabsModel) -> [(TabsModel.Tab, String)] {
        var sessionTools: [Int: String] = [:]
        for s in SessionStores.shared?.sessions.sessions ?? [] where s.profileID == id && !s.hasEnded {
            if let w = s.windowIndex { sessionTools[w] = s.tool.rawValue }
        }
        return model.tabs.compactMap { tab in
            (sessionTools[tab.index] ?? AgentLabel.agentKind(forLabel: tab.label)
                ?? AgentLabel.agentKind(forLabel: tab.shownLabel)).map { (tab, $0) }
        }
    }

    /// The agents' statuses in the workspace's live tabs (macOS: its
    /// RunningSession's agentStatus, filtered to its tabs), for Memory saver.
    // @port-skip linux-only: the session host's half of MemorySaverMonitor.snapshot
    func liveAgentStatuses(_ id: UUID) -> [AgentStatus] {
        let live = Set(tabs[id]?.tabs.map(\.index) ?? [])
        return (agentStatus[id] ?? [:]).filter { live.contains($0.key) }.map(\.value)
    }

    /// The hook statuses, for /state's tabs (macOS's automationVMList).
    // @port-skip linux-only: daemon /state plumbing
    func tabStatuses() -> [UUID: [Int: String]] { agentStatus.mapValues { $0.mapValues(\.rawValue) } }

    /// When each session's tab was last read (capped, a few seconds apart).
    private var lastScan: [UUID: Date] = [:]
    private var scanning: Set<UUID> = []

    /// What the beautified view tells the store on macOS, from the tab's
    /// screen (TerminalScan): an agent waiting on its sign-in screen
    /// (needsSignIn), or on a dialog (awaiting an answer), or stopped by its
    /// provider (providerError: `noteFailure`). On a server no pane is
    /// attached, so the host reads the tab itself.
    // @port-skip linux-only: the server-side half of the beautified view's loginPromptChanged / dialogPromptChanged / failureChanged
    private func scanLiveSessions(now: Date = Date()) {
        guard let store = SessionStores.shared?.sessions else { return }
        let up = Self.running.withLockedValue { $0 }
        for s in store.sessions where up.contains(s.profileID) && !s.hasEnded && !s.isArchived && !s.isDeleted {
            guard s.windowIndex != nil, !scanning.contains(s.id),
                  now.timeIntervalSince(lastScan[s.id] ?? .distantPast) >= 4 else { continue }
            lastScan[s.id] = now
            scanning.insert(s.id)
            Task { [weak self] in
                await self?.scanSession(s, in: store)
                self?.scanning.remove(s.id)
            }
        }
        lastScan = lastScan.filter { k, _ in store.session(k) != nil }
        failureReads = failureReads.filter { k, _ in store.session(k) != nil }
    }

    /// One session's tab, read and reported to the store.
    // @port-skip linux-only: scanLiveSessions, for one session
    func scanSession(_ s: AgentSession, in store: AgentSessionStore) async {
        guard let w = s.windowIndex,
              let screen = try? await guestExec(profileID: s.profileID,
                                                command: "tmux capture-pane -p -J -t bromure:\(w) | tail -n 45", timeout: 10)
        else { return }
        var prompt: TerminalPrompt?
        var banner: SessionFailure?
        switch TerminalScan.classify(screen, agent: s.tool.rawValue) {
        case .prompt(let p)?: prompt = p
        case .failure(let f)?: banner = f
        case nil: break
        }
        store.setNeedsSignIn(s.id, prompt?.kind == .login)
        _ = store.setAwaitingAnswer(s.id, Self.isDialog(prompt))
        await noteFailure(s, window: w, banner: banner, promptUp: prompt != nil, in: store)
    }

    /// A session's transcript tail as last read for its failure, and the
    /// file's stamp then: it's read again only once it changed.
    private var failureReads: [UUID: (stamp: String, items: [TranscriptItem])] = [:]

    /// The failure `s` stands on (`SessionFailure.standing`), to the store:
    /// "Usage limit reached", "Provider unreachable"... and Needs you. Its
    /// transcript is read only when there's something to weigh: a banner on
    /// the screen, a failure reported before, or an agent that says it needs
    /// the user (a refused turn whose banner has another wording).
    // @port-skip linux-only: the server-side half of the beautified view's failureChanged (scanTerminal, recordedFailure)
    private func noteFailure(_ s: AgentSession, window w: Int, banner: SessionFailure?, promptUp: Bool,
                             in store: AgentSessionStore) async {
        let status = agentStatus[s.profileID]?[w]
        guard banner != nil || status == .needsInput || store.session(s.id)?.providerError != nil else {
            failureReads[s.id] = nil
            return
        }
        // Unreadable: the last verdict stands.
        guard let out = try? await guestExec(profileID: s.profileID,
                                             command: Self.failureReadCommand(window: w, known: failureReads[s.id]?.stamp),
                                             timeout: 15) else { return }
        var items: [TranscriptItem] = []
        var onScreen = banner
        if let read = Self.parseFailureRead(out) {
            if let tail = read.tail {
                let agent = s.tool.rawValue
                items = await Task.detached(priority: .utility) { AgentTranscript.parse(tail, agent: agent) }.value
                failureReads[s.id] = (read.stamp, items)
            } else if let known = failureReads[s.id], known.stamp == read.stamp {
                items = known.items
            }   // else an empty file: nothing said yet
        } else {
            failureReads[s.id] = nil
            // No conversation to weigh the banner against: an agent whose
            // hooks say it's working may only have printed the words.
            if status == .working { onScreen = nil }
        }
        // Closed, or in another tab, since.
        guard let current = store.session(s.id), !current.hasEnded, current.windowIndex == w else { return }
        let failure = SessionFailure.standing(onScreen: onScreen, promptUp: promptUp,
                                              recorded: SessionFailure.recorded(in: items), items: items)
        store.setProviderError(s.id, failure.map(AgentSession.providerErrorKind))
    }

    /// The transcript the window's agent recorded as its own
    /// (`pinnedTranscriptBlock`): `STAMP <inode>-<size>-<mtime>`, then its
    /// last `failureTailBytes` unless the stamp is `known`; nothing without
    /// one. A cut first line is no record and is skipped.
    // @port-skip linux-only: noteFailure's read (macOS: the chat view's own transcript)
    nonisolated static func failureReadCommand(window: Int, known: String?) -> String {
        // From the guest, back into its shell: digits and dashes only.
        let known = known.flatMap { isStamp($0) ? $0 : nil } ?? ""
        return AgentSessionLocator.pinnedTranscriptBlock(window: String(window), into: "f")
            + "if [ -n \"$f\" ] && [ -f \"$f\" ]; then st=$(stat -L -c '%i-%s-%Y' \"$f\" 2>/dev/null); echo \"STAMP $st\"; "
            + "[ \"$st\" = '\(known)' ] || tail -c \(failureTailBytes) \"$f\" | iconv -f UTF-8 -t UTF-8 -c; fi"
    }
    nonisolated static let failureTailBytes = 262_144

    // @port-skip linux-only: failureReadCommand's stamp
    nonisolated private static func isStamp(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.count <= 80 && s.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2D }
    }

    /// `failureReadCommand`'s answer; `tail` nil: the file is as it was.
    // @port-skip linux-only: failureReadCommand's reply
    nonisolated static func parseFailureRead(_ out: String) -> (stamp: String, tail: Data?)? {
        guard out.hasPrefix("STAMP ") else { return nil }
        let line = out.prefix { !$0.isNewline }
        let stamp = String(line.dropFirst(6))
        guard isStamp(stamp) else { return nil }
        let rest = out[line.endIndex...].dropFirst()
        return (stamp, rest.isEmpty ? nil : Data(rest.utf8))
    }

    /// The prompts that wait on an answer (BeautifiedSessionView.isDialog).
    // @port-skip linux-only: BeautifiedSessionView.isDialog, which is in a SwiftUI file
    static func isDialog(_ p: TerminalPrompt?) -> Bool {
        switch p?.kind {
        case .picker?, .checklist?, .trust?: return true
        default: return false
        }
    }

    // MARK: The guest

    // @port-skip linux-only: AgentSessionHost over the daemon (ACAppDelegate.guestExec)
    func guestExec(profileID: Profile.ID, command: String, timeout: Int) async throws -> String {
        if let guestExecForTesting { return try await guestExecForTesting(command) }
        guard let daemon else { throw Daemon.GuestCommandError.unavailable("the daemon is stopping") }
        return try await daemon.guestExec(profileID: profileID, command: command, timeout: timeout)
    }

    // @port-skip linux-only: AgentSessionHost over the daemon (ACAppDelegate.guestFileOp)
    func guestFileOp(profileID: Profile.ID, op: [String: Any], timeout: Int) async throws -> [String: Any] {
        guard let daemon else { throw Daemon.GuestCommandError.unavailable("the daemon is stopping") }
        return try await daemon.guestFileOp(profileID: profileID, op: op, timeout: timeout)
    }

    /// The session's transcript from the guest, or from the attached
    /// machine it runs on.
    // @port ACAppDelegate.fetchSessionTranscript(_: AgentSession) h=fc500b26504a893e @9936e30c
    func fetchSessionTranscript(_ s: AgentSession) async -> String? {
        let cwd = SessionHome.guestPath(s.cwd)
        var pin = TranscriptPin.conversation(tool: s.tool.rawValue, id: s.agentTranscriptID)
        if s.tool == .kimi, let id = s.agentTranscriptID, AgentSessionLocator.isKimiSessionID(id) {
            pin.kimiSession = id
        } else if s.tool == .kimi, let store = LinuxMachines.shared?.attached[s.profileID]?.sessionStore ?? SessionStores.shared?.sessions {
            // Not pinned: at least never another session's own journal.
            pin.kimiExclude = store.kimiSessionsClaimed(profileID: s.profileID, besides: s.id)
        }
        guard let cmd = CodingTaskEngine.planTranscriptCommand(guestCwd: cwd, since: 0,
                                                               agent: s.tool.rawValue, pin: pin) else { return nil }
        guard let out = try? await guestExec(profileID: s.profileID, command: cmd, timeout: 20), !out.isEmpty else { return nil }
        return out
    }

    /// A worktree command for the guest, queued in the outbox as macOS does.
    // @port ACAppDelegate.automationWorktreeCommand(profileNameOrID: String, action: String, args: [String]) h=671dcd9c1a40fa03 @9936e30c
    // partial: the shared GuestCommand.line/arg does the base64 encoding
    // @port ACAppDelegate.b64(_: String) h=515bc6019715ca11 @d3ebbda2
    // partial: action "create"
    // @port ACAppDelegate.requestCreateWorktree(cwd: String, slug: String, display: String, tool: String, prompt: String?, in: SessionPane) h=6a06ff927c5acff4 @d3ebbda2
    // partial: action "merge"
    // @port ACAppDelegate.requestMergeWorktree(sourceBranch: String, targetBranch: String, mainRoot: String, display: String, tool: String, in: SessionPane) h=60f975b6c88e3e69 @d3ebbda2
    // partial: action "pr"
    // @port ACAppDelegate.requestWorktreePR(sourceBranch: String, targetBranch: String, mainRoot: String, display: String, tool: String, in: SessionPane) h=b2191bf48bd36f30 @d3ebbda2
    // partial: action "remove"
    // @port ACAppDelegate.requestRemoveWorktree(mainRoot: String, branch: String, in: SessionPane) h=37c22337040fd1f9 @d3ebbda2
    // partial: action "resolve"
    // @port ACAppDelegate.requestResolveWorktree(dir: String, tool: String, in: SessionPane) h=9b8e5281fefd5b0c @d3ebbda2
    // partial: action "terminal"
    // @port ACAppDelegate.requestAttachTerminal(mainRoot: String, branch: String, in: SessionPane) h=4e227ce90c80aa4c @d3ebbda2
    func automationWorktreeCommand(profileNameOrID: String, action: String, args: [String]) -> Bool {
        guard let id = UUID(uuidString: profileNameOrID) ?? profileID(named: profileNameOrID),
              Self.running.withLockedValue({ $0.contains(id) }),
              let line = GuestCommand.line(action: action, args: args) else { return false }
        let file = stateDir + "/vms/" + id.uuidString.lowercased() + "/outbox/cmd-\(UUID().uuidString).txt"
        return (try? (line + "\n").write(toFile: file, atomically: true, encoding: .utf8)) != nil
    }

    // @port-skip linux-only: AgentSessionHost over the daemon
    func pushCodexAuth(profileID: UUID) async -> Bool { await daemon?.pushCodexAuth(profileID: profileID) ?? false }

    // @port-skip linux-only: AgentSessionHost over the daemon
    func pushClaudeStandIn(profileID: UUID) async -> Bool { await daemon?.pushClaudeStandIn(profileID: profileID) ?? false }

    // MARK: The workspace

    // @port ACAppDelegate.profile(for: Profile.ID) h=f919764680593622 @d3ebbda2
    // @port ACAppDelegate.currentProfile(_: Profile.ID) h=f919764680593622 @d3ebbda2
    func profile(for id: Profile.ID) -> Profile? { ProfileStore().loadAll().first { $0.id == id } }

    // @port-skip linux-only: a profile id by name
    private func profileID(named name: String) -> UUID? {
        ProfileStore().loadAll().first { $0.name.lowercased() == name.lowercased() }?.id
    }

    /// Boots the workspace (all three: a server has no screen to ask on); an
    /// agent's start (quietly) is unattended, as on macOS.
    // @port ACAppDelegate.startProfile(_: Profile.ID) h=83c121486007eef5 @d3ebbda2
    func startProfile(_ id: Profile.ID) { boot(id) }
    // @port ACAppDelegate.startProfileQuietly(_: Profile.ID) h=003256bcbc951b64 @d3ebbda2
    func startProfileQuietly(_ id: Profile.ID) { boot(id, unattended: true) }

    /// Being stopped (a stop under way, or Memory saver's idle shutdown): its
    /// guest may still answer, but not for long.
    // @port ACAppDelegate.workspaceStopping(_: Profile.ID) h=59653277b7a8d8a8 @0c733b453
    func workspaceStopping(_ id: Profile.ID) -> Bool {
        Self.stoppingNow.withLockedValue { $0.contains(id) } || LinuxMemorySaver.isShuttingDown(id)
    }
    /// Whether workspace `id` is up (running, not being stopped); nil when
    /// it isn't one of this server's. The Switchboard reads the list model
    /// first, which the daemon always has: this is its fallback.
    /// An attached Mac isn't one of its VMs either: it can't say, up or not.
    // @port ACAppDelegate.workspaceUp(_: Profile.ID) h=af89733e35510b28 @1520d23d7
    func workspaceUp(_ id: Profile.ID) -> Bool? {
        guard profile(for: id) != nil, !isAttachedMachine(id) else { return nil }
        return Self.running.withLockedValue { $0.contains(id) } && !workspaceStopping(id)
    }
    // @port-skip linux-only: Daemon.startWorkspace
    func startProfileRemotely(_ id: Profile.ID) { boot(id) }
    /// Boots the workspace; a boot that fails is the workspace's refusal
    /// (unattendedLaunchRefusal) until the next attempt.
    // partial: records launchRefusals[id] + stderr when a boot fails
    // @port ACAppDelegate.refuseUnattendedLaunch(_: Profile, _: String) h=56323227c6445fc0 @d3ebbda2
    // partial: no alert on a server, attended or not: every failed boot is recorded and logged
    // @port ACAppDelegate.reportLaunchFailure(_: Profile, _: Error, unattended: Bool) h=de870a6e6d922dea @70394ddf0
    func boot(_ id: UUID, unattended: Bool = false) {
        launchRefusals[id] = nil
        Task { @MainActor [weak self, weak daemon] in
            guard let why = await daemon?.startWorkspace(id, unattended: unattended) else { return }
            self?.launchRefusals[id] = why
            FileHandle.standardError.write(Data("bromure-ac daemon: workspace \(id.uuidString.prefix(8)) didn't start: \(why)\n".utf8))
        }
    }

    /// Why a workspace's last start failed, by workspace (macOS: a boot
    /// that needed a question nobody was there to answer): the engines
    /// fail at once on it rather than wait out the boot timeout.
    private var launchRefusals: [Profile.ID: String] = [:]

    // partial: refusals are failed boots
    // @port ACAppDelegate.unattendedLaunchRefusal(_: Profile.ID) h=811a6696ff91bb23 @d3ebbda2
    func unattendedLaunchRefusal(_ id: Profile.ID) -> String? { launchRefusals[id] }

    /// The running workspace's roster, read now from its outbox (what agentd
    /// wrote last); nil when it isn't running.
    // partial: roster from outbox tabs.txt. First-roster checkpoint in Daemon.observeCheckpoints, reboot completion in DaemonGuestReboot.swift, no UI grid reconcile
    // @port ACAppDelegate.wireSandboxCallbacks(_: UbuntuSandboxVM) / sandbox.onTabList h=93f94e42ccd5b1ca @d7bd69f5
    // partial: roster read from the guest outbox tabs.txt
    // @port ACAppDelegate.tabsModel(for: Profile.ID) h=8745ecceeb5db48a @8b218a94
    func tabsModel(for id: Profile.ID) -> TabsModel? {
        guard Self.running.withLockedValue({ $0.contains(id) }) else { tabs[id] = nil; return nil }
        let file = stateDir + "/vms/" + id.uuidString.lowercased() + "/outbox/tabs.txt"
        updateRoster(id, GuestOutbox.parseRoster(GuestOutbox.read(file) ?? ""))
        return tabs[id]
    }

    /// Unknown here (macOS reads it from the attached pane's chat view).
    // partial: always nil (unknown) - no attached pane on a server
    // @port ACAppDelegate.chatIsWorking(profileID: Profile.ID, window: Int) h=f17e81e275853616 @8b218a94
    // partial: the workspace's roster (tabs.txt) and its hook statuses (macOS: the session pane's live model)
    // @port SessionPane.chatIsWorking(window: Int) h=1de400ff5bfd3445 @f2305a908
    func chatIsWorking(profileID: Profile.ID, window: Int) -> Bool? {
        // Nothing to go by before agentd's roster: a held message waits.
        guard let model = tabsModel(for: profileID), model.rosterLive,
              let tab = model.tabs.first(where: { $0.index == window }) else { return nil }
        return tab.agentStatus == .working
    }

    // partial: tmux kill-window in the guest instead of the pane close
    // @port ACAppDelegate.requestCloseTab(index: Int, profileID: Profile.ID) h=ea34b9ff2191933e @8b218a94
    func requestCloseTab(index: Int, profileID: Profile.ID) {
        Task { [weak daemon] in
            _ = try? await daemon?.guestExec(profileID: profileID, command: "tmux kill-window -t bromure:\(index)", timeout: 10)
        }
    }

    // @port ACAppDelegate.isAttachedMachine(_: Profile.ID) h=aa5e35128f21b4d7 @d2e3e97f
    func isAttachedMachine(_ id: Profile.ID) -> Bool { LinuxMachines.shared?.attached[id] != nil }
    // @port ACAppDelegate.sessionRecord(_: UUID) h=d3c22e99cc85bf05 @d2db8346
    func sessionRecord(_ id: UUID) -> AgentSession? {
        SessionStores.shared?.sessions.session(id)
            ?? LinuxMachines.shared?.attached.values.lazy.compactMap { $0.sessionStore.session(id) }.first
    }
    // @port ACAppDelegate.attachedMachineExec(sessionID: UUID, command: String, timeout: Int) h=9198a0e7c4994035 @d2e3e97f
    func attachedMachineExec(sessionID id: UUID, command: String, timeout: Int) async throws -> String? {
        guard let machine = LinuxMachines.shared?.machine(forSession: id) else { return nil }
        return try await machine.hostExec(command, timeout: timeout)
    }

    // MARK: App state

    // @port-skip linux-only: the daemon's room store
    var agentRoomStore: AgentRoomStore { SessionStores.shared!.rooms }
    // @port ACAppDelegate.codingTaskOwnsLiveTab(profileID: Profile.ID, branch: String) h=7bb37fe2736aa7e8 @8b218a94
    func codingTaskOwnsLiveTab(profileID: Profile.ID, branch: String) -> Bool {
        SessionStores.shared?.codingTaskEngine?.ownsLiveTab(profileID: profileID, branch: branch) ?? false
    }
    /// A server has no window following a session.
    // partial: no-op (no window to follow on a server)
    // @port ACAppDelegate.followSucceededSession(old: UUID, new: UUID) h=10e2b1ff0fdde899 @8b218a94
    func followSucceededSession(old: UUID, new: UUID) {}
}
