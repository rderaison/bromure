import ACWindows
import CVirtioGPU
import Foundation
import Glibc
import SandboxEngine
import WinSDK

/// One disposable browser session: a VM from the browser image (a
/// differencing disk over its base, thrown away after), its own network
/// (the switch behind the uplink, as a workspace's), the virtio-gpu the
/// window presents, the guest's input agents, and the claim-time config
/// config-agent.py waits for (vsock 5000).
final class BrowserSession: @unchecked Sendable {
    struct Options {
        var imageDir: String
        var runDir: String
        var width: UInt32 = 1280
        var height: UInt32 = 800
        var cpus = 4
        var memoryMiB = 4096
        var url: String?
        var softwareGL = true
        var virgl = false
        /// Clipboard sharing (macOS's enableClipboardSharing: off unless asked).
        var clipboard = false
        /// The guest's device scale: Windows' display scale, in quarters (1.25, 1.5, ...).
        var displayScale = 1.0

        /// Windows' display scale for this process, in quarter steps.
        /// (BROMURE_DISPLAY_SCALE overrides it: tests, or a preference.)
        static func windowsScale() -> Double {
            if let s = ProcessInfo.processInfo.environment["BROMURE_DISPLAY_SCALE"].flatMap(Double.init), s >= 1, s <= 4 {
                return (s * 4).rounded() / 4
            }
            return max(1, (Double(GetDpiForSystem()) / 96 * 4).rounded() / 4)
        }
        /// The sound card (virtio-snd to WASAPI).
        var audio = true
        /// The microphone (an input stream; macOS's enableMicrophone, off by default).
        var microphone = false
        /// Native tabs (macOS's nativeChrome, on by default): the window draws
        /// the tab strip and toolbar and hides Chromium's (the top
        /// `chromeInset` rows of the guest's display).
        var nativeChrome = true
        /// macOS's VMConfig.nativeChromeCSSHeight, in device pixels.
        /// 87 CSS px: Chromium's toolbar is 86, then a separator row and a
        /// dark row (at 1.5: rows 129 and 130) before the page.
        var chromeInset: UInt32 { nativeChrome ? UInt32((87 * displayScale).rounded(.up)) : 0 }
        /// Booted ahead of its window (the app's warm VM): its config waits
        /// for claim(), as macOS's VMPool hands a pre-booted VM its profile.
        var warm = false
        /// File transfer (macOS's canUpload / canDownload: off by default).
        var canUpload = false
        var canDownload = false
        /// The camera (macOS's enableWebcam: off by default).
        var webcam = false
        var verbose = false
        /// The profile the session runs (macOS's: its settings make the
        /// guest's config; a persistent one has its disk).
        var profile: BrowserProfile?

        /// The options a profile's settings give (the devices it needs;
        /// GuestConfig takes the rest from it).
        mutating func apply(_ p: BrowserProfile) {
            profile = p
            let s = p.settings
            virgl = s.enableGPU && s.enableMetalRenderer
            clipboard = s.enableClipboardSharing
            audio = s.enableAudio
            microphone = s.enableMicrophone && s.enableAudio
            canUpload = s.canUpload
            canDownload = s.canDownload
            nativeChrome = s.nativeChrome
            webcam = s.enableWebcam
        }

        /// Whether a VM booted for `self` (a warm one) can serve `other`:
        /// the same devices and no disk of its own.
        func hardwareMatches(_ other: Options) -> Bool {
            virgl == other.virgl && audio == other.audio && microphone == other.microphone
                && nativeChrome == other.nativeChrome && clipboard == other.clipboard
                && canUpload == other.canUpload && canDownload == other.canDownload && webcam == other.webcam
                && other.profile?.settings.persistent != true
        }
    }

    private(set) var options: Options
    private(set) var machine: HcsMachine?
    private(set) var gpu: OpaquePointer?
    private(set) var sound: OpaquePointer?
    private var passt: PasstUplink?
    private var sw: InterimSwitch?
    /// The profile's Network Isolation, between the switch and the uplink.
    private var filter: FilteredUplink?
    private var port: DgramPort?
    private let mac = "52:54:00:b0:\(String(format: "%02x:%02x", UInt8.random(in: 0...255), UInt8.random(in: 0...255)))"
    var window: BrowserWindow?
    private(set) var clipboard: SpiceClipboard?
    private(set) var files: FileTransfer?
    /// The guest's file-picker requests (with file transfer on).
    private(set) var picker: FilePicker?
    /// The link sender's and phishing guard's ports (the guest uses them
    /// when its profile turns them on).
    private var bridges: [JSONLinePort] = []
    private var passkeys: Passkeys?
    /// The automation API's id for this session, and its DevTools connections.
    let automationID = UUID().uuidString
    private(set) var cdp: CDPPool?
    private(set) var recording: SessionRecording?
    private(set) var webcam: Webcam?
    /// Cloudflare WARP's switch (the guest's warp-agent).
    private(set) var warp: WarpLink?
    /// The guest's debug shell (BROMURE_DEBUG_CLAUDE only).
    private(set) var debugShell: DebugShell?
    /// "Open in another profile" from the guest (a URL).
    var onOpenInProfile: ((String) -> Void)?
    private(set) var tabs: TabLink?
    private var configServer: Thread?
    private var configFD: Int32 = -1
    private let lock = NSLock()
    private let claimed = DispatchSemaphore(value: 0)
    private var pointerFD: Int32 = -1
    private var inputFD: Int32 = -1

    init(_ options: Options) { self.options = options }

    private let started = Date()

    func log(_ s: String) {
        let line = String(format: "[session %6.2fs] ", Date().timeIntervalSince(started)) + s + "\n"
        FileHandle.standardError.write(Data(line.utf8))
    }

    // MARK: Start

    func start() async throws {
        let fm = FileManager.default
        let img = options.imageDir
        for f in ["base.vhdx", "vmlinuz", "initrd.img"] where !fm.fileExists(atPath: img + "/" + f) {
            throw ValidationErrorText("the browser image has no \(f) in \(img): run `bromure-browser image build`")
        }
        try? fm.removeItem(atPath: options.runDir)
        try fm.createDirectory(atPath: options.runDir, withIntermediateDirectories: true)

        var c = MachineConfig(
            name: "bromure-browser",
            kernel: img + "/vmlinuz", initrd: img + "/initrd.img",
            cmdline: "console=ttyS0 root=LABEL=root rootfstype=ext4 rw net.ifnames=0 quiet",
            baseImage: img + "/base.vhdx", overlay: options.runDir + "/system.img",
            vsockCID: 3, runDirectory: options.runDir)
        c.cpus = options.cpus
        c.memoryMiB = options.memoryMiB
        c.serialLog = options.runDir + "/console.log"
        c.macAddress = mac
        // A persistent profile's disk: the second SCSI disk (sdb).
        if let p = options.profile, p.settings.persistent {
            c.extraDisks = [.init(path: try ProfileStore.shared.diskPath(for: p))]
        }

        // The network: the uplink behind a switch of our own (its DHCP).
        let passt = try await PasstUplink.start(PasstUplink.Config(logPath: options.runDir + "/passt.log"))
        self.passt = passt
        let filter = FilteredUplink(passt)
        filter.log = { [weak self] in self?.log($0) }
        self.filter = filter
        let sw = InterimSwitch(uplink: filter, mtu: { _ in 1500 })
        self.sw = sw
        let (port, peer) = try DgramPort.pair(name: "browser")
        self.port = port
        sw.attach(port, mac: mac)
        c.network = .datagram(peerFD: peer)

        // The claim-time config (config-agent connects to host port 5000).
        try startConfigServer(path: options.runDir + "/v.sock_5000")
        if options.nativeChrome {
            let link = TabLink(log: { [weak self] in self?.log($0) })
            try link.start(runDir: options.runDir)
            tabs = link
        }
        if options.canUpload || options.canDownload {
            let ft = FileTransfer(canUpload: options.canUpload, canDownload: options.canDownload, log: { [weak self] in self?.log($0) })
            // The claimed profile's VirusTotal settings (a warm VM gets its profile at claim).
            ft.scanPolicy = { [weak self] in
                guard let s = self?.options.profile?.settings, s.virusTotalEnabled,
                      let key = s.virusTotalAPIKey, !key.isEmpty else { return nil }
                return .init(scanner: VirusTotal(key: key), blockThreats: s.blockThreats, blockUnscannable: s.blockUnscannable)
            }
            ft.notice = { title, text, warning in Tray.notify(title: title, text: text, warning: warning) }
            try ft.start(runDir: options.runDir)
            files = ft
            // The guest's extension takes <input type=file> whenever file
            // transfer is on: it gets the Open dialog, or "cancelled".
            let fp = FilePicker(log: { [weak self] in self?.log($0) })
            if options.canUpload { fp.send = { [weak ft] in ft?.upload($0) } }
            fp.wake = { [weak self] in self?.window?.pickerWaiting() }
            try fp.start(runDir: options.runDir)
            picker = fp
        }

        let ls = LinkSender.port(log: { [weak self] in self?.log($0) }) { [weak self] url in self?.onOpenInProfile?(url) }
        let ph = PhishingAnalysis.port(log: { [weak self] in self?.log($0) })
        try ls.start(runDir: options.runDir)
        try ph.start(runDir: options.runDir)
        // Passkeys through Windows Hello (macOS: the credential bridge), when
        // the claimed profile asks for them.
        let pk = Passkeys(enabled: { [weak self] in self?.options.profile?.settings.keychainPasskeys == true },
                          owner: { [weak self] in self?.window?.frame },
                          log: { [weak self] in self?.log($0) },
                          onKill: { [weak self] in self?.window?.close() })
        let cp = pk.port()
        try cp.start(runDir: options.runDir)
        passkeys = pk
        // Session Recording: the guest's trace agent (on only for a profile that records).
        let rec = SessionRecording(title: options.profile?.name ?? "Bromure", log: { [weak self] in self?.log($0) })
        let tp = rec.port()
        try tp.start(runDir: options.runDir)
        recording = rec
        bridges = [ls, ph, cp, tp]
        // DevTools for the automation API (the guest's cdp-agent's pool).
        let pool = CDPPool()
        try pool.start(runDir: options.runDir)
        cdp = pool
        let wl = WarpLink(log: { [weak self] in self?.log($0) })
        try wl.start(runDir: options.runDir)
        warp = wl
        if DebugShell.enabled {
            let d = DebugShell()
            try d.start(runDir: options.runDir)
            debugShell = d
        }
        if options.webcam {
            let s = options.profile?.settings
            let size = Webcam.size(s?.webcamQuality ?? .medium)
            let cam = Webcam(width: UInt32(size.width), height: UInt32(size.height), effects: s?.webcamEffects ?? WebcamEffects(),
                             log: { [weak self] in self?.log($0) })
            cam.setDevice(s?.webcamDeviceID)
            try cam.start(runDir: options.runDir)
            webcam = cam
        }

        let vm = HcsMachine(config: c)
        await vm.setInitrdAdapter { try BrowserBootAdapter.initrd(original: $0, dest: $1) }
        var json = String(cString: bvgpu_flexible_iov_json())
        if options.audio { json += "," + String(cString: bvsnd_flexible_iov_json()) }
        let entries = try JSONSerialization.jsonObject(with: Data(("{" + json + "}").utf8)) as! [String: Any]
        await vm.addEmulatedDevice(entries: entries) { [self] sys in
            // One device host for the VM, then its devices.
            var host: UnsafeMutableRawPointer?
            let hr = bromure_hdv_host(UnsafeMutableRawPointer(try sys.rawHandle()), &host)
            guard hr == 0, let host else { throw ValidationErrorText("HDV device host: \(String(UInt32(bitPattern: hr), radix: 16))") }
            try self.createGPU(host: host)
            if self.options.audio { self.createSound(host: host) }
        }
        machine = vm
        log("starting the VM")
        try await vm.start()
        log("VM running; waiting for the guest's input agents")
        Task { await self.connectInput() }
        if options.clipboard {
            let cb = SpiceClipboard(log: { [weak self] in self?.log($0) })
            cb.onGuestText = { [weak self] in self?.window?.guestClipboardArrived() }
            clipboard = cb
            cb.connect(runDir: options.runDir)
        }
    }

    private func createSound(host: UnsafeMutableRawPointer) {
        var err = [CChar](repeating: 0, count: 256)
        sound = bvsnd_create(host, options.microphone ? 1 : 0, { ctx, line in
            let s = Unmanaged<BrowserSession>.fromOpaque(ctx!).takeUnretainedValue()
            s.log(String(cString: line!))
        }, Unmanaged.passUnretained(self).toOpaque(), &err, Int32(err.count))
        if sound == nil { log("sound: " + String(cString: err) + " (no audio)") }
    }

    private func createGPU(host: UnsafeMutableRawPointer) throws {
        var cfg = bvgpu_config(scanouts: 1, width: options.width, height: options.height + options.chromeInset,
                               enable_virgl: options.virgl ? 1 : 0)
        var cb = bvgpu_callbacks()
        cb.context = Unmanaged.passUnretained(self).toOpaque()
        cb.scanout_changed = { ctx, scanout, damage in
            let s = Unmanaged<BrowserSession>.fromOpaque(ctx!).takeUnretainedValue()
            s.window?.scanoutChanged(scanout: scanout, damage: damage)
        }
        cb.cursor_changed = { ctx, scanout, x, y, image, hx, hy in
            let s = Unmanaged<BrowserSession>.fromOpaque(ctx!).takeUnretainedValue()
            s.window?.cursorChanged(image: image, hotX: hx, hotY: hy)
        }
        cb.log = { ctx, line in
            let s = Unmanaged<BrowserSession>.fromOpaque(ctx!).takeUnretainedValue()
            s.log("gpu: " + String(cString: line!))
        }
        var err = [CChar](repeating: 0, count: 256)
        guard let g = bvgpu_create(host, &cfg, &cb, &err, Int32(err.count)) else {
            throw ValidationErrorText("virtio-gpu: " + String(cString: err))
        }
        gpu = g
        bvgpu_set_crop_top(g, options.chromeInset)
    }

    // MARK: Config

    private func configJSON() -> Data {
        var profile = options.profile ?? BrowserProfile(name: "Session")
        if options.profile == nil {
            // Flags instead of a profile (`run`): the same settings, from them.
            profile.settings.enableGPU = true
            profile.settings.enableMetalRenderer = options.virgl
            profile.settings.enableWebGL = options.virgl  // 3D: WebGL too (run --virgl, as before profiles)
            profile.settings.enableClipboardSharing = options.clipboard
            profile.settings.enableAudio = options.audio
            profile.settings.enableMicrophone = options.microphone
            profile.settings.canUpload = options.canUpload
            profile.settings.canDownload = options.canDownload
            profile.settings.nativeChrome = options.nativeChrome
            profile.settings.enableWebcam = options.webcam
        }
        var host = GuestConfig.Host()
        host.graphicsBackend = options.virgl ? "virgl" : "software"
        host.displayScale = options.displayScale
        host.nativeChrome = options.nativeChrome
        host.url = options.url
        let camSize = Webcam.size(options.profile?.settings.webcamQuality ?? .medium)
        host.webcamSize = (camSize.width, camSize.height)
        if let p = options.profile, p.settings.persistent {
            let key = p.settings.encryptOnDisk ? (try? ProfileStore.shared.diskKey(for: p)) : nil
            host.profileDisk = ("scsi-lun:1", "/home/chrome/." + p.id.uuidString, key)
        }
        let vm = profile.settings.toVMConfig(profileID: options.profile?.id)
        // The claimed profile's devices (a warm VM's were the defaults).
        webcam?.setDevice(profile.settings.webcamDeviceID)
        if let sound {
            let r = Array((profile.settings.speakerDeviceID ?? "").utf16) + [0]
            let c = Array((profile.settings.microphoneDeviceID ?? "").utf16) + [0]
            bvsnd_set_devices(sound, r, c)
        }
        recording?.configure(enabled: vm.traceLevel != .disabled, autoStart: profile.settings.traceAutoStart)
        // Its network isolation applies from now (the claimed profile's).
        filter?.set(FilteredUplink.policy(for: vm))
        if vm.isolateFromLAN || vm.allowedPorts != nil {
            log("network: isolated from the local network: \(vm.isolateFromLAN); ports: \(vm.allowedPorts ?? "any")")
        }
        let cfg = GuestConfig.build(vm, host: host)
        return (try? JSONSerialization.data(withJSONObject: cfg)) ?? Data("{}".utf8)
    }

    /// Serves config-agent's one request: a length-prefixed JSON object.
    private func startConfigServer(path: String) throws {
        try? FileManager.default.removeItem(atPath: path)
        let fd = Glibc.socket(Glibc.AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        guard fd >= 0 else { throw ValidationErrorText("config socket: errno \(errno)") }
        var addr = Glibc.sockaddr_un()
        addr.sun_family = sa_family_t(Glibc.AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { throw ValidationErrorText("socket path too long: \(path)") }
        withUnsafeMutableBytes(of: &addr.sun_path) { p in p.copyBytes(from: bytes); p[bytes.count] = 0 }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: Glibc.sockaddr.self, capacity: 1) { Glibc.bind(fd, $0, socklen_t(MemoryLayout<Glibc.sockaddr_un>.size)) }
        }
        guard rc == 0, Glibc.listen(fd, 4) == 0 else { throw ValidationErrorText("config socket bind: errno \(errno)") }
        configFD = fd
        let t = Thread { [self] in
            if options.warm { claimed.wait() }
            while true {
                let c = Glibc.accept(fd, nil, nil)
                if c < 0 { return }
                let body = configJSON()
                var len = UInt32(body.count).bigEndian
                var msg = Data(bytes: &len, count: 4)
                msg.append(body)
                msg.withUnsafeBytes { p in _ = Glibc.write(c, p.baseAddress, p.count) }
                var ok = [UInt8](repeating: 0, count: 8)
                let n = Glibc.read(c, &ok, ok.count)
                log("config delivered (\(body.count) bytes); guest said \(n > 0 ? String(decoding: ok[0..<n], as: UTF8.self) : "nothing")")
                Glibc.close(c)
            }
        }
        t.name = "config-server"
        t.start()
        configServer = t
    }

    // MARK: Input

    /// Connects to the guest's pointer (5821) and keyboard (5822) agents,
    /// retrying while the guest boots.
    private func connectInput() async {
        guard machine != nil else { return }
        for attempt in 0..<600 {
            let rid = (try? String(contentsOfFile: options.runDir + "/hcs.runtime-id", encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let rid {
                if lock.withLock({ pointerFD }) < 0 {
                    let fd = HvSocket.connect(vm: rid, port: 5821, timeoutMs: 1000)
                    if fd >= 0 { lock.withLock { pointerFD = fd }; log("pointer agent connected") }
                }
                if lock.withLock({ inputFD }) < 0 {
                    let fd = HvSocket.connect(vm: rid, port: 5822, timeoutMs: 1000)
                    if fd >= 0 { lock.withLock { inputFD = fd }; log("keyboard agent connected") }
                }
            }
            if lock.withLock({ pointerFD >= 0 && inputFD >= 0 }) {
                // Again once the guest's X runs: the input agents come up
                // before it, and a layout sent then has no display to apply
                // to. Repeated at 0, 5, 10 and 20 s (setxkbmap is idempotent).
                Task.detached { [weak self] in
                    for wait in [0, 5, 5, 10] {
                        try? await Task.sleep(for: .seconds(wait))
                        guard let self else { return }
                        self.lock.withLock { self.layoutSent = nil }
                        self.sendLayout()
                    }
                }
                return
            }
            if attempt % 30 == 29 { log("still waiting for the input agents (\(attempt + 1)s)") }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    // MARK: Match Keyboard Layout

    private var layoutSent: String?, layoutWanted: String?

    /// The window's layout ("fr", "ch:fr"...): to the guest's keyboard-agent
    /// (vsock 5006) when the profile matches layouts and it changed.
    func keyboardLayout(_ spec: String?) {
        guard let spec, options.profile?.settings.matchKeyboardLayout ?? true else { return }
        let changed = lock.withLock { () -> Bool in
            layoutWanted = spec
            return layoutSent != spec
        }
        if changed { Task.detached { [weak self] in self?.sendLayout() } }
    }

    private func sendLayout() {
        guard let spec = lock.withLock({ layoutWanted }), lock.withLock({ layoutSent }) != spec,
              let rid = (try? String(contentsOfFile: options.runDir + "/hcs.runtime-id", encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines) else { return }
        let fd = HvSocket.connect(vm: rid, port: 5006, timeoutMs: 1000)
        guard fd >= 0 else { return }  // not up yet: sent once the input agents are
        let bytes = Array((spec + "\n").utf8)
        _ = bytes.withUnsafeBytes { Glibc.write(fd, $0.baseAddress, $0.count) }
        Glibc.close(fd)
        lock.withLock { layoutSent = spec }
        log("keyboard layout: \(spec)")
    }

    private func send(_ fdKey: KeyPath<BrowserSession, Int32>, _ line: String) {
        lock.lock()
        let fd = self[keyPath: fdKey]
        lock.unlock()
        guard fd >= 0 else { return }
        let bytes = Array(line.utf8)
        let n = bytes.withUnsafeBytes { Glibc.write(fd, $0.baseAddress, $0.count) }
        if n < 0 {
            lock.lock()
            if fdKey == \BrowserSession.pointerFD { pointerFD = -1 } else { inputFD = -1 }
            lock.unlock()
            Glibc.close(fd)
            Task { await self.connectInput() }
        if options.clipboard {
            let cb = SpiceClipboard(log: { [weak self] in self?.log($0) })
            cb.onGuestText = { [weak self] in self?.window?.guestClipboardArrived() }
            clipboard = cb
            cb.connect(runDir: options.runDir)
        }
        }
    }

    func pointer(x: Double, y: Double, buttons: Int) {
        send(\.pointerFD, String(format: "{\"x\":%.6f,\"y\":%.6f,\"buttons\":%d}\n", x, y, buttons))
    }

    func key(_ code: Int, down: Bool) { send(\.inputFD, "\(down ? "d" : "u") \(code)\n") }
    func wheel(dy: Int, dx: Int) { send(\.inputFD, "w \(dy) \(dx)\n") }
    func releaseKeys() { send(\.inputFD, "r\n") }

    /// Types `text` (ASCII letters, digits, a few symbols) as key presses, for tests.
    func type(_ text: String) {
        let row1 = Array("1234567890"), keys1 = Array(2...11)
        let letters: [Character: Int] = ["q": 16, "w": 17, "e": 18, "r": 19, "t": 20, "y": 21, "u": 22, "i": 23, "o": 24,
                                         "p": 25, "a": 30, "s": 31, "d": 32, "f": 33, "g": 34, "h": 35, "j": 36, "k": 37,
                                         "l": 38, "z": 44, "x": 45, "c": 46, "v": 47, "b": 48, "n": 49, "m": 50,
                                         ".": 52, "/": 53, " ": 57, "-": 12, "\n": 28]
        for ch in text {
            var code: Int?
            var shift = false
            if let i = row1.firstIndex(of: ch) { code = keys1[i] }
            else if let c = letters[Character(ch.lowercased())] { code = c; shift = ch.isUppercase }
            else if ch == ":" { code = 39; shift = true }
            guard let code else { continue }
            if shift { key(42, down: true) }
            key(code, down: true)
            key(code, down: false)
            if shift { key(42, down: false) }
            Thread.sleep(forTimeInterval: 0.02)
        }
    }

    /// A warm session's window: its size, then the config (the guest starts
    /// its browser).
    func claim(width: UInt32, height: UInt32, url: String?, profile: BrowserProfile? = nil) {
        if let url { options.url = url }
        if let profile { options.profile = profile }
        resize(width: width, height: height)
        claimed.signal()
    }

    /// The guest's display for a view of width x height: taller by the
    /// hidden native-chrome rows.
    func resize(width: UInt32, height: UInt32) {
        guard let gpu, width >= 320, height >= 120 else { return }
        bvgpu_set_display(gpu, 0, width & ~7, height + options.chromeInset, 1)
    }

    /// The scanout as a BMP (diagnostics), and the device's counters.
    func snapshot(to path: String) {
        guard let gpu else { return }
        // A GPU-presented scanout's pixels come back with the next flush.
        bvgpu_request_readback(gpu)
        window?.repaint()
        Thread.sleep(forTimeInterval: 0.5)
        var st = bvgpu_stats()
        bvgpu_get_stats(gpu, &st)
        log("gpu stats: status \(st.status) features \(String(st.features_low, radix: 16)) commands \(st.commands) transfers \(st.transfers) (\(st.transfer_bytes / 1024) KiB) flushes \(st.flushes) interrupts \(st.interrupts) errors \(st.errors)")
        var pixels: UnsafePointer<UInt8>?
        var w: UInt32 = 0, h: UInt32 = 0, stride: UInt32 = 0
        let shown = bvgpu_lock_scanout(gpu, 0, &pixels, &w, &h, &stride) != 0
        defer { bvgpu_unlock_scanout(gpu, 0) }
        guard shown, let pixels else { log("snapshot: the scanout shows nothing"); return }
        var d = Data()
        func le32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func le16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        let size = w * h * 4
        d.append(contentsOf: [0x42, 0x4d]); le32(54 + size); le32(0); le32(54)
        le32(40); le32(w); le32(UInt32(bitPattern: -Int32(h))); le16(1); le16(32); le32(0); le32(size); le32(2835); le32(2835); le32(0); le32(0)
        for y in 0..<Int(h) { d.append(pixels + y * Int(stride), count: Int(w) * 4) }
        try? d.write(to: URL(fileURLWithPath: path))
        log("snapshot: \(w)x\(h) to \(path)")
    }

    // MARK: Stop

    func stop() async {
        if let vm = machine {
            // A profile that keeps its data: the guest powers off cleanly
            // first (Chromium writes its files, the disk is unmounted). HCS's
            // own shutdown request needs an agent this guest doesn't have.
            if options.profile?.settings.persistent == true, lock.withLock({ inputFD >= 0 }) {
                log("asking the guest to power off (its profile keeps data)")
                send(\.inputFD, "p\n")
                let t0 = Date()
                // The first of: stopped, 20 s. (Not a task group: it would
                // wait for waitUntilStopped, which can't be cancelled.)
                let (race, result) = AsyncStream<Bool>.makeStream()
                Task { _ = await vm.waitUntilStopped(); result.yield(true) }
                Task { try? await Task.sleep(for: .seconds(20)); result.yield(false) }
                var off = false
                for await v in race { off = v; break }
                log(off ? "the guest powered off in \(String(format: "%.1f", Date().timeIntervalSince(t0))) s"
                        : "the guest didn't power off in 20 s; stopping it")
            }
            _ = await vm.stop(timeout: .seconds(10))
        }
        if let gpu { bvgpu_destroy(gpu) }
        gpu = nil
        if let sound { log("sound: \(bvsnd_played_bytes(sound) / 1024) KiB played"); bvsnd_destroy(sound) }
        sound = nil
        if configFD >= 0 { Glibc.close(configFD); configFD = -1 }
        files?.stop()
        picker?.stop()
        for b in bridges { b.stop() }
        webcam?.stop()
        warp?.stop()
        debugShell?.stop()
        cdp?.stop()
        tabs?.stop()
        sw?.detach(mac: mac)
        port?.close()
        sw?.stop()
        await passt?.close()
        // The session leaves nothing behind: its disk, the boot files' copies,
        // the logs (kept with BROMURE_KEEP_SESSION=1, for debugging).
        if ProcessInfo.processInfo.environment["BROMURE_KEEP_SESSION"] != "1" {
            for _ in 0..<20 {
                try? FileManager.default.removeItem(atPath: options.runDir)
                if !FileManager.default.fileExists(atPath: options.runDir) { break }
                try? await Task.sleep(for: .milliseconds(250))  // HCS lets go of the files a moment after
            }
        }
    }
}

struct ValidationErrorText: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}
