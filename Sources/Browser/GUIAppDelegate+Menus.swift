import Cocoa
import Foundation
import SandboxEngine
import BrowserBridges
import Sparkle
import SwiftUI
@preconcurrency import Virtualization

extension GUIAppDelegate {
    // MARK: - Menu

    func setupMenu() {
        let mainMenu = NSMenu()

        // App menu
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: NSLocalizedString("About Bromure", comment: ""),
                        action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
                        keyEquivalent: "")
        appMenu.addItem(NSMenuItem.separator())
        if let updaterController {
            let checkItem = NSMenuItem(
                title: NSLocalizedString("Check for Updates\u{2026}", comment: ""),
                action: #selector(SPUStandardUpdaterController.checkForUpdates(_:)),
                keyEquivalent: ""
            )
            checkItem.target = updaterController
            appMenu.addItem(checkItem)
            appMenu.addItem(NSMenuItem.separator())
        }
        appMenu.addItem(withTitle: NSLocalizedString("Settings...", comment: ""),
                        action: #selector(showSettings(_:)),
                        keyEquivalent: ",")
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: NSLocalizedString("Hide Bromure", comment: ""),
                        action: #selector(NSApplication.hide(_:)),
                        keyEquivalent: "h")
        let hideOthers = NSMenuItem(
            title: NSLocalizedString("Hide Others", comment: ""),
            action: #selector(NSApplication.hideOtherApplications(_:)),
            keyEquivalent: "h"
        )
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(hideOthers)
        appMenu.addItem(withTitle: NSLocalizedString("Show All", comment: ""),
                        action: #selector(NSApplication.unhideAllApplications(_:)),
                        keyEquivalent: "")
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: NSLocalizedString("Quit Bromure", comment: ""),
                        action: #selector(NSApplication.terminate(_:)),
                        keyEquivalent: "q")
        let appItem = NSMenuItem()
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        // File menu
        let fileMenu = NSMenu(title: NSLocalizedString("File", comment: ""))
        // Safari's trio: ⌘N opens another window of the front window's
        // profile, ⇧⌘N a fresh private one, and the submenu lists every
        // profile (rebuilt on open by the menu delegate).
        fileMenu.addItem(withTitle: NSLocalizedString("New Window", comment: ""),
                         action: #selector(newWindowAction(_:)),
                         keyEquivalent: "n")
        let privateItem = NSMenuItem(
            title: NSLocalizedString("New Private Window", comment: ""),
            action: #selector(newPrivateWindowAction(_:)),
            keyEquivalent: "n")
        privateItem.keyEquivalentModifierMask = [.command, .shift]
        fileMenu.addItem(privateItem)
        let profilesItem = NSMenuItem(
            title: NSLocalizedString("New Window With Profile", comment: ""),
            action: nil, keyEquivalent: "")
        let profilesMenu = NSMenu(title: NSLocalizedString("New Window With Profile", comment: ""))
        profilesMenu.delegate = self
        profilesItem.submenu = profilesMenu
        self.profilesSubmenu = profilesMenu
        fileMenu.addItem(profilesItem)
        fileMenu.addItem(NSMenuItem.separator())
        fileMenu.addItem(withTitle: NSLocalizedString("Manage Profiles…", comment: ""),
                         action: #selector(manageProfilesAction(_:)), keyEquivalent: "")
        fileMenu.addItem(withTitle: NSLocalizedString("New Profile\u{2026}", comment: ""),
                         action: #selector(newProfileAction(_:)),
                         keyEquivalent: "")
        fileMenu.addItem(withTitle: NSLocalizedString("Edit Profile\u{2026}", comment: ""),
                         action: #selector(editProfileAction(_:)),
                         keyEquivalent: "")
        fileMenu.addItem(withTitle: NSLocalizedString("Delete Profile\u{2026}", comment: ""),
                         action: #selector(deleteProfileAction(_:)),
                         keyEquivalent: "")
        fileMenu.addItem(NSMenuItem.separator())
        fileMenu.addItem(withTitle: NSLocalizedString("Open Trace\u{2026}", comment: ""),
                         action: #selector(openTraceFileAction(_:)),
                         keyEquivalent: "o")
        fileMenu.addItem(NSMenuItem.separator())
        fileMenu.addItem(withTitle: NSLocalizedString("Recreate Base Image\u{2026}", comment: ""),
                         action: #selector(recreateBaseImageAction(_:)),
                         keyEquivalent: "")
        fileMenu.addItem(NSMenuItem.separator())
        let printItem = NSMenuItem(
            title: NSLocalizedString("Print\u{2026}", comment: ""),
            action: #selector(printAction(_:)),
            keyEquivalent: "p"
        )
        // Explicit target so ⌘P routes here from the native-chrome key
        // monitor's performKeyEquivalent fallback (and so validateMenuItem
        // below gates availability on the key window's session).
        printItem.target = self
        fileMenu.addItem(printItem)
        fileMenu.addItem(NSMenuItem.separator())
        fileMenu.addItem(withTitle: NSLocalizedString("Close Window", comment: ""),
                         action: #selector(NSWindow.performClose(_:)),
                         keyEquivalent: "w")
        let fileItem = NSMenuItem()
        fileItem.submenu = fileMenu
        mainMenu.addItem(fileItem)

        // View menu
        let viewMenu = NSMenu(title: NSLocalizedString("View", comment: ""))
        // No key equivalent: ⌘D belongs to Bookmarks ▸ Bookmark This Tab.
        viewMenu.addItem(withTitle: NSLocalizedString("Toggle File Drawer", comment: ""),
                         action: #selector(toggleFileDrawerAction(_:)),
                         keyEquivalent: "")
        viewMenu.addItem(NSMenuItem.separator())
        viewMenu.addItem(withTitle: NSLocalizedString("VM Services", comment: ""),
                         action: #selector(showVsockDiagnosticAction(_:)),
                         keyEquivalent: "")
        let viewItem = NSMenuItem()
        viewItem.submenu = viewMenu
        // Added to mainMenu after Edit/Bookmarks below to land the
        // File · Edit · Bookmarks · View · Window order.

        // Bookmarks menu. The chords are owned by the native-chrome key
        // monitor (⌥⌘B routes here via performKeyEquivalent; ⇧⌘B / ⌘D
        // forward straight to the guest), so set an explicit target so the
        // items fire from that fallback and respond to mouse clicks too.
        let bookmarksMenu = NSMenu(title: NSLocalizedString("Bookmarks", comment: ""))
        let bookmarkManagerItem = NSMenuItem(
            title: NSLocalizedString("Open Bookmarks Manager", comment: ""),
            action: #selector(openBookmarksManagerAction(_:)),
            keyEquivalent: "b")
        bookmarkManagerItem.keyEquivalentModifierMask = [.command, .option]
        bookmarkManagerItem.target = self
        bookmarksMenu.addItem(bookmarkManagerItem)
        let bookmarksBarItem = NSMenuItem(
            title: NSLocalizedString("Toggle Bookmarks Bar", comment: ""),
            action: #selector(toggleBookmarksBarAction(_:)),
            keyEquivalent: "b")
        bookmarksBarItem.keyEquivalentModifierMask = [.command, .shift]
        bookmarksBarItem.target = self
        bookmarksMenu.addItem(bookmarksBarItem)
        let bookmarkTabItem = NSMenuItem(
            title: NSLocalizedString("Bookmark This Tab", comment: ""),
            action: #selector(bookmarkThisTabAction(_:)),
            keyEquivalent: "d")
        bookmarkTabItem.target = self
        bookmarksMenu.addItem(bookmarkTabItem)
        // Everything above is static; the live bookmark tree (mirrored from
        // the key window's Chromium, like Chrome's own Bookmarks menu) is
        // appended below on each open via the menu delegate.
        bookmarksStaticItemCount = bookmarksMenu.numberOfItems
        bookmarksMenu.delegate = self
        self.bookmarksMenu = bookmarksMenu
        let bookmarksItem = NSMenuItem()
        bookmarksItem.submenu = bookmarksMenu

        // History menu. Fully rebuilt on open from the key window's session
        // (Recently Closed / Recently Visited sections + Show Full History),
        // so its contents are created by the menu delegate, not here.
        let historyMenu = NSMenu(title: NSLocalizedString("History", comment: ""))
        historyMenu.delegate = self
        self.historyMenu = historyMenu
        let historyItem = NSMenuItem()
        historyItem.submenu = historyMenu

        // Edit menu
        let editMenu = NSMenu(title: NSLocalizedString("Edit", comment: ""))
        // Undo/Redo target the first responder's undo manager (the address
        // field's editor in native-tabs mode). Selector(("undo:")) because
        // there's no typed selector for the responder-chain undo action.
        editMenu.addItem(withTitle: NSLocalizedString("Undo", comment: ""), action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: NSLocalizedString("Redo", comment: ""), action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(withTitle: NSLocalizedString("Cut", comment: ""), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: NSLocalizedString("Copy", comment: ""), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: NSLocalizedString("Paste", comment: ""), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: NSLocalizedString("Select All", comment: ""), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let editItem = NSMenuItem()
        editItem.submenu = editMenu
        // Menu bar order: File · Edit · Bookmarks · History · View · Window.
        mainMenu.addItem(editItem)
        mainMenu.addItem(bookmarksItem)
        mainMenu.addItem(historyItem)
        mainMenu.addItem(viewItem)

        // Window menu
        let windowMenu = NSMenu(title: NSLocalizedString("Window", comment: ""))
        windowMenu.addItem(withTitle: NSLocalizedString("Minimize", comment: ""), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        let windowItem = NSMenuItem()
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)
        NSApp.windowsMenu = windowMenu

        let graphics = NSMenu(title: "GPU")
        graphics.autoenablesItems = false
        graphics.delegate = self
        let graphicsItem = NSMenuItem(title: "GPU", action: nil, keyEquivalent: "")
        graphicsItem.submenu = graphics
        mainMenu.addItem(graphicsItem)
        self.graphicsMenu = graphics
        self.graphicsMenuItem = graphicsItem
        NSApp.mainMenu = mainMenu
        MainActor.assumeIsolated { updateGraphicsMenu() }
        graphicsMenuTimer?.invalidate()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateGraphicsMenu() }
        }
        graphicsMenuTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    @MainActor private func updateGraphicsMenu() {
        guard let menu = graphicsMenu else { return }
        let open = sessions.filter { !$0.closing && $0.window.isVisible }
        let active = keyWindowSession() ?? open.last
        let renderer = active?.rendererDisplayName ?? "Software"
        let title = active == nil ? "GPU" : renderer
        graphicsMenuItem?.title = title
        graphicsMenuItem?.image = active?.usesMetalRenderer == true ? MetalRendererBadge.image(size: 18) : nil
        menu.title = title
        guard !graphicsMenuOpen else { return }
        menu.removeAllItems()
        let status = NSMenuItem(title: active == nil ? "No browser window active" : "Renderer: " + renderer,
                                action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        menu.addItem(.separator())
        let toggle = NSMenuItem(title: "Use Metal Renderer", action: #selector(toggleMetalRendererAction(_:)), keyEquivalent: "")
        toggle.target = self
        toggle.isEnabled = MetalRendererPreference.isSupported
        toggle.state = MetalRendererPreference.isSupported && MetalRendererPreference.isEnabled ? .on : .off
        toggle.toolTip = MetalRendererPreference.isSupported ? "Applies to new browser windows." : "Requires macOS 27 or later."
        menu.addItem(toggle)
        if open.count > 1 {
            menu.addItem(.separator())
            for session in open {
                let name = session.profile?.name ?? session.window.title
                let item = NSMenuItem(title: name + ": " + session.rendererDisplayName, action: nil, keyEquivalent: "")
                item.isEnabled = false
                menu.addItem(item)
            }
        }
    }

    @MainActor @objc private func toggleMetalRendererAction(_ sender: Any?) {
        guard MetalRendererPreference.isSupported else { return }
        state.setMetalRendererEnabled(!MetalRendererPreference.isEnabled)
        updateGraphicsMenu()
    }

    // MARK: - Actions

    // MARK: - Window / profile actions

    /// ⌘N: another window in the front window's VM when it has shared
    /// windows; otherwise a new VM, chosen in the profile chooser (the
    /// front window's profile preselected).
    @MainActor @objc func newWindowAction(_ sender: Any?) {
        if let owner = keyWindowSession()?.sharedOwner ?? sessions.last(where: { !$0.closing })?.sharedOwner {
            owner.createWindow()
            return
        }
        chooseProfileAndOpen(preselecting: keyWindowSession()?.profile?.id
                             ?? sessions.last(where: { !$0.closing })?.profile?.id)
    }

    /// ⇧⌘N: a fresh ephemeral VM.
    @MainActor @objc func newPrivateWindowAction(_ sender: Any?) {
        if let profile = privateProfile() {
            if let owner = sessions.first(where: { $0.profile?.id == profile.id && !$0.closing })?.sharedOwner {
                owner.createWindow(); return
            }
            openWindow(forProfileID: profile.id)
        } else {
            openNewBrowser()
        }
    }

    /// File ▸ New Window With Profile ▸ <name>.
    @MainActor @objc func openProfileWindowAction(_ sender: Any?) {
        guard let item = sender as? NSMenuItem,
              let id = item.representedObject as? UUID else { return }
        openWindow(forProfileID: id)
    }

    /// Open (or, for a persistent profile that already has one, focus)
    /// the window for a profile. Queues the launch while the pool warms.
    @MainActor func openWindow(forProfileID id: UUID, initialURL: URL? = nil) {
        guard let profile = state.profileManager.profile(withID: id) else { return }
        guard state.pool != nil, state.poolReady else {
            pendingLaunch = .profile(id, initialURL)
            if state.phase != .ready { showSetupWindow() }
            return
        }
        openNewBrowser(with: profile, initialURL: initialURL)
    }

    @MainActor @objc func newProfileAction(_ sender: Any?) {
        profileEditor.presentNewProfile()
    }

    /// Edit the front window's profile (or the start-up one).
    @MainActor @objc func editProfileAction(_ sender: Any?) {
        guard let profile = keyWindowSession()?.profile ?? startupProfile() else { return }
        profileEditor.presentSettings(for: profile)
    }

    @MainActor func hasProfileResourcesInUse(_ id: UUID) -> Bool {
        if launches.contains(id) { return true } // A launch may already hold a profile disk before its session exists.
        return (sessions + retiredSessions).contains { $0.profile?.id == id && !$0.hasReleasedVMResources }
    }

    @MainActor @objc func manageProfilesAction(_ sender: Any?) { profileEditor.presentPicker() }

    @MainActor @objc func deleteProfileAction(_ sender: Any?) {
        guard let profile = keyWindowSession()?.profile ?? startupProfile() else { return }
        profileEditor.confirmDelete(profileID: profile.id)
    }

    @MainActor private func rebuildProfilesSubmenu() {
        guard let menu = profilesSubmenu else { return }
        menu.removeAllItems()
        for entry in profileMenuEntries(current: nil) {
            let title = entry.hasOpenWindow && entry.isPersistent
                ? String(format: NSLocalizedString("Show %@ Window", comment: "File menu: focus the open window of a persistent profile"), entry.name)
                : String(format: NSLocalizedString("New %@ Window", comment: "File menu: open a window in this profile"), entry.name)
            let item = NSMenuItem(title: title, action: #selector(openProfileWindowAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = entry.id
            item.image = ProfileSwatch.dotImage(for: entry.color)
            menu.addItem(item)
        }
    }

    @MainActor @objc func toggleFileDrawerAction(_ sender: Any?) {
        // Find the active browser session for the key window
        guard let keyWindow = NSApp.keyWindow,
              let session = sessions.first(where: { $0.window === keyWindow }),
              session.hasFileTransfer else { return }
        session.toggleDrawer()
    }

    /// Resolve the key window's session for the Bookmarks menu actions.
    @MainActor private func keyWindowSession() -> BrowserSession? {
        guard let keyWindow = NSApp.keyWindow else { return nil }
        return sessions.first(where: { $0.window === keyWindow })
    }

    @MainActor @objc func openBookmarksManagerAction(_ sender: Any?) {
        keyWindowSession()?.openBookmarksManager()
    }

    @MainActor @objc func toggleBookmarksBarAction(_ sender: Any?) {
        // Toggle bookmarks bar = Chromium's ⌃⇧B. Injected via xdotool in the
        // guest (the ⇧⌘B keyboard path forwards the real event through VZ;
        // a menu click can't, so it goes through the tab-agent instead).
        keyWindowSession()?.tabBridge?.sendChord("ctrl+shift+b")
    }

    @MainActor @objc func bookmarkThisTabAction(_ sender: Any?) {
        // Bookmark the current tab = Chromium's ⌃D.
        keyWindowSession()?.tabBridge?.sendChord("ctrl+d")
    }

    @MainActor @objc func openBookmarkAction(_ sender: Any?) {
        guard let item = sender as? NSMenuItem,
              let url = item.representedObject as? String else { return }
        keyWindowSession()?.navigateActiveTab(to: url)
    }

    // MARK: - Bookmarks menu mirroring (NSMenuDelegate)

    @MainActor @objc func menuWillOpen(_ menu: NSMenu) {
        if menu === graphicsMenu { graphicsMenuOpen = true }
    }

    @MainActor @objc func menuDidClose(_ menu: NSMenu) {
        if menu === graphicsMenu { graphicsMenuOpen = false; updateGraphicsMenu() }
    }

    @MainActor @objc func menuNeedsUpdate(_ menu: NSMenu) {
        // Paint immediately from the key window's cache (no flicker on
        // reopen), then refresh from the guest for next time. A menu-bar
        // menu won't repaint after this returns, so the cache is also warmed
        // when the bridge connects — that's what makes the first open show.
        if menu === graphicsMenu {
            updateGraphicsMenu()
        } else if menu === bookmarksMenu {
            rebuildBookmarksMenu()
            guard let session = keyWindowSession() else { return }
            Task { @MainActor in
                if let tree = await session.loadBookmarks() {
                    session.cachedBookmarkTree = tree
                    rebuildBookmarksMenu()
                }
            }
        } else if menu === historyMenu {
            rebuildHistoryMenu()
            guard let session = keyWindowSession() else { return }
            Task { @MainActor in
                if let lists = await session.loadHistory() {
                    session.cachedHistory = lists
                    rebuildHistoryMenu()
                }
            }
        } else if menu === profilesSubmenu {
            rebuildProfilesSubmenu()
        }
    }

    @MainActor private func rebuildBookmarksMenu() {
        guard let menu = bookmarksMenu else { return }
        while menu.numberOfItems > bookmarksStaticItemCount {
            menu.removeItem(at: menu.numberOfItems - 1)
        }
        guard let tree = keyWindowSession()?.cachedBookmarkTree,
              !(tree.bookmarkBar.isEmpty && tree.other.isEmpty) else { return }
        menu.addItem(.separator())
        for node in tree.bookmarkBar { menu.addItem(makeBookmarkItem(node)) }
        if !tree.other.isEmpty {
            let otherItem = NSMenuItem(
                title: NSLocalizedString("Other Bookmarks", comment: ""),
                action: nil, keyEquivalent: "")
            let otherMenu = NSMenu()
            for node in tree.other { otherMenu.addItem(makeBookmarkItem(node)) }
            otherItem.submenu = otherMenu
            menu.addItem(otherItem)
        }
    }

    @MainActor private func makeBookmarkItem(_ node: TabBridge.BookmarkNode) -> NSMenuItem {
        if node.isFolder {
            let title = node.name.isEmpty ? NSLocalizedString("Untitled Folder", comment: "") : node.name
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let submenu = NSMenu()
            if node.children.isEmpty {
                let empty = NSMenuItem(
                    title: NSLocalizedString("(Empty)", comment: ""),
                    action: nil, keyEquivalent: "")
                empty.isEnabled = false
                submenu.addItem(empty)
            } else {
                for child in node.children { submenu.addItem(makeBookmarkItem(child)) }
            }
            item.submenu = submenu
            return item
        }
        let url = node.url ?? ""
        let item = NSMenuItem(
            title: node.name.isEmpty ? TabBridge.truncatedMenuTitle(url) : node.name,
            action: #selector(openBookmarkAction(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = url
        item.toolTip = url
        return item
    }

    // MARK: - History menu mirroring

    @MainActor @objc func showFullHistoryAction(_ sender: Any?) {
        keyWindowSession()?.navigateActiveTab(to: "chrome://history/")
    }

    @MainActor @objc func openHistoryEntryAction(_ sender: Any?) {
        guard let item = sender as? NSMenuItem,
              let url = item.representedObject as? String else { return }
        keyWindowSession()?.navigateActiveTab(to: url)
    }

    @MainActor private func rebuildHistoryMenu() {
        guard let menu = historyMenu else { return }
        menu.removeAllItems()
        if let lists = keyWindowSession()?.cachedHistory {
            if !lists.recentlyClosed.isEmpty {
                menu.addItem(.sectionHeader(title: NSLocalizedString("Recently Closed", comment: "")))
                for e in lists.recentlyClosed { menu.addItem(makeHistoryItem(e)) }
            }
            if !lists.recentlyVisited.isEmpty {
                menu.addItem(.sectionHeader(title: NSLocalizedString("Recently Visited", comment: "")))
                for e in lists.recentlyVisited { menu.addItem(makeHistoryItem(e)) }
            }
            if !(lists.recentlyClosed.isEmpty && lists.recentlyVisited.isEmpty) {
                menu.addItem(.separator())
            }
        }
        // Always present (greyed out by validateMenuItem when not native).
        let full = NSMenuItem(
            title: NSLocalizedString("Show Full History", comment: ""),
            action: #selector(showFullHistoryAction(_:)), keyEquivalent: "y")
        full.target = self
        menu.addItem(full)
    }

    @MainActor private func makeHistoryItem(_ entry: TabBridge.HistoryEntry) -> NSMenuItem {
        let item = NSMenuItem(
            title: entry.title.isEmpty ? TabBridge.truncatedMenuTitle(entry.url) : entry.title,
            action: #selector(openHistoryEntryAction(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = entry.url
        item.toolTip = entry.url
        return item
    }

    @MainActor @objc func toggleWarpAction(_ sender: Any?) {
        guard let keyWindow = NSApp.keyWindow,
              let session = sessions.first(where: { $0.window === keyWindow }) else { return }
        session.toggleWarp()
    }

    @MainActor @objc func printAction(_ sender: Any?) {
        guard let keyWindow = NSApp.keyWindow,
              let session = sessions.first(where: { $0.window === keyWindow }) else { return }
        session.printActiveTab()
    }

    /// Enable File ▸ Print only when the key window's session can print.
    /// When it can't, the disabled item means ⌘P fires nothing — and the
    /// native-chrome monitor still swallows the event, so Chromium's hidden
    /// print dialog stays suppressed.
    @MainActor @objc func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(printAction(_:)) {
            return keyWindowSession()?.canPrint ?? false
        }
        // Bookmarks menu (fixed commands + the mirrored tree's links): only
        // meaningful when the front window is a native-tabs VZ session.
        if item.action == #selector(openBookmarksManagerAction(_:))
            || item.action == #selector(toggleBookmarksBarAction(_:))
            || item.action == #selector(bookmarkThisTabAction(_:))
            || item.action == #selector(openBookmarkAction(_:))
            || item.action == #selector(showFullHistoryAction(_:))
            || item.action == #selector(openHistoryEntryAction(_:)) {
            return keyWindowSession()?.isNativeChrome ?? false
        }
        // File drawer: only when this session can transfer files (uploads or
        // downloads enabled — `hasFileTransfer` tracks the live bridge).
        if item.action == #selector(toggleFileDrawerAction(_:)) {
            return keyWindowSession()?.hasFileTransfer ?? false
        }
        if item.action == #selector(editProfileAction(_:))
            || item.action == #selector(deleteProfileAction(_:)) {
            guard let profile = keyWindowSession()?.profile ?? startupProfile() else { return false }
            let managed = state.profileManager.isManaged(profile.id)
            item.title = item.action == #selector(editProfileAction(_:))
                ? (managed
                   ? String(format: NSLocalizedString("View \u{201C}%@\u{201D} Settings\u{2026}", comment: "Profile menu: read-only settings of a managed profile"), profile.name)
                   : String(format: NSLocalizedString("Edit \u{201C}%@\u{201D}\u{2026}", comment: "Profile menu: edit the current profile"), profile.name))
                : String(format: NSLocalizedString("Delete \u{201C}%@\u{201D}\u{2026}", comment: "Profile menu: delete the current profile"), profile.name)
            return item.action == #selector(editProfileAction(_:)) || !managed
        }
        if item.action == #selector(newWindowAction(_:))
            || item.action == #selector(newPrivateWindowAction(_:))
            || item.action == #selector(openProfileWindowAction(_:)) {
            return state.phase == .ready
        }
        return true
    }

    @MainActor @objc func openTraceFileAction(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.message = NSLocalizedString("Open a saved session recording", comment: "")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let data = try? Data(contentsOf: url),
              let events = try? JSONDecoder().decode([TraceEvent].self, from: data) else {
            let alert = NSAlert()
            alert.messageText = NSLocalizedString("Invalid Trace File", comment: "")
            alert.informativeText = NSLocalizedString("The file could not be read as a Bromure session recording.", comment: "")
            alert.alertStyle = .warning
            alert.runModal()
            return
        }

        let name = url.deletingPathExtension().lastPathComponent
        let hostnames = Array(Set(events.compactMap(\.hostname))).sorted()
        let traceView = TraceView(events: events, sessionName: name, availableHostnames: hostnames)
        let hostView = NSHostingView(rootView: traceView)
        hostView.setFrameSize(NSSize(width: 1200, height: 700))

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 700),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        win.title = "Session Recording \u{2014} \(name)"
        win.contentView = hostView
        win.contentMinSize = NSSize(width: 800, height: 400)
        win.animationBehavior = .none
        win.center()
        win.makeKeyAndOrderFront(nil)
        win.isReleasedWhenClosed = false
    }

    @MainActor @objc func toggleTraceRecordingAction(_ sender: Any?) {
        guard let keyWindow = NSApp.keyWindow,
              let session = sessions.first(where: { $0.window === keyWindow }) else { return }
        session.toggleTraceRecording()
    }

    @MainActor @objc func showTraceAction(_ sender: Any?) {
        guard let keyWindow = NSApp.keyWindow,
              let session = sessions.first(where: { $0.window === keyWindow }),
              session.traceBridge != nil else { return }
        session.showTraceViewer()
    }

    @MainActor @objc func toggleWebcamEffectsAction(_ sender: Any?) {
        guard let keyWindow = NSApp.keyWindow,
              let session = sessions.first(where: { $0.window === keyWindow }),
              session.hasWebcam else { return }
        session.showEffectsPanel()
    }

    @MainActor @objc func showEnrollmentAction(_ sender: Any?) {
        if let win = enrollmentWindow, win.isVisible {
            win.makeKeyAndOrderFront(nil)
            return
        }
        let view = EnrollmentView(state: state) { [weak self] in
            self?.enrollmentWindow?.close()
            self?.enrollmentWindow = nil
        }
        let hosting = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: .zero,
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false,
        )
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.title = NSLocalizedString("Enroll in Enterprise Management",
                                         comment: "Enrollment window title bar")
        window.center()
        window.makeKeyAndOrderFront(nil)
        self.enrollmentWindow = window
    }

    @MainActor @objc func showVsockDiagnosticAction(_ sender: Any?) {
        if let existing = diagnosticWindow, existing.isVisible {
            existing.makeKeyAndOrderFront(nil)
            return
        }
        let view = VsockDiagnosticView { [weak self] in
            self?.sessions.map { $0.vsockDiagnostic() } ?? []
        }
        let host = NSHostingView(rootView: view)
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 400),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = NSLocalizedString("VM Services", comment: "")
        win.isReleasedWhenClosed = false
        win.contentView = host
        win.center()
        win.makeKeyAndOrderFront(nil)
        diagnosticWindow = win
    }

    @MainActor @objc func recreateBaseImageAction(_ sender: Any?) {
        let alert = NSAlert()
        alert.messageText = NSLocalizedString("Recreate base image?", comment: "")
        alert.informativeText = NSLocalizedString("This will close all browser windows, delete the current base image, and rebuild it from scratch. This may take several minutes.", comment: "")
        alert.alertStyle = .warning
        alert.addButton(withTitle: NSLocalizedString("Recreate", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        if alert.runModal() == .alertFirstButtonReturn {
            // Kill all running VMs first
            Task { @MainActor in
                await closeAllSessions()

                state.regenerateImage()
                pendingLaunch = .launchPicker
                showSetupWindow()
            }
        }
    }
}
