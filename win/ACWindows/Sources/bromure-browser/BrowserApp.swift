import ACWindows
import Foundation
import WinSDK

/// The app's settings (%LOCALAPPDATA%\bromure\settings.json), the few the
/// Windows build has so far: macOS's profile settings, one profile.
struct BrowserSettings: Codable {
    var gpu = true
    var clipboard = false
    var audio = true
    /// Files into the session (dropped on its window) and out of it (to
    /// Downloads\Bromure): macOS's canUpload / canDownload, off by default.
    var canUpload = false
    var canDownload = false
    /// The microphone (macOS's enableMicrophone): off by default.
    var microphone = false
    /// Native tabs (macOS's nativeChrome): on by default.
    var nativeTabs = true
    var homePage: String?
    var width: UInt32 = 1280
    var height: UInt32 = 800
    /// Keep a VM booted for the next window (macOS's warm pool).
    var warmPool = true

    static var path: String { BrowserPaths.localAppData + "/bromure/settings.json" }

    init() {}

    /// Keys missing from an older file keep their defaults.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = BrowserSettings()
        gpu = try c.decodeIfPresent(Bool.self, forKey: .gpu) ?? d.gpu
        clipboard = try c.decodeIfPresent(Bool.self, forKey: .clipboard) ?? d.clipboard
        audio = try c.decodeIfPresent(Bool.self, forKey: .audio) ?? d.audio
        canUpload = try c.decodeIfPresent(Bool.self, forKey: .canUpload) ?? d.canUpload
        canDownload = try c.decodeIfPresent(Bool.self, forKey: .canDownload) ?? d.canDownload
        microphone = try c.decodeIfPresent(Bool.self, forKey: .microphone) ?? d.microphone
        nativeTabs = try c.decodeIfPresent(Bool.self, forKey: .nativeTabs) ?? d.nativeTabs
        homePage = try c.decodeIfPresent(String.self, forKey: .homePage)
        width = try c.decodeIfPresent(UInt32.self, forKey: .width) ?? d.width
        height = try c.decodeIfPresent(UInt32.self, forKey: .height) ?? d.height
        warmPool = try c.decodeIfPresent(Bool.self, forKey: .warmPool) ?? d.warmPool
    }

    func save() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? enc.encode(self).write(to: URL(fileURLWithPath: Self.path))
    }

    /// The "..." menu's switches (key paths and their titles).
    static let toggles: [(String, WritableKeyPath<BrowserSettings, Bool>)] = [
        ("Share the clipboard", \.clipboard),
        ("Allow uploads (drop files on the window)", \.canUpload),
        ("Allow downloads (to Downloads/Bromure)", \.canDownload),
        ("Sound", \.audio),
        ("Microphone", \.microphone),
        ("GPU acceleration", \.gpu),
        ("Native tabs", \.nativeTabs),
        ("Keep a session ready", \.warmPool),
    ]

    static func load() -> BrowserSettings {
        let url = URL(fileURLWithPath: path)
        if let data = try? Data(contentsOf: url), let s = try? JSONDecoder().decode(BrowserSettings.self, from: data) {
            return s
        }
        let s = BrowserSettings()
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? enc.encode(s).write(to: url)
        return s
    }
}

/// The app: browser windows, each a disposable session, one VM kept warm
/// for the next. Ends when its last window closes.
final class BrowserApp: @unchecked Sendable {
    private(set) var settings: BrowserSettings
    let imageDir: String
    private let scale: Double
    private let lock = NSLock()
    private var windows = 0
    private var warm: BrowserSession?
    private var warming: Task<Void, Never>?
    private var open: [BrowserWindow] = []

    /// Closes every window (the app then ends).
    func closeAll() {
        for w in lock.withLock({ open }) { w.close() }
    }
    private let (finished, finish) = AsyncStream<Void>.makeStream()

    init(settings: BrowserSettings, imageDir: String) {
        self.settings = settings
        self.imageDir = imageDir
        _ = SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2)
        scale = BrowserSession.Options.windowsScale()
    }

    private func options(warm: Bool) -> BrowserSession.Options {
        let id = String(UInt32.random(in: 0...UInt32.max), radix: 16)
        var o = BrowserSession.Options(imageDir: imageDir, runDir: BrowserPaths.localAppData + "/bromure/s/" + id)
        o.width = UInt32((Double(settings.width) * scale).rounded())
        o.height = UInt32((Double(settings.height) * scale).rounded())
        o.displayScale = scale
        o.virgl = settings.gpu
        o.clipboard = settings.clipboard
        o.audio = settings.audio
        o.canUpload = settings.canUpload
        o.canDownload = settings.canDownload
        o.microphone = settings.microphone
        o.nativeChrome = settings.nativeTabs
        o.url = settings.homePage
        o.warm = warm
        return o
    }

    /// Runs until the last window closes.
    func run() async throws {
        try await openWindow()
        // Test hooks: a second window, then the end, after so many seconds.
        let env = ProcessInfo.processInfo.environment
        if let t = env["BROMURE_TEST_SECOND_WINDOW"].flatMap(Int.init) {
            Task { try? await Task.sleep(for: .seconds(t)); try? await self.openWindow() }
        }
        if let t = env["BROMURE_TEST_QUIT"].flatMap(Int.init) {
            Task { try? await Task.sleep(for: .seconds(t)); self.closeAll() }
        }
        for await _ in finished { break }
        let spare = lock.withLock { () -> BrowserSession? in
            defer { warm = nil }
            return warm
        }
        warming?.cancel()
        await spare?.stop()
    }

    /// A new window: the warm VM if one is ready, else a fresh boot.
    func openWindow() async throws {
        let (session, n) = lock.withLock { () -> (BrowserSession?, Int) in
            defer { warm = nil }
            windows += 1
            return (warm, windows)
        }
        let s: BrowserSession
        if let session {
            s = session
            s.log("window \(n): the warm VM")
        } else {
            s = BrowserSession(options(warm: false))
            do { try await s.start() } catch {
                await s.stop()
                lock.withLock { windows -= 1 }
                throw error
            }
            s.log("window \(n): a fresh VM")
        }
        let o = s.options
        let window = BrowserWindow(session: s, title: "Bromure", width: o.width, height: o.height) { [weak self] in
            Task { await self?.closed(s) }
        }
        window.onNewWindow = { [weak self] in
            Task { try? await self?.openWindow() }
        }
        window.settingsToggles = { [weak self] in
            guard let s = self?.lock.withLock({ self?.settings }) else { return [] }
            return BrowserSettings.toggles.map { EdgeChrome.MenuToggle(title: $0.0, on: s[keyPath: $0.1]) }
        }
        window.onToggle = { [weak self] i in
            guard let self, i < BrowserSettings.toggles.count else { return }
            let kp = BrowserSettings.toggles[i].1
            let s = lock.withLock { () -> BrowserSettings in
                self.settings[keyPath: kp].toggle()
                return self.settings
            }
            s.save()
            // The warm VM was made with the old settings: a fresh one.
            let stale = lock.withLock { () -> BrowserSession? in defer { self.warm = nil }; return self.warm }
            Task { await stale?.stop(); self.prepareWarm() }
        }
        s.window = window
        lock.withLock { open.append(window) }
        if o.warm { s.claim(width: o.width, height: o.height, url: settings.homePage) }
        window.show()
        prepareWarm()
    }

    private func closed(_ s: BrowserSession) async {
        await s.stop()
        let last = lock.withLock { () -> Bool in
            windows -= 1
            open.removeAll { $0.session === s }
            return windows == 0
        }
        if last { finish.yield() }
    }

    /// Boots the next window's VM ahead (it waits for its config).
    private func prepareWarm() {
        guard settings.warmPool else { return }
        if lock.withLock({ warm != nil || warming != nil }) { return }
        warming = Task { [self] in
            let s = BrowserSession(options(warm: true))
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
