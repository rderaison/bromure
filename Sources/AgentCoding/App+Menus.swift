import ArgumentParser
import Cocoa
import Crypto
import Foundation
import IOKit
import SandboxEngine
import Sparkle
import SwiftUI
@preconcurrency import Virtualization

// The menu bar's actions, and the windows they open.

extension ACAppDelegate {
    /// Insert (or refresh) the "Check for Updates…" item directly
    /// after "About …". Idempotent — drops any prior copy first so
    /// repeat calls don't stack duplicates. No-op if the updater
    /// hasn't been initialised (dev builds without SUPublicEDKey).
    func installCheckForUpdatesMenuItem(into appMenu: NSMenu) {
        guard let updater = updaterController else { return }
        appMenu.items
            .filter { ($0.representedObject as? String) == "bromure.checkForUpdates" }
            .forEach { appMenu.removeItem($0) }
        let item = NSMenuItem(
            title: NSLocalizedString("Check for Updates…", comment: ""),
            action: #selector(SPUStandardUpdaterController.checkForUpdates(_:)),
            keyEquivalent: "")
        item.target = updater
        item.representedObject = "bromure.checkForUpdates"
        // Slot the item right after "About …". The two slots before it
        // are: 0 = About, 1 = separator (added in makeMainMenu).
        let insertIdx = min(2, appMenu.items.count)
        appMenu.insertItem(item, at: insertIdx)
        appMenu.insertItem(.separator(), at: insertIdx + 1)
    }

    /// Insert (or refresh) the "Enroll in bromure.io…" / "bromure.io
    /// Enrollment…" item directly under "Check for Updates…". When the
    /// updater hasn't been initialised (dev build), fall back to
    /// inserting just after About — the two layouts converge once
    /// `installCheckForUpdatesMenuItem` runs and pushes everyone down.
    /// Idempotent so re-running doesn't stack duplicates.
    func installEnrollmentMenuItem(into appMenu: NSMenu) {
        appMenu.items
            .filter { ($0.representedObject as? String) == "bromure.enrollment" }
            .forEach { appMenu.removeItem($0) }
        let item = NSMenuItem(
            title: enrollmentMenuTitle(),
            action: #selector(ACAppDelegate.openEnrollmentAction(_:)),
            keyEquivalent: "")
        item.target = self
        item.representedObject = "bromure.enrollment"
        let updaterIdx = appMenu.items.firstIndex {
            ($0.representedObject as? String) == "bromure.checkForUpdates"
        }
        // Right after Check for Updates… when present; otherwise the
        // slot just after "About + separator". `min` keeps us in
        // bounds on the still-being-built menu.
        let insertIdx: Int
        if let updaterIdx { insertIdx = updaterIdx + 1 }
        else { insertIdx = min(2, appMenu.items.count) }
        appMenu.insertItem(item, at: insertIdx)
    }

    /// Wired to the "Trace Inspector…" menu item (⇧⌘I).
    /// Opens the inspector with no profile pre-filter.
    @objc func openInferenceMetricsAction(_ sender: Any?) {
        if let win = inferenceMetricsWindow {
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 480),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered, defer: false)
        win.title = NSLocalizedString("Inference Metrics", comment: "")
        win.center()
        // One tab per distinct engine across the workspaces (built-in MLX +
        // each external Ollama/vLLM base URL), enumerated at open time.
        win.contentView = NSHostingView(
            rootView: InferenceMetricsView(targets: EngineTarget.enumerate(profiles: profiles)))
        win.delegate = self
        win.isReleasedWhenClosed = false
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        inferenceMetricsWindow = win
    }

    @objc func openTraceInspectorAction(_ sender: Any?) {
        // A fat client's window in front: that host's traces, not this Mac's.
        if let rw = keyRemoteWindow { rw.openTraceInspectorFromMenu(); return }
        openTraceInspector(for: nil)
    }

    /// Window menu → "Credential Approvals…". Lists every live consent
    /// grant (5 min / 1 hr / rest of session) with per-row Revoke and a
    /// "Revoke all" reset.
    @objc func openCredentialApprovalsAction(_ sender: Any?) {
        guard let broker = mitmEngine?.consent else { return }
        let names = Dictionary(uniqueKeysWithValues: profiles.map { ($0.id, $0.name) })

        if let win = credentialApprovalsWindow {
            win.contentView = NSHostingView(rootView: CredentialApprovalsView(
                broker: broker, profileNames: names,
                onClose: { [weak self] in self?.credentialApprovalsWindow = nil }))
            win.makeKeyAndOrderFront(nil)
            return
        }
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 580, height: 360),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered, defer: false)
        win.title = NSLocalizedString("Credential Approvals", comment: "")
        win.center()
        win.delegate = self
        win.isReleasedWhenClosed = false
        win.contentView = NSHostingView(rootView: CredentialApprovalsView(
            broker: broker, profileNames: names,
            onClose: { [weak self] in self?.credentialApprovalsWindow = nil }))
        win.makeKeyAndOrderFront(nil)
        credentialApprovalsWindow = win
    }

    /// Window menu → "Security Timeline…". One chronological table of every
    /// decision the security engines made across all workspaces — credential
    /// brokering, the egress firewall, supply chain, prompt injection, and
    /// credential use — colour-coded by outcome. Local + always-on (see
    /// `SecurityTimeline`). One window app-wide; reopening brings it forward.
    @objc func openSecurityTimelineAction(_ sender: Any?) {
        // The tracked window, or one still on screen whose reference was
        // dropped — never a second "Security" window.
        let id = NSUserInterfaceItemIdentifier("io.bromure.security-timeline")
        // For the window in front: a fat client's host shows that host's
        // security data, not this Mac's. Asked from the Security window
        // itself, it stays on what it shows.
        let front = NSApp.keyWindow ?? NSApp.mainWindow
        if front?.identifier != id {
            let host = (front as? RemoteHostWindow)?.controller.securityMirrorKey
            securityWindowScope.focus(SecurityWindowScope.machine(
                frontHost: host, mirroredHosts: !SecurityTimeline.shared.remote.isEmpty))
        }
        if let win = securityTimelineWindow
            ?? NSApp.windows.first(where: { $0.identifier == id && $0.isVisible }) {
            securityTimelineWindow = win
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 980, height: 680),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered, defer: false)
        win.title = NSLocalizedString("Security", comment: "security window title")
        win.identifier = id
        win.center()
        win.delegate = self
        win.isReleasedWhenClosed = false
        win.contentView = NSHostingView(rootView: SecurityTimelineView(
            // The reference is dropped in windowWillClose — not when SwiftUI
            // reports the view gone (it can while the window stays open),
            // which let the next open (`ui-shot which=timeline`) make a
            // second window.
            onClose: {},
            postures: { [weak self] machine in
                guard let self else { return [] }
                let local = self.profiles.map { SecurityPosture(profile: $0) }
                let hosts = self.connectedRemoteHostWindows().map(\.controller)
                @MainActor func remote(_ c: RemoteHostController) -> [SecurityPosture] {
                    // Marked with the host, so a cell opens the host's editor.
                    c.profiles.map { var s = SecurityPosture(profile: $0); s.machine = c.securityMirrorKey; s.hostID = c.host.id; return s }
                }
                switch machine {
                case nil: return local + hosts.flatMap(remote)
                case ""?: return local
                case let key?: return hosts.first { $0.securityMirrorKey == key }.map(remote) ?? []
                }
            },
            scope: securityWindowScope,
            // A fat client's host: its full history for the range, so the
            // counts are the server's (the live mirror is its last rows).
            loadHistory: { [weak self] hours in
                for w in self?.connectedRemoteHostWindows() ?? [] { w.controller.fetchSecurityHistory(hours: hours) }
            },
            // Doc/video captures: open on the event log instead of the Overview.
            startOnTimeline: ProcessInfo.processInfo.environment["BROMURE_DEBUG_TIMELINE_TAB"] == "timeline"))
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        securityTimelineWindow = win
    }

    /// Window menu → "Inference Engine Log…". A live tail of the on-device MLX
    /// engine's output (model load, "serving", OOM/crash, load errors) — so
    /// diagnosing a local-model problem doesn't mean digging through Console.
    /// One window app-wide; reopening brings it forward.
    @objc func openInferenceLogAction(_ sender: Any?) {
        if let win = inferenceLogWindow {
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 820, height: 460),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered, defer: false)
        win.title = NSLocalizedString("Inference Engine Log", comment: "")
        win.center()
        win.delegate = self
        win.isReleasedWhenClosed = false
        win.contentView = NSHostingView(rootView: LogConsoleView.inferenceEngine())
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        inferenceLogWindow = win
    }

    /// Window menu → "Enroll in bromure.io…" / "bromure.io Enrollment".
    /// The same menu item swaps between two views depending on state:
    /// the entry sheet when not enrolled, the status panel when
    /// enrolled. Title is refreshed by `refreshEnrollmentMenuTitle()`
    /// whenever state changes.
    @objc func openEnrollmentAction(_ sender: Any?) {
        if let win = enrollmentWindow {
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 420),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered, defer: false)
        win.title = NSLocalizedString("bromure.io Enrollment", comment: "")
        win.center()
        win.delegate = self
        win.isReleasedWhenClosed = false
        win.contentView = makeEnrollmentContentView(in: win)
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        enrollmentWindow = win
    }

    /// Workspaces ▸ Open ext4 file… — browse (and optionally edit) a raw or
    /// partitioned ext4 `.img` via the userland ext4 reader/writer, no VM boot.
    @objc func openExt4FileAction(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.title = NSLocalizedString("Open ext4 Disk Image", comment: "")
        panel.message = NSLocalizedString("Choose an ext4 .img disk image (raw or partitioned).", comment: "")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = []          // raw disk images have no canonical UTI
        if let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?.appendingPathComponent("BromureAC", isDirectory: true),
           FileManager.default.fileExists(atPath: dir.path) {
            panel.directoryURL = dir
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Ext4BrowserWindowController.show(imagePath: url.path)
    }

    /// The bromure.io app-menu item's title, reflecting the account/enrollment
    /// state: "log in" when disconnected, "log out" when a personal account is
    /// signed in, and the neutral enrollment label for a managed/code-enrolled
    /// install (which the user can't "log out" of from here — that's the admin's
    /// to revoke).
    private func enrollmentMenuTitle() -> String {
        let account = P2PEnrollmentCoordinator.shared
        if account.signedIn && !account.isEnterprise {
            return NSLocalizedString("Log out of bromure.io…", comment: "")
        }
        if account.signedIn || BACEnrollmentStore.load() != nil {
            return NSLocalizedString("bromure.io Enrollment…", comment: "")
        }
        return NSLocalizedString("Log in to bromure.io…", comment: "")
    }

    private func makeEnrollmentContentView(in window: NSWindow) -> NSView {
        // "Connected" = signed in to an account OR device-enrolled. Either way we
        // show the status panel (which offers the right way out) rather than the
        // login sheet — the bug was offering to log in while already logged in.
        let connected = P2PEnrollmentCoordinator.shared.signedIn || BACEnrollmentStore.load() != nil
        if !connected {
            return NSHostingView(rootView: BACEnrollmentSheet { [weak self, weak window] _ in
                window?.close()
                self?.enrollmentWindow = nil
                self?.refreshEnrollmentMenuTitle()
            })
        }
        return NSHostingView(rootView: BACEnrollmentStatusView { [weak self, weak window] in
            // After unenroll, swap the same window's content to the
            // entry sheet rather than closing — the user almost
            // certainly wanted to re-enroll against a different code
            // or workspace.
            guard let window else { return }
            window.contentView = self?.makeEnrollmentContentView(in: window)
            self?.refreshEnrollmentMenuTitle()
        })
    }

    /// Recompute (a) the private-profile set the cloud emitter
    /// gates on, and (b) the streaming flag every open session
    /// window's toolbar paints. Cheap — runs after profile load,
    /// after a profile save / delete, and after enrollment state
    /// changes. Single source of truth: `profiles` (the loaded
    /// store) + `BACEnrollmentStore.load()`.
    func refreshStreamingState() {
        let privateIDs = Set(profiles.filter { $0.privateMode }.map { $0.id })
        BACEventEmitter.shared.setPrivateProfiles(privateIDs)
        let enrolled = BACEnrollmentStore.load() != nil
        // Keep the detailed-HTTP-log uploader in lockstep with enrollment
        // (stand up on enroll, tear down + drop buffer on unenroll) and
        // push the latest private-profile set. Only touches the engine if
        // it's already loaded — never forces creation from profiles.didSet.
        if let store = loadedMitmEngine?.traceStore {
            if enrolled {
                if let up = store.uploader as? BACTraceUploader {
                    up.setPrivateProfiles(privateIDs)
                } else if store.uploader == nil {
                    let up = BACTraceUploader()
                    up.setPrivateProfiles(privateIDs)
                    store.uploader = up
                }
            } else if let up = store.uploader as? BACTraceUploader {
                up.shutdown()
                store.uploader = nil
            }
        }
        for (profileID, pane) in panes {
            pane.model.streamingActive = enrolled && !privateIDs.contains(profileID)
        }
    }

    /// Update the menu item label so it reflects the current state
    /// without the user having to open the window. Called from the
    /// state-change callback set up in `applicationDidFinishLaunching`.
    func refreshEnrollmentMenuTitle() {
        guard let main = NSApp.mainMenu, let windowMenu = NSApp.windowsMenu else { return }
        for item in windowMenu.items + (main.items.flatMap { $0.submenu?.items ?? [] }) {
            guard item.action == #selector(openEnrollmentAction(_:)) else { continue }
            item.title = enrollmentMenuTitle()
        }
    }

    // MARK: - Workspaces menu

    /// What the Workspaces menu (and its bounced ⇧⌘N/⇧⌘G/⇧⌘M chords) act on:
    /// the unified window's selected workspace, its pane, and the active tab
    /// index. nil when nothing is selected/running.
    private func currentWorkspaceContext() -> (id: Profile.ID, pane: SessionPane, index: Int)? {
        guard let id = unifiedWindow?.selectedID, let pane = panes[id] else { return nil }
        return (id, pane, pane.model.activeIndex)
    }

    /// New Workspace. Holding Option (or picking the alternate menu item) runs
    /// the credential wizard first, so the workspace starts pre-filled from the
    /// config files already on this Mac instead of an empty editor.
    @objc func newWorkspaceAction(_ sender: Any?) {
        // A fat client's window in front: the workspace is created on the
        // host it mirrors, not on this Mac.
        if let rw = keyRemoteWindow {
            rw.newWorkspaceFromMenu(withWizard: NSEvent.modifierFlags.contains(.option)); return
        }
        beginNewWorkspace(withWizard: NSEvent.modifierFlags.contains(.option))
    }

    /// The alternate ("New Workspace from My Configs…") menu item.
    @objc func newWorkspaceFromConfigsAction(_ sender: Any?) {
        if let rw = keyRemoteWindow { rw.newWorkspaceFromMenu(withWizard: true); return }
        beginNewWorkspace(withWizard: true)
    }

    @MainActor
    func beginNewWorkspace(withWizard: Bool) {
        // Started on This Mac alone: the first VM needs the base image, so
        // the wizard installs it first, then carries on as a new workspace.
        if !imageManager.hasBaseImage {
            onboarding = OnboardingWizardModel(needsImage: true, purpose: .newWorkspace)
            onboarding?.step = .installing
            ensureInstallWindow()
            renderSetup()
            NSApp.activate(ignoringOtherApps: true)
            startInit(fromWizard: true)
            return
        }
        guard withWizard else { openEditorWindow(editing: nil); return }
        // Reuse the wizard, entering at the scan offer: the app is already
        // running, so there's nothing to install and no welcome to give.
        onboarding = OnboardingWizardModel(needsImage: false, purpose: .newWorkspace)
        ensureInstallWindow()
        renderSetup()
        NSApp.activate(ignoringOtherApps: true)
    }

    // The tab actions below: with a fat client's window in front, ITS tab
    // in view -- never the local window's selection behind it (a Merge or
    // Discard there would act on this Mac's worktree).
    @objc func newTabAction(_ sender: Any?) {
        if let rw = keyRemoteWindow { rw.newTabFromMenu(); return }
        if let ctx = currentWorkspaceContext() { spawnNewTab(in: ctx.pane) }
    }

    @objc func addTerminalToGridAction(_ sender: Any?) {
        if keyRemoteWindow != nil { return }   // no grid there
        if let ctx = currentWorkspaceContext() { addActiveTerminalToGrid(in: ctx.pane) }
    }

    @objc func showAutomationBoardAction(_ sender: Any?) {
        if let rw = keyRemoteWindow { rw.showAutomationBoard(); return }
        let w = ensureUnifiedWindow()
        NSApp.setActivationPolicy(.regular)
        w.makeKeyAndOrderFront(nil)
        w.showAutomationBoard()
    }

    @objc func quickTaskAction(_ sender: Any?) {
        quickTaskPanel.toggle()
    }

    @objc func showTaskBoardAction(_ sender: Any?) {
        if let rw = keyRemoteWindow { rw.showTaskBoard(); return }
        let w = ensureUnifiedWindow()
        NSApp.setActivationPolicy(.regular)
        w.makeKeyAndOrderFront(nil)
        w.showTaskBoard()
    }

    /// The fat-client window that has the focus, if one does: a "create"
    /// from the menu bar then means the machine it mirrors — the cluster or
    /// registry is provisioned there, on that Mac.
    /// A sheet or child window of one counts as that window (a confirmation
    /// open on it mustn't send the menu back to this Mac).
    var keyRemoteWindow: RemoteHostWindow? {
        guard let w = NSApp.keyWindow ?? NSApp.mainWindow else { return nil }
        return (w as? RemoteHostWindow) ?? (w.sheetParent as? RemoteHostWindow) ?? (w.parent as? RemoteHostWindow)
    }

    @objc func newKubeClusterAction(_ sender: Any?) {
        if let rw = keyRemoteWindow { rw.showNewKubeCluster(); return }
        let w = ensureUnifiedWindow()
        NSApp.setActivationPolicy(.regular)
        w.makeKeyAndOrderFront(nil)
        w.showNewKubeCluster()
    }

    @objc func showConnectorAction(_ sender: Any?) {
        NSApp.setActivationPolicy(.regular)
        ConnectorWindowController.show()
    }

    @objc func newRegistryAction(_ sender: Any?) {
        if let rw = keyRemoteWindow { rw.showNewRegistry(); return }
        let w = ensureUnifiedWindow()
        NSApp.setActivationPolicy(.regular)
        w.makeKeyAndOrderFront(nil)
        w.showNewRegistry()
    }

    /// ⌘N — the new-session screen as the stage surface.
    @objc func newSessionAction(_ sender: Any?) {
        if let rw = keyRemoteWindow { rw.showNewSession(); return }
        let w = ensureUnifiedWindow()
        NSApp.setActivationPolicy(.regular)
        w.makeKeyAndOrderFront(nil)
        w.showNewSession()
    }

    /// The user manual. `defaults write <bundle-id> help.manualURL <url>`
    /// points it elsewhere (a staging copy, a local build of manual/).
    static let defaultManualURL = "https://bromure.io/en/docs/agentic-coding"

    /// Help → Manual.
    @objc func openManualAction(_ sender: Any?) {
        let raw = UserDefaults.standard.string(forKey: "help.manualURL") ?? Self.defaultManualURL
        if let url = URL(string: raw) { NSWorkspace.shared.open(url) }
    }

    /// ⌘K — the command palette, over whichever window has the focus.
    @objc func commandPaletteAction(_ sender: Any?) {
        if let rw = keyRemoteWindow { rw.showCommandPalette(); return }
        let w = ensureUnifiedWindow()
        NSApp.setActivationPolicy(.regular)
        w.makeKeyAndOrderFront(nil)
        w.showCommandPalette()
    }

    @objc func newRoomAction(_ sender: Any?) {
        // A focused fat-client window: the room is made on the Mac it mirrors.
        if let rw = keyRemoteWindow { rw.promptNewRoom(); return }
        let w = ensureUnifiedWindow()
        NSApp.setActivationPolicy(.regular)
        w.makeKeyAndOrderFront(nil)
        w.promptNewRoom()
    }

    /// ⌃⌘R — the next room's grid (the first one from anywhere else).
    @objc func nextRoomAction(_ sender: Any?) {
        if let rw = keyRemoteWindow { rw.showNextRoom(); return }
        let rooms = agentRoomStore.activeRooms
        guard !rooms.isEmpty else { newRoomAction(sender); return }
        let w = ensureUnifiedWindow()
        NSApp.setActivationPolicy(.regular)
        w.makeKeyAndOrderFront(nil)
        let at = w.listModel.selectedRoomID.flatMap { id in rooms.firstIndex { $0.id == id } }
        w.showRoom(rooms[at.map { ($0 + 1) % rooms.count } ?? 0].id)
    }

    /// ⌥⌘U — the selected session's terminal tab; from that terminal, the
    /// session again.
    @objc func toggleLinuxAction(_ sender: Any?) {
        // A fat client's window in front: ITS session on stage flips.
        if let rw = keyRemoteWindow { rw.toggleLinux(); return }
        unifiedWindow?.toggleLinux(nil)
    }

    /// Deletes the machine on stage (the session's machine while a session
    /// is shown) — not a stale machine pick behind a session. After a word.
    @objc func deleteWorkspaceAction(_ sender: Any?) {
        // A fat client's window in front: ITS workspace on stage -- never
        // the one this Mac's window happens to show behind it.
        if let rw = keyRemoteWindow { rw.deleteWorkspaceOnStageFromMenu(); return }
        if let id = unifiedWindow?.machineOnStage, let p = profiles.first(where: { $0.id == id }) {
            deleteProfile(p)
        }
    }

    @objc func newWorktreeAction(_ sender: Any?) {
        if let rw = keyRemoteWindow { rw.tabActionFromMenu(.newWorktree); return }
        if let ctx = currentWorkspaceContext() {
            unifiedWindow?.handleTabAction(profileID: ctx.id, index: ctx.index, action: .newWorktree)
        }
    }

    @objc func mergeWorktreeAction(_ sender: Any?) {
        if let rw = keyRemoteWindow { rw.tabActionFromMenu(.merge); return }
        if let ctx = currentWorkspaceContext() {
            unifiedWindow?.handleTabAction(profileID: ctx.id, index: ctx.index, action: .merge)
        }
    }

    @objc func discardWorktreeAction(_ sender: Any?) {
        if let rw = keyRemoteWindow { rw.tabActionFromMenu(.removeWorktree); return }
        if let ctx = currentWorkspaceContext() {
            unifiedWindow?.handleTabAction(profileID: ctx.id, index: ctx.index, action: .removeWorktree)
        }
    }

    @objc func attachTerminalAction(_ sender: Any?) {
        if let rw = keyRemoteWindow { rw.tabActionFromMenu(.attachTerminal); return }
        if let ctx = currentWorkspaceContext() {
            unifiedWindow?.handleTabAction(profileID: ctx.id, index: ctx.index, action: .attachTerminal)
        }
    }

    /// Grey out Workspaces items that don't apply to the current selection/tab.
    /// Only affects items targeting this delegate; everything else stays enabled.
    @objc func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(connectSysops(_:)) {
            if let remote = keyRemoteWindow { return remote.controller.connected && !remote.controller.isAgentHost }
            return !ClientOnlyMode.isOn
        }
        if item.action == #selector(updateAgentsAction(_:)) {
            if keyAgentUpdateWindow != nil { return true }
            if let remote = keyRemoteWindow { return remote.controller.connected && !remote.controller.isAgentHost }
            return !ClientOnlyMode.isOn
        }
        if let rw = keyRemoteWindow, let ok = validateForRemote(item, rw) { return ok }
        switch item.action {
        case #selector(newTabAction(_:)):
            return unifiedWindow?.selectedID != nil
        case #selector(deleteWorkspaceAction(_:)):
            return unifiedWindow?.machineOnStage.map { id in profiles.contains { $0.id == id } } ?? false
        case #selector(addTerminalToGridAction(_:)):
            guard let ctx = currentWorkspaceContext(),
                  ctx.pane.model.tabs.indices.contains(ctx.index) else { return false }
            return ctx.pane.model.tabs[ctx.index].containerID == nil
        case #selector(newWorktreeAction(_:)):
            guard let ctx = currentWorkspaceContext(),
                  ctx.pane.model.tabs.indices.contains(ctx.index) else { return false }
            let t = ctx.pane.model.tabs[ctx.index]
            return t.isGitRepo || t.isWorktree   // a worktree tab can nest another
        case #selector(mergeWorktreeAction(_:)), #selector(discardWorktreeAction(_:)),
             #selector(attachTerminalAction(_:)):
            guard let ctx = currentWorkspaceContext(),
                  ctx.pane.model.tabs.indices.contains(ctx.index) else { return false }
            return ctx.pane.model.tabs[ctx.index].isWorktree
        default:
            return true
        }
    }

    /// `validateMenuItem` with a fat client's window in front: its stage
    /// and its tab in view decide, by the same rules. nil: not one of these.
    private func validateForRemote(_ item: NSMenuItem, _ rw: RemoteHostWindow) -> Bool? {
        switch item.action {
        case #selector(newTabAction(_:)):
            return rw.workspaceInView != nil
        case #selector(deleteWorkspaceAction(_:)):
            return rw.workspaceOnStage != nil
        case #selector(addTerminalToGridAction(_:)):
            return false
        case #selector(newWorktreeAction(_:)):
            guard let t = rw.tabInView?.tab else { return false }
            return t.isGitRepo || t.isWorktree
        case #selector(mergeWorktreeAction(_:)), #selector(discardWorktreeAction(_:)),
             #selector(attachTerminalAction(_:)):
            return rw.tabInView?.tab.isWorktree ?? false
        default:
            return nil
        }
    }

    /// Window menu → "Profile Manager". With a base image this is the unified
    /// window (the home — the standalone picker is gone); before the base
    /// image exists it's the setup window, recreated if the user closed it.
    @objc func openProfileManagerAction(_ sender: Any?) {
        // Promote back to a regular (Dock-visible) app — we may be coming from
        // the status item while running as a background agent.
        NSApp.setActivationPolicy(.regular)
        if imageManager.hasBaseImage {
            showUnifiedWindowAsHome()
            return
        }
        // No base image yet — show (or recreate) the setup window.
        if let win = mainWindow {
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 500),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered, defer: false
        )
        win.title = "Bromure Agentic Coding"
        win.delegate = self
        win.titlebarAppearsTransparent = false
        win.animationBehavior = .none
        win.center()
        win.isReleasedWhenClosed = false
        self.mainWindow = win
        renderSetup()
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Open (or focus) the unified window as the app's home, populated with the
    /// full profile list. Replaces the old standalone picker.
    func showUnifiedWindowAsHome() {
        NSApp.setActivationPolicy(.regular)
        let w = ensureUnifiedWindow()
        refreshSidebar()
        if !w.listModel.sessionsFirst, w.selectedID == nil,
           let first = w.listModel.profileRows.first {
            // Pick a sensible initial selection so the stage isn't blank: a
            // running attached pane keeps its own; otherwise the first
            // profile's card.
            w.selectRow(first.id)
        }
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        // Sessions first: land on the session that needs the user (or the
        // new-session screen when there's none yet). AFTER the window is on
        // screen, so the stage surface is laid out against the real frame —
        // presented earlier it kept the pre-show geometry. Once per window
        // life, so reopening never yanks the user off a machine they picked.
        if w.listModel.sessionsFirst, !w.didShowHome { w.selectInitialSession() }
    }

    /// The agent's last conversation in a session's folder, read from the
    /// workspace (nil when it isn't running or nothing is there).
    func fetchSessionTranscript(_ s: AgentSession) async -> String? {
        let cwd = ScheduledAutomationEngine.guestPath(s.cwd)
        // A Kimi session's own journal when the engine pinned it — the
        // folder's newest may be another conversation (B72).
        var pin = TranscriptPin.conversation(tool: s.tool.rawValue, id: s.agentTranscriptID)
        if s.tool == .kimi, let id = s.agentTranscriptID, AgentSessionLocator.isKimiSessionID(id) {
            pin.kimiSession = id
        } else if s.tool == .kimi {
            // Not pinned: at least never another session's own journal.
            let store = attachedMachines[s.profileID]?.sessionStore ?? agentSessionStore
            pin.kimiExclude = store.kimiSessionsClaimed(profileID: s.profileID, besides: s.id)
        }
        guard let cmd = CodingTaskEngine.planTranscriptCommand(guestCwd: cwd, since: 0,
                                                               agent: s.tool.rawValue, pin: pin) else { return nil }
        let out: String?
        if let m = attachedMachines[s.profileID] {
            out = try? await m.hostExec(cmd, timeout: 20)   // an attached machine's session
        } else {
            out = try? await guestExec(profileID: s.profileID, command: cmd, timeout: 20)
        }
        guard let out, !out.isEmpty else { return nil }
        return out
    }

    /// Open (or focus) the Trace Inspector window. Pass a profile to
    /// pre-fill the profile filter — used by the session window's
    /// toolbar button so clicking it on a profile's window scopes the
    /// inspector to that profile. Pass nil for the "all profiles" view.
    func openTraceInspector(for profile: Profile?) {
        if let win = traceInspectorWindow {
            // Existing window — re-host with the new filter so the
            // user always lands on the profile they clicked from.
            if let store = mitmEngine?.traceStore {
                win.contentView = NSHostingView(rootView: TraceInspectorView(
                    store: store, profiles: profiles,
                    initialProfileFilter: profile?.id))
            }
            win.makeKeyAndOrderFront(nil)
            return
        }
        guard let store = mitmEngine?.traceStore else { return }
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 600),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered, defer: false
        )
        win.title = NSLocalizedString("Trace Inspector", comment: "")
        win.center()
        win.contentView = NSHostingView(rootView: TraceInspectorView(
            store: store,
            profiles: profiles,
            initialProfileFilter: profile?.id
        ))
        win.delegate = self
        win.isReleasedWhenClosed = false
        win.makeKeyAndOrderFront(nil)
        traceInspectorWindow = win
    }

    /// Open (or re-focus) a Finder-like browser over this profile's VM
    /// filesystem. The guest's /home/ubuntu and any shared folders are
    /// host directories mounted via virtiofs, so the panel just reads
    /// and writes them directly — dragging a file out copies it to the
    /// Mac, dropping one in drops it into the VM.
    /// Title-bar lightning toggle → push the engaged/disengaged state
    /// into the MITM engine so the proxy hot path picks it up live.
    func setFusionEngaged(_ engaged: Bool, for profile: Profile) {
        mitmEngine?.setFusionEngaged(engaged, for: profile.id)
        runningSessions[profile.id]?.fusionEngaged = engaged
        // Keep the attached window's title-bar toggle in sync (e.g. when the
        // change came from the CLI rather than the toggle itself).
        pane(for: profile.id)?.model.fusionEngaged = engaged
    }

    // MARK: - Helpers

    /// A blocking modal runs a nested run loop on the main thread. On a headless
    /// agent nobody is here to dismiss it, and on a server being mirrored by a
    /// fat client the modal wedges the control server for every other request
    /// until it's cleared locally — which never happens. It's only safe to open
    /// one when a local GUI user is present AND no remote client is watching.
    /// Everywhere else, relay the choice through `PendingPromptBroker` (which
    /// returns the fallback immediately when no one is listening) or take a safe
    /// default instead.
    var canPresentBlockingModal: Bool {
        !headless && !PendingPromptBroker.hasLiveListener()
    }

    func showError(_ error: Error, message: String) {
        // Never wedge a headless agent or a mirrored server with a modal nobody
        // here can dismiss — log it instead. A local GUI user (no remote watcher)
        // still gets the alert.
        guard canPresentBlockingModal else {
            FileHandle.standardError.write(Data(
                "[ac/error] \(message) — \(error.localizedDescription)\n".utf8))
            return
        }
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = error.localizedDescription
        alert.alertStyle = .critical
        alert.runModal()
    }
}
