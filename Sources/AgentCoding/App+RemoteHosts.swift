import ArgumentParser
import Cocoa
import Crypto
import Foundation
import IOKit
import SandboxEngine
import Sparkle
import SwiftUI
@preconcurrency import Virtualization

// Connecting to a remote Bromure.

extension ACAppDelegate {
    // MARK: - Scheduled automations

    /// Persist an automation from the editor and replant its next fire
    /// immediately, so the sidebar row shows "next …" without waiting for
    /// the engine's 30-second tick.

    // MARK: - Fat client (connect to a remote bromure-ac and mirror it 1:1)

    /// Wire the SSH server's fat-client `forward` resolver. A `forward
    /// <ip> <port>` from a client resolves to an fd bridged to that VM's
    /// loopback-relay (vsock 5010) — the RELIABLE host→guest path. (A plain TCP
    /// connect to the guest from this app process — or any child of it — gets
    /// EHOSTUNREACH; only unrelated processes can dial guests. Routing over
    /// vsock to the guest's own loopback, which then reaches its 0.0.0.0-bound
    /// dev server at 127.0.0.1:<port>, sidesteps that entirely.)
    @MainActor func installFatClientForwardResolver() {
        RemoteAccessServer.shared.forwardResolver = { ip, port, completion in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let delegate = NSApp.delegate as? ACAppDelegate else { completion(-1); return }
                    delegate.resolveFatClientForward(ip: ip, port: port, completion: completion)
                }
            }
        }
    }

    @MainActor private func resolveFatClientForward(ip: String, port: Int,
                                                    completion: @escaping @Sendable (Int32) -> Void) {
        // A VM's own address: its agent dials its own loopback. Any other
        // address on the VM network (a MetalLB / VM-scoped LoadBalancer IP,
        // owned by ARP or an extra address on a node): relayed through a VM
        // that can reach it, which dials the address itself.
        let owner = runningSessions.values.first(where: { $0.lastIP == ip })
        guard let session = owner ?? relayVM(forVMNetIP: ip),
              let dev = session.sandbox.socketDevice else {
            FatClientLog.log("forward-resolver: no running VM at or reaching \(ip)")
            completion(-1); return
        }
        let header = owner != nil ? "\(port)\n" : "\(ip):\(port)\n"
        dev.connect(toPort: 5010) { result in
            switch result {
            case .success(let conn):
                let vfd = conn.fileDescriptor
                let sent = header.withCString { Darwin.write(vfd, $0, strlen($0)) }
                guard sent > 0 else { FatClientLog.log("forward-resolver: header write failed"); completion(-1); return }
                var sp: [Int32] = [0, 0]
                guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sp) == 0 else { completion(-1); return }
                // Splice the vsock fd (dup'd so it outlives the pump close)
                // to one end of a socketpair on a background thread, retaining
                // `conn` for the connection's lifetime; hand the other end back.
                let dupFD = dup(vfd)
                let peer = sp[1]
                let hold = SpliceRetain(conn)   // keeps the vsock open for the splice
                Thread.detachNewThread {
                    FatForward.splice(dupFD, peer)
                    _ = hold
                }
                FatClientLog.log("forward-resolver: \(ip):\(port) -> vsock relay ok\(owner == nil ? " (via \(session.profile.name))" : "")")
                completion(sp[0])
            case .failure(let err):
                FatClientLog.log("forward-resolver: vsock 5010 connect failed: \(err)")
                completion(-1)
            }
        }
    }

    /// The VM that relays to an address on the VM network no VM owns: a
    /// node of the Kubernetes cluster whose LoadBalancer range holds it
    /// (kube-proxy there answers for MetalLB and VM-scoped Services), else
    /// any cluster node, else any running VM — each reaches the whole
    /// subnet, which the host process can't dial itself.
    @MainActor private func relayVM(forVMNetIP ip: String) -> RunningSession? {
        guard let v = VMNetSwitch.parseIPv4(ip),
              VMNetSwitch.shared.subnet?.containsGuest(ip) == true else { return nil }
        let live = runningSessions.values.filter { $0.sandbox.socketDevice != nil && $0.lastIP != nil }
        let nodes = live.filter { $0.kubeClusterID != nil }
        for cluster in kubeClusterStore.clusters {
            guard let r = cluster.metallbRange else { continue }
            let ends = r.split(separator: "-").compactMap { VMNetSwitch.parseIPv4(String($0)) }
            guard ends.count == 2, (ends[0]...ends[1]).contains(v) else { continue }
            if let n = nodes.first(where: { $0.kubeClusterID == cluster.id }) { return n }
        }
        return nodes.first ?? live.first
    }

    @MainActor func installFatClientUDPForwardResolver() {
        RemoteAccessServer.shared.udpForwardResolver = { ip, completion in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let delegate = NSApp.delegate as? ACAppDelegate else { completion(-1); return }
                    delegate.resolveFatClientForwardUDP(ip: ip, completion: completion)
                }
            }
        }
    }

    /// Like `resolveFatClientForward` but signals the guest relay's UDP mode
    /// ("UDP\n" header). One vsock relay carries all UDP to the guest, framed.
    @MainActor private func resolveFatClientForwardUDP(ip: String,
                                                       completion: @escaping @Sendable (Int32) -> Void) {
        let owner = runningSessions.values.first(where: { $0.lastIP == ip })
        guard let session = owner ?? relayVM(forVMNetIP: ip),
              let dev = session.sandbox.socketDevice else {
            FatClientLog.log("udp-forward-resolver: no running VM at or reaching \(ip)"); completion(-1); return
        }
        // Relayed (see the TCP resolver): the guest sends to `ip` itself.
        let header = owner != nil ? "UDP\n" : "UDP \(ip)\n"
        dev.connect(toPort: 5010) { result in
            switch result {
            case .success(let conn):
                let vfd = conn.fileDescriptor
                let sent = header.withCString { Darwin.write(vfd, $0, strlen($0)) }
                guard sent > 0 else { FatClientLog.log("udp-forward-resolver: header write failed"); completion(-1); return }
                var sp: [Int32] = [0, 0]
                guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sp) == 0 else { completion(-1); return }
                let dupFD = dup(vfd)
                let peer = sp[1]
                let hold = SpliceRetain(conn)
                Thread.detachNewThread { FatForward.splice(dupFD, peer); _ = hold }
                FatClientLog.log("udp-forward-resolver: \(ip) -> vsock UDP relay ok")
                completion(sp[0])
            case .failure(let err):
                FatClientLog.log("udp-forward-resolver: vsock 5010 connect failed: \(err)"); completion(-1)
            }
        }
    }

    @MainActor func installFatClientBrowserMCPResolver() {
        RemoteAccessServer.shared.browserMCPResolver = { vm, completion in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let delegate = NSApp.delegate as? ACAppDelegate else { completion(-1); return }
                    delegate.resolveBrowserMCP(vm: vm, completion: completion)
                }
            }
        }
    }

    /// A fat client opened `browser-mcp <workspaceID>`: hand the SSH bridge a
    /// socketpair end and tell that workspace's browser bridge to splice the
    /// agent's vsock-5830 MCP stream to the other end. The fat client then runs
    /// its OWN BrowserMCPServer over the channel to drive its local browser.
    @MainActor private func resolveBrowserMCP(vm: String,
                                              completion: @escaping @Sendable (Int32) -> Void) {
        guard let id = UUID(uuidString: vm), let bridge = browserMCPBridges[id] else {
            FatClientLog.log("browser-mcp-resolver: no browser bridge for \(vm)")
            completion(-1); return
        }
        var sp: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sp) == 0 else { completion(-1); return }
        bridge.attachRemote(fd: sp[0])
        FatClientLog.log("browser-mcp-resolver: \(vm) attached")
        completion(sp[1])
    }

    /// Open (or focus) the mirror window for a configured remote host.
    @MainActor func openRemoteHost(_ host: RemoteHost) {
        FatClientLog.log("openRemoteHost: \(host.connectLabel)")
        if let existing = remoteHostWindows[host.id] {
            existing.makeKeyAndOrderFront(nil)
            existing.controller.resumeCloud()
            return
        }
        let controller = RemoteHostController(host: host)
        // What that host holds for sessions of ours (a peer's reply to a
        // request from here) is taken the moment its mirror shows it.
        controller.onDelegationsMirrored = { [weak self] c in self?.delegationEngine.remoteMirrorChanged(c) }
        // A Bromure Agent Host's agents get this Mac's delegation MCP, as the
        // sessions of the machine that mirror shows.
        controller.makeDelegationServer = { [weak self, weak controller] in
            guard let self, let controller, let id = controller.agentHostID else { return nil }
            return DelegationMCPServer(profileID: id,
                                       sessions: { [weak controller] in controller?.sessionStore },
                                       engine: { [weak self] in self?.delegationEngine })
        }
        let window = RemoteHostWindow(controller: controller)
        window.center()
        remoteHostWindows[host.id] = window
        window.delegate = self
        updateActivationPolicy()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Open the "Connect to Remote Bromure" window: host details → host-key TOFU
    /// (fingerprint shown, change warned) → public-key auth → password fallback
    /// (inline retry + shake) → mirror window. Editing an existing host carries
    /// its pinned key so a changed key is flagged.
    @MainActor func promptConnectRemoteHost(existing: RemoteHost? = nil) {
        if let w = remoteConnectWindow {
            w.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return
        }
        CloudServers.shared.reload()
        let model = RemoteConnectModel(existing: existing) { [weak self] host in
            self?.remoteConnectWindow?.close()
            self?.remoteConnectWindow = nil
            self?.openRemoteHost(host)
        }
        let hc = NSHostingController(rootView: RemoteConnectView(model: model, onClose: { [weak self] in
            self?.remoteConnectWindow?.close()
            self?.remoteConnectWindow = nil
        }, startInForm: existing != nil,
           onSetUpLocal: ClientOnlyMode.isOn ? { [weak self] in self?.setUpLocalAgentsAction(nil) } : nil))
        let win = NSWindow(contentViewController: hc)
        win.title = "Connect to Remote Bromure"
        win.styleMask = [.titled, .closable]
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.center()
        remoteConnectWindow = win
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func connectRemoteHostMenuAction(_ sender: Any?) {
        promptConnectRemoteHost()
    }

    /// The wizard's "Only as a client": no setup beyond this — open the
    /// server picker, then drop the wizard (picker first, so closing the
    /// wizard never finds the app windowless and quits).
    @MainActor func enterClientOnlyMode() {
        AppLog.stamp("client only: chosen in the wizard")
        ClientOnlyMode.isOn = true
        // Nothing runs here in client only -- This Mac neither. The wizard
        // turns it on when "Directly on this Mac" is chosen; going Back and
        // choosing client only left its Sidecar up, and the flag started it
        // again at every launch (Finding CWE-693, "Client-only transition
        // leaves This Mac Sidecar running").
        LocalMachineHost.shared.endForClientOnly()
        if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        }
        reconcileBootLaunchAgent()
        refreshClientOnlyMenu()
        promptConnectRemoteHost()
        onboarding = nil
        mainWindow?.close()
    }

    /// The wizard debug hook's name for a welcome-step mode.
    static func wizardModeName(_ m: OnboardingWizardModel.Mode?) -> String {
        switch m {
        case .thisMac: return "this-mac"
        case .both: return "both"
        case .clientOnly: return "client-only"
        default: return "sandboxed"
        }
    }

    /// Show "Set Up Agents on This Mac…" only in client only. (A hidden item
    /// is never validated, so validateMenuItem can't bring it back.)
    @MainActor func refreshClientOnlyMenu() {
        func walk(_ menu: NSMenu?) {
            for item in menu?.items ?? [] {
                if item.action == #selector(setUpLocalAgentsAction(_:)) {
                    item.isHidden = !ClientOnlyMode.isOn
                }
                walk(item.submenu)
            }
        }
        walk(NSApp.mainMenu)
    }

    /// Client only → back to the first-run wizard's "Where should your
    /// agents run?". Client only stays on until the wizard finishes with VMs
    /// and/or This Mac (leaveOnboarding); closing it midway changes nothing.
    @MainActor @objc func setUpLocalAgentsAction(_ sender: Any?) {
        if mainWindow != nil, onboarding != nil {
            mainWindow?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        onboarding = nil
        ensureInstallWindow()
        renderSetup()
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Debug: run a password login from inside the GUI app (via the embedded
    /// NIOSSH client), from `BROMURE_FATCLIENT_PROBE=addr:port:user:password`,
    /// and log the classified result.
    @MainActor func debugProbeIfRequested() {
        guard let spec = ProcessInfo.processInfo.environment["BROMURE_FATCLIENT_PROBE"], !spec.isEmpty
        else { return }
        let p = spec.split(separator: ":", maxSplits: 3).map(String.init)
        guard p.count == 4, let port = Int(p[1]) else { return }
        let host = RemoteHost(name: p[0], address: p[0], port: port, user: p[2])
        DispatchQueue.global().async {
            // Debug probe pins to a fresh scan — same contract as the GUI.
            let line = RemoteTransport.scanHostKey(address: host.address,
                                                   port: host.port)?.line
            let r = FatClientNIOSSH.enrollWithPassword(host: host, password: p[3],
                                                       hostKeyLine: line)
            FatClientLog.log("debugProbe (niossh) result: \(r)")
        }
    }

    /// Debug: open the connect window pre-filled from `BROMURE_FATCLIENT_CONNECT`
    /// (`addr:port:user`) and, if it names a reachable host, drive `begin()` so a
    /// snapshot captures the host-key-confirm phase.
    @MainActor func debugOpenConnectIfRequested() {
        guard let spec = ProcessInfo.processInfo.environment["BROMURE_FATCLIENT_CONNECT"], !spec.isEmpty
        else { return }
        let model = RemoteConnectModel { [weak self] host in
            self?.remoteConnectWindow?.close(); self?.remoteConnectWindow = nil
            self?.openRemoteHost(host)
        }
        let parts = spec.split(separator: ":").map(String.init)
        if parts.count >= 1, parts[0] != "1" { model.address = parts[0] }
        if parts.count >= 2 { model.port = parts[1] }
        if parts.count >= 3 { model.user = parts[2] }
        if parts.contains("auto") { model.autoTrust = true }
        let hc = NSHostingController(rootView: RemoteConnectView(model: model, onClose: {}))
        let win = NSWindow(contentViewController: hc)
        win.title = "Connect to Remote Bromure"
        win.styleMask = [.titled, .closable]
        win.isReleasedWhenClosed = false
        win.center(); remoteConnectWindow = win
        win.makeKeyAndOrderFront(nil)
        if !model.address.isEmpty { model.begin() }
        // Snapshot after the async host-key scan resolves.
        if let path = ProcessInfo.processInfo.environment["BROMURE_FATCLIENT_SHOT"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak win] in
                guard let content = win?.contentView else { return }
                content.layoutSubtreeIfNeeded()
                let b = content.bounds
                if b.width > 1, let rep = content.bitmapImageRepForCachingDisplay(in: b) {
                    content.cacheDisplay(in: b, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                }
            }
        }
    }

    /// Auto-open remote windows named in `BROMURE_FATCLIENT_OPEN` (a host id, a
    /// host name, or "all") — used by the two-instance end-to-end test.
    @MainActor func autoOpenRemoteHostsIfRequested() {
        guard let spec = ProcessInfo.processInfo.environment["BROMURE_FATCLIENT_OPEN"], !spec.isEmpty
        else { return }
        FatClientLog.log("autoOpen: spec=\(spec)")
        // "peer:<name>": one of this account's servers, reached through
        // bromure.io (direct or relayed) the way the connect window dials it.
        if spec.hasPrefix("peer:") {
            let name = String(spec.dropFirst(5))
            Task { @MainActor [weak self] in
                guard let cp = ControlPlaneClient.current() else {
                    FatClientLog.log("autoOpen: not signed in to bromure.io"); return
                }
                do {
                    let servers = try await cp.client.listDevices(bearer: cp.bearer).filter { !$0.isSelf && !$0.revoked }
                    FatClientLog.log("autoOpen: bromure.io servers: \(servers.map(\.displayName))")
                    guard let s = servers.first(where: { $0.displayName.caseInsensitiveCompare(name) == .orderedSame })
                    else { return }
                    self?.openRemoteHost(RemoteConnectModel.peerHost(for: s))
                } catch {
                    FatClientLog.log("autoOpen: directory failed: \(error)")
                }
            }
            return
        }
        let hosts = RemoteHostStore.shared.hosts
        FatClientLog.log("autoOpen: \(hosts.count) configured host(s): \(hosts.map(\.name))")
        let targets: [RemoteHost]
        if spec == "all" {
            targets = hosts
        } else if let id = UUID(uuidString: spec) {
            targets = hosts.filter { $0.id == id }
        } else {
            targets = hosts.filter { $0.name == spec || $0.address == spec }
        }
        for h in targets { openRemoteHost(h) }
    }
}
