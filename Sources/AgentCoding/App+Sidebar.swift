import ArgumentParser
import Cocoa
import Crypto
import Foundation
import IOKit
import SandboxEngine
import Sparkle
import SwiftUI
@preconcurrency import Virtualization

// The sidebar's rows, and what each agent there is doing.

extension ACAppDelegate {
    // MARK: - Unified window source list

    /// Rebuild the unified window's profile list (all profiles + run state).
    /// Replaces the old picker render — called wherever the profile set or a
    /// session's state changes. No-op until the unified window exists.
    func refreshSidebar() {
        guard let w = unifiedWindow else { return }
        // This Mac first, then the other native machines by name.
        let local = LocalMachineHost.shared
        let machines = attachedMachines.values.sorted {
            if local.isThisMac($0.id) != local.isThisMac($1.id) { return local.isThisMac($0.id) }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        let thisMac = machines.first { local.isThisMac($0.id) }?.id
        if w.listModel.thisMacID != thisMac { w.listModel.thisMacID = thisMac }
        let placeholder: String? = {
            guard thisMac == nil else { return nil }
            switch local.state {
            case .off: return nil
            case .starting, .running: return NSLocalizedString("Starting…", comment: "This Mac")
            case .external: return NSLocalizedString("Served by Bromure Sidecar", comment: "This Mac")
            case .unavailable(let why): return why
            }
        }()
        if w.listModel.thisMacPlaceholder != placeholder { w.listModel.thisMacPlaceholder = placeholder }
        if w.listModel.thisMacAgents != local.installedAgents { w.listModel.thisMacAgents = local.installedAgents }
        // Assigned only when different: the model is @Observable, so even an
        // equal assignment re-renders and re-measures the whole sidebar (and
        // an attached machine calls this on every change it reports).
        let rows = profiles.map { p in
            SessionListModel.ProfileRow(
                id: p.id,
                name: p.name,
                accentHex: p.color.hexInUI,
                state: runState(for: p),
                compromised: SessionDisk.isCompromised(profile: p, store: store),
                squelch: p.squelch.enabled,
                squelchSummary: SquelchLedger.shared.summary(p.id),
                notes: p.comments)
        } + machines.map { m in
            SessionListModel.ProfileRow(id: m.id, name: m.shownName, accentHex: m.accentHex,
                                        state: m.connected ? .running : .off, compromised: false)
        }
        if w.listModel.profileRows != rows { w.listModel.profileRows = rows }
        refreshShieldState()
        // Attached machines: a row always, a tab entry while connected (its
        // roster, like a VM's). Kept out of every local reconcile/probe.
        let former = w.listModel.machineIDs
        let ids = Set(machines.map(\.id))
        if former != ids { w.listModel.machineIDs = ids }
        // Machines asking to join, and blocked ones (the fleet dialog and
        // the sidebar's answers).
        let admissions = MachineLinkHub.shared.admissionState()
        let pending = FleetMachine.list(admissions.pending), blocked = FleetMachine.list(admissions.blocked)
        if w.listModel.pendingMachines != pending { w.listModel.pendingMachines = pending }
        if w.listModel.blockedMachines != blocked { w.listModel.blockedMachines = blocked }
        let wanted = machines.filter(\.connected).map(\.id)
        let have = w.listModel.entries.filter { former.contains($0.id) || ids.contains($0.id) }.map(\.id)
        if have != wanted {
            w.listModel.entries.removeAll { former.contains($0.id) || ids.contains($0.id) }
            for m in machines where m.connected {
                w.listModel.entries.append(SessionListModel.VMEntry(
                    id: m.id, name: m.shownName, accentHex: m.accentHex, model: m.tabsModel))
            }
        }
        refreshHomeSessions()
        // The new-session screen holds the workspaces by value: rebuild it
        // when they changed (the first one just saved from the editor).
        w.workspacesDidChange()
        // So does the VM dashboard on the stage (its notes, name, color).
        w.refreshVMDashboard()
        // A pane came or went: the selected session's tab may have appeared
        // (boot landed) or the workspace gone to sleep.
        agentSessionStore.reconcile(entries: sessionEntries(for: w.listModel))
        w.sessionStageDidChange()
    }

    /// The workspaces the session store binds against: the windowed ones,
    /// plus every running workspace WITHOUT a window, from the roster the
    /// host keeps for it anyway (also published on the model, so a
    /// session there reads as live). Windowed-only, a headless workspace
    /// (a server's VM started with no window) never reconciled: sessions
    /// launched in it stayed "launching" with their agent up in a tab, the
    /// launch timed out, their bucket read "asleep", and every wake — a
    /// room's Switchboard on each visit — opened another copy.
    func sessionEntries(for model: SessionListModel) -> [SessionListModel.VMEntry] {
        let shown = Set(model.entries.map(\.id))
        var headless: [SessionListModel.VMEntry] = []
        for (id, session) in runningSessions
        where !shown.contains(id) && session.kubeClusterID == nil && !session.tabs.isEmpty {
            let entry = headlessEntryCache[id] ?? SessionListModel.VMEntry(
                id: id, name: session.profile.name, accentHex: session.profile.color.hexInUI,
                model: TabsModel())
            headlessEntryCache[id] = entry
            let ids = Dictionary(entry.model.tabs.map { ($0.index, $0.id) }, uniquingKeysWith: { a, _ in a })
            entry.model.tabs = session.tabs.map {
                let tab = TabsModel.Tab(label: $0.label, index: $0.index, containerID: $0.containerID,
                                        cwd: $0.cwd, worktreeBranch: $0.worktreeBranch,
                                        parentBranch: $0.parentBranch, rootRepo: $0.rootRepo,
                                        display: $0.display, repoRoot: $0.repoRoot,
                                        windowID: $0.windowID, id: ids[$0.index] ?? UUID())
                // No pane: the session record holds what the hooks reported.
                tab.agentStatus = session.agentStatus[$0.index] ?? .done
                return tab
            }
            entry.model.rosterLive = true   // only ever the guest's own roster
            headless.append(entry)
        }
        headlessEntryCache = headlessEntryCache.filter { k, _ in headless.contains { $0.id == k } }
        if model.headlessEntries.map(\.id) != headless.map(\.id) { model.headlessEntries = headless }
        // Attached machines' entries aren't this host's to bind (they keep
        // their own sessions): the VMs only.
        return model.localEntries + headless
    }

    /// Coarse run state for a profile, for the source-list badge: a live VM is
    /// running/booting; otherwise a saved snapshot on disk means suspended,
    /// else it's off.
    /// `cached`: read the saved state from `FileFacts` (the state snapshot,
    /// which must never wait on the disk) instead of the disk itself.
    func runState(for profile: Profile, cached: Bool = false) -> SessionListModel.RunState {
        if DemoMode.isRunning(profile.id) { return .running }   // manual screenshots
        if bootsInFlight.contains(profile.id) { return .booting }
        // Memory saver is shutting it down: off already, as far as its
        // sessions go — a message now resumes (and the wake waits the stop
        // out) instead of being typed into a machine about to power off.
        if MemorySaverMonitor.shared.isShuttingDown(profile.id) { return .off }
        if let session = runningSessions[profile.id] {
            switch session.sandbox.state {
            case .running:            return .running
            case .starting, .created: return .booting
            case .stopped, .error:    break   // fall through to the disk check
            }
        }
        let disk = SessionDisk(profile: profile, store: store,
                               baseDiskURL: imageManager.baseDiskURL)
        if cached { return FileFacts.shared.facts(disk.savedStateURL)?.exists == true ? .suspended : .off }
        return disk.hasSavedState ? .suspended : .off
    }

    // Id-based wrappers so the sidebar's ⋯ menu can drive the Profile-typed
    // handlers without holding the Profile itself.
    /// Squelch on or off for a workspace: saved, and in force from its next
    /// model request (the proxy reads `SquelchSettings`, kept by `profiles`).
    /// Keep a credential the VM minted (`MintedCredential`) in its
    /// workspace's configuration, dropping ones long expired. The guest's
    /// environment isn't refreshed (the proxy registered the key already);
    /// only the guardrails are re-pushed, below.
    func saveMintedCredential(_ minted: MintedCredential, profileID: Profile.ID) {
        guard let i = profiles.firstIndex(where: { $0.id == profileID }) else { return }
        var p = profiles[i]
        p.mintedCredentials = MintedCredential.pruned(p.mintedCredentials) + [minted]
        do { try store.update(p) } catch {
            NSLog("[bromure-ac] minted credential: couldn't save profile: \(error)")
            return
        }
        profiles[i] = p
        runningSessions[profileID]?.profile = p
        if lastStagedProfiles[profileID] != nil {
            lastStagedProfiles[profileID]?.mintedCredentials = p.mintedCredentials
        }
        // A minted AWS / DigitalOcean key makes that service managed, and a
        // write policy applies only to a managed service
        // (`enforcedGuardrails`): a workspace that started with none had the
        // policy off in the proxy's snapshot, so push it now, not at the
        // next launch.
        if runningSessions[profileID] != nil {
            mitmEngine?.setGuardrailsConfig(Self.makeGuardrailsConfig(for: p), for: profileID)
        }
    }

    /// The workspace's notes (markdown), saved: the dashboard's in-place
    /// editor. Nothing in the guest changes.
    @discardableResult
    /// The dashboard's notes save. `ifStill`: an implicit save (the focus
    /// or the dashboard went away) writes only while the stored notes are
    /// still the ones its edit started from; notes saved since (settings)
    /// win. nil: Return / Save, an unconditional write.
    func setNotes(_ id: Profile.ID, _ text: String, ifStill base: String? = nil) -> VMDashboardView.NotesSave {
        guard let i = profiles.firstIndex(where: { $0.id == id }) else { return .failed }
        var p = profiles[i]
        if let base, !Self.notesStill(p.comments, base) { return .superseded(p.comments) }
        guard p.comments != text else { return .saved }
        p.comments = text
        do { try store.update(p) } catch {
            NSLog("[bromure-ac] notes: couldn't save profile: \(error)")
            return .failed
        }
        profiles[i] = p
        runningSessions[id]?.profile.comments = text
        refreshSidebar()   // the row's tooltip carries the notes
        return .saved
    }

    @discardableResult
    func setSquelch(_ id: Profile.ID, _ on: Bool) -> Bool {
        guard let i = profiles.firstIndex(where: { $0.id == id }) else { return false }
        var p = profiles[i]
        guard p.squelch.enabled != on else { return true }
        p.squelch.enabled = on
        do { try store.update(p) } catch {
            NSLog("[bromure-ac] squelch: couldn't save profile: \(error)")
            return false
        }
        profiles[i] = p
        runningSessions[id]?.profile = p
        refreshSidebar()
        return true
    }

    /// New savings: the sidebar rows and session headers redraw, and fat
    /// clients get a fresh snapshot — at most once a second.
    func observeSquelchLedger() {
        // The cloud report (a no-op until an uploader is set: SquelchCloud).
        Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { _ in
            Task.detached(priority: .utility) { await SquelchCloud.sendPending() }
        }
        let pending = SquelchRefreshGate()
        SquelchLedger.shared.onChange = { [weak self] _ in
            guard pending.claim() else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                pending.release()
                ACAutomationServer.noteMutation()
                self?.refreshSidebar()
            }
        }
    }

    func sidebarEditProfile(_ id: Profile.ID) {
        // A native machine (This Mac, a Sidecar Mac) has no workspace to
        // edit: its settings are its agents — the Agents window.
        if attachedMachines[id] != nil { showMachineAgents(id); return }
        if let p = profiles.first(where: { $0.id == id }) { openEditorWindow(editing: p) }
    }

    func sidebarDuplicateProfile(_ id: Profile.ID) {
        if let p = profiles.first(where: { $0.id == id }) { duplicateProfile(p) }
    }

    func sidebarResetProfile(_ id: Profile.ID) {
        if let p = profiles.first(where: { $0.id == id }) { resetProfile(p) }
    }

    func sidebarDeleteProfile(_ id: Profile.ID) {
        if let p = profiles.first(where: { $0.id == id }) { deleteProfile(p) }
    }

    /// The MITM proxy saw a model *conversation* request for this VM. The proxy
    /// can't attribute traffic to a specific tab, so this is the per-VM fallback
    /// for agents WITHOUT per-tab status hooks: flip their tabs to .working and
    /// re-arm a timer to drop them back to .done after 4 s of quiet.
    ///
    /// Every agent Bromure ships now reports through its own hooks, so the
    /// fallback only covers an agent it doesn't know. The heuristic can't tell
    /// a long command (no model traffic for minutes) from an idle agent, and
    /// its 4-second .done stomped the hooks' .working — a Codex/omp tab read
    /// "Ready" through every test run. The hooks:
    ///   - claude: ~/.claude/settings.json (Profile.prepareHomeDirectory)
    ///   - grok:   loads the same ~/.claude/settings.json hooks
    ///   - kimi:   `[[hooks]]` in its config (SessionDisk.kimiHooksTOML)
    ///   - codex:  `[[hooks.*]]` + pre-seeded trust in ~/.codex/config.toml
    ///             (agentd `_seed_codex_hooks`)
    ///   - omp:    the --hook module ~/.omp/agent/hooks/agent-status.ts
    ///   - hermes: shell hooks in ~/.hermes/config.yaml calling
    ///             ~/.bromure/hermes-hook.py (Profile.hermesHookScript)
    static let hookDrivenAgents: Set<String> = ["claude", "kimi", "codex", "grok", "omp", "hermes", "muse"]

    func noteAgentActivity(_ id: Profile.ID) {
        setNonClaudeAgentTabs(id, .working)
        thinkingClearTasks[id]?.cancel()
        thinkingClearTasks[id] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            self?.setNonClaudeAgentTabs(id, .done)   // only tabs still .working
            self?.thinkingClearTasks[id] = nil
        }
    }

    /// Apply `status` to every hook-less agent tab of a VM (the proxy
    /// fallback). A .done never stomps a tab that's mid-.working elsewhere
    /// would — but here .done only lands on tabs still marked .working (idle
    /// transition).
    private func setNonClaudeAgentTabs(_ id: Profile.ID, _ status: AgentStatus) {
        guard let pane = pane(for: id) else { return }
        for (tab, kind) in agentTabs(of: pane) where !Self.hookDrivenAgents.contains(kind) {
            if status == .done && tab.agentStatus != .working { continue }
            // Its turn ended: the card counts from now (no hook to say so,
            // and no reply to count -- this is read off the traffic).
            if status == .done, let s = agentSessionStore.session(profileID: id, windowIndex: tab.index) {
                agentSessionStore.noteActive(s.id)
            }
            tab.agentStatus = status
        }
    }

    /// The pane's agent tabs with the tool each runs. The tab's own labels
    /// can't say: an agent launched from .bashrc never becomes tmux's
    /// foreground program, so the window is named "bash", and a session tab
    /// shows its @display title ("Fix the login page"). The session record
    /// knows; the labels are the fallback for a tab no session owns.
    private func agentTabs(of pane: SessionPane) -> [(TabsModel.Tab, String)] {
        var sessionTools: [Int: String] = [:]
        for s in agentSessionStore.sessions where s.profileID == pane.profile.id && !s.hasEnded {
            if let w = s.windowIndex { sessionTools[w] = s.tool.rawValue }
        }
        return pane.model.tabs.compactMap { tab in
            (sessionTools[tab.index] ?? pane.agentHints[tab.index]
                ?? BromureIcons.agentKind(forLabel: tab.label)
                ?? BromureIcons.agentKind(forLabel: tab.shownLabel)).map { (tab, $0) }
        }
    }

    /// The provider refused a model call outright (401/402/403) for this VM.
    /// Codex fires no hook for a failed turn — only the prompt's — so its tab
    /// sat "working" forever; a refused sign-in or an empty balance is the
    /// user's to fix. The other agents report it themselves (StopFailure).
    /// Per VM, like all proxy signals: every Codex tab that is mid-turn shares
    /// the refused credential.
    func noteModelCallRefused(_ id: Profile.ID, status: Int) {
        guard [401, 402, 403].contains(status) else { return }
        if let pane = pane(for: id) {
            for (tab, kind) in agentTabs(of: pane) where kind == "codex" && tab.agentStatus == .working {
                setTabAgentStatus(id, index: tab.index, .needsInput)
            }
            return
        }
        // No pane (a fat client drives it): the session record and its tools.
        guard let session = runningSessions[id] else { return }
        let codexWindows = Set(agentSessionStore.sessions
            .filter { $0.profileID == id && !$0.hasEnded && $0.tool == .codex }
            .compactMap(\.windowIndex))
        for (index, st) in session.agentStatus where st == .working && codexWindows.contains(index) {
            setTabAgentStatus(id, index: index, .needsInput)
        }
    }
}
