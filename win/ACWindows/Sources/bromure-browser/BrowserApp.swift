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
    // The settings a single-profile build kept here: the first profile
    // starts from them.
    var gpu: Bool?, clipboard: Bool?, audio: Bool?, canUpload: Bool?, canDownload: Bool?, microphone: Bool?
    var nativeTabs: Bool?
    var homePage: String?
    /// The profile the launch picker preselects (macOS: AppState.launchProfileKey);
    /// none: the one used last.
    var launchProfileID: String?
    /// Cloudflare WARP's terms and the phishing analysis, accepted once (macOS:
    /// warpEULAAccepted, phishingConsentAccepted).
    var warpEULAAccepted: Bool?
    /// The automation server (macOS: automation.enabled, automation.port).
    var automation: Bool?
    var automationPort: UInt16?
    var phishingConsentAccepted: Bool?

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
    private let instance = AppInstance()
    private var quitting = false
    /// What keeps the app with no window for now (one about to open, an
    /// update being installed), and whether it's ending.
    private var holds = 0
    private var ended = false

    /// Closes every window and ends the app.
    func quit() {
        lock.withLock { quitting = true }
        for w in lock.withLock({ open }) { w.close() }
        idleCheck()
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

    /// Runs until Quit, or the last window closes.
    func run(profileName: String? = nil) async throws {
        // A second launch: its window opens here.
        instance.onOpen = { [weak self] name in
            guard let self, self.hold() else { return false }
            guard let name else {
                self.choose()
                self.release()
                return true
            }
            Task {
                defer { self.release() }
                do { try await self.openWindow(profile: self.profile(named: name)) } catch {
                    FirstRun.message("Bromure Web couldn't open a window:\n\n\(error)")
                }
            }
            return true
        }
        instance.start()
        updateAutomation()
        if let profileName {
            try await openWindow(profile: profile(named: profileName))
        } else {
            // The chooser first (macOS: every session starts there); the
            // warm VM boots meanwhile.
            prepareWarm()
            choose()
        }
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
        // A VM still booting ahead is waited for, so that it stops too.
        await lock.withLock { warming }?.value
        let spare = lock.withLock { () -> BrowserSession? in
            defer { warm = nil }
            return warm
        }
        await spare?.stop()
        instance.stop()  // last: a launch meanwhile, or the installer, waits for this
    }

    /// A new window of a profile (the one used last if none): the warm VM
    /// if it can serve it, else a fresh boot.
    @discardableResult
    func openWindow(profile: BrowserProfile? = nil, url: String? = nil) async throws -> BrowserSession {
        var profile = profile ?? store.mostRecent
        profile.lastUsedAt = Date()
        store.save(profile)
        var wanted = options(for: profile, warm: false)
        if let url { wanted.url = url }
        let (spare, n) = try lock.withLock { () -> (BrowserSession?, Int) in
            guard !ended else { throw ValidationErrorText("Bromure Web is quitting") }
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
                idleCheck()
                throw error
            }
            s.log("window \(n) (\(profile.name)): a fresh VM")
        }
        let o = s.options
        let window = BrowserWindow(session: s, title: profile.name + " - Bromure Web", width: o.width, height: o.height) { [weak self] in
            Task { await self?.closed(s) }
        }
        // Ctrl+N: the chooser, this profile preselected (as macOS's Cmd+N).
        window.onNewWindow = { [weak self] in self?.choose(selected: profile.id) }
        window.configureChrome = { [weak self, weak s, weak window] chrome in
            self?.configure(chrome, profileID: profile.id, session: s)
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
        return s
    }

    // MARK: The window's chrome: the profile button and the settings

    private func configure(_ chrome: EdgeChrome, profileID: Foundation.UUID, session: BrowserSession?) {
        guard let p = store.profile(profileID) else { return }
        chrome.profile = .init(name: p.name, color: profileARGB(p.color))
        chrome.settingsMenu = { [weak self, weak session] in self?.settingsItems(profileID, session: session) ?? [] }
        chrome.onSettingsItem = { [weak self, weak chrome, weak session] i in
            self?.settingsChosen(i, profileID, owner: chrome?.window, session: session)
        }
        chrome.profileMenu = { [weak self] in self?.profileItems(profileID).map(\.0) ?? [] }
        chrome.onProfileItem = { [weak self, weak chrome] i in
            guard let self, let chrome else { return }
            let items = self.profileItems(profileID)
            if i < items.count { items[i].1(chrome) }
        }
    }

    private func settingsItems(_ id: Foundation.UUID, session: BrowserSession?) -> [EdgeChrome.MenuItem] {
        var items: [EdgeChrome.MenuItem] = [.init(title: "Settings..."), .separator, .init(title: "Keep a session ready", checked: settings.warmPool)]
        // Session Recording (macOS: the title bar's record and view buttons).
        if let r = session?.recording, r.enabled {
            items += [.separator, .init(title: "Record requests", checked: r.isRecording), .init(title: "View recording...")]
        }
        // Last: settingsChosen finds them from the end.
        items += [.separator,
                  .init(title: "Automation server (127.0.0.1:\(settings.automationPort ?? 9222))", checked: settings.automation == true),
                  .init(title: "Check for updates"), .init(title: "Quit Bromure Web")]
        return items
    }

    private func settingsChosen(_ i: Int, _ id: Foundation.UUID, owner: HWND?, session: BrowserSession?) {
        switch i - settingsItems(id, session: session).count {
        case -3:
            settings.automation = !(settings.automation ?? false)
            settings.save()
            updateAutomation()
            return
        case -2:
            Task { await checkForUpdate(asked: true) }
            return
        case -1:
            quit()
            return
        default: break
        }
        switch i {
        case 4:
            if let r = session?.recording { r.setRecording(!r.isRecording) }
        case 5:
            session?.recording?.showViewer(owner: owner)
        case 0:
            openSettings(id, owner: owner)
        case 2:
            settings.warmPool.toggle()
            settings.save()
            refreshWarm()
        default:
            break
        }
    }

    /// The warm VM was made for the old settings: a fresh one.
    private func refreshWarm() {
        let stale = lock.withLock { () -> BrowserSession? in defer { warm = nil }; return warm }
        Task { await stale?.stop(); self.prepareWarm() }
    }

    // MARK: The launch picker and the settings window

    /// The profile chooser (macOS's launch picker); its choice opens a window.
    func choose(selected: Foundation.UUID? = nil) {
        let preferred = selected
            ?? settings.launchProfileID.flatMap(Foundation.UUID.init(uuidString:)).flatMap { store.profile($0)?.id }
            ?? store.mostRecent.id
        guard hold() else { return }
        defer { release() }
        LaunchPicker.show(store: store, selected: preferred, host: .init(
            edit: { [weak self] id, owner in self?.openSettings(id, owner: owner) },
            suggestedColor: { [weak self] in
                let colors = SandboxEngine.ProfileColor.allCases
                return colors[(self?.store.all().count ?? 0) % colors.count]
            })) { [weak self] p in
            guard let self else { return }
            if let p, self.hold() {
                Task {
                    defer { self.release() }
                    do { try await self.openWindow(profile: p) } catch {
                        FirstRun.message("Bromure Web couldn't open a window:\n\n\(error)")
                    }
                }
            } else {
                self.idleCheck()
            }
        }
    }

    /// The last window closed (the chooser's and the settings' are windows
    /// too): the app ends.
    private func idleCheck() {
        let end = lock.withLock { () -> Bool in
            guard !ended, windows == 0, holds == 0 else { return false }
            guard quitting || !(LaunchPicker.isOpen || ProfileSettingsWindow.isOpen) else { return false }
            ended = true
            return true
        }
        if end { finish.yield() }
    }

    /// The app stays until `release`. False: it's ending.
    private func hold() -> Bool {
        lock.withLock { if !ended { holds += 1 }; return !ended }
    }

    private func release() {
        lock.withLock { holds -= 1 }
        idleCheck()
    }

    func isActive(_ id: Foundation.UUID) -> Bool {
        lock.withLock { open.contains { $0.session?.options.profile?.id == id } }
    }

    /// A profile's settings (macOS's ProfileSettingsView window).
    func openSettings(_ id: Foundation.UUID, owner: HWND?, category: String = "general") {
        ProfileSettingsWindow.show(id, store: store, host: .init(
            hasActiveSession: { [weak self] id in self?.isActive(id) ?? false },
            isDefault: { [weak self] id in self?.settings.launchProfileID == id.uuidString },
            setDefault: { [weak self] id, on in
                guard let self else { return }
                self.settings.launchProfileID = on ? id.uuidString : nil
                self.settings.save()
            },
            accepted: { [weak self] what in
                what == "warp" ? self?.settings.warpEULAAccepted == true : self?.settings.phishingConsentAccepted == true
            },
            accept: { [weak self] what in
                guard let self else { return }
                if what == "warp" { self.settings.warpEULAAccepted = true } else { self.settings.phishingConsentAccepted = true }
                self.settings.save()
            },
            saved: { [weak self] p in self?.saved(p) },
            closed: { [weak self] in self?.idleCheck() }), owner: owner, category: category)
    }

    /// A profile saved: its open windows' profile button, the picker, the warm VM.
    private func saved(_ p: BrowserProfile) {
        for w in lock.withLock({ open }) where w.session?.options.profile?.id == p.id {
            w.perform { $0?.profile = .init(name: p.name, color: profileARGB(p.color)) }
        }
        LaunchPicker.refresh()
        refreshWarm()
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
        items.append((.init(title: "New window..."), { [weak self] _ in self?.choose(selected: id) }))
        items.append((.init(title: "Profile settings..."), { [weak self] chrome in
            self?.openSettings(id, owner: chrome.window)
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
        s.recording?.finish()  // save or discard what it recorded
        await s.stop()
        let id = s.options.profile?.id
        let still = lock.withLock { () -> Bool in
            windows -= 1
            open.removeAll { $0.session === s }
            return open.contains { $0.session?.options.profile?.id == id }
        }
        if let id, !still {
            if lock.withLock({ doomed.remove(id) }) != nil {
                store.delete(id)
            } else if lock.withLock({ doomedData.remove(id) }) != nil {
                store.deleteData(id)
            }
        }
        idleCheck()
    }

    private var updating = false

    // MARK: Automation

    private var automationServer: AutomationServer?

    /// The automation server on or off, as the setting says.
    func updateAutomation() {
        if settings.automation == true, automationServer == nil {
            let srv = AutomationServer(port: settings.automationPort ?? 9222)
            srv.log = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }
            srv.profiles = { [weak self] in self?.store.all() ?? [] }
            srv.sessions = { [weak self] in
                guard let self else { return [] }
                return self.lock.withLock { self.open }.compactMap { w in
                    guard let s = w.session, let p = s.options.profile else { return nil }
                    return .init(id: s.automationID, profileName: p.name, profileID: p.id.uuidString, cdp: s.cdp, trace: s.recording)
                }
            }
            srv.create = { [weak self] p, url in
                guard let self, let s = try? await self.openWindow(profile: p, url: url) else { return nil }
                return .init(id: s.automationID, profileName: p.name, profileID: p.id.uuidString, cdp: s.cdp, trace: s.recording)
            }
            srv.destroy = { [weak self] id in
                guard let self, let w = self.lock.withLock({ self.open.first { $0.session?.automationID == id } }) else { return false }
                w.close()
                return true
            }
            if srv.start() { automationServer = srv } else {
                FirstRun.message("The automation server couldn't listen on 127.0.0.1:\(srv.port) (another program uses it).")
                settings.automation = false
                settings.save()
            }
        } else if settings.automation != true, let srv = automationServer {
            srv.stop()
            automationServer = nil
        }
    }

    /// A newer release: asked, downloaded, its publisher checked, installed
    /// (the app quits; the installer opens it again). `asked`: from the
    /// menu, so "no update" and failures are said too.
    func checkForUpdate(asked: Bool) async {
        guard lock.withLock({ () -> Bool in defer { updating = true }; return !updating }) else { return }
        defer { lock.withLock { updating = false } }
        do {
            guard let current = Updater.installedVersion else {
                if asked { FirstRun.message("This copy of Bromure Web isn't installed, so it doesn't update.", icon: MB_ICONINFORMATION) }
                return
            }
            guard let r = try await Updater.check(current: current) else {
                if asked { FirstRun.message("Bromure Web \(current) is up to date.", icon: MB_ICONINFORMATION) }
                return
            }
            let t = Array("Bromure Web".utf16) + [0]
            let q = Array("Bromure Web \(r.version) is available (you have \(current)). Install it now?\n\nYour windows close; Bromure Web opens again after.".utf16) + [0]
            guard MessageBoxW(nil, q, t, UINT(MB_OKCANCEL | MB_ICONQUESTION)) == IDOK else { return }
            guard hold() else { return }
            defer { release() }
            let setup = try await Updater.download(r, own: CommandLine.arguments[0])
            if Updater.install(setup) { quit() } else { FirstRun.message("The update's installer didn't start.") }
        } catch {
            if asked { FirstRun.message("Bromure Web couldn't update:\n\n\(error)") }
        }
    }

    /// Boots the next window's VM ahead (it waits for its config), for the
    /// profile used last, unless that profile keeps data (its disk is
    /// attached at boot, for its own window).
    private func prepareWarm() {
        guard settings.warmPool else { return }
        let p = store.mostRecent
        guard !p.isPersistent else { return }
        if lock.withLock({ ended || warm != nil || warming != nil }) { return }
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
