import AppKit
import BrowserBridges
import Foundation
import Security
@preconcurrency import SandboxEngine
@preconcurrency import Virtualization

// Owns the ephemeral sidecar browser VM for one workspace (agentic web
// browser, phase 2). Boots/claims an Alpine+Chromium VM via SandboxEngine's
// VMPool + EphemeralDisk (CoW), mounts its framebuffer into the pane, and
// tears it all down on close. One instance per workspace (keyed by
// Profile.id), always ephemeral. See docs/plans/browser-pane.md.
//
// Native-chrome mode (phase 3a): Chromium's own tab strip/omnibox are cropped
// out of the framebuffer and the host BrowserPane chrome is the browser's
// chrome. Navigation currently uses the serial launch path; CDP-driven tab
// control, the full key monitor, MCP, and the devtools button land in phases
// 3c-e.
//
// Runtime-untested: nested virtualization isn't available in the dev sandbox,
// so this is build-verified only; it runs for real on a Mac host.

@MainActor
final class WorkspaceBrowserController {
    enum State: Equatable {
        case idle
        case booting
        case running
        /// VM paused in memory (collapsed >10s) — resumes on demand.
        case suspended
        /// Provisioning/boot failed; the pane shows `message`.
        case failed(String)
    }

    /// Collapsed (not visible) this long → suspend the VM in memory.
    private static let suspendAfter: TimeInterval = 10
    /// Collapsed this long → tear the VM down entirely.
    private static let shutdownAfter: TimeInterval = 300

    private(set) var state: State = .idle
    /// True while `installImageThenStart` awaits the shared image
    /// installer — cleared by `stop()` so a teardown mid-download can't
    /// boot a VM for a closed pane when the install completes.
    private var installWait = false

    private let model: BrowserPaneModel
    private var pool: VMPool?
    private var warm: VMPool.WarmVM? {
        didSet {
            // Fat-client mode: the SOCKS forwarder admits this VM by its
            // lease (see FatClient.BrowserPeers) while it's ours.
            guard oldValue?.macAddress != warm?.macAddress else { return }
            loopback?.setPeer(mac: warm?.macAddress)
            guard remoteProxy != nil else { return }
            if let old = oldValue?.macAddress { FatClient.BrowserPeers.remove(old) }
            if let new = warm?.macAddress { FatClient.BrowserPeers.add(new) }
        }
    }
    private var vmView: VZVirtualMachineView?
    /// True once the guest's tab-agent has connected (Chromium is up). Gates
    /// `isReady` (agent tools) and the framebuffer reveal: before it, the VZ
    /// scanout is the black boot console / bare X root.
    private var guestConnected = false
    /// When the framebuffer was mounted — `isReady` falls back to "ready"
    /// after `guestConnectGrace` even if tab-agent never connects (an older
    /// image), so the gate can only delay a tool call, never strand it.
    private var attachedAt: Date?
    private static let guestConnectGrace: TimeInterval = 30
    /// Reveal the framebuffer anyway after this long (placeholder fallback).
    private static let revealFallback: TimeInterval = 20
    private var revealFallbackWork: DispatchWorkItem?
    /// Pane-resize → explicit display reconfigure (B18), debounced.
    private var frameObserver: NSObjectProtocol?
    private var displaySyncWork: DispatchWorkItem?
    /// The cropper the VZ view is mounted in (its bounds = the visible page
    /// area) and the chrome inset baked into the scanout — the inputs to
    /// BrowserDisplaySizing.layout.
    private weak var cropper: NativeChromeCropper?
    private var deviceInset = 0
    /// Native-tabs bridge (vsock 5810) — the shared machinery that streams the
    /// guest's tab list/favicons and drives navigate/activate/close/back/…
    private var tabBridge: TabBridge?
    /// CDP driver (vsock 5200) for screenshot/eval/page-text — what TabBridge
    /// can't do. Exposed for the browser MCP server + devtools.
    private(set) var cdp: BrowserCDP?
    /// LAN port the guest `cdp-lan-forwarder` listens on (→ Chromium loopback
    /// 9222). The workspace VM's MCP drives CDP here over VM↔VM TCP so the host
    /// stays out of the CDP path (host-driven CDP wedged the VZ main queue).
    static let cdpLanPort = 9223
    /// Per-boot handshake secret for the CDP LAN forwarder — generated when the
    /// browser config is built, handed to config-agent (forwarder) and to the
    /// workspace VM's MCP client via `cdpLANEndpoint()`. Never baked.
    private var cdpLANSecret: String?
    /// Network trace (vsock 5900) — the guest trace extension's request log,
    /// backing browser_network. Nil until the VM attaches.
    private var trace: TraceBridge?
    /// File-transfer bridge (vsock 5100) — pushes chosen-file bytes into the
    /// guest. Backs the file picker; nil unless uploads are allowed.
    private var fileTransferBridge: FileTransferBridge?
    /// File-picker bridge (vsock 5600) — the guest's `<input type=file>` click
    /// arrives here; we show a host NSOpenPanel and send the pick via
    /// fileTransferBridge. Runs locally in both local and fat-client modes
    /// (the browser VM is always local), so the panel opens on the user's Mac.
    private var filePickerBridge: FilePickerBridge?
    /// Default landing page for a fresh ephemeral browser — blank, so an
    /// agent-driven navigate reuses the tab with no homepage flash, and a
    /// manual open starts clean.
    private let homePage = "about:blank"

    /// The workspace this browser belongs to — keys its persistent profile disk.
    private let workspaceID: UUID

    /// When true, Chromium's user-data-dir lives on an encrypted per-workspace
    /// disk so logins/cookies survive teardown (set from Profile.browserPersistent).
    let persistent: Bool

    /// Per-workspace browser capability toggles (Settings → Browser). Applied
    /// at boot; changing any requires a browser restart to take effect.
    struct Permissions: Equatable {
        var allowUploads = true
        var allowDownloads = true
        var webcam = false
        var microphone = false
    }
    let permissions: Permissions

    /// Fat-client remote mode: route the browser VM's traffic to the remote
    /// workspace subnet through the fat client's SOCKS forwarder. When set, the
    /// browser switch is pinned to `FatClient.browserSwitchOctet` (so the gateway
    /// is the known `browserSwitchGateway`) and Chromium boots with a PAC that
    /// sends `subnetCIDR` → `SOCKS5 browserSwitchGateway:socksPort`, DIRECT else.
    struct RemoteProxy: Equatable {
        let subnetCIDR: String
        let socksPort: Int
    }

    /// Non-nil in fat-client mode; drives the pinned switch + PAC (see above).
    private let remoteProxy: RemoteProxy?

    init(model: BrowserPaneModel, workspaceID: UUID, persistent: Bool,
         permissions: Permissions = .init(),
         remoteProxy: RemoteProxy? = nil,
         loopback: MachineLoopbackProxy? = nil, fatClient: Bool = false) {
        self.model = model
        self.workspaceID = workspaceID
        self.persistent = persistent
        self.permissions = permissions
        self.remoteProxy = remoteProxy
        self.loopback = loopback
        self.pinsSwitch = remoteProxy != nil || fatClient
    }

    /// The browser of a machine with no VM: `localhost` is that machine's
    /// (nil for a workspace's, whose server the browser reaches by address).
    private let loopback: MachineLoopbackProxy?
    /// A fat client's browser VMs are on the pinned switch.
    private let pinsSwitch: Bool

    /// Let pages reach these ports of the machine's localhost.
    func openLocalPorts(_ ports: [Int]) { loopback?.open(ports) }

    /// Per-workspace persistent browser profile dir (shared into the guest as
    /// Chromium's user-data-dir when `persistent`):
    /// `~/Library/Application Support/BromureAC/browser-profiles/<id>/image/`.
    static func browserProfileImageDir(for id: UUID) -> URL {
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport
            .appendingPathComponent("BromureAC", isDirectory: true)
            .appendingPathComponent("browser-profiles", isDirectory: true)
            .appendingPathComponent(id.uuidString, isDirectory: true)
            .appendingPathComponent("image", isDirectory: true)
    }

    // MARK: - Image resolution (shared / AC-owned)

    /// The three files the browser VM boots from, all in one storage dir
    /// (LinuxImageManager derives them from `storageDir`).
    private static let bootFiles = ["linux-base.img", "vmlinuz", "initrd"]

    /// AC-owned browser storage dir: `~/Library/Application Support/BromureAC/browser`.
    /// Used when AC downloads its own image (phase 2b). Ephemeral CoW clones
    /// live in the temp dir regardless, so we never write into the shared dir.
    static var browserStorageDir: URL {
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport
            .appendingPathComponent("BromureAC", isDirectory: true)
            .appendingPathComponent("browser", isDirectory: true)
    }

    // Internal (not private): BrowserImageInstaller reports image
    // presence with the same check.
    static func hasAllBootFiles(in dir: URL) -> Bool {
        let fm = FileManager.default
        return bootFiles.allSatisfy {
            fm.fileExists(atPath: dir.appendingPathComponent($0).path)
        }
    }

    private static var hasImage: Bool {
        hasAllBootFiles(in: VMConfig.defaultStorageDirectory) || hasAllBootFiles(in: browserStorageDir)
    }

    /// Pick the storage dir that has a complete boot set: Bromure Web's shared
    /// dir if present, else AC's own (downloaded) dir. nil when neither is
    /// complete. The pool only READS these; clones go to temp, so sharing the
    /// Web dir never writes into it.
    private func resolveStorageDir() -> URL? {
        let shared = VMConfig.defaultStorageDirectory   // ~/…/Bromure
        let acDir = Self.browserStorageDir
        // The fat-client browser prefers AC's OWN image copy: it must carry the
        // config-agent PAC support the tunnel relies on, and AC can update it
        // (BrowserImageInstaller) independently of Bromure Web's shared image.
        if remoteProxy != nil, Self.hasAllBootFiles(in: acDir) {
            print("[browser] fat-client: using AC-owned browser image dir: \(acDir.path)")
            return acDir
        }
        // Shared first, unless AC's own copy is newer than a stale shared one
        // (Bromure Web not updated yet) — same policy Settings › Browser shows.
        let sharedVersion = BrowserImageInstaller.stampedVersion(in: shared)
        let acVersion = BrowserImageInstaller.stampedVersion(in: acDir)
        switch BrowserImageInstaller.resolve(
            sharedComplete: Self.hasAllBootFiles(in: shared), sharedVersion: sharedVersion,
            acComplete: Self.hasAllBootFiles(in: acDir), acVersion: acVersion) {
        case .sharedWithBromureWeb:
            print("[browser] using shared Bromure image dir: \(shared.path) (v\(sharedVersion.map(String.init) ?? "?"))")
            return shared
        case .downloadedByAC:
            print("[browser] using AC-owned browser image dir: \(acDir.path) (v\(acVersion.map(String.init) ?? "?"), shared v\(sharedVersion.map(String.init) ?? "–"))")
            return acDir
        case nil:
            break
        }
        let fm = FileManager.default
        let missing = Self.bootFiles.filter {
            !fm.fileExists(atPath: shared.appendingPathComponent($0).path)
        }
        print("[browser] no complete image — shared dir \(shared.path) missing: \(missing.joined(separator: ", "))")
        return nil
    }

    // MARK: - Lifecycle

    /// Boot the ephemeral browser and mount its framebuffer. Idempotent while
    /// already booting/running.
    func start() {
        guard state == .idle else {
            print("[browser] start ignored (state=\(state))")
            return
        }
        guard let storageDir = resolveStorageDir() else {
            // Phase 2b: no image anywhere — ask before downloading it
            // (prebuilt from dl.bromure.io/browser-images/, postinstall +
            // personalisation applied), then boot. An install already
            // running (Settings, another workspace) is joined silently.
            promptOrJoinInstall()
            return
        }
        state = .booting
        model.hasFramebuffer = false
        model.actionLabel = nil
        model.installPrompt = false
        model.imageInstall = nil
        model.placeholderStatus = NSLocalizedString("Booting browser…", comment: "")

        // Fat client: bring the switch up with the pin first, so the PAC
        // below names the gateway the VM will really have.
        // A machine's browser: its proxy is named by the gateway too.
        if remoteProxy != nil || loopback != nil {
            VMNetSwitch.shared.configure(ascendingSubnet: false, bridgePeers: true,
                                         pinnedOctet: pinsSwitch ? FatClient.browserSwitchOctet : nil)
            if !VMNetSwitch.shared.startIfNeeded() {
                FatClientLog.log("browser: the VM switch didn't start — the PAC falls back to \(FatClient.browserSwitchGateway)")
            }
        }
        let config = browserConfig()
        // isolatePeers: false → the browser VM shares the workspace VMs' subnet
        // (VMNetSwitch.shared, peer bridging on) so the agent and the browser
        // can reach each other. requireImageVersion: false → boot Bromure Web's
        // shared image whatever its version stamp (AC doesn't rebuild it).
        // Fat-client mode pins the switch to a known octet so the gateway (=
        // the PAC's SOCKS host) is deterministic before boot.
        let pool = VMPool(config: config, storageDir: storageDir,
                          isolatePeers: false, requireImageVersion: false,
                          pinnedOctet: pinsSwitch ? FatClient.browserSwitchOctet : nil,
                          experimentalGPU: false)
        self.pool = pool

        // Persistent profiles: an encrypted per-workspace disk holds Chromium's
        // user-data-dir so logins/cookies survive teardown. Failure to set it up
        // degrades gracefully to ephemeral rather than blocking the browser.
        var profileImageDir: URL?
        var profileDiskKey: String?
        if persistent {
            let imageDir = Self.browserProfileImageDir(for: workspaceID)
            let diskURL = imageDir.appendingPathComponent("profile.img")
            do {
                try FileManager.default.createDirectory(at: imageDir, withIntermediateDirectories: true)
                if !ProfileDisk.diskExists(at: diskURL) {
                    try ProfileDisk.createDisk(profileID: workspaceID, at: diskURL)
                    print("[browser] created persistent profile disk at \(diskURL.path)")
                }
                profileImageDir = imageDir
                profileDiskKey = try ProfileDisk.keyForProfile(id: workspaceID)
            } catch {
                print("[browser] persistent disk setup failed — ephemeral fallback: \(error)")
            }
        }
        let claimProfileID: UUID? = profileImageDir != nil ? workspaceID : nil
        print("[browser] booting \(profileImageDir != nil ? "persistent" : "ephemeral") "
            + "browser VM (storageDir=\(storageDir.path))")

        Task { [weak self] in
            // Boot explicitly first so the real error surfaces — claim()
            // swallows warmUp() failures (`try?`) and only logs the generic
            // "no warm VM available".
            do {
                try await pool.warmUp()
            } catch {
                print("[browser] warmUp failed: \(error)")
                guard self?.pool === pool else { return }   // stopped meanwhile
                self?.fail(String(
                    format: NSLocalizedString("The browser VM did not start: %@", comment: ""),
                    "\(error)"))
                return
            }
            // Persistent → the per-workspace encrypted disk is shared in as
            // Chromium's user-data-dir; ephemeral → no share, nothing survives.
            let warm = await pool.claim(config: config, profileID: claimProfileID,
                                        profileImageDir: profileImageDir,
                                        profileDiskKey: profileDiskKey)
            guard let self else {
                if let warm { await Self.tearDown(warm) }
                return
            }
            // stop() mid-boot (pane closed, mirror window closed, quit) drops
            // `pool`. Attaching now would revive a VM on a stopped controller
            // that nothing tears down any more — discard it instead.
            guard self.pool === pool else {
                print("[browser] stopped during boot — discarding the claimed VM")
                if let warm { await Self.tearDown(warm) }
                return
            }
            guard let warm else {
                print("[browser] claim returned nil after warmUp — see [VMPool] logs")
                self.fail(NSLocalizedString("The browser VM did not start (claim failed).", comment: ""))
                return
            }
            print("[browser] claim ok (vm state=\(warm.vm.state.rawValue)) — attaching view")
            self.attach(warm)
        }
    }

    /// The ephemeral browser config. nativeChrome on: Chromium's own tab
    /// strip/omnibox are cropped out of the framebuffer and our host chrome
    /// (BrowserPane) is the browser's chrome. Clipboard + file transfer +
    /// automation on so ⌘C/⌘V bridge to the host (SPICE vdagent) and CDP
    /// (needed by native-chrome tab state, and phases 3c-e) are available.
    private func browserConfig() -> VMConfig {
        let scale = VMConfig.resolvedDisplayScale()
        // Fresh per-boot secret for the CDP LAN forwarder (VM↔VM CDP). Stored so
        // `cdpLANEndpoint()` can hand the same value to the workspace VM's MCP.
        let cdpSecret = Self.randomCDPSecret()
        cdpLANSecret = cdpSecret
        // Lock the forwarder to the paired workspace VM's LAN IP (the switch ACL
        // is the robust layer; this is belt-and-suspenders with the secret). The
        // workspace VM booted first, so it already holds a DHCP lease.
        let cdpAllowedIP = VMNetSwitch.shared.leasedIP(
            forMAC: MACBindings.shared.macAddress(for: workspaceID))
        // Fat-client mode: a PAC routes the remote workspace subnet through the
        // SOCKS forwarder (at the pinned gateway); DIRECT otherwise. Local mode
        // connects straight out (directConnection).
        // The SOCKS host is the gateway of the switch the VM will really be
        // on (started above). The pin to 192.168.127.x doesn't always hold —
        // the switch is one per process and may already be up on another
        // subnet, or the host may already use 192.168.127 — and a PAC naming
        // an address nothing answers gives ERR_PROXY_CONNECTION_FAILED.
        let proxyHost = VMNetSwitch.shared.subnet?.startAddressString ?? FatClient.browserSwitchGateway
        if let rp = remoteProxy {
            NSLog("[bromure-ac] browser PAC: %@ → SOCKS5 %@:%d (VM switch %@)", rp.subnetCIDR, proxyHost,
                  rp.socksPort, VMNetSwitch.shared.subnet?.cidrString ?? "not up")
        }
        let pacB64: String? = remoteProxy.flatMap { rp in
            FatClientPAC.script(routes: [.init(cidr: rp.subnetCIDR,
                                               proxyHost: proxyHost,
                                               proxyPort: rp.socksPort)])
                .flatMap { Data($0.utf8).base64EncodedString() }
        }
        var config = VMConfig(
            homePage: homePage,
            // No GPU acceleration (no host-GPU Metal renderer, Chromium runs
            // --disable-gpu): WebGL below falls back to SwiftShader on the CPU.
            enableGPU: false,
            // AC presents Apple's VZ scanout, not the custom Metal surfaces.
            enableMetalRenderer: false,
            // WebGL/WebGPU on (software GL via SwiftShader): the agent frequently
            // needs to view a WebGL/canvas app it just built. Without this the
            // guest config-agent passes --disable-webgl --disable-3d-apis.
            enableWebGL: true,
            // Per-workspace permission toggles (Settings → Browser). The host
            // file-transfer bridge carries bytes both ways — uploads (host→guest)
            // and downloads (the guest file-agent pushes files that land in its
            // ~/Downloads) — so keep it (and file-agent) alive if either is on.
            enableFileTransfer: permissions.allowUploads || permissions.allowDownloads,
            enableClipboardSharing: true,
            // Camera/microphone are off by default. Turning either on keeps
            // WebRTC enabled (the webrtc-block extension loads only when BOTH
            // are off) and exposes that host device to the browser.
            enableWebcam: permissions.webcam,
            enableMicrophone: permissions.microphone,
            directConnection: pacB64 == nil,   // no proxy — Chromium connects straight out
            // Let the workspace VM drive CDP over vmnet TCP (VM↔VM), host out of
            // the loop. VMPool honours this only on the switch (NAT), where a
            // VMNetSwitch ACL restricts the forwarder port to the paired VM.
            exposeCDPOverLAN: true,
            cdpSecret: cdpSecret,
            cdpLanPort: Self.cdpLanPort,
            cdpAllowedIP: cdpAllowedIP,
            proxyPacBase64: pacB64,
            // "Allow file downloads" off ⇒ block all downloads in the guest.
            blockDownloads: !permissions.allowDownloads,
            enableAutomation: true,
            nativeChrome: true,
            nativeChromeInset: VMConfig.defaultNativeChromeInset(forDisplayScale: scale),
            // Level 2 (headers) loads the trace extension so the agent can read
            // the network log (browser_network). It uses only chrome.webRequest,
            // so — unlike level 3 — it never attaches chrome.debugger and can't
            // fight our own CDP connection over port 9222.
            traceLevel: .headers
        )
        config.loopbackProxy = loopback.map { "\(proxyHost):\($0.port)" }
        return config
    }

    /// A fresh 256-bit hex token for the CDP LAN forwarder handshake.
    private static func randomCDPSecret() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// Where the workspace VM's MCP client reaches this browser VM's CDP over
    /// the vmnet LAN (VM↔VM TCP): the browser VM's leased IP, the forwarder
    /// port, and the per-boot secret. Nil until the VM has a DHCP lease and a
    /// secret (i.e. it booted with CDP-over-LAN). The host is not in the data
    /// path — this only tells the workspace VM where to connect.
    func cdpLANEndpoint() -> (ip: String, port: Int, secret: String)? {
        guard let mac = warm?.macAddress, let secret = cdpLANSecret,
              let ip = VMNetSwitch.shared.leasedIP(forMAC: mac) else { return nil }
        return (ip, Self.cdpLanPort, secret)
    }

    private func attach(_ warm: VMPool.WarmVM) {
        self.warm = warm
        // Gate this browser VM's CDP forwarder port to the paired workspace VM
        // only (switch-level, unspoofable-by-honest-peers) — defense-in-depth
        // over the forwarder's per-boot secret.
        if let browserMAC = warm.macAddress {
            VMNetSwitch.shared.allowCDPPeer(
                browserMAC: browserMAC,
                clientMAC: MACBindings.shared.macAddress(for: workspaceID))
        }
        let view = VZVirtualMachineView()
        view.virtualMachine = warm.vm
        view.automaticallyReconfiguresDisplay = true
        // Keep capturing ⌘-keys so ⌘C/⌘V (and other in-page chords) reach
        // Chromium — paired with the SPICE clipboard bridge this makes
        // host↔guest copy/paste work. Tradeoff vs. Web's native-chrome key
        // monitor: ⌘Q/⌘Tab are also captured while this view has focus (click
        // the terminal/sidebar to regain them). The full monitor + CDP-driven
        // tab shortcuts land with phase 3c.
        view.capturesSystemKeys = true
        self.vmView = view
        // Native chrome: crop Chromium's own chrome out of the top of the
        // framebuffer; the host BrowserPane chrome is the only chrome. The
        // device inset must match the one baked into the config's scanout.
        let deviceInset = VMConfig.defaultNativeChromeInset(
            forDisplayScale: VMConfig.resolvedDisplayScale())
        let cropper = NativeChromeCropper()
        cropper.clip(view, deviceInset: deviceInset)
        self.cropper = cropper
        self.deviceInset = deviceInset
        model.framebufferContainer.mount(cropper)
        // Mounted (VZ needs the view in the window to size the scanout) but
        // NOT revealed: until Chromium is up the scanout is the black boot
        // console, so the themed placeholder stays on top (B16).
        model.framebufferContainer.alphaValue = 0   // AppKit-side too: never show black
        model.hasFramebuffer = true
        model.framebufferRevealed = false
        model.placeholderStatus = NSLocalizedString("Booting browser…", comment: "")
        guestConnected = false
        attachedAt = Date()
        state = .running
        let fallback = DispatchWorkItem { [weak self] in
            guard let self, self.state == .running || self.state == .suspended else { return }
            if !self.model.framebufferRevealed {
                print("[browser] guest not connected after \(Int(Self.revealFallback))s — revealing framebuffer anyway")
            }
            self.revealFramebuffer()
        }
        revealFallbackWork = fallback
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.revealFallback, execute: fallback)
        // Keep the guest display matched to the pane (B18): VZ's automatic
        // reconfigure can lose a size during the burst of pane-width changes
        // while the pane opens, leaving the guest wider than the pane (page
        // clipped on the right). Re-assert the final size once it settles.
        view.postsFrameChangedNotifications = true
        frameObserver = NotificationCenter.default.addObserver(
            forName: NSView.frameDidChangeNotification, object: view, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.applyOverscanMode()
                self?.scheduleDisplaySync()
            }
        }

        // Native-tabs bridge: the guest's tab-agent (started by native-chrome
        // mode) connects on vsock 5810 and streams the tab list; our host
        // chrome drives it. Chromium already opens on the config home page.
        if let socketDevice = warm.vm.socketDevices.first as? VZVirtioSocketDevice {
            wireTabBridge(TabBridge(socketDevice: socketDevice))
            // CDP driver shares the same vsock device (different port, 5200).
            cdp = BrowserCDP(socketDevice: socketDevice)
            cdp?.activeTab = { [weak self] in self?.model.tabBar.activeTab?.id }
            // Network trace: the guest trace-agent (native-messaging → vsock
            // 5900) streams the request log into an in-memory SQLite store the
            // browser_network MCP tool queries. Ephemeral, like the VM.
            trace = TraceBridge(socketDevice: socketDevice, inMemory: true)
            // File transfer (vsock 5100) carries bytes BOTH ways: uploads
            // (host→guest, driven by the file-picker on 5600) and downloads
            // (guest→host — the guest file-agent pushes anything that lands in
            // its ~/Downloads). Bring the bridge up if either is allowed.
            if permissions.allowUploads || permissions.allowDownloads {
                let ft = FileTransferBridge(socketDevice: socketDevice)
                fileTransferBridge = ft
                // Uploads: the file-picker extension dials 5600 on every
                // `<input type=file>` click; without this host listener the
                // dialog silently no-ops.
                if permissions.allowUploads {
                    let fp = FilePickerBridge(socketDevice: socketDevice)
                    fp.onSendFile = { [weak self] url in self?.fileTransferBridge?.sendFile(url: url) }
                    filePickerBridge = fp
                }
                // Downloads: stream guest-pushed files straight to the host's
                // ~/Downloads and surface them in the toolbar's downloads popover.
                if permissions.allowDownloads {
                    model.downloads.attach(bridge: ft)
                }
            }
        } else {
            print("[browser] no vsock device — tabs/navigation disabled")
        }
        print("[browser] view attached; network \(warm.networkReady ? "ready" : "pending")")
    }

    private func wireTabBridge(_ bridge: TabBridge) {
        tabBridge = bridge
        let bar = model.tabBar
        bridge.onTabsChanged = { [weak self] tabs in
            bar.setTabs(tabs)
            // First tab list = Chromium's window is mapped and painting.
            if !tabs.isEmpty { self?.guestDidComeUp() }
        }
        bridge.onConnected = { [weak self] in
            guard let self else { return }
            self.guestConnected = true
            print("[browser] guest tab-agent connected")
        }
        bridge.onShortcut = { [weak self] key in
            switch key {
            case "t":
                // ⌘T with the browser focused (Openbox grabs it in the guest and
                // bounces it back): a browser tab. Anywhere else ⌘T is a shell.
                bar.onNewTab?()
            case "w": if let id = bar.activeTab?.id { bar.onClose?(id) }
            case "r": if let id = bar.activeTab?.id { bar.onReload?(id) }
            case "l": bar.pendingFocusOnActiveChange = true   // ⌘L → focus the address bar
            default: break
            }
        }
        // Host chrome (NativeTabBarModel) → guest, via the bridge. onNavigate
        // gets the raw address-bar text; normalize it to a URL/search.
        bar.onNavigate = { [weak self, weak bar] raw in
            let url = BrowserPaneModel.normalize(raw)
            self?.loopback?.open(url: url)
            if let id = bar?.activeTab?.id {
                bar?.beginNavigating(id)
                bridge.navigate(id: id, url: url)
            } else {
                bridge.newTab(url: url)
            }
        }
        bar.onBack = { id in bridge.back(id: id) }
        bar.onForward = { id in bridge.forward(id: id) }
        bar.onReload = { id in bridge.reload(id: id) }
        bar.onNewTab = {
            bridge.newTab(url: "")
            bar.pendingFocusOnActiveChange = true   // land the cursor in the new tab's URL bar
        }
        bar.onActivate = { [weak bar] id in
            bar?.markActiveLocally(id)   // optimistic; the guest echo confirms
            bridge.activate(id: id)
        }
        bar.onClose = { [weak self] id in self?.closeTab(id) }
        bar.onDevTools = { [weak self] in self?.toggleDevTools() }
        // Site-info popover's on-demand certificate fetch.
        bar.fetchCertificate = { origin in await bridge.fetchCertificate(origin: origin) }
    }

    // MARK: - Browser tools (MCP surface)
    //
    // navigate/tabs/history go through TabBridge; screenshot/eval/text through
    // BrowserCDP. `isReady` gates calls before the guest agents connect.

    /// Why the browser won't come up by itself, in words for the agent that
    /// waits for it: it isn't installed yet, or it failed to start.
    var startProblem: String? {
        if case .failed(let why) = state {
            return "The browser couldn't start: \(why) The user can choose Retry in this workspace's browser pane in Bromure."
        }
        if installWait {
            return "Bromure is downloading its browser to the user's computer. Try again in a few minutes."
        }
        if state == .idle, !Self.hasImage {
            return "Bromure's browser isn't installed on the user's computer yet. Ask them to open this workspace's "
                + "browser pane in Bromure (the globe button) and install it, then try again."
        }
        return nil
    }

    var isReady: Bool {
        guard state == .running, tabBridge != nil, vmAlive else { return false }
        // Don't hand the agent a browser whose Chromium (and CDP forwarder)
        // isn't up yet — that produced "[Errno 111] Connection refused" on a
        // screenshot right after the first navigate (B17).
        return BrowserReadiness.isReady(guestConnected: guestConnected,
                                        attachedAt: attachedAt, now: Date(),
                                        grace: Self.guestConnectGrace)
    }

    /// Chromium reported its first tabs: reveal the framebuffer shortly
    /// after (one paint), and resync the display size now that the guest's
    /// resize-watcher is certainly running.
    private func guestDidComeUp() {
        guestConnected = true
        guard !model.framebufferRevealed else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.revealFramebuffer()
        }
        scheduleDisplaySync()
    }

    private func revealFramebuffer() {
        revealFallbackWork?.cancel(); revealFallbackWork = nil
        guard model.hasFramebuffer, !model.framebufferRevealed else { return }
        model.framebufferContainer.alphaValue = 1
        model.framebufferRevealed = true
        model.placeholderStatus = ""
    }

    // MARK: - Display size (B18)

    private func scheduleDisplaySync() {
        displaySyncWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.syncDisplaySize()
            // Verify once more after the guest had time to apply it.
            let again = DispatchWorkItem { [weak self] in self?.syncDisplaySize() }
            self.displaySyncWork = again
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: again)
        }
        displaySyncWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: w)
    }

    /// The scanout layout for the pane as it is now (nil mid-collapse).
    private func currentDisplayLayout() -> BrowserDisplaySizing.Layout? {
        guard let view = vmView, let window = view.window else { return nil }
        let area = cropper?.bounds.size ?? view.bounds.size
        return BrowserDisplaySizing.layout(
            cropperSize: area, backingScale: window.backingScaleFactor,
            guestScale: VMConfig.resolvedDisplayScale(), deviceInset: deviceInset)
    }

    /// Narrower than Chromium's minimum window (B18): VZ must stop matching
    /// the scanout to the view (we drive a larger one and VZ scales it into
    /// the view), and the cropper's chrome clip shrinks by the same factor.
    /// Wide enough: VZ's own automatic reconfigure takes over again.
    private func applyOverscanMode() {
        guard let view = vmView, let layout = currentDisplayLayout() else { return }
        let overscanned = layout.isOverscanned
        if view.automaticallyReconfiguresDisplay == overscanned {
            view.automaticallyReconfiguresDisplay = !overscanned
        }
        cropper?.overscan = layout.overscan
    }

    /// Reconfigure the guest scanout to the pane's layout when VZ's current
    /// display size disagrees (VZ main-queue API; we're on main).
    private func syncDisplaySize() {
        guard state == .running, let view = vmView, view.window != nil,
              let vm = warm?.vm, vm.state == .running,
              let display = vm.graphicsDevices.first?.displays.first else { return }
        applyOverscanMode()
        guard let target = currentDisplayLayout()?.framebuffer,
              BrowserDisplaySizing.needsReconfigure(current: display.sizeInPixels, target: target)
        else { return }
        print("[browser] display \(Int(display.sizeInPixels.width))x\(Int(display.sizeInPixels.height)) "
            + "→ \(Int(target.width))x\(Int(target.height)) (pane resize, overscan "
            + "\(String(format: "%.2f", cropper?.overscan ?? 1)))")
        do { try display.reconfigure(sizeInPixels: target) }
        catch { print("[browser] display reconfigure failed: \(error)") }
    }

    private var vmAlive: Bool {
        guard let s = warm?.vm.state else { return false }
        return s == .running || s == .paused
    }

    /// Ensure the browser is up: boot if idle, resume if suspended, reboot if
    /// the previous VM died (e.g. the user closed the last tab and the guest
    /// powered off). Counts as activity, so it cancels the idle timers.
    func ensureRunning() {
        cancelIdleTimers()
        if state != .idle, state != .suspended, !vmAlive { stop() }   // dead VM → reboot
        switch state {
        case .idle: start()
        case .suspended: resume()
        default: break
        }
    }

    func tabs() -> [TabInfo] { model.tabBar.tabs }

    func navigate(_ raw: String) {
        let url = BrowserPaneModel.normalize(raw)
        loopback?.open(url: url)
        // Reuse the current tab. On a fresh cold boot Chromium has already
        // opened the home-page tab but tab-agent may not have reported it yet;
        // wait briefly so we navigate THAT tab instead of opening a duplicate.
        Task { @MainActor [weak self] in
            for _ in 0..<80 {   // ~8s
                guard let self, self.tabBridge != nil else { return }
                if let id = self.model.tabBar.activeTab?.id {
                    self.model.tabBar.beginNavigating(id)
                    self.tabBridge?.navigate(id: id, url: url)
                    return
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            self?.tabBridge?.newTab(url: url)   // no tab appeared — open one
        }
    }

    /// Toggle Chromium DevTools by synthesizing F12 straight to the VM view —
    /// host-side, so it doesn't depend on the guest tab-agent's chord
    /// allowlist (which is baked into the image and may not include F12).
    private func toggleDevTools() {
        guard let view = vmView, let window = view.window else { return }
        _ = window.makeFirstResponder(view)
        let ch = String(UnicodeScalar(0xF70F)!)   // NSF12FunctionKey
        let keyCode: UInt16 = 0x6F                 // kVK_F12
        let ts = ProcessInfo.processInfo.systemUptime
        if let down = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ts, windowNumber: window.windowNumber, context: nil,
            characters: ch, charactersIgnoringModifiers: ch, isARepeat: false, keyCode: keyCode) {
            view.keyDown(with: down)
        }
        if let up = NSEvent.keyEvent(with: .keyUp, location: .zero, modifierFlags: [],
            timestamp: ts, windowNumber: window.windowNumber, context: nil,
            characters: ch, charactersIgnoringModifiers: ch, isARepeat: false, keyCode: keyCode) {
            view.keyUp(with: up)
        }
    }

    func newTab(_ raw: String) {
        let url = raw.isEmpty ? "" : BrowserPaneModel.normalize(raw)
        loopback?.open(url: url)
        tabBridge?.newTab(url: url)
    }
    func activateTab(_ id: String) { model.tabBar.markActiveLocally(id); tabBridge?.activate(id: id) }
    /// Close a tab. Closing the LAST tab would quit Chromium and power off the
    /// browser VM, so open a fresh tab first to keep the browser alive.
    func closeTab(_ id: String) {
        if model.tabBar.tabs.count <= 1 { tabBridge?.newTab(url: "") }
        tabBridge?.close(id: id)
    }
    func back() { if let id = model.tabBar.activeTab?.id { tabBridge?.back(id: id) } }
    func forward() { if let id = model.tabBar.activeTab?.id { tabBridge?.forward(id: id) } }
    func reload() { if let id = model.tabBar.activeTab?.id { tabBridge?.reload(id: id) } }

    func screenshot(fullPage: Bool) async throws -> Data {
        guard let cdp else { throw BrowserCDP.CDPError.notReady }
        return try await cdp.screenshot(fullPage: fullPage)
    }
    func evaluate(_ js: String) async throws -> Any? {
        guard let cdp else { throw BrowserCDP.CDPError.notReady }
        return try await cdp.evaluate(js)
    }
    func pageText() async throws -> String {
        guard let cdp else { throw BrowserCDP.CDPError.notReady }
        return try await cdp.pageText()
    }
    func click(selector: String) async throws -> Bool {
        guard let cdp else { throw BrowserCDP.CDPError.notReady }
        return try await cdp.click(selector: selector)
    }
    func fill(selector: String, value: String) async throws -> Bool {
        guard let cdp else { throw BrowserCDP.CDPError.notReady }
        return try await cdp.fill(selector: selector, value: value)
    }
    func type(selector: String, text: String, clear: Bool, submit: Bool) async throws {
        guard let cdp else { throw BrowserCDP.CDPError.notReady }
        try await cdp.type(selector: selector, text: text, clear: clear, submit: submit)
    }
    func pressKey(_ key: String) async throws {
        guard let cdp else { throw BrowserCDP.CDPError.notReady }
        try await cdp.pressKey(key)
    }
    func html(selector: String) async throws -> String {
        guard let cdp else { throw BrowserCDP.CDPError.notReady }
        return try await cdp.html(selector: selector)
    }
    func links(selector: String) async throws -> String {
        guard let cdp else { throw BrowserCDP.CDPError.notReady }
        return try await cdp.links(selector: selector)
    }
    func waitFor(selector: String, timeoutMs: Int) async throws {
        guard let cdp else { throw BrowserCDP.CDPError.notReady }
        try await cdp.waitFor(selector: selector, timeoutMs: timeoutMs)
    }

    // MARK: - Network trace (browser_network)

    /// Recorded network requests matching `filter`, oldest first.
    func networkEvents(filter: TraceFilter) -> [TraceEvent] {
        trace?.store.queryEvents(filter: filter) ?? []
    }
    /// Distinct hostnames seen, for the network summary.
    func networkHostnames() -> [String] { trace?.distinctHostnames() ?? [] }
    /// Drop the recorded requests (fresh baseline before an action).
    func clearNetwork() { trace?.clearTrace() }

    // MARK: - Console (browser_console)

    /// Register the console-capture hook (idempotent). Called before the first
    /// navigate so page-load errors land in the buffer.
    func ensureConsoleHook() async { await cdp?.ensureConsoleHook() }
    func consoleLogs(clear: Bool) async throws -> [[String: Any]] {
        guard let cdp else { throw BrowserCDP.CDPError.notReady }
        return try await cdp.consoleLogs(clear: clear)
    }

    // MARK: - Element picker

    /// The most recently picked element's CSS selector (button or MCP driven).
    private(set) var lastPickedSelector: String?

    /// Arm the picker and return the element the user clicks (or nil).
    /// MCP-only: the agent calls `browser_pick_element` to ask the user
    /// which element they mean, and the {selector,tag,text} comes back as
    /// the tool result. There is no host-initiated picker — that flow had
    /// no clear call-to-action and the MCP round-trip is the whole point.
    func pickElement() async throws -> [String: Any]? {
        guard let cdp else { throw BrowserCDP.CDPError.notReady }
        let picked = try await cdp.pickElement()
        if let sel = picked?["selector"] as? String, !sel.isEmpty { lastPickedSelector = sel }
        return picked
    }

    // (No host-initiated picker — see pickElement() above.)

    // MARK: - Collapse lifecycle (suspend / shutdown / resume)

    private(set) var isVisible = false
    private var suspendWork: DispatchWorkItem?
    private var shutdownWork: DispatchWorkItem?

    /// Called by the window when this workspace's browser becomes shown/hidden
    /// (pane opened/closed, or the workspace selected/deselected). Visible →
    /// resume/boot and cancel timers; hidden → arm the suspend + shutdown
    /// timers. An MCP tool call resolves through `ensureRunning`, which also
    /// resumes, so agent activity keeps a collapsed-but-in-use browser alive.
    /// `teardownWhenHidden` distinguishes WHY the browser became hidden:
    /// true (default) — the sidebar was collapsed: suspend after 10s AND
    /// tear down after 5min. false — the pane is still open but another
    /// workspace is selected: suspend after 10s only; the VM stays
    /// resumable indefinitely (switching back, a click, or an MCP call
    /// restores it instantly).
    func setVisible(_ v: Bool, teardownWhenHidden: Bool = true) {
        isVisible = v
        if v {
            cancelIdleTimers()
            switch state {
            case .suspended: resume()
            case .idle: start()
            default: break
            }
        } else {
            armIdleTimers(includeShutdown: teardownWhenHidden)
        }
    }

    private func armIdleTimers(includeShutdown: Bool) {
        cancelIdleTimers()
        guard state == .running || state == .suspended else { return }
        let s = DispatchWorkItem { [weak self] in
            guard let self, !self.isVisible else { return }
            self.suspend()
        }
        suspendWork = s
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.suspendAfter, execute: s)
        guard includeShutdown else { return }
        let d = DispatchWorkItem { [weak self] in
            guard let self, !self.isVisible else { return }
            print("[browser] collapsed \(Int(Self.shutdownAfter))s — shutting down")
            self.stop()
        }
        shutdownWork = d
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.shutdownAfter, execute: d)
    }

    private func cancelIdleTimers() {
        suspendWork?.cancel(); suspendWork = nil
        shutdownWork?.cancel(); shutdownWork = nil
    }

    /// Pause the VM in memory (not to disk). Keeps the ephemeral disk +
    /// bridges; resume brings it back instantly.
    private func suspend() {
        guard state == .running, let warm, warm.vm.state == .running else { return }
        state = .suspended
        model.placeholderStatus = ""
        print("[browser] collapsed \(Int(Self.suspendAfter))s — suspending VM")
        let vm = warm.vm
        Task { @MainActor in
            do { try await vm.pause() }
            catch { print("[browser] suspend failed: \(error)") }
        }
    }

    /// Resume a suspended VM.
    private func resume() {
        guard state == .suspended, let warm else { return }
        state = .running
        print("[browser] resuming suspended VM")
        let vm = warm.vm
        Task { @MainActor [weak self] in
            do { try await vm.resume() }
            catch { print("[browser] resume failed: \(error)"); self?.stop() }
        }
    }

    /// Tear the browser VM down and clear the pane. Idempotent. (An
    /// in-flight image download is NOT cancelled — it's shared app-wide
    /// state; only this pane's wait on it ends.)
    func stop() {
        cancelIdleTimers()
        installWait = false
        guestConnected = false
        attachedAt = nil
        revealFallbackWork?.cancel(); revealFallbackWork = nil
        displaySyncWork?.cancel(); displaySyncWork = nil
        if let frameObserver { NotificationCenter.default.removeObserver(frameObserver) }
        frameObserver = nil
        model.hasFramebuffer = false
        model.framebufferRevealed = false
        model.framebufferContainer.alphaValue = 1
        model.placeholderStatus = ""
        model.imageInstall = nil
        model.installPrompt = false
        model.actionLabel = nil
        model.tabBar.setTabs([])
        model.framebufferContainer.unmountAll()
        tabBridge?.stop()
        tabBridge = nil
        cdp?.stop()
        cdp = nil
        trace?.stop()
        trace = nil
        filePickerBridge?.stop()
        filePickerBridge = nil
        model.downloads.detach()
        fileTransferBridge?.stop()
        fileTransferBridge = nil
        vmView?.virtualMachine = nil
        vmView = nil
        if let warm {
            self.warm = nil
            Task { await Self.tearDown(warm) }
        }
        // The pool can still hold a VM: one mid-boot, or its unclaimed pool VM
        // when claim() booted a dedicated one. Dropping the reference alone
        // orphans it (a live VZ VM nobody stops) — shut the pool down.
        if let pool { Task { await pool.shutdown() } }
        pool = nil
        state = .idle
    }

    /// True while this workspace still owns a booted browser VM. Quit consults
    /// it: a browser VM alone must still take the `.terminateLater` path.
    /// Booting counts: the pool is mid-boot on a VZ VM that quit must shut down.
    var hasLiveVM: Bool { warm != nil || (pool != nil && state == .booting) }

    /// `stop()`, but *awaiting* the VM teardown instead of detaching it.
    ///
    /// `stop()` hands `tearDown` to a fire-and-forget `Task`, which is fine
    /// mid-session but never runs when the process is on its way out — the same
    /// trap `InferenceService.killIfRunning()` documents. Quitting that way
    /// orphans a live VZ VM, so VZ's messenger finds the host gone and trips
    /// `handle_unresponsive_connection`. Quit must await this instead.
    func stopAndWait() async {
        let live = warm
        let ownPool = pool
        warm = nil          // so stop() doesn't also detach a teardown
        pool = nil          // ditto for the pool shutdown, awaited below
        stop()
        if let live { await Self.tearDown(live) }
        // A boot still in flight: shutdown() makes the pool retire the VM it's
        // booting instead of handing it out (and the boot task above discards
        // anything claimed after stop()).
        if let ownPool { await ownPool.shutdown() }
    }

    /// No image anywhere: show the consent card in the pane placeholder
    /// ("download the browser, ~500 MB?") and only start the install on
    /// accept. An install that's already running — accepted here earlier,
    /// started from Settings, or by another workspace — is joined without
    /// re-asking (the Settings button and a prior accept ARE the consent).
    private func promptOrJoinInstall() {
        if BrowserImageInstaller.shared.phase == .running {
            installImageThenStart()
            return
        }
        guard !model.installPrompt else { return }   // card already up
        state = .idle
        model.hasFramebuffer = false
        model.imageInstall = nil
        model.actionLabel = nil
        model.placeholderStatus = ""
        model.installPrompt = true
        model.onAcceptInstall = { [weak self] in
            guard let self else { return }
            self.model.installPrompt = false
            self.installImageThenStart()
        }
        model.onDeclineInstall = { [weak self] in
            guard let self else { return }
            self.model.installPrompt = false
            self.model.placeholderStatus = NSLocalizedString(
                "The browser isn't installed.",
                comment: "Pane placeholder after declining the browser download")
            self.model.actionLabel = NSLocalizedString(
                "Install the Browser…",
                comment: "Pane placeholder button to re-offer the browser download")
            self.model.onAction = { [weak self] in self?.start() }
        }
    }

    /// Download the browser image via the shared installer, then boot.
    /// Every trigger funnels here (accepted prompt, MCP ensureRunning,
    /// other workspaces) and joins the same in-flight install; the
    /// Settings → Browser button shows the same progress through the
    /// same installer.
    private func installImageThenStart() {
        state = .booting
        installWait = true
        model.hasFramebuffer = false
        model.actionLabel = nil
        model.installPrompt = false
        model.placeholderStatus = ""
        model.imageInstall = BrowserImageInstaller.shared
        print("[browser] no image — downloading via BrowserImageInstaller")
        Task { [weak self] in
            let ok = await BrowserImageInstaller.shared.ensureInstalled()
            guard let self, self.installWait else { return }   // torn down meanwhile
            self.installWait = false
            self.model.imageInstall = nil
            self.state = .idle
            if ok {
                self.start()
            } else {
                self.fail(BrowserImageInstaller.shared.lastError
                    ?? NSLocalizedString("The browser image could not be downloaded.",
                                         comment: "browser image download failed"))
            }
        }
    }

    /// Re-attempt after a failure (the pane placeholder's Retry button).
    func retry() {
        guard case .failed = state else { return }
        state = .idle
        start()
    }

    func failForTests(_ message: String) { fail(message) }

    private func fail(_ message: String) {
        state = .failed(message)
        model.hasFramebuffer = false
        model.imageInstall = nil
        model.placeholderStatus = message
        model.actionLabel = NSLocalizedString("Retry", comment: "Browser pane retry button")
        model.onAction = { [weak self] in self?.retry() }
    }

    // MARK: - Helpers

    /// Mirror of VMPool.tearDown (private there): stop the VM, close pipes,
    /// destroy the ephemeral disk, release the MAC and network filter.
    nonisolated private static func tearDown(_ warm: VMPool.WarmVM) async {
        if let mac = warm.macAddress {
            VMNetSwitch.shared.clearCDPPeer(browserMAC: mac)
            MACAddressPool.shared.release(mac)
        }
        warm.networkFilter?.stop()
        if warm.vm.state == .running || warm.vm.state == .paused {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async { warm.vm.stop { _ in cont.resume() } }
            }
        }
        warm.serialOutput.fileHandleForReading.readabilityHandler = nil
        try? warm.serialOutput.fileHandleForReading.close()
        try? warm.serialOutput.fileHandleForWriting.close()
        try? warm.serialInput.fileHandleForReading.close()
        try? warm.serialInput.fileHandleForWriting.close()
        try? warm.ephemeralDisk.destroy()
    }
}

// MARK: - Pure policies (unit-tested)

/// When the browser counts as ready for agent tools.
enum BrowserReadiness {
    /// Ready once the guest tab-agent connected (Chromium up), or — so an image
    /// whose tab-agent never connects can't strand the agent — once `grace`
    /// has elapsed since the framebuffer was attached.
    static func isReady(guestConnected: Bool, attachedAt: Date?, now: Date,
                        grace: TimeInterval) -> Bool {
        if guestConnected { return true }
        guard let attachedAt else { return false }
        return now.timeIntervalSince(attachedAt) >= grace
    }
}

/// Guest scanout sizing for the browser pane.
enum BrowserDisplaySizing {
    /// Smallest scanout we ask for (a collapsing pane passes through tiny sizes).
    static let minSize = CGSize(width: 320, height: 240)

    /// The pixel size to configure for a view of `backing` device pixels:
    /// rounded down to even dimensions, nil while the view is too small to be
    /// a real layout (mid-collapse / not yet laid out).
    static func target(forBacking backing: CGSize) -> CGSize? {
        guard backing.width.isFinite, backing.height.isFinite,
              backing.width >= minSize.width, backing.height >= minSize.height else { return nil }
        let w = (Int(backing.width.rounded(.down)) / 2) * 2
        let h = (Int(backing.height.rounded(.down)) / 2) * 2
        return CGSize(width: w, height: h)
    }

    /// Reconfigure only for a real mismatch (> 2 px either way), so rounding
    /// noise never triggers a guest mode switch.
    static func needsReconfigure(current: CGSize, target: CGSize) -> Bool {
        abs(current.width - target.width) > 2 || abs(current.height - target.height) > 2
    }

    // MARK: Chromium's minimum window width (B18)

    /// Chromium refuses to make its window narrower than ~500 CSS px. A
    /// scanout narrower than that leaves the maximized window overflowing
    /// the screen (innerWidth 500 on a 392-wide screen) and the page's right
    /// side is cut off.
    static let chromiumMinCSSWidth: CGFloat = 500

    /// The browser pane's floor in points. The guest runs Chromium at the
    /// host's backing scale (VMConfig.resolvedDisplayScale), so one CSS px
    /// is one point and a pane this wide fits Chromium's minimum window.
    static let minPaneWidth: CGFloat = chromiumMinCSSWidth

    /// How much larger than the view (in device pixels) the scanout must be
    /// so Chromium's window fits: 1 when the view is wide enough; above 1
    /// the guest gets a proportionally larger display that VZ scales down
    /// into the view, so the whole page stays visible (slightly smaller)
    /// instead of being clipped.
    static func overscan(viewWidthPoints w: CGFloat, backingScale: CGFloat,
                         guestScale: Int) -> CGFloat {
        guard w.isFinite, w > 0, backingScale > 0 else { return 1 }
        let neededPixels = chromiumMinCSSWidth * CGFloat(max(guestScale, 1))
        return max(1, neededPixels / (w * backingScale))
    }

    /// The scanout for a cropper of `cropperSize` points (the visible page
    /// area) whose VZ view also carries `deviceInset` framebuffer rows of
    /// Chromium chrome above it: the visible area at `overscan` times the
    /// backing resolution, plus the chrome rows (which are framebuffer rows,
    /// so they are NOT scaled). Width and height scale by the same factor,
    /// so the scanout has the VZ view's exact aspect ratio and VZ's
    /// scale-to-fit neither letterboxes nor distorts.
    struct Layout: Equatable {
        /// Scanout size in guest device pixels.
        var framebuffer: CGSize
        /// Framebuffer pixels per view device pixel (≥ 1).
        var overscan: CGFloat
        /// True when the scanout differs from the view's own backing size:
        /// VZ's automatic reconfigure must be OFF or it shrinks it back.
        var isOverscanned: Bool { overscan > 1.0001 }
    }

    static func layout(cropperSize: CGSize, backingScale: CGFloat,
                       guestScale: Int, deviceInset: Int) -> Layout? {
        guard backingScale > 0 else { return nil }
        let k = overscan(viewWidthPoints: cropperSize.width,
                         backingScale: backingScale, guestScale: guestScale)
        let raw = CGSize(width: cropperSize.width * backingScale * k,
                         height: cropperSize.height * backingScale * k + CGFloat(deviceInset))
        guard var fb = target(forBacking: raw) else { return nil }
        if k > 1 {
            // Round the width UP so Chromium's minimum always fits (499.5
            // CSS px would still clip a pixel column).
            let needed = chromiumMinCSSWidth * CGFloat(max(guestScale, 1))
            fb.width = max(fb.width, (needed / 2).rounded(.up) * 2)
        }
        return Layout(framebuffer: fb, overscan: k)
    }
}
