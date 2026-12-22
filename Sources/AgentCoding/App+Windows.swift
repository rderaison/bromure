import ArgumentParser
import Cocoa
import Crypto
import Foundation
import IOKit
import SandboxEngine
import Sparkle
import SwiftUI
@preconcurrency import Virtualization

// The windows, their panes, and the keys they take.

extension ACAppDelegate {
    var editorWindow: NSWindow? { editorSession?.window }

    /// The tunnel controller for an open remote-host mirror, if any. Lets
    /// host-side surfaces (e.g. terminal image paste) route guest file ops
    /// to the right remote workspace over its tunnel.
    @MainActor func remoteController(forHost id: UUID) -> RemoteHostController? {
        remoteHostWindows[id]?.controller
    }

    /// The connected remote-host mirrors, by host name.
    @MainActor func connectedRemoteHostWindows() -> [RemoteHostWindow] {
        remoteHostWindows.values.filter { $0.controller.connected }
            .sorted { $0.controller.host.name.localizedStandardCompare($1.controller.host.name) == .orderedAscending }
    }

    /// The pane currently showing `id`'s VM, in whichever window hosts it.
    func pane(for id: Profile.ID) -> SessionPane? { panes[id] }

    /// Memory saver: an open window shows workspace `id` — its own
    /// popped-out window, or the main window's stage (the workspace, one of
    /// its sessions, a room holding one, or the grid). Open: not minimized,
    /// the app not hidden; behind other windows still counts (one click
    /// brings it back).
    func workspaceOnScreen(_ id: Profile.ID) -> Bool {
        func visible(_ w: NSWindow?) -> Bool {
            guard let w, w.isVisible, !w.isMiniaturized, !NSApp.isHidden else { return false }
            return true
        }
        if visible(profileWindows[id]) { return true }
        guard let w = unifiedWindow, visible(w) else { return false }
        let m = w.listModel
        if m.automationBoardSelected || m.taskBoardSelected { return false }
        // The Grid: the workspaces in its cells, not every one.
        if m.gridSelected { return w.gridStore.profileIDs.contains(id) }
        if let room = m.selectedRoomID {
            return agentSessionEngine.store.sessions.contains { $0.roomID == room && $0.profileID == id }
        }
        return m.stageProfileID == id
    }

    /// Register a pane as the live UI surface for its profile. Called by every
    /// host (the unified window and popped-out windows) when it starts drawing
    /// a pane.
    func registerPane(_ pane: SessionPane) {
        panes[pane.profile.id] = pane
    }

    /// Drop a pane from the dispatch registry — but only if it's still the
    /// registered one (a re-host may have already replaced it).
    func unregisterPane(_ id: Profile.ID, ifMatches pane: SessionPane? = nil) {
        if let pane, panes[id] !== pane { return }
        guard let departing = panes.removeValue(forKey: id) else { return }
        // Every path through here discards the pane's UI for good (detach,
        // VM stopped, popped-out window closed, failed start) — retire its
        // native terminal surfaces NOW, while we still can. A surface view
        // that deallocates without retire() leaks its libghostty surface,
        // whose renderer thread keeps running against the freed NSView: the
        // "deallocated without retire()" breadcrumb, and a wedge-on-quit
        // when those zombie renderers race AppKit's window teardown.
        // Idempotent — panes that already retired (close action, reboot)
        // no-op here.
        departing.retireNativeTerminals()
    }

    /// True when the profile has a visible UI surface (a hosted pane), whether
    /// in the unified window or a popped-out one. Replaces the old
    /// `profileWindows[id] != nil` "is it on screen" check.
    func isAttached(_ id: Profile.ID) -> Bool { panes[id] != nil }

    /// The window currently drawing `id`'s pane (unified or popped-out), if any.
    func hostWindow(for id: Profile.ID) -> NSWindow? {
        panes[id]?.host?.paneHostWindow
    }

    /// Lazily build the shared unified (multi-VM) window.
    func ensureUnifiedWindow() -> UnifiedSessionWindow {
        if let w = unifiedWindow { return w }
        let w = UnifiedSessionWindow(acDelegate: self)
        w.delegate = self
        w.center()
        w.isReleasedWhenClosed = false
        unifiedWindow = w
        return w
    }

    /// Bring the profile's host window forward and select its pane.
    func revealSession(_ id: Profile.ID) {
        guard let pane = panes[id], let host = pane.host?.paneHostWindow else { return }
        (host as? UnifiedSessionWindow)?.select(profileID: id)
        NSApp.setActivationPolicy(.regular)
        host.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Detach a profile's pane to headless — the VM keeps running, the UI goes
    /// away. Snapshots the tab bar so a later reattach rebuilds it. This is the
    /// "close the window but keep the agent" path of the persistent-agent model.
    func detachSession(_ id: Profile.ID) {
        guard let pane = panes[id] else { return }
        if runningSessions[id] != nil {
            runningSessions[id]?.lastTabsSnapshot = pane.snapshotTabs()
        }
        pane.sandbox = nil
        if let unified = pane.host as? UnifiedSessionWindow {
            unified.removePane(id)
        } else if let win = profileWindows[id] {
            profileWindows.removeValue(forKey: id)
            win.orderOut(nil)
        }
        unregisterPane(id, ifMatches: pane)
        refreshSidebar()
        updateStatusMenu()
        updateActivationPolicy()
    }

    /// Close a VM from the sidebar's × / last-tab close: resolve the profile's
    /// close action (prompting for `.ask`) and either detach (background) or
    /// stop the VM (suspend / shutdown).
    func closeVMFromSidebar(_ id: Profile.ID) {
        guard let pane = panes[id] else { return }
        let pref = pane.profile.closeAction
        if pref == .ask {
            guard let chosen = promptCloseAction(forName: pane.profile.name) else { return }
            applyCloseAction(chosen, to: id)
        } else {
            applyCloseAction(pref, to: id)
        }
    }

    /// Apply a RESOLVED close action (never `.ask`) to an attached session.
    func applyCloseAction(_ action: Profile.CloseAction, to id: Profile.ID) {
        switch action {
        case .background:
            detachSession(id)
        case .suspend, .shutdown:
            requestStopSession(id, action: action)
        case .ask:
            break
        }
    }

    /// Debug: render the unified window's content to a PNG (the app drawing
    /// itself — no Screen Recording permission needed) and dump subview frames.
    /// Lets the layout be verified headlessly.
    func debugRenderUnifiedWindow(to path: String) -> [String: Any] {
        debugRenderWindow(unifiedWindow, to: path)
    }

    func debugRenderWindow(_ win: NSWindow?, to path: String, contentOnly: Bool = false) -> [String: Any] {
        guard let win, let contentView = win.contentView else {
            return ["error": "no such window"]
        }
        // Render the whole window frame view (incl. titlebar + toolbar), not just
        // the content area, so the toolbar controls are captured too. A popover's
        // frame is a material that doesn't draw offscreen: content only there.
        let content = contentOnly ? contentView : (contentView.superview ?? contentView)
        func frameDict(_ v: NSView) -> [String: Any] {
            ["x": Int(v.frame.minX), "y": Int(v.frame.minY),
             "w": Int(v.frame.width), "h": Int(v.frame.height)]
        }
        var dump: [String: Any] = [
            "windowVisible": win.isVisible,
            "windowFrame": ["w": Int(win.frame.width), "h": Int(win.frame.height)],
            "content": frameDict(content),
            "subviews": content.subviews.map { sv -> [String: Any] in
                var d = frameDict(sv)
                d["class"] = String(describing: type(of: sv))
                return d
            },
        ]
        let bounds = content.bounds
        // An explicit 2x bitmap: an offscreen window that never touched a
        // retina screen caches at 1x, and the doc screenshots came out
        // blurry. Pixel dimensions double, rep.size stays in points.
        let scale: CGFloat = 2
        if bounds.width > 0, bounds.height > 0,
           let rep = NSBitmapImageRep(
               bitmapDataPlanes: nil,
               pixelsWide: Int(bounds.width * scale),
               pixelsHigh: Int(bounds.height * scale),
               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
               isPlanar: false, colorSpaceName: .deviceRGB,
               bytesPerRow: 0, bitsPerPixel: 0) {
            rep.size = bounds.size
            // A list's selection is a material blended with what's behind
            // the window: drawn offscreen it's a black block over its label.
            // Draw the rows unselected and tint them here.
            let rows = Self.selectedRows(in: content)
            rows.forEach { $0.isSelected = false }
            content.cacheDisplay(in: bounds, to: rep)
            rows.forEach { $0.isSelected = true }
            Self.tint(rows, in: content, on: rep)
            if let data = rep.representation(using: .png, properties: [:]) {
                try? data.write(to: URL(fileURLWithPath: path))
                dump["png"] = path
                dump["pngBytes"] = data.count
            }
        }
        return dump
    }

    private static func selectedRows(in view: NSView) -> [NSTableRowView] {
        if let row = view as? NSTableRowView { return row.isSelected && !row.isHiddenOrHasHiddenAncestor ? [row] : [] }
        return view.subviews.flatMap(selectedRows)
    }

    private static func tint(_ rows: [NSTableRowView], in content: NSView, on rep: NSBitmapImageRep) {
        guard !rows.isEmpty, let context = NSGraphicsContext(bitmapImageRep: rep) else { return }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        let dark = content.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        (dark ? NSColor.white : .black).withAlphaComponent(dark ? 0.1 : 0.06).setFill()
        for row in rows {
            var r = content.convert(row.bounds, from: row).insetBy(dx: 10, dy: 0)
            if content.isFlipped { r.origin.y = content.bounds.height - r.maxY }
            NSBezierPath(roundedRect: r, xRadius: 8, yRadius: 8).fill()
        }
    }

    /// AppleScript bridge: sessions currently on screen (hosted pane whose
    /// window is visible), spanning the unified window + any pop-outs.
    func scriptVisibleSessions() -> [(profileID: UUID, name: String, windowID: Int, visible: Bool)] {
        runningSessions.values.compactMap { s in
            guard let host = hostWindow(for: s.profileID), host.isVisible else { return nil }
            return (s.profileID, s.profile.name, host.windowNumber, true)
        }
    }

    /// AppleScript bridge: close the on-screen session for a profile. Returns
    /// false when nothing is shown for it.
    @discardableResult
    func scriptCloseSession(_ id: Profile.ID) -> Bool {
        guard isAttached(id) else { return false }
        closeVMFromSidebar(id)
        return true
    }

    func interceptKey(_ event: NSEvent) -> NSEvent? {
        // The meaningful test is "is Command held without any other
        // user-meaningful modifier (shift / option / control)". macOS
        // sets stray bits — capsLock when the LED is on, numericPad on
        // some letter keys with non-US layouts, help / function — that
        // a strict `mods == [.command]` would reject. Filter to just
        // the four modifiers a user expects to combine with Command,
        // then check Command is the only one set.
        let userMods: NSEvent.ModifierFlags = [.command, .shift, .option, .control]
        let mods = event.modifierFlags.intersection(userMods)
        // ⌥⌘↑ / ⌥⌘↓: the previous / next session in the sidebar's order.
        if mods == [.command, .option], event.keyCode == 126 || event.keyCode == 125,
           let w = NSApp.keyWindow as? UnifiedSessionWindow,
           w.stepSession(event.keyCode == 125 ? 1 : -1) {
            return nil
        }
        guard mods == [.command] else { return event }

        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
        // ⌘⏎: pick the paused / finished session on stage back up.
        if chars == "\r", let w = NSApp.keyWindow as? UnifiedSessionWindow, w.resumeOnStage() {
            return nil
        }

        // ⌘H = standard macOS "hide app". Handle here defensively in
        // case responder-chain routing is interfered with elsewhere.
        if chars == "h" {
            NSApp.hide(nil)
            return nil
        }

        // Find the owning session window. keyWindow first, then any visible
        // session — keeps the chord working when AppKit hands us a keyDown
        // with a nil/foreign event.window.
        let sessions = NSApp.windows.compactMap { $0 as? TabbedSessionWindow }
        let win = (NSApp.keyWindow as? TabbedSessionWindow)
            ?? sessions.first(where: { $0.isVisible })

        // ⌘N opens the picker even with no session window up.
        guard let win else {
            if chars == "n" {
                openProfileManagerAction(nil)
                return nil
            }
            return event
        }

        // Host-owned chords (⌘T / ⌘W / ⌘N / ⌘D / ⌘1-9) → consume; every other
        // ⌘ chord is sent on. (There is no guest-side chord grab anymore —
        // native terminal surfaces never see host-owned chords.)
        if win.performACShortcut(chars, isRepeat: event.isARepeat) { return nil }
        return event
    }

    @discardableResult @MainActor
    func performACSystemChord(_ key: String) -> Bool {
        switch key {
        case "q", "h", "ctrl-q", "shift-q", "shift-n", "shift-g", "shift-m": break
        default: return false
        }
        // Leading-edge autorepeat guard. Each of these chords pulls focus off
        // the VM, so the guest loses the keyUp and X can autorepeat the chord
        // for a beat before the guest's own keyup-release (see bromure-hostkey)
        // lands. Swallow those repeats so ⌘Q shows ONE quit dialog, not a stack,
        // and ⌘H/lock/log-out fire once. 600ms passes a deliberate re-press.
        let now = Date()
        if let prev = lastSystemChordAt[key], now.timeIntervalSince(prev) < 0.6 {
            return true
        }
        lastSystemChordAt[key] = now

        switch key {
        case "q":
            // ⌘Q. Do NOT call NSApp.terminate synchronously here: we're inside a
            // MainActor Task (a serial main-queue block), and terminate()'s
            // `.terminateLater` path spins a nested runloop waiting for a reply
            // that only ANOTHER MainActor job (the VM drain) can produce — which
            // can't start until this block returns. That deadlocks the main
            // thread and the app never quits. Instead drive the quit on its own
            // Task that drains via async/await (freeing the MainActor at each
            // suspension) and only then terminates. Re-entrancy guard: repeats
            // that land while the confirmation dialog is up are dropped.
            if quitRequested { return true }
            quitRequested = true
            Task { @MainActor in await self.performBouncedQuit() }
        case "h":
            NSApp.hide(nil)
        case "ctrl-q":
            lockScreen()
        case "shift-q":
            logOut()
        // Workspaces-menu chords bounced from the VM. These don't pull macOS
        // focus (no keyup synthesis needed in bromure-hostkey); they just run
        // the same actions the menu items do.
        case "shift-n":
            newWorkspaceAction(nil)
        case "shift-g":
            newWorktreeAction(nil)
        case "shift-m":
            mergeWorktreeAction(nil)
        default:
            return false
        }
        return true
    }

    /// ⌃⌘Q — lock the screen. No public API locks the session;
    /// login.framework's `SACLockScreenImmediate` is the same entry point the
    /// system shortcut drives. dlopen'd so a macOS that ever drops the symbol
    /// degrades to a logged no-op rather than a launch-time link failure.
    @MainActor
    private func lockScreen() {
        typealias LockFn = @convention(c) () -> Int32
        guard let handle = dlopen(
            "/System/Library/PrivateFrameworks/login.framework/Versions/Current/login",
            RTLD_NOW),
              let sym = dlsym(handle, "SACLockScreenImmediate") else {
            NSLog("[hostkey] lock-screen entry point unavailable")
            return
        }
        _ = unsafeBitCast(sym, to: LockFn.self)()
    }

    /// ⇧⌘Q — log out. Sends loginwindow the same Apple event the shortcut does,
    /// so the standard "quit all applications and log out?" confirmation shows
    /// (kAELogOut 'logo', not the no-prompt variant). First use may raise the
    /// Automation-permission prompt to control loginwindow.
    @MainActor
    private func logOut() {
        let target = NSAppleEventDescriptor(bundleIdentifier: "com.apple.loginwindow")
        let event = NSAppleEventDescriptor.appleEvent(
            withEventClass: AEEventClass(0x6165_7674),   // 'aevt'
            eventID: AEEventID(0x6c6f_676f),             // 'logo'
            targetDescriptor: target,
            returnID: AEReturnID(-1),                     // kAutoGenerateReturnID
            transactionID: AETransactionID(0))            // kAnyTransactionID
        do {
            try event.sendEvent(options: .noReply, timeout: 5)
        } catch {
            NSLog("[hostkey] log-out event failed: \(error)")
        }
    }

    /// Best-effort current tab snapshot for `profileID`: the attached window's
    /// live model when attached, else the last snapshot captured on detach.
    @MainActor
    func currentTabsSnapshot(for profileID: Profile.ID) -> SessionDisk.TabsState {
        if let pane = pane(for: profileID) { return pane.snapshotTabs() }
        return runningSessions[profileID]?.lastTabsSnapshot
            ?? SessionDisk.TabsState(tabs: [], activeIndex: 0)
    }

    /// Build a window onto an already-running session and bind a fresh
    /// VZVirtualMachineView to its live VM. Used to reattach after a detach
    /// (window closed, VM kept running) and by the control plane's attach.
    @MainActor
    func attachWindow(to session: RunningSession, quiet: Bool = false) {
        // Already shown somewhere → focus + select it (unless quiet: the
        // workspace is wanted up, not on stage).
        if isAttached(session.profileID) {
            if !quiet { revealSession(session.profileID) }
            return
        }
        let profile = session.profile
        let sandbox = session.sandbox
        // Build a fresh pane onto the already-running VM and host it in the
        // shared unified window.
        let pane = SessionPane(profile: profile, acDelegate: self)
        pane.sandbox = sandbox
        // Rebuild the tab bar from the session's cached tmux window list; the
        // live roster keeps it current. tmux is already running in the VM, so
        // there's nothing to spawn or raise.
        if !session.tabs.isEmpty {
            pane.model.tabs = session.tabs.map {
                let tab = TabsModel.Tab(label: $0.label, index: $0.index, containerID: $0.containerID,
                                        cwd: $0.cwd, worktreeBranch: $0.worktreeBranch,
                                        parentBranch: $0.parentBranch, rootRepo: $0.rootRepo,
                                        display: $0.display, repoRoot: $0.repoRoot,
                                        windowID: $0.windowID)
                // What the hooks reported while no window was attached.
                tab.agentStatus = session.agentStatus[$0.index] ?? .done
                return tab
            }
            pane.model.rosterLive = true   // the guest's own roster, cached
            pane.model.activeIndex = session.tabs.firstIndex(where: { $0.active }) ?? 0
        } else {
            pane.model.rosterLive = false
            pane.model.tabs = [TabsModel.Tab(label: "shell")]
            pane.model.activeIndex = 0
        }
        // Attached mid in-place reboot: the cached tabs may be the previous
        // tmux server's. The pane follows the reboot like one that saw it
        // start (not live until the new server reports; the reboot's end
        // clears both flags).
        if session.rebootRequested { pane.rebootRequested = true }
        // Restore display state from the registry.
        pane.model.ipAddress = session.lastIP
        pane.model.fusionConfigurable = fusionConfigurable(profile)
        pane.model.fusionEngaged = session.fusionEngaged
        let unified = ensureUnifiedWindow()
        unified.addPane(pane, select: !quiet)
        if !quiet {
            NSApp.setActivationPolicy(.regular)
            unified.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        refreshStreamingState()
        refreshSidebar()
        updateStatusMenu()
    }

    /// Demote to a background (no Dock icon) agent when no session window or
    /// the picker is visible — VMs keep running. Promoted back to `.regular`
    /// at the window-show sites (`attachWindow`, the picker opener).
    @MainActor
    func updateActivationPolicy() {
        // Client only: never a menu-bar-only app (it quits with its last
        // window instead), so the connect window keeps its Dock icon.
        if ClientOnlyMode.isOn { NSApp.setActivationPolicy(.regular); return }
        // Fat-client mirror windows count as session UI: a pure fat client
        // must keep its Dock icon / ⌘Tab presence like any local session.
        let hasSessionUI = (unifiedWindow?.isVisible == true) || !profileWindows.isEmpty
            || !remoteHostWindows.isEmpty
        if !hasSessionUI && mainWindow == nil {
            NSApp.setActivationPolicy(.accessory)
        } else {
            NSApp.setActivationPolicy(.regular)
        }
    }
}
