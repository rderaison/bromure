import ArgumentParser
import Cocoa
import Foundation
import PDFKit
import SandboxEngine
import BrowserBridges
import Sparkle
import SwiftUI
@preconcurrency import Virtualization

@main
struct Bromure: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "bromure",
        abstract: "Run a browser in an isolated, ephemeral VM.",
        subcommands: [Launch.self, Init.self, Run.self, Setup.self, Test.self, MCP.self, Enroll.self, Unenroll.self, ListEnrollments.self,
                      InitFossImage.self, BuildProvisioner.self, VerifyImage.self, VerifyBrowsers.self,
                      GPUDemo.self, GPUBrowser.self, MultiGPUBrowser.self],
        defaultSubcommand: Launch.self
    )

    /// Strip Apple-internal flags (e.g. -AppleLanguages, -AppleLocale) from
    /// CommandLine.arguments so ArgumentParser doesn't reject them.
    /// This lets `bromure -AppleLanguages "(fr)"` work for locale testing.
    static func main() {
        // Ignore SIGPIPE process-wide, mirroring BromureAC.main. The app
        // write()s to raw BSD sockets outside NIO (the package proxy, the
        // clipboard/file vsock bridges); a peer that closes mid-write delivers
        // SIGPIPE, whose default disposition kills the process with no crash
        // report (a plain signal termination, not a Mach exception).
        // AlpinePackageProxy.start() installs this too, but only when that
        // proxy starts — every socket write before then was unprotected.
        signal(SIGPIPE, SIG_IGN)

        // Strip Apple-internal flags (e.g. -AppleLanguages, -AppleLocale) so
        // ArgumentParser doesn't reject them. Lets `bromure -AppleLanguages "(fr)"` work.
        let args = Array(CommandLine.arguments.dropFirst()) // drop argv[0]
        var filtered: [String] = []
        var skipNext = false
        for arg in args {
            if skipNext { skipNext = false; continue }
            if arg.hasPrefix("-Apple") { skipNext = true; continue }
            filtered.append(arg)
        }
        // Offscreen window renders for the user manual (hidden verb).
        if filtered.first == "__shot-ui" {
            ManualShots.run(Array(filtered.dropFirst()))
        }
        Self.main(filtered)
    }
}

// MARK: - Launch: Open the GUI app (default)

struct Launch: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Open Bromure."
    )

    func run() throws {
        // Copy localization .lproj directories from the SPM module bundle into
        // the main app bundle's Resources so SwiftUI's Text() can find them.
        // In release builds, build.sh handles this; this covers debug builds.
        Self.installLocalizations()

        let osVersion = ProcessInfo.processInfo.operatingSystemVersion
        if osVersion.majorVersion < 14 {
            print("Error: Bromure requires macOS 14 (Sonoma) or later.")
            print("You are running macOS \(osVersion.majorVersion).\(osVersion.minorVersion).")
            throw ExitCode.failure
        }

        MainActor.assumeIsolated {
            VMPool.webcamResolutionProbe = WebcamBridge.queryCameraResolution(cameraID:quality:)

            let app = NSApplication.shared
            app.setActivationPolicy(.regular)

            let state = AppState()
            let delegate = GUIAppDelegate(state: state)

            app.delegate = delegate

            app.run()
            _ = delegate
        }
    }

    /// SPM resource bundle, checking Contents/Resources/ for app bundles.
    /// SPM's auto-generated accessor checks Bundle.main.bundleURL (the .app root),
    /// but codesign requires resources in Contents/Resources/.
    private static let resourceBundle: Bundle = {
        let bundleName = "bromure_bromure"
        if let resourceURL = Bundle.main.resourceURL,
           let bundle = Bundle(url: resourceURL.appendingPathComponent("\(bundleName).bundle")) {
            return bundle
        }
        return Bundle.module
    }()

    /// Copy .lproj directories from SPM's Bundle.module into Bundle.main's
    /// Resources directory so SwiftUI's Text() localization works.
    /// In release builds build.sh does this at build time; this handles debug.
    private static func installLocalizations() {
        let moduleBundle = Self.resourceBundle
        guard let mainResources = Bundle.main.resourceURL else { return }
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(
            at: moduleBundle.bundleURL,
            includingPropertiesForKeys: nil
        ) else { return }
        for url in contents where url.pathExtension == "lproj" {
            let dest = mainResources.appendingPathComponent(url.lastPathComponent)
            if !fm.fileExists(atPath: dest.path) {
                try? fm.copyItem(at: url, to: dest)
            }
        }
    }
}

// MARK: - GUI App Delegate

final class GUIAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate, NSMenuItemValidation {
    let state: AppState
    var sessions: [BrowserSession] = []
    /// Retired sessions kept alive permanently to prevent VZ dispatch source
    /// use-after-free crashes during dealloc. These are lightweight after cleanup.
    private var retiredSessions: [BrowserSession] = []
    /// First-run / rebuild progress window. Shown only while the engine
    /// isn't ready; browser windows open directly once it is.
    private var setupWindow: NSWindow?
    /// Create / edit / delete profile windows (chip menu, File menu,
    /// AppleScript).
    private(set) var profileEditor: ProfileEditorController!
    /// A window the user asked for before the pool was ready; opened by
    /// the pool-ready hook.
    private var pendingLaunch: PendingLaunch?
    private enum PendingLaunch {
        /// App launch: ask which profile and network to boot.
        case launchPicker
        /// Unattended runs (BROMURE_SKIP_LAUNCH_PICKER): open the startup
        /// profile directly.
        case startup
        case profile(UUID, URL?, network: String? = nil)
    }
    /// The launch picker, while it is up.
    private var launchPickerWindow: NSWindow?
    private var launchPickerCompletion: ((LaunchChoice?) -> Void)?
    /// File ▸ New Window With Profile — rebuilt on each open.
    private weak var profilesSubmenu: NSMenu?
    private var settingsWindow: NSWindow?
    private var diagnosticWindow: NSWindow?
    private var eulaWindow: NSWindow?
    /// The Bookmarks menu and the number of fixed items at its top; the
    /// mirrored bookmark tree is rebuilt below that mark on each open.
    private weak var bookmarksMenu: NSMenu?
    private var bookmarksStaticItemCount = 0
    /// The History menu, rebuilt from the key window's session on each open.
    private weak var historyMenu: NSMenu?
    private weak var graphicsMenu: NSMenu?
    private weak var graphicsMenuItem: NSMenuItem?
    private var graphicsMenuTimer: Timer?
    private var graphicsMenuOpen = false
    private var consentWindow: NSWindow?
    private var enrollmentWindow: NSWindow?
    /// Sparkle auto-updater. Retained strongly — if this deallocates, scheduled
    /// update checks stop firing. Initialised in applicationDidFinishLaunching.
    private var updaterController: SPUStandardUpdaterController?
    private var isTerminating = false
    private var launches = ProfileLaunches()
    /// Launches waiting for a VM; quitting waits for them to let go of it.
    private var claimsUnderWay = 0
    private var pendingURL: URL?
    private var automationServer: AutomationServer?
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
    @MainActor private func startupProfile() -> Profile? {
        if let id = state.launchProfileID,
           let p = state.profileManager.profile(withID: id) { return p }
        if let id = state.selectedProfileID,
           let p = state.profileManager.profile(withID: id) { return p }
        return state.profileManager.allProfiles.first
    }

    /// The ephemeral profile "New Private Window" opens: the first
    /// non-persistent one (the built-in Private Browsing profile unless
    /// the user deleted it).
    @MainActor private func privateProfile() -> Profile? {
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
    @MainActor private func finishLaunchPicker(_ choice: LaunchChoice?) {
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
    @MainActor private func closeLaunchPicker() { finishLaunchPicker(nil) }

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

    @MainActor private func refreshProfileMenus() {
        for session in sessions {
            session.refreshProfileChip()
        }
    }

    // MARK: - URL Handling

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

    // MARK: - Profile Picker for URL

    /// What the user chose in the picker: a Bromure profile or another
    /// browser on the host.
    enum LinkTarget {
        case profile(Profile)
        case externalApp(url: URL, name: String)
    }

    /// Other browsers installed on the host that can open http(s) URLs.
    /// Bromure itself is filtered out. Ordered as macOS returns them
    /// (typically default browser first).
    static func externalBrowsers() -> [(name: String, url: URL)] {
        guard let probe = URL(string: "https://example.com") else { return [] }
        let apps = NSWorkspace.shared.urlsForApplications(toOpen: probe)
        let ourBundleID = Bundle.main.bundleIdentifier ?? "io.bromure.app"
        var out: [(name: String, url: URL)] = []
        for appURL in apps {
            guard let bundle = Bundle(url: appURL) else { continue }
            if bundle.bundleIdentifier == ourBundleID { continue }
            let rawName = FileManager.default.displayName(atPath: appURL.path)
            let name = rawName.hasSuffix(".app") ? String(rawName.dropLast(4)) : rawName
            // Skip other Bromure copies on disk (dev builds, etc.)
            if name.lowercased().contains("bromure") { continue }
            out.append((name: name, url: appURL))
        }
        return out
    }

    /// Shows a modal dialog asking which profile (or external browser) to
    /// use when opening a URL. Returns the chosen target, or nil if the
    /// user cancels.
    private func promptTargetForURL(
        _ url: URL,
        profiles: [Profile],
        externals: [(name: String, url: URL)],
    ) -> LinkTarget? {
        let urlString = url.absoluteString
        let truncatedURL = urlString.count > 60
            ? String(urlString.prefix(57)) + "..."
            : urlString

        let alert = NSAlert()
        alert.messageText = NSLocalizedString("Choose where to open this link", comment: "")
        alert.informativeText = String(format: NSLocalizedString("Which application should open %@?", comment: ""), truncatedURL)
        alert.addButton(withTitle: NSLocalizedString("Open", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        alert.alertStyle = .informational

        let containerWidth: CGFloat = 400

        // Target picker — profiles first, then a separator, then other
        // installed browsers. Each menu item's representedObject is a
        // LinkTarget so we can map the selection back without relying
        // on indices across the separator.
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: containerWidth, height: 25), pullsDown: false)
        let menu = popup.menu ?? NSMenu()
        for profile in profiles {
            let colorDot = profile.color.map { Self.colorDot(for: $0) } ?? ""
            let item = NSMenuItem(title: "\(colorDot)\(profile.name)", action: nil, keyEquivalent: "")
            item.representedObject = LinkTarget.profile(profile)
            menu.addItem(item)
        }
        if !externals.isEmpty {
            if !profiles.isEmpty {
                menu.addItem(NSMenuItem.separator())
                let header = NSMenuItem(title: NSLocalizedString("Other browsers", comment: ""), action: nil, keyEquivalent: "")
                header.isEnabled = false
                menu.addItem(header)
            }
            for app in externals {
                let item = NSMenuItem(title: app.name, action: nil, keyEquivalent: "")
                item.image = {
                    let icon = NSWorkspace.shared.icon(forFile: app.url.path)
                    icon.size = NSSize(width: 16, height: 16)
                    return icon
                }()
                item.representedObject = LinkTarget.externalApp(url: app.url, name: app.name)
                menu.addItem(item)
            }
        }
        popup.menu = menu
        // Default-select the first real (profile or external) item, skipping any
        // disabled header row we inserted.
        if let first = menu.items.firstIndex(where: { $0.representedObject != nil }) {
            popup.selectItem(at: first)
        }

        // Full URL label (small, grey, multiline).
        // URLs have no natural word-break points, so insert zero-width spaces
        // after slashes, dots, hyphens, and query/fragment delimiters to let
        // NSTextField wrap at those positions.
        let breakableURL = urlString.flatMap { c -> [Character] in
            if "/.-?&=#".contains(c) { return [c, "\u{200B}"] }
            return [c]
        }
        // Measure how tall the URL text will be
        let urlFont = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        let urlAttr = NSAttributedString(string: String(breakableURL), attributes: [.font: urlFont])
        let measuredHeight = urlAttr.boundingRect(
            with: NSSize(width: containerWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        ).height

        let lineHeight = urlFont.boundingRectForFont.height
        let maxURLHeight = ceil(lineHeight * 10)
        let urlHeight = min(ceil(measuredHeight) + 4, maxURLHeight)

        // Use a scrollable text view for the URL so NSAlert respects the height
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: containerWidth, height: urlHeight))
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: containerWidth, height: urlHeight))
        textView.string = String(breakableURL)
        textView.font = urlFont
        textView.textColor = .secondaryLabelColor
        textView.isEditable = false
        textView.isSelectable = true
        textView.backgroundColor = .clear
        textView.drawsBackground = false
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.textContainer?.widthTracksTextView = true
        scrollView.documentView = textView
        scrollView.hasVerticalScroller = measuredHeight > maxURLHeight
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false

        // Container with explicit frame-based layout
        let totalHeight = popup.frame.height + 8 + urlHeight
        let container = NSView(frame: NSRect(x: 0, y: 0, width: containerWidth, height: totalHeight))

        scrollView.frame.origin = .zero
        popup.frame.origin = NSPoint(x: 0, y: urlHeight + 8)

        container.addSubview(popup)
        container.addSubview(scrollView)

        alert.accessoryView = container
        // Force the alert to lay out with the accessory view's size
        alert.layout()

        let response = alert.runModal()
        guard response == .alertFirstButtonReturn else { return nil }
        return popup.selectedItem?.representedObject as? LinkTarget
    }

    /// Opens a URL in a non-Bromure browser installed on the host.
    private func openInExternalApp(url: URL, appURL: URL) {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: config) { _, err in
            if let err { print("[URL] external app open failed: \(err)") }
        }
    }

    /// Returns a colored circle character for a profile color.
    private static func colorDot(for color: ProfileColor) -> String {
        switch color {
        case .blue:   return "🔵 "
        case .red:    return "🔴 "
        case .green:  return "🟢 "
        case .orange: return "🟠 "
        case .purple: return "🟣 "
        case .pink:   return "🩷 "
        case .teal:   return "🩵 "
        case .gray:   return "⚪ "
        }
    }

    // MARK: - Cross-Profile URL Opening

    /// Handles a request from a guest VM to open a URL in a different
    /// profile (or another browser on the host).
    @MainActor private func handleOpenInProfile(url: URL) {
        let profiles = state.profileManager.allProfiles
        guard state.phase == .ready else { return }
        let externals = Self.externalBrowsers()

        // With exactly one destination available, skip the picker.
        if profiles.count + externals.count <= 1 {
            if let profile = profiles.first {
                let existingSession = openSession(for: profile)
                if let session = existingSession {
                    session.navigateTo(url: url)
                } else {
                    openNewBrowser(with: profile, initialURL: url)
                }
            } else if let app = externals.first {
                openInExternalApp(url: url, appURL: app.url)
            }
            return
        }

        guard let choice = promptTargetForURL(url, profiles: profiles, externals: externals) else { return }
        switch choice {
        case .profile(let chosen):
            let existingSession = openSession(for: chosen)
            if let session = existingSession {
                session.navigateTo(url: url)
            } else {
                openNewBrowser(with: chosen, initialURL: url)
            }
        case .externalApp(let appURL, _):
            openInExternalApp(url: url, appURL: appURL)
        }
    }

    /// Called by ManagedProfileSync after a fresh leaf cert has landed
    /// on disk + keychain for the given managed profile. Purges the
    /// host-side SecIdentity cache so the next CloudTraceUploader
    /// handshake uses the new leaf, then pushes the new material over
    /// vsock to every live session for this profile.
    @MainActor private func handleMTLSRenewed(profileId: UUID) {
        AnalyticsMTLSIdentity.purge(profileId: profileId)
        guard let material = ManagedProfileStore.shared.mtlsMaterial(profileId: profileId) else {
            return
        }
        for session in sessions where !session.closing && session.profile?.id == profileId {
            session.pushMTLSUpdate(
                certPem: material.certPem,
                keyPem: material.keyPem,
                caPem: material.caPem,
            )
        }
    }

    // MARK: - Phishing Consent

    func showPhishingConsent(onAccepted: @escaping () -> Void) {
        let serverURLString = UserDefaults.standard.string(forKey: PhishingAnalysisBridge.serverURLKey)
            ?? PhishingAnalysisBridge.defaultServerBaseURL.absoluteString
        let serverHost = URL(string: serverURLString)?.host ?? serverURLString

        let consentView = PhishingConsentView(
            serverHost: serverHost,
            onAccept: { [weak self] in
                UserDefaults.standard.set(true, forKey: "phishingConsentAccepted")
                DispatchQueue.main.async {
                    self?.consentWindow?.orderOut(nil)
                    self?.consentWindow = nil
                    onAccepted()
                }
            },
            onDecline: { [weak self] in
                DispatchQueue.main.async {
                    self?.consentWindow?.orderOut(nil)
                    self?.consentWindow = nil
                }
            }
        )

        let hostingView = NSHostingView(rootView: consentView)
        let window = NSWindow(
            contentRect: .zero,
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = hostingView
        window.title = NSLocalizedString("AI Phishing Detection", comment: "")
        window.animationBehavior = .none
        window.center()
        window.makeKeyAndOrderFront(nil)
        self.consentWindow = window
    }

    // MARK: - WARP EULA

    func showWarpEULA(onAccepted: @escaping () -> Void) {
        let eulaView = WarpEULAView(
            onAccept: { [weak self] in
                UserDefaults.standard.set(true, forKey: "warpEULAAccepted")
                UserDefaults.standard.set(true, forKey: "vm.enableWarp")
                DispatchQueue.main.async {
                    self?.eulaWindow?.orderOut(nil)
                    onAccepted()
                }
            },
            onDecline: { [weak self] in
                UserDefaults.standard.set(false, forKey: "vm.enableWarp")
                DispatchQueue.main.async {
                    self?.eulaWindow?.orderOut(nil)
                }
            }
        )

        let hostingView = NSHostingView(rootView: eulaView)
        let window = NSWindow(
            contentRect: .zero,
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = hostingView
        window.title = NSLocalizedString("Cloudflare WARP Terms of Service", comment: "")
        window.animationBehavior = .none
        window.center()
        window.makeKeyAndOrderFront(nil)
        self.eulaWindow = window
    }

    // MARK: - Windows

    /// Progress window for first-run setup, image rebuilds and warm-up.
    /// Never shown once the pool is ready — browser windows open directly.
    private func showSetupWindow() {
        if let setupWindow, setupWindow.isVisible {
            setupWindow.makeKeyAndOrderFront(nil)
            return
        }

        let hostingView = NSHostingView(rootView: MainView(state: state))
        // Full-size content: MainView lays itself out under the titlebar,
        // so don't let the hosting view inset it (or size the window for)
        // the titlebar's safe area.
        hostingView.safeAreaRegions = []
        let window = NSWindow(
            contentRect: .zero,
            styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.contentView = hostingView
        window.title = "Bromure"
        // The brand rail runs up under the traffic lights; MainView pads
        // its content clear of them.
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.center()
        window.makeKeyAndOrderFront(nil)

        window.isReleasedWhenClosed = false
        window.delegate = self
        self.setupWindow = window
    }

    /// Reuse the initial boot animation without changing global setup state.
    private func showBrowserStartingWindow() -> NSWindow {
        let view = NSHostingView(rootView: StartingPanel())
        view.safeAreaRegions = []
        let window = NSWindow(contentRect: .zero,
            styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        window.contentView = view
        window.title = "Bromure"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.center()
        window.makeKeyAndOrderFront(nil)
        return window
    }

    /// `BROMURE_DEBUG_SETUP_SHOT=<path.png>` (with BROMURE_DEBUG_SETUP_UI)
    /// writes the setup window's content to a PNG once it has settled.
    private func snapshotSetupWindowIfRequested() {
        guard let path = ProcessInfo.processInfo.environment["BROMURE_DEBUG_SETUP_SHOT"] else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let view = self?.setupWindow?.contentView,
                  let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
            view.cacheDisplay(in: view.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: path))
        }
    }

    private func hideSetupWindow() {
        setupWindow?.orderOut(nil)
        setupWindow = nil
    }

    func windowWillClose(_ notification: Notification) {
        if (notification.object as? NSWindow) === setupWindow {
            setupWindow = nil
        }
        if (notification.object as? NSWindow) === launchPickerWindow {
            finishLaunchPicker(nil)
        }
    }

    @MainActor @objc func showSettings(_ sender: Any?) {
        if let settingsWindow, settingsWindow.isVisible {
            settingsWindow.makeKeyAndOrderFront(nil)
            return
        }

        let settingsView = SettingsView(state: state)
        let hostingView = NSHostingView(rootView: settingsView)

        let window = NSWindow(
            contentRect: .zero,
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = hostingView
        window.title = NSLocalizedString("Settings", comment: "")
        window.center()
        window.makeKeyAndOrderFront(nil)

        self.settingsWindow = window
    }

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

    /// A session's VM failed to boot: say why. A network failure (no host
    /// network, bridged interface gone) offers Try Again and is retried by
    /// itself when the host network changes.
    /// `launch` identifies the window launch across its retries, so its
    /// automatic retry neither replaces nor is cleared by another launch's.
    @MainActor private func showSessionError(_ error: Error?, launch: UUID, retry: @escaping () -> Void) {
        let networkFailure = SandboxError.isNetworkFailure(error)
        if networkFailure { state.networkRetries.register(launch, retry) }
        let alert = NSAlert()
        alert.messageText = NSLocalizedString("Cannot open browser", comment: "")
        if let error, !Self.isSessionLimit(error) {
            alert.informativeText = AppState.localizedMessage(for: error)
        } else {
            alert.informativeText = NSLocalizedString("Too many browser sessions are open. Close some windows and try again.", comment: "")
        }
        alert.alertStyle = .warning
        if networkFailure {
            alert.addButton(withTitle: NSLocalizedString("Try Again", comment: ""))
        }
        alert.addButton(withTitle: NSLocalizedString("OK", comment: ""))
        // A network change while the alert was up may already have retried
        // this launch (taking its entry); Try Again then mustn't open a
        // second window for it.
        if alert.runModal() == .alertFirstButtonReturn, networkFailure,
           state.networkRetries.contains(launch) {
            state.networkRetries.cancel(launch)
            retry()
        }
    }

    private static func isSessionLimit(_ error: Error) -> Bool {
        if case .macPoolExhausted? = error as? SandboxError { return true }
        return false
    }

    @MainActor func openNewBrowser(initialURL: URL? = nil, launch: UUID = UUID()) {
        closeLaunchPicker()
        guard state.pool != nil, state.poolReady else {
            if let url = initialURL { pendingURL = url }
            if state.phase != .ready { showSetupWindow() }
            return
        }
        var config = state.buildDefaultConfig()
        if let initialURL {
            config.homePage = initialURL.absoluteString
        }
        Task { @MainActor [self] in
            var error: Error?
            guard let warm = await claimVM(config: config, error: &error) else {
                guard !isTerminating else { return }
                // A network failure retries with the link; otherwise the
                // link waits for the next window.
                if let url = initialURL, !SandboxError.isNetworkFailure(error) { self.pendingURL = url }
                self.showSessionError(error, launch: launch) { [weak self] in
                    self?.openNewBrowser(initialURL: initialURL, launch: launch)
                }
                return
            }
            // This launch's window opened: its own pending retry is moot
            // (other launches' retries stay queued).
            self.state.networkRetries.cancel(launch)
            let proceed = await self.presentNetworkRepairIfNeeded(warm: warm) { [weak self] in
                self?.openNewBrowser(initialURL: initialURL, launch: launch)
            }
            guard proceed else { return }
            let session = BrowserSession(warmVM: warm, config: config)
            self.present(session, warm: warm)
        }
    }

    /// Boot (or take the parked) VM for a launch, behind the "starting" window.
    /// A window of the same profile that is still closing first lets go of its VM.
    @MainActor private func claimVM(
        config: VMConfig, profile: Profile? = nil, disk: ProfileDiskAccess = ProfileDiskAccess(),
        restoreSession: Bool = false, error: inout Error?
    ) async -> VMPool.WarmVM? {
        claimsUnderWay += 1
        defer { claimsUnderWay -= 1 }
        if let profile, profile.isPersistent {
            do {
                for session in sessions + retiredSessions where session.profile?.id == profile.id {
                    try await session.waitForClosingVMResources()
                }
            } catch let waitError {
                error = waitError
                return nil
            }
        }
        var startingWindow: NSWindow?
        defer { startingWindow?.orderOut(nil) }
        let claim = await state.pool?.claimResult(
            config: config,
            profileID: profile?.id,
            profileImageDir: disk.imageDir,
            profileDiskKey: disk.key,
            restoreSession: restoreSession,
            onColdBoot: { startingWindow = self.showBrowserStartingWindow() }
        )
        error = claim?.error
        if isTerminating, let warm = claim?.vm {
            _ = await VMPool.releaseResources(warm)
            return nil
        }
        return claim?.vm
    }

    /// Show a new session's window and keep track of it until it ends.
    @MainActor private func present(_ session: BrowserSession, warm: VMPool.WarmVM, restoringSession: Bool = false) {
        session.onClosed = { [weak self] session in
            guard let self else { return }
            self.sessions.removeAll { $0 === session }
            self.state.sessionCount = self.sessions.count
            self.retiredSessions.append(session)
            self.refreshProfileMenus()
        }
        session.onOpenInProfile = { [weak self] url in
            self?.handleOpenInProfile(url: url)
        }
        session.enableWindowSizeMemory()
        sessions.append(session)
        state.sessionCount = sessions.count
        if (warm.graphicsSession?.outputCapacity ?? 1) > 1 {
            do {
                try session.startSharedWindows(restoringSession: restoringSession) { [weak self] child in
                    guard let self else { return }
                    child.enableWindowSizeMemory()
                    self.sessions.append(child)
                    self.state.sessionCount = self.sessions.count
                    self.refreshProfileMenus()
                }
            } catch { print("[shared-window] Failed to initialize owner: \(error)") }
        }
        session.show()
        refreshProfileMenus()
    }

    /// A persistent profile's disk, as the VM pool takes it.
    private struct ProfileDiskAccess {
        var imageDir: URL?
        var key: String?
        var isNew = false
    }

    /// Find or create the disk a persistent profile keeps its data on. Throws
    /// rather than open the profile without it: what the user does there would
    /// be gone at close.
    @MainActor private func diskAccess(for profile: Profile) throws -> ProfileDiskAccess {
        var access = ProfileDiskAccess()
        guard profile.isPersistent else { return access }
        let diskURL = state.profileManager.profileDiskURL(for: profile.id)
        if !ProfileDisk.diskExists(at: diskURL) {
            access.isNew = true
            try ProfileDisk.createDisk(profileID: profile.id, at: diskURL)
        }
        access.imageDir = state.profileManager.profileImageDir(for: profile.id)
        access.key = try ProfileDisk.unlockKey(profileID: profile.id, at: diskURL, encrypted: profile.isEncrypted)
        return access
    }

    @MainActor private func openSession(for profile: Profile) -> BrowserSession? {
        sessions.first { $0.profile?.id == profile.id && !$0.closing && !$0.isCleaningUpVMResources }
    }

    /// The profile's open window when it can have only one VM: persistent
    /// profiles (one owner for the disk) and shared-window ones.
    @MainActor private func soleSession(for profile: Profile) -> BrowserSession? {
        openSession(for: profile).flatMap { profile.isPersistent || $0.hasSharedWindowOwner ? $0 : nil }
    }

    /// Whether all of the profile's windows run in one VM.
    private func takesOneVM(_ profile: Profile, _ config: VMConfig) -> Bool {
        profile.isPersistent || config.sharedWindowScanoutCount > 1
    }

    /// - Parameter networkOverride: "nat" or a bridged interface id for
    ///   this session only (the launch picker); nil keeps the profile's.
    @MainActor func openNewBrowser(with profile: Profile, initialURL: URL? = nil,
                                   networkOverride: String? = nil, launch: UUID = UUID()) {
        closeLaunchPicker()
        // Re-fetch the profile from the manager to pick up any settings changes
        // that occurred between the UI capture and now (e.g. settings panel save).
        let profile = state.profileManager.profile(withID: profile.id) ?? profile

        guard state.pool != nil, state.poolReady else {
            if let url = initialURL {
                pendingURL = url
            } else {
                pendingLaunch = .profile(profile.id, nil, network: networkOverride)
            }
            if state.phase != .ready { showSetupWindow() }
            return
        }

        // A shared-window profile owns one VM, including private profiles.
        // Persistent legacy profiles also retain their exclusive disk owner.
        if let existing = soleSession(for: profile) {
            existing.window.makeKeyAndOrderFront(nil)
            if existing.window.isMiniaturized { existing.window.deminiaturize(nil) }
            if let url = initialURL {
                existing.navigateTo(url: url)
            }
            return
        }

        state.profileManager.markUsed(id: profile.id)
        var config = state.buildConfig(for: profile)
        if let networkOverride { config.networkInterface = networkOverride }
        // Override homepage so xinitrc launches Chromium with the URL using
        // all proper flags, instead of a bare navigateTo after the fact.
        if let initialURL { config.homePage = initialURL.absoluteString }
        // Its window is already on its way: the link, if any, goes there.
        guard launches.begin(profile.id, exclusive: takesOneVM(profile, config), link: initialURL) else { return }
        let vtKey = profile.settings.virusTotalEnabled ? profile.settings.virusTotalAPIKey : nil

        let disk: ProfileDiskAccess
        do { disk = try diskAccess(for: profile) } catch {
            _ = launches.end(profile.id)
            showSessionError(error, launch: launch) {}
            return
        }

        // Ask whether to restore previous tabs for persistent profiles with existing data.
        // Prior remembered decision (via "Remember my decision" checkbox) skips the prompt.
        var restoreSession = false
        if profile.isPersistent, !disk.isNew, disk.imageDir != nil {
            if let remembered = ProfilePrefs.restoreTabsDecision(for: profile.id) {
                restoreSession = (remembered == .restore)
            } else {
                let alert = NSAlert()
                alert.messageText = NSLocalizedString("Restore previous tabs?", comment: "")
                alert.informativeText = NSLocalizedString("This profile has data from a previous session. Would you like to restore your open tabs?", comment: "")
                alert.addButton(withTitle: NSLocalizedString("Restore", comment: ""))
                alert.addButton(withTitle: NSLocalizedString("Start Fresh", comment: ""))
                alert.alertStyle = .informational
                alert.showsSuppressionButton = true
                alert.suppressionButton?.title = NSLocalizedString("Remember my decision", comment: "")
                let response = alert.runModal()
                restoreSession = (response == .alertFirstButtonReturn)
                if alert.suppressionButton?.state == .on {
                    ProfilePrefs.setRestoreTabsDecision(restoreSession ? .restore : .fresh, for: profile.id)
                }
            }
        }

        // Switch system default audio devices before claiming VM
        // (VZHostAudioInputStreamSource/Sink use system defaults)
        if config.enableMicrophone, let micID = config.microphoneDeviceID {
            MediaDevices.setDefaultAudioInput(deviceID: micID)
        }
        if let speakerID = config.speakerDeviceID {
            MediaDevices.setDefaultAudioOutput(deviceID: speakerID)
        }

        Task { @MainActor [self] in
            var error: Error?
            guard let warm = await claimVM(config: config, profile: profile, disk: disk,
                                           restoreSession: restoreSession, error: &error) else {
                _ = self.launches.end(profile.id)
                guard !isTerminating else { return }
                self.showSessionError(error, launch: launch) { [weak self] in
                    self?.openNewBrowser(with: profile, initialURL: initialURL,
                                         networkOverride: networkOverride, launch: launch)
                }
                return
            }
            self.state.networkRetries.cancel(launch)
            // The launch lasts until its window is up, or its VM is given back.
            var ended = false
            func endLaunch() -> [URL] {
                guard !ended else { return [] }
                ended = true
                return self.launches.end(profile.id)
            }
            defer { _ = endLaunch() }
            let proceed = await self.presentNetworkRepairIfNeeded(warm: warm) { [weak self] in
                _ = endLaunch()
                self?.openNewBrowser(with: profile, initialURL: initialURL,
                                     networkOverride: networkOverride, launch: launch)
            }
            guard proceed else { return }
            let session = BrowserSession(
                warmVM: warm, config: config,
                profile: profile,
                virusTotalAPIKey: vtKey,
                blockThreats: profile.settings.blockThreats,
                blockUnscannable: profile.settings.blockUnscannable
            )
            self.present(session, warm: warm, restoringSession: restoreSession)
            for url in endLaunch() { session.navigateTo(url: url) }
        }
    }

    // MARK: - Network Warning

    private static func showNetworkWarning() {
        let defaults = UserDefaults.standard
        let networkMode = defaults.string(forKey: "vm.networkMode") ?? "nat"
        if networkMode == "bridged" { return }

        let alert = NSAlert()
        alert.messageText = NSLocalizedString("Network Issue", comment: "")
        alert.informativeText = NSLocalizedString(
            "The VM could not obtain an IP address via DHCP. "
            + "Browsing will not work in this session.\n\n"
            + "Try switching to Bridge mode in Settings → Network for more reliable connectivity.",
            comment: ""
        )
        alert.alertStyle = .warning
        alert.addButton(withTitle: NSLocalizedString("OK", comment: ""))
        alert.runModal()
    }

    /// Returns true if the caller should proceed with `warm` (network is
    /// healthy, or user opted to continue anyway). Returns false if the
    /// warm VM was retired — either the user cancelled, or a repair was
    /// triggered and `relaunch` was invoked to start a fresh session.
    @MainActor
    private func presentNetworkRepairIfNeeded(
        warm: SandboxEngine.VMPool.WarmVM,
        relaunch: @escaping @MainActor () -> Void
    ) async -> Bool {
        // The in-guest probe runs in the background during warm-up — it usually
        // finishes long before the user claims a VM, but on a cold start the user
        // can race ahead. Give it a brief moment to land before we decide.
        if !warm.networkDiagnosisBox.resolved {
            for _ in 0..<10 {
                try? await Task.sleep(for: .milliseconds(100))
                if warm.networkDiagnosisBox.resolved { break }
            }
        }
        if warm.networkReady { return true }

        let networkMode = UserDefaults.standard.string(forKey: "vm.networkMode") ?? "nat"
        // In bridged mode the host's network is upstream — kickstarting vmnet
        // wouldn't help. Fall back to the existing passive warning.
        if networkMode != "nat" {
            Self.showNetworkWarning()
            return true
        }

        let action: NetworkHealer.Action
        let problem: String
        switch warm.networkDiagnosis {
        case .noIP, .unknown:
            action = .both
            problem = NSLocalizedString(
                "The VM didn't get a network address. macOS's shared networking stack (vmnet) may be wedged.",
                comment: ""
            )
        case .noTraffic:
            action = .nat
            problem = NSLocalizedString(
                "The VM has an address but can't reach the network. macOS's NAT/vmnet stack may be wedged.",
                comment: ""
            )
        case .ok:
            return true
        }

        let alert = NSAlert()
        alert.messageText = NSLocalizedString("Network Issue", comment: "")
        alert.informativeText = problem + "\n\n" + NSLocalizedString(
            "Bromure can restart the macOS networking daemons. You'll be asked for your password.",
            comment: ""
        )
        alert.alertStyle = .warning
        alert.addButton(withTitle: NSLocalizedString("Repair Network", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Continue Anyway", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))

        let response = alert.runModal()
        switch response {
        case .alertFirstButtonReturn:
            // Repair: retire the broken VM, kickstart, then relaunch.
            if let pool = state.pool { await pool.retire(warm) }
            let ok = await NetworkHealer.shared.repair(action)
            if !ok {
                let failed = NSAlert()
                failed.messageText = NSLocalizedString("Network Repair Cancelled", comment: "")
                failed.informativeText = NSLocalizedString(
                    "The repair was cancelled or failed. Try again from the menu.",
                    comment: ""
                )
                failed.alertStyle = .warning
                failed.addButton(withTitle: NSLocalizedString("OK", comment: ""))
                failed.runModal()
                return false
            }
            relaunch()
            return false
        case .alertSecondButtonReturn:
            // Continue Anyway with the broken VM.
            return true
        default:
            // Cancel.
            if let pool = state.pool { await pool.retire(warm) }
            return false
        }
    }

    // MARK: - Automation

    /// Where the settings put the automation server.
    private static var automationEndpoint: (address: String, port: UInt16) {
        let defaults = UserDefaults.standard
        return (defaults.string(forKey: "automation.bindAddress") ?? "127.0.0.1",
                AutomationHTTP.port(defaults.integer(forKey: "automation.port")) ?? 9222)
    }

    @MainActor func startAutomationServerIfNeeded() {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: "automation.enabled") else { return }

        // Stop existing server to avoid bind conflicts on restart
        if automationServer != nil {
            stopAutomationServer()
        }

        let endpoint = Self.automationEndpoint
        let server = AutomationServer(port: endpoint.port, bindAddress: endpoint.address)

        server.onListSessions = { [weak self] in
            guard let self else { return [] }
            return self.sessions.compactMap { session in
                guard !session.closing, session.cdpBridge != nil else { return nil }
                return AutomationSessionInfo(
                    id: session.id.uuidString,
                    profileName: session.profile?.name ?? "Anonymous",
                    profileID: session.profile?.id.uuidString,
                    cdpURL: "ws://\(server.bindAddress):\(server.port)/cdp/\(session.id.uuidString)"
                )
            }
        }

        server.onListProfiles = { [weak self] in
            guard let self else { return [] }
            return self.state.profileManager.allProfiles
                .filter { $0.settings.allowAutomation }
                .map { p in
                    AutomationProfileInfo(
                        id: p.id.uuidString,
                        name: p.name,
                        isPersistent: p.isPersistent,
                        color: p.color?.rawValue
                    )
                }
        }

        server.onCreateSession = { [weak self] profileName, profileID, url, restore in
            guard let self else { return nil }
            return await self.automationCreateSession(profileName: profileName, profileID: profileID, url: url, restore: restore)
        }

        server.onDestroySession = { [weak self] sessionID in
            guard let self else { return false }
            return await self.automationDestroySession(id: sessionID)
        }

        server.onGetCDPConnection = { [weak self] sessionID in
            guard let self else { return nil }
            guard let session = self.sessions.first(where: { $0.id.uuidString == sessionID }) else { return nil }
            // Resume BEFORE dequeue: if the VM is suspended the guest cdp-agent
            // can't refill the connection pool, so the dequeue would return nil
            // and we'd never wake anyone up. Always kick the VM awake when
            // the automation API asks for a connection.
            let autoSuspend = session.autoSuspend
            autoSuspend?.resumeForAPIRequest()
            guard let conn = session.cdpBridge?.dequeueConnection() else { return nil }
            return CDPProxyConnection(
                fd: conn.fileDescriptor,
                conn: conn,
                onClientActivity: { [weak autoSuspend] in
                    Task { @MainActor in autoSuspend?.resumeForAPIRequest() }
                }
            )
        }

        server.onGetShellConnection = { [weak self] sessionID in
            guard let self else { return nil }
            guard let session = self.sessions.first(where: { $0.id.uuidString == sessionID }) else { return nil }
            let autoSuspend = session.autoSuspend
            autoSuspend?.resumeForAPIRequest()
            guard let conn = session.shellBridge?.dequeueConnection() else { return nil }
            return ShellProxyConnection(
                fd: conn.fileDescriptor,
                conn: conn,
                onClientActivity: { [weak autoSuspend] in
                    Task { @MainActor in autoSuspend?.resumeForAPIRequest() }
                }
            )
        }

        server.onClearTrace = { [weak self] sessionID in
            guard let bridge = self?.sessions.first(where: { $0.id.uuidString == sessionID })?.traceBridge else { return false }
            bridge.clearTrace()
            return true
        }

        server.onGetTrace = { [weak self] sessionID, filters in
            guard let self else { return [] }
            guard let session = self.sessions.first(where: { $0.id.uuidString == sessionID }),
                  let bridge = session.traceBridge else { return [] }

            // Build a TraceFilter from query parameters
            var filter = TraceFilter.all
            if let h = filters["hostname"] { filter.hostnames = [h] }
            if let m = filters["method"] { filter.methods = [m.uppercased()] }
            if let u = filters["url"] { filter.searchText = u }
            if let b = filters["body"] { filter.bodyContent = b }
            if let tf = filters["timeFrom"], let v = Double(tf) {
                let base = bridge.store.queryEvents(filter: .all).first?.timestamp ?? 0
                filter.timeStart = base + v
            }
            if let tt = filters["timeTo"], let v = Double(tt) {
                let base = bridge.store.queryEvents(filter: .all).first?.timestamp ?? 0
                filter.timeEnd = base + v
            }
            if let tab = filters["tabId"], let v = Int(tab) { filter.tabId = v }
            if let s = filters["status"] {
                if s.hasSuffix("xx"), let digit = Int(String(s.first ?? "0")) {
                    filter.statusCategories = [digit]
                }
            }

            let events = bridge.store.queryEvents(filter: filter)
            return events.map { event -> [String: Any] in
                var d: [String: Any] = [
                    "id": event.id,
                    "timestamp": event.timestamp,
                    "method": event.method,
                    "url": event.url,
                ]
                if let h = event.hostname { d["hostname"] = h }
                if let sc = event.statusCode { d["statusCode"] = sc }
                if let dur = event.duration { d["duration"] = dur }
                if let mt = event.mimeType { d["mimeType"] = mt }
                if let rh = event.requestHeaders { d["requestHeaders"] = rh }
                if let rsp = event.responseHeaders { d["responseHeaders"] = rsp }
                if let pd = event.postData { d["postData"] = pd }
                if let rb = event.responseBody { d["responseBody"] = String(rb.prefix(10000)) }
                if let err = event.errorText { d["error"] = err }
                if let du = event.documentUrl { d["documentUrl"] = du }
                if let nt = event.navType { d["navType"] = nt }
                if let ff = event.formFields {
                    d["formFields"] = ff.map { ["name": $0.name, "type": $0.type, "value": $0.value] }
                }
                return d
            }
        }

        server.onWindowCommand = { [weak self] sessionID, action, width, height in
            guard let self,
                  let session = self.sessions.first(where: {
                      $0.id.uuidString.caseInsensitiveCompare(sessionID) == .orderedSame
                  })
            else { return false }
            let window = session.window
            switch action {
            case "fullscreen":
                // toggleFullScreen is silently ignored when the app is in
                // the background or the window isn't key — activate first
                // so the benchmark driver doesn't need Accessibility
                // permissions or AppleScript.
                NSApp.activate(ignoringOtherApps: true)
                window.makeKeyAndOrderFront(nil)
                // Defer the toggle a beat: activation hasn't finished
                // propagating on this very runloop turn, and AppKit
                // silently ignores toggleFullScreen until it has.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak window] in
                    guard let window,
                          !window.styleMask.contains(.fullScreen) else { return }
                    window.toggleFullScreen(nil)
                }
            case "exit-fullscreen":
                if window.styleMask.contains(.fullScreen) { window.toggleFullScreen(nil) }
            case "zoom":
                window.zoom(nil)
            case "resize" where width > 100 && height > 100:
                var frame = window.frame
                frame.size = NSSize(width: width, height: height)
                window.setFrame(frame, display: true)
            default:
                return false
            }
            return true
        }

        server.onScrollInject = { [weak self] sessionID, dx, dy in
            guard let self,
                  let session = self.sessions.first(where: {
                      $0.id.uuidString.caseInsensitiveCompare(sessionID) == .orderedSame
                  })
            else { return false }
            return MainActor.assumeIsolated {
                guard let bridge = session.scrollBridge, bridge.canSend else { return false }
                bridge.sendScroll(dx: dx, dy: dy)
                return true
            }
        }

        server.onSerialExec = { [weak self] sessionID, command in
            guard let self,
                  let session = self.sessions.first(where: {
                      $0.id.uuidString.caseInsensitiveCompare(sessionID) == .orderedSame
                  })
            else { return false }
            return MainActor.assumeIsolated { session.debugSerialExec(command) }
        }

        server.onGetAppState = { [weak self] in
            guard let self else { return [:] }
            let phase: String
            switch self.state.phase {
            case .checking: phase = "checking"
            case .needsSetup: phase = "needsSetup"
            case .initializing(let status, _): phase = "initializing: \(status)"
            case .warmingUp: phase = "warmingUp"
            case .ready: phase = "ready"
            case .error(let msg): phase = "error: \(msg)"
            }
            let sessions = self.sessions.compactMap { s -> [String: Any]? in
                guard !s.closing else { return nil }
                return [
                    "id": s.id.uuidString,
                    "profile": s.profile?.name ?? "Anonymous",
                    "hasCDP": s.cdpBridge != nil,
                    "hasShell": s.shellBridge != nil,
                ]
            }
            return [
                "phase": phase,
                "poolReady": self.state.poolReady,
                "sessionCount": self.state.sessionCount,
                "baseImageExists": self.state.pool?.baseImageExists ?? false,
                "sessions": sessions,
                "profiles": self.state.profileManager.allProfiles.map { ["id": $0.id.uuidString, "name": $0.name] },
                "debugEnabled": true,
            ]
        }

        server.start()
        self.automationServer = server
    }

    @MainActor func stopAutomationServer() {
        automationServer?.stop()
        automationServer = nil
    }

    @MainActor
    private func automationCreateSession(profileName: String?, profileID: String?, url: String?, restore: Bool = false) async -> AutomationSessionInfo? {
        // Find the profile
        let profile: Profile?
        if let profileID, let uuid = UUID(uuidString: profileID) {
            profile = state.profileManager.profile(withID: uuid)
        } else if let profileName {
            profile = state.profileManager.allProfiles.first { $0.name.lowercased() == profileName.lowercased() }
        } else {
            profile = nil
        }

        guard let profile else {
            print("[Automation] Profile not found: \(profileName ?? profileID ?? "nil")")
            return nil
        }

        guard profile.settings.allowAutomation else {
            print("[Automation] Profile '\(profile.name)' does not allow automation")
            return nil
        }

        guard state.pool != nil, state.poolReady else {
            print("[Automation] Pool not ready")
            return nil
        }

        // One VM per persistent (or shared-window) profile: wait for one that
        // is starting, and use it.
        state.profileManager.markUsed(id: profile.id)
        var config = state.buildConfig(for: profile)
        let oneVM = takesOneVM(profile, config)
        while oneVM, launches.contains(profile.id) {
            try? await Task.sleep(for: .milliseconds(100))
        }
        if let existing = soleSession(for: profile) {
            if let url, let parsed = URL(string: url) {
                existing.navigateTo(url: parsed)
            }
            if existing.cdpBridge != nil, let server = automationServer {
                return AutomationSessionInfo(
                    id: existing.id.uuidString,
                    profileName: profile.name,
                    profileID: profile.id.uuidString,
                    cdpURL: "ws://\(server.bindAddress):\(server.port)/cdp/\(existing.id.uuidString)"
                )
            }
            return nil
        }

        // Force automation on regardless of profile setting
        config.enableAutomation = true
        if let url { config.homePage = url }

        guard launches.begin(profile.id, exclusive: oneVM, link: nil) else { return nil }
        var error: Error?
        let disk: ProfileDiskAccess
        do { disk = try diskAccess(for: profile) } catch {
            _ = launches.end(profile.id)
            print("[Automation] No disk for '\(profile.name)': \(error)")
            return nil
        }
        guard let warm = await claimVM(config: config, profile: profile, disk: disk,
                                       restoreSession: restore, error: &error) else {
            _ = launches.end(profile.id)
            print("[Automation] Failed to claim VM: \(error.map { "\($0)" } ?? "no VM")")
            return nil
        }
        let session = BrowserSession(
            warmVM: warm, config: config, profile: profile,
            virusTotalAPIKey: profile.settings.virusTotalEnabled ? profile.settings.virusTotalAPIKey : nil,
            blockThreats: profile.settings.blockThreats,
            blockUnscannable: profile.settings.blockUnscannable
        )
        present(session, warm: warm, restoringSession: restore)
        for url in launches.end(profile.id) { session.navigateTo(url: url) }

        guard let server = automationServer else {
            print("[Automation] Session created but no automation server")
            return nil
        }

        // Return immediately — don't block on CDP readiness.
        // The client (Puppeteer, MCP server) retries the CDP connection on its own.
        // The vsock pool fills within a few seconds after Chrome starts.
        let baseURL = "ws://\(server.bindAddress):\(server.port)/cdp/\(session.id.uuidString)"

        // Try to resolve the full WS endpoint if CDP is already ready (instant for warm VMs)
        var fullWSURL = baseURL
        if let cdp = session.cdpBridge, cdp.isReady {
            fullWSURL = await withCheckedContinuation { cont in
                DispatchQueue.global(qos: .userInitiated).async {
                    let resolved = Self.resolveBrowserWSEndpoint(cdp: cdp, baseURL: baseURL)
                    cont.resume(returning: resolved)
                }
            }
        }

        return AutomationSessionInfo(
            id: session.id.uuidString,
            profileName: profile.name,
            profileID: profile.id.uuidString,
            cdpURL: fullWSURL
        )
    }

    /// Fetch /json/version from Chromium via a vsock connection and extract
    /// the webSocketDebuggerUrl, rewriting it to go through our proxy.
    /// Runs on a background queue (blocking I/O).
    private static func resolveBrowserWSEndpoint(cdp: CDPBridge, baseURL: String) -> String {
        // Dequeue a vsock connection and send an HTTP request
        guard let conn = DispatchQueue.main.sync(execute: { cdp.dequeueConnection() }) else {
            print("[Automation] No vsock connection for /json/version")
            return baseURL
        }
        let fd = conn.fileDescriptor
        let request = "GET /json/version HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n"
        guard let reqData = request.data(using: .utf8) else { return baseURL }
        let sendOK = reqData.withUnsafeBytes { buf -> Bool in
            var sent = 0
            while sent < buf.count {
                let w = Darwin.write(fd, buf.baseAddress! + sent, buf.count - sent)
                if w <= 0 { return false }
                sent += w
            }
            return true
        }
        guard sendOK else { return baseURL }

        // Read response (small JSON, well under 4KB)
        var response = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        for _ in 0..<20 { // up to 20 reads, ~80KB max
            let n = Darwin.read(fd, &buf, buf.count)
            if n <= 0 { break }
            response.append(contentsOf: buf[0..<n])
            // Check if we got the full response (Connection: close means EOF)
            if n < buf.count { break }
        }
        _ = conn // keep alive until done

        // Parse: skip HTTP headers, find JSON body
        guard let str = String(data: response, encoding: .utf8),
              let bodyStart = str.range(of: "\r\n\r\n") else { return baseURL }
        let jsonStr = String(str[bodyStart.upperBound...])
        guard let jsonData = jsonStr.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let wsURL = json["webSocketDebuggerUrl"] as? String,
              let wsPath = URL(string: wsURL)?.path else { return baseURL }

        // Rewrite: ws://127.0.0.1:9222/devtools/browser/GUID → baseURL/devtools/browser/GUID
        return baseURL + wsPath
    }

    @MainActor
    private func automationDestroySession(id: String) async -> Bool {
        guard let session = sessions.first(where: { $0.id.uuidString == id }) else {
            return false
        }
        await session.teardown()
        return true
    }

    /// End every session, including those already on their way out, and return
    /// once their VMs and files are gone.
    @MainActor private func closeAllSessions() async {
        let ending = (sessions + retiredSessions).filter { !$0.hasReleasedVMResources }
            .map { session in Task { @MainActor in await session.teardown() } }
        for task in ending { await task.value }
    }

    /// Restart a session with updated profile settings.
    @MainActor func restartSession(_ session: BrowserSession, profile: Profile) async {
        // Close the old session
        await session.teardown()

        // Open a new one via the normal user path. NOT automationCreateSession:
        // that returns early unless the profile opts into automation
        // (`allowAutomation`), which would silently leave the user with no
        // window after the teardown above.
        openNewBrowser(with: profile)
    }

    // MARK: - App Lifecycle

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

// MARK: - Browser Session

/// A single browser window backed by a VM.
/// This is a plain Swift class (not NSObject) to avoid VZ dispatch source
/// lifetime issues with ObjC ivar destruction.
/// Owns the browser and VM independently of any one visible window.
@MainActor
final class SharedBrowserVMOwner {
    private let root: BrowserSession
    private let warm: VMPool.WarmVM
    private let controller: SharedWindowControllerBridge
    private var outputs: [Int: String] = [:]
    private var windows: [Int: BrowserSession] = [:]
    private var closingWindows: Set<Int> = []
    private var sizes: [Int: (width: Int, height: Int)] = [:]
    private var rectangles: [Int: CGRect] = [:]
    private let operationQueue = SharedWindowOperationQueue()
    private var prepared = false
    private var supportsTerminalShutdown = false
    private var supportsTabDetach = false
    var restoringSession = false
    private var focusedID: Int?
    private var resizeTask: Task<Void, Never>?
    private var reconciliationTask: Task<Void, Never>?
    private var reportedUnboundWindows: Set<Int> = []
    private var terminated = false
    var onWindowCreated: ((BrowserSession) -> Void)?
    var presentationSession: BrowserSession? {
        let visible = windows.filter { !closingWindows.contains($0.key) && !$0.value.closing }.map(\.value)
        return visible.first(where: { $0.window.isKeyWindow }) ?? visible.first
    }
    var presentationWindow: NSWindow? { presentationSession?.window }

    func hasOtherOpenWindow(than session: BrowserSession) -> Bool {
        windows.contains { index, other in
            other !== session && !closingWindows.contains(index) && !other.closing
        }
    }

    init(root: BrowserSession, warm: VMPool.WarmVM, socket: VZVirtioSocketDevice) {
        self.root = root; self.warm = warm
        controller = SharedWindowControllerBridge(socketDevice: socket, virtualMachine: warm.vm)
        windows[0] = root
        sizes[0] = (root.sessionConfig.displayWidth, root.sessionConfig.displayHeight + root.sessionConfig.nativeChromeInset)
        root.sharedOwner = self
        operationQueue.resumeVM = { [weak root] in root?.autoSuspend?.resumeForAPIRequest() }
        operationQueue.isVMSuspended = { [weak root] in root?.autoSuspend?.isVMSuspended ?? false }
        root.autoSuspend?.windowsProvider = { [weak self] in
            guard let self else { return [] }
            return self.windows.filter { !self.closingWindows.contains($0.key) && !$0.value.closing }.map { $0.value.window }
        }
    }

    func begin() {
        enqueue { [self] in
            do { try await prepare() } catch { report(error) }
        }
    }

    private func enqueue(coalescingMotion id: Int? = nil, _ operation: @escaping () async -> Void) {
        operationQueue.enqueue(coalescingMotion: id, operation)
    }

    private func requireOK(_ reply: [String: Any]) throws {
        guard reply["ok"] as? Bool == true else {
            print("[Shared windows] guest refused: \(reply)")
            throw NSError(domain: "BromureSharedWindows", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: String(describing: reply["error"] ?? "Guest rejected shared-window operation")])
        }
    }

    func prepare() async throws {
        guard !prepared else { return }
        let capacity = warm.graphicsSession?.outputCapacity ?? 1
        guard capacity > 1 else { throw NSError(domain: "BromureSharedWindows", code: 3) }
        var listing: [String: Any] = [:]
        let deadline = ProcessInfo.processInfo.systemUptime + 45
        repeat {
            do { listing = try await controller.request("list", fields: ["expectedScanouts": capacity, "rootPixelLimit": 67108864]) }
            catch {
                guard ProcessInfo.processInfo.systemUptime < deadline else { throw error }
                try await Task.sleep(for: .milliseconds(250))
                continue
            }
            if listing["ok"] as? Bool == true, let rows = listing["windows"] as? [[String: Any]], !rows.isEmpty { break }
            try await Task.sleep(for: .milliseconds(250))
        } while ProcessInfo.processInfo.systemUptime < deadline
        // A restored session (--restore-last-session) can reopen several
        // windows, one after another. Wait until the count holds for a
        // second (at most five) so every one of them gets a Mac window.
        if restoringSession, listing["ok"] as? Bool == true {
            let settle = ProcessInfo.processInfo.systemUptime + 5
            var count = (listing["windows"] as? [[String: Any]])?.count ?? 0
            var stableSince = ProcessInfo.processInfo.systemUptime
            while ProcessInfo.processInfo.systemUptime < settle,
                  ProcessInfo.processInfo.systemUptime - stableSince < 1 {
                try await Task.sleep(for: .milliseconds(250))
                guard let next = try? await controller.request("list", fields: ["expectedScanouts": capacity, "rootPixelLimit": 67108864]),
                      next["ok"] as? Bool == true, let rows = next["windows"] as? [[String: Any]], !rows.isEmpty else { continue }
                listing = next
                if rows.count != count { count = rows.count; stableSince = ProcessInfo.processInfo.systemUptime }
            }
        }
        try requireOK(listing)
        supportsTerminalShutdown = listing["shutdownProtocolVersion"] as? Int == 1
        supportsTabDetach = listing["tabDetachProtocolVersion"] as? Int == 1
        guard listing["rootPixelLimit"] as? Int == 67108864 else { throw NSError(domain: "BromureSharedWindows", code: 10) }
        guard let connectors = listing["outputs"] as? [[String: Any]], connectors.count == capacity,
              let rows = listing["windows"] as? [[String: Any]], !rows.isEmpty,
              let primary = rows[0]["windowId"] as? Int else { throw NSError(domain: "BromureSharedWindows", code: 4) }
        for row in connectors {
            guard let index = row["scanout"] as? Int, let name = row["output"] as? String,
                  (0..<capacity).contains(index), outputs[index] == nil else { throw NSError(domain: "BromureSharedWindows", code: 5) }
            outputs[index] = name
        }
        root.sharedWindowID = primary
        try await whileSharedDesktopResizes {
            let topology = try await publishTopology()
            try requireOK(try await controller.request("attachPrimary", fields: ["windowId": primary, "scanout": 0, "topology": topology]))
        }
        root.tabBridge?.scope(to: primary)
        root.tabBridge?.commandGate = { [weak self] id, action in self?.forward(id: id, needsFocus: true, action: action) }
        installInput(root, index: 0)
        prepared = true
        startWindowReconciliation()
    }

    private func startWindowReconciliation() {
        guard reconciliationTask == nil else { return }
        reconciliationTask = Task { @MainActor [weak self] in
            var checks = 0
            while let self, !Task.isCancelled, !self.terminated {
                // Background: skipped while the VM is idle-suspended, so the
                // poll never wakes it (the next tick after a resume catches up).
                self.operationQueue.enqueue(background: true) { [self] in
                    guard !self.terminated else { return }
                    do { try await self.reconcileGuestWindows() } catch { self.report(error, presentAlert: false) }
                }
                checks += 1
                try? await Task.sleep(for: checks < 30 ? .seconds(1) : .seconds(10))
            }
        }
    }

    private func reconcileGuestWindows() async throws {
        let listing = try await controller.request("list")
        try requireOK(listing)
        guard let rows = listing["windows"] as? [[String: Any]] else {
            throw NSError(domain: "BromureSharedWindows", code: 4)
        }
        let attached = Set(windows.values.compactMap(\.sharedWindowID))
        for row in rows.sorted(by: { ($0["windowId"] as? Int ?? 0) < ($1["windowId"] as? Int ?? 0) }) {
            guard let id = row["windowId"] as? Int, !attached.contains(id) else { continue }
            guard !terminated else { return }
            do {
                try await adoptRestoredWindow(id, boundScanout: row["scanout"] as? Int)
                reportedUnboundWindows.remove(id)
            } catch {
                if reportedUnboundWindows.insert(id).inserted {
                    report(NSError(domain: "BromureSharedWindows", code: 13,
                                   userInfo: [NSLocalizedDescriptionKey: "Chromium window \(id) could not be displayed: \(error.localizedDescription). Its tabs remain open in the guest. Free a browser window or retry after the display recovers."]))
                }
            }
        }
        reportedUnboundWindows.formIntersection(Set(rows.compactMap { $0["windowId"] as? Int }))
    }

    private func adoptRestoredWindow(_ id: Int, boundScanout: Int?) async throws {
        guard let index = boundScanout ?? (0..<outputs.count).first(where: { windows[$0] == nil }),
              windows[index] == nil, outputs[index] != nil else {
            throw NSError(domain: "BromureSharedWindows", code: 7,
                          userInfo: [NSLocalizedDescriptionKey: "No free display output"])
        }
        sizes[index] = sizes[0] ?? (root.sessionConfig.displayWidth, root.sessionConfig.displayHeight + root.sessionConfig.nativeChromeInset)
        do {
            if boundScanout == nil {
                try await whileSharedDesktopResizes {
                    let topology = try await publishTopology()
                    do {
                        try requireOK(try await controller.request("attachPrimary", fields: ["windowId": id, "scanout": index, "topology": topology]))
                    } catch {
                        // A timed-out reply may follow a successful attachment. Observe
                        // the binding before a later poll attempts the mutation again.
                        let listing = try await controller.request("list")
                        try requireOK(listing)
                        guard let rows = listing["windows"] as? [[String: Any]],
                              rows.contains(where: { $0["windowId"] as? Int == id && $0["scanout"] as? Int == index }) else { throw error }
                    }
                }
            }
            try showChild(windowID: id, index: index)
        } catch {
            sizes[index] = nil
            throw error
        }
    }

    /// Opens the Mac window for guest window `id`, already bound to `index`.
    @discardableResult
    private func showChild(windowID id: Int, index: Int) throws -> BrowserSession {
        guard #available(macOS 27.0, *), let gpu = warm.graphicsSession as? MacOS27GPUSession,
              let graphics = gpu.outputSession(index: index, onResize: { [weak self] w, h in self?.resize(index: index, width: w, height: h) }) else {
            throw NSError(domain: "BromureSharedWindows", code: 8)
        }
        let child = BrowserSession(warmVM: warm, config: root.sessionConfig, profile: root.profile,
                                   serviceRoot: root, sharedWindowID: id, graphicsOverride: graphics)
        child.sharedOwner = self
        child.onClosed = root.onClosed
        child.onOpenInProfile = root.onOpenInProfile
        windows[index] = child
        installInput(child, index: index)
        onWindowCreated?(child)
        child.show()
        return child
    }

    private func whileSharedDesktopResizes<T>(_ operation: @MainActor () async throws -> T) async rethrows -> T {
        let frames = windows.filter { !closingWindows.contains($0.key) }.values.compactMap {
            ($0.vmView as? PrecisionScrollVMView)?.gpuFrameView
        }
        let tokens = frames.map { ($0, $0.beginSharedDesktopResize()) }
        defer { for (frame, token) in tokens { frame.endSharedDesktopResize(token) } }
        return try await operation()
    }

    private func publishTopology() async throws -> [[String: Any]] {
        guard #available(macOS 27.0, *), let gpu = warm.graphicsSession as? MacOS27GPUSession else {
            throw NSError(domain: "BromureSharedWindows", code: 6)
        }
        var geometry: [MacOS27GPUSession.OutputGeometry] = []
        var topology: [[String: Any]] = []
        var x = 0, y = 0, rowHeight = 0
        var nextRectangles: [Int: CGRect] = [:]
        for index in 0..<gpu.outputCapacity {
            let active = sizes[index] != nil && !closingWindows.contains(index)
            let size = sizes[index] ?? (width: 128, height: 128)
            let scale = max(VMConfig.resolvedDisplayScale(), 1)
            let width = max(64, size.width / 8 * 8), height = max(64, size.height / scale * scale)
            if active && x + width > 8192 { y += rowHeight; x = 0; rowHeight = 0 }
            let px = active ? x : 0, py = active ? y : 0
            geometry.append(.init(index: index, x: px, y: py, width: width, height: height, enabled: active))
            var row: [String: Any] = ["scanout": index, "output": outputs[index]!, "x": px, "y": py,
                                      "width": width, "height": height, "enabled": active]
            if active, let id = windows[index]?.sharedWindowID { row["windowId"] = id }
            topology.append(row)
            if active {
                nextRectangles[index] = CGRect(x: px, y: py, width: width, height: height)
                x += width; rowHeight = max(rowHeight, height)
            }
        }
        try await gpu.publishOutputs(geometry)
        rectangles = nextRectangles
        return topology
    }

    private func detachReply(target: String, sourceID: Int, index: Int,
                             topology: [[String: Any]]) async throws -> [String: Any] {
        do {
            let reply = try await controller.request("detach", fields: ["windowId": sourceID, "targetId": target,
                                                                        "scanout": index, "topology": topology])
            if reply["ok"] as? Bool == true { return reply }
            print("[Liquid tabs] guest detach refused: \(String(describing: reply["error"] ?? "Unknown refusal"))")
        } catch {
            print("[Liquid tabs] detach transport failed: \(error)")
            // A broken connection may follow an executed move. Never replay it.
        }
        let observed = try await controller.request("list")
        try requireOK(observed)
        guard let rows = observed["windows"] as? [[String: Any]],
              rows.contains(where: { $0["windowId"] as? Int == sourceID }),
              let destination = rows.first(where: {
                  $0["windowId"] as? Int != sourceID && ($0["targetIds"] as? [String])?.contains(target) == true
              }), let id = destination["windowId"] as? Int else {
            // Ownership observation confirms the tab did not move. Return the
            // unused output to the original topology before reporting failure.
            sizes[index] = nil
            let restored = try await publishTopology()
            if let sourceIndex = windows.first(where: { $0.value.sharedWindowID == sourceID })?.key {
                try requireOK(try await controller.request("resize", fields: ["windowId": sourceID,
                                                                             "scanout": sourceIndex, "topology": restored]))
            }
            throw NSError(domain: "BromureSharedWindows", code: 12,
                          userInfo: [NSLocalizedDescriptionKey: "Chromium could not move this tab into a new window"])
        }
        if destination["scanout"] as? Int == index {
            return ["ok": true, "windowId": id, "targetId": target]
        }
        guard destination["scanout"] == nil else {
            throw NSError(domain: "BromureSharedWindows", code: 13)
        }
        let attached = try await controller.request("attachPrimary", fields: ["windowId": id,
                                                                             "scanout": index, "topology": topology])
        try requireOK(attached)
        return ["ok": true, "windowId": id, "targetId": target]
    }

    /// - Parameter addressDraft: an address being typed in the detached
    ///   tab, restored in its new window (finding: "Dragging an editing tab
    ///   into a new window loses the address draft"). The source keeps its
    ///   own copy, so a failed detach loses nothing.
    func createWindow(url: String = "about:blank", detaching target: String? = nil,
                      from source: BrowserSession? = nil, at point: NSPoint? = nil,
                      addressDraft: String? = nil) {
        enqueue { [self] in
            guard !terminated else { return }
            do {
                try await prepare()
                guard !terminated, let index = (0..<outputs.count).first(where: { windows[$0] == nil }) else {
                    throw NSError(domain: "BromureSharedWindows", code: 7, userInfo: [NSLocalizedDescriptionKey: "No free display output"])
                }
                if let target {
                    guard supportsTabDetach, let source, !source.closing,
                          source.nativeTabBar?.model.tabs.contains(where: { $0.id == target }) == true,
                          (source.nativeTabBar?.model.tabs.count ?? 0) > 1,
                          source.sharedWindowID != nil else {
                        throw NSError(domain: "BromureSharedWindows", code: 11,
                                      userInfo: [NSLocalizedDescriptionKey: "This tab cannot be detached from its source window"])
                    }
                }
                let sourceIndex = source.flatMap { source in windows.first(where: { $0.value === source })?.key } ?? 0
                sizes[index] = sizes[sourceIndex] ?? (root.sessionConfig.displayWidth, root.sessionConfig.displayHeight + root.sessionConfig.nativeChromeInset)
                let reply = try await whileSharedDesktopResizes {
                    let topology = try await publishTopology()
                    if let target, let sourceID = source?.sharedWindowID {
                        return try await detachReply(target: target, sourceID: sourceID, index: index, topology: topology)
                    }
                    return try await controller.request("create", fields: ["scanout": index, "url": url, "topology": topology])
                }
                try requireOK(reply)
                guard let id = reply["windowId"] as? Int else { throw NSError(domain: "BromureSharedWindows", code: 8) }
                let child = try showChild(windowID: id, index: index)
                if let target, let addressDraft {
                    child.nativeTabBar?.model.adoptAddressDraft(addressDraft, for: target)
                }
                if let point {
                    let origin = NSPoint(x: point.x - min(140, child.window.frame.width / 2),
                                         y: point.y - child.window.frame.height + 24)
                    let candidate = NSRect(origin: origin, size: child.window.frame.size)
                    let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? child.window.screen
                    child.window.setFrame(child.window.constrainFrameRect(candidate, to: screen), display: true)
                }
            } catch { report(error) }
        }
    }

    private func installInput(_ session: BrowserSession, index: Int) {
        guard let view = session.vmView as? PrecisionScrollVMView else { return }
        if supportsTabDetach, #available(macOS 27.0, *), let chrome = session.nativeTabBar {
            chrome.model.onDetach = { [weak self, weak session] target, point in
                guard let self, let session else { return }
                // Captured before the detach changes the source's tabs.
                let draft = session.nativeTabBar?.model.addressDraft(for: target)
                self.createWindow(detaching: target, from: session, at: point, addressDraft: draft)
            }
            chrome.model.dragPreview = { [weak view] in view?.gpuFrameView?.tabDragPreview() }
            chrome.enableLiquidTabs()
        }
        view.gpuFrameView?.displayHeightAlignment = max(VMConfig.resolvedDisplayScale(), 1)
        view.gpuFrameView?.displaySizeChanged = { [weak self] width, height in self?.resize(index: index, width: width, height: height) }
        if let frame = view.gpuFrameView {
            let scale = max(VMConfig.resolvedDisplayScale(), 1)
            resize(index: index, width: Int(frame.bounds.width * frame.guestDisplayScale) / 8 * 8,
                   height: Int(frame.bounds.height * frame.guestDisplayScale) / scale * scale)
        }
        let target: () -> String? = { [weak session] in session?.nativeTabBar?.model.activeTab?.id }
        let gate: (@escaping () -> Void) -> Void = { [weak self, weak session] action in
            guard let self, let id = session?.sharedWindowID else { return }
            self.forward(id: id, needsFocus: true, action: action)
        }
        session.cjkInputBridge?.targetProvider = target
        session.cjkInputBridge?.deliveryGate = gate
        session.gestureBridge?.targetProvider = target
        session.gestureBridge?.deliveryGate = gate
        view.pointerCoordinateTransform = { [weak self] x, y in
            guard let self, let rect = self.rectangles[index] else { return (x: 0, y: 0) }
            let rootWidth = self.rectangles.values.map(\.maxX).max() ?? 1
            let rootHeight = self.rectangles.values.map(\.maxY).max() ?? 1
            return (x: (rect.minX + x * rect.width) / rootWidth, y: (rect.minY + y * rect.height) / rootHeight)
        }
        view.inputForwarder = { [weak self, weak session] needsFocus, action in
            guard let self, let session, let id = session.sharedWindowID else { return }
            self.forward(id: id, needsFocus: needsFocus, action: action)
        }
    }

    func windowFocused(_ session: BrowserSession) {
        focusedID = nil
        guard let id = session.sharedWindowID else { return }
        forward(id: id, needsFocus: true, action: {})
    }

    private func forward(id: Int, needsFocus: Bool, action: @escaping () -> Void) {
        enqueue(coalescingMotion: needsFocus ? nil : id) { [self] in
            guard !terminated, windows.contains(where: { !closingWindows.contains($0.key) && $0.value.sharedWindowID == id && !$0.value.closing }) else { return }
            if needsFocus && focusedID != id {
                focusedID = nil
                let outcome: SharedWindowFocusOutcome
                do {
                    let reply = try await controller.request("focus", fields: ["windowId": id])
                    outcome = SharedWindowFocusOutcome(reply: reply)
                    if outcome != .confirmed { print("[shared-window] focus \(outcome): \(reply["error"] ?? "")") }
                } catch {
                    outcome = .notActivated
                    report(error, presentAlert: false)
                }
                switch outcome {
                case .confirmed:
                    focusedID = id
                case .activatedUnconfirmed:
                    // The guest activated the window but couldn't confirm
                    // focus (a page's JS dialog blocks the probe). Deliver,
                    // and don't retry per event: each retry would stall the
                    // queue and fail the same way. windowFocused re-arms it.
                    focusedID = id
                case .notActivated:
                    // Guest focus is still on the previous window: drop the
                    // input rather than type into the wrong page, and leave
                    // focusedID unset so the next input retries activation.
                    // Logged, never alerted — an alert per event would loop.
                    return
                }
            }
            action()
        }
    }

    func resize(index: Int, width: Int, height: Int) {
        guard windows[index] != nil, !closingWindows.contains(index), !terminated else { return }
        // A newly shown window reports 0x0 before its first layout. Sent on,
        // that becomes a 64x64 output Chromium can't shrink a window to.
        guard width > 0, height > 0 else { return }
        if UserDefaults.standard.bool(forKey: "vm.traceGPUFrames") {
            print("[Shared windows] resize output \(index) to \(width)x\(height)")
        }
        sizes[index] = (width, height)
        resizeTask?.cancel()
        resizeTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            guard let self else { return }
            self.enqueue {
                do {
                    guard !self.terminated,
                          let pair = self.windows.sorted(by: { $0.key < $1.key }).first(where: { !self.closingWindows.contains($0.key) }),
                          let id = pair.value.sharedWindowID else { return }
                    try await self.whileSharedDesktopResizes {
                        let topology = try await self.publishTopology()
                        try self.requireOK(try await self.controller.request("resize", fields: ["scanout": pair.key, "windowId": id, "topology": topology]))
                    }
                } catch { self.report(error) }
            }
        }
    }

    func close(_ session: BrowserSession) {
        guard let index = windows.first(where: { $0.value === session })?.key else { return }
        closingWindows.insert(index)
        if windows.keys.allSatisfy({ closingWindows.contains($0) }) { root.markVMResourcesClosing() }
        enqueue { [self] in
            guard let index = windows.first(where: { $0.value === session })?.key else { return }
            if windows.keys.allSatisfy({ closingWindows.contains($0) }) {
                await end()
                return
            }
            do {
                if let id = session.sharedWindowID {
                    sizes[index] = nil
                    try await whileSharedDesktopResizes {
                        let topology = try await publishTopology()
                        do {
                            try requireOK(try await controller.request("close", fields: ["windowId": id, "topology": topology]))
                        } catch {
                            // A lost reply can follow a completed target close. Observe
                            // actual state before completing the topology; never replay close.
                            let listing = try await controller.request("list")
                            try requireOK(listing)
                            guard let rows = listing["windows"] as? [[String: Any]],
                                  !rows.contains(where: { $0["windowId"] as? Int == id }),
                                  let survivor = windows.first(where: { $0.key != index && !$0.value.closing }),
                                  let survivorID = survivor.value.sharedWindowID else { throw error }
                            try requireOK(try await controller.request("resize", fields: [
                                "scanout": survivor.key, "windowId": survivorID, "topology": topology]))
                        }
                    }
                }
                windows[index] = nil; closingWindows.remove(index); focusedID = nil
                session.closeSharedView()
                session.sharedOwner = nil
            } catch { report(error, presentAlert: false) }
        }
    }

    func shutdown() async {
        root.markVMResourcesClosing()
        await withCheckedContinuation { continuation in
            enqueue { [self] in
                if !terminated { await end() }
                continuation.resume()
            }
        }
    }

    /// The last window is gone, or the app is done with them all: stop the
    /// browser and let the root session take the VM down. Includes windows
    /// whose own close failed in the guest.
    private func end() async {
        root.markVMResourcesClosing()
        terminated = true; resizeTask?.cancel(); reconciliationTask?.cancel()
        await stopBrowser()
        for session in windows.values { session.closeSharedView(); session.sharedOwner = nil }
        windows.removeAll(); closingWindows.removeAll(); sizes.removeAll(); focusedID = nil
        root.sharedOwner = nil
        await root.teardown()
    }

    private func stopBrowser() async {
        guard prepared, warm.vm.state == .running else { return }
        if !supportsTerminalShutdown {
            // Compatibility with the earlier private controller: close each
            // known window once, without replaying a lost mutation response.
            for id in windows.values.compactMap(\.sharedWindowID) {
                do { _ = try await controller.request("close", fields: ["windowId": id]) }
                catch { print("[shared-window] Legacy browser close ended: \(error)"); break }
            }
            return
        }
        do {
            let reply: [String: Any]
            do { reply = try await controller.request("shutdown") }
            catch {
                // Reconcile a lost response by observing the terminal state.
                // Never issue Browser.close again after an uncertain outcome.
                reply = try await controller.request("list")
            }
            try requireOK(reply)
            guard reply["terminal"] as? Bool == true,
                  reply["shutdownRequested"] as? Bool == true,
                  reply["exited"] as? Bool == true,
                  let browser = reply["browser"] as? [String: Any] else {
                throw NSError(domain: "BromureSharedWindows", code: 11,
                              userInfo: [NSLocalizedDescriptionKey: "Chromium exit was not observed"])
            }
            print("BROMURE_SHARED_BROWSER_EXIT \(browser)")
        } catch { print("[shared-window] Browser shutdown could not be verified: \(error)") }
    }

    private func report(_ error: Error, presentAlert: Bool = true) {
        print("[shared-window] \(error)")
        guard presentAlert else { return }
        let alert = NSAlert(); alert.messageText = "Shared browser window"; alert.informativeText = error.localizedDescription
        if let window = windows.values.first(where: { !$0.closing })?.window { alert.beginSheetModal(for: window) }
    }
}

final class BrowserSession {
    var rendererDisplayName: String {
        guard let graphics = (graphicsOverride ?? warmVM?.graphicsSession) else { return "Software" }
        if !graphics.isRendererRunning { return "GPU unavailable" }
        return usesMetalRenderer ? "Metal" : "Starting GPU"
    }

    let id = UUID()
    fileprivate var warmVM: VMPool.WarmVM?
    fileprivate var graphicsOverride: HostGraphicsSession?
    fileprivate var serviceRoot: BrowserSession?
    fileprivate var sharedOwner: SharedBrowserVMOwner?
    fileprivate var sharedWindowID: Int?
    fileprivate let sessionConfig: VMConfig
    var usesMetalRenderer: Bool {
        guard !closing, let graphics = (graphicsOverride ?? warmVM?.graphicsSession) else { return false }
        return graphics.isRendererRunning && graphics.backendName == "virgl" && graphics.deliveredFrameCount > 0
    }
    let window: NSWindow
    fileprivate var vmView: VZVirtualMachineView?
    var onClosed: ((BrowserSession) -> Void)?
    var onOpenInProfile: ((URL) -> Void)?
    fileprivate var closing = false
    private var vmCleanupStarted = false
    private var teardownTask: Task<Void, Never>?
    /// `closing` for other files (the profile editor refuses to delete a
    /// profile whose window is still up).
    var isClosing: Bool { closing }
    fileprivate var confirmed = false
    fileprivate var remembersWindowSize = false
    private static var windowCount = 0
    private var delegateHelper: SessionDelegateHelper?
    private var fileTransferBridge: FileTransferBridge?
    private var credentialBridge: CredentialBridge?
    private var fileDrawerModel: FileDrawerModel?
    private var linkSenderBridge: LinkSenderBridge?
    private var mtlsReloadBridge: MTLSReloadBridge?
    private var filePickerBridge: FilePickerBridge?
    private var webcamBridge: WebcamBridge?
    private var phishingAnalysisBridge: PhishingAnalysisBridge?
    private var warpBridge: WarpBridge?
    private var wireGuardBridge: WireGuardBridge?
    private var ikev2Bridge: IKEv2Bridge?
    private var openVPNBridge: OpenVPNBridge?
    private var networkRefreshBridge: NetworkRefreshBridge?
    private(set) var cdpBridge: CDPBridge?
    private(set) var tabBridge: TabBridge?
    fileprivate var nativeTabBar: NativeTabBarChrome?
    private var nativeChromeKeyMonitor: Any?
    private var nativeChromeFlagsMonitor: Any?
    private var nativeChromeKeyUpMonitor: Any?
    /// Swallows macOS-generated `isARepeat == true` keyDowns aimed at
    /// the session window so VZ doesn't forward them as discrete USB
    /// HID presses (which would bypass the X server's autorepeat at
    /// the rate we set in xinitrc and cap typing speed at macOS's
    /// KeyRepeat).
    private var keyRepeatFilterMonitor: Any?
    private(set) var shellBridge: ShellBridge?
    private(set) var traceBridge: TraceBridge?
    private var cloudTraceUploader: CloudTraceUploader?
    fileprivate var cloudTraceEnforced: Bool = false
    private var keyboardBridge: KeyboardBridge?
    fileprivate var cjkInputBridge: CJKInputBridge?
    fileprivate var gestureBridge: GestureBridge?
    private(set) var scrollBridge: PrecisionScrollBridge?
    private var pointerBridge: GuestPointerBridge?
    private(set) var autoSuspend: VMAutoSuspend?
    private var traceWindow: NSWindow?
    private var traceRecordButton: NSButton?
    private var managedRecordingBanner: NSTitlebarAccessoryViewController?
    private var warpButton: NSButton?
    private var warpPulseTimer: Timer?
    private var effectsPanel: NSWindow?
    private var effectsAccessory: NSTitlebarAccessoryViewController?
    private var rendererStatusTimer: Timer?
    private var rendererStatusLabel: NSTextField?
    private var rendererStatusIcon: NSImageView?
    private var rendererStatusContainer: NSView?
    private var splitView: NSSplitView?
    private var drawerHost: NSView?
    fileprivate var hasFileTransfer = false
    fileprivate var hasWebcam = false
    /// Whether this session runs in native-tabs mode (host-drawn chrome).
    /// The Bookmarks menu is only meaningful here.
    fileprivate let isNativeChrome: Bool
    let profile: Profile?
    private var webcamEffects: WebcamEffects
    private var webcamDeviceID: String?

    init(warmVM: VMPool.WarmVM, config: VMConfig, profile: Profile? = nil, virusTotalAPIKey: String? = nil, blockThreats: Bool = false, blockUnscannable: Bool = false, serviceRoot: BrowserSession? = nil, sharedWindowID: Int? = nil, graphicsOverride: HostGraphicsSession? = nil) {
        self.warmVM = warmVM
        self.sessionConfig = config
        self.serviceRoot = serviceRoot
        self.sharedWindowID = sharedWindowID
        self.graphicsOverride = graphicsOverride
        self.profile = profile
        self.isNativeChrome = config.nativeChrome
        self.webcamEffects = config.webcamEffects
        self.webcamDeviceID = config.webcamDeviceID
        BrowserSession.windowCount += 1

        let vmView = PrecisionScrollVMView()
        vmView.virtualMachine = warmVM.vm
        // Native-chrome mode wants the macOS-app feel: ⌘-Tab switches apps,
        // ⌘-Q quits Bromure, ⌘-Space opens Spotlight, etc. Letting VZ
        // capture system keys would funnel those to Chromium instead.
        // Non-native mode keeps the legacy behaviour where the guest sees
        // every key.
        vmView.capturesSystemKeys = !config.nativeChrome
        vmView.automaticallyReconfiguresDisplay = warmVM.graphicsSession == nil
        self.vmView = vmView
        MainActor.assumeIsolated {
        if let graphics = graphicsOverride ?? warmVM.graphicsSession,
           let gpuView = try? HostGPUFrameView(gpuFrame: vmView.bounds) {
            gpuView.autoresizingMask = [.width, .height]
            gpuView.guestDisplayScale = Double(VMConfig.resolvedDisplayScale())
            gpuView.limitsStartupScale = true
            gpuView.hiddenTopRows = config.nativeChromeInset
            gpuView.displaySizeChanged = { [weak graphics] width, height in
                graphics?.resizeDisplay(width: width, height: height)
            }
            vmView.addSubview(gpuView)
            vmView.gpuFrameView = gpuView
            graphics.observeCursor { [weak gpuView] cursor in
                DispatchQueue.main.async { gpuView?.presentCursor(cursor) }
            }
            graphics.observeFrames { [weak gpuView] surface in
                DispatchQueue.main.async {
                    if let surface { try? gpuView?.present(surface) }
                    else { gpuView?.discardFrame() }
                }
            }
        }


        }

        // Both renderer paths use framebuffer pixels. Convert both axes to
        // points once, using the same scale sent to Chromium.
        let displayScale = CGFloat(max(VMConfig.resolvedDisplayScale(), 1))
        let windowWidth = CGFloat(config.displayWidth) / displayScale
        let windowHeight = CGFloat(config.displayHeight) / displayScale

        // Wrap vmView in a drop target that accepts file drags from macOS.
        // The drop target — and the VZ scanout — span the FULL framebuffer,
        // including the native-chrome inset; in that mode the macOS host
        // hides the top inset rows behind a clipping cropper, which keeps
        // Chromium completely unmodified inside the VM.
        let totalDisplayHeight = config.displayHeight + config.nativeChromeInset
        let dropTarget = VMDropTargetView(vmView: vmView, displayWidth: config.displayWidth, displayHeight: totalDisplayHeight)

        // Native-chrome cropper. The dropTarget is sized `visible_pts +
        // inset_pts` tall and pinned to the cropper's bottom; the top
        // `inset_pts` extends above the cropper and is clipped by
        // masksToBounds. As the user resizes the window the cropper's height
        // tracks the window content area while the dropTarget stays
        // `cropper.height + inset_pts`, so VZ keeps reconfiguring the guest
        // display to (W, visible + inset). Chromium's tab strip + omnibox
        // always live in the hidden inset, regardless of resize.
        let cropperOrDropTarget: NSView
        let croppingCropper: NativeChromeCropper?
        if config.nativeChromeInset > 0 {
            let dpr = max(CGFloat(VMConfig.resolvedDisplayScale()), 1)
            let insetPts = CGFloat(config.nativeChromeInset) / dpr

            let cropper = NativeChromeCropper()
            cropper.wantsLayer = true
            cropper.layer?.masksToBounds = true
            cropper.translatesAutoresizingMaskIntoConstraints = false
            dropTarget.translatesAutoresizingMaskIntoConstraints = false
            cropper.addSubview(dropTarget)
            NSLayoutConstraint.activate([
                dropTarget.leadingAnchor.constraint(equalTo: cropper.leadingAnchor),
                dropTarget.trailingAnchor.constraint(equalTo: cropper.trailingAnchor),
                dropTarget.bottomAnchor.constraint(equalTo: cropper.bottomAnchor),
                dropTarget.heightAnchor.constraint(
                    equalTo: cropper.heightAnchor,
                    constant: insetPts
                ),
            ])
            cropperOrDropTarget = cropper
            croppingCropper = cropper
        } else {
            cropperOrDropTarget = dropTarget
            croppingCropper = nil
        }

        // If file transfer is enabled, set up the bridge and show drawer alongside VM
        var contentView: NSView = cropperOrDropTarget
        if config.enableFileTransfer {
            if let serviceRoot {
                self.fileDrawerModel = serviceRoot.fileDrawerModel
            } else if let socketDevices = warmVM.vm.socketDevices as? [VZVirtioSocketDevice],
                      let socketDevice = socketDevices.first {
                let bridge = MainActor.assumeIsolated { FileTransferBridge(socketDevice: socketDevice) }
                let model = MainActor.assumeIsolated { FileDrawerModel(virusTotalAPIKey: virusTotalAPIKey, blockThreats: blockThreats, blockUnscannable: blockUnscannable) }
                MainActor.assumeIsolated { model.attach(bridge: bridge) }
                self.fileTransferBridge = bridge
                self.fileDrawerModel = model
            }
            if let model = self.fileDrawerModel {
                let drawerView = FileDrawerView(model: model)
                let hostView = NSHostingView(rootView: drawerView)
                hostView.setFrameSize(NSSize(width: 280, height: windowHeight))

                let split = NSSplitView()
                split.isVertical = true
                split.dividerStyle = .thin
                split.addSubview(cropperOrDropTarget)
                split.addSubview(hostView)
                split.setHoldingPriority(.defaultLow, forSubviewAt: 0)
                split.setHoldingPriority(.defaultHigh, forSubviewAt: 1)
                self.splitView = split
                self.drawerHost = hostView
                hostView.isHidden = true
                self.hasFileTransfer = true
                contentView = split

            }
        }

        // Wrap content in a border view if profile has a color
        if let profile, let profileColor = profile.color {
            let borderColor = Self.nsColor(for: profileColor)
            let borderWidth: CGFloat = 3

            let borderView = NSView()
            borderView.wantsLayer = true
            borderView.layer?.borderColor = borderColor.cgColor
            borderView.layer?.borderWidth = borderWidth

            borderView.addSubview(contentView)
            contentView.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                contentView.topAnchor.constraint(equalTo: borderView.topAnchor, constant: borderWidth),
                contentView.bottomAnchor.constraint(equalTo: borderView.bottomAnchor, constant: -borderWidth),
                contentView.leadingAnchor.constraint(equalTo: borderView.leadingAnchor, constant: borderWidth),
                contentView.trailingAnchor.constraint(equalTo: borderView.trailingAnchor, constant: -borderWidth),
            ])
            contentView = borderView
        }

        let window = NSWindow(
            contentRect: NSRect(
                x: 0, y: 0,
                width: windowWidth,
                height: windowHeight
            ),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )

        // Session/VM ownership outlives an individual shared window close.
        window.isReleasedWhenClosed = false

        if let profile {
            window.title = String(format: NSLocalizedString("Bromure — %@", comment: ""), profile.name)
        } else {
            window.title = NSLocalizedString("Bromure — Chromium", comment: "")
        }

        window.contentView = contentView
        window.contentMinSize = NSSize(width: 800, height: 600)
        window.animationBehavior = .none
        if profile?.settings.blockScreenCapture == true {
            window.sharingType = .none
        }
        self.window = window
        MainActor.assumeIsolated { installRendererStatus() }

        // Filter macOS-generated key-repeat events targeting this VM
        // window. VZ's USB HID path forwards every keyDown — including
        // `isARepeat` ones — which makes the X server inside the guest
        // see discrete keystrokes instead of a held key, bypassing the
        // server's own `xset r rate`.
        let windowID = ObjectIdentifier(window)
        keyRepeatFilterMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.isARepeat,
                  let evWin = event.window,
                  ObjectIdentifier(evWin) == windowID
            else { return event }
            // Only the VM's HID path needs repeats suppressed (the guest
            // does its own autorepeat). When a native AppKit text control
            // holds focus — the native-tabs address bar's field editor is
            // an NSTextView — the repeat belongs to it: swallowing it would
            // break held-key deletion / arrow navigation in the URL field.
            if evWin.firstResponder is NSText { return event }
            return nil
        }

        // Add a sidebar toggle button in the titlebar for file transfer
        if hasFileTransfer {
            let accessory = NSTitlebarAccessoryViewController()
            let button = NSButton(
                image: NSImage(systemSymbolName: "sidebar.trailing", accessibilityDescription: "Toggle File Drawer")!,
                target: nil,
                action: #selector(GUIAppDelegate.toggleFileDrawerAction(_:))
            )
            button.bezelStyle = NSButton.BezelStyle.recessed
            button.toolTip = NSLocalizedString("Toggle File Drawer", comment: "")
            accessory.view = button
            accessory.layoutAttribute = .trailing
            window.addTitlebarAccessoryViewController(accessory)
        }

        // Set up link sender bridge (vsock port 5300) for cross-profile URL opening.
        // Reuse the socket device from file transfer, or grab it fresh.
        let linkSocketDevice: VZVirtioSocketDevice? = {
            if let socketDevices = warmVM.vm.socketDevices as? [VZVirtioSocketDevice] {
                return socketDevices.first
            }
            return nil
        }()

        if serviceRoot == nil {
        // Credential bridge — when passkeys or passwords are enabled
        if (config.enablePasskeys || config.enablePasswords), let dev = linkSocketDevice {
            let credBridge = MainActor.assumeIsolated {
                let bridge = CredentialBridge(socketDevice: dev, window: window)
                bridge.windowProvider = { [weak self] in
                    guard let self else { return nil }
                    return self.sharedOwner?.presentationWindow ?? (self.closing ? nil : self.window)
                }
                bridge.enablePasskeys = config.enablePasskeys
                bridge.enablePasswords = config.enablePasswords
                bridge.onKillSession = { [weak self] in
                    guard let self else { return }
                    self.confirmed = true
                    if let owner = self.sharedOwner { Task { await owner.shutdown() } }
                    else { self.window.close() }
                }
                if config.enablePasswords {
                    bridge.onConnectICloudPasswords = { [weak self] in
                        let delegate = NSApp.delegate as? GUIAppDelegate
                        return await delegate?.getOrConnectICloudPasswords(window: self?.sharedOwner?.presentationWindow ?? self?.window)
                    }
                }
                return bridge
            }
            self.credentialBridge = credBridge
        }

        // Phishing analysis bridge — when phishing guard is enabled
        if config.phishingWarning, let dev = linkSocketDevice {
            let bridge = MainActor.assumeIsolated { PhishingAnalysisBridge(socketDevice: dev) }
            self.phishingAnalysisBridge = bridge
        }

        // Corporate-guard's `openExternalInPrivate` flow reuses LinkSender
        // infrastructure (vsock port 5300 + host-side bridge) to hand URLs
        // back to the profile picker. Force the bridge on when a managed
        // profile requires it, even if the user's own profile flag is off —
        // this mirrors the guest-side override in VMPool.swift.
        let managedForcesLinkSender: Bool = {
            guard let pid = profile?.id,
                  let mp = ManagedProfileStore.shared.profile(id: pid),
                  case .bool(let b) = mp.settings["openExternalInPrivate"]
            else { return false }
            return b
        }()
        if (config.enableLinkSender || managedForcesLinkSender), let dev = linkSocketDevice {
            let bridge = MainActor.assumeIsolated { LinkSenderBridge(socketDevice: dev) }
            MainActor.assumeIsolated {
                bridge.onOpenInProfile = { [weak self] url in
                    self?.onOpenInProfile?(url)
                }
            }
            self.linkSenderBridge = bridge
        }

        // mTLS-reload bridge (vsock port 5320). Also unconditional — only
        // the guest-side agent knows whether to dial in, and it only
        // starts when config-agent ran install_managed_mtls. The
        // listener sits idle for non-managed sessions.
        if let dev = linkSocketDevice {
            let bridge = MainActor.assumeIsolated { MTLSReloadBridge(socketDevice: dev) }
            self.mtlsReloadBridge = bridge
        }

        // Set up file picker bridge (vsock port 5600) for host-side file upload dialogs.
        // Uses the existing FileTransferBridge (port 5100) to send the actual file data.
        if config.enableFileTransfer, let dev = linkSocketDevice {
            let fpBridge = MainActor.assumeIsolated { FilePickerBridge(socketDevice: dev) }
            MainActor.assumeIsolated {
                fpBridge.onSendFile = { [weak self] url in
                    self?.fileTransferBridge?.sendFile(url: url)
                }
            }
            self.filePickerBridge = fpBridge

            // Wire drag hover: notify guest extension so it can highlight dropzones
            dropTarget.onDragEnter = { [weak self] guestX, guestY in
                MainActor.assumeIsolated {
                    self?.filePickerBridge?.sendDragEnter(guestX: guestX, guestY: guestY)
                }
            }
            dropTarget.onDragMove = { [weak self] guestX, guestY in
                MainActor.assumeIsolated {
                    self?.filePickerBridge?.sendDragMove(guestX: guestX, guestY: guestY)
                }
            }
            dropTarget.onDragExit = { [weak self] in
                MainActor.assumeIsolated {
                    self?.filePickerBridge?.sendDragExit()
                }
            }

            // Wire drag-and-drop: send files via port 5100, metadata via port 5600
            dropTarget.onDrop = { [weak self] urls, guestX, guestY in
                MainActor.assumeIsolated {
                    guard let self, let fpBridge = self.filePickerBridge else { return }
                    for url in urls {
                        self.fileTransferBridge?.sendFile(url: url)
                    }
                    fpBridge.sendDrop(files: urls, guestX: guestX, guestY: guestY)
                }
            }
        }

        // Set up webcam bridge (vsock port 5400) for camera sharing.
        if config.enableWebcam, let dev = linkSocketDevice {
            let bridge = MainActor.assumeIsolated { WebcamBridge(socketDevice: dev, cameraID: config.webcamDeviceID, quality: config.webcamQuality, effects: config.webcamEffects) }
            self.webcamBridge = bridge
            self.hasWebcam = true

            // Show/hide effects button when guest starts/stops using the camera
            MainActor.assumeIsolated {
                bridge.onStreamingChanged = { [weak self] streaming in
                    MainActor.assumeIsolated {
                        self?.setEffectsButtonVisible(streaming)
                        self?.autoSuspend?.setWebcamStreaming(streaming)
                    }
                }
            }
        }

        // Set up VPN bridge for dynamic VPN control.
        // Only created when a VPN is enabled in the profile — when disabled,
        // no button, no agent interaction, full isolation.
        if config.vpnMode != .none, let dev = linkSocketDevice {
            // VPN toggle button in the titlebar (shared by WARP and WireGuard)
            let vpnButton = NSButton(
                image: NSImage(systemSymbolName: "powerplug", accessibilityDescription: "VPN Status")!,
                target: nil,
                action: #selector(GUIAppDelegate.toggleWarpAction(_:))
            )
            vpnButton.bezelStyle = NSButton.BezelStyle.recessed
            vpnButton.toolTip = "VPN: checking\u{2026}"
            vpnButton.contentTintColor = .secondaryLabelColor
            self.warpButton = vpnButton

            let vpnAccessory = NSTitlebarAccessoryViewController()
            vpnAccessory.view = vpnButton
            vpnAccessory.layoutAttribute = .trailing
            window.addTitlebarAccessoryViewController(vpnAccessory)

            if config.vpnMode == .cloudflareWarp {
                // WARP bridge on vsock port 5700
                let bridge = MainActor.assumeIsolated { WarpBridge(socketDevice: dev) }
                self.warpBridge = bridge
                MainActor.assumeIsolated {
                    bridge.onStateChanged = { [weak self] state in
                        MainActor.assumeIsolated { self?.updateWarpButton(state: state) }
                    }
                }
            } else if config.vpnMode == .wireGuard {
                // WireGuard bridge on vsock port 5701
                let bridge = MainActor.assumeIsolated { WireGuardBridge(socketDevice: dev) }
                self.wireGuardBridge = bridge
                MainActor.assumeIsolated {
                    bridge.onStateChanged = { [weak self] state in
                        MainActor.assumeIsolated { self?.updateWarpButton(state: state) }
                    }
                }
            } else if config.vpnMode == .ikev2 {
                // IKEv2 bridge on vsock port 5702
                let bridge = MainActor.assumeIsolated { IKEv2Bridge(socketDevice: dev) }
                self.ikev2Bridge = bridge
                MainActor.assumeIsolated {
                    bridge.onStateChanged = { [weak self] state in
                        MainActor.assumeIsolated { self?.updateWarpButton(state: state) }
                    }
                }
            } else if config.vpnMode == .openVPN {
                // OpenVPN bridge on vsock port 5704
                let bridge = MainActor.assumeIsolated { OpenVPNBridge(socketDevice: dev) }
                self.openVPNBridge = bridge
                MainActor.assumeIsolated {
                    bridge.onStateChanged = { [weak self] state in
                        MainActor.assumeIsolated { self?.updateWarpButton(state: state) }
                    }
                }
            }
        }

        // Set up CDP bridge for automation (Puppeteer/Playwright access).
        if config.enableAutomation || (warmVM.graphicsSession?.outputCapacity ?? 1) > 1, let dev = linkSocketDevice {
            let bridge = MainActor.assumeIsolated { CDPBridge(socketDevice: dev) }
            self.cdpBridge = bridge
        }

        } else {
            self.cdpBridge = serviceRoot?.cdpBridge
        }

        // Native-chrome mode: hide Chromium's tab strip + omnibox (guest runs
        // `chromium --app=URL`) and render tabs + address bar as SwiftUI
        // titlebar accessories driven by tab-agent.py over vsock 5810.
        if config.nativeChrome, let dev = linkSocketDevice {
            MainActor.assumeIsolated {
                let tabModel = NativeTabBarModel()
                let bridge: TabBridge
                if let parent = serviceRoot?.tabBridge, let sharedWindowID {
                    bridge = TabBridge(parent: parent, windowID: sharedWindowID)
                } else {
                    bridge = TabBridge(socketDevice: dev)
                }
                self.tabBridge = bridge

                // Gate guest input until the tab manager is up (see
                // PrecisionScrollVMView.inputReady). An early click — before
                // tab-agent connects and the native tab bar exists — otherwise
                // wedges the focus machinery. Released on the first tab list,
                // with a timeout backstop so a stalled tab-agent can't lock the
                // user out of the VM forever.
                vmView.inputReady = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak vmView] in
                    vmView?.inputReady = true
                }

                bridge.onTabsChanged = { [weak tabModel, weak vmView, weak window] tabs in
                    if !tabs.isEmpty, let vmView, !vmView.inputReady {
                        // First real tab list: the VZ view is live. Ungate input
                        // AND make it first responder. The input gate kept it
                        // from accepting first responder during boot, and nothing
                        // else grabs it, so without this the page never gets
                        // keyboard focus until the user clicks it — and VZ only
                        // delivers proper held-key autorepeat while it's first
                        // responder (hold a key → no repeat until you click in).
                        // Don't steal focus on later updates (the user may be in
                        // the URL bar): one-shot, guarded on !inputReady.
                        vmView.inputReady = true
                        window?.makeFirstResponder(vmView)
                    }
                    tabModel?.setTabs(tabs)
                }
                // Browser-chrome chords the guest grabbed (VM had keyboard
                // focus) and bounced back — run the same host action the key
                // monitor would for the app-focused case.
                bridge.onShortcut = { [weak self] key in
                    self?.performNativeChromeShortcut(key)
                }
                // Warm the bookmark cache as soon as Chromium is up, so the
                // Bookmarks menu is already populated on its first open — a
                // menu-bar menu won't repaint after menuNeedsUpdate returns,
                // so an open-time async fetch would otherwise show empty.
                bridge.onConnected = { [weak self, weak bridge] in
                    guard let self, let bridge else { return }
                    Task { @MainActor in
                        if let tree = await bridge.fetchBookmarks() {
                            self.cachedBookmarkTree = tree
                        }
                        if let lists = await bridge.fetchHistory() {
                            self.cachedHistory = lists
                        }
                    }
                }
                // Any host-initiated tab action (URL submit, ⌘T, click, …)
                // should resume a paused VM so the command isn't stranded
                // in the vsock buffer.
                bridge.onWillSend = { [weak self] in
                    self?.autoSuspend?.resumeForAPIRequest()
                }
                tabModel.onActivate = { [weak bridge, weak tabModel] id in
                    // Mark active locally first so the URL bar's "active tab"
                    // lookup is immediately correct, even if the guest takes
                    // a tick to echo the focus change back.
                    tabModel?.markActiveLocally(id)
                    bridge?.activate(id: id)
                }
                tabModel.onClose    = { [weak bridge] id in bridge?.close(id: id) }
                tabModel.onReload   = { [weak bridge] id in bridge?.reload(id: id) }
                tabModel.onBack     = { [weak bridge] id in bridge?.back(id: id) }
                tabModel.onForward  = { [weak bridge] id in bridge?.forward(id: id) }
                tabModel.fetchHistorySuggestions = { [weak bridge] query in
                    await bridge?.historySuggestions(query: query) ?? []
                }
                tabModel.fetchCertificate = { [weak bridge] origin in
                    guard let bridge else { return [] }
                    return await bridge.fetchCertificate(origin: origin)
                }
                tabModel.onWillFocusAddressField = { [weak vmView] in
                    vmView?.declinesFirstResponder = true
                }
                tabModel.onNewTab = { [weak bridge, weak tabModel, weak window, weak vmView] in
                    // Pre-emptively resign current first responder so
                    // vmView isn't holding focus while the new pill is
                    // being constructed. Telling vmView to decline first
                    // responder keeps it from reclaiming focus once the
                    // outgoing field is torn down; ActiveTabPill then picks
                    // up the flag below via shouldFocusOnAppear and
                    // self-focuses its address field, with forceFocusURLField
                    // as a backstop.
                    vmView?.declinesFirstResponder = true
                    window?.makeFirstResponder(nil)
                    bridge?.newTab(url: "about:blank")
                    tabModel?.pendingFocusOnActiveChange = true
                    Self.forceFocusURLField(window: window, model: tabModel)
                }
                tabModel.onNavigate = { [weak bridge, weak tabModel, weak window, weak vmView] raw in
                    guard let bridge, let tabModel else { return }
                    let url = Self.normalizeNavigation(raw)
                    // Prefer the active tab, then the first tab. Only spawn a
                    // new --app window if there genuinely is no tab to
                    // navigate — e.g. user hit Enter before Chromium had
                    // reported anything.
                    if let id = tabModel.activeTab?.id ?? tabModel.tabs.first?.id {
                        // Optimistically flag the tab as navigating *before*
                        // any guest round-trip. There's a visible delay before
                        // the guest acks the new URL and Chromium repaints;
                        // lighting up the pill's progress fill the instant the
                        // user hits Enter is what masks it. beginNavigating
                        // clears itself when the guest first reports the new
                        // URL (which lands right as rendering starts), or after
                        // a safety timeout.
                        tabModel.beginNavigating(id)
                        bridge.navigate(id: id, url: url)
                    } else {
                        bridge.newTab(url: url)
                    }
                    // Safari hands keyboard focus back to the page on Enter:
                    // the URL bar resigns and the content view becomes first
                    // responder. Clear the decline flag (the focus machinery
                    // parks it true while grabbing the URL bar) so vmView is
                    // eligible again, then make it first responder.
                    vmView?.declinesFirstResponder = false
                    if let window, let vmView { window.makeFirstResponder(vmView) }
                }

                // Profile chip: the window's profile, and a menu that
                // opens other profiles' windows or manages the roster.
                // All actions resolve through the app delegate.
                if let profile {
                    tabModel.profileName = profile.name
                    tabModel.profileID = profile.id
                    tabModel.profileColor = profile.color
                    let delegate = { NSApp.delegate as? GUIAppDelegate }
                    tabModel.profileIsManaged = delegate()?.state.profileManager.isManaged(profile.id) ?? false
                    let pid = profile.id
                    tabModel.onOpenDifferentProfile = { delegate()?.chooseProfileAndOpen() }
                    tabModel.onManageProfiles = { delegate()?.profileEditor.presentPicker() }
                    tabModel.onEditProfile = { delegate()?.profileEditor.presentSettings(forProfileID: pid) }
                    tabModel.onDeleteProfile = { delegate()?.profileEditor.confirmDelete(profileID: pid) }
                }

                let chrome = NativeTabBarChrome(model: tabModel)
                self.nativeTabBar = chrome
                chrome.install(on: window)

                // The cropping NSView fires `onExit` whenever the cursor
                // crosses out of the visible content area into the toolbar.
                // VZ's mouse tracking still fires on dropTarget's hidden top
                // (it extends above the cropper to render Chromium's tab/
                // URL inset), so without this Chromium would keep "seeing"
                // the cursor at the very top of the page and trigger any
                // y=0 hover dropdown. Send a CDP mouseMoved to (-1,-1) so
                // Chromium tears down the hover state.
                croppingCropper?.onExit = { [weak bridge] in bridge?.parkMouse() }

                // ⌘T / ⌘W / ⌘L / ⌘R — since app-mode Chromium no longer has a
                // tab strip or omnibox, we own the keyboard shortcuts.
                // Installed as a local monitor so we only swallow events for
                // this window.
                //
                // Routing, in priority order:
                //   1. ⌃⌘ chords → AppKit (system territory: ⌃⌘F fullscreen).
                //   2. ⌘ + non-printing keys (arrows, delete, return, …) →
                //      pass through; they're line/word editing chords in
                //      guest text fields and in the address bar.
                //   3. Host-handled browser shortcuts (⌘T, ⌘W, ⌘L, …,
                //      ⌘H, ⇧⌘H, ⌥⌘H) → handled here, swallowed.
                //   4. ⌘H → Hide Bromure (macOS), ⌥⌘H → Hide Others,
                //      ⇧⌘H → guest History page (chrome://history). All
                //      three are dispatched host-side in the switch below.
                //   5. In-page editing / zoom chords (⌘C/V/X/A/Z, ⌘=/-/0) →
                //      to the guest, or to the address field's editor when
                //      it has focus.
                //  5b. Bookmark chords ⇧⌘B / ⌘D → to the guest (⌃⇧B/⌃D:
                //      toggle the bookmarks bar / bookmark the tab). ⌥⌘B
                //      falls through to the Bookmark Manager menu item.
                //   6. Anything else ⌘-shaped → offered to the app's main
                //      menu (⌘N, ⌘O, ⌥⌘B, ⌘M, ⌘, and ⌘Q live there — the
                //      VZ view would otherwise claim the chord before
                //      AppKit walks the menu), then swallowed so stray
                //      shortcuts never reach the VM and trigger Chromium
                //      UI in the hidden chrome region.
                //
                // Structure: inspect primitives (chars, modifier flags, window
                // identity) synchronously in the monitor block, then fire
                // side effects on a @MainActor Task. This avoids ever
                // capturing the non-Sendable NSEvent across an actor boundary.
                let windowID = ObjectIdentifier(window)
                self.nativeChromeKeyMonitor = NSEvent.addLocalMonitorForEvents(
                    matching: .keyDown
                ) { [weak self, weak window] event in
                    guard event.modifierFlags.contains(.command) else { return event }
                    // When the VZ view holds keyboard focus, AppKit can hand us
                    // the keyDown with a nil (or non-matching) event.window —
                    // the guest has effectively "captured" the keyboard — which
                    // would slip ⌘-chords straight through to Chromium. Fall
                    // back to the key-window identity so we still own the
                    // shortcut for whichever session window is frontmost.
                    let belongsHere: Bool = {
                        if let w = event.window { return ObjectIdentifier(w) == windowID }
                        return NSApp.keyWindow.map { ObjectIdentifier($0) == windowID } ?? false
                    }()
                    guard belongsHere else { return event }
                    guard let key = event.charactersIgnoringModifiers?.lowercased(),
                          !key.isEmpty
                    else { return event }

                    // Snapshot modifiers off `event` (non-Sendable) so the
                    // @MainActor Task can route ⌘H vs ⌥⌘H without capturing
                    // the event itself. Caps Lock / numeric-pad / function
                    // flags aren't chord modifiers — without stripping them
                    // the exact-match comparisons below fail (e.g. every
                    // shortcut goes dead while Caps Lock is on).
                    let modifiers = event.modifierFlags
                        .intersection(.deviceIndependentFlagsMask)
                        .subtracting([.capsLock, .numericPad, .function])

                    // 1. System chords.
                    if modifiers.contains(.control) { return event }

                    // 2. Non-printing keys: NSEvent function-key range
                    // (arrows, Home/End, page up/down, F-keys) plus
                    // delete, return, tab, escape.
                    if let scalar = key.unicodeScalars.first,
                       scalar.value >= 0xF700
                        || key == "\u{7f}" || key == "\r"
                        || key == "\t" || key == "\u{1b}" {
                        return event
                    }

                    // 3. Host-handled shortcuts. Exact-modifier match so
                    // e.g. ⇧⌘T doesn't trigger the ⌘T handler. "h" is
                    // host-handled in three flavours (⌘H Hide Bromure,
                    // ⌥⌘H Hide Others, ⇧⌘H guest History). "{" / "}" are
                    // ⇧⌘[ / ⇧⌘] (prev/next tab) — Shift is baked into the
                    // brace character, so the chord carries .shift.
                    let handled: Bool = {
                        guard Self.nativeChromeShortcutKeys.contains(key) else { return false }
                        switch key {
                        case "h":
                            return modifiers == [.command]
                                || modifiers == [.command, .option]
                                || modifiers == [.command, .shift]
                        case "{", "}":
                            return modifiers == [.command] || modifiers == [.command, .shift]
                        default:
                            return modifiers == [.command]
                        }
                    }()

                    // 5. Editing / zoom chords for the guest (⇧ variants
                    // included: ⇧⌘Z redo, ⇧⌘V paste-without-format,
                    // ⇧⌘= zoom in).
                    if !handled,
                       Self.nativeChromeGuestEditingKeys.contains(key),
                       modifiers == [.command] || modifiers == [.command, .shift] {
                        // When the address field is being edited these
                        // belong to its field editor, not the page — but
                        // the VZ view claims ⌘+letter chords before AppKit
                        // walks the Edit menu, so dispatch the menu
                        // ourselves and swallow on success.
                        if let window, window.firstResponder is NSTextView,
                           NSApp.mainMenu?.performKeyEquivalent(with: event) == true {
                            return nil
                        }
                        return event
                    }

                    // 5b. Bookmark chords → straight to the guest, which
                    // sees ⌃⇧B / ⌃D after the Cmd↔Ctrl swap (toggle the
                    // bookmarks bar / bookmark the tab). ⇧⌘B (not plain ⌘B)
                    // so ⌥⌘B still falls through to the Bookmark Manager
                    // menu item below. The Bookmarks menu's click path
                    // injects the same chord; here we just let the real key
                    // ride the VZ view's own ⌘+letter forwarding.
                    if !handled,
                       (modifiers == [.command] && key == "d")
                        || (modifiers == [.command, .shift] && key == "b") {
                        return event
                    }

                    // 6. Unhandled ⌘ chord: main menu gets first refusal,
                    // then it dies here.
                    if !handled {
                        _ = NSApp.mainMenu?.performKeyEquivalent(with: event)
                        return nil
                    }

                    Task { @MainActor [weak self, modifiers] in
                        guard let self else { return }
                        switch key {
                        case "1", "2", "3", "4", "5", "6", "7", "8", "9":
                            // Safari/Chrome convention: ⌘N switches to the
                            // Nth tab; ⌘9 jumps to the LAST tab regardless
                            // of count. Translate to a host-side activate
                            // (which also marks the tab active locally).
                            guard let tabModel = self.nativeTabBar?.model,
                                  let bridge = self.tabBridge else { return }
                            let n = Int(key) ?? 0
                            let tabs = tabModel.tabs
                            guard !tabs.isEmpty else { break }
                            let target = (n == 9) ? tabs.last! : tabs[min(n - 1, tabs.count - 1)]
                            tabModel.markActiveLocally(target.id)
                            bridge.activate(id: target.id)
                        case "h":
                            // ⇧⌘H → guest History page. Plain ⌘H is the macOS
                            // Hide shortcut here, so History moves to ⇧⌘H and
                            // navigates the active tab to chrome://history
                            // (what Ctrl+H does in Chromium).
                            if modifiers == [.command, .shift] {
                                if let bridge = self.tabBridge,
                                   let id = self.nativeTabBar?.model.activeTab?.id
                                            ?? self.nativeTabBar?.model.tabs.first?.id {
                                    bridge.navigate(id: id, url: "chrome://history/")
                                }
                                break
                            }
                            // ⌘H → Hide Bromure, ⌥⌘H → Hide Others. Defer a
                            // runloop tick: a direct call from within keyDown
                            // processing races the hide and loses.
                            let hideOthers = (modifiers == [.command, .option])
                            DispatchQueue.main.async {
                                if hideOthers {
                                    NSApp.hideOtherApplications(nil)
                                } else {
                                    NSApp.hide(nil)
                                }
                            }
                        default:
                            // ⌘T / ⌘W / ⌘L / ⌘R / ⌘[ / ⌘] and ⇧⌘[ / ⇧⌘]
                            // ("{"/"}") — shared with the guest-bounce path so
                            // the focus-grab can't drift.
                            self.performNativeChromeShortcut(key)
                        }
                    }
                    return nil
                }

                // Always forward modifier-state changes (Cmd / Ctrl / Shift /
                // Option presses & releases) to vmView even when something
                // else (typically the address field after a ⌘T) holds the
                // first responder. Otherwise modifier release events get
                // delivered to NSTextField, which doesn't forward them — so
                // the guest's keyboard state gets stuck "Cmd held". A
                // subsequent scroll then carries the stale Cmd state on the
                // guest side and Chromium zooms instead of scrolling.
                self.nativeChromeFlagsMonitor = NSEvent.addLocalMonitorForEvents(
                    matching: .flagsChanged
                ) { [weak vmView, weak window] event in
                    guard let vmView, let window,
                          let eventWindow = event.window,
                          ObjectIdentifier(eventWindow) == windowID,
                          window.firstResponder !== vmView
                    else { return event }
                    vmView.flagsChanged(with: event)
                    return event
                }

                // Same idea for regular key RELEASES, but scoped tightly. When
                // a bounced shortcut (⌘T/⌘L/…) moves focus to the address
                // field, the key-up for the chord's letter is delivered to that
                // field, not the VZ view — so the guest never sees the release,
                // the key sticks "down" in its X server, and autorepeats forever
                // (type in a page, ⌘L, then endless "l" pours into the field).
                // Only forward when a native TEXT FIELD holds focus (its field
                // editor is an NSText) — i.e. exactly the field-stole-the-keyup
                // case. Forwarding more broadly (whenever the VZ view merely
                // isn't first responder, e.g. the neutral state right after a
                // fresh load) suppresses the guest's own autorepeat, so a held
                // key stops repeating. A key-up the guest never saw a key-down
                // for is a no-op, so this never injects characters; `return
                // event` lets the field still process its own key-ups.
                self.nativeChromeKeyUpMonitor = NSEvent.addLocalMonitorForEvents(
                    matching: .keyUp
                ) { [weak vmView, weak window] event in
                    guard let vmView, let window,
                          let eventWindow = event.window,
                          ObjectIdentifier(eventWindow) == windowID,
                          window.firstResponder is NSText
                    else { return event }
                    vmView.keyUp(with: event)
                    return event
                }
            }
        }

        if serviceRoot == nil {
        // Network refresh bridge (vsock port 5703) — always attached so the
        // guest agent has something to connect to. Registered with the host
        // NWPathMonitor watcher only in bridged mode, where DHCP renewal on
        // host network changes actually matters (NAT mode is handled by vmnet).
        if let dev = linkSocketDevice {
            let bridge = MainActor.assumeIsolated { NetworkRefreshBridge(socketDevice: dev) }
            self.networkRefreshBridge = bridge
            if warmVM.bootedNetworkMode != "nat" {
                MainActor.assumeIsolated {
                    HostNetworkWatcher.shared.register(bridge)
                }
            }
        }

        // Set up shell bridge for debug command execution (BROMURE_DEBUG_CLAUDE only).
        if config.enableAutomation,
           ProcessInfo.processInfo.environment["BROMURE_DEBUG_CLAUDE"] != nil,
           let dev = linkSocketDevice {
            let bridge = MainActor.assumeIsolated { ShellBridge(socketDevice: dev) }
            self.shellBridge = bridge
        }

        // On a managed profile, any non-disabled traceLevel means cloud
        // trace: the session streams to the org's analytics endpoint, can't
        // be stopped, and never writes to disk. The manifest's traceLevel
        // is the only knob — there's no separate `cloudTrace` block.
        let managed = profile.flatMap { ManagedProfileStore.shared.profile(id: $0.id) }
        let managedTraceLevel = (managed == nil) ? .disabled : (profile?.settings.traceLevel ?? .disabled)
        let enforced = managedTraceLevel != .disabled
        let cloudPolicy: CloudTracePolicy = enforced
            ? CloudTracePolicy(
                enabled: true,
                endpoint: CloudTracePolicy.defaultEndpoint,
                level: managedTraceLevel.cloudLevel,
            )
            : .disabled
        self.cloudTraceEnforced = enforced

        // Set up trace bridge for HTTP trace capture.
        if (config.traceLevel != .disabled || enforced), let dev = linkSocketDevice {
            // Enforced tracing always starts recording; user-tracing respects
            // the per-profile auto-start preference.
            let autoStart = enforced || (profile?.settings.traceAutoStart ?? true)
            let bridge = MainActor.assumeIsolated {
                // Enforced recording is upload-only: keep events in memory so
                // they can flow to the cloud uploader without ever touching
                // disk. No local SQLite file, no WAL, no shm.
                let b = TraceBridge(socketDevice: dev, inMemory: enforced)
                if !autoStart { b.isRecording = false }
                return b
            }
            self.traceBridge = bridge

            // Wire the cloud uploader before anything has a chance to publish.
            // We install a compound onNewEvent handler so the existing trace
            // viewer (which reads from `store` directly) keeps working and
            // the uploader gets the same event stream.
            if enforced,
               let mp = managed,
               let identity = InstallIdentityStore.load(installId: mp.installId) {
                let ctx = CloudTraceUploader.SessionContext(
                    sessionId: UUID().uuidString,
                    profileId: mp.id,
                    installId: mp.installId,
                    orgSlug: mp.orgSlug,
                    userEmail: identity.userEmail,
                )
                if let uploader = CloudTraceUploader(ctx: ctx, policy: cloudPolicy) {
                    self.cloudTraceUploader = uploader
                    MainActor.assumeIsolated {
                        let existing = bridge.onNewEvent
                        bridge.onNewEvent = { event in
                            existing?(event)
                            uploader.ingest(event)
                        }
                    }
                }
            }

            // Record/pause button — uses a composed image with a red dot when recording
            let recording = autoStart
            let recordBtn = NSButton(
                image: Self.traceButtonImage(recording: recording),
                target: nil,
                action: #selector(GUIAppDelegate.toggleTraceRecordingAction(_:))
            )
            recordBtn.bezelStyle = NSButton.BezelStyle.recessed
            recordBtn.contentTintColor = enforced ? .systemRed
                : (recording ? .systemRed : .secondaryLabelColor)
            if enforced {
                recordBtn.isEnabled = false
                recordBtn.toolTip = String(
                    format: NSLocalizedString(
                        "Recording is enforced by your organization (%@).",
                        comment: "Tooltip on disabled trace toggle when cloud trace is policy-enforced",
                    ),
                    managed?.orgSlug ?? "",
                )
            } else {
                recordBtn.toolTip = recording
                    ? NSLocalizedString("Recording \u{2014} click to pause",
                                        comment: "Trace record button tooltip, recording")
                    : NSLocalizedString("Paused \u{2014} click to start recording",
                                        comment: "Trace record button tooltip, paused")
            }
            self.traceRecordButton = recordBtn

            let recordAccessory = NSTitlebarAccessoryViewController()
            recordAccessory.view = recordBtn
            recordAccessory.layoutAttribute = .trailing
            window.addTitlebarAccessoryViewController(recordAccessory)

            // Policy banner (leading titlebar accessory): persistent, visible,
            // explicit about who the data is going to. Only shown when cloud
            // trace is enforced — not for opt-in local tracing.
            if enforced, let mp = managed {
                let banner = Self.makeManagedRecordingBanner(orgSlug: mp.orgSlug)
                let accessory = NSTitlebarAccessoryViewController()
                accessory.view = banner
                accessory.layoutAttribute = .leading
                window.addTitlebarAccessoryViewController(accessory)
                self.managedRecordingBanner = accessory
            }

            // View trace button — opt-in local tracing only. Policy-enforced
            // recording hides the viewer entirely (no graph, no export): the
            // data belongs to the org, not the user, and mustn't surface in
            // the session window.
            if !enforced {
                let viewBtn = NSButton(
                    image: NSImage(systemSymbolName: "waveform.path.ecg", accessibilityDescription: "Session Recording")!,
                    target: nil,
                    action: #selector(GUIAppDelegate.showTraceAction(_:))
                )
                viewBtn.bezelStyle = NSButton.BezelStyle.recessed
                viewBtn.toolTip = NSLocalizedString("View trace",
                                                    comment: "Trace viewer button tooltip")
                let viewAccessory = NSTitlebarAccessoryViewController()
                viewAccessory.view = viewBtn
                viewAccessory.layoutAttribute = .trailing
                window.addTitlebarAccessoryViewController(viewAccessory)
            }
        }

        // Set up keyboard bridge for dynamic layout matching.
        if config.matchKeyboardLayout, let dev = linkSocketDevice {
            self.keyboardBridge = MainActor.assumeIsolated { KeyboardBridge(socketDevice: dev) }
        }

        }

        // Set up CJK input bridge for native macOS IME composition.
        if let dev = linkSocketDevice, let vmView = self.vmView {
            let bridge = MainActor.assumeIsolated { CJKInputBridge(socketDevice: dev) }
            MainActor.assumeIsolated { bridge.install(in: window, vmView: vmView) }
            self.cjkInputBridge = bridge
        }

        // Pinch-to-zoom: forward trackpad magnify gestures to Chromium as
        // synthetic Ctrl+wheel events (VZ's USB pointing device drops them).
        if let dev = linkSocketDevice {
            let bridge = MainActor.assumeIsolated { GestureBridge(socketDevice: dev) }
            self.gestureBridge = bridge
            MainActor.assumeIsolated {
                dropTarget.onMagnify = { [weak bridge] delta, guestX, guestY in
                    bridge?.sendPinchZoom(magnification: delta, guestX: guestX, guestY: guestY)
                }
            }
        }

        if warmVM.graphicsSession != nil, let dev = linkSocketDevice {
            MainActor.assumeIsolated {
                let bridge = serviceRoot?.pointerBridge ?? GuestPointerBridge(socketDevice: dev)
                self.pointerBridge = bridge
                vmView.pointerBridge = bridge
                self.window.acceptsMouseMovedEvents = true
            }
        }

        // Precision scrolling: stream the trackpad's pixel-precise deltas
        // (momentum included) to the guest's uinput scroll agent as
        // high-resolution wheel events, instead of letting VZ quantize
        // every gesture to whole USB wheel clicks. The view falls back to
        // the USB path until the agent connects — base images without the
        // agent simply never connect and keep today's behaviour.
        // Kill switch: defaults write io.bromure.app vm.precisionScroll -bool NO
        if let dev = linkSocketDevice,
           UserDefaults.standard.object(forKey: "vm.precisionScroll") as? Bool ?? true {
            let bridge = MainActor.assumeIsolated { PrecisionScrollBridge(socketDevice: dev, targetScoped: (warmVM.graphicsSession?.outputCapacity ?? 1) > 1) }
            self.scrollBridge = bridge
            MainActor.assumeIsolated {
                vmView.scrollBridge = bridge
                // Direct transport: one DevTools socket into Chromium,
                // addressed by the active tab's target id.
                if let cdp = self.cdpBridge {
                    let injector = CDPWheelInjector(bridge: cdp)
                    injector.start()
                    bridge.injector = injector
                }
                bridge.activeTargetId = { [weak self] in self?.nativeTabBar?.model.activeTab?.id }
                // CDP wheel events are positioned in the page viewport:
                // the view's framebuffer rows above it hold Chromium's
                // hidden tab strip + omnibox in native-chrome mode.
                vmView.viewportInsetPixels = config.nativeChromeInset
                bridge.defaultPoint = { [weak vmView] in
                    guard let vmView else { return (x: 400, y: 300) }
                    return vmView.guestViewportPoint(
                        NSPoint(x: vmView.bounds.midX,
                                y: vmView.bounds.midY - CGFloat(config.nativeChromeInset) / 2
                                    / max(vmView.window?.backingScaleFactor ?? 2, 1)))
                }
            }
        }

        // Auto-suspend on idle — whether idle actually triggers a suspend is
        // decided by the user's Energy Mode setting, read live each tick so
        // the user can flip modes in Settings without restarting sessions.
        if serviceRoot == nil {
        self.autoSuspend = MainActor.assumeIsolated {
            VMAutoSuspend(
                vm: warmVM.vm,
                window: window,
                networkFilter: warmVM.networkFilter,
                isMicrophoneEnabled: config.enableMicrophone,
                modeProvider: {
                    EnergyMode(storageValue: UserDefaults.standard.string(forKey: "vm.energyMode") ?? "")
                }
            )
        }
        // A paused VM's wall clock stands still too (issue #64): catch the
        // guest up when an idle suspend ends.
        MainActor.assumeIsolated {
            self.autoSuspend?.onStateChanged = { [weak self] suspended in
                guard !suspended else { return }
                MainActor.assumeIsolated { self?.networkRefreshBridge?.syncClock() }
            }
        }

        }

        let helper = SessionDelegateHelper(session: self)
        self.delegateHelper = helper
        if serviceRoot == nil { warmVM.vm.delegate = helper }
        window.delegate = helper
    }

    /// Diagnostic: drives the tab bar's real tear-off tracking with
    /// synthetic events (press the tab, drag it out of the bar, then
    /// release or press Escape).
    /// Diagnostic: the text in this window's address field.
    @MainActor var addressFieldText: String? { nativeTabBar?.model.pendingAddress }

    /// - Parameter draft: an unsubmitted address left in the tab before the
    ///   drag; the detached window must still show it.
    @MainActor func checkLiquidTabDrag(title: String, cancel: Bool = false,
                                       draft: String? = nil) async throws -> String {
        print("[Liquid check] enabled=\(nativeTabBar?.model.liquidTabsEnabled ?? false) tabs=\(nativeTabBar?.model.tabs.map { $0.title } ?? [])")
        let deadline = ProcessInfo.processInfo.systemUptime + 15
        while nativeTabBar?.model.liquidTabsEnabled != true ||
              nativeTabBar?.model.tabs.contains(where: { $0.title == title }) != true {
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                throw NSError(domain: "BromureLiquidTabs", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "Liquid tab fixture did not become ready"])
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard let model = nativeTabBar?.model,
              let tab = model.tabs.first(where: { $0.title == title }) else {
            throw NSError(domain: "BromureLiquidTabs", code: 2)
        }
        let target = tab.id
        if let draft {
            if tab.active {
                model.editingAddress = true
                model.pendingAddress = draft
            } else if let previous = model.activeTab?.id {
                // Typed while it was selected, then another tab selected:
                // the draft is stashed for it.
                model.markActiveLocally(target)
                model.pendingAddress = draft
                model.markActiveLocally(previous)
            }
            guard model.addressDraft(for: target) == draft else {
                throw NSError(domain: "BromureLiquidTabs", code: 6,
                              userInfo: [NSLocalizedDescriptionKey: "Draft fixture not set"])
            }
        }
        // An inactive tab is pressed on its pill's drag handle, the active
        // one on its address field (where the pill's tear-off starts).
        func find(_ view: NSView) -> NSView? {
            if let handle = view as? TabDragHandleView, handle.tabID == target { return handle }
            for child in view.subviews { if let found = find(child) { return found } }
            return nil
        }
        window.makeKeyAndOrderFront(nil)
        window.displayIfNeeded()
        let pressed: NSView? = tab.active ? model.addressField : window.contentView?.superview.flatMap(find)
        guard let view = pressed, view.window === window else {
            throw NSError(domain: "BromureLiquidTabs", code: 3)
        }
        let start = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        let end = NSPoint(x: start.x + 20, y: start.y - 180)
        func event(_ type: NSEvent.EventType, _ point: NSPoint) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                               context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        // The tracking loop reads the queued events, as with a real mouse.
        window.postEvent(event(.leftMouseDragged, end), atStart: false)
        if cancel {
            window.postEvent(NSEvent.keyEvent(with: .keyDown, location: end, modifierFlags: [],
                                              timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                              context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                              isARepeat: false, keyCode: 53)!, atStart: false)
        }
        window.postEvent(event(.leftMouseUp, end), atStart: false)
        view.mouseDown(with: event(.leftMouseDown, start))
        return target
    }

    /// Diagnostic: real clicks (dispatched through the window, so hit
    /// testing is exercised) on the current tab's address field. One click
    /// must leave it unedited; a second click must start editing.
    @MainActor func checkLiquidClicks(title: String) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 15
        while nativeTabBar?.model.liquidTabsEnabled != true ||
              (nativeTabBar?.model.tabs.count ?? 0) < 2 || nativeTabBar?.model.activeTab == nil ||
              nativeTabBar?.model.tabs.contains(where: { $0.title == title }) != true ||
              nativeTabBar?.model.addressField?.window == nil {
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                throw NSError(domain: "BromureLiquidTabs", code: 4, userInfo: [NSLocalizedDescriptionKey:
                    "Click fixture not ready: active=\(nativeTabBar?.model.activeTab?.title ?? "nil")"])
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard let model = nativeTabBar?.model, let field = model.addressField, let fieldWindow = field.window else {
            throw NSError(domain: "BromureLiquidTabs", code: 5)
        }
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(300))
        let point = field.convert(NSPoint(x: field.bounds.midX, y: field.bounds.midY), to: nil)
        func click() async throws {
            func event(_ type: NSEvent.EventType) -> NSEvent {
                NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                   timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: fieldWindow.windowNumber,
                                   context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            }
            // Through the app's event queue, like a real click (the run loop
            // dispatches it and sets NSApp.currentEvent).
            NSApp.postEvent(event(.leftMouseDown), atStart: false)
            NSApp.postEvent(event(.leftMouseUp), atStart: false)
            try await Task.sleep(for: .milliseconds(400))
        }
        let hit = fieldWindow.contentView?.superview?.hitTest(fieldWindow.contentView!.superview!.convert(point, from: nil))
        print("[Liquid click] field=\(type(of: field)) hit=\(hit.map { String(describing: type(of: $0)) } ?? "nil") editingBefore=\(field.currentEditor() != nil) armed=\(model.armedTabID ?? "nil")")
        try await click()
        let afterOne = field.currentEditor() != nil
        print("[Liquid click] after one click: editing=\(afterOne) armed=\(model.armedTabID ?? "nil")")
        try await Task.sleep(for: .milliseconds(600))
        // The page view holds the keyboard, as after clicking in the page:
        // the editing click must still take focus away from it.
        window.makeFirstResponder(vmView)
        try await click()
        let editor = model.addressField?.currentEditor() as? NSTextView
        let afterTwo = editor != nil && fieldWindow.firstResponder === editor
        let selectedAll = editor.map { $0.selectedRange().length == ($0.string as NSString).length } ?? false
        print("[Liquid click] after second click: editing=\(afterTwo) selectedAll=\(selectedAll)")
        // Leaving the field ends editing (the same model change a submitted
        // address makes): the tab is no longer armed, so the next single
        // click selects again instead of editing.
        _ = fieldWindow.makeFirstResponder(nil)
        try await Task.sleep(for: .milliseconds(300))
        print("[Liquid click] after leaving: editing=\(model.editingAddress) armed=\(model.armedTabID ?? "nil") editor=\(model.addressField?.currentEditor() != nil)")
        let disarmed = model.armedTabID == nil && !model.editingAddress
        try await Task.sleep(for: .milliseconds(600))
        try await click()
        let afterThree = model.addressField?.currentEditor() != nil
        print("[Liquid click] after leaving and one more click: disarmed=\(disarmed) editing=\(afterThree)")
        print(!afterOne && afterTwo && selectedAll && disarmed && !afterThree ? "BROMURE_LIQUID_CLICK_PASS"
              : "BROMURE_LIQUID_CLICK_FAIL one=\(afterOne) two=\(afterTwo) selectedAll=\(selectedAll) disarmed=\(disarmed) three=\(afterThree)")
        // Leave the field so the detach check starts from a clean state.
        window.makeFirstResponder(vmView)
        model.armedTabID = nil
    }

    @MainActor func hasDetachedTab(_ target: String, from source: BrowserSession) -> Bool {
        sharedOwner === source.sharedOwner && warmVM?.vm === source.warmVM?.vm &&
        sharedWindowID != source.sharedWindowID && nativeTabBar?.model.tabs.contains(where: { $0.id == target }) == true &&
        source.nativeTabBar?.model.tabs.contains(where: { $0.id == target }) == false && graphicsPresentedFrameCount > 0
    }

    @MainActor func createSharedWindow() { sharedOwner?.createWindow() }

    @MainActor var graphicsPresentedFrameCount: Int {
        (vmView as? PrecisionScrollVMView)?.gpuFrameView?.presentedFrameCount ?? 0
    }

    /// `restoringSession`: Chromium was started with --restore-last-session,
    /// so it may reopen more than one window.
    @MainActor func startSharedWindows(restoringSession: Bool = false,
                                       onWindowCreated: @escaping (BrowserSession) -> Void) throws {
        guard let warm = warmVM, (warm.graphicsSession?.outputCapacity ?? 1) > 1,
              let socket = warm.vm.socketDevices.first as? VZVirtioSocketDevice else {
            throw NSError(domain: "BromureSharedWindows", code: 9)
        }
        let owner = SharedBrowserVMOwner(root: self, warm: warm, socket: socket)
        owner.restoringSession = restoringSession
        owner.onWindowCreated = onWindowCreated
        owner.begin()
    }

    /// Run a native-chrome browser shortcut (⌘T/⌘W/⌘L/⌘R/⌘P/⌘[/⌘]). Called
    /// from two paths that are mutually exclusive by focus:
    ///   • the host key monitor, when the macOS side (e.g. the URL bar) has
    ///     focus and the chord reaches AppKit;
    ///   • TabBridge.onShortcut, when the VM has keyboard focus — Openbox in
    ///     the guest grabs the chord (so Chromium never acts on it) and bounces
    ///     it back over vsock. This is the only reliable way to own the chord
    ///     while the guest holds the keyboard: the VZ view forwards captured
    ///     keys to the guest before our monitor / performKeyEquivalent can
    ///     swallow them.
    /// Keeping both paths on this one method means the finicky ⌘T focus-grab
    /// logic can't drift between them.
    /// Re-render the tab-bar profile chip (roster or open-window set
    /// changed). Also refreshes the name / colour in case the profile
    /// itself was edited.
    @MainActor func refreshProfileChip() {
        guard let model = nativeTabBar?.model, let profile else { return }
        if let delegate = NSApp.delegate as? GUIAppDelegate,
           let fresh = delegate.state.profileManager.profile(withID: profile.id) {
            model.profileName = fresh.name
            model.profileColor = fresh.color
        }
        model.profileVersion &+= 1
    }

    @MainActor
    func performNativeChromeShortcut(_ key: String) {
        // ⌘H bounced from the guest (Openbox grabs Ctrl+H so Chromium never
        // opens its History page). Hide Bromure, matching macOS ⌘H — same
        // outcome as the host key monitor's plain-⌘H path for when a macOS
        // window, not the VM, holds focus. Needs no tab state, so handle it
        // before the guard. Deferred a runloop tick (a direct hide from key
        // processing races and loses).
        if key == "h" {
            DispatchQueue.main.async { NSApp.hide(nil) }
            return
        }
        if key == "history" {
            navigateActiveTab(to: "chrome://history/")
            return
        }
        // Guest Openbox grabs these before Chromium consumes them. Dispatch
        // the actual menu equivalent so validation and app action semantics
        // stay identical to shortcuts typed into the native address field.
        if let chord = Self.nativeMenuShortcutChords[key] {
            guard !closing else { return }
            window.makeKeyAndOrderFront(nil)
            if let event = NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: chord.modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil,
                characters: chord.character, charactersIgnoringModifiers: chord.character,
                isARepeat: false, keyCode: 0) {
                _ = NSApp.mainMenu?.performKeyEquivalent(with: event)
            }
            return
        }
        guard let bridge = tabBridge, let tabModel = nativeTabBar?.model else { return }
        switch key {
        case "t":
            // Resign vmView and have it decline first responder so the new
            // tab's address field wins the focus race; forceFocusURLField then
            // settles focus on it. (Same as the ⌘T monitor path.)
            (vmView as? PrecisionScrollVMView)?.declinesFirstResponder = true
            window.makeFirstResponder(nil)
            bridge.newTab(url: "about:blank")
            tabModel.pendingFocusOnActiveChange = true
            Self.forceFocusURLField(window: window, model: tabModel)
        case "l":
            if let field = tabModel.addressField,
               let editor = field.currentEditor() as? NSTextView,
               field.window?.firstResponder === editor {
                editor.selectAll(nil)
            } else {
                (vmView as? PrecisionScrollVMView)?.declinesFirstResponder = true
                window.makeFirstResponder(nil)
                Self.forceFocusURLField(window: window, model: tabModel)
            }
        case "r":
            if let id = tabModel.activeTab?.id { bridge.reload(id: id) }
        case "[":
            if let id = tabModel.activeTab?.id { bridge.back(id: id) }
        case "]":
            if let id = tabModel.activeTab?.id { bridge.forward(id: id) }
        case "{", "}":
            // ⇧⌘[ / ⇧⌘] → previous / next tab (Safari convention), wrapping
            // around the ends like ⌘1–9 jumps. "{" = previous, "}" = next.
            let tabs = tabModel.tabs
            guard tabs.count > 1,
                  let activeId = tabModel.activeTab?.id,
                  let cur = tabs.firstIndex(where: { $0.id == activeId }) else { break }
            let delta = (key == "{") ? -1 : 1
            let target = tabs[(cur + delta + tabs.count) % tabs.count]
            tabModel.markActiveLocally(target.id)
            bridge.activate(id: target.id)
        case "w":
            if tabModel.tabs.count > 1 { bridge.closeActive() } else { window.performClose(nil) }
        case "p":
            printActiveTab()
        default:
            break
        }
    }

    /// Open Chromium's bookmark manager (⌥⌘B / menu) by navigating the
    /// active tab to chrome://bookmarks — the host owns the chord in
    /// native-tabs mode, so there's no in-guest accelerator to lean on.
    @MainActor
    func openBookmarksManager() {
        navigateActiveTab(to: "chrome://bookmarks/")
    }

    /// Point the active tab (or the first tab, if the active flag is lagging)
    /// at `url`. Used by the Bookmarks menu items and the bookmark manager.
    @MainActor
    func navigateActiveTab(to url: String) {
        guard let bridge = tabBridge,
              let id = nativeTabBar?.model.activeTab?.id
                        ?? nativeTabBar?.model.tabs.first?.id else { return }
        bridge.navigate(id: id, url: url)
    }

    /// Last bookmark tree mirrored from the guest, used to paint the menu
    /// instantly on open while a fresh copy is fetched in the background.
    var cachedBookmarkTree: TabBridge.BookmarkTree?

    /// Pull the current bookmark tree from the guest's tab-agent.
    @MainActor
    func loadBookmarks() async -> TabBridge.BookmarkTree? {
        await tabBridge?.fetchBookmarks()
    }

    /// Last session-history lists mirrored from the guest, for instant paint.
    var cachedHistory: TabBridge.HistoryLists?

    /// Pull the current session history from the guest's tab-agent.
    @MainActor
    func loadHistory() async -> TabBridge.HistoryLists? {
        await tabBridge?.fetchHistory()
    }

    /// Whether ⌘P / File ▸ Print should be available for this session: the
    /// profile must allow printing and the native-tabs bridge must be live
    /// (printing rides on the tab-agent's CDP connection).
    @MainActor
    var canPrint: Bool {
        (profile?.settings.allowPrinting ?? false) && tabBridge != nil
    }

    /// Render the active tab to PDF in the guest and hand it to macOS's
    /// print pipeline. No-ops when the profile disallows printing — which
    /// also keeps Chromium's own (invisible, hidden-chrome) print dialog
    /// suppressed. The PDF bytes never touch disk on host or guest.
    @MainActor
    func printActiveTab() {
        guard canPrint, let bridge = tabBridge else {
            NSLog("[Bromure print] aborting: canPrint=\(canPrint) hasBridge=\(tabBridge != nil)")
            return
        }
        // The host's per-tab `active` flag is fed by a 400 ms poll and can
        // lag a spontaneous focus change, so fall back to the first tab
        // rather than silently no-op when nothing reads as active.
        guard let id = nativeTabBar?.model.activeTab?.id
                ?? nativeTabBar?.model.tabs.first?.id else {
            NSLog("[Bromure print] aborting: no tab to print (count=\(nativeTabBar?.model.tabs.count ?? -1))")
            return
        }
        NSLog("[Bromure print] requesting PDF for tab \(id)")
        Task { @MainActor [weak bridge] in
            guard let bridge else { return }
            let pdf = await bridge.printTab(id: id)
            NSLog("[Bromure print] guest returned \(pdf?.count ?? -1) bytes")
            guard let pdf, !pdf.isEmpty else {
                Self.showPrintError(NSLocalizedString(
                    "Couldn't get the page from the browser to print.", comment: ""))
                return
            }
            Self.runPrintOperation(pdf: pdf)
        }
    }

    /// Surface a print failure to the user instead of failing silently.
    @MainActor
    static func showPrintError(_ message: String) {
        NSLog("[Bromure print] error: \(message)")
        let alert = NSAlert()
        alert.messageText = NSLocalizedString("Print failed", comment: "")
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.runModal()
    }

    /// Hand the given PDF bytes to macOS's print system. Loads them into
    /// `PDFDocument` and runs the standard print operation (which presents
    /// the system print panel). PDF data stays in RAM — never written to
    /// disk on the host.
    @MainActor
    static func runPrintOperation(pdf: Data) {
        guard let doc = PDFDocument(data: pdf) else {
            showPrintError(NSLocalizedString(
                "The page data couldn't be opened for printing.", comment: ""))
            return
        }
        let info = NSPrintInfo.shared
        info.horizontalPagination = .automatic
        info.verticalPagination = .automatic
        guard let op = doc.printOperation(
            for: info,
            scalingMode: .pageScaleNone,
            autoRotate: true
        ) else {
            showPrintError(NSLocalizedString(
                "Couldn't start the print operation.", comment: ""))
            return
        }
        op.showsPrintPanel = true
        op.showsProgressPanel = true
        // Anchor the print panel to the key window so it can't open as a
        // detached/background sheet (which can read as "nothing happened").
        NSLog("[Bromure print] presenting print panel")
        if let keyWindow = NSApp.keyWindow {
            op.runModal(for: keyWindow, delegate: nil, didRun: nil, contextInfo: nil)
        } else {
            op.run()
        }
    }

    /// Aggressively force the URL field to remain first responder for the
    /// next `deadline` seconds. The AddressField-side retry in
    /// `makeNSView` handles the common case, but VZVirtualMachineView is
    /// sometimes "sticky" — it refuses to resign immediately, or AppKit's
    /// default-responder logic re-installs it once we resign — and a
    /// single retry path isn't enough. This polls every 50 ms and, if any
    /// other view holds the responder, force-resigns it and re-claims the
    /// field. Stops once focus is on the field, or after `deadline`.
    @MainActor
    static func forceFocusURLField(
        window: NSWindow?,
        model: NativeTabBarModel? = nil,
        deadline: TimeInterval = 1.0
    ) {
        let endTime = CFAbsoluteTimeGetCurrent() + deadline
        func tick() {
            if CFAbsoluteTimeGetCurrent() > endTime { return }
            // Prefer the model's direct field reference; fall back to a
            // hierarchy search. The field's OWN window matters: in
            // fullscreen AppKit hosts the toolbar in a separate
            // NSToolbarFullScreenWindow, so the session window can't make
            // the field first responder at all.
            guard let field = model?.addressField
                    ?? window.flatMap({ Self.addressField(in: $0) }),
                  let fieldWindow = field.window
            else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { tick() }
                return
            }
            // When an NSTextField is focused, the window's firstResponder
            // is its FIELD EDITOR (a shared NSTextView), never the field
            // itself. Comparing against `field` alone reads "unfocused"
            // every tick, so the loop would resign + reclaim focus every
            // 50 ms — each round ends the user's editing session (reverting
            // their typed text) and re-runs select-all, fighting their
            // typing and selection for the whole deadline window.
            let editor = field.currentEditor()
            let focused = fieldWindow.firstResponder === field
                || (editor != nil && fieldWindow.firstResponder === editor)
            if !focused {
                _ = fieldWindow.makeFirstResponder(nil)
                if fieldWindow.makeFirstResponder(field) {
                    // makeFirstResponder can report success without the
                    // field editor actually engaging for typing (toolbar-
                    // hosted fields in a zero-width hosting view). selectText
                    // forces the editor and selects the URL so the user can
                    // type immediately after ⌘T / ⌘L.
                    field.selectText(nil)
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { tick() }
                    return
                }
            }
            // Re-check on the next tick — vmView's NSTrackingArea or some
            // other AppKit auto-responder logic can yank focus back. Keep
            // polling until we time out.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { tick() }
        }
        tick()
    }

    /// Fallback hierarchy search for the native-tabs address field, used
    /// only when the model's direct reference isn't available. The field
    /// lives in an NSToolbarItem, which AppKit mounts in the titlebar
    /// container — a SIBLING of `contentView` — so the search starts at
    /// the window's root view. Known to miss in fullscreen, where the
    /// toolbar moves to its own window; the direct reference covers that.
    @MainActor
    static func addressField(in window: NSWindow) -> NSTextField? {
        guard let root = window.contentView?.superview ?? window.contentView else {
            return nil
        }
        return findFirstField(root)
    }

    /// Tokens shared with the native-tabs Openbox shortcut relay.
    static let nativeMenuShortcutChords: [String: (character: String, modifiers: NSEvent.ModifierFlags)] = [
        "n": ("n", [.command]),
        "private-window": ("n", [.command, .shift]),
        "o": ("o", [.command]),
        "app-settings": (",", [.command]),
        "minimize": ("m", [.command]),
        "hide-others": ("h", [.command, .option]),
        "quit": ("q", [.command]),
        "bookmarks-manager": ("b", [.command, .option]),
    ]

    /// Keys (with ⌘) that the native-chrome local monitor handles host-side.
    /// Must stay in sync with the switch statement in the monitor handler.
    /// ⌘W is here so we can close the active tab first and only close the
    /// window when there's a single tab left.
    /// "h" is here for all three flavours — ⌘H (Hide Bromure), ⌥⌘H (Hide
    /// Others), ⇧⌘H (guest History page) — because VZVirtualMachineView's
    /// performKeyEquivalent claims ⌘+letter chords before AppKit walks the
    /// main menu, so we dispatch hide / navigate ourselves. See the
    /// monitor's routing.
    /// ⌘P is deliberately NOT here: it falls through to the monitor's
    /// "offer to the main menu" path, which fires the File ▸ Print item
    /// (macOS print pipeline) and then swallows the event so Chromium's own
    /// hidden print dialog never opens.
    /// "{" / "}" are ⇧⌘[ / ⇧⌘] (previous / next tab): Shift folds into the
    /// character, so `charactersIgnoringModifiers` reports the brace, not
    /// the bracket — we match the brace directly.
    static let nativeChromeShortcutKeys: Set<String> = [
        "t", "w", "l", "r", "h", "[", "]", "{", "}",
        "1", "2", "3", "4", "5", "6", "7", "8", "9",
    ]

    /// ⌘ chords passed through to the guest (which sees them as Ctrl+…
    /// after the Cmd/Ctrl swap): in-page editing and page zoom. Every
    /// ⌘ chord that is neither here nor in ``nativeChromeShortcutKeys``
    /// (nor ⌘P) is swallowed by the monitor before it reaches the VM, so
    /// stray browser shortcuts (⌘S, ⌘J, …) can't trigger Chromium UI
    /// that renders invisibly in the clipped-off chrome region. ⌘F/⌘G
    /// (find-in-page / find-next) overlay the page content, not the
    /// clipped chrome, so they're forwarded.
    static let nativeChromeGuestEditingKeys: Set<String> = [
        "c", "v", "x", "a", "z",   // copy / paste / cut / select-all / undo (⇧⌘Z = redo)
        "=", "-", "+", "0",        // zoom in / out / reset
        "f", "g",                  // find-in-page / find-next (⇧⌘G = find-previous)
    ]

    /// Turn whatever the user typed in the native address bar into a URL
    /// Chromium can load. Non-URL input becomes a Google search, matching
    /// Chromium's default omnibox fallback.
    static func normalizeNavigation(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "about:blank" }
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://")
            || trimmed.hasPrefix("about:") || trimmed.hasPrefix("chrome:")
            || trimmed.hasPrefix("file:") || trimmed.hasPrefix("data:") {
            return trimmed
        }
        // `example.com/foo` — needs a scheme before Chromium will navigate.
        // Heuristic: contains a dot, no spaces → treat as URL.
        if !trimmed.contains(" ") && trimmed.contains(".") {
            return "https://" + trimmed
        }
        let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? trimmed
        return "https://www.google.com/search?q=" + encoded
    }

    /// Update the VPN titlebar button to reflect the current WARP state.
    private func updateWarpButton(state: WarpState) {
        guard let button = warpButton else { return }
        switch state {
        case .connected:
            stopWarpPulse()
            button.image = NSImage(systemSymbolName: "powerplug.fill", accessibilityDescription: "VPN Connected")
            button.contentTintColor = .systemGreen
            button.alphaValue = 1.0
            button.toolTip = "VPN: Connected — click to disconnect"
        case .connecting:
            button.image = NSImage(systemSymbolName: "powerplug.fill", accessibilityDescription: "VPN Connecting")
            button.contentTintColor = .systemOrange
            startWarpPulse()
            button.toolTip = "VPN: Connecting\u{2026}"
        case .disconnected:
            stopWarpPulse()
            button.image = NSImage(systemSymbolName: "powerplug", accessibilityDescription: "VPN Disconnected")
            button.contentTintColor = .secondaryLabelColor
            button.alphaValue = 1.0
            button.toolTip = "VPN: Disconnected — click to connect"
        case .notInstalled:
            stopWarpPulse()
            button.image = NSImage(systemSymbolName: "powerplug", accessibilityDescription: "VPN Not Available")
            button.contentTintColor = .systemRed
            button.alphaValue = 1.0
            button.toolTip = "VPN: WARP not installed in this VM"
            button.isEnabled = false
        case .error(let msg):
            stopWarpPulse()
            button.image = NSImage(systemSymbolName: "powerplug", accessibilityDescription: "VPN Error")
            button.contentTintColor = .systemOrange
            button.alphaValue = 1.0
            button.toolTip = "VPN Error: \(msg)"
            // Show an alert so the user notices the error
            if let window = button.window {
                let alert = NSAlert()
                alert.messageText = "VPN Connection Failed"
                alert.informativeText = msg
                alert.alertStyle = .warning
                alert.addButton(withTitle: "OK")
                alert.beginSheetModal(for: window)
            }
        case .unknown:
            stopWarpPulse()
            button.image = NSImage(systemSymbolName: "powerplug", accessibilityDescription: "VPN Status")
            button.contentTintColor = .secondaryLabelColor
            button.alphaValue = 1.0
            button.toolTip = "VPN: checking\u{2026}"
        }
    }

    private func startWarpPulse() {
        guard warpPulseTimer == nil else { return }
        warpPulseTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { [weak self] _ in
            guard let self, let button = self.warpButton else { return }
            DispatchQueue.main.async {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.5
                    button.animator().alphaValue = button.alphaValue > 0.5 ? 0.3 : 1.0
                }
            }
        }
    }

    private func stopWarpPulse() {
        warpPulseTimer?.invalidate()
        warpPulseTimer = nil
    }

    /// Called by the app delegate when the VPN button is clicked.
    func toggleWarp() {
        MainActor.assumeIsolated {
            warpBridge?.toggle()
            wireGuardBridge?.toggle()
            ikev2Bridge?.toggle()
            openVPNBridge?.toggle()
        }
    }

    /// Toggle trace recording on/off. No-op when cloud trace is enforced by
    /// managed policy — in that case the record button is disabled upstream
    /// too, but we guard here as well to stay safe against stray callers.
    func toggleTraceRecording() {
        MainActor.assumeIsolated {
            guard !cloudTraceEnforced, let bridge = traceBridge else { return }
            bridge.isRecording.toggle()
            // Update button appearance
            if let btn = traceRecordButton {
                btn.image = Self.traceButtonImage(recording: bridge.isRecording)
                btn.contentTintColor = bridge.isRecording ? .systemRed : .secondaryLabelColor
                btn.toolTip = bridge.isRecording
                    ? NSLocalizedString("Recording \u{2014} click to pause",
                                        comment: "Trace record button tooltip, recording")
                    : NSLocalizedString("Paused \u{2014} click to start recording",
                                        comment: "Trace record button tooltip, paused")
            }
        }
    }

    /// Whether trace is currently recording.
    var isTraceRecording: Bool {
        MainActor.assumeIsolated { traceBridge?.isRecording ?? false }
    }

    /// Build the leading-titlebar banner that advertises mandatory corporate
    /// recording. Red-tinted, persistent, and impossible to miss — that's the
    /// point. Click-through opens a popover explaining what's captured.
    private static func makeManagedRecordingBanner(orgSlug: String) -> NSView {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 28))
        let icon = NSImageView(image: NSImage(
            systemSymbolName: "eye.fill",
            accessibilityDescription: "Session is being recorded")!)
        icon.contentTintColor = .systemRed
        icon.imageScaling = .scaleProportionallyDown
        icon.translatesAutoresizingMaskIntoConstraints = false

        let label = NSTextField(labelWithString: String(
            format: NSLocalizedString("Recording — shared with %@",
                                      comment: "Titlebar banner text on managed recording sessions"),
            orgSlug,
        ))
        label.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        label.textColor = .systemRed
        label.translatesAutoresizingMaskIntoConstraints = false
        label.toolTip = NSLocalizedString(
            "Every request in this window is recorded and sent to your organization's infosec team. This is required by your administrator and cannot be turned off.",
            comment: "Titlebar banner tooltip explaining managed recording",
        )

        host.addSubview(icon)
        host.addSubview(label)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 8),
            icon.centerYAnchor.constraint(equalTo: host.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 14),
            icon.heightAnchor.constraint(equalToConstant: 14),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 4),
            label.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -8),
            label.centerYAnchor.constraint(equalTo: host.centerYAnchor),
        ])
        return host
    }

    /// Build the trace button image: the base symbol with a red recording dot overlay when active.
    private static func traceButtonImage(recording: Bool) -> NSImage {
        let symbolName = recording ? "record.circle.fill" : "record.circle"
        let base = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Toggle Recording")!
        guard recording else { return base }

        // Composite the base symbol with a small red dot in the top-right corner
        let size = NSSize(width: 18, height: 18)
        let composed = NSImage(size: size, flipped: false) { rect in
            base.draw(in: rect)
            let dotSize: CGFloat = 6
            let dotRect = NSRect(x: rect.maxX - dotSize - 1, y: rect.maxY - dotSize - 1,
                                 width: dotSize, height: dotSize)
            NSColor.systemRed.setFill()
            NSBezierPath(ovalIn: dotRect).fill()
            return true
        }
        composed.isTemplate = false
        return composed
    }

    /// Show the trace viewer window.
    func showTraceViewer() {
        MainActor.assumeIsolated {
            if let existing = traceWindow, existing.isVisible {
                existing.makeKeyAndOrderFront(nil)
                return
            }
            guard let traceBridge else { return }
            let name = profile?.name ?? "Session"
            let events = traceBridge.traceEvents
            let hostnames = traceBridge.store.distinctHostnames()

            let traceView = TraceView(
                events: events,
                sessionName: name,
                availableHostnames: hostnames,
                onExport: { [weak self] in self?.exportTrace(traceBridge.traceEvents) },
                onExportDB: { [weak self] in self?.exportTraceDB() },
                onClear: { [weak traceBridge] in traceBridge?.clearTrace() },
                onShowFlowGraph: { [weak traceBridge, weak self] in
                    guard let traceBridge else { return }
                    showFlowGraphWindow(
                        events: traceBridge.traceEvents,
                        sessionName: self?.profile?.name ?? "Session"
                    )
                }
            )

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
            win.isReleasedWhenClosed = false
            win.center()
            win.makeKeyAndOrderFront(nil)
            self.traceWindow = win

            // No live-update via onNewEvent — the trace viewer reads from
            // the SQLite store on demand. Updating the SwiftUI view on every
            // event causes use-after-free crashes when the window is closed
            // while events are still arriving.
            traceBridge.onNewEvent = nil
        }
    }

    private func exportTraceDB() {
        MainActor.assumeIsolated {
            guard let traceBridge else { return }
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.database]
            panel.nameFieldStringValue = "trace-\(profile?.name ?? "session").sqlite"
            panel.canCreateDirectories = true
            guard panel.runModal() == .OK, let url = panel.url else { return }
            try? traceBridge.store.exportDatabase(to: url)
        }
    }

    private func exportTrace(_ events: [TraceEvent]) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "trace-\(profile?.name ?? "session").json"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let data = try? JSONEncoder().encode(events) else { return }
        try? data.write(to: url)
    }

    /// Prompt to save trace data before closing the session.
    /// Returns true if the caller should proceed with closing.
    fileprivate func promptSaveTraceIfNeeded() -> Bool {
        MainActor.assumeIsolated {
            // Policy-enforced recording has no user-facing local save path —
            // the trace is shipped to the org, not to the user's disk.
            if cloudTraceEnforced { return true }
            guard let traceBridge, !traceBridge.traceEvents.isEmpty else { return true }
            let alert = NSAlert()
            alert.messageText = NSLocalizedString("Save session recording?", comment: "")
            alert.informativeText = String(format: NSLocalizedString("This session captured %lld HTTP requests. Save the recording before closing?", comment: ""), traceBridge.traceEvents.count)
            alert.alertStyle = .informational
            alert.addButton(withTitle: NSLocalizedString("Save\u{2026}", comment: ""))
            alert.addButton(withTitle: NSLocalizedString("Discard", comment: ""))
            alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
            let response = alert.runModal()
            if response == .alertFirstButtonReturn {
                exportTrace(traceBridge.traceEvents)
                return true
            } else if response == .alertSecondButtonReturn {
                return true
            }
            return false // Cancel
        }
    }

    /// Add or remove the camera effects titlebar button.
    private func setEffectsButtonVisible(_ visible: Bool) {
        if visible {
            guard effectsAccessory == nil else { return }
            let button = NSButton(
                image: NSImage(systemSymbolName: "sparkles", accessibilityDescription: "Camera Effects")!,
                target: nil,
                action: #selector(GUIAppDelegate.toggleWebcamEffectsAction(_:))
            )
            button.bezelStyle = NSButton.BezelStyle.recessed
            button.toolTip = "Camera Effects"
            let accessory = NSTitlebarAccessoryViewController()
            accessory.view = button
            accessory.layoutAttribute = .trailing
            window.addTitlebarAccessoryViewController(accessory)
            self.effectsAccessory = accessory
        } else {
            if let accessory = effectsAccessory {
                accessory.removeFromParent()
                self.effectsAccessory = nil
            }
        }
    }

    /// Show or bring forward the camera effects panel for this session.
    func showEffectsPanel() {
        // Reuse existing panel to avoid context leaks
        if let panel = effectsPanel {
            panel.makeKeyAndOrderFront(nil)
            return
        }

        let effectsView = LiveWebcamEffectsView(
            effects: webcamEffects,
            webcamDeviceID: webcamDeviceID,
            onEffectsChanged: { [weak self] newEffects in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.webcamEffects = newEffects
                    self.webcamBridge?.updateEffects(newEffects)
                }
            },
            onDismiss: { [weak self] in
                self?.effectsPanel?.orderOut(nil)
            }
        )

        let hostView = NSHostingView(rootView: effectsView)
        hostView.setFrameSize(NSSize(width: 620, height: 680))

        // Use NSWindow (not NSPanel with .utilityWindow) so that
        // NSOpenPanel from .fileImporter can present properly.
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 620, height: 680),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = "Camera Effects"
        win.contentView = hostView
        win.animationBehavior = .none
        win.level = .floating
        win.hidesOnDeactivate = false
        win.center()
        win.makeKeyAndOrderFront(nil)
        self.effectsPanel = win
    }

    private static func nsColor(for color: ProfileColor) -> NSColor {
        switch color {
        case .blue: return .systemBlue
        case .red: return .systemRed
        case .green: return .systemGreen
        case .orange: return .systemOrange
        case .purple: return .systemPurple
        case .pink: return .systemPink
        case .teal: return .systemTeal
        case .gray: return .systemGray
        }
    }

    /// Push a freshly-issued managed-profile mTLS bundle into the guest
    /// over the MTLSReloadBridge. No-op if the session has no bridge
    /// (pre-managed-profile code paths) or the guest agent hasn't
    /// dialed in yet.
    @MainActor func pushMTLSUpdate(certPem: String, keyPem: String, caPem: String) {
        mtlsReloadBridge?.push(certPem: certPem, keyPem: keyPem, caPem: caPem)
    }

    /// Navigate to a URL in the session's running browser.
    /// Launches the browser again with the URL — it finds the running
    /// instance via its singleton lock and opens the URL there in a new tab.
    /// The binary and --user-data-dir must match the running instance,
    /// otherwise the launch finds no lock and starts a separate browser.
    @MainActor func navigateTo(url: URL) {
        let urlString = url.absoluteString
        print("[URL] navigateTo: opening \(urlString)")

        // Take the binary and --user-data-dir xinitrc launched the browser
        // with from chrome-env (BROWSER_BIN, EXTRA_FLAGS): a Chrome or Brave
        // session runs google-chrome-stable / brave-browser, on a
        // non-default data dir even when the profile isn't persistent. Only
        // the data dir is passed on; the other flags would reach the running
        // browser with the URL.
        let innerCmd = ". /tmp/bromure/chrome-env; D=; for F in $EXTRA_FLAGS; do "
            + "case $F in --user-data-dir=*) D=$F;; esac; done; "
            + "DISPLAY=:0 ${BROWSER_BIN:-chromium-browser} $D " + shellEscape(urlString)
        let cmd = "su chrome -c \(shellEscape(innerCmd)) &"
        // The shell reads nothing while the VM is idle-suspended.
        (serviceRoot ?? self).autoSuspend?.resumeForAPIRequest()
        serialWrite(cmd)
    }

    /// Detach the VM view and disconnect window delegate.
    /// VZVirtualMachineView and NSWindow both require the real main dispatch queue.
    fileprivate func detachView() {
        guard vmView != nil else { return }
        let work = {
            self.vmView?.virtualMachine = nil
            self.window.contentView = NSView()
            self.window.delegate = nil
            self.vmView = nil
        }
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.sync { work() }
        }
    }

    /// Write a command to the VM's serial pipe. Returns false if the VM is
    /// already dead (pipe broken). Guards against the ObjC NSFileHandle exception
    /// that crashes when writing to a closed pipe.
    @discardableResult
    private func serialWrite(_ cmd: String) -> Bool {
        guard let vm = warmVM?.vm, vm.state == .running || vm.state == .paused,
              let input = warmVM?.serialInput.fileHandleForWriting else {
            print("[BrowserSession] serialWrite skipped — VM not running")
            return false
        }
        let fd = input.fileDescriptor
        let data = Array((cmd + "\n").utf8)
        let written = data.withUnsafeBufferPointer { buf -> Int in
            guard let base = buf.baseAddress else { return -1 }
            return Darwin.write(fd, base, buf.count)
        }
        if written < 0 {
            print("[BrowserSession] serialWrite failed — pipe broken")
            return false
        }
        return true
    }

    /// Debug-only root command execution via the hvc0 serial console
    /// (which auto-logs in as root). Fire-and-forget: output is not
    /// captured — redirect to a /tmp/bromure file and read it back via
    /// the shell agent. Exposed through the automation server's
    /// /sessions/{id}/serial endpoint, gated on BROMURE_DEBUG_CLAUDE.
    func debugSerialExec(_ cmd: String) -> Bool {
        serialWrite(cmd)
    }

    /// Flush a persistent profile's disk, then stop the VM, close its pipes and
    /// destroy its disk clone.
    @MainActor private func releaseVM() async {
        if let warm = warmVM, let profile, profile.isPersistent, warm.vm.state == .running,
           serialWrite(ProfileDisk.unmountCommand(profileID: profile.id)) {
            _ = await warm.serialWaiter.probe(for: ProfileDisk.unmountedMarker, timeout: 5)
        }
        // Disconnect the delegate so VZ doesn't call back into us
        warmVM?.vm.delegate = nil
        if let warm = warmVM, !(await VMPool.releaseResources(warm)) {
            print("[shared-window] VM cleanup remains owned until terminal state")
            return
        }
        warmVM = nil
    }

    /// Toggle the file transfer drawer visibility.
    func toggleDrawer() {
        guard let drawerHost, let splitView else { return }
        if drawerHost.isHidden {
            drawerHost.isHidden = false
            var frame = window.frame
            frame.size.width += 280
            window.setFrame(frame, display: true, animate: true)
        } else {
            drawerHost.isHidden = true
            var frame = window.frame
            frame.size.width -= 280
            window.setFrame(frame, display: true, animate: true)
        }
        splitView.adjustSubviews()
    }

    var isDrawerVisible: Bool {
        drawerHost?.isHidden == false
    }

    @MainActor private func installRendererStatus() {
        guard warmVM?.graphicsSession != nil else { return }
        let label = NSTextField(labelWithString: "GPU")
        label.font = .systemFont(ofSize: 11, weight: .medium)
        label.alignment = .center
        label.frame = NSRect(x: 0, y: 0, width: 100, height: 22)
        let accessory = NSTitlebarAccessoryViewController()
        let icon = NSImageView(frame: NSRect(x: 0, y: 0, width: 22, height: 22))
        icon.image = MetalRendererBadge.image()
        icon.setAccessibilityLabel("Metal acceleration enabled")
        let badge = NSStackView(views: [icon, label])
        badge.orientation = .horizontal
        badge.spacing = 4
        badge.frame = NSRect(x: 0, y: 0, width: 100, height: 22)
        accessory.view = badge
        rendererStatusContainer = badge
        rendererStatusIcon = icon
        accessory.layoutAttribute = .trailing
        window.addTitlebarAccessoryViewController(accessory)
        rendererStatusLabel = label
        updateRendererStatus()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, !self.closing else { timer.invalidate(); return }
                self.updateRendererStatus()
            }
        }
        rendererStatusTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    @MainActor private func updateRendererStatus() {
        guard let label = rendererStatusLabel else { return }
        rendererStatusContainer?.isHidden = warmVM?.graphicsSession == nil
        rendererStatusIcon?.isHidden = !usesMetalRenderer
        label.isHidden = usesMetalRenderer
        rendererStatusIcon?.toolTip = "Metal GPU acceleration is active for this window."
        if let graphics = warmVM?.graphicsSession {
            label.stringValue = !graphics.isRendererRunning ? "GPU unavailable" : usesMetalRenderer ? "Metal GPU" : "Starting GPU…"
            label.toolTip = graphics.isRendererRunning ? "This window uses the Metal-backed renderer. Choose Use Metal Renderer in the GPU menu or Settings → Hardware for newly opened windows." : "The renderer stopped. Close and reopen this window to restart it."
        } else {
            label.stringValue = ""
            label.isHidden = true
            label.toolTip = nil
        }
    }

    func show() {
        window.center()
        let offset = CGFloat((BrowserSession.windowCount - 1) % 5) * 25
        if offset > 0 {
            var frame = window.frame
            frame.origin.x += offset
            frame.origin.y -= offset
            window.setFrame(frame, display: false)
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        // Auto-open drawer when a file arrives from the guest
        if let model = fileDrawerModel {
            model.onFileFromGuest = { [weak owner = sharedOwner, weak self] in
                Task { @MainActor in
                    let session = owner?.presentationSession ?? self
                    if let session, !session.closing, session.drawerHost?.isHidden == true {
                        session.toggleDrawer()
                    }
                }
            }
        }

    }

    @MainActor fileprivate func closeSharedView() {
        closing = true
        window.orderOut(nil)
        rendererStatusTimer?.invalidate(); rendererStatusTimer = nil
        cjkInputBridge?.stop(); cjkInputBridge = nil
        scrollBridge?.stop(); scrollBridge = nil
        gestureBridge = nil
        if serviceRoot != nil { tabBridge?.stop(); tabBridge = nil; graphicsOverride?.stop(); graphicsOverride = nil }
        removeKeyMonitors()
        detachView()
        if serviceRoot != nil { warmVM = nil }
        reportClosed()
    }

    /// Tell the app once: a shared VM's first window closes before the VM does.
    @MainActor private func reportClosed() {
        onClosed?(self)
        onClosed = nil
    }

    @MainActor func checkNativeHistoryCompletion(_ prefix: String) async throws -> String {
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .seconds(2)) // Capture the field after window activation updates its active pill.
        guard let model = nativeTabBar?.model,
              let fetch = model.fetchHistorySuggestions else { throw NSError(domain: "HistoryCompletion", code: 1) }
        let deadline = ProcessInfo.processInfo.systemUptime + 15
        while await fetch(prefix).isEmpty {
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw NSError(domain: "HistoryCompletion", code: 2) }
            try await Task.sleep(for: .milliseconds(250))
        }
        guard let field = model.addressField, field.window === window else { throw NSError(domain: "HistoryCompletion", code: 5) }
        window.makeKeyAndOrderFront(nil)
        guard window.makeFirstResponder(field) else { throw NSError(domain: "HistoryCompletion", code: 6) }
        field.selectText(nil)
        guard let editor = field.currentEditor() as? NSTextView else { throw NSError(domain: "HistoryCompletion", code: 3) }
        editor.insertText(prefix, replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
        try await Task.sleep(for: .seconds(2))
        let selected = editor.selectedRange()
        print("BROMURE_HISTORY_FIELD_RESULT editing=\(model.editingAddress) text=\(editor.string) selection=\(selected)")
        guard model.addressField === field, field.window === window, field.currentEditor() === editor,
              model.editingAddress, editor.string.hasPrefix(prefix), selected.location == (prefix as NSString).length, selected.length > 0,
              selected.location + selected.length == (editor.string as NSString).length else {
            throw NSError(domain: "HistoryCompletion", code: 4)
        }
        return editor.string
    }

    @MainActor func enableWindowSizeMemory() {
        let defaults = UserDefaults.standard
        let width = defaults.double(forKey: "browser.lastWindowWidth")
        let height = defaults.double(forKey: "browser.lastWindowHeight")
        if width.isFinite, height.isFinite, width >= 800, height >= 600 {
            let visible = (window.screen ?? NSScreen.main)?.visibleFrame.size ?? NSSize(width: 1440, height: 900)
            window.setContentSize(NSSize(width: min(width, visible.width), height: min(height, max(600, visible.height - 50))))
        }
        remembersWindowSize = true
    }

    func closeConfirmedWindow() {
        confirmed = true
        window.performClose(nil)
    }

    @MainActor var hasReleasedVMResources: Bool {
        if warmVM?.resourcesReleased == true { warmVM = nil }
        return warmVM == nil
    }
    var isCleaningUpVMResources: Bool { (serviceRoot ?? self).vmCleanupStarted }
    fileprivate func markVMResourcesClosing() { vmCleanupStarted = true }
    var hasSharedWindowOwner: Bool { sharedOwner != nil }
    func shutdownSharedWindows() async { await sharedOwner?.shutdown() }
    @MainActor func waitForClosingVMResources() async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 30
        while vmCleanupStarted && !hasReleasedVMResources {
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                throw NSError(domain: "BromureSharedWindows", code: 12,
                              userInfo: [NSLocalizedDescriptionKey: "VM cleanup did not complete"])
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    /// End the session and return once nothing of it is left. The same work
    /// runs once however many callers there are, whatever ended the session:
    /// the window's close button, the guest shutting down, quit, automation.
    @MainActor func teardown() async {
        if let owner = sharedOwner {
            await owner.shutdown()
            return
        }
        await beginTeardown().value
    }

    /// Take the window down now and the VM right after.
    @discardableResult
    @MainActor fileprivate func beginTeardown() -> Task<Void, Never> {
        if let teardownTask { return teardownTask }
        closing = true
        vmCleanupStarted = true
        // Hidden first, so the user doesn't see a blank window during cleanup.
        window.orderOut(nil)
        let autoSuspend = autoSuspend
        let uploader = cloudTraceUploader
        releaseBridges()
        detachView()
        let task = Task { @MainActor in
            // The last events still make it to analytics.
            async let uploaded: Void? = uploader?.close()
            // A paused guest can't flush its disk.
            await autoSuspend?.stopAndResume()
            await releaseVM()
            _ = await uploaded
            delegateHelper = nil
            reportClosed()
        }
        teardownTask = task
        return task
    }

    /// Stop every channel, observer and timer of the session, and delete the
    /// files it received.
    @MainActor private func releaseBridges() {
        fileDrawerModel?.detach()
        fileDrawerModel = nil
        fileTransferBridge?.stop()
        fileTransferBridge = nil
        credentialBridge?.stop()
        credentialBridge = nil
        phishingAnalysisBridge?.stop()
        phishingAnalysisBridge = nil
        linkSenderBridge?.stop()
        linkSenderBridge = nil
        mtlsReloadBridge?.stop()
        mtlsReloadBridge = nil
        filePickerBridge?.stop()
        filePickerBridge = nil
        warpBridge?.stop()
        warpBridge = nil
        wireGuardBridge?.stop()
        wireGuardBridge = nil
        ikev2Bridge?.stop()
        ikev2Bridge = nil
        openVPNBridge?.stop()
        openVPNBridge = nil
        if let nrb = networkRefreshBridge {
            HostNetworkWatcher.shared.unregister(nrb)
            nrb.stop()
        }
        networkRefreshBridge = nil
        webcamBridge?.stop()
        webcamBridge = nil
        // Before the CDP bridge: closes the direct wheel socket and
        // stops its reconnect loop, which would otherwise poll the
        // (stopped) pool forever from the retired session.
        pointerBridge?.stop()
        pointerBridge = nil
        scrollBridge?.stop()
        scrollBridge = nil
        gestureBridge = nil
        cdpBridge?.stop()
        cdpBridge = nil
        tabBridge?.stop()
        tabBridge = nil
        nativeTabBar = nil
        removeKeyMonitors()
        shellBridge?.stop()
        shellBridge = nil
        traceBridge?.stop()
        traceBridge = nil
        cloudTraceUploader = nil
        keyboardBridge?.stop()
        keyboardBridge = nil
        cjkInputBridge?.stop()
        cjkInputBridge = nil
        autoSuspend = nil
        rendererStatusTimer?.invalidate()
        rendererStatusTimer = nil
        warpPulseTimer?.invalidate()
        warpPulseTimer = nil
        traceWindow?.orderOut(nil)
        traceWindow = nil
        effectsPanel?.orderOut(nil)
        effectsPanel = nil
    }

    @MainActor private func removeKeyMonitors() {
        for monitor in [nativeChromeKeyMonitor, nativeChromeFlagsMonitor, nativeChromeKeyUpMonitor,
                        keyRepeatFilterMonitor].compactMap({ $0 }) {
            NSEvent.removeMonitor(monitor)
        }
        nativeChromeKeyMonitor = nil
        nativeChromeFlagsMonitor = nil
        nativeChromeKeyUpMonitor = nil
        keyRepeatFilterMonitor = nil
    }

    // MARK: - Vsock Diagnostics

    /// Returns the current vsock service status for this session.
    @MainActor func vsockDiagnostic() -> SessionDiagnostic {
        let name = profile?.name ?? "Ephemeral"
        var services: [VsockServiceStatus] = []

        // Config agent (port 5000) — transient during claim, not tracked here.

        services.append(VsockServiceStatus(
            id: "\(id)-filetransfer",
            name: "File Transfer",
            port: 5100,
            state: fileTransferBridge.map { $0.isConnected ? .connected : .listening } ?? .disabled
        ))

        services.append(VsockServiceStatus(
            id: "\(id)-credentials",
            name: "Credentials",
            port: 5201,
            state: credentialBridge.map { $0.isConnected ? .connected : .listening } ?? .disabled
        ))

        services.append(VsockServiceStatus(
            id: "\(id)-linksender",
            name: "Link Sender",
            port: 5300,
            state: linkSenderBridge.map { $0.isConnected ? .connected : .listening } ?? .disabled
        ))

        services.append(VsockServiceStatus(
            id: "\(id)-webcam",
            name: "Webcam",
            port: 5400,
            state: webcamBridge.map { $0.isConnected ? .connected : .listening } ?? .disabled
        ))

        services.append(VsockServiceStatus(
            id: "\(id)-keyboard",
            name: "Keyboard Layout",
            port: 5006,
            state: keyboardBridge != nil ? .connected : .disabled
        ))

        services.append(VsockServiceStatus(
            id: "\(id)-cjkinput",
            name: "CJK Input",
            port: 5007,
            state: cjkInputBridge.map { $0.isCJKActive ? .connected : .listening } ?? .disabled
        ))

        services.append(VsockServiceStatus(
            id: "\(id)-cdp",
            name: "CDP Automation",
            port: 5200,
            state: cdpBridge.map { $0.isReady ? .connected : .listening } ?? .disabled
        ))

        services.append(VsockServiceStatus(
            id: "\(id)-filepicker",
            name: "File Picker",
            port: 5600,
            state: filePickerBridge.map { $0.isConnected ? .connected : .listening } ?? .disabled
        ))

        services.append(VsockServiceStatus(
            id: "\(id)-warp",
            name: "WARP VPN",
            port: 5700,
            state: warpBridge.map { $0.isAgentConnected ? .connected : .listening } ?? .disabled
        ))

        services.append(VsockServiceStatus(
            id: "\(id)-wireguard",
            name: "WireGuard VPN",
            port: 5701,
            state: wireGuardBridge.map { $0.isAgentConnected ? .connected : .listening } ?? .disabled
        ))

        services.append(VsockServiceStatus(
            id: "\(id)-ikev2",
            name: "IKEv2 VPN",
            port: 5702,
            state: ikev2Bridge.map { $0.isAgentConnected ? .connected : .listening } ?? .disabled
        ))

        services.append(VsockServiceStatus(
            id: "\(id)-openvpn",
            name: "OpenVPN",
            port: 5704,
            state: openVPNBridge.map { $0.isAgentConnected ? .connected : .listening } ?? .disabled
        ))

        services.append(VsockServiceStatus(
            id: "\(id)-shell",
            name: "Shell",
            port: 5800,
            state: shellBridge.map { $0.isReady ? .connected : .listening } ?? .disabled
        ))

        services.append(VsockServiceStatus(
            id: "\(id)-tabbar",
            name: "Native Tab Bar",
            port: TabBridge.vsockPort,
            state: tabBridge.map { $0.tabs.isEmpty ? .listening : .connected } ?? .disabled
        ))

        services.append(VsockServiceStatus(
            id: "\(id)-trace",
            name: "HTTP Trace",
            port: 5900,
            state: traceBridge.map { $0.isConnected ? .connected : .listening } ?? .disabled
        ))

        services.append(VsockServiceStatus(
            id: "\(id)-netrefresh",
            name: "Network Refresh",
            port: 5703,
            state: networkRefreshBridge.map { $0.isAgentConnected ? .connected : .listening } ?? .disabled
        ))

        services.append(VsockServiceStatus(
            id: "\(id)-phishing",
            name: "Phishing Analysis",
            port: 5950,
            state: phishingAnalysisBridge.map { $0.isConnected ? .connected : .listening } ?? .disabled
        ))

        return SessionDiagnostic(id: id, name: name, services: services)
    }
}

/// Thin NSObject bridge for NSWindowDelegate and VZVirtualMachineDelegate.
/// Prevents VZ dispatch source lifecycle from affecting BrowserSession dealloc.
private final class SessionDelegateHelper: NSObject, VZVirtualMachineDelegate, NSWindowDelegate {
    weak var session: BrowserSession?

    init(session: BrowserSession) {
        self.session = session
    }

    // MARK: - VZVirtualMachineDelegate

    func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        handleVMStopped()
    }

    func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        handleVMStopped()
    }

    private func handleVMStopped() {
        Task { @MainActor [weak session] in
            guard let session else { return }
            if let owner = session.sharedOwner { await owner.shutdown(); return }
            session.beginTeardown()
        }
    }

    // MARK: - NSWindowDelegate

    func windowDidResize(_ notification: Notification) {
        guard let session, session.remembersWindowSize,
              !session.window.styleMask.contains(.fullScreen),
              let size = session.window.contentView?.bounds.size, size.width >= 800, size.height >= 600 else { return }
        UserDefaults.standard.set(size.width, forKey: "browser.lastWindowWidth")
        UserDefaults.standard.set(size.height, forKey: "browser.lastWindowHeight")
    }

    func windowDidBecomeKey(_ notification: Notification) {
        guard let session else { return }
        MainActor.assumeIsolated { session.sharedOwner?.windowFocused(session) }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard let session else { return true }
        if session.closing || session.confirmed { return true }
        if session.sharedOwner?.hasOtherOpenWindow(than: session) == true {
            guard session.promptSaveTraceIfNeeded() else { return false }
            session.confirmed = true
            return true
        }
        // Skip the prompt when the user previously checked "Remember my decision"
        // on the Close button. Cancel intentionally can't be remembered — that
        // would make the window unclosable.
        if let pid = session.profile?.id, ProfilePrefs.skipCloseConfirm(for: pid) {
            if session.promptSaveTraceIfNeeded() {
                session.confirmed = true
                return true
            }
            return false
        }
        let alert = NSAlert()
        alert.messageText = NSLocalizedString(session.hasSharedWindowOwner ? "Close this window?" : "Close this browser?", comment: "")
        if session.hasSharedWindowOwner {
            alert.informativeText = NSLocalizedString(session.profile?.isPersistent == true
                ? "Other windows for this profile stay open. Your saved browsing data is kept."
                : "Other windows for this profile stay open. Temporary browsing data is erased when its last window closes.", comment: "")
        } else {
            alert.informativeText = NSLocalizedString("All browsing data in this window will be permanently lost. This cannot be undone.", comment: "")
        }
        alert.alertStyle = .warning
        alert.addButton(withTitle: NSLocalizedString("Close", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = NSLocalizedString("Remember my decision", comment: "")
        alert.beginSheetModal(for: sender) { [weak session, weak alert] response in
            guard response == .alertFirstButtonReturn, let session else { return }
            if alert?.suppressionButton?.state == .on, let pid = session.profile?.id {
                ProfilePrefs.setSkipCloseConfirm(true, for: pid)
            }
            // If trace has data, offer to save before closing
            if session.promptSaveTraceIfNeeded() {
                session.confirmed = true
                session.window.close()
            }
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        guard let session, !session.closing else { return }
        MainActor.assumeIsolated {
            if let owner = session.sharedOwner { owner.close(session) } else { session.beginTeardown() }
        }
    }
}

// MARK: - CLI: Init

struct Init: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Create the base image (downloads the prebuilt image; local build as fallback)."
    )

    @Option(name: .long, help: "Guest OS: 'linux' or 'macOS'.")
    var os: String = "linux"

    @Option(name: .long, help: "Disk size in GB.")
    var diskSize: UInt64?

    @Option(name: .long, help: "Custom storage directory.")
    var storageDir: String?

    @Flag(name: .long,
          help: "Skip the prebuilt-image download and build locally with setup.sh (~10 min).")
    var buildLocal = false

    @Flag(name: .long,
          help: ArgumentHelp("Fail when the download fails instead of falling back to a local build.",
                             visibility: .hidden))
    var downloadOnly = false

    func run() throws {
        let guestOS = try parseGuestOS(os)
        let dir = storageDir.map { URL(filePath: $0) } ?? VMConfig.defaultStorageDirectory
        let defaultDiskSize: UInt64 = guestOS == .linux ? 5120 : 64 * 1024

        switch guestOS {
        case .linux:
            try initLinux(dir: dir, diskSizeMB: diskSize.map { $0 * 1024 } ?? defaultDiskSize)
        case .macOS:
            try initMacOS(dir: dir, diskSizeMB: diskSize.map { $0 * 1024 } ?? defaultDiskSize)
        }
    }

    private func initLinux(dir: URL, diskSizeMB: UInt64) throws {
        let manager = LinuxImageManager(storageDir: dir)
        // With a custom storage dir, scope the catalog cache there too —
        // a pipeline test must not pollute (or read) the real app's
        // cached catalog in Application Support.
        let catalogStore = storageDir != nil
            ? ImageCatalogStore(distribution: .browser, supportDir: dir)
            : ImageCatalogStore.browser

        print("=== Bromure: Linux Base Image Creation ===")
        let progress = TerminalProgress()
        var taskError: Error?
        var finished = false
        let buildLocal = self.buildLocal
        let downloadOnly = self.downloadOnly

        Task {
            // Local build path: the postinstall steps come from the
            // freshest catalog we can get (remote, else the bundled
            // baseline) — a new installation applies all of them
            // without prompting, per the setup consent. The download
            // path promotes atomically, so only the (in-place) local
            // build pre-deletes the old artifacts.
            func buildLocally() async throws {
                // createBaseImage builds into staging files and replaces the
                // existing image only on success, so a failed build keeps it.
                _ = await catalogStore.refresh()
                let catalog = catalogStore.effective()
                try await manager.createBaseImage(
                    diskSizeMB: diskSizeMB,
                    postinstallSteps: catalog.sortedSteps
                ) { event in
                    progress.handle(event)
                }
            }
            do {
                if buildLocal {
                    try await buildLocally()
                } else {
                    do {
                        try await manager.downloadBaseImage(catalogStore: catalogStore) { event in
                            progress.handle(event)
                        }
                    } catch let error where !downloadOnly
                        && LinuxImageManager.isDownloadSideFailure(error) {
                        // Only download-side failures (catalog, transfer,
                        // checksum, expansion) fall back — a postinstall-VM
                        // failure would hit the identical machinery in the
                        // local bake and fail again after ~10 wasted min.
                        print("Prebuilt-image download unavailable (\(error.localizedDescription)) — building locally instead.")
                        try await buildLocally()
                    }
                }
            } catch { taskError = error }
            finished = true
            CFRunLoopStop(CFRunLoopGetMain())
        }

        while !finished {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.1))
        }
        progress.finish()
        if let taskError { throw taskError }
        print("\nDone. Run 'bromure' to launch the app.")
    }

    private func initMacOS(dir: URL, diskSizeMB: UInt64) throws {
        let manager = BaseImageManager(storageDir: dir)
        if manager.baseImageExists {
            print("Removing existing macOS base image...")
            let fm = FileManager.default
            try? fm.removeItem(at: VMConfig.baseImageURL(in: dir))
            try? fm.removeItem(at: VMConfig.baseAuxURL(in: dir))
            try? fm.removeItem(at: VMConfig.baseMetadataURL(in: dir))
        }

        print("=== Bromure: macOS Base Image Creation ===")
        let progress = TerminalProgress()
        var taskError: Error?
        var finished = false

        Task {
            do {
                try await manager.createBaseImage(diskSizeMB: diskSizeMB) { event in
                    progress.handle(event)
                }
            } catch { taskError = error }
            finished = true
            CFRunLoopStop(CFRunLoopGetMain())
        }

        while !finished {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.1))
        }
        progress.finish()
        if let taskError { throw taskError }
        print("\nDone. Run 'bromure setup' to complete macOS Setup Assistant.")
    }
}

// MARK: - CLI: init-foss-image (publish pipeline)

/// Publisher-side build (Jenkinsfile.browser-image →
/// scripts/publish-browser-image.sh): produce the redistributable browser
/// base image containing free software only — no Cloudflare WARP (that's
/// a browser-img-catalog.json postinstall step applied on the end-user's
/// machine, as is Google Chrome), no Apple fonts — with neutral
/// keyboard/locale defaults. A failed v4l2loopback dkms build FAILS the build.
/// The artifacts (linux-base.img, vmlinuz, initrd, build-info.json) land
/// in --output, never in Application Support, so a publish run can't
/// clobber a developer's own base image.
struct InitFossImage: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "init-foss-image",
        abstract: "Build the redistributable free-software browser image (publish pipeline)."
    )

    @Option(name: .long,
            help: "Directory the artifacts land in (linux-base.img, vmlinuz, initrd, build-info.json, provisioner-vmlinuz, provisioner-initrd).")
    var output: String

    func run() throws {
        let outputDir = URL(fileURLWithPath: output, isDirectory: true)
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        let manager = LinuxImageManager(storageDir: outputDir)

        print("=== Bromure: FOSS browser image build (publish pipeline) ===")
        let progress = TerminalProgress()
        var result: Result<Void, Error>?
        Task {
            do {
                // Neutral personalisation (us / natural / en_US / 2x):
                // end-user installs re-render these during postinstall.
                try await manager.createBaseImage(
                    keyboardLayout: "us",
                    naturalScrolling: true,
                    locale: "en_US",
                    displayScale: 2,
                    fossOnly: true,
                    postinstallSteps: []
                ) { event in
                    progress.handle(event)
                }
                // Published next to the image so client postinstall
                // boots never fetch from the Alpine CDN.
                try await manager.buildProvisioner { event in
                    progress.handle(event)
                }
                result = .success(())
            } catch {
                result = .failure(error)
            }
            CFRunLoopStop(CFRunLoopGetMain())
        }
        while result == nil {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.1))
        }
        progress.finish()
        try result!.get()

        // build-info.json: the publish script reads image metadata from
        // here instead of parsing Swift sources.
        let info: [String: String] = [
            "version": LinuxImageManager.imageVersion,
            "alpineRelease": LinuxImageManager.alpineRelease,
            "description": LinuxImageManager.imageDescription,
            "builtAt": ISO8601DateFormatter().string(from: Date()),
        ]
        let data = try JSONSerialization.data(
            withJSONObject: info, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: outputDir.appendingPathComponent("build-info.json"))
        print("Free-software browser image ready: \(manager.linuxDiskURL.path)")
    }
}

// MARK: - CLI: build-provisioner

/// Build only the self-contained Alpine provisioner (init-foss-image
/// builds it too, after the image). For iterating on
/// vm-setup/build-provisioner.sh without a full image bake.
struct BuildProvisioner: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "build-provisioner",
        abstract: "Build the image customization tools (provisioner-vmlinuz + provisioner-initrd).",
        shouldDisplay: false
    )

    @Option(name: .long, help: "Directory the provisioner-vmlinuz / provisioner-initrd pair lands in.")
    var output: String

    func run() throws {
        let outputDir = URL(fileURLWithPath: output, isDirectory: true)
        let manager = LinuxImageManager(storageDir: outputDir)
        let progress = TerminalProgress()
        var result: Result<Void, Error>?
        Task {
            do {
                try await manager.buildProvisioner { event in
                    progress.handle(event)
                }
                result = .success(())
            } catch {
                result = .failure(error)
            }
            CFRunLoopStop(CFRunLoopGetMain())
        }
        while result == nil {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.1))
        }
        progress.finish()
        try result!.get()
        print("Provisioner ready: \(manager.provisionerKernelURL.path) + \(manager.provisionerInitrdURL.path)")
    }
}

// MARK: - CLI: verify-image (publish pipeline)

/// Publish-pipeline gate: boot a browser image headless (direct kernel
/// boot, like a real session) and require the root serial prompt within
/// the timeout. Run the DISK against a throwaway APFS clone (`cp -c`) —
/// booting dirties it, and the artifact being published must stay
/// byte-identical to what was checksummed. The kernel/initrd are read-only
/// inputs and can be the real artifacts.
struct VerifyImage: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "verify-image",
        abstract: "Boot-check a browser image: wait for the root serial prompt (run on a clone)."
    )

    @Option(name: .long, help: "Path to the disk image to boot (a disposable clone).")
    var disk: String

    @Option(name: .long, help: "Path to the raw ARM64 kernel (vmlinuz artifact).")
    var kernel: String

    @Option(name: .long, help: "Path to the initramfs (initrd artifact).")
    var initrd: String

    @Option(name: .long, help: "Boot timeout in seconds.")
    var timeout: Int = 300

    func run() throws {
        let diskURL = URL(fileURLWithPath: disk)
        let kernelURL = URL(fileURLWithPath: kernel)
        let initrdURL = URL(fileURLWithPath: initrd)
        for url in [diskURL, kernelURL, initrdURL] {
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw ValidationError("no file at \(url.path)")
            }
        }
        let manager = LinuxImageManager(storageDir: diskURL.deletingLastPathComponent())
        var result: Result<Void, Error>?
        let timeout = TimeInterval(self.timeout)
        Task {
            do {
                try await manager.verifyImageBoots(
                    diskURL: diskURL,
                    kernelURL: kernelURL,
                    initrdURL: initrdURL,
                    timeout: timeout,
                    progress: { event in
                        if case .message(let msg) = event {
                            FileHandle.standardError.write(Data("[verify-image] \(msg)\n".utf8))
                        }
                    }
                )
                result = .success(())
            } catch {
                result = .failure(error)
            }
            CFRunLoopStop(CFRunLoopGetMain())
        }
        while result == nil {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.1))
        }
        try result!.get()
        print("Image boot verification passed: \(diskURL.path)")
    }
}

// MARK: - CLI: verify-browsers (publish pipeline)

/// Publish-pipeline gate that goes past "it boots". The incident this exists
/// for shipped an image whose serial prompt came up fine while Chrome's
/// postinstall failed and Chromium never started — `verify-image` can't see
/// either. Working on a DISPOSABLE copy of the built artifacts (`--dir`
/// holds linux-base.img + vmlinuz + initrd; postinstall and the session
/// boots write into it, the publish script keeps the pristine originals):
///
///   1. Apply the bundled browser-img-catalog postinstall steps (WARP +
///      Google Chrome) with the exact code end-user installs run — the
///      published catalog carries these same steps.
///   2. Boot a real session (VMPool → claim, the same path a browser window
///      takes) with a default profile on Chromium, then again on Chrome.
///      Each must bring its browser up: the guest DevTools endpoint
///      (127.0.0.1:9222, always on) has to answer, be served by the expected
///      binary, and list at least one page target — i.e. a window with a
///      tab exists — within `--browser-timeout`.
struct VerifyBrowsers: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "verify-browsers",
        abstract: "Publish gate: postinstall Chrome onto a disposable copy of a browser image, then boot a Chromium session and a Chrome session and require each browser to come up."
    )

    @Option(name: .long,
            help: "Directory holding linux-base.img, vmlinuz and initrd — a DISPOSABLE copy (postinstall and the session boots write into it). A provisioner-vmlinuz/provisioner-initrd pair there runs the postinstall, as on a client install.")
    var dir: String

    @Option(name: .long, help: "Seconds to wait for each browser to come up once its session is claimed.")
    var browserTimeout: Int = 180

    @Flag(name: .long, help: "Skip the catalog postinstall (the image already carries Chrome).")
    var skipPostinstall = false

    @Option(name: .long, parsing: .upToNextOption,
            help: "Browsers to check: chromium, chrome. Default: both.")
    var browsers: [String] = ["chromium", "chrome"]

    func run() throws {
        let dirURL = URL(fileURLWithPath: dir, isDirectory: true)
        let manager = LinuxImageManager(storageDir: dirURL)
        guard manager.hasBootFiles else {
            throw ValidationError("\(dirURL.path) must contain linux-base.img, vmlinuz and initrd")
        }
        // VMPool insists on the version stamp; the artifacts come from this
        // very build, so a missing stamp just means the caller copied only
        // the three boot files.
        if !FileManager.default.fileExists(atPath: manager.imageVersionURL.path) {
            try LinuxImageManager.imageVersion.write(
                to: manager.imageVersionURL, atomically: true, encoding: .utf8)
        }
        let choices = try browsers.map { name -> BrowserChoice in
            guard let c = BrowserChoice(rawValue: name) else {
                throw ValidationError("unknown browser '\(name)' (expected chromium or chrome)")
            }
            return c
        }

        var result: Result<Void, Error>?
        Task { @MainActor in
            do {
                if !skipPostinstall {
                    try await Self.applyCatalogPostinstall(manager: manager)
                } else {
                    Self.log("skipping catalog postinstall (--skip-postinstall)")
                }
                for choice in choices {
                    try await Self.checkBrowserBoots(
                        choice, storageDir: dirURL, timeout: TimeInterval(browserTimeout))
                }
                result = .success(())
            } catch {
                result = .failure(error)
            }
            CFRunLoopStop(CFRunLoopGetMain())
        }
        while result == nil {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.1))
        }
        try result!.get()
        print("Browser verification passed: \(choices.map(\.displayName).joined(separator: ", "))")
    }

    private static func log(_ msg: String) {
        FileHandle.standardError.write(Data("[verify-browsers] \(msg)\n".utf8))
    }

    /// Step 1 — the catalog postinstall (WARP + Google Chrome), applied with
    /// `applyPostinstallSteps` — the same routine a running install uses
    /// when the published catalog gains a step. A failing step (e.g. Chrome's
    /// apt fetch) throws and fails the gate here, before anything is uploaded.
    @MainActor
    private static func applyCatalogPostinstall(manager: LinuxImageManager) async throws {
        let steps = ImageDistribution.browser.loadBaseline().sortedSteps
        guard !steps.isEmpty else {
            throw SandboxError.diskCreationFailed(
                "bundled browser-img-catalog.json has no postinstall steps — nothing would install Chrome")
        }
        log("applying \(steps.count) catalog postinstall step(s): "
            + steps.map(\.description).joined(separator: "; "))
        // Keep the guest console so a failing step (an apt error inside the
        // chroot, say) surfaces in the pipeline log instead of just
        // "postinstall failed". Full console goes to stderr with
        // BROMURE_DEBUG=1 (runProvisioner does that itself).
        let console = SerialLineCollector()
        do {
            try await manager.applyPostinstallSteps(steps) { event in
                switch event {
                case .message(let m), .stepStart(let m), .stepDone(let m):
                    log(m)
                case .consoleOutput(let text):
                    console.feed(text)
                default:
                    break
                }
            }
        } catch {
            log("catalog postinstall FAILED: \(error.localizedDescription)\n"
                + "--- last guest console lines ---\n\(console.recentSerial(lines: 60))\n---")
            throw error
        }
        log("catalog postinstall applied")
    }

    /// Step 2 — boot a session with `browser` selected and require the
    /// browser to come up. Probed from the guest's root serial shell (the
    /// same channel VMPool drives config through), so no host bridge has to
    /// be wired: poll DevTools on 127.0.0.1:9222 until it answers, then
    /// report the serving binary, its product string, and how many page
    /// targets exist. `${M}` keeps the marker out of the echoed command line
    /// so only the guest's own output can match.
    @MainActor
    private static func checkBrowserBoots(_ browser: BrowserChoice, storageDir: URL,
                                          timeout: TimeInterval) async throws {
        var config = VMConfig()
        config.browser = browser
        // Publish gate → deterministic, hardware-independent defaults.
        config.enableGPU = false
        config.enableWebGL = false
        config.enableAudio = false

        log("=== \(browser.displayName): booting a session (VMPool warmUp + claim) ===")
        let pool = VMPool(config: config, storageDir: storageDir)
        try await pool.warmUp()
        guard let warm = await pool.claim(config: config) else {
            throw SandboxError.vmStartFailed("\(browser.displayName): VMPool.claim returned no VM")
        }
        do {
            try await probeBrowser(browser, warm: warm, timeout: timeout)
        } catch {
            await pool.retire(warm)
            throw error
        }
        await pool.retire(warm)
        log("\(browser.displayName): OK")
    }

    @MainActor
    private static func probeBrowser(_ browser: BrowserChoice, warm: VMPool.WarmVM,
                                     timeout: TimeInterval) async throws {
        let collector = SerialLineCollector()
        warm.serialWaiter.observer = { collector.feed($0) }
        defer { warm.serialWaiter.observer = nil }

        // Guest-side probe, typed into the root shell on hvc0. One line so
        // the serial echo can't split it; `${M}` so the echoed input never
        // contains the literal marker; --noproxy so a proxy env can't
        // divert the loopback fetch.
        let loops = max(1, Int(timeout))
        let probe = #"M=BROMURE_VERIFY_BROWSER; for i in $(seq 1 \#(loops)); do J=$(curl -s -m 2 --noproxy '*' http://127.0.0.1:9222/json/version 2>/dev/null); if [ -n "$J" ]; then P=$(pgrep -o -f -- --remote-debugging-port=9222); N=$(curl -s -m 2 --noproxy '*' http://127.0.0.1:9222/json/list 2>/dev/null | grep -c '"type": *"page"'); echo "${M} exe=$(readlink -f /proc/$P/exe) pid=$P pages=$N product=$(printf '%s' "$J" | tr -d '\r\n' | sed -n 's/.*"Browser": *"\([^"]*\)".*/\1/p')"; break; fi; sleep 1; done; echo "${M}_END""# + "\n"
        warm.serialInput.fileHandleForWriting.write(Data(probe.utf8))

        // Wait for the guest's report — or its END sentinel, the host
        // deadline, or the guest powering itself off (xinitrc ends the
        // session when the browser exits, so a browser that dies on launch
        // shows up as a shutdown seconds after claim, not as a timeout).
        let deadline = Date().addingTimeInterval(timeout + 15)
        var report: SerialLineCollector.BrowserReport?
        var poweredOff = false
        while Date() < deadline {
            if let r = collector.browserReport { report = r; break }
            if collector.sawEnd { break }
            if warm.vm.state == .stopped || collector.sawPoweroff { poweredOff = true; break }
            try await Task.sleep(for: .milliseconds(500))
        }

        guard let report else {
            let why = poweredOff
                ? "the session VM powered itself off — the browser exited right after launch "
                  + "(missing binary, crash on start, or X never came up)"
                : "browser did not come up within \(Int(timeout))s (DevTools on 127.0.0.1:9222 never answered)"
            let interesting = collector.interestingLines(limit: 40)
            let tail = collector.recentSerial(lines: 25)
            throw SandboxError.vmStartFailed(
                "\(browser.displayName): \(why).\n"
                + "--- guest lines mentioning xinitrc/X/browser/errors ---\n\(interesting)\n"
                + "--- last serial lines ---\n\(tail)")
        }
        log("\(browser.displayName): DevTools up — exe=\(report.exe) pid=\(report.pid) "
            + "pages=\(report.pages) product=\(report.product)")

        let expectedNeedle: String
        switch browser {
        case .chrome:   expectedNeedle = "/opt/google/chrome/"
        case .chromium: expectedNeedle = "chromium"
        }
        guard report.exe.contains(expectedNeedle) else {
            throw SandboxError.vmStartFailed(
                "\(browser.displayName): DevTools is served by \(report.exe), expected a binary under "
                + "\(expectedNeedle) — the profile's browser choice did not take effect")
        }
        guard report.pages >= 1 else {
            throw SandboxError.vmStartFailed(
                "\(browser.displayName): browser process is up (\(report.exe)) but has no page target — "
                + "no window/tab was created")
        }
    }
}

/// Serial-console line collector for `verify-browsers`: keeps the recent
/// output for diagnostics and extracts the guest probe's report line.
private final class SerialLineCollector: @unchecked Sendable {
    struct BrowserReport { let exe: String; let pid: String; let pages: Int; let product: String }

    private let lock = NSLock()
    private var buffer = ""
    private var lines: [String] = []
    private var partial = ""

    private static let reportRegex = try! NSRegularExpression(
        pattern: #"BROMURE_VERIFY_BROWSER exe=(/\S+) pid=(\d+) pages=(\d+) product=(\S*)"#)

    func feed(_ text: String) {
        lock.lock(); defer { lock.unlock() }
        partial += text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        while let nl = partial.firstIndex(of: "\n") {
            lines.append(String(partial[partial.startIndex..<nl]))
            partial = String(partial[partial.index(after: nl)...])
        }
        if lines.count > 2000 { lines.removeFirst(lines.count - 2000) }
    }

    /// The probe's report, once the guest printed it. Requires `exe=/…` so
    /// the echoed command line (`exe=$(readlink …`) can never match.
    var browserReport: BrowserReport? {
        lock.lock(); defer { lock.unlock() }
        for line in lines.reversed() {
            let range = NSRange(line.startIndex..., in: line)
            guard let m = Self.reportRegex.firstMatch(in: line, range: range),
                  let exe = Range(m.range(at: 1), in: line),
                  let pid = Range(m.range(at: 2), in: line),
                  let pages = Range(m.range(at: 3), in: line),
                  let product = Range(m.range(at: 4), in: line) else { continue }
            return BrowserReport(exe: String(line[exe]), pid: String(line[pid]),
                                 pages: Int(line[pages]) ?? 0, product: String(line[product]))
        }
        return nil
    }

    /// The probe printed its END sentinel (guest-side loop exhausted).
    var sawEnd: Bool {
        lock.lock(); defer { lock.unlock() }
        // The echoed command line contains `${M}_END`, never the expansion.
        return lines.contains { $0.hasPrefix("BROMURE_VERIFY_BROWSER_END") || $0.contains(" BROMURE_VERIFY_BROWSER_END") }
    }

    /// The guest began powering off (systemd's poweroff target / the
    /// kernel's final line) — the session ended before the probe finished.
    var sawPoweroff: Bool {
        lock.lock(); defer { lock.unlock() }
        return lines.contains { $0.contains("reboot: Power down") || $0.contains("Reached target") && $0.contains("poweroff.target") }
    }

    private static let interestingRegex = try! NSRegularExpression(
        pattern: #"(?i)xinitrc|xinit|xorg|chrom|google-chrome|not found|no such file|error|fatal|segfault|traceback|permission denied|killed"#)

    /// Guest lines that usually explain a browser that never came up.
    func interestingLines(limit: Int) -> String {
        lock.lock(); defer { lock.unlock() }
        let hits = lines.filter { line in
            !line.contains("BROMURE_VERIFY_BROWSER") &&
            Self.interestingRegex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
        }
        return hits.suffix(limit).joined(separator: "\n")
    }

    func recentSerial(lines n: Int) -> String {
        lock.lock(); defer { lock.unlock() }
        return lines.suffix(n).joined(separator: "\n")
    }
}

// MARK: - CLI: Setup (macOS only)

struct Setup: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Boot the macOS base image interactively to complete setup."
    )

    @Option(name: .long, help: "Custom storage directory.")
    var storageDir: String?

    func run() throws {
        let dir = storageDir.map { URL(filePath: $0) } ?? VMConfig.defaultStorageDirectory
        let manager = BaseImageManager(storageDir: dir)

        guard manager.baseImageExists else {
            print("No macOS base image found. Run 'bromure init --os macOS' first.")
            throw ExitCode.failure
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.regular)

        let config = VMConfig()
        let vm = try manager.bootBaseImage(config: config)

        let vmView = VZVirtualMachineView()
        vmView.virtualMachine = vm
        vmView.capturesSystemKeys = true
        vmView.automaticallyReconfiguresDisplay = true

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 540),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = NSLocalizedString("Bromure — Base Image Setup", comment: "")
        window.contentView = vmView
        window.center()
        window.makeKeyAndOrderFront(nil)

        let delegate = SetupAppDelegate(vm: vm, window: window)
        app.delegate = delegate

        vm.start { result in
            switch result {
            case .success: break
            case .failure(let error):
                print("VM failed to start: \(error.localizedDescription)")
                NSApplication.shared.terminate(nil)
            }
        }

        app.activate(ignoringOtherApps: true)
        app.run()
        _ = delegate
    }
}

final class SetupAppDelegate: NSObject, NSApplicationDelegate, VZVirtualMachineDelegate {
    let vm: VZVirtualMachine
    let window: NSWindow

    init(vm: VZVirtualMachine, window: NSWindow) {
        self.vm = vm
        self.window = window
        super.init()
        vm.delegate = self
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        DispatchQueue.main.async { NSApplication.shared.terminate(nil) }
    }

    func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        DispatchQueue.main.async { NSApplication.shared.terminate(nil) }
    }
}

// MARK: - CLI: Test

struct Test: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Run integration tests inside a VM."
    )

    @Option(name: .long, help: "Custom storage directory.")
    var storageDir: String?

    @Option(name: .long, help: "Test scenario: 'defaults', 'privacy', 'proxy', 'media', or 'all'.")
    var scenario: String = "all"

    @Option(name: .long, help: "Timeout in seconds for the test suite.")
    var timeout: Int = 120

    func run() throws {
        try MainActor.assumeIsolated {
            let dir = storageDir.map { URL(filePath: $0) } ?? VMConfig.defaultStorageDirectory
            let imageManager = LinuxImageManager(storageDir: dir)
            guard imageManager.baseImageExists else {
                print("No base image. Run 'bromure init' first.")
                throw ExitCode.failure
            }

            let scenarios = buildScenarios()
            var allPassed = true
            var totalPass = 0
            var totalFail = 0
            var finished = false
            var taskError: Error?

            Task {
                do {
                    for (name, config) in scenarios {
                        print("\n\u{2501}\u{2501}\u{2501} Scenario: \(name) \u{2501}\u{2501}\u{2501}")
                        let result = try await self.runScenario(name: name, config: config, storageDir: dir, timeout: self.timeout)
                        totalPass += result.pass
                        totalFail += result.fail
                        if result.fail > 0 { allPassed = false }
                    }
                } catch {
                    taskError = error
                }
                finished = true
                CFRunLoopStop(CFRunLoopGetMain())
            }

            while !finished {
                RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.1))
            }

            if let taskError {
                print("\nTest run failed: \(taskError.localizedDescription)")
                throw ExitCode.failure
            }

            print("\n\u{2501}\u{2501}\u{2501} Results \u{2501}\u{2501}\u{2501}")
            print("Total: \(totalPass) passed, \(totalFail) failed")
            if !allPassed { throw ExitCode.failure }
        }
    }

    // MARK: - Scenario Definitions

    private func buildScenarios() -> [(String, VMConfig)] {
        // Parameter order must match VMConfig.init:
        // cpuCount, memorySize, displayWidth, displayHeight, pixelsPerInch,
        // enableAudio, audioVolume, enableWarp, forceDarkMode, enableAdBlocking,
        // swapCmdCtrl, homePage, enableGPU, enableWebGL, blockMalwareSites,
        // enableFileTransfer, phishingWarning, enableClipboardSharing, enableLinkSender,
        // enableWebcam, enableMicrophone, ..., rootCAs, ...,
        // proxyHost, proxyPort, proxyUsername, proxyPassword, blockDownloads,
        // testSuite, ..., locale
        let all: [(String, VMConfig)] = [
            ("defaults", VMConfig(
                testSuite: true
            )),
            ("dark-mode", VMConfig(
                forceDarkMode: true,
                testSuite: true
            )),
            ("gpu-off", VMConfig(
                enableGPU: false,
                enableWebGL: false,
                testSuite: true
            )),
            ("audio-off", VMConfig(
                enableAudio: false,
                testSuite: true
            )),
            ("audio-50pct", VMConfig(
                audioVolume: 50,
                testSuite: true
            )),
            ("clipboard-on", VMConfig(
                enableClipboardSharing: true,
                testSuite: true
            )),
            ("file-transfer", VMConfig(
                enableFileTransfer: true,
                blockDownloads: false,
                testSuite: true
            )),
            ("downloads-blocked", VMConfig(
                enableFileTransfer: true,
                blockDownloads: true,
                testSuite: true
            )),
            ("privacy", VMConfig(
                enableAdBlocking: true,
                blockMalwareSites: true,
                phishingWarning: true,
                testSuite: true
            )),
            ("proxy", VMConfig(
                proxyHost: "proxy.example.com",
                proxyPort: 8080,
                proxyUsername: "user",
                proxyPassword: "pass",
                testSuite: true
            )),
            ("link-sender", VMConfig(
                enableLinkSender: true,
                testSuite: true
            )),
            ("custom-cas", VMConfig(
                rootCAs: ["-----BEGIN CERTIFICATE-----\nTEST\n-----END CERTIFICATE-----"],
                testSuite: true
            )),
            ("locale-fr", VMConfig(
                homePage: "https://www.google.fr",
                testSuite: true,
                locale: "fr_FR"
            )),
        ]

        if scenario == "all" { return all }
        return all.filter { $0.0 == scenario }
    }

    // MARK: - Scenario Runner

    private struct ScenarioResult {
        let pass: Int
        let fail: Int
        let output: [String]
    }

    @MainActor
    private func runScenario(name: String, config: VMConfig, storageDir: URL, timeout: Int) async throws -> ScenarioResult {
        let pool = VMPool(config: config, storageDir: storageDir)
        guard pool.baseImageExists else {
            throw SandboxError.baseImageNotFound
        }

        // Boot VM and attach collector to the serial waiter's observer
        // BEFORE claiming, so we capture test output that arrives immediately
        let collector = TestOutputCollector()
        try await pool.warmUp()

        // Attach observer to the waiter — every chunk fed to waiter also goes to collector
        if let waiter = pool.currentWarmVM?.serialWaiter {
            waiter.observer = { text in
                collector.feed(text)
            }
        }

        guard let warm = await pool.claim(config: config) else {
            throw SandboxError.vmStartFailed("Failed to claim VM for test scenario '\(name)'")
        }

        // Wait for test suite to complete or timeout
        await warm.serialWaiter.waitFor("TEST_SUITE_DONE", timeout: TimeInterval(timeout))

        // Parse results
        let lines = collector.lines
        var passCount = 0
        var failCount = 0

        for line in lines {
            if line.hasPrefix("PASS:") {
                passCount += 1
            } else if line.hasPrefix("FAIL:") {
                failCount += 1
                print("  \u{2718} \(line)")
            } else if line.hasPrefix("TEST_SUITE_DONE:") {
                let parts = line.split(separator: ":")
                for part in parts {
                    if part.hasPrefix("pass=") {
                        passCount = Int(part.dropFirst(5)) ?? passCount
                    } else if part.hasPrefix("fail=") {
                        failCount = Int(part.dropFirst(5)) ?? failCount
                    }
                }
            }
        }

        let symbol = failCount == 0 ? "\u{2714}" : "\u{2718}"
        print("  \(symbol) \(name): \(passCount) passed, \(failCount) failed")

        // Stop the VM
        if warm.vm.state == .running {
            try? await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                DispatchQueue.main.async {
                    warm.vm.stop { error in
                        if let error { cont.resume(throwing: error) }
                        else { cont.resume() }
                    }
                }
            }
        }

        return ScenarioResult(pass: passCount, fail: failCount, output: lines)
    }
}

/// Collects PASS/FAIL/TEST_SUITE_DONE lines from serial output.
private final class TestOutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = ""
    private var _lines: [String] = []

    var lines: [String] {
        lock.lock()
        defer { lock.unlock() }
        // Flush any remaining partial line in the buffer
        if !buffer.isEmpty {
            let line = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("PASS:") || line.hasPrefix("FAIL:") || line.hasPrefix("TEST_SUITE") {
                _lines.append(line)
            }
            buffer = ""
        }
        return _lines
    }

    func feed(_ text: String) {
        lock.lock()
        // Normalize CR+LF to LF
        buffer += text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        // Extract complete lines
        while let newlineIndex = buffer.firstIndex(of: "\n") {
            let line = String(buffer[buffer.startIndex..<newlineIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("PASS:") || line.hasPrefix("FAIL:") || line.hasPrefix("TEST_SUITE") {
                _lines.append(line)
            }
            buffer = String(buffer[buffer.index(after: newlineIndex)...])
        }
        lock.unlock()
    }
}

// MARK: - CLI: Run

struct Run: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Launch a browser directly (CLI mode)."
    )

    @Option(name: .long, help: "Guest OS: 'linux' or 'macOS'.")
    var os: String = "linux"

    @Option(name: .long, help: "Number of CPU cores.")
    var cpus: Int?

    @Option(name: .long, help: "Memory in GB.")
    var memory: UInt64 = 2

    @Option(name: .long, help: "Display width in pixels.")
    var width: Int = 1920

    @Option(name: .long, help: "Display height in pixels.")
    var height: Int = 1080

    @Flag(name: .long, help: "Disable audio.")
    var noAudio: Bool = false

    @Option(name: .long, help: "Custom storage directory.")
    var storageDir: String?

    func run() throws {
        let guestOS = try parseGuestOS(os)
        let dir = storageDir.map { URL(filePath: $0) } ?? VMConfig.defaultStorageDirectory
        let config = VMConfig(
            cpuCount: cpus,
            memorySize: memory * 1024 * 1024 * 1024,
            displayWidth: width,
            displayHeight: height,
            enableAudio: !noAudio
        )

        switch guestOS {
        case .linux:
            try runLinux(config: config, dir: dir)
        case .macOS:
            print("Use 'bromure launch' for macOS VMs.")
            throw ExitCode.failure
        }
    }

    private func runLinux(config: VMConfig, dir: URL) throws {
        try MainActor.assumeIsolated {
            let app = NSApplication.shared
            app.setActivationPolicy(.regular)

            let pool = VMPool(config: config, storageDir: dir)
            guard pool.baseImageExists else {
                print("No base image. Run 'bromure init' first.")
                throw ExitCode.failure
            }

            let state = AppState()
            let delegate = GUIAppDelegate(state: state)
            app.delegate = delegate

            app.run()
            _ = delegate
        }
    }
}

// MARK: - Drag-and-drop onto VM view

/// Wraps VZVirtualMachineView to accept file drags from macOS Finder.
/// Normal mouse/keyboard events pass through to VZVirtualMachineView because
/// AppKit's drag system walks up the view hierarchy when the child doesn't
/// register for dragged types.
private final class VMDropTargetView: NSView {
    private let displayWidth: Int
    private let displayHeight: Int
    var onDrop: (([URL], Int, Int) -> Void)?
    var onDragEnter: ((Int, Int) -> Void)?
    var onDragMove: ((Int, Int) -> Void)?
    var onDragExit: (() -> Void)?
    /// Fires on each trackpad pinch tick. `magnification` is the per-event
    /// delta (positive = pinch-out = zoom in), coords are guest display-space.
    var onMagnify: ((Double, Int, Int) -> Void)?

    /// Throttle draggingUpdated to avoid flooding the vsock channel.
    private var lastMoveTime: CFAbsoluteTime = 0
    private static let moveThrottleInterval: CFAbsoluteTime = 0.05 // 50ms

    init(vmView: NSView, displayWidth: Int, displayHeight: Int) {
        self.displayWidth = displayWidth
        self.displayHeight = displayHeight
        super.init(frame: .zero)
        registerForDraggedTypes([.fileURL])

        vmView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(vmView)
        NSLayoutConstraint.activate([
            vmView.topAnchor.constraint(equalTo: topAnchor),
            vmView.bottomAnchor.constraint(equalTo: bottomAnchor),
            vmView.leadingAnchor.constraint(equalTo: leadingAnchor),
            vmView.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])

        // Pinch-to-zoom: VZ's USB pointing device has no gesture channel, so
        // catch pinches here and forward each tick via GestureBridge. The
        // recognizer lives on the parent (rather than the VZ view) because
        // gesture recognizers on an NSView receive events from any subview.
        let magnify = NSMagnificationGestureRecognizer(target: self, action: #selector(handleMagnify(_:)))
        addGestureRecognizer(magnify)
    }

    required init?(coder: NSCoder) { fatalError() }

    private func guestCoordinates(for point: NSPoint) -> (Int, Int) {
        let guestX = Int(point.x * CGFloat(displayWidth) / bounds.width)
        let guestY = Int((bounds.height - point.y) * CGFloat(displayHeight) / bounds.height)
        return (guestX, guestY)
    }

    private func guestCoordinates(from sender: NSDraggingInfo) -> (Int, Int) {
        guestCoordinates(for: convert(sender.draggingLocation, from: nil))
    }

    @objc private func handleMagnify(_ recognizer: NSMagnificationGestureRecognizer) {
        switch recognizer.state {
        case .began:
            recognizer.magnification = 0
        case .changed:
            let delta = Double(recognizer.magnification)
            // Reset so the next .changed reads as a pure delta, not cumulative.
            recognizer.magnification = 0
            // Threshold above the recognizer's noise floor. NSMagnificationGesture
            // can emit micro-changes alongside legitimate two-finger scroll on
            // some trackpads, which then ship as Ctrl+wheel to Chromium and
            // visibly zoom the page during a normal scroll. A real pinch
            // moves at least a percent or two per .changed tick.
            guard abs(delta) > 0.005 else { return }
            let (gx, gy) = guestCoordinates(for: recognizer.location(in: self))
            onMagnify?(delta, gx, gy)
        default:
            break
        }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let (x, y) = guestCoordinates(from: sender)
        onDragEnter?(x, y)
        lastMoveTime = CFAbsoluteTimeGetCurrent()
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        let now = CFAbsoluteTimeGetCurrent()
        if now - lastMoveTime >= Self.moveThrottleInterval {
            let (x, y) = guestCoordinates(from: sender)
            onDragMove?(x, y)
            lastMoveTime = now
        }
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        onDragExit?()
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let urls = sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], !urls.isEmpty else { return false }

        let (guestX, guestY) = guestCoordinates(from: sender)
        onDrop?(urls, guestX, guestY)
        return true
    }
}

// MARK: - Helpers

/// Subclass of `NSView` that hosts the masked dropTarget for native-chrome
/// mode and reports when the cursor leaves the visible content area. The
/// `inVisibleRect` tracking option means the area rebinds on every resize,
/// so live-resizing the window doesn't leave a stale bounds.
final class NativeChromeCropper: NSView {
    var onExit: (() -> Void)?

    override func updateTrackingAreas() {
        for area in trackingAreas { removeTrackingArea(area) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        super.updateTrackingAreas()
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onExit?()
    }
}

/// VZVirtualMachineView that diverts precise trackpad scrolling to the
/// guest's scroll-agent (a uinput high-resolution wheel device) instead
/// of VZ's USB wheel path, which quantizes every gesture into whole
/// clicks — the single most VM-feeling artefact of the stock input
/// stack. Momentum events carry `hasPreciseScrollingDeltas` too, so the
/// whole native deceleration curve flows through. Falls back to the VZ
/// path transparently while the bridge isn't connected (old base image,
/// kill switch) and for devices without precise deltas (physical mouse
/// wheels), whose clicky deltas the USB path already represents fine.
final class PrecisionScrollVMView: VZVirtualMachineView {
    weak var scrollBridge: PrecisionScrollBridge?
    weak var pointerBridge: GuestPointerBridge?
    weak var gpuFrameView: HostGPUFrameView?
    /// A shared VM maps output-local coordinates into its full X root.
    var pointerCoordinateTransform: ((Double, Double) -> (x: Double, y: Double))?
    /// The owner serializes focus acknowledgment before forwarding input.
    var inputForwarder: ((Bool, @escaping () -> Void) -> Void)?
    private var pointerButtons = 0
    private var pointerTracking: NSTrackingArea?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        pointerBridge != nil || super.acceptsFirstMouse(for: event)
    }



    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let pointerTracking { removeTrackingArea(pointerTracking) }
        guard pointerBridge != nil else { return }
        let area = NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        pointerTracking = area
    }

    private func sendPointer(_ event: NSEvent, button: Int = 0, down: Bool? = nil) -> Bool {
        guard let bridge = pointerBridge else { return false }
        guard inputReady else { return true }
        if let down {
            if down { pointerButtons |= button } else { pointerButtons &= ~button }
        }
        let p = convert(event.locationInWindow, from: nil)
        let normalized = gpuFrameView?.normalizedGuestPoint(convert(p, to: gpuFrameView))
            ?? (x: Double(p.x / max(bounds.width, 1)), y: Double(1 - p.y / max(bounds.height, 1)))
        if down != nil, UserDefaults.standard.bool(forKey: "vm.traceGPUFrames") {
            print("[GPU pointer] window=\(window?.windowNumber ?? -1) bridge=\(ObjectIdentifier(bridge)) buttons=\(pointerButtons) t=\(ProcessInfo.processInfo.systemUptime) point=\(p) bounds=\(bounds) normalized=\(normalized) active=\(String(describing: gpuFrameView?.activeScanoutSize)) retained=\(gpuFrameView?.isHoldingResizeFrame ?? false) crop=\(gpuFrameView?.hiddenTopRows ?? 0)")
        }
        let buttons = pointerButtons
        let send = { [weak self] in
            guard let self else { return }
            let rootPoint = self.pointerCoordinateTransform?(normalized.x, normalized.y) ?? normalized
            bridge.send(x: rootPoint.x, y: rootPoint.y, buttons: buttons, immediately: down != nil)
        }
        if let inputForwarder { inputForwarder(down != nil || buttons != 0, send) } else { send() }
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard inputReady else { return }
        if let inputForwarder { inputForwarder(true) { [weak self] in self?.forwardKeyDown(event) } }
        else { super.keyDown(with: event) }
    }

    override func keyUp(with event: NSEvent) {
        guard inputReady else { return }
        if let inputForwarder { inputForwarder(true) { [weak self] in self?.forwardKeyUp(event) } }
        else { super.keyUp(with: event) }
    }

    override func flagsChanged(with event: NSEvent) {
        guard inputReady else { return }
        if let inputForwarder { inputForwarder(true) { [weak self] in self?.forwardFlagsChanged(event) } }
        else { super.flagsChanged(with: event) }
    }

    private func forwardFlagsChanged(_ event: NSEvent) { super.flagsChanged(with: event) }
    private func forwardKeyDown(_ event: NSEvent) { super.keyDown(with: event) }
    private func forwardKeyUp(_ event: NSEvent) { super.keyUp(with: event) }

    override func mouseMoved(with event: NSEvent) { if !sendPointer(event) { super.mouseMoved(with: event) } }
    override func mouseDragged(with event: NSEvent) { if !sendPointer(event) { super.mouseDragged(with: event) } }
    override func rightMouseDragged(with event: NSEvent) { if !sendPointer(event) { super.rightMouseDragged(with: event) } }
    override func otherMouseDragged(with event: NSEvent) { if !sendPointer(event) { super.otherMouseDragged(with: event) } }
    override func mouseUp(with event: NSEvent) { if !sendPointer(event, button: 1, down: false) { super.mouseUp(with: event) } }
    override func rightMouseUp(with event: NSEvent) { if !sendPointer(event, button: 2, down: false) { super.rightMouseUp(with: event) } }
    override func otherMouseUp(with event: NSEvent) { if !sendPointer(event, button: 4, down: false) { super.otherMouseUp(with: event) } }


    /// When true, the view declines first-responder status so the
    /// native-tabs address bar can win the focus race after ⌘T / ⌘L. The
    /// VZ view is otherwise sticky: it reclaims first responder the moment
    /// AppKit re-walks the key-view loop (e.g. when the outgoing tab's
    /// field is torn down), which strands the user's keystrokes in the
    /// guest's hidden Chromium omnibox instead of the macOS URL field.
    /// Refusing the role outright is more reliable than repeatedly
    /// re-grabbing the field out from under it. Cleared as soon as the
    /// user clicks back into the page (mouseDown), which is the natural
    /// signal that they want to interact with the guest again.
    var declinesFirstResponder = false

    /// Gates ALL pointer/keyboard input to the guest until the native-tabs
    /// manager (tab-agent + TabBridge) is up. Defaults true (legacy / non-
    /// native-chrome sessions are never gated); the native-chrome path sets
    /// it false at session start and flips it true once the first tab list
    /// arrives. Without this, an early click lands in the guest before the
    /// tab bar exists — focus/first-responder machinery then has nothing to
    /// hand off to and the session wedges.
    var inputReady = true

    override var acceptsFirstResponder: Bool {
        if declinesFirstResponder || !inputReady { return false }
        return pointerBridge != nil || super.acceptsFirstResponder
    }

    override func resignFirstResponder() -> Bool {
        // The base view refuses to resign while the guest holds keyboard
        // focus (e.g. the user is typing in a page). That veto is exactly
        // what blocks ⌘T from moving focus to the native URL field: when
        // the VZ view is the current first responder, `makeFirstResponder`
        // can't take it away. While we've asked it to decline, run the
        // base cleanup but force the resignation through so the address
        // field can take over. acceptsFirstResponder (false meanwhile)
        // then keeps it from immediately reclaiming the role.
        let base = super.resignFirstResponder()
        return declinesFirstResponder ? true : base
    }

    override func mouseDown(with event: NSEvent) {
        // Swallow clicks until the tab manager is up — a click that reaches
        // the guest before the native tab bar exists wedges focus handling.
        guard inputReady else { return }
        declinesFirstResponder = false
        window?.makeFirstResponder(self)
        if !sendPointer(event, button: 1, down: true) { super.mouseDown(with: event) }
    }

    override func rightMouseDown(with event: NSEvent) {
        guard inputReady else { return }
        if !sendPointer(event, button: 2, down: true) { super.rightMouseDown(with: event) }
    }

    override func otherMouseDown(with event: NSEvent) {
        guard inputReady else { return }
        if !sendPointer(event, button: 4, down: true) { super.otherMouseDown(with: event) }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // VZ claims command chords before AppKit walks its menus. Give
        // app actions first refusal in both native-tabs and legacy mode,
        // while preserving in-page editing/zoom/find in the guest.
        let mods = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function])
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if mods.contains(.command), !mods.contains(.control),
           !BrowserSession.nativeChromeGuestEditingKeys.contains(key) {
            if NSApp.mainMenu?.performKeyEquivalent(with: event) == true { return true }
            // A disabled Print action must never open Chromium's hidden dialog.
            if mods == [.command], key == "p" { return true }
        }
        return super.performKeyEquivalent(with: event)
    }

    /// Framebuffer rows above the page viewport (native-chrome inset, in
    /// guest device pixels). CDP wheel events are addressed in viewport
    /// coordinates, so the cursor's y is shifted up by this much.
    var viewportInsetPixels = 0

    /// A point in this view's coordinates → guest device pixels relative
    /// to the page viewport's top-left. With
    /// `automaticallyReconfiguresDisplay` the guest framebuffer is exactly
    /// this view at the window's backing scale.
    func guestViewportPoint(_ p: NSPoint) -> (x: Double, y: Double) {
        let scale = Double(max(window?.backingScaleFactor ?? 2, 1))
        let x = Double(p.x) * scale
        let y = Double(bounds.height - p.y) * scale - Double(viewportInsetPixels)
        return (x: max(0, x), y: max(0, y))
    }

    override func scrollWheel(with event: NSEvent) {
        if let bridge = scrollBridge, bridge.canSend,
           event.hasPreciseScrollingDeltas {
            let p = guestViewportPoint(convert(event.locationInWindow, from: nil))
            let mods = event.modifierFlags
            bridge.sendScroll(
                dx: event.scrollingDeltaX, dy: event.scrollingDeltaY,
                x: p.x, y: p.y,
                shift: mods.contains(.shift), ctrl: mods.contains(.control), alt: mods.contains(.option))
            return
        }
        super.scrollWheel(with: event)
    }
}

/// Depth-first search for the first `NSTextField` under `view`. Used to find
/// the native address bar from a ⌘L handler without the caller needing to
/// know where the tab-bar accessory got embedded.
fileprivate func findFirstField(_ view: NSView) -> NSTextField? {
    if let field = view as? NSTextField { return field }
    for sub in view.subviews {
        if let f = findFirstField(sub) { return f }
    }
    return nil
}

func parseGuestOS(_ value: String) throws -> GuestOS {
    switch value.lowercased() {
    case "linux": return .linux
    case "macos": return .macOS
    default:
        print("Unknown OS '\(value)'. Use 'linux' or 'macOS'.")
        throw ExitCode.failure
    }
}
