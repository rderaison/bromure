import ACWindows
import ArgumentParser
import CVirtioGPU
import Foundation
import SandboxEngine
import WinSDK

/// A GUI program (no console window from the Start menu) whose command line
/// still prints in the terminal it's run from.
@main
enum Entry {
    static func main() async {
        // The terminal it was run from; else (the Start menu, Explorer, an
        // update's relaunch) a log file (bromure/logs/bromure.log in %LOCALAPPDATA%):
        // with no stderr at all, the first log line would trap.
        bromure_console_for_cli()
        await BromureBrowser.main()
    }
}

/// The Bromure (web) browser on Windows: the app (windows of sessions), its
/// guest image's bake (`image build`) and a single session (`run`).
struct BromureBrowser: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "bromure-browser",
        abstract: "Bromure Web: disposable browser sessions in Hyper-V VMs.",
        subcommands: [App.self, Image.self, Run.self, Update.self, UI.self],
        defaultSubcommand: App.self)

    struct App: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "The browser: windows of disposable sessions (profiles: %LOCALAPPDATA%/bromure/profiles).")

        @Option(help: "The browser image's directory.")
        var image: String = BrowserPaths.imageDir

        @Option(help: "The profile of the first window (by name; default: the one used last).")
        var profile: String?

        func run() async throws {
            // Running already: it opens the window (unless it's quitting).
            if let running = AppInstance.running(), AppInstance.forward(to: running, profile: profile) { return }
            // Hyper-V first: every session is a VM (no download for nothing).
            guard await HyperVCheck.ensure() else { return }
            let before = FirstRun.state(image)
            guard await FirstRun.ensureImage(image) else { return }
            // Setup changed the image (its download): the app starts over in a new
            // process. Something in the download sets COM's security for this
            // process first, and HDV (which sets it too) then can't let the VM's
            // worker in: HdvInitializeDeviceHost fails, E_ACCESSDENIED.
            if FirstRun.state(image) != before, FirstRun.restart() { return }
            let app = BrowserApp(settings: BrowserSettings.load(), imageDir: image)
            do {
                try await app.run(profileName: profile)
            } catch {
                // A GUI program: no console for ArgumentParser's message.
                FirstRun.message("Bromure Web couldn't open a window:\n\n\(error)")
                throw error
            }
        }
    }

    /// The app's own windows on their own (tests, screenshots): the launch
    /// picker, or a profile's settings at a category. No VM.
    struct UI: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Show the launch picker or a profile's settings.",
                                                        shouldDisplay: false)
        @Argument(help: "picker, settings, devices, hyperv, setup or files")
        var window: String
        @Option(help: "The profile (by name; default: the one used last).")
        var profile: String?
        @Option(help: "The settings' category (general, media, vpnAds...).")
        var category: String = "general"

        func run() async throws {
            let store = ProfileStore.shared
            let p = profile.flatMap { n in store.all().first { $0.name == n } } ?? store.mostRecent
            let (done, finish) = AsyncStream<Void>.makeStream()
            var settings = BrowserSettings.load()
            if window == "devices" {
                // Windows' cameras, microphones and speakers, as the settings list them.
                let data = try JSONSerialization.data(withJSONObject: ProfileSettingsWindow.devices, options: [.prettyPrinted, .sortedKeys])
                print(String(decoding: data, as: UTF8.self))
                return
            }
            if window == "hyperv" {
                // The page Hyper-V's absence shows (BROMURE_TEST_HYPERV=disabled, ...).
                print(await HyperVCheck.ensure() ? "usable" : "closed")
                return
            }
            if window == "files" {
                // The download receiver against a made-up guest (FileTransfer.selfCheck).
                print(FileTransfer.selfCheck())
                return
            }
            if window == "setup" {
                // First-run setup (--category welcome, progress, personalize or error).
                await FirstRun.preview(category)
                return
            }
            if window == "picker" {
                LaunchPicker.show(store: store, selected: p.id, host: .init(
                    edit: { id, owner in
                        ProfileSettingsWindow.show(id, store: store, host: Self.host(&settings), owner: owner)
                    },
                    suggestedColor: { nil })) { chosen in
                    print("chosen: \(chosen?.name ?? "none")")
                    finish.yield()
                }
            } else {
                ProfileSettingsWindow.show(p.id, store: store, host: Self.host(&settings, closed: { finish.yield() }), owner: nil,
                                           category: category)
            }
            for await _ in done { break }
        }

        static func host(_ s: inout BrowserSettings, closed: (() -> Void)? = nil) -> ProfileSettingsWindow.Host {
            let settings = s
            return .init(hasActiveSession: { _ in false },
                         isDefault: { settings.launchProfileID == $0.uuidString },
                         setDefault: { id, on in var s = BrowserSettings.load(); s.launchProfileID = on ? id.uuidString : nil; s.save() },
                         accepted: { $0 == "warp" ? settings.warpEULAAccepted == true : settings.phishingConsentAccepted == true },
                         accept: { what in var s = BrowserSettings.load(); if what == "warp" { s.warpEULAAccepted = true } else { s.phishingConsentAccepted = true }; s.save() },
                         saved: { p in print("saved \(p.name)") },
                         closed: closed)
        }
    }

    /// The updater by hand (tests): the feed, the download, the checks.
    struct Update: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Check for an update (and with --install, install it).",
                                                        shouldDisplay: false)
        @Option(help: "The feed (https; file: for tests).")
        var feed: String?
        @Option(help: "The current version (default: the installed one).")
        var current: String?
        @Option(help: "The program whose signer an update must have (default: this one).")
        var own: String?
        @Flag(help: "Download and check the installer.")
        var download = false
        @Flag(help: "Then run it.")
        var install = false

        func run() async throws {
            let cur = current ?? Updater.installedVersion
            print("current: \(cur ?? "(not installed)")")
            guard let r = try await Updater.check(current: cur, feed: feed ?? Updater.feedURL, allowFile: feed != nil) else {
                print("no update"); return
            }
            print("update: \(r.version) at \(r.url.absoluteString)")
            guard download || install else { return }
            let path = try await Updater.download(r, own: own ?? CommandLine.arguments[0])
            print("downloaded and checked: \(path)")
            if install { print(Updater.install(path) ? "installing" : "the installer didn't start") }
        }
    }

    struct Image: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "The browser's guest image.",
                                                        subcommands: [Build.self, Download.self, Personalize.self, VerifyCatalog.self])
    }

    /// Setup's Personalize stage by hand (tests).
    struct Personalize: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Add what the published image can't carry (Google Chrome, Cloudflare WARP).",
                                                        shouldDisplay: false)
        @Argument(help: "The image's directory.") var image: String

        func run() async throws {
            try await ImagePersonalize.run(image.replacingOccurrences(of: "\\", with: "/")) { f, s in
                print("\(Int(f * 100))% \(s)")
                fflush(stdout)
            }
        }
    }

    /// The published image (BROMURE_IMAGE_CATALOG_BASE: another catalog
    /// root, e.g. a local server in tests; its catalogs may be unsigned, as
    /// on macOS).
    struct Download: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Download the published browser image (amd64).")
        @Option(help: "Where the image goes.")
        var output: String = BrowserPaths.imageDir

        func run() async throws {
            print("catalog: \(ImageDownload.store.refreshURL.absoluteString)")
            guard let img = await ImageDownload.available() else {
                throw ValidationError("no published image (or its catalog didn't verify)")
            }
            print("image \(img.version) (\(img.uuid)): \(ImageDownload.bytes(img)) bytes")
            var last = ""
            try await ImageDownload.download(img, to: output) { line in
                // Percentages: one line per 10%.
                let key = line.replacingOccurrences(of: #"\d(\d)?%$"#, with: "", options: .regularExpression)
                if line.hasSuffix("0%") || !line.hasSuffix("%") || key != last { print(line); fflush(stdout) }
                last = key
            }
        }
    }

    /// The amd64 catalog's signature, by the app's own verifier (tests of
    /// scripts/make-browser-catalog.py).
    struct VerifyCatalog: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Check an amd64 catalog's signature.", shouldDisplay: false)
        @Argument var file: String
        @Option(help: "The Ed25519 public key (base64; default: the pinned one).")
        var publicKey: String?

        func run() throws {
            guard let data = FileManager.default.contents(atPath: file) else { throw ValidationError("can't read \(file)") }
            let c = try ImageCatalog.parse(data)
            let ok = ImageCatalogStore.isSignatureValid(c, magic: ImageDistribution.browserAmd64.signingMagic,
                                                        publicKeyBase64: publicKey ?? ImageCatalogStore.pinnedPublicKeyBase64)
            print(ok ? "valid" : "INVALID")
            if !ok { throw ExitCode(1) }
        }
    }

    struct Build: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Build the browser image locally (amd64), in an installer VM.")

        @Option(help: "Where the image goes.")
        var output: String = BrowserPaths.imageDir

        @Option(help: "The installer image (the agentic-coding image's directory: base.img, vmlinuz, initrd.img, cmdline).")
        var installer: String = BrowserPaths.acImageDir

        @Option(help: "The browser's vm-setup directory (Sources/SandboxEngine/Resources/vm-setup).")
        var vmSetup: String?

        @Option(help: "The image's disk size, GiB.")
        var diskGiB: Int = 12

        @Flag(help: "Copy the installer's console to stdout.")
        var verbose = false

        func run() async throws {
            guard let setup = vmSetup ?? BrowserPaths.findVMSetup() else {
                throw ValidationError("no vm-setup found: pass --vm-setup")
            }
            var o = BrowserImageBake.Options(outputDir: output, installerImageDir: installer, vmSetupDir: setup,
                                             imageVersion: LinuxImageVersion.current)
            o.diskGiB = diskGiB
            let verbose = self.verbose
            let t0 = Date()
            try await BrowserImageBake.bake(o, progress: { line in
                print("[\(Int(Date().timeIntervalSince(t0)))s] \(line)")
                fflush(stdout)
            }, output: { data in
                if verbose { FileHandle.standardOutput.write(data) }
            })
        }
    }
}

extension BromureBrowser {
    struct Run: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Open a disposable browser session in a window.")

        @Option(help: "The browser image's directory.")
        var image: String = BrowserPaths.imageDir

        @Option(help: "The window's initial size.")
        var width: UInt32 = 1280
        @Option var height: UInt32 = 800

        @Option(help: "The page to open.")
        var url: String?

        @Option(help: "Close the session after this many seconds (0: when the window closes).")
        var seconds: Int = 0

        @Flag(help: "3D through VirGL (virglrenderer on the host's OpenGL).")
        var virgl = false

        @Flag(help: "Share the clipboard (text) with the session.")
        var clipboard = false

        @Flag(help: "No sound card.")
        var noAudio = false

        @Flag(help: "Chromium's own tab strip and toolbar instead of the window's.")
        var noNativeTabs = false

        @Flag(help: "The microphone: the session gets an audio input.")
        var microphone = false

        @Flag(help: "The camera (BROMURE_TEST_CAMERA=1: a test pattern instead).")
        var webcam = false

        @Flag(help: "Files dropped on the window go into the session.")
        var uploads = false

        @Flag(help: "Files the session downloads come out (to Downloads/Bromure).")
        var downloads = false

        @Option(help: "Write the screen to this BMP every 10 seconds (diagnostics).")
        var snapshot: String?

        @Option(help: .hidden)
        var typeAfter: Int = 0
        @Option(help: .hidden)
        var type: String?
        @Option(help: .hidden)
        var resizeTo: String?
        @Option(help: .hidden)
        var clickAt: String?
        /// With BROMURE_DEBUG_CLAUDE: a command for the guest's shell agent
        /// (after --type-after + 5 s), its output logged.
        @Option(help: .hidden)
        var guestCmd: String?
        @Option(help: .hidden)
        var automationPort: UInt16 = 0
        @Flag(help: .hidden)
        var pasteTest = false
        @Option(help: .hidden)
        var tabTest: String?
        @Option(help: .hidden)
        var uploadFile: String?
        @Option(help: "A profile's settings (by name) instead of the flags.")
        var profile: String?

        func run() async throws {
            // Per-monitor DPI aware: the window's pixels are the display's,
            // and the guest renders at the display's scale.
            _ = SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2)
            let dpi = GetDpiForSystem()
            _ = dpi
            let scale = BrowserSession.Options.windowsScale()
            let id = String(UInt32.random(in: 0...UInt32.max), radix: 16)
            var o = BrowserSession.Options(imageDir: image, runDir: BrowserPaths.localAppData + "/bromure/s/" + id)
            o.width = UInt32((Double(width) * scale).rounded())
            o.height = UInt32((Double(height) * scale).rounded())
            o.displayScale = scale
            o.url = url
            o.virgl = virgl
            o.clipboard = clipboard
            o.audio = !noAudio
            o.canUpload = uploads
            o.canDownload = downloads
            o.microphone = microphone
            o.webcam = webcam
            var badge: EdgeChrome.ProfileBadge?
            if let name = profile {
                guard let p = ProfileStore.shared.all().first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
                    throw ValidationError("no profile named \(name)")
                }
                o.apply(p)
                badge = .init(name: p.name, color: profileARGB(p.color))
            }
            o.nativeChrome = !noNativeTabs
            let session = BrowserSession(o)
            let (closed, closing) = AsyncStream<Void>.makeStream()
            let window = BrowserWindow(session: session, title: "Bromure Web", width: o.width, height: o.height) {
                closing.yield()
            }
            session.window = window
            // The profile's avatar on the toolbar, as the app shows it.
            if let badge { window.configureChrome = { $0.profile = badge } }
            do { try await session.start() } catch { await session.stop(); throw error }
            window.show()
            if let text = type {
                let delay = typeAfter
                Task {
                    try? await Task.sleep(for: .seconds(delay))
                    // Ctrl+L, then the text.
                    session.key(29, down: true); session.key(38, down: true); session.key(38, down: false); session.key(29, down: false)
                    try? await Task.sleep(for: .milliseconds(300))
                    session.type(text)
                }
            }
            if let r = resizeTo {
                let p = r.split(separator: "x").compactMap { UInt32($0) }
                Task {
                    try? await Task.sleep(for: .seconds(max(1, typeAfter)))
                    if p.count == 2 { session.resize(width: p[0], height: p[1]) }
                }
            }
            // The automation API on this one session (tests).
            if automationPort > 0 {
                let srv = AutomationServer(port: automationPort)
                srv.log = { session.log($0) }
                srv.profiles = { ProfileStore.shared.all() }
                srv.sessions = {
                    let p = session.options.profile
                    return [.init(id: session.automationID, profileName: p?.name ?? "Session", profileID: p?.id.uuidString ?? "",
                                  cdp: session.cdp, trace: session.recording)]
                }
                _ = srv.start()
            }
            if let cmd = guestCmd {
                Task {
                    try? await Task.sleep(for: .seconds(max(1, typeAfter) + 5))
                    let out = session.debugShell?.run(cmd) ?? "(no debug shell: set BROMURE_DEBUG_CLAUDE)"
                    session.log("guest $ \(cmd)\n\(out)")
                }
            }
            if let c = clickAt {
                let p = c.split(separator: ",").compactMap { Double($0) }
                Task {
                    try? await Task.sleep(for: .seconds(max(1, typeAfter)))
                    guard p.count == 2 else { return }
                    session.pointer(x: p[0], y: p[1], buttons: 0)
                    try? await Task.sleep(for: .milliseconds(100))
                    session.pointer(x: p[0], y: p[1], buttons: 1)
                    try? await Task.sleep(for: .milliseconds(80))
                    session.pointer(x: p[0], y: p[1], buttons: 0)
                }
            }
            if let path = uploadFile {
                Task {
                    try? await Task.sleep(for: .seconds(max(1, typeAfter)))
                    session.files?.upload([path])
                    // Then open the guest's copy in the browser.
                    try? await Task.sleep(for: .seconds(2))
                    session.key(29, down: true); session.key(38, down: true); session.key(38, down: false); session.key(29, down: false)
                    try? await Task.sleep(for: .milliseconds(300))
                    session.type("file:///home/chrome/" + (path as NSString).lastPathComponent + "\n")
                }
            }
            if let address = tabTest {
                Task {
                    try? await Task.sleep(for: .seconds(max(1, typeAfter)))
                    // Ctrl+T in the guest (its window manager hands it to the host).
                    session.key(29, down: true); session.key(20, down: true); session.key(20, down: false); session.key(29, down: false)
                    try? await Task.sleep(for: .seconds(2))
                    window.testEnterAddress(address)
                }
            }
            if pasteTest {
                let delay = typeAfter
                Task {
                    // Ctrl+L, Ctrl+V, Enter; later Ctrl+L, Ctrl+C.
                    func chord(_ k: Int) {
                        session.key(29, down: true); session.key(k, down: true); session.key(k, down: false); session.key(29, down: false)
                    }
                    try? await Task.sleep(for: .seconds(max(1, delay)))
                    chord(38)
                    try? await Task.sleep(for: .milliseconds(400))
                    chord(47)
                    try? await Task.sleep(for: .milliseconds(400))
                    session.key(28, down: true); session.key(28, down: false)
                    try? await Task.sleep(for: .seconds(8))
                    chord(38)
                    try? await Task.sleep(for: .milliseconds(400))
                    chord(46)
                    session.log("paste test: copied the address bar")
                }
            }
            if let snapshot {
                Task { while true { try? await Task.sleep(for: .seconds(10)); session.snapshot(to: snapshot) } }
            }
            if seconds > 0 {
                Task { try? await Task.sleep(for: .seconds(seconds)); closing.yield() }
            }
            for await _ in closed { break }
            session.log("closing the session")
            await session.stop()
        }
    }
}

/// The browser's directories on Windows.
enum BrowserPaths {
    static var localAppData: String {
        ProcessInfo.processInfo.environment["LOCALAPPDATA"].map { $0.replacingOccurrences(of: "\\", with: "/") }
            ?? NSHomeDirectory() + "/AppData/Local"
    }
    static var imageDir: String { localAppData + "/bromure/browser-image" }
    static var acImageDir: String { localAppData + "/bromure-ac/state/bromure-ac/image" }

    /// vm-setup in the source tree this runs from, or above the current directory.
    static func findVMSetup() -> String? {
        let rel = "Sources/SandboxEngine/Resources/vm-setup"
        // Installed: beside the program.
        let beside = (CommandLine.arguments[0] as NSString).deletingLastPathComponent.replacingOccurrences(of: "\\", with: "/")
        if FileManager.default.fileExists(atPath: beside + "/vm-setup/setup.sh") { return beside + "/vm-setup" }
        var candidates = [FileManager.default.currentDirectoryPath]
        candidates.append((CommandLine.arguments[0] as NSString).deletingLastPathComponent)
        for start in candidates {
            var dir = start.replacingOccurrences(of: "\\", with: "/")
            for _ in 0..<10 {
                let p = dir + "/" + rel
                if FileManager.default.fileExists(atPath: p + "/setup.sh") { return p }
                let up = (dir as NSString).deletingLastPathComponent
                if up == dir { break }
                dir = up
            }
        }
        return nil
    }
}

/// LinuxImageManager.imageVersion (macOS); the Windows build's own stamp
/// until that file builds here.
enum LinuxImageVersion {
    static let current = "504"
}
