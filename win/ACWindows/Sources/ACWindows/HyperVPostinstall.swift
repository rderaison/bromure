import CACLinuxShims
import Foundation
import Glibc
import SandboxEngine

/// The bake's postinstall on the Windows server (Linux: postinstall.sh in
/// the Firecracker installer, chrooted into the disk from Alpine). There is
/// no installer VM here, so the downloaded image boots itself, as a
/// workspace does but writable and with no overlay: the kernel argument
/// `systemd.unit=bromure-hv-postinstall.target` starts only what the steps
/// need (shares, the NIC, networkd), and its service runs postinstall.sh
/// live (BROMURE_POSTINSTALL_LIVE) with the `setup` and `postinstall` shares,
/// then powers off (HyperVBootAdapter). The same network as Linux's
/// installer (the interim switch, the uplink, the package proxy), the same
/// console markers. The disk goes to a VHDX for the boot and back to the
/// raw scratch image after.
// @port-skip linux-only: windows-only: the installer VM's postinstall phase, in the image itself
extension InterimBake {
    // @port-skip linux-only: windows-only: see above
    static func runLivePostinstall(_ o: Options, partial: String, setup: String, postinstall: String,
                                   work: String, steps: Int, proxy: AlpinePackageProxy,
                                   progress: @escaping @Sendable (String) -> Void,
                                   output: @escaping @Sendable (Data) -> Void) async throws -> ContinuousClock.Instant {
        let fm = FileManager.default
        let runDir = work + "/run"
        try fm.createDirectory(atPath: runDir, withIntermediateDirectories: true)
        let boot = (try? String(contentsOfFile: work + "/out/cmdline", encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            ?? "console=ttyS0 root=LABEL=root rootfstype=ext4 ro quiet ia32_emulation=0"
        var c = MachineConfig(
            name: "bromure-bake", kernel: work + "/out/vmlinuz", initrd: work + "/out/initrd.img",
            cmdline: boot.replacingOccurrences(of: " quiet", with: "")
                + " systemd.unit=bromure-hv-postinstall.target bromure.postinstall=1 bromure.repo=\(o.alpineCDN)",
            baseImage: partial, overlay: "", vsockCID: 3, runDirectory: runDir)
        c.writeBaseInPlace = true
        c.cpus = o.cpus
        c.memoryMiB = o.memoryMiB
        c.shares = [.init(tag: "setup", hostPath: setup, readOnly: true, guestOwner: nil),
                    .init(tag: "postinstall", hostPath: postinstall, readOnly: true, guestOwner: nil)]
        c.serialLog = work + "/postinstall-console.log"
        c.macAddress = "52:54:00:ba:4e:01"

        // The installer's network (InterimBake.bake's Linux half).
        let passt = try await PasstUplink.start(PasstUplink.Config(logPath: work + "/passt.log"))
        let sw = InterimSwitch(uplink: passt, mtu: { [mtu = o.mtu] _ in mtu })
        let port: DgramPort, peer: Int32
        do { (port, peer) = try DgramPort.pair(name: "bake") } catch { sw.stop(); await passt.close(); throw error }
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
        let customizeLog = CustomizeLog(path: o.customizeScript != nil ? o.customizeLogPath : nil)
        let console = SerialConsole(readFD: fromGuest[0], writeFD: toGuest[1], log: work + "/serial.log",
                                    output: { customizeLog.write($0); output($0) })
        defer { console.close(); customizeLog.close() }

        progress("Converting the image for its postinstall boot…")
        let vm = HcsMachine(config: c)
        progress("Starting the image for its postinstall steps (\(steps) catalog step(s))…")
        do { try await vm.start() } catch { await passt.close(); throw error }
        let t = ContinuousClock.now
        customizeLog.start()
        let timeout = o.customizeScript == nil ? o.postinstallTimeout : max(o.postinstallTimeout, .seconds(90 * 60))
        do {
            try await console.buffer.wait(for: "\nSANDBOX_POSTINSTALL_DONE", timeout: timeout.seconds,
                                          failures: ["\nSANDBOX_POSTINSTALL_FAILED:", "Kernel panic", "Internal error: Oops"])
        } catch {
            _ = await vm.kill()
            await passt.close()
            try? fm.copyItem(atPath: work + "/serial.log", toPath: o.outputDir + "/bake.log.failed")
            throw customizeFailure(error, o)
        }
        progress("Shutting the image down…")
        let stopped = await withTaskGroup(of: HcsMachine.StopInfo?.self) { g in
            g.addTask { await vm.waitUntilStopped() }
            g.addTask { try? await Task.sleep(for: .seconds(60)); return nil }
            let first = await g.next() ?? nil
            g.cancelAll()
            return first
        }
        if stopped == nil { progress("Forcing shutdown…"); _ = await vm.stop(timeout: .seconds(5)) }
        await passt.close()

        // Back to the raw scratch image the rest of the bake reads.
        progress("Writing the image back…")
        let vhdx = try await VhdxCache.shared.converted(partial)
        let back = partial + ".back"
        try Vhdx.extract(vhdx, toRaw: back)
        try? fm.removeItem(atPath: partial)
        guard rename(back, partial) == 0 else { throw MachineError.io("rename \(back)", errno) }
        try? fm.removeItem(atPath: vhdx)
        return t
    }
}
