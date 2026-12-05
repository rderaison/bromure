import CACLinuxShims
import Foundation
import Glibc
import SandboxEngine

/// The Bromure (web) browser's guest image, built on Windows (macOS:
/// LinuxImageManager.createBaseImage). macOS boots an Alpine netboot
/// installer that runs vm-setup/setup.sh against an empty disk; HCS has no
/// netboot here, so the installer is an Ubuntu image this host already
/// boots (the agentic-coding image: Hyper-V drivers, its NIC bridged by
/// HyperVBootAdapter): it starts on a throwaway overlay with the empty
/// target disk as its second SCSI disk and the browser's vm-setup on the
/// `setup` share, and HyperVBootAdapter's `bromure.setup` boot runs
/// setup.sh (DEB_ARCH=amd64, TARGET_DISK=the second disk) with the bake's
/// network and package proxy. The target disk is the image: a VHDX
/// (`base.vhdx`, what HCS attaches) with the kernel and initrd copied out of
/// it for direct kernel boot.
///
/// Output in `outputDir`: `base.vhdx`, `vmlinuz`, `initrd.img`,
/// `kernel-release`, `image-version`, `bake.log`.
// @port-skip linux-only: windows-only: the browser image's bake (macOS: LinuxImageManager.createBaseImage)
public enum BrowserImageBake {
    // @port-skip linux-only: windows-only: see BrowserImageBake
    public struct Options: Sendable {
        public var outputDir: String
        /// The installer: a directory holding base.img, vmlinuz, initrd.img
        /// and cmdline (the agentic-coding image's).
        public var installerImageDir: String
        /// The browser's vm-setup (Sources/SandboxEngine/Resources/vm-setup).
        public var vmSetupDir: String
        public var imageVersion: String
        public var cpus = 6
        public var memoryMiB = 6144
        public var diskGiB = 12
        public var mtu = 1500
        public var keyboardLayout = "us"
        public var naturalScrolling = true
        public var locale = "en_US"
        public var displayScale = 1
        public var ubuntuRelease = "noble"
        /// setup.sh's BUILD_MODE: `foss` (no host fonts: this host has
        /// no macOS fonts to share).
        public var buildMode = "foss"
        public var setupTimeout: Duration = .seconds(5400)
        // @port-skip linux-only: windows-only: see BrowserImageBake
        public init(outputDir: String, installerImageDir: String, vmSetupDir: String, imageVersion: String) {
            self.outputDir = outputDir
            self.installerImageDir = installerImageDir
            self.vmSetupDir = vmSetupDir
            self.imageVersion = imageVersion
        }
    }

    /// Runs the bake: `progress` gets a line per step, `output` the console.
    // @port-skip linux-only: windows-only: see BrowserImageBake
    public static func bake(_ o: Options, progress: @escaping @Sendable (String) -> Void = { _ in },
                            output: @escaping @Sendable (Data) -> Void = { _ in }) async throws {
        let fm = FileManager.default
        for f in ["base.img", "vmlinuz", "initrd.img", "cmdline"] where !fm.fileExists(atPath: o.installerImageDir + "/" + f) {
            throw BakeError.staging("the installer image has no \(f) (\(o.installerImageDir)): install the agentic-coding image first (bromure-ac image install)")
        }
        try fm.createDirectory(atPath: o.outputDir, withIntermediateDirectories: true)
        let work = o.outputDir + "/.work"
        try? fm.removeItem(atPath: work)
        try fm.createDirectory(atPath: work + "/out", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: work + "/run", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: work + "/postinstall", withIntermediateDirectories: true)

        // The package proxy, as InterimBake's.
        let proxy = AlpinePackageProxy()
        let proxyLog = ProxyLog(path: work + "/proxy.log")
        AlpinePackageProxy.logSink = { proxyLog.append($0) }
        var repo = "http://dl-cdn.alpinelinux.org"
        do {
            try proxy.startDiverted(guestGateway: PasstUplink.Config().gateway, port: InterimBake.proxyPort)
            if let base = proxy.guestBase(host: PasstUplink.Config().gateway) { repo = base.absoluteString }
        } catch {
            progress("The package proxy didn't start (\(error)): the guest fetches directly")
        }
        defer {
            proxy.stop()
            AlpinePackageProxy.logSink = nil
            proxyLog.close()
            try? fm.removeItem(atPath: o.outputDir + "/proxy.log")
            try? fm.copyItem(atPath: work + "/proxy.log", toPath: o.outputDir + "/proxy.log")
        }

        try fm.copyItem(atPath: o.vmSetupDir, toPath: work + "/setup")
        // The target: an empty sparse raw disk, which HcsMachine attaches
        // as a VHDX made beside it (MachineConfig.vhdxPath).
        let target = work + "/target.img"
        try InterimBake.createSparseDisk(atPath: target, sizeBytes: UInt64(o.diskGiB) << 30)

        let installerCmdline = ((try? String(contentsOfFile: o.installerImageDir + "/cmdline", encoding: .utf8)) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let setupArgs = [o.keyboardLayout, o.naturalScrolling ? "true" : "false", o.locale, String(o.displayScale),
                         o.ubuntuRelease, o.buildMode].joined(separator: ",")
        var c = MachineConfig(
            name: "bromure-browser-bake",
            kernel: o.installerImageDir + "/vmlinuz", initrd: o.installerImageDir + "/initrd.img",
            cmdline: installerCmdline.replacingOccurrences(of: " quiet", with: "")
                + " systemd.unit=bromure-hv-postinstall.target bromure.postinstall=1 bromure.repo=\(repo)"
                + " bromure.setup=\(setupArgs)",
            baseImage: o.installerImageDir + "/base.img", overlay: work + "/installer-overlay.img",
            vsockCID: 3, runDirectory: work + "/run")
        c.cpus = o.cpus
        c.memoryMiB = o.memoryMiB
        c.extraDisks = [.init(path: target)]
        c.shares = [.init(tag: "setup", hostPath: work + "/setup", readOnly: true, guestOwner: nil),
                    .init(tag: "postinstall", hostPath: work + "/postinstall", readOnly: true, guestOwner: nil)]
        c.serialLog = work + "/console.log"
        c.macAddress = "52:54:00:ba:4e:02"

        let passt = try await PasstUplink.start(PasstUplink.Config(logPath: work + "/passt.log"))
        let sw = InterimSwitch(uplink: passt, mtu: { [mtu = o.mtu] _ in mtu })
        let port: DgramPort, peer: Int32
        do { (port, peer) = try DgramPort.pair(name: "browser-bake") } catch { sw.stop(); await passt.close(); throw error }
        sw.attach(port, mac: c.macAddress!)
        if proxy.port != 0 {
            let egress = sw.egress
            let service = SwitchInterceptor(service: { fd, guest in proxy.serveDiverted(fd, peer: guest) },
                                            guestMTU: o.mtu) { portID, ip in
                egress.inject(MAC(raw: UInt64(truncatingIfNeeded: portID)), ip)
            }
            egress.setGatewayService(port: proxy.port, service)
        }
        c.network = .datagram(peerFD: peer)
        defer { sw.detach(mac: c.macAddress!); port.close(); sw.stop() }

        var toGuest: [Int32] = [-1, -1], fromGuest: [Int32] = [-1, -1]
        guard acl_pipe_cloexec(&toGuest) == 0, acl_pipe_cloexec(&fromGuest) == 0 else {
            let e = errno
            for fd in toGuest + fromGuest where fd >= 0 { Glibc.close(fd) }
            await passt.close()
            throw MachineError.io("pipe", e)
        }
        c.consolePipes = (input: toGuest[0], output: fromGuest[1])
        let console = SerialConsole(readFD: fromGuest[0], writeFD: toGuest[1], log: work + "/serial.log", output: output)
        defer { console.close() }

        progress("Starting the installer (the agentic-coding image)…")
        let vm = HcsMachine(config: c)
        do { try await vm.start() } catch { await passt.close(); throw error }
        progress("Installing Ubuntu \(o.ubuntuRelease) (amd64) with Chromium (setup.sh, ~20-40 min)…")
        do {
            try await console.buffer.wait(for: "\nSANDBOX_SETUP_DONE", timeout: o.setupTimeout.seconds,
                                          failures: ["\nSANDBOX_SETUP_FAILED:", "SANDBOX_POSTINSTALL_FAILED:",
                                                     "Kernel panic", "Internal error: Oops"])
        } catch {
            _ = await vm.kill()
            await passt.close()
            try? fm.copyItem(atPath: work + "/serial.log", toPath: o.outputDir + "/bake.log.failed")
            throw error
        }
        progress("Shutting the installer down…")
        let stopped = await withTaskGroup(of: HcsMachine.StopInfo?.self) { g in
            g.addTask { await vm.waitUntilStopped() }
            g.addTask { try? await Task.sleep(for: .seconds(90)); return nil }
            let first = await g.next() ?? nil
            g.cancelAll()
            return first
        }
        if stopped == nil { progress("Forcing shutdown…"); _ = await vm.stop(timeout: .seconds(5)) }
        await passt.close()

        // The image: the target's VHDX; its boot files read from a raw
        // copy (Ext4Volume reads raw images).
        progress("Extracting the boot files…")
        let vhdx = MachineConfig.vhdxPath(target)
        let raw = work + "/image.raw"
        try Vhdx.extract(vhdx, toRaw: raw)
        try InterimBake.extractBootFiles(disk: raw, to: work + "/out")
        try? fm.removeItem(atPath: raw)

        // Promote: the boot files, then the disk, then the stamp.
        for f in ["vmlinuz", "initrd.img", "kernel-release"] {
            try? fm.removeItem(atPath: o.outputDir + "/" + f)
            try fm.moveItem(atPath: work + "/out/" + f, toPath: o.outputDir + "/" + f)
        }
        try? fm.removeItem(atPath: o.outputDir + "/base.vhdx")
        try fm.moveItem(atPath: vhdx, toPath: o.outputDir + "/base.vhdx")
        try (o.imageVersion + "\n").write(toFile: o.outputDir + "/image-version", atomically: true, encoding: .utf8)
        try? fm.removeItem(atPath: o.outputDir + "/bake.log")
        try? fm.copyItem(atPath: work + "/serial.log", toPath: o.outputDir + "/bake.log")
        try? fm.removeItem(atPath: work)
        progress("Browser image ready in \(o.outputDir)")
    }
}
