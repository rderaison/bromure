import ACWindows
import Foundation
import SandboxEngine
import WinSDK

/// The app's own settings (%LOCALAPPDATA%\bromure\settings.json): the
/// window's size and the warm VM. What a session is (its sharing, devices,
/// storage, network) is its profile's (ProfileStore), as on macOS.
struct BrowserSettings: Codable {
    var width: UInt32 = 1280
    var height: UInt32 = 800
    /// Keep a VM booted for the next window (macOS's warm pool).
    var warmPool = true
    /// Keep running in the notification area with no window open (macOS:
    /// the app stays in the Dock).
    var stayInTray = true
    // The settings a single-profile build kept here: the first profile
    // starts from them.
    var gpu: Bool?, clipboard: Bool?, audio: Bool?, canUpload: Bool?, canDownload: Bool?, microphone: Bool?
    var nativeTabs: Bool?
    var homePage: String?

    static var path: String { BrowserPaths.localAppData + "/bromure/settings.json" }

    func save() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? FileManager.default.createDirectory(atPath: (Self.path as NSString).deletingLastPathComponent,
                                                 withIntermediateDirectories: true)
        try? enc.encode(self).write(to: URL(fileURLWithPath: Self.path))
    }

    static func load() -> BrowserSettings {
        if let data = FileManager.default.contents(atPath: path), let s = try? JSONDecoder().decode(BrowserSettings.self, from: data) {
            return s
        }
        let s = BrowserSettings()
        s.save()
        return s
    }

    /// The first profile: macOS's defaults, and what this file had.
    func firstProfile() -> BrowserProfile {
        var p = BrowserProfile(name: "Personal")
        p.settings.userAgent = ProfileSettings.windowsUserAgent  // Chrome on this host's OS (macOS: Chrome on Mac)
        if let v = gpu { p.settings.enableGPU = v }
        if let v = clipboard { p.settings.enableClipboardSharing = v }
        if let v = audio { p.settings.enableAudio = v }
        if let v = canUpload { p.settings.canUpload = v }
        if let v = canDownload { p.settings.canDownload = v }
        if let v = microphone { p.settings.enableMicrophone = v }
        if let v = nativeTabs { p.settings.nativeChrome = v }
        if let v = homePage { p.settings.homePage = v }
        return p
    }
}

/// The "..." menu's switches: the window's profile's settings (macOS's
/// profile editor; they apply to its next windows).
let profileToggles: [(String, WritableKeyPath<ProfileSettings, Bool>)] = [
    ("Share the clipboard", \.enableClipboardSharing),
    ("Allow uploads (drop or pick files)", \.canUpload),
    ("Allow downloads (to Downloads\\Bromure)", \.canDownload),
    ("Sound", \.enableAudio),
    ("Microphone", \.enableMicrophone),
    ("Camera", \.enableWebcam),
    ("GPU acceleration", \.enableGPU),
    ("WebGL", \.enableWebGL),
    ("Block ads", \.enableAdBlocking),
    ("Block malware sites", \.blockMalwareSites),
    ("Warn about phishing", \.phishingWarning),
    ("Open links in another profile (menu)", \.enableLinkSender),
    ("Native tabs", \.nativeChrome),
    ("Keep browsing data between sessions", \.persistent),
    ("Encrypt browsing data", \.encryptOnDisk),
]

/// Edge's avatar colours for macOS's profile colours.
func profileARGB(_ c: SandboxEngine.ProfileColor?) -> UInt32 {
    switch c ?? .blue {
    case .blue: return 0xFF0F6CBD
    case .red: return 0xFFC42B1C
    case .green: return 0xFF107C10
    case .orange: return 0xFFCA5010
    case .purple: return 0xFF8764B8
    case .pink: return 0xFFE3008C
    case .teal: return 0xFF038387
    case .gray: return 0xFF69797E
    }
}

/// The app: browser windows, each a disposable session of a profile, one
/// VM kept warm for the next. Ends when its last window closes.
final class BrowserApp: @unchecked Sendable {
    private(set) var settings: BrowserSettings
    let imageDir: String
    private let scale: Double
    private let lock = NSLock()
    private var windows = 0
    private var warm: BrowserSession?
    private var warming: Task<Void, Never>?
    private var open: [BrowserWindow] = []
    /// Profiles deleted while a window of theirs was open: removed when it closes.
    private var doomed: Set<Foundation.UUID> = []
    private let store = ProfileStore.shared
    private let (finished, finish) = AsyncStream<Void>.makeStream()
    private var tray: Tray?
    private var quitting = false

    /// Closes every window and ends the app.
    func quit() {
        let none = lock.withLock { () -> Bool in quitting = true; return windows == 0 }
        for w in lock.withLock({ open }) { w.close() }
        if none { finish.yield() }
    }

    init(settings: BrowserSettings, imageDir: String) {
        self.settings = settings
        self.imageDir = imageDir
        _ = SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2)
        scale = BrowserSession.Options.windowsScale()
        if !store.hasProfiles { store.save(settings.firstProfile()) }
        // Pages printed last time (PDFs left for the viewer).
        try? FileManager.default.removeItem(atPath: EdgeChrome.printDirectory)
    }

    private func options(for profile: BrowserProfile, warm: Bool) -> BrowserSession.Options {
        let id = String(UInt32.random(in: 0...UInt32.max), radix: 16)
        var o = BrowserSession.Options(imageDir: imageDir, runDir: BrowserPaths.localAppData + "/bromure/s/" + id)
        o.width = UInt32((Double(settings.width) * scale).rounded())
        o.height = UInt32((Double(settings.height) * scale).rounded())
        o.displayScale = scale
        o.apply(profile)
        o.warm = warm
        return o
    }

    private func profile(named n: String?) -> BrowserProfile? {
        n.flatMap { n in store.all().first { $0.name.caseInsensitiveCompare(n) == .orderedSame } }
    }

    /// Runs until Quit (the tray's), or the last window closes when the app
    /// doesn't stay in the tray.
    func run(profileName: String? = nil) async throws {
        if settings.stayInTray {
            let t = Tray()
            t.onOpen = { [weak self] name in
                guard let self else { return }
                Task { try? await self.openWindow(profile: self.profile(named: name)) }
            }
            t.onQuit = { [weak self] in self?.quit() }
            t.profiles = { [weak self] in self?.store.all().map(\.name) ?? [] }
            t.onCheckUpdates = { [weak self] in Task { await self?.checkForUpdate(asked: true) } }
            t.start()
            tray = t
        }
        try await openWindow(profile: profile(named: profileName))
        // Updates: two minutes after start, then every 12 hours (as Bromure
        // Client and the Sidecar); the previous update's download goes.
        Updater.sweep()
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(120))
            while let self, !self.lock.withLock({ self.quitting }) {
                await self.checkForUpdate(asked: false)
                try? await Task.sleep(for: .seconds(12 * 3600))
            }
        }
        // Test hooks: a second window, then the end, after so many seconds.
        let env = ProcessInfo.processInfo.environment
        if let t = env["BROMURE_TEST_SECOND_WINDOW"].flatMap(Int.init) {
            Task { try? await Task.sleep(for: .seconds(t)); try? await self.openWindow() }
        }
        if let t = env["BROMURE_TEST_QUIT"].flatMap(Int.init) {
            Task { try? await Task.sleep(for: .seconds(t)); self.quit() }
        }
        for await _ in finished { break }
        tray?.stop()
        let spare = lock.withLock { () -> BrowserSession? in
            defer { warm = nil }
            return warm
        }
        warming?.cancel()
        await spare?.stop()
    }

    /// A new window of a profile (the one used last if none): the warm VM
    /// if it can serve it, else a fresh boot.
    func openWindow(profile: BrowserProfile? = nil, url: String? = nil) async throws {
        var profile = profile ?? store.mostRecent
        profile.lastUsedAt = Date()
        store.save(profile)
        var wanted = options(for: profile, warm: false)
        if let url { wanted.url = url }
        let (spare, n) = lock.withLock { () -> (BrowserSession?, Int) in
            windows += 1
            guard let w = warm, w.options.hardwareMatches(wanted) else { return (nil, windows) }
            warm = nil
            return (w, windows)
        }
        let s: BrowserSession
        if let spare {
            s = spare
            s.log("window \(n) (\(profile.name)): the warm VM")
        } else {
            s = BrowserSession(wanted)
            do { try await s.start() } catch {
                await s.stop()
                lock.withLock { windows -= 1 }
                throw error
            }
            s.log("window \(n) (\(profile.name)): a fresh VM")
        }
        let o = s.options
        let window = BrowserWindow(session: s, title: profile.name + " - Bromure", width: o.width, height: o.height) { [weak self] in
            Task { await self?.closed(s) }
        }
        window.onNewWindow = { [weak self] in
            guard let self else { return }
            let current = self.store.profile(profile.id) ?? profile
            Task { try? await self.openWindow(profile: current) }
        }
        window.configureChrome = { [weak self, weak s, weak window] chrome in
            self?.configure(chrome, profileID: profile.id)
            // A WARP profile: Edge's VPN button, WARP's state and switch.
            // (BROMURE_TEST_VPN_BUTTON: the button for any profile, to test it.)
            let test = ProcessInfo.processInfo.environment["BROMURE_TEST_VPN_BUTTON"] != nil
            guard profile.settings.vpnMode == .cloudflareWarp || test, let s, let warp = s.warp else { return }
            chrome.vpnState = warp.state
            chrome.onVPN = { [weak warp] in warp.map { $0.set(enabled: !$0.connected) } }
            warp.onState = { st in window?.perform { $0?.vpnState = st } }
        }
        s.window = window
        lock.withLock { open.append(window) }
        s.onOpenInProfile = { [weak self, weak window] url in
            guard let self, let window else { return }
            let others = self.store.all().filter { $0.id != profile.id }
            guard !others.isEmpty else { return }
            window.perform { chrome in
                guard let chrome else {
                    Task { try? await self.openWindow(profile: others[0], url: url) }
                    return
                }
                let items = [EdgeChrome.MenuItem(title: "Open the link as:", enabled: false)]
                    + others.map { EdgeChrome.MenuItem(title: $0.name) }
                chrome.popupAtCursor(items) { i in
                    guard i >= 1, i <= others.count else { return }
                    Task { try? await self.openWindow(profile: others[i - 1], url: url) }
                }
            }
        }
        if o.warm { s.claim(width: o.width, height: o.height, url: url, profile: profile) }
        window.show()
        prepareWarm()
    }

    // MARK: The window's chrome: the profile button and the settings

    private func configure(_ chrome: EdgeChrome, profileID: Foundation.UUID) {
        guard let p = store.profile(profileID) else { return }
        chrome.profile = .init(name: p.name, color: profileARGB(p.color))
        chrome.settingsMenu = { [weak self] in self?.settingsItems(profileID) ?? [] }
        chrome.onSettingsItem = { [weak self] i in self?.settingsChosen(i, profileID) }
        chrome.profileMenu = { [weak self] in self?.profileItems(profileID).map(\.0) ?? [] }
        chrome.onProfileItem = { [weak self, weak chrome] i in
            guard let self, let chrome else { return }
            let items = self.profileItems(profileID)
            if i < items.count { items[i].1(chrome) }
        }
    }

    private func settingsItems(_ id: Foundation.UUID) -> [EdgeChrome.MenuItem] {
        guard let p = store.profile(id) else { return [] }
        var items = [EdgeChrome.MenuItem(title: "\(p.name)'s settings (for new windows):", enabled: false)]
        for (title, kp) in profileToggles {
            let enabled = kp != \ProfileSettings.encryptOnDisk || p.settings.persistent
            items.append(.init(title: title, checked: p.settings[keyPath: kp], enabled: enabled))
        }
        items.append(.separator)
        items.append(.init(title: "Keep a session ready", checked: settings.warmPool))
        return items
    }

    private func settingsChosen(_ i: Int, _ id: Foundation.UUID) {
        if i >= 1, i <= profileToggles.count, var p = store.profile(id) {
            let kp = profileToggles[i - 1].1
            // An existing profile disk can't change between plain and LUKS.
            if kp == \ProfileSettings.encryptOnDisk, FileManager.default.fileExists(atPath: store.dataDirectory(id) + "/profile.vhdx") {
                _ = Prompt.confirm(owner: nil, title: "Bromure",
                                   text: "\(p.name) already keeps its browsing data. To change its encryption, turn off \"Keep browsing data\" first (that deletes the data), then turn it on again.")
                return
            }
            p.settings[keyPath: kp].toggle()
            if kp == \ProfileSettings.persistent, !p.settings.persistent {
                guard Prompt.confirm(owner: nil, title: "Bromure",
                                     text: "Delete \(p.name)'s browsing data (history, cookies, logins)? It goes when its open windows close.") else { return }
                lock.withLock { _ = doomedData.insert(id) }
                p.settings.encryptOnDisk = false
            }
            store.save(p)
        } else if i == profileToggles.count + 2 {
            settings.warmPool.toggle()
            settings.save()
        } else {
            return
        }
        refreshWarm()
    }

    /// The warm VM was made for the old settings: a fresh one.
    private func refreshWarm() {
        let stale = lock.withLock { () -> BrowserSession? in defer { warm = nil }; return warm }
        Task { await stale?.stop(); self.prepareWarm() }
    }

    /// macOS's profile editor (ProfileEditor's forms); a saved change makes
    /// the warm VM a fresh one.
    func edit(_ id: Foundation.UUID, owner: HWND?, _ form: (ProfileEditor) -> Bool) {
        if form(ProfileEditor(store: store, id: id, owner: owner)) { refreshWarm() }
    }

    /// Persistent data turned off while windows of the profile were open.
    private var doomedData: Set<Foundation.UUID> = []

    private func profileItems(_ id: Foundation.UUID) -> [(EdgeChrome.MenuItem, (EdgeChrome) -> Void)] {
        guard let p = store.profile(id) else { return [] }
        let none: (EdgeChrome) -> Void = { _ in }
        var items: [(EdgeChrome.MenuItem, (EdgeChrome) -> Void)] = []
        items.append((.init(title: p.name + (p.isPersistent ? (p.isEncrypted ? " (kept, encrypted)" : " (kept)") : " (ephemeral)"),
                            enabled: false), none))
        let others = store.all().filter { $0.id != id }
        if !others.isEmpty {
            items.append((.separator, none))
            for o in others {
                items.append((.init(title: "Open a window as " + o.name), { [weak self] _ in
                    Task { try? await self?.openWindow(profile: o) }
                }))
            }
        }
        items.append((.separator, none))
        items.append((.init(title: "New profile..."), { [weak self] chrome in
            guard let self else { return }
            let colors = SandboxEngine.ProfileColor.allCases
            let next = colors[self.store.all().count % colors.count]
            guard let name = Prompt.ask(owner: chrome.window, title: "New profile", label: "Its name:") else { return }
            let np = self.store.create(name: name, color: next)
            Task { try? await self.openWindow(profile: np) }
        }))
        items.append((.init(title: "Profile settings..."), { [weak self] chrome in
            self?.edit(id, owner: chrome.window) { $0.general() }
        }))
        items.append((.init(title: "VPN..."), { [weak self] chrome in
            self?.edit(id, owner: chrome.window) { $0.vpn() }
        }))
        items.append((.init(title: "Certificates and extensions..."), { [weak self] chrome in
            self?.edit(id, owner: chrome.window) { $0.certificatesAndExtensions() }
        }))
        items.append((.init(title: "Camera..."), { [weak self] chrome in
            self?.edit(id, owner: chrome.window) { $0.camera() }
        }))
        items.append((.init(title: "Rename this profile..."), { [weak self] chrome in
            guard let self, var cur = self.store.profile(id),
                  let name = Prompt.ask(owner: chrome.window, title: "Rename profile", label: "Its name:", initial: cur.name) else { return }
            cur.name = name
            self.store.save(cur)
            chrome.profile = .init(name: name, color: profileARGB(cur.color))
        }))
        items.append((.init(title: "Next colour"), { [weak self] chrome in
            guard let self, var cur = self.store.profile(id) else { return }
            let colors = SandboxEngine.ProfileColor.allCases
            cur.color = colors[((colors.firstIndex(of: cur.color ?? .blue) ?? 0) + 1) % colors.count]
            self.store.save(cur)
            chrome.profile = .init(name: cur.name, color: profileARGB(cur.color))
        }))
        items.append((.init(title: "Delete this profile...", enabled: others.count > 0), { [weak self] chrome in
            guard let self, let cur = self.store.profile(id),
                  Prompt.confirm(owner: chrome.window, title: "Delete profile",
                                 text: "Delete \(cur.name), its settings and its browsing data? Its windows close.") else { return }
            self.lock.withLock { _ = self.doomed.insert(id) }
            for w in self.lock.withLock({ self.open }) where w.session?.options.profile?.id == id { w.close() }
        }))
        return items
    }

    private func closed(_ s: BrowserSession) async {
        await s.stop()
        let id = s.options.profile?.id
        let (last, still) = lock.withLock { () -> (Bool, Bool) in
            windows -= 1
            open.removeAll { $0.session === s }
            return (windows == 0, open.contains { $0.session?.options.profile?.id == id })
        }
        if let id, !still {
            if lock.withLock({ doomed.remove(id) }) != nil {
                store.delete(id)
            } else if lock.withLock({ doomedData.remove(id) }) != nil {
                store.deleteData(id)
            }
        }
        if last && (quitting || tray == nil) { finish.yield() }
    }

    private var updating = false

    /// A newer release: asked, downloaded, its publisher checked, installed
    /// (the app quits; the installer opens it again). `asked`: from the
    /// tray, so "no update" and failures are said too.
    func checkForUpdate(asked: Bool) async {
        guard lock.withLock({ () -> Bool in defer { updating = true }; return !updating }) else { return }
        defer { lock.withLock { updating = false } }
        do {
            guard let current = Updater.installedVersion else {
                if asked { FirstRun.message("This copy of Bromure isn't installed, so it doesn't update.", icon: MB_ICONINFORMATION) }
                return
            }
            guard let r = try await Updater.check(current: current) else {
                if asked { FirstRun.message("Bromure \(current) is up to date.", icon: MB_ICONINFORMATION) }
                return
            }
            let t = Array("Bromure".utf16) + [0]
            let q = Array("Bromure \(r.version) is available (you have \(current)). Install it now?\n\nYour windows close; Bromure opens again after.".utf16) + [0]
            guard MessageBoxW(nil, q, t, UINT(MB_OKCANCEL | MB_ICONQUESTION)) == IDOK else { return }
            let setup = try await Updater.download(r, own: CommandLine.arguments[0])
            if Updater.install(setup) { quit() } else { FirstRun.message("The update's installer didn't start.") }
        } catch {
            if asked { FirstRun.message("Bromure couldn't update:\n\n\(error)") }
        }
    }

    /// Boots the next window's VM ahead (it waits for its config), for the
    /// profile used last, unless that profile keeps data (its disk is
    /// attached at boot, for its own window).
    private func prepareWarm() {
        guard settings.warmPool else { return }
        let p = store.mostRecent
        guard !p.isPersistent else { return }
        if lock.withLock({ warm != nil || warming != nil }) { return }
        warming = Task { [self] in
            let s = BrowserSession(options(for: p, warm: true))
            do {
                try await s.start()
                lock.withLock {
                    warm = s
                    warming = nil
                }
                s.log("warm VM ready")
            } catch {
                s.log("warm VM failed: \(error)")
                lock.withLock { warming = nil }
                await s.stop()
            }
        }
    }
}
