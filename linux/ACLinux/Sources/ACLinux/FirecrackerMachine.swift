import CACLinuxShims
import Foundation
import SandboxEngine

/// One Firecracker VM: the firecracker process, a virtiofsd per share, and
/// its API socket. MachineConfig, rendered into Firecracker's JSON by
/// `firecrackerConfig(netFD:)`:
/// - the system disk is a raw copy of the base image (`overlay`, made
///   sparse on first start: Firecracker has no qcow2);
/// - the network is the VM's end of a DgramPort socketpair, inherited as
///   descriptor 3 (`host_dev_name: "fd:3"`);
/// - vsock is hybrid: guest connections to host port P arrive on the Unix
///   socket `<runDirectory>/v.sock_P` (HybridVsockListener);
/// - stop is Ctrl-Alt-Del (the guest reboots; `reboot=k` makes Firecracker
///   exit), then SIGKILL.
/// virtiofsd must be listening before Firecracker loads the config: the
/// vhost-user-fs device connects to it while the config is applied, so
/// `start()` brings every share's virtiofsd up and waits for its socket
/// first, and a virtiofsd that dies before then fails the start cleanly
/// (`virtiofsdNotReady`, or Firecracker's own exit with its log).
/// Suspend is a full snapshot (`snapshot(into:)`: the vCPUs paused, each
/// share's virtiofsd handing its state over through the fork's vhost-user-fs
/// device), then the processes end; resume (`config.restoreFrom`) starts
/// fresh virtiofsds and loads the snapshot into a new Firecracker.
// @port-skip linux-only: Firecracker backend (macOS: UbuntuSandboxVM on Virtualization.framework)
public actor FirecrackerMachine {
    // @port-skip linux-only: VM backend
    public enum StopReason: Sendable, Equatable {
        /// The guest rebooted or powered itself off.
        case guestShutdown
        /// `stop()`: Ctrl-Alt-Del, SIGKILL if the guest ignored it.
        case stopped
        case killed
        /// A share's virtiofsd died; the VM was taken down with it.
        case virtiofsdExited(tag: String)
        /// Firecracker exited on its own with a failure.
        case crashed
        /// `snapshot(into:)`: saved, then ended.
        case suspended
    }

    // @port-skip linux-only: VM backend
    public struct StopInfo: Sendable, Equatable {
        public let reason: StopReason
        /// Firecracker's exit status (128 + signal when killed by one; -1 for
        /// an adopted process, whose status isn't ours to read).
        public let exitStatus: Int32
    }

    // @port-skip linux-only: VM backend
    public enum State: Sendable, Equatable {
        case idle, starting, running, stopping, stopped(StopInfo)
    }

    public nonisolated let config: MachineConfig
    public nonisolated let api: FirecrackerAPI
    public private(set) var state: State = .idle
    private var onStopped: (@Sendable (StopInfo) -> Void)?
    private var process: ChildProcess?
    private var daemons: [(tag: String, process: ChildProcess)] = []
    private var pendingReason: StopReason?
    private var stopWaiters: [CheckedContinuation<StopInfo, Never>] = []
    /// Why this start didn't use `config.bootTemplate` after all (it booted
    /// the ordinary way): the template is no good.
    public private(set) var templateFailure: String?

    // @port-skip linux-only: Firecracker backend
    public init(config: MachineConfig) {
        self.config = config
        self.api = FirecrackerAPI(socketPath: config.firecrackerAPISocketPath)
    }

    /// Takes over a Firecracker a previous daemon started (`pid`, running
    /// `config`): checks its API answers and watches the process. Its
    /// virtiofsds are not supervised (they exit when it does).
    // @port-skip linux-only: Firecracker backend (daemon restart)
    public static func adopt(config: MachineConfig, pid: Int32) async throws -> FirecrackerMachine {
        let m = FirecrackerMachine(config: config)
        try await m.attach(pid: pid)
        return m
    }

    // @port-skip linux-only: Firecracker backend
    private func attach(pid: Int32) async throws {
        guard state == .idle else { throw MachineError.alreadyStarted }
        let p = try ChildProcess.adopt(name: "firecracker", pid: pid)
        _ = try await api.instanceState()
        process = p
        state = .running
        Task { [weak self] in
            let status = await p.waitForExit()
            await self?.exited(status)
        }
    }

    // @port-skip linux-only: Firecracker backend
    public func setOnStopped(_ handler: @escaping @Sendable (StopInfo) -> Void) {
        onStopped = handler
    }

    // @port-skip linux-only: Firecracker backend
    public var pid: Int32? { process?.pid }

    /// Makes the system disk if needed, starts the virtiofsds, then
    /// Firecracker, and returns once its API reports the VM running. Owns
    /// the network peer descriptor (`.datagram(peerFD:)`): closed here once
    /// Firecracker has its copy, or on failure.
    // partial: the sparse overlay copy with its free-space floor
    // @port SessionDisk.ensureDiskExists() h=478a5bf2065cd692 @e81ff085
    public func start() async throws {
        guard state == .idle else { throw MachineError.alreadyStarted }
        var peerFD: Int32 = -1
        if case .datagram(let fd) = config.network { peerFD = fd }
        let pipes = config.consolePipes
        defer {
            if peerFD >= 0 { close(peerFD) }
            if let pipes { close(pipes.input); close(pipes.output) }
        }
        try config.validate()
        state = .starting
        let fm = FileManager.default
        // A boot from a template: its memory copied while the disk and the
        // shares are made ready.
        let template = config.restoreFrom == nil && peerFD >= 0 ? config.bootTemplate : nil
        let memory = template.map { t in
            Task.detached { () -> Int32 in
                var size: UInt64 = 0
                let fd = acl_memfd_from_sparse(t.memory, 4, &size)
                if fd >= 0, size != t.memoryBytes { close(fd); return -EINVAL }
                return fd
            }
        }
        // A resume's memory: the snapshot's, read into a memfd as a boot
        // template's is, while the disks and the shares are made ready.
        let saved = config.restoreFrom.map { dir in
            Task.detached { () -> Int32 in
                var size: UInt64 = 0
                return acl_memfd_from_sparse(dir + "/vm.mem", 4, &size)
            }
        }
        var memfd: Int32 = -1
        defer { if memfd >= 0 { close(memfd) } }
        do {
            try fm.createDirectory(atPath: config.runDirectory, withIntermediateDirectories: true)
            // A fresh console log per Firecracker (it appends): the daemon reads
            // the guest kernel's last reboot line from it (DaemonGuestReboot),
            // never a previous boot's. That one stays beside it, for a look.
            if let serial = config.serialLog, fm.fileExists(atPath: serial) {
                let prev = (serial as NSString).deletingPathExtension + ".prev.log"
                try? fm.removeItem(atPath: prev)
                try? fm.moveItem(atPath: serial, toPath: prev)
            }
            if !config.writeBaseInPlace, !fm.fileExists(atPath: config.overlay) {
                // The copy grows as the guest writes: a nearly full host would
                // wedge the session mid-run, so it isn't made under the floor
                // (macOS: SessionDisk's disk clone; SandboxError.diskFull).
                try EphemeralDisk.checkDiskSpace(at: (config.overlay as NSString).deletingLastPathComponent)
                // A sparse copy: ~1 s for the 3.7 GB the base holds.
                let tmp = config.overlay + ".tmp"
                try? fm.removeItem(atPath: tmp)
                try await ChildProcess.run("/usr/bin/cp", ["--sparse=always", "--reflink=auto", config.baseImage, tmp])
                // Its own machine-id from the first boot on (the copy has the bake's).
                try await GuestDisk.setMachineID(image: tmp, id: GuestDisk.newMachineID())
                guard rename(tmp, config.overlay) == 0 else { throw MachineError.io("rename \(tmp)", errno) }
            }
            BootTrace.mark(config.name, "system disk ready")
            try await startDaemons()
            BootTrace.mark(config.name, "virtiofsd up (\(config.shares.count))")
            for p in [config.firecrackerAPISocketPath, config.firecrackerVsockPath] { try? fm.removeItem(atPath: p) }
            let log = (config.runDirectory as NSString).appendingPathComponent("firecracker.log")
            try? fm.removeItem(atPath: log)
            var args = ["--id", config.name, "--api-sock", config.firecrackerAPISocketPath,
                        "--log-path", log, "--level", "Warning"]
            if let template, let memory {
                memfd = await memory.value
                do {
                    guard memfd >= 0 else { throw MachineError.io("copying the template's memory", -memfd) }
                    BootTrace.mark(config.name, "template memory ready (\(template.memoryBytes >> 20) MB guest)")
                    try await startFromTemplate(template, args: args, peerFD: peerFD, memfd: memfd, log: log)
                    state = .running
                    return
                } catch {
                    // The ordinary boot, on fresh backends (the template's
                    // Firecracker had connected to these).
                    templateFailure = "\(error)"
                    BootTrace.mark(config.name, "template boot failed (\(error)): booting the ordinary way")
                    if let p = process, p.isRunning { p.signal(SIGKILL); _ = await p.waitForExit() }
                    process = nil
                    await stopDaemons()
                    try await startDaemons()
                    for p in [config.firecrackerAPISocketPath, config.firecrackerVsockPath] { try? fm.removeItem(atPath: p) }
                }
            }
            // A resume loads its snapshot through the API once it's up; a
            // boot is configured from the start.
            if config.restoreFrom == nil {
                let json = try JSONEncoder().encode(config.firecrackerConfig(netFD: peerFD >= 0 ? 3 : nil))
                let cfgPath = (config.runDirectory as NSString).appendingPathComponent("firecracker.json")
                try json.write(to: URL(fileURLWithPath: cfgPath))
                args += ["--config-file", cfgPath]
            }
            // The child's descriptors from 3 on: the NIC (the snapshot names
            // fd:3, as a boot's config does), then a resume's memory.
            var inherited = peerFD >= 0 ? [peerFD] : []
            if let saved {
                memfd = await saved.value
                guard memfd >= 0 else { throw MachineError.io("reading the saved memory", -memfd) }
                BootTrace.mark(config.name, "saved memory read")
                inherited.append(memfd)
            }
            // stdout is the guest's serial console.
            let p = try ChildProcess(name: "firecracker", executable: config.firecrackerBinary,
                                     arguments: args,
                                     logPath: config.serialLog, standardInput: pipes?.input,
                                     standardOutput: pipes?.output, inheritedFDs: inherited)
            try p.start()
            BootTrace.mark(config.name, "firecracker spawned")
            process = p
            Task { [weak self] in
                let status = await p.waitForExit()
                await self?.exited(status)
            }
            if let dir = config.restoreFrom { try await loadSnapshot(dir, memoryFD: Int32(2 + inherited.count), p, log: log) }
            try await waitRunning(p, log: log)
            BootTrace.mark(config.name, "firecracker running (guest kernel starting)")
            state = .running
        } catch {
            if let p = process, p.isRunning { p.signal(SIGKILL); _ = await p.waitForExit() }
            await stopDaemons()
            // A resume that failed before taking its memory: the copy goes.
            if memfd < 0, let saved { let fd = await saved.value; if fd >= 0 { close(fd) } }
            if state == .starting { state = .idle }
            throw error
        }
    }

    // @port-skip linux-only: Firecracker backend
    private func waitRunning(_ p: ChildProcess, log: String) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while true {
            if let status = p.exitStatus {
                let out = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
                throw MachineError.exitedDuringStart(status, String(out.trimmingCharacters(in: .whitespacesAndNewlines).suffix(2000)))
            }
            if FileManager.default.fileExists(atPath: config.firecrackerAPISocketPath),
               (try? await api.instanceState()) == "Running" { return }
            if ContinuousClock.now > deadline { throw MachineError.io("firecracker API \(config.firecrackerAPISocketPath)", ETIMEDOUT) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// A boot from `template`: a Firecracker started empty, the template's
    /// snapshot loaded into it over `memfd` (the template's memory, this
    /// guest's from here on) with this VM's backends, the placeholder disks
    /// swapped for the VM's, this boot's parameters written into preinit's
    /// page, the vCPUs resumed. Returns once preinit handed over to the root
    /// file system's init; throws when anything before that goes wrong (the
    /// caller then boots the ordinary way).
    // @port-skip linux-only: Firecracker boot template
    private func startFromTemplate(_ template: BootTemplate, args: [String], peerFD: Int32, memfd: Int32, log: String) async throws {
        // The child's descriptors 3 and 4: the NIC (the snapshot names
        // fd:3, as a boot's config does) and the guest's memory.
        let p = try ChildProcess(name: "firecracker", executable: config.firecrackerBinary, arguments: args,
                                 logPath: config.serialLog, inheritedFDs: [peerFD, memfd])
        try p.start()
        process = p
        BootTrace.mark(config.name, "firecracker spawned")
        func exitedEarly() -> MachineError? {
            guard let status = p.exitStatus else { return nil }
            let out = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
            return .exitedDuringStart(status, String(out.trimmingCharacters(in: .whitespacesAndNewlines).suffix(2000)))
        }
        var deadline = ContinuousClock.now + .seconds(10)
        while !FileManager.default.fileExists(atPath: config.firecrackerAPISocketPath) {
            if let e = exitedEarly() { throw e }
            if ContinuousClock.now > deadline { throw MachineError.io("firecracker API \(config.firecrackerAPISocketPath)", ETIMEDOUT) }
            try await Task.sleep(for: .microseconds(500))
        }
        var load: [String: JSONValue] = [
            "snapshot_path": .string(template.snapshot),
            "mem_backend": ["backend_type": "File", "backend_path": "/proc/self/fd/4"],
            "resume_vm": false,
            "vsock_override": ["uds_path": .string(config.firecrackerVsockPath), "guest_cid": .number(Double(config.vsockCID))],
        ]
        if !config.shares.isEmpty {
            load["fs_overrides"] = .array(config.shares.indices.map { i in
                ["fs_id": .string("fs\(i)"), "socket": .string(config.shareSocketPath(i))]
            })
        }
        var r = try await api.request("PUT", "/snapshot/load", .object(load), timeout: .seconds(30))
        guard r.ok else { throw MachineError.toolFailed("firecracker template load", Int32(r.status), r.fault) }
        BootTrace.mark(config.name, "template loaded")
        // The workspace's disks in place of the placeholders: the guest
        // learns their sizes from the change (preinit waits for them).
        let disks = [config.overlay] + config.extraDisks.map(\.path)
        for (i, path) in disks.enumerated() {
            let id = i == 0 ? "root" : "disk\(i)"
            r = try await api.request("PATCH", "/drives/\(id)", ["drive_id": .string(id), "path_on_host": .string(path)])
            guard r.ok else { throw MachineError.toolFailed("firecracker template drive \(id)", Int32(r.status), r.fault) }
        }
        try template.go(memfd: memfd, mac: config.macAddress, disks: disks, trace: BootTrace.enabled)
        try await resume()
        BootTrace.mark(config.name, "guest resumed from the template")
        deadline = ContinuousClock.now + .seconds(10)
        while true {
            let state = acl_preinit_state(memfd, template.paramsOffset)
            if state == Int64(BROMURE_PREINIT_HANDOFF) { break }
            if state == Int64(BROMURE_PREINIT_FAILED) || state < 0 {
                throw MachineError.invalidConfig("preinit failed in the guest: " + Self.lastWords(config.serialLog ?? "", binary: "bromure-preinit"))
            }
            if let e = exitedEarly() { throw e }
            if ContinuousClock.now > deadline { throw MachineError.io("waiting for preinit to start the guest's init", ETIMEDOUT) }
            try await Task.sleep(for: .microseconds(500))
        }
        BootTrace.mark(config.name, "preinit started the guest's init (kernel boot skipped)")
        Task { [weak self] in
            let status = await p.waitForExit()
            await self?.exited(status)
        }
    }

    /// What an older build resumed on: a copy of `vm.mem` on disk, mapped
    /// shared (with shares, patch 0004), so the running guest's RAM was a
    /// file the kernel kept writing back and faulting in -- a resumed
    /// workspace crawled. A resume now runs on a memfd (as a boot does);
    /// the daemon only clears a leftover copy.
    static let liveMemoryFile = "vm.mem.live"

    /// The snapshot in `dir` into the Firecracker just started, resumed, its
    /// memory the memfd at `memoryFD` in the child (a copy of `vm.mem`: the
    /// snapshot stays as it was, a failed resume can be retried). Its
    /// network is the backend the snapshot names (`fd:3`, inherited again).
    // @port-skip linux-only: Firecracker snapshot load (macOS: VZVirtualMachine.restoreMachineStateFrom)
    private func loadSnapshot(_ dir: String, memoryFD: Int32, _ p: ChildProcess, log: String) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while !FileManager.default.fileExists(atPath: config.firecrackerAPISocketPath) {
            if let status = p.exitStatus {
                let out = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
                throw MachineError.exitedDuringStart(status, String(out.suffix(2000)))
            }
            if ContinuousClock.now > deadline { throw MachineError.io("firecracker API \(config.firecrackerAPISocketPath)", ETIMEDOUT) }
            try await Task.sleep(for: .milliseconds(10))
        }
        let r = try await api.request("PUT", "/snapshot/load", [
            "snapshot_path": .string(dir + "/vm.snap"),
            "mem_backend": ["backend_type": "File", "backend_path": .string("/proc/self/fd/\(memoryFD)")],
            "resume_vm": true,
        ], timeout: .seconds(300))
        guard r.ok else { throw MachineError.toolFailed("firecracker snapshot load", Int32(r.status), r.fault) }
    }

    /// Suspend: the vCPUs paused, a full snapshot (`vm.snap`, `vm.mem`) into
    /// `dir`, every share's virtiofsd handing its state over, then
    /// Firecracker and the virtiofsds end (`.suspended`). A failed snapshot
    /// leaves the VM running.
    // @port-skip linux-only: Firecracker snapshot (macOS: VZVirtualMachine.saveMachineStateTo)
    /// `writtenPagesOnly` (a VM started with `trackDirtyPages`): the memory
    /// file holds only the pages written since the boot, holes elsewhere
    /// (a boot template's: ~100 MB of data instead of the guest's whole
    /// memory in zeros).
    public func snapshot(into dir: String, writtenPagesOnly: Bool = false) async throws {
        guard state == .running, let process else { throw MachineError.notRunning }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try await pause()
        let r: FirecrackerAPI.Response
        do {
            r = try await api.request("PUT", "/snapshot/create", [
                "snapshot_type": writtenPagesOnly ? "Diff" : "Full",
                "snapshot_path": .string(dir + "/vm.snap"),
                "mem_file_path": .string(dir + "/vm.mem"),
            ], timeout: .seconds(300))
        } catch {
            try? await resume()
            throw error
        }
        guard r.ok else {
            // The vhost-user-fs rings are stopped once their state was taken:
            // a refusal after that can't resume cleanly, so the VM ends.
            pendingReason = .crashed
            process.signal(SIGKILL)
            _ = await waitUntilStopped()
            throw MachineError.toolFailed("firecracker snapshot create", Int32(r.status), r.fault)
        }
        pendingReason = .suspended
        state = .stopping
        process.signal(SIGKILL)
        _ = await waitUntilStopped()
    }

    /// Ctrl-Alt-Del, SIGKILL after `timeout`.
    // @port-skip linux-only: Firecracker backend
    @discardableResult
    public func stop(timeout: Duration = .seconds(30)) async -> StopInfo {
        if case .stopped(let info) = state { return info }
        guard let process else { return finishIdle(.stopped) }
        state = .stopping
        pendingReason = pendingReason ?? .stopped
        try? await api.action("SendCtrlAltDel")
        if await process.waitForExit(timeout: timeout) == nil { process.signal(SIGKILL) }
        return await waitUntilStopped()
    }

    // @port-skip linux-only: Firecracker backend
    @discardableResult
    public func kill() async -> StopInfo {
        if case .stopped(let info) = state { return info }
        guard let process else { return finishIdle(.killed) }
        // A snapshot that finished just before: still a suspend.
        if pendingReason != .suspended { pendingReason = .killed }
        process.signal(SIGKILL)
        return await waitUntilStopped()
    }

    // @port UbuntuSandboxVM.waitUntilStopped() h=da20a1a8b6882955 @132bb730
    public func waitUntilStopped() async -> StopInfo {
        if case .stopped(let info) = state { return info }
        return await withCheckedContinuation { stopWaiters.append($0) }
    }



    /// Freezes the guest's vCPUs (`PATCH /vm {"state": "Paused"}`): its
    /// devices stop taking work too (a paused NIC stops draining).
    // @port-skip linux-only: Firecracker backend (macOS: VZVirtualMachine.pause)
    public func pause() async throws {
        let r = try await api.request("PATCH", "/vm", ["state": "Paused"])
        guard r.ok else { throw MachineError.toolFailed("firecracker pause", Int32(r.status), r.fault) }
    }

    // @port-skip linux-only: Firecracker backend (macOS: VZVirtualMachine.resume)
    public func resume() async throws {
        let r = try await api.request("PATCH", "/vm", ["state": "Resumed"])
        guard r.ok else { throw MachineError.toolFailed("firecracker resume", Int32(r.status), r.fault) }
    }

    // MARK: virtiofsd

    // @port-skip linux-only: virtiofsd supervision
    private func startDaemons() async throws {
        for (i, share) in config.shares.enumerated() {
            let sock = config.shareSocketPath(i)
            try? FileManager.default.removeItem(atPath: sock)
            let log = (config.runDirectory as NSString).appendingPathComponent("virtiofsd-\(share.tag).log")
            // A pinned share: the folder opened now, never through a link,
            // checked, and that very directory handed over (fd 3).
            var pinned: Int32 = -1
            defer { if pinned >= 0 { close(pinned) } }
            if let pin = share.pin {
                pinned = acl_open_dir_nofollow(share.hostPath)
                guard pinned >= 0 else {
                    throw MachineError.io("open shared folder \(share.hostPath) without following a link", -pinned)
                }
                try pin(pinned)
            }
            let d = try ChildProcess(name: "virtiofsd[\(share.tag)]", executable: config.virtiofsd,
                                     arguments: config.virtiofsdArguments(i, sharedDir: pinned >= 0 ? "/proc/self/fd/3" : nil),
                                     logPath: log, inheritedFDs: pinned >= 0 ? [pinned] : [])
            try d.start()
            daemons.append((share.tag, d))
            let deadline = ContinuousClock.now + .seconds(5)
            while !FileManager.default.fileExists(atPath: sock) {
                if !d.isRunning || ContinuousClock.now > deadline {
                    throw MachineError.virtiofsdNotReady(share.tag, Self.lastWords(log, binary: config.virtiofsd))
                }
                try await Task.sleep(for: .milliseconds(5))
            }
            let tag = share.tag
            Task { [weak self] in
                _ = await d.waitForExit()
                await self?.daemonExited(tag, d)
            }
        }
    }

    // @port-skip linux-only: virtiofsd supervision
    private func daemonExited(_ tag: String, _ daemon: ChildProcess) {
        // The guest lost a filesystem it can't get back (no vhost-user
        // reconnect): take the VM down. Only for a daemon this VM still
        // runs on: the ones a failed template start had were replaced.
        guard daemons.contains(where: { $0.process === daemon }) else { return }
        guard state == .running || state == .starting, pendingReason == nil, let process else { return }
        pendingReason = .virtiofsdExited(tag: tag)
        process.signal(SIGKILL)
    }

    // @port-skip linux-only: virtiofsd supervision
    /// The virtiofsds ended, and waited for: a next start's (a resume
    /// right after a suspend) can't take their sockets' pid-file locks
    /// while they still hold them.
    private func stopDaemons() async {
        let ending = daemons
        daemons = []
        for d in ending { d.process.signal(SIGTERM) }
        for d in ending where await d.process.waitForExit(timeout: .seconds(5)) == nil {
            d.process.signal(SIGKILL)
            _ = await d.process.waitForExit()
        }
    }

    // MARK: exit

    // @port-skip linux-only: Firecracker backend
    private func exited(_ status: Int32) async {
        await stopDaemons()
        // Firecracker exits 0 when the guest reboots or powers off.
        let reason = pendingReason ?? (status == 0 ? .guestShutdown : .crashed)
        finish(StopInfo(reason: reason, exitStatus: status))
    }

    // @port-skip linux-only: Firecracker backend
    private func finishIdle(_ reason: StopReason) -> StopInfo {
        let info = StopInfo(reason: reason, exitStatus: 0)
        finish(info)
        return info
    }

    // @port-skip linux-only: Firecracker backend
    private func finish(_ info: StopInfo) {
        if case .stopped = state { return }
        state = .stopped(info)
        for w in stopWaiters { w.resume(returning: info) }
        stopWaiters = []
        onStopped?(info)
    }
}

// @port-skip linux-only: Firecracker backend
extension MachineConfig {
    // @port-skip linux-only: Firecracker backend
    public var firecrackerAPISocketPath: String { (runDirectory as NSString).appendingPathComponent("fc.sock") }
    /// Hybrid vsock's base path: Firecracker listens on it for host-initiated
    /// connections, and dials `<it>_<port>` for the guest's.
    // @port-skip linux-only: Firecracker backend
    public var firecrackerVsockPath: String { (runDirectory as NSString).appendingPathComponent("v.sock") }

    /// What every boot adds to the image's kernel command line.
    /// - `reboot=k`: a guest reboot (Ctrl-Alt-Del) ends Firecracker.
    /// - `i8042.dumbkbd i8042.noaux`: Firecracker's keyboard is there to
    ///   deliver that Ctrl-Alt-Del and answers none of the driver's probing
    ///   commands. Probed, it took the guest ~0.5 s of timeouts to register
    ///   (in the background, past the moment a command can run), and a stop
    ///   sent meanwhile was read as the answer to a probe: no keyboard for
    ///   the rest of that boot, the stop ignored until its 20 s grace ended
    ///   in a SIGKILL, and the next boot replaying the journal and checking
    ///   the disk. Unprobed, it is registered ~0.1 s into the kernel's boot.
    // @port-skip linux-only: Firecracker backend
    public static let kernelArguments = "reboot=k panic=1 i8042.noaux i8042.dumbkbd"

    /// Firecracker's `--config-file` JSON. `netFD`: the descriptor number
    /// the network socket has in the firecracker process.
    // @port-skip linux-only: Firecracker backend
    public func firecrackerConfig(netFD: Int32?) -> JSONValue {
        // Firecracker adds pci=off and the virtio-mmio devices itself.
        var o: [String: JSONValue] = [
            "boot-source": .object([
                "kernel_image_path": .string(kernel),
                "boot_args": .string(cmdline + " " + Self.kernelArguments),
            ].merging(initrd.map { ["initrd_path": .string($0)] } ?? [:]) { a, _ in a }),
            "machine-config": .object(["vcpu_count": .number(Double(cpus)), "mem_size_mib": .number(Double(memoryMiB))]
                .merging(trackDirtyPages ? ["track_dirty_pages": true] : [:]) { a, _ in a }),
        ]
        // Writeback: the guest's flushes reach the host file (fdatasync).
        // Firecracker's default, Unsafe, drops them: a host crash could lose
        // what the guest had synced.
        var drives: [JSONValue] = [[
            "drive_id": "root", "path_on_host": .string(writeBaseInPlace ? baseImage : overlay),
            "is_root_device": false, "is_read_only": false, "cache_type": "Writeback",
        ]]
        for (i, d) in extraDisks.enumerated() {
            drives.append(["drive_id": .string("disk\(i + 1)"), "path_on_host": .string(d.path),
                           "is_root_device": false, "is_read_only": false, "cache_type": "Writeback"])
        }
        o["drives"] = .array(drives)
        if !shares.isEmpty {
            o["fs"] = .array(shares.enumerated().map { i, s in
                ["fs_id": .string("fs\(i)"), "tag": .string(s.tag), "socket": .string(shareSocketPath(i))]
            })
        }
        if let netFD {
            var nic: [String: JSONValue] = ["iface_id": "eth0", "host_dev_name": .string("fd:\(netFD)")]
            if let macAddress { nic["guest_mac"] = .string(macAddress) }
            o["network-interfaces"] = .array([.object(nic)])
        }
        if vsock { o["vsock"] = ["guest_cid": .number(Double(vsockCID)), "uds_path": .string(firecrackerVsockPath)] }
        if entropy { o["entropy"] = [:] }
        return .object(o)
    }
}

// @port-skip linux-only: host -> guest vsock dial (macOS: VZVirtioSocketDevice.connect(toPort:))
extension MachineConfig {
    /// A connected stream to the guest's vsock `port`: Firecracker's hybrid
    /// vsock socket with its CONNECT handshake. -errno on failure.
    // @port-skip linux-only: host -> guest vsock dial
    public func dialGuest(port: UInt32, timeoutMs: Int32 = 3000) async -> Int32 {
        let path = firecrackerVsockPath
        return await withCheckedContinuation { cont in
            DispatchQueue.global().async { cont.resume(returning: acl_hybrid_vsock_connect(path, port, timeoutMs)) }
        }
    }
}

extension FirecrackerMachine {
    /// A helper's log, for an error, and which binary it was: its error
    /// lines (a too-old virtiofsd prints "Error: unexpected argument…" and
    /// then a long usage), else its last few lines; short either way.
    // @port-skip linux-only: virtiofsd supervision
    static func lastWords(_ logPath: String, binary: String, lines: Int = 3, limit: Int = 600) -> String {
        let text = (try? String(contentsOfFile: logPath, encoding: .utf8)) ?? ""
        let all = text.split(whereSeparator: \.isNewline).map(String.init).filter { !$0.allSatisfy(\.isWhitespace) }
        let errors = all.filter { $0.range(of: "error", options: .caseInsensitive) != nil }
        var tail = (errors.isEmpty ? all : errors).suffix(lines).joined(separator: " | ")
        if tail.count > limit { tail = "…" + tail.suffix(limit) }
        return tail.isEmpty ? "(\(binary): no output)" : "\(binary): \(tail)"
    }
}
