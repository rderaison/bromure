import CWinPlatform
import Foundation
import Glibc
import SandboxEngine
import WinSDK

/// The daemon's name for its VM type (Daemon.swift and the rest are shared
/// with Linux, where it is Firecracker's).
public typealias FirecrackerMachine = HcsMachine

/// One workspace VM on Windows: an HCS compute system (Hyper-V, no QEMU),
/// standing in for Linux's FirecrackerMachine with the same API, so the
/// daemon above it is shared.
///
/// What it does with a MachineConfig:
/// - **boot**: `LinuxKernelDirect` from the image's kernel and initrd, the
///   image's command line plus `kernelArguments`;
/// - **disks**: Hyper-V attaches only VHD/VHDX, never a sparse raw file, so
///   the base is converted once to `base.vhdx` beside it (Vhdx), the system
///   disk is a differencing VHDX over it (instant: the APFS-clone analogue),
///   and every extra raw disk the daemon made (home.img, data.img) is
///   converted to a VHDX beside it on its first boot. SCSI LUNs in order:
///   the guest sees sda (system), sdb (home), …;
/// - **vsock**: Firecracker's hybrid-vsock contract, over HvSocket: a guest
///   connect to host port P is relayed to the Unix socket `<v.sock>_P`
///   when the daemon listens there (HvSocketRelay, one per socket file in
///   the run directory, picked up as they appear), and `dialGuest` connects
///   to the guest's port directly;
/// - **console**: COM1 on a named pipe, copied to `serialLog` (as
///   Firecracker's stdout is) and to `consolePipes` when set;
/// - **stop**: a shutdown request through the guest's integration services
///   (hv_utils powers it off), terminated after `timeout`;
/// - **suspend**: the system paused and saved to `<dir>/vm.hcs` (memory and
///   devices), then ended; `restoreFrom` starts from that file.
///
/// The compute system ends with the daemon (ShouldTerminateOnLastHandleClosed):
/// unlike Firecracker processes, these VMs aren't adopted by a restarted
/// daemon yet (`pid` is nil, `adopt` throws).
// @port-skip linux-only: windows-only: the HCS backend (Linux: FirecrackerMachine; macOS: UbuntuSandboxVM)
public actor HcsMachine {
    // @port-skip linux-only: windows-only: see HcsMachine
    public enum StopReason: Sendable, Equatable {
        case guestShutdown
        case stopped
        case killed
        /// Kept for the daemon's switch over Linux's reasons; HCS's Plan9
        /// shares are vmcompute's own, so this one doesn't happen here.
        case virtiofsdExited(tag: String)
        case crashed
        case suspended
    }

    // @port-skip linux-only: windows-only: see HcsMachine
    public struct StopInfo: Sendable, Equatable {
        public let reason: StopReason
        /// 0 for a clean exit, 1 otherwise (HCS reports an exit type, not a status).
        public let exitStatus: Int32
    }

    // @port-skip linux-only: windows-only: see HcsMachine
    public enum State: Sendable, Equatable {
        case idle, starting, running, stopping, stopped(StopInfo)
    }

    public nonisolated let config: MachineConfig
    /// The VM's run state from HCS (what Linux reads from Firecracker's API).
    public nonisolated let api: HcsStateAPI
    public private(set) var state: State = .idle
    public private(set) var templateFailure: String?
    private var onStopped: (@Sendable (StopInfo) -> Void)?
    private var system: HcsSystem?
    private var pendingReason: StopReason?
    private var stopWaiters: [CheckedContinuation<StopInfo, Never>] = []
    private var relays: [String: HvSocketRelay] = [:]
    private var net: HvNetBridge?
    private var relayScan: Task<Void, Never>?
    private var console: Thread?
    private var runtimeID: String?
    /// Devices emulated in this process (HDV): their FlexibleIov entries in
    /// the document, and what creates them between create and start.
    private var flexibleIov: [String: Any] = [:]
    private var onCreated: ((HcsSystem) throws -> Void)?
    /// What makes the boot's initrd from the image's (default: HyperVBootAdapter's).
    private var initrdAdapter: (String, String) throws -> String = { try HyperVBootAdapter.initrd(original: $0, dest: $1) }

    /// What an older Linux build resumed on (the daemon clears a leftover).
    static let liveMemoryFile = "vm.mem.live"

    // @port-skip linux-only: windows-only: see HcsMachine
    public init(config: MachineConfig) {
        self.config = config
        self.api = HcsStateAPI(id: MachineConfig.hcsSystemID(config))
    }

    /// Taking a running VM back after a daemon restart isn't done on
    /// Windows yet: the compute system ended with the previous daemon.
    // @port-skip linux-only: windows-only: see HcsMachine
    public static func adopt(config: MachineConfig, pid: Int32) async throws -> HcsMachine {
        throw MachineError.notRunning
    }

    /// The initrd the boot uses, made from the image's (`original`) at `dest`.
    // @port-skip linux-only: windows-only: see HcsMachine
    public func setInitrdAdapter(_ adapter: @escaping (_ original: String, _ dest: String) throws -> String) {
        initrdAdapter = adapter
    }

    /// A device this process emulates (HDV, e.g. the browser's virtio-gpu):
    /// `entries` go into the document's Devices.FlexibleIov, and `create`
    /// runs once the system exists, before it starts.
    // @port-skip linux-only: windows-only: see HcsMachine
    public func addEmulatedDevice(entries: [String: Any], create: @escaping (HcsSystem) throws -> Void) {
        flexibleIov.merge(entries) { _, b in b }
        let previous = onCreated
        onCreated = { sys in
            try previous?(sys)
            try create(sys)
        }
    }

    // @port-skip linux-only: windows-only: see HcsMachine
    public func setOnStopped(_ handler: @escaping @Sendable (StopInfo) -> Void) {
        onStopped = handler
    }

    /// No process of ours runs the VM.
    // @port-skip linux-only: windows-only: see HcsMachine
    public var pid: Int32? { nil }

    /// The compute system's id: the VM's name, made unique per run directory.
    // @port-skip linux-only: windows-only: see HcsMachine
    public nonisolated var systemID: String { MachineConfig.hcsSystemID(config) }

    // MARK: Start

    /// Makes the disks, creates and starts the compute system, and returns
    /// once HCS reports it running.
    // @port SessionDisk.ensureDiskExists() h=478a5bf2065cd692 @e81ff085
    public func start() async throws {
        guard state == .idle else { throw MachineError.alreadyStarted }
        let pipes = config.consolePipes
        defer { if let pipes { close(pipes.input) } }
        // The VM's end of its switch port: HvNetBridge's from here on.
        var netPeer: Int32 = -1
        if case .datagram(let fd) = config.network { netPeer = fd }
        defer { if netPeer >= 0 { close(netPeer) } }
        state = .starting
        let fm = FileManager.default
        do {
            try fm.createDirectory(atPath: config.runDirectory, withIntermediateDirectories: true)
            if let serial = config.serialLog, fm.fileExists(atPath: serial) {
                let prev = (serial as NSString).deletingPathExtension + ".prev.log"
                try? fm.removeItem(atPath: prev)
                try? fm.moveItem(atPath: serial, toPath: prev)
            }
            let disks = try await Self.prepareDisks(config)
            BootTrace.mark(config.name, "system disk ready")
            let id = systemID
            // A stale system of the same id (a crashed daemon's) goes first.
            if let stale = try? HcsSystem.open(id: id) {
                try? stale.terminate()
                stale.close()
            }
            let pipe = Self.consolePipeName(id)
            // The image's initrd with the Hyper-V boot adapter appended, and
            // its kernel: both copies in the run directory, as the VM's
            // worker is granted access to every file it opens, and the
            // image's own files must stay writable by no one else
            // (ImageTrust). Grants an older build placed on them go.
            for f in [config.kernel] + (config.initrd.map { [$0] } ?? []) { Hcs.revokeAccess(vmID: id, path: f) }
            let initrd = try config.initrd.map {
                try initrdAdapter($0, config.runDirectory + "/initrd-hyperv.img")
            }
            let kernel = try Self.copyIfNewer(config.kernel, to: config.runDirectory + "/vmlinuz")
            var doc = try Self.document(config, disks: disks, consolePipe: pipe, initrd: initrd, kernel: kernel)
            if !flexibleIov.isEmpty, var obj = try JSONSerialization.jsonObject(with: doc) as? [String: Any],
               var vm = obj["VirtualMachine"] as? [String: Any], var devices = vm["Devices"] as? [String: Any] {
                devices["FlexibleIov"] = flexibleIov
                vm["Devices"] = devices
                obj["VirtualMachine"] = vm
                doc = try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
            }
            try doc.write(to: URL(fileURLWithPath: config.runDirectory + "/hcs.json"))
            let sys = try HcsSystem.create(id: id, document: String(decoding: doc, as: UTF8.self))
            system = sys
            // Access for the VM's worker to every file it opens.
            for path in disks.flatMap(\.grants) + [kernel] + (initrd.map { [$0] } ?? [])
                + config.shares.map(\.hostPath) {
                try Hcs.grantAccess(vmID: id, path: path)
            }
            if let saved = config.restoreFrom { try Hcs.grantAccess(vmID: id, path: saved + "/vm.hcs") }
            try onCreated?(sys)
            try sys.setEventHandler { [weak self] e in
                guard let self else { return }
                Task { await self.event(e) }
            }
            let rid = try sys.runtimeID()
            runtimeID = rid
            try MachineConfig.writeRuntimeID(rid, runDirectory: config.runDirectory)
            startRelays(rid)
            if netPeer >= 0 {
                net = try HvNetBridge(vm: rid, port: HyperVBootAdapter.netPort, datagram: netPeer)
                netPeer = -1
            }
            try sys.start()
            startConsole(pipe: pipe, log: config.serialLog, output: pipes?.output)
            BootTrace.mark(config.name, "hcs system running (guest kernel starting)")
            state = .running
        } catch {
            if let s = system { try? s.terminate(); s.close() }
            system = nil
            stopRelays()
            net?.close()
            net = nil
            if let pipes { close(pipes.output) }
            if state == .starting { state = .idle }
            throw error
        }
    }

    /// The disks of a boot: each a VHDX the VM attaches, and every file
    /// its access must be granted to (a differencing disk's parent too).
    struct Disk { let vhdx: String; let grants: [String] }

    /// The base's VHDX (converted once per base image, beside it, or in
    /// the run directory's parent when the image directory isn't ours),
    /// the system disk over it, and the extra disks converted.
    // @port-skip linux-only: windows-only: see HcsMachine
    static func prepareDisks(_ c: MachineConfig) async throws -> [Disk] {
        var out: [Disk] = []
        if c.writeBaseInPlace {
            out.append(Disk(vhdx: try await VhdxCache.shared.converted(c.baseImage), grants: []))
        } else {
            let base = try await VhdxCache.shared.converted(c.baseImage)
            let system = MachineConfig.vhdxPath(c.overlay)
            if !FileManager.default.fileExists(atPath: system) {
                try EphemeralDisk.checkDiskSpace(at: (system as NSString).deletingLastPathComponent)
                let e = withWide(system) { s in withWide(base) { bromure_vhd_create_differencing(s, $0) } }
                guard e == 0 else { throw MachineError.io("differencing disk \(system) (Win32 \(e))", EIO) }
            }
            out.append(Disk(vhdx: system, grants: [system, base]))
        }
        for d in c.extraDisks {
            let vhdx = MachineConfig.vhdxPath(d.path)
            if !FileManager.default.fileExists(atPath: vhdx) {
                try await SecureDir.offPool { Result { try Vhdx.convert(raw: d.path, to: vhdx) } }.get()
            }
            out.append(Disk(vhdx: vhdx, grants: [vhdx]))
        }
        if out.first.map({ $0.grants.isEmpty }) == true {
            out[0] = Disk(vhdx: out[0].vhdx, grants: [out[0].vhdx])
        }
        return out
    }

    /// `src` copied to `dest` unless `dest` is as new already.
    // @port-skip linux-only: windows-only: see HcsMachine
    static func copyIfNewer(_ src: String, to dest: String) throws -> String {
        let fm = FileManager.default
        func mtime(_ p: String) -> Date? { (try? fm.attributesOfItem(atPath: p))?[.modificationDate] as? Date }
        if let d = mtime(dest), let s = mtime(src), d >= s { return dest }
        try? fm.removeItem(atPath: dest)
        try fm.copyItem(atPath: src, toPath: dest)
        return dest
    }

    // @port-skip linux-only: windows-only: see HcsMachine
    static func consolePipeName(_ id: String) -> String { #"\\.\pipe\bromure-"# + id + "-com1" }

    /// The HCS v2 document of this VM.
    // @port-skip linux-only: windows-only: see HcsMachine
    static func document(_ c: MachineConfig, disks: [Disk], consolePipe: String, initrd: String?,
                         kernel: String) throws -> Data {
        var attachments: [String: Any] = [:]
        for (i, d) in disks.enumerated() {
            attachments[String(i)] = ["Type": "VirtualDisk", "Path": d.vhdx.replacingOccurrences(of: "/", with: "\\")]
        }
        let chipset: [String: Any] = [
            "UseUtc": true,
            "LinuxKernelDirect": [
                "KernelFilePath": kernel.replacingOccurrences(of: "/", with: "\\"),
                "KernelCmdLine": c.cmdline + " " + MachineConfig.kernelArguments + " "
                    + HyperVBootAdapter.kernelArguments(shareTags: c.shares.map(\.tag),
                                                        mac: c.network.isDatagram ? c.macAddress : nil),
            ].merging(initrd.map { ["InitRdPath": $0.replacingOccurrences(of: "/", with: "\\")] } ?? [:]) { a, _ in a },
        ]
        var devices: [String: Any] = [
            "Scsi": ["0": ["Attachments": attachments]],
            "ComPorts": ["0": ["NamedPipe": consolePipe]],
        ]
        if !c.shares.isEmpty {
            // virtiofsd's shares, as vmcompute's Plan9 server's (9P on vsock
            // port 564, one name each): HyperVBootAdapter mounts them in the
            // guest. Linux metadata: the guest's modes and owners are kept.
            devices["Plan9"] = ["Shares": c.shares.map { sh -> [String: Any] in
                ["Name": sh.tag, "AccessName": sh.tag,
                 "Path": sh.hostPath.replacingOccurrences(of: "/", with: "\\"),
                 "Port": Int(HyperVBootAdapter.plan9Port),
                 "Flags": (sh.readOnly ? 0x1 : 0) | 0x4]
            }]
        }
        if c.vsock {
            // The host's binds and connects allowed (this user's sockets).
            let sd = "D:P(A;;FA;;;SY)(A;;FA;;;BA)(A;;FA;;;\(SecureDir.userSID))"
            devices["HvSocket"] = ["HvSocketConfig": ["DefaultBindSecurityDescriptor": sd, "DefaultConnectSecurityDescriptor": sd]]
        }
        var vm: [String: Any] = [
            "StopOnReset": true,
            "Chipset": chipset,
            "ComputeTopology": [
                "Memory": ["SizeInMB": c.memoryMiB, "AllowOvercommit": true],
                "Processor": ["Count": c.cpus],
            ],
            "Devices": devices,
        ]
        if let saved = c.restoreFrom {
            vm["RestoreState"] = ["SaveStateFilePath": (saved + "/vm.hcs").replacingOccurrences(of: "/", with: "\\")]
        }
        let doc: [String: Any] = [
            "Owner": "bromure-ac",
            "SchemaVersion": ["Major": 2, "Minor": 3],
            "ShouldTerminateOnLastHandleClosed": true,
            "VirtualMachine": vm,
        ]
        return try JSONSerialization.data(withJSONObject: doc, options: [.sortedKeys])
    }

    // MARK: Console

    /// Copies COM1 (the guest's ttyS0) to the serial log and to the
    /// console pipe's writer, as Firecracker's stdout.
    // @port-skip linux-only: windows-only: see HcsMachine
    private func startConsole(pipe: String, log: String?, output: Int32?) {
        let t = Thread {
            var h: HANDLE? = INVALID_HANDLE_VALUE
            for _ in 0..<200 {
                h = withWide(pipe) { CreateFileW($0, DWORD(GENERIC_READ), 0, nil, DWORD(OPEN_EXISTING), 0, nil) }
                if h != INVALID_HANDLE_VALUE { break }
                Sleep(25)
            }
            let logFD: Int32 = log.map { open($0, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o644) } ?? -1
            defer {
                if logFD >= 0 { close(logFD) }
                if let output { close(output) }
            }
            guard let h, h != INVALID_HANDLE_VALUE else { return }
            defer { CloseHandle(h) }
            var buf = [UInt8](repeating: 0, count: 16 * 1024)
            var n: DWORD = 0
            while ReadFile(h, &buf, DWORD(buf.count), &n, nil), n > 0 {
                buf.withUnsafeBytes { b in
                    if logFD >= 0 { _ = write(logFD, b.baseAddress, Int(n)) }
                    if let output { _ = write(output, b.baseAddress, Int(n)) }
                }
            }
        }
        t.name = "console-\(config.name)"
        t.start()
        console = t
    }

    // MARK: vsock relays

    /// Relays HvSocket to every `<v.sock>_<port>` the daemon listens on,
    /// checking the run directory for new ones while the VM runs.
    // @port-skip linux-only: windows-only: see HcsMachine
    private func startRelays(_ rid: String) {
        syncRelays(rid)
        relayScan = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                await self?.syncRelays(rid)
            }
        }
    }

    // @port-skip linux-only: windows-only: see HcsMachine
    private func syncRelays(_ rid: String) {
        let base = (config.firecrackerVsockPath as NSString).lastPathComponent + "_"
        let names = (try? FileManager.default.contentsOfDirectory(atPath: config.runDirectory)) ?? []
        var present = Set<String>()
        for n in names where n.hasPrefix(base) {
            guard let port = UInt32(n.dropFirst(base.count)) else { continue }
            present.insert(n)
            if relays[n] == nil {
                let target = config.runDirectory + "/" + n
                if let r = try? HvSocketRelay(vm: rid, port: port, target: target) { relays[n] = r }
            }
        }
        for (n, r) in relays where !present.contains(n) {
            r.close()
            relays[n] = nil
        }
    }

    // @port-skip linux-only: windows-only: see HcsMachine
    private func stopRelays() {
        relayScan?.cancel()
        relayScan = nil
        for r in relays.values { r.close() }
        relays = [:]
    }

    // MARK: Stop, suspend

    /// Suspend: paused, saved to `<dir>/vm.hcs`, then ended (`.suspended`).
    /// A failed save resumes the VM.
    // @port-skip linux-only: windows-only: see HcsMachine
    public func snapshot(into dir: String, writtenPagesOnly: Bool = false) async throws {
        guard state == .running, let system else { throw MachineError.notRunning }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let file = dir + "/vm.hcs"
        try? FileManager.default.removeItem(atPath: file)
        try system.pause()
        do {
            try await SecureDir.offPool { Result { try system.save(to: file.replacingOccurrences(of: "/", with: "\\")) } }.get()
        } catch {
            try? system.resume()
            throw error
        }
        pendingReason = .suspended
        state = .stopping
        try? system.terminate()
        _ = await waitUntilStopped()
    }

    /// A shutdown request to the guest, terminated after `timeout`.
    // @port-skip linux-only: windows-only: see HcsMachine
    @discardableResult
    public func stop(timeout: Duration = .seconds(30)) async -> StopInfo {
        if case .stopped(let info) = state { return info }
        guard let system else { return finishIdle(.stopped) }
        state = .stopping
        pendingReason = pendingReason ?? .stopped
        let ms = DWORD(clamping: timeout.components.seconds * 1000)
        let asked = await SecureDir.offPool { (try? system.shutDown(timeoutMs: max(1000, ms))) != nil }
        if !asked { try? system.terminate() }
        let waited = await withTaskGroup(of: StopInfo?.self) { g in
            g.addTask { await self.waitUntilStopped() }
            g.addTask { try? await Task.sleep(for: timeout); return nil }
            let first = await g.next() ?? nil
            g.cancelAll()
            return first
        }
        if let waited { return waited }
        try? system.terminate()
        return await waitUntilStopped()
    }

    // @port-skip linux-only: windows-only: see HcsMachine
    @discardableResult
    public func kill() async -> StopInfo {
        if case .stopped(let info) = state { return info }
        guard let system else { return finishIdle(.killed) }
        if pendingReason != .suspended { pendingReason = .killed }
        try? system.terminate()
        return await waitUntilStopped()
    }

    // @port UbuntuSandboxVM.waitUntilStopped() h=da20a1a8b6882955 @132bb730
    public func waitUntilStopped() async -> StopInfo {
        if case .stopped(let info) = state { return info }
        return await withCheckedContinuation { stopWaiters.append($0) }
    }

    // @port-skip linux-only: windows-only: see HcsMachine (macOS: VZVirtualMachine.pause)
    public func pause() async throws {
        guard let system else { throw MachineError.notRunning }
        try system.pause()
    }

    // @port-skip linux-only: windows-only: see HcsMachine (macOS: VZVirtualMachine.resume)
    public func resume() async throws {
        guard let system else { throw MachineError.notRunning }
        try system.resume()
    }

    // MARK: Exit

    // @port-skip linux-only: windows-only: see HcsMachine
    private func event(_ e: HcsSystem.Event) {
        switch e {
        case .exited(let exitType, _):
            let clean = exitType == "GracefulExit"
            let reason = pendingReason ?? (clean ? .guestShutdown : .crashed)
            stopRelays()
            net?.close()
            net = nil
            system?.close()
            system = nil
            finish(StopInfo(reason: reason, exitStatus: clean ? 0 : 1))
        case .crashInitiated, .crashReport:
            if pendingReason == nil { pendingReason = .crashed }
        case .other:
            break
        }
    }

    // @port-skip linux-only: windows-only: see HcsMachine
    private func finishIdle(_ reason: StopReason) -> StopInfo {
        let info = StopInfo(reason: reason, exitStatus: 0)
        finish(info)
        return info
    }

    // @port-skip linux-only: windows-only: see HcsMachine
    private func finish(_ info: StopInfo) {
        if case .stopped = state { return }
        state = .stopped(info)
        for w in stopWaiters { w.resume(returning: info) }
        stopWaiters = []
        onStopped?(info)
    }

    /// A helper's log for an error (Linux's virtiofsd's; kept for the
    /// shared callers).
    // @port-skip linux-only: windows-only: see HcsMachine
    static func lastWords(_ logPath: String, binary: String, lines: Int = 3, limit: Int = 600) -> String {
        let text = (try? String(contentsOfFile: logPath, encoding: .utf8)) ?? ""
        let all = text.split(whereSeparator: \.isNewline).map(String.init).filter { !$0.allSatisfy(\.isWhitespace) }
        let errors = all.filter { $0.range(of: "error", options: .caseInsensitive) != nil }
        var tail = (errors.isEmpty ? all : errors).suffix(lines).joined(separator: " | ")
        if tail.count > limit { tail = "…" + tail.suffix(limit) }
        return tail.isEmpty ? "(\(binary): no output)" : "\(binary): \(tail)"
    }
}

@inline(__always)
func withWide<R>(_ s: String, _ body: (UnsafePointer<WCHAR>) -> R) -> R {
    var w = Array(s.utf16)
    w.append(0)
    return w.withUnsafeBufferPointer { body($0.baseAddress!) }
}

/// Base images converted to VHDX, once each (concurrent boots wait for the
/// same conversion). A base whose raw image is newer than its VHDX is
/// converted again.
// @port-skip linux-only: windows-only: base image VHDX cache
actor VhdxCache {
    static let shared = VhdxCache()
    private var running: [String: Task<String, Error>] = [:]
    private var pruned = false

    /// The converted bases in `raw`'s directory other than `keeping` that no disk in use
    /// has as its parent (each image update leaves one behind, gigabytes
    /// each): deleted. "In use": a differencing disk under the state
    /// directory's vms/ (the workspaces'). One a running VM holds open
    /// can't be deleted, and is left. They're caches: `converted` makes a
    /// base again from the raw image whenever one is needed.
    // @port-skip linux-only: windows-only: base image VHDX cache
    static func prune(raw: String, keeping: String) {
        let fm = FileManager.default
        let dir = (raw as NSString).deletingLastPathComponent
        // The cache's names: <file>-<size hex>-<mtime hex>.vhdx (the
        // image's bases, and the bakes' leftovers of base.img.partial).
        func cached(_ name: String) -> Bool {
            guard name.lowercased().hasSuffix(".vhdx") else { return false }
            let parts = name.dropLast(5).split(separator: "-")
            return parts.count >= 3 && parts.suffix(2).allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isHexDigit) }
        }
        let vms = ((dir as NSString).deletingLastPathComponent as NSString).appendingPathComponent("vms")
        guard fm.fileExists(atPath: vms) else { return }  // not the layout this knows: leave everything
        func norm(_ p: String) -> String { p.replacingOccurrences(of: "\\", with: "/").lowercased() }
        var parents = Set<String>()
        for vm in (try? fm.contentsOfDirectory(atPath: vms)) ?? [] {
            let vmDir = (vms as NSString).appendingPathComponent(vm)
            for f in (try? fm.contentsOfDirectory(atPath: vmDir)) ?? [] where f.lowercased().hasSuffix(".vhdx") {
                var buf = [WCHAR](repeating: 0, count: 8192)
                let e = withWide((vmDir as NSString).appendingPathComponent(f)) { bromure_vhd_parent($0, &buf, 8192) }
                // Every recorded location (relative, absolute or a volume
                // path) by its file name: the bases' names are unique.
                if e == 0 {
                    for loc in buf.split(separator: 0) {
                        let name = String(decoding: loc, as: UTF16.self).split(whereSeparator: { $0 == "\\" || $0 == "/" }).last
                        if let name { parents.insert(String(name).lowercased()) }
                    }
                }
            }
        }
        for f in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where cached(f) {
            let path = (dir as NSString).appendingPathComponent(f)
            guard norm(path) != norm(keeping), !parents.contains(f.lowercased()) else { continue }
            if (try? fm.removeItem(atPath: path)) != nil {
                FileHandle.standardError.write(Data("vhdx cache: removed \(f), which no workspace uses\n".utf8))
            }
        }
    }

    // @port-skip linux-only: windows-only: base image VHDX cache
    func converted(_ raw: String) async throws -> String {
        // Named by the raw image's identity (size, mtime) and never written
        // again: a workspace's differencing disk is bound to the exact
        // parent it was made over, so an image update makes a new base
        // beside the old, which its existing children keep using.
        let fm = FileManager.default
        // Already a VHDX (an image built on Windows): attached as it is.
        if raw.lowercased().hasSuffix(".vhdx") { return raw }
        guard let a = try? fm.attributesOfItem(atPath: raw), let size = (a[.size] as? NSNumber)?.uint64Value,
              let mtime = a[.modificationDate] as? Date else {
            let legacy = MachineConfig.vhdxPath(raw)
            if fm.fileExists(atPath: legacy) { return legacy }
            throw MachineError.io("stat \(raw)", ENOENT)
        }
        let stamp = String(size, radix: 16) + "-" + String(UInt64(mtime.timeIntervalSince1970), radix: 16)
        let vhdx = ((raw as NSString).deletingPathExtension) + "-" + stamp + ".vhdx"
        if !pruned {
            pruned = true
            let keep = vhdx
            Task.detached { Self.prune(raw: raw, keeping: keep) }
        }
        if fm.fileExists(atPath: vhdx) { return vhdx }
        if let t = running[raw] { return try await t.value }
        let t = Task.detached { () throws -> String in
            try Vhdx.convert(raw: raw, to: vhdx)
            return vhdx
        }
        running[raw] = t
        defer { running[raw] = nil }
        return try await t.value
    }
}

// @port-skip linux-only: windows-only: HCS paths and arguments
extension MachineConfig {
    /// Hybrid vsock's base path, as on Linux: the daemon listens on
    /// `<it>_<port>` for the guest's connections (HcsMachine relays them).
    // @port-skip linux-only: windows-only: see HcsMachine
    public var firecrackerVsockPath: String { (runDirectory as NSString).appendingPathComponent("v.sock") }

    /// Linux's Firecracker API socket path; nothing listens there on
    /// Windows (validate() checks its length with the others').
    // @port-skip linux-only: windows-only: see HcsMachine
    public var firecrackerAPISocketPath: String { (runDirectory as NSString).appendingPathComponent("fc.sock") }

    /// What every boot adds to the image's kernel command line: a panic
    /// reboots, and a reboot ends the VM (StopOnReset). (HyperVBootAdapter
    /// adds the Hyper-V ones: its rdinit, the shares, hv_sock.)
    // @port-skip linux-only: windows-only: see HcsMachine
    public static let kernelArguments = "panic=1"

    /// The compute system's id for `c`: its name and a hash of its run
    /// directory (two daemons' VMs of one name don't collide).
    // @port-skip linux-only: windows-only: see HcsMachine
    static func hcsSystemID(_ c: MachineConfig) -> String {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in c.runDirectory.utf8 { h = (h ^ UInt64(b)) &* 0x100_0000_01b3 }
        let safe = c.name.map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "-" }
        return "bromure-" + String(safe.prefix(40)) + "-" + String(h & 0xFFFF_FFFF, radix: 16)
    }

    /// The VHDX the VM attaches for raw disk `path` (`disk.raw` →
    /// `disk.vhdx`).
    // @port-skip linux-only: windows-only: see HcsMachine
    static func vhdxPath(_ path: String) -> String {
        ((path as NSString).deletingPathExtension) + ".vhdx"
    }

    // @port-skip linux-only: windows-only: see HcsMachine
    static func writeRuntimeID(_ id: String, runDirectory: String) throws {
        try id.write(toFile: runDirectory + "/hcs.runtime-id", atomically: true, encoding: .utf8)
    }

    /// The running VM's HvSocket address (its RuntimeId), from its run directory.
    // @port-skip linux-only: windows-only: see HcsMachine
    var hcsRuntimeID: String? {
        (try? String(contentsOfFile: runDirectory + "/hcs.runtime-id", encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A connected stream to the guest's vsock `port` (HvSocket), as a
    /// descriptor. -errno on failure. (Linux: Firecracker's hybrid vsock
    /// with its CONNECT handshake.)
    // @port-skip linux-only: windows-only: host -> guest vsock dial
    public func dialGuest(port: UInt32, timeoutMs: Int32 = 3000) async -> Int32 {
        guard let rid = hcsRuntimeID else { return -ENOTCONN }
        return await withCheckedContinuation { cont in
            DispatchQueue.global().async { cont.resume(returning: HvSocket.connect(vm: rid, port: port, timeoutMs: timeoutMs)) }
        }
    }
}

/// Linux's `FirecrackerAPI.instanceState()`, from HCS: "Running",
/// "Paused", or what HCS says.
// @port-skip linux-only: windows-only: the VM's state from HCS
public struct HcsStateAPI: Sendable {
    let id: String

    // @port-skip linux-only: windows-only: see HcsStateAPI
    public func instanceState() async throws -> String {
        let id = self.id
        return try await SecureDir.offPool { () -> Result<String, Error> in
            Result {
                let s = try HcsSystem.open(id: id)
                defer { s.close() }
                return (try s.properties()["State"] as? String) ?? "Unknown"
            }
        }.get()
    }
}

// @port-skip linux-only: windows-only: see HcsMachine
extension MachineConfig.Network {
    /// A NIC on a switch port (Firecracker's datagram socket; HvNetBridge here).
    var isDatagram: Bool {
        if case .datagram = self { return true }
        return false
    }
}
