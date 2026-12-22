import Cocoa
import Foundation
import SandboxEngine
import BrowserBridges
import Sparkle
import SwiftUI
@preconcurrency import Virtualization

// MARK: - GUI App Delegate

final class GUIAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate, NSMenuItemValidation {
    let state: AppState
    var sessions: [BrowserSession] = []
    /// Retired sessions kept alive permanently to prevent VZ dispatch source
    /// use-after-free crashes during dealloc. These are lightweight after cleanup.
    var retiredSessions: [BrowserSession] = []
    /// First-run / rebuild progress window. Shown only while the engine
    /// isn't ready; browser windows open directly once it is.
    var setupWindow: NSWindow?
    /// Create / edit / delete profile windows (chip menu, File menu,
    /// AppleScript).
    private(set) var profileEditor: ProfileEditorController!
    /// A window the user asked for before the pool was ready; opened by
    /// the pool-ready hook.
    var pendingLaunch: PendingLaunch?
    enum PendingLaunch {
        /// App launch: ask which profile and network to boot.
        case launchPicker
        /// Unattended runs (BROMURE_SKIP_LAUNCH_PICKER): open the startup
        /// profile directly.
        case startup
        case profile(UUID, URL?, network: String? = nil)
    }
    /// The launch picker, while it is up.
    var launchPickerWindow: NSWindow?
    private var launchPickerCompletion: ((LaunchChoice?) -> Void)?
    /// File ▸ New Window With Profile — rebuilt on each open.
    weak var profilesSubmenu: NSMenu?
    var settingsWindow: NSWindow?
    var diagnosticWindow: NSWindow?
    var eulaWindow: NSWindow?
    /// The Bookmarks menu and the number of fixed items at its top; the
    /// mirrored bookmark tree is rebuilt below that mark on each open.
    weak var bookmarksMenu: NSMenu?
    var bookmarksStaticItemCount = 0
    /// The History menu, rebuilt from the key window's session on each open.
    weak var historyMenu: NSMenu?
    weak var graphicsMenu: NSMenu?
    weak var graphicsMenuItem: NSMenuItem?
    var graphicsMenuTimer: Timer?
    var graphicsMenuOpen = false
    var consentWindow: NSWindow?
    var enrollmentWindow: NSWindow?
    /// Sparkle auto-updater. Retained strongly — if this deallocates, scheduled
    /// update checks stop firing. Initialised in applicationDidFinishLaunching.
    var updaterController: SPUStandardUpdaterController?
    var isTerminating = false
    var launches = ProfileLaunches()
    /// Launches waiting for a VM; quitting waits for them to let go of it.
    var claimsUnderWay = 0
    var pendingURL: URL?
    var automationServer: AutomationServer?
    private var icloudPasswordsBridge: ICloudPasswordsBridge?
    private var icloudPasswordsConnecting = false

    init(state: AppState) {
        self.state = state
    }

    /// Lazily connect to iCloud Passwords when first needed.
    /// Returns the bridge if connected, nil otherwise.
    @MainActor func getOrConnectICloudPasswords(window: NSWindow?) async -> ICloudPasswordsBridge? {
        if let bridge = icloudPasswordsBridge { return bridge }
        guard !icloudPasswordsConnecting else { return nil }
        guard ICloudPasswordsBridge.isAvailable else { return nil }

        icloudPasswordsConnecting = true
        let bridge = ICloudPasswordsBridge()
        let ok = await bridge.connect(window: window)
        icloudPasswordsConnecting = false

        if ok {
            icloudPasswordsBridge = bridge
            return bridge
        }
        return nil
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Before the first session: what a crash, or a quit cut short, left behind.
        _ = SessionScratch.current
        SessionScratch.sweepLegacyLeftovers()

        // Disable macOS "press and hold" so a held letter key repeats in the
        // native-tabs URL field instead of popping the accent/diacritic
        // picker (à á â ã …). With the key-repeat filter now letting repeats
        // through to the field editor, AppKit would otherwise show that menu
        // for accent-capable letters. The only native text field in the app
        // is the address bar, where key repeat is what's wanted; same trick
        // VS Code / terminals use. Registration domain so we don't persist
        // anything to the user's prefs.
        UserDefaults.standard.register(defaults: ["ApplePressAndHoldEnabled": false])

        // Sparkle must be started before we wire up the menu so the menu item
        // has a live target. The standard controller begins its first check
        // after SUScheduledCheckInterval; immediate checks come from the menu.
        // Silently no-op when SUPublicEDKey is not populated (dev builds) —
        // Sparkle logs the reason internally and refuses updates.
        updaterController = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )
        // The stale-image refresh prompt defers to Sparkle so the user is
        // never asked to sit through two upgrade dialogs in a row.
        state.updateAlertActive = { [weak self] in
            self?.updaterController?.updater.sessionInProgress ?? false
        }
        setupMenu()
        NSApp.activate(ignoringOtherApps: true)

        // Start watching for host network changes so bridged-mode VMs can
        // renew their DHCP lease when Wi-Fi roams or Ethernet switches.
        HostNetworkWatcher.shared.start()
        // …and so a pool that failed offline retries once the network is back.
        HostNetworkWatcher.shared.onChange { [weak self] in self?.state.hostNetworkDidChange() }

        // Managed-profile sync: initial fetch on launch, periodic refresh
        // every 15 min while the app is running. No-op if not enrolled.
        state.startManagedSync()

        // Live mTLS rotation: when the sync pipeline issues a fresh leaf
        // for a managed profile, push the new cert+key+CA into every
        // open session for that profile so long-running VMs don't have
        // to restart to pick it up. Also invalidates the host-side
        // SecIdentity cache used by CloudTraceUploader so its own mTLS
        // connections to analytics.bromure.io start using the new leaf
        // on the next handshake.
        ManagedProfileSync.onProfileMTLSRenewed = { [weak self] profileId in
            Task { @MainActor in self?.handleMTLSRenewed(profileId: profileId) }
        }

        // Re-sync whenever the app becomes active (user comes back from a
        // different app or unlocks the machine).
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main,
        ) { [weak self] _ in
            Task { @MainActor in self?.state.syncManagedProfiles(trigger: "activate") }
        }

        state.onCloseAllSessions = { [weak self] in
            guard let self else { return }
            await self.closeAllSessions()
        }

        state.onPoolReady = { [weak self] in
            guard let self else { return }
            self.hideSetupWindow()
            if let url = self.pendingURL {
                self.pendingURL = nil
                // A profile/network already picked at launch takes the link.
                if case .profile(let id, nil, let network)? = self.pendingLaunch,
                   let profile = self.state.profileManager.profile(withID: id) {
                    self.pendingLaunch = nil
                    self.openNewBrowser(with: profile, initialURL: url, networkOverride: network)
                    return
                }
                self.pendingLaunch = nil
                // Re-enter the normal URL handling flow now that the pool is ready
                self.application(NSApp, open: [url])
                return
            }
            self.performPendingLaunch()
        }

        state.onShowEnrollment = { [weak self] in
            self?.showEnrollmentAction(nil)
        }

        profileEditor = ProfileEditorController(state: state, delegate: self)
        state.onOpenProfileSettings = { [weak self] profileID, category in
            self?.profileEditor.presentSettings(forProfileID: profileID, category: category)
        }

        // The chip menus in every open window mirror the roster; re-render
        // them whenever a profile is created, edited or deleted.
        observeProfileRoster()

        // Start automation server if enabled
        startAutomationServerIfNeeded()

        // Observe automation toggle for dynamic start/stop
        NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let enabled = UserDefaults.standard.bool(forKey: "automation.enabled")
                if enabled && self.automationServer == nil {
                    self.startAutomationServerIfNeeded()
                } else if !enabled && self.automationServer != nil {
                    self.stopAutomationServer()
                } else if let server = self.automationServer,
                          (server.bindAddress, server.port) != Self.automationEndpoint {
                    self.startAutomationServerIfNeeded()
                }
            }
        }

        // Like Safari: launching the app opens a browser window. The
        // engine check kicks the pool; until it's warm the setup window
        // shows progress and the window opens from the pool-ready hook.
        if let kind = ProcessInfo.processInfo.environment["BROMURE_DEBUG_SETUP_UI"],
           state.applySetupPreview(kind) {
            if let look = ProcessInfo.processInfo.environment["BROMURE_DEBUG_SETUP_APPEARANCE"] {
                NSApp.appearance = NSAppearance(named: look == "dark" ? .darkAqua : .aqua)
            }
            showSetupWindow()
            snapshotSetupWindowIfRequested()
            return
        }
        // Nothing boots until the profile chooser is answered.
        // BROMURE_SKIP_LAUNCH_PICKER: unattended runs (e2e) open the
        // startup profile directly.
        if ProcessInfo.processInfo.environment["BROMURE_SKIP_LAUNCH_PICKER"] == nil {
            pendingLaunch = .launchPicker
        } else {
            pendingLaunch = .startup
        }
        state.checkState()
        if state.poolReady {
            performPendingLaunch()
        } else {
            showSetupWindow()
        }
    }

    // MARK: - Launch flow

    /// The profile a fresh window opens in when no window is key: the one
    /// chosen under "Open New Windows With" if it still exists, otherwise
    /// the most recently used one (``ProfileManager/allProfiles`` sorts by
    /// last use).
    @MainActor func startupProfile() -> Profile? {
        if let id = state.launchProfileID,
           let p = state.profileManager.profile(withID: id) { return p }
        if let id = state.selectedProfileID,
           let p = state.profileManager.profile(withID: id) { return p }
        return state.profileManager.allProfiles.first
    }

    /// The ephemeral profile "New Private Window" opens: the first
    /// non-persistent one (the built-in Private Browsing profile unless
    /// the user deleted it).
    @MainActor func privateProfile() -> Profile? {
        let all = state.profileManager.allProfiles
        return all.first { $0.name == "Private Browsing" && !$0.isPersistent }
            ?? all.first { !$0.isPersistent }
    }

    @MainActor private func performPendingLaunch() {
        guard state.poolReady, let launch = pendingLaunch else { return }
        pendingLaunch = nil
        switch launch {
        case .startup, .launchPicker:
            guard sessions.isEmpty else { return }
            // Profiles load asynchronously (iCloud discovery); the pool
            // normally takes longer, but never open a profile-less window
            // just because the roster hasn't landed yet.
            guard state.profileManager.isReady else {
                pendingLaunch = launch
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(250))
                    self.performPendingLaunch()
                }
                return
            }
            if case .launchPicker = launch, presentProfileChooser() { return }
            if let profile = startupProfile() {
                openNewBrowser(with: profile)
            } else {
                openNewBrowser()
            }
        case .profile(let id, let url, let network):
            if let profile = state.profileManager.profile(withID: id) {
                openNewBrowser(with: profile, initialURL: url, networkOverride: network)
            }
        }
    }

    /// Show the profile chooser; the session it opens boots with the
    /// chosen profile and network. Fronts the chooser if it's already up.
    /// Returns false (nothing shown) when there is no profile to choose.
    @MainActor @discardableResult
    func presentProfileChooser(preselecting id: UUID? = nil) -> Bool {
        if let launchPickerWindow {
            launchPickerWindow.makeKeyAndOrderFront(nil)
            return true
        }
        return showLaunchPicker(initialProfileID: id) { [weak self] choice in
            guard let self else { return }
            // A link that arrived while the chooser was up opens in the
            // chosen session; Cancel drops it.
            let url = self.pendingURL
            self.pendingURL = nil
            guard let choice,
                  let profile = self.state.profileManager.profile(withID: choice.profileID) else { return }
            self.openNewBrowser(with: profile, initialURL: url, networkOverride: choice.network)
        }
    }

    /// ⌘N, a Dock click, "Open a Different Profile…": every new VM starts
    /// at the chooser. Queued while the engine isn't ready yet.
    @MainActor func chooseProfileAndOpen(preselecting id: UUID? = nil) {
        guard state.pool != nil, state.poolReady, state.profileManager.isReady else {
            pendingLaunch = .launchPicker
            if state.phase != .ready { showSetupWindow() } else { performPendingLaunch() }
            return
        }
        if !presentProfileChooser(preselecting: id) { openNewBrowser() }
    }

    /// The launch window: pick the profile to boot and the network its
    /// session uses. Non-modal so the automation server and AppleScript
    /// keep running while it waits. `completion` gets the choice, or nil
    /// on Cancel / close. Returns false (completion not called) when
    /// there is no profile to choose.
    @MainActor private func showLaunchPicker(initialProfileID: UUID? = nil,
                                             completion: @escaping (LaunchChoice?) -> Void) -> Bool {
        let profiles = state.profileManager.allProfiles
        guard !profiles.isEmpty else { return false }
        finishLaunchPicker(nil)  // never two pickers / dangling completions
        let initial = initialProfileID.flatMap { id in profiles.first { $0.id == id }?.id }
            ?? startupProfile()?.id ?? profiles[0].id
        let window = NSWindow(contentRect: .zero,
                              styleMask: [.titled, .closable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        let interfaces = VMConfig.bridgedInterfaces()
        let view = ObservedLaunchPicker(state: state) { [weak self] version in
            LaunchPickerView(
                profiles: profiles, initialProfileID: initial,
                interfaces: interfaces,
                suggestedColor: { [weak self] in self?.profileEditor.suggestedColor() },
                onCreateProfile: { [weak self] name, color in
                    guard let self else { return Profile(name: name, color: color) }
                    return self.profileEditor.createProfile(name: name, color: color)
                },
                onEditProfile: { [weak self] id in
                    self?.profileEditor.presentSettings(forProfileID: id)
                },
                profileVersion: version,
                currentProfiles: { [weak self] in
                    self?.state.profileManager.allProfiles ?? []
                },
                onOpen: { [weak self] choice in self?.finishLaunchPicker(choice) },
                onCancel: { [weak self] in self?.finishLaunchPicker(nil) }
            )
        }
        launchPickerCompletion = completion
        // Same chrome as the starting splash: the brand band runs up under
        // the traffic lights.
        let hosting = NSHostingView(rootView: view)
        hosting.safeAreaRegions = []
        window.contentView = hosting
        window.title = "Bromure"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.delegate = self  // title-bar close clears launchPickerWindow
        window.center()
        window.makeKeyAndOrderFront(nil)
        launchPickerWindow = window
        return true
    }

    /// Take the launch picker down and report `choice` (nil = cancelled)
    /// to whoever is waiting on it, exactly once.
    @MainActor func finishLaunchPicker(_ choice: LaunchChoice?) {
        let completion = launchPickerCompletion
        launchPickerCompletion = nil
        if let window = launchPickerWindow {
            launchPickerWindow = nil
            window.orderOut(nil)
        }
        completion?(choice)
    }

    /// Any other path (⌘N, a link from another app) opening a window
    /// first dismisses the picker as a cancel.
    @MainActor func closeLaunchPicker() { finishLaunchPicker(nil) }

    /// Re-run the profile-roster observation: bump every open window's
    /// chip so its menu re-renders, then re-arm (Observation fires once).
    @MainActor private func observeProfileRoster() {
        withObservationTracking {
            _ = state.profileVersion
            _ = state.phase
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.refreshProfileMenus()
                // Setup / rebuild / error states get the progress window
                // back (Settings ▸ Reset Base Image, a failed warm-up…).
                switch self.state.phase {
                case .needsSetup, .initializing, .error:
                    self.showSetupWindow()
                case .checking, .warmingUp, .ready:
                    break
                }
                self.observeProfileRoster()
            }
        }
    }

    /// Entries for the chip menu of the window running `current`, and for
    /// File ▸ New Window With Profile (current == nil).
    @MainActor func profileMenuEntries(current: UUID?) -> [ProfileMenuEntry] {
        state.profileManager.allProfiles.map { p in
            ProfileMenuEntry(
                id: p.id,
                name: p.name,
                color: p.color,
                isManaged: state.profileManager.isManaged(p.id),
                isPersistent: p.isPersistent,
                isCurrent: p.id == current,
                hasOpenWindow: sessions.contains { $0.profile?.id == p.id && !$0.closing }
            )
        }
    }

    @MainActor func refreshProfileMenus() {
        for session in sessions {
            session.refreshProfileChip()
        }
    }

    // MARK: - App Lifecycle

    func application(_ application: NSApplication, open urls: [URL]) {
        print("[URL] application(open:) called with \(urls)")
        let webURLs = urls.filter { $0.scheme == "http" || $0.scheme == "https" }
        guard let url = webURLs.first else {
            print("[URL] no http/https URLs found")
            return
        }

        print("[URL] sessions=\(sessions.count), phase=\(state.phase)")

        let profiles = state.profileManager.allProfiles

        // If the user has pinned a default profile for external links, use it
        // directly and skip the chooser. The stored value is a UUID string; if
        // it no longer matches (profile was deleted), fall through to the
        // regular flow so the chooser still appears when applicable.
        let defaultID = UserDefaults.standard.string(forKey: "links.defaultProfileID") ?? ""
        if !defaultID.isEmpty, state.phase == .ready,
           let chosen = profiles.first(where: { $0.id.uuidString == defaultID }) {
            let existingSession = openSession(for: chosen)
            if let session = existingSession {
                print("[URL] default profile '\(chosen.name)' → existing session")
                session.navigateTo(url: url)
            } else {
                print("[URL] default profile '\(chosen.name)' → new browser")
                openNewBrowser(with: chosen, initialURL: url)
            }
            return
        }

        // The profile chooser is up with no window open (launch, Dock
        // click): it decides where the link opens — front it, and the
        // session it starts loads the link.
        if launchPickerWindow != nil, !sessions.contains(where: { !$0.closing }) {
            print("[URL] profile chooser is up — link waits for its choice")
            pendingURL = url
            launchPickerWindow?.makeKeyAndOrderFront(nil)
            return
        }

        // Show the picker when there's more than one destination to choose
        // from (multiple profiles, or a single profile + at least one
        // external browser installed on the host).
        let externals = Self.externalBrowsers()
        if state.phase == .ready, profiles.count + externals.count > 1 {
            guard let choice = promptTargetForURL(url, profiles: profiles, externals: externals) else {
                print("[URL] user cancelled picker")
                return
            }
            switch choice {
            case .profile(let chosen):
                let existingSession = openSession(for: chosen)
                if let session = existingSession {
                    print("[URL] sending to existing session for profile '\(chosen.name)'")
                    session.navigateTo(url: url)
                } else {
                    print("[URL] opening new browser for profile '\(chosen.name)' with URL")
                    openNewBrowser(with: chosen, initialURL: url)
                }
            case .externalApp(let appURL, let name):
                print("[URL] opening in external app '\(name)'")
                openInExternalApp(url: url, appURL: appURL)
            }
            return
        }

        // Single profile or no profiles
        let singleProfile = profiles.count == 1 ? profiles.first : nil
        let activeSession = sessions.first(where: { !$0.closing && $0.window.isKeyWindow })
            ?? sessions.last(where: { !$0.closing })
        if let session = activeSession {
            print("[URL] sending to existing session")
            session.navigateTo(url: url)
        } else if state.phase == .ready, let profile = singleProfile {
            print("[URL] opening new browser for single profile '\(profile.name)' with URL")
            openNewBrowser(with: profile, initialURL: url)
        } else if state.phase == .ready {
            print("[URL] opening new browser with URL (no profiles)")
            openNewBrowser(initialURL: url)
        } else {
            print("[URL] storing as pending URL")
            pendingURL = url
            // The launch picker is up: the link opens in the profile chosen
            // there once the VM is ready (onPoolReady), so keep it in front.
            if let launchPickerWindow {
                launchPickerWindow.makeKeyAndOrderFront(nil)
            } else if state.phase != .ready {
                showSetupWindow()
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        if (notification.object as? NSWindow) === setupWindow {
            setupWindow = nil
        }
        if (notification.object as? NSWindow) === launchPickerWindow {
            finishLaunchPicker(nil)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// Dock click with no window: open one, like Safari. With windows
    /// (visible or minimised) AppKit's default reopen brings them back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // The launch picker is up (before the pool's first boot): front it.
        if let launchPickerWindow {
            launchPickerWindow.makeKeyAndOrderFront(nil)
            return false
        }
        if state.phase != .ready {
            showSetupWindow()
            return false
        }
        if sessions.isEmpty {
            chooseProfileAndOpen()
            return false
        }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if isTerminating { return .terminateNow }

        // Skip confirmation when quit is triggered by AppleScript or automation.
        // NSAppleEventManager indicates a scripting-initiated quit.
        let isScriptedQuit = NSAppleEventManager.shared().currentAppleEvent?.eventClass == UInt32(kCoreEventClass)
            && NSAppleEventManager.shared().currentAppleEvent?.eventID == UInt32(kAEQuitApplication)

        // If there are active sessions, confirm before quitting (unless scripted)
        if !sessions.isEmpty && !isScriptedQuit {
            let alert = NSAlert()
            alert.messageText = NSLocalizedString("Quit Bromure?", comment: "")
            let count = sessions.count
            alert.informativeText = count == 1
                ? NSLocalizedString("There is 1 open browser session. All session data will be lost.", comment: "")
                : String(format: NSLocalizedString("There are %lld open browser sessions. All session data will be lost.", comment: ""), count)
            alert.alertStyle = .warning
            alert.addButton(withTitle: NSLocalizedString("Quit", comment: ""))
            alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
            let response = alert.runModal()
            if response == .alertSecondButtonReturn {
                return .terminateCancel
            }
        }

        isTerminating = true

        // Detach VZ views synchronously while we're on the real main thread.
        // VZVirtualMachineView.setVirtualMachine requires the main dispatch queue,
        // which @MainActor Tasks don't guarantee.
        for session in sessions {
            session.detachView()
        }

        Task { @MainActor in
            // First the pool, so a VM still booting is given back, not shown.
            await state.pool?.shutdown()
            await closeAllSessions()
            // Bounded: what a stuck boot leaves, the next launch sweeps.
            let deadline = ProcessInfo.processInfo.systemUptime + 15
            while claimsUnderWay > 0, ProcessInfo.processInfo.systemUptime < deadline {
                try? await Task.sleep(for: .milliseconds(50))
            }
            sender.reply(toApplicationShouldTerminate: true)
        }

        return .terminateLater
    }
}
