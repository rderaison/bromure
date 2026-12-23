import ArgumentParser
import Cocoa
import Crypto
import Foundation
import IOKit
import SandboxEngine
import Sparkle
import SwiftUI
@preconcurrency import Virtualization

// Agent sessions: turns, read marks, attached machines.

extension ACAppDelegate {
    // MARK: Push notification events (needs-input → phone, via bromure.io/APNs)

    /// Bridge a coding agent's needs-input / resolved transition to the phone
    /// push pipeline. Only while Remote Access is on — a phone can't answer a
    /// Mac it can't reach — and only for a Mac enrolled in bromure.io. The
    /// cloud debounces, so a question answered here in a few seconds never
    /// pushes at all.
    private func reportPushTransition(_ id: Profile.ID, index: Int,
                                      from old: AgentStatus, to new: AgentStatus) {
        guard old != new, P2PBroker.remoteAccessEnabled,
              let (client, bearer) = ControlPlaneClient.current() else { return }
        let key = "ni-\(id.uuidString)-\(index)"
        if new == .needsInput {
            // The rich title (workspace · tab) is E2E-sealed to each phone's
            // push key; the server-visible fallback stays generic so no names
            // leak to bromure.io or Apple.
            let profileName = profile(for: id)?.name ?? "Workspace"
            let tabLabel = pane(for: id)?.model.tabs.first(where: { $0.index == index })?.shownLabel ?? ""
            let richTitle = tabLabel.isEmpty ? profileName : "\(profileName) · \(tabLabel)"
            let rich = try? JSONSerialization.data(
                withJSONObject: ["title": richTitle, "body": "An agent needs your input"])
            let idle = hostIdleSeconds()
            let pid = id.uuidString
            Task {
                var sealed: [String: String] = [:]
                if let rich, let recipients = try? await client.pushRecipients(bearer: bearer) {
                    for r in recipients {
                        if let blob = PushCrypto.seal(rich, toPublicKeyHex: r.pubkey) {
                            sealed[r.installId] = blob
                        }
                    }
                }
                try? await client.notifyNeedsInput(
                    bearer: bearer, eventKey: key, profileId: pid, windowIndex: index,
                    fallbackTitle: "Bromure", macIdleSeconds: idle, sealed: sealed)
            }
        } else if old == .needsInput {
            Task { try? await client.notifyResolved(bearer: bearer, eventKey: key) }
        }
    }

    /// Seconds since the last local keyboard/mouse input (IOKit HID idle),
    /// feeding the cloud's idle-aware debounce: at the desk → hold the push
    /// (they'll likely answer here); away → push almost immediately.
    private func hostIdleSeconds() -> Double {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault,
                IOServiceMatching("IOHIDSystem"), &iterator) == KERN_SUCCESS else { return 0 }
        defer { IOObjectRelease(iterator) }
        let entry = IOIteratorNext(iterator)
        guard entry != 0 else { return 0 }
        defer { IOObjectRelease(entry) }
        var props: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(entry, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let dict = props?.takeRetainedValue() as? [String: Any],
              let idle = (dict["HIDIdleTime"] as? NSNumber)?.uint64Value else { return 0 }
        return Double(idle) / 1_000_000_000.0
    }

    /// Per-tab status from a Claude hook (keyed by the tmux window index the
    /// hook reported). Authoritative for that tab — no timer, since the Stop
    /// hook delivers the terminal state explicitly.
    /// `turnEnded` false: a `.done` that is only the agent idle at its prompt
    /// (an interrupt, a session end, an idle notification -- see
    /// `AgentStatus.endsTurn`): the tab shows it, no run or task finishes.
    /// `routedTab`: for a report re-routed to this tab with no branch, the
    /// tab's own stable identity, to ask the guest when no roster has it.
    /// `reportedBranch`: the branch the hook read from its own pane as the
    /// turn ended. It wins over the roster's: a tab closed since gave its
    /// index to the next, which the roster already lists on its own branch.
    /// `handIn`: the task agent handed its task in (`agent-status.sh
    /// handin`), not merely ended a turn (`AgentStatus.handsIn`).
    func setTabAgentStatus(_ id: Profile.ID, index: Int, _ status: AgentStatus,
                           turnEnded: Bool = true, reportedBranch: String? = nil,
                           routedTab: TabIdentity? = nil, handIn: Bool = false) {
        // Always on the session too: a workspace the fat client drives has no
        // pane here, and dropping the report left every tab of it "Ready".
        let recorded = runningSessions[id]?.agentStatus[index]
        runningSessions[id]?.agentStatus[index] = status
        // A turn that ended, or a question: the session's card shows unread
        // on every client until someone looks.
        let before = pane(for: id)?.model.tabs.first(where: { $0.index == index })?.agentStatus ?? recorded
        if Self.isReply(from: before, to: status),
           let s = agentSessionStore.session(profileID: id, windowIndex: index) {
            agentSessionStore.noteReply(s.id)
        }
        // A new turn (hook activity) means no dialog is waiting any more;
        // a chat still showing one re-asserts it on its next screen scan.
        if status == .working,
           let s = agentSessionStore.session(profileID: id, windowIndex: index), s.awaitingAnswer == true {
            agentSessionStore.setAwaitingAnswer(s.id, false)
        }
        if let tab = pane(for: id)?.model.tabs.first(where: { $0.index == index }) {
            let previousStatus = tab.agentStatus
            tab.agentStatus = status
            reportPushTransition(id, index: index, from: previousStatus, to: status)
            // A finished Claude tab may be an automation run — the engine saves
            // its transcript and closes the tab if so — or a coding task, which
            // moves to Testing.
            if status == .done {
                if turnEnded {
                    finishAgentTurn(id, index: index, branch: reportedBranch ?? tab.worktreeBranch,
                                    routedTab: routedTab, handIn: handIn)
                }
                // A request or a reply held while this agent worked goes now.
                delegationEngine.promptFreed(profileID: id, window: index)
            }
            return
        }
        // No local pane — a detached (fat-client-driven) session. The board
        // lifecycle must not depend on a window: resolve the tab from the
        // session's mirrored roster and route the done signal to the engines
        // anyway. Without this, a remote-driven plan/task session finished
        // invisibly — the tab never closed and the card never moved.
        reportPushTransition(id, index: index, from: recorded ?? .done, to: status)
        headlessEntryCache[id]?.model.tabs.first(where: { $0.index == index })?.agentStatus = status
        guard status == .done else { return }
        // A tab neither roster lists yet (a turn that ended moments after
        // the tab opened): still finished, on the branch the hook reported.
        let tab = runningSessions[id]?.tabs.first(where: { $0.index == index })
        if turnEnded {
            finishAgentTurn(id, index: index, branch: reportedBranch ?? tab?.worktreeBranch,
                            routedTab: routedTab, handIn: handIn)
        }
        if tab != nil { delegationEngine.promptFreed(profileID: id, window: index) }
    }

    /// The branch a turn-end report names for the tab it is routed to. Not
    /// re-routed: the one the hook read from its own pane. Re-routed (Codex's
    /// shared server filed it under another tab): the hook's pane is that
    /// other tab, so its branch is not this one's -- the session the
    /// conversation picked has its own, set with its tab. That holds before
    /// either roster lists the tab, where nil finished nothing.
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
        init?(_ s: AgentSession) {
            guard let w = s.windowID, let b = s.bootID?.lowercased(),
                  w.range(of: #"^@[0-9]{1,9}$"#, options: .regularExpression) != nil,
                  b.range(of: #"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$"#,
                          options: .regularExpression) != nil else { return nil }
            windowID = w; bootID = b
        }
        /// Prints "<index> <@worktree>" for that window, in that boot only.
        var lookup: String {
            "[ \"$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)\" = '\(bootID)' ] && "
                + "tmux display-message -p -t '\(windowID)' '#{window_index} #{@worktree}' 2>/dev/null"
        }
        /// The branch in `lookup`'s answer, when the window is still at `index`.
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
    /// (Finding CWE-362). A report Codex's shared server filed under another
    /// tab, routed here before any roster lists this one (just after a
    /// relaunch: the bindings are saved, the rosters aren't), asks the guest
    /// for the tab by its window id -- never reused -- and only while it
    /// still sits at this index, in the same boot (Finding: "Rerouted Codex
    /// turn end loses branch before roster catches up"). No branch: nothing
    /// finishes. `handIn`: the agent handed its task in -- a task told to do
    /// so moves to Review only then, not at any turn's end.
    private func finishAgentTurn(_ id: Profile.ID, index: Int, branch: String?,
                                 routedTab: TabIdentity? = nil, handIn: Bool = false) {
        func finish(_ branch: String) {
            scheduledAutomationEngine.agentFinished(profileID: id, worktreeBranch: branch)
            codingTaskEngine.agentFinished(profileID: id, worktreeBranch: branch, handIn: handIn)
        }
        if let branch { return finish(branch) }
        guard let tab = routedTab else {
            BACDebug.log("session", "turn ended in tab \(index) with no branch known: nothing finished")
            return
        }
        Task { @MainActor [weak self] in
            let out = try? await self?.guestExec(profileID: id, command: tab.lookup, timeout: 8)
            guard self != nil, let b = TabIdentity.branch(in: out ?? "", index: index) else { return }
            BACDebug.log("session", "routed turn end in tab \(index) (\(tab.windowID)): \(b)")
            finish(b)
        }
    }

    /// Pop a VM out of the unified window into its own standalone window. The
    /// pane keeps the same VM (no teardown); it just changes host. Implemented
    /// in the pop-out phase.
    func popOutVM(_ id: Profile.ID) {
        guard let pane = panes[id], pane.host is UnifiedSessionWindow else { return }
        // Move the pane's view out of the unified window first (keeps the VM +
        // dispatch registration; just unmounts the container view).
        unifiedWindow?.removePane(id)
        let win = TabbedSessionWindow(adopting: pane, acDelegate: self)
        win.delegate = self
        win.center()
        win.isReleasedWhenClosed = false
        profileWindows[id] = win
        registerPane(pane)   // host changed; keep dispatch pointed at this pane
        NSApp.setActivationPolicy(.regular)
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        updateStatusMenu()
    }

    /// Re-dock a popped-out VM back into the unified window.
    func redockVM(_ id: Profile.ID) {
        guard let win = profileWindows[id] else { return }
        let pane = win.pane
        profileWindows.removeValue(forKey: id)
        win.releasePaneForRedock()
        win.close()
        let unified = ensureUnifiedWindow()
        unified.addPane(pane)
        NSApp.setActivationPolicy(.regular)
        unified.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        updateStatusMenu()
    }

    /// A VM has (or is about to have) this workspace's disk and home open:
    /// it is running, or its boot is under way. Deleting, resetting or
    /// reverting them now would pull the images out from under it.
    func diskInUse(_ id: Profile.ID) -> Bool {
        bootsInFlight.diskInUse(id, running: runningSessions[id] != nil)
    }

    /// A reboot's gap: the old session is out of `runningSessions`, yet a
    /// boot remedy and the fresh VM's prepare()/start() own the disk until it
    /// registers. Marks it booting (in use) until the returned release runs —
    /// which leaves a mark it didn't set alone.
    /// `work` with the workspace's disk held (booting): an await a boot
    /// makes before `launch` claims the disk itself. Returns a stop asked
    /// for meanwhile (Shutdown on the booting row, a clone's cleanup — kept
    /// for the boot's registration, which this boot hasn't reached): the
    /// caller then doesn't boot at all. Ending the hold would otherwise
    /// drop it, and the boot that followed stayed up.
    @discardableResult
    func whileHoldingDisk(_ id: Profile.ID, _ work: () async -> Void) async -> Profile.CloseAction? {
        let claimed = bootsInFlight.begin(id)
        refreshSidebar()
        await work()
        let stop = claimed ? bootsInFlight.takeStop(id) : nil
        if claimed { bootsInFlight.end(id) }
        refreshSidebar()
        return stop
    }

    func holdDiskForRelaunch(_ id: Profile.ID) -> () -> Void {
        let claimed = bootsInFlight.begin(id)
        refreshSidebar()
        return { [weak self] in
            guard let self else { return }
            if claimed { self.bootsInFlight.end(id) }
            self.releaseLeaseIfIdle(id)   // the relaunch failed: no VM holds it
            self.refreshSidebar()
        }
    }

    /// Every automation run's worktree branch, for the guest to keep out of
    /// its boot restore (see SessionDisk.retiredWorktreeBranches).
    var automationWorktreeBranches: [String] {
        scheduledAutomationStore.runs.compactMap { $0.branchSlug.map { "wt/" + $0 } }
    }

    /// A session by id, here or on an attached machine — synchronous, unlike
    /// `homeSessionStore` (which follows a change a runloop turn later).
    /// A status change that leaves something for the user to read: a turn
    /// that ended (working → done), or the agent stopping to ask. An unknown
    /// "before" that is done says nothing (a replayed status at launch).
    nonisolated static func isReply(from before: AgentStatus?, to now: AgentStatus) -> Bool {
        switch now {
        case .done:       return before == .working
        case .needsInput: return before != .needsInput
        case .working:    return false
        }
    }

    /// The sessions the user is looking at on this Mac right now: on the
    /// stage of the key window of the active app (one, or a room's page).
    var sessionsOnScreen: [UUID] {
        guard NSApp.isActive, let w = unifiedWindow, w.isKeyWindow, w.isVisible, !w.isMiniaturized
        else { return [] }
        return w.sessionsOnStage
    }

    /// The user read a session (here, or on a client: `upTo` is the reply
    /// count that client showed). Every client's mark goes with the next
    /// snapshot. A session on an attached machine is that machine's to keep.
    func markSessionRead(_ id: UUID, upTo: Int? = nil) {
        if let m = machine(forSession: id) {
            // Its count lives on the machine: shown read here at once, the
            // read sent there (what this screen showed; nothing to read: none).
            // Unread on the MACHINE (not as shown here, where a read on its
            // way already reads as read): until it confirms, another read goes.
            guard m.unreadOnMachine(id), let n = m.machineSessions.first(where: { $0.id == id })?.replies else { return }
            m.markRead(id, upTo: min(upTo ?? n, n))
            homeSessionStore.applyMirror(allSessionRecords)   // the sidebar's copy, now
            return
        }
        if agentSessionStore.markRead(id, upTo: upTo) { ACAutomationServer.noteMutation() }
    }

    /// The host half of a guest page whose OAuth redirect is a loopback port:
    /// that port's forwarder into this VM. nil: open the page (no loopback
    /// redirect, or the forwarder is up). Else why it must NOT be opened:
    /// another workspace's sign-in holds the port (or another program, or the
    /// VM has no socket) -- the browser's redirect, code and all, would land
    /// on that listener, not this sign-in (Finding CWE-441, "A refused
    /// loopback port still opens the sign-in, so another workspace receives
    /// the OAuth code").
    func loopbackCallbackRefusal(for url: URL, device: VZVirtioSocketDevice?,
                                 browserResponse: String? = nil) -> String? {
        guard let port = Self.loopbackCallbackPort(from: url) else { return nil }
        if let device, LoopbackCallbackForwarder.forPort(port, socketDevice: device, browserResponse: browserResponse,
                                                         in: &loopbackForwarders) != nil {
            FileHandle.standardError.write(Data("[ac] loopback callback forwarder up on 127.0.0.1:\(port) → guest\n".utf8))
            return nil
        }
        FileHandle.standardError.write(Data("[ac] sign-in page not opened: 127.0.0.1:\(port) is taken\n".utf8))
        return String(format: NSLocalizedString(
            "Sign-in not opened: port %d is in use by another sign-in. Finish or cancel that one, then try again.",
            comment: "sign-in: a guest's OAuth callback port is held by another workspace's sign-in"), Int(port))
    }

    /// Stop the OAuth callback listeners that relay into `device` (its VM is
    /// going), and any whose VM is already gone.
    func stopLoopbackForwarders(of device: VZVirtioSocketDevice?) {
        loopbackForwarders.removeAll { fwd in
            guard fwd.relays(into: device) || !fwd.hasWorkspace else { return false }
            fwd.stop()
            return true
        }
    }

    func sessionRecord(_ id: UUID) -> AgentSession? {
        agentSessionStore.session(id) ?? attachedMachines.values.lazy.compactMap { $0.sessionStore.session(id) }.first
    }

    func sessionRecord(profileID: UUID, windowIndex: Int) -> AgentSession? {
        if let m = attachedMachines[profileID] { return m.sessionStore.session(profileID: profileID, windowIndex: windowIndex) }
        return agentSessionStore.session(profileID: profileID, windowIndex: windowIndex)
    }

    var allSessionRecords: [AgentSession] {
        agentSessionStore.sessions + attachedMachines.values.flatMap(\.sessionStore.sessions)
    }

    /// The attached machine a session runs on, if it isn't one of ours.
    func machine(forSession id: UUID) -> AttachedMachine? {
        guard agentSessionStore.session(id) == nil else { return nil }
        return attachedMachines.values.first { $0.sessionStore.session(id) != nil }
    }

    func refreshHomeSessions() {
        homeSessionStore.applyMirror(allSessionRecords)
        // An attached machine's session on stage: a reply that came with its
        // snapshot is read as it lands (ours are read in `onReply`) -- once:
        // the machine's mirror shows it read until its count catches up, and
        // a read that never lands shows unread again and is sent again.
        for id in sessionsOnScreen where machine(forSession: id) != nil && sessionRecord(id)?.isUnread == true {
            markSessionRead(id)
        }
    }

    private func trackHomeSessions() {
        withObservationTracking { _ = agentSessionStore.sessions } onChange: { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.refreshHomeSessions()
                    self?.trackHomeSessions()
                }
            }
        }
    }

    /// Follow machines attaching and detaching: each attached one gets its
    /// session mirror and delegation relay.
    func watchAttachedMachines() {
        guard machineLinksObserver == nil else { return }
        // The user's answers to machines asking to join, kept across launches.
        MachineLinkHub.shared.storeURL = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BromureAC/machines.json")
        // A session a remote client starts on a machine straight into a room
        // ("Add to Room"): the room is recorded here.
        MachineLinkHub.shared.onSessionStarted = { [weak self] sid, body in
            let room = (body["room"] as? String).flatMap(UUID.init(uuidString:))
            DispatchQueue.main.async { self?.assignMachineRoom(sid, room) }
        }
        admissionsObserver = NotificationCenter.default.addObserver(
            forName: MachineLinkHub.admissionsChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshSidebar() }
        }
        refreshHomeSessions()
        trackHomeSessions()
        // A reply on the session the user is watching is read already.
        agentSessionStore.onReply = { [weak self] id in
            guard let self else { return }
            if self.sessionsOnScreen.contains(id) { self.agentSessionStore.markRead(id) }
            ACAutomationServer.noteMutation()
        }
        machineLinksObserver = NotificationCenter.default.addObserver(
            forName: MachineLinkHub.machinesChanged, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, let id = note.object as? UUID else { return }
                if let name = MachineLinkHub.shared.name(id) {
                    guard self.attachedMachines[id] == nil else { return }
                    FatClientLog.log("machines: \(name) attached")
                    let m = AttachedMachine(id: id, name: name) { [weak self] m in
                        guard let self else { return nil }
                        return DelegationMCPServer(profileID: m.id,
                                                   sessions: { [weak m] in m?.sessionStore },
                                                   engine: { [weak self] in self?.delegationEngine })
                    }
                    m.onChange = { [weak self] in self?.refreshSidebar() }
                    m.onPolled = { [weak self, weak m] in
                        guard let self, let m else { return }
                        self.serveMachineBrowser(m)
                        self.scheduledAutomationEngine.machinePolled(m.id) { [weak m] sid in
                            guard let m, let s = m.sessionStore.session(sid) else { return nil }
                            return (s.windowIndex.flatMap { m.hostTabStatus(window: $0) }, s.agentAlive, s.hasEnded,
                                    s.agentSeenAt != nil)
                        }
                    }
                    // A session id this host (or another machine) owns can't
                    // be claimed by this one.
                    m.foreignSessionIDs = { [weak self, weak m] in
                        guard let self else { return [] }
                        var ids = Set(self.agentSessionStore.sessions.map(\.id))
                        for (other, o) in self.attachedMachines where other != m?.id {
                            ids.formUnion(o.sessionStore.sessions.map(\.id))
                        }
                        return ids
                    }
                    // Its sessions' rooms are this host's to say.
                    m.roomOf = { [weak self] sid in
                        guard let self, let r = self.machineSessionRooms[sid],
                              self.agentRoomStore.room(r) != nil else { return nil }
                        return r
                    }
                    self.attachedMachines[id] = m
                } else if let m = self.attachedMachines.removeValue(forKey: id) {
                    m.stop()
                    self.machineBrowserRelays.removeValue(forKey: id)?.stop()
                    self.unifiedWindow?.teardownBrowser(for: id)
                }
                self.refreshSidebar()
            }
        }
    }

    /// Answer a machine's agents' browser calls with the main window's
    /// browser, from the first time its Sidecar says it can pass them on.
    private func serveMachineBrowser(_ m: AttachedMachine) {
        guard m.browserTools, machineBrowserRelays[m.id] == nil else { return }
        let id = m.id
        let server = BrowserMCPServer(
            browser: { [weak self] in self?.unifiedWindow?.existingBrowserController(for: id) },
            ensureBrowser: { [weak self] in self?.unifiedWindow?.ensureBrowserForMCP(id) })
        let relay = BrowserCallRelay(
            machine: id, mirror: false,
            dial: { MachineLinkHub.shared.open(id, verb: "control", timeout: 30) },
            answer: { [weak self] line in
                guard self?.unifiedWindow != nil else { return BrowserCallRelay.refusal(line, BrowserCallRelay.windowClosed) }
                return await server.handle(line: line)
            })
        machineBrowserRelays[id] = relay
        relay.start()
    }

    /// The fleet answers from this Mac's own window.
    func fleetAction(_ id: UUID, _ action: FleetAction, on window: NSWindow?) {
        switch action {
        case .allow: MachineLinkHub.shared.decide(id: id, allow: true)
        case .unblock: MachineLinkHub.shared.forget(id: id)
        case .block:
            if let m = attachedMachines[id] {
                FleetAdmissionPrompter.confirmRemove(m.name, on: window) {
                    MachineLinkHub.shared.decide(id: id, allow: false)
                }
            } else {
                MachineLinkHub.shared.decide(id: id, allow: false)
            }
        }
        refreshSidebar()
    }

    /// The connected remote-host mirrors, as the delegation engine reaches
    /// them.
    func remoteDelegationLinks() -> [RemoteDelegationLink] {
        // An agent host holds no delegation records of its own: its sessions
        // take part through `agentHostLinks` instead.
        remoteHostWindows.values.map(\.controller).filter { $0.connected && !$0.isAgentHost }
    }

    /// Who the "@" palette offers to a composer in workspace `profileID`:
    /// every session here but `me` — nicknamed as it is, the rest with the
    /// name it would get — then, when the workspace's reach isn't pinned to
    /// named workspaces, the nicknamed ones on the remote hosts this Mac
    /// mirrors. The chat composer and the new-session screen both ask.
    func peerMentions(forWorkspace profileID: UUID, excluding me: UUID?) -> [PeerMention] {
        let links = profile(for: profileID)?.agentReach == nil ? remoteDelegationLinks() : []
        var taken: Set<String> = []
        for link in links {
            for s in link.remoteSessions.sessions { if let n = s.nickname { taken.insert(n.lowercased()) } }
        }
        var out = PeerMention.candidates(agentSessionStore.sessions, excluding: me,
                                         workspace: { [weak self] in self?.profile(for: $0)?.name ?? "" },
                                         taken: taken)
        for link in links {
            out += link.remoteSessions.sessions
                .filter { $0.nickname != nil && !$0.isDeleted && !$0.isArchived }
                .map { PeerMention(sessionID: $0.id, nick: $0.nickname ?? "", title: $0.title,
                                   workspace: link.hostName + " · " + link.remoteWorkspaceName($0.profileID)) }
        }
        return out
    }
}
