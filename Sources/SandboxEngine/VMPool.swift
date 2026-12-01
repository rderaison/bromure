import AppKit
import Foundation
import os
import Virtualization

/// Manages a pool of pre-warmed Linux VMs for instant browser windows.
///
/// Pre-boots a VM in the background so that "File > New Browser" is instant.
/// Optional replenishment keeps a spare VM available after a browser launch.
private let bromureDebug = ProcessInfo.processInfo.environment["BROMURE_DEBUG"] != nil

/// Outcome of the guest's boot-time network probe (see on-boot.sh).
/// Drives whether we offer a vmnet repair to the user before a session opens.
public enum NetworkDiagnosis: Sendable {
    /// Guest got an IP, gateway reachable, external reachable.
    case ok
    /// No IP at all — DHCP failed. Both bootpd + NetworkSharing need a kick.
    case noIP
    /// Got an IP, but gateway/external unreachable. NetworkSharing kick.
    case noTraffic
    /// Probe didn't report in time — assume worst-case (no IP).
    case unknown
}

/// Reference holder for an in-flight network probe result.
/// Lets us start the probe in the background without blocking warm-up
/// and read the latest value from any callsite that holds the WarmVM.
public final class NetworkDiagnosisBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: NetworkDiagnosis = .ok
    private var _resolved = false
    public var value: NetworkDiagnosis { lock.withLock { _value } }
    public var resolved: Bool { lock.withLock { _resolved } }
    func set(_ v: NetworkDiagnosis) { lock.withLock { _value = v; _resolved = true } }
}

@MainActor
public final class VMPool {
    /// Optional probe installed by the host app to query the host webcam's
    /// native resolution before launch. Returns (width, height) in pixels.
    /// When nil, ``applyConfig`` falls back to a 1280×720 default.
    public static var webcamResolutionProbe: ((_ cameraID: String?, _ quality: WebcamQuality) -> (width: Int, height: Int))?

    /// A pre-warmed VM ready to be shown to the user.
    public final class RetirementState {
        fileprivate var task: Task<Void, Never>?
        fileprivate var completed = false
    }

    public struct WarmVM {
        public let retirement = RetirementState()
        @MainActor public var resourcesReleased: Bool { retirement.completed }
        public let vm: VZVirtualMachine
        public let ephemeralDisk: EphemeralDisk
        public let serialInput: Pipe
        public let serialOutput: Pipe
        /// Host-side network filter (must stay alive for the VM's lifetime).
        /// nil when using Apple's native VZNATNetworkDeviceAttachment (default).
        /// Created at claim time only when the profile needs filtering or a specific interface.
        public var networkFilter: NetworkFilter?
        /// Monitors serial output for completion markers (used by applyConfig).
        public let serialWaiter: SerialWaiter
        /// MAC address claimed from the pool (release on teardown).
        public var macAddress: String?
        /// Holder for the boot-time network probe result. Updated asynchronously
        /// by a background Task so warm-up doesn't block on the in-guest probe.
        /// Defaults to `.ok` (optimistic) until the probe reports otherwise.
        public let networkDiagnosisBox: NetworkDiagnosisBox
        /// Result of the boot-time network probe — drives repair UI.
        public var networkDiagnosis: NetworkDiagnosis { networkDiagnosisBox.value }
        /// Whether the guest obtained an IP via DHCP during boot.
        public var networkReady: Bool { networkDiagnosisBox.value == .ok }
        /// Network mode the VM was booted/swapped to: "nat" or an interface name for bridged.
        public var bootedNetworkMode: String = "nat"
        public var requestedMetalRenderer = false
        public var graphicsSession: (any HostGraphicsSession)? = nil
        public var additionalGraphicsSessions: [any HostGraphicsSession] = []
        public var graphicsSessions: [any HostGraphicsSession] {
            (graphicsSession.map { [$0] } ?? []) + additionalGraphicsSessions
        }
    }

    private var config: VMConfig
    private let storageDir: URL
    private let imageManager: LinuxImageManager
    /// Web isolates its browser VMs on their own ascending subnet with peer
    /// bridging OFF. AC's embedded browser sets this false so the browser VM
    /// joins the SAME shared-switch subnet as the workspace VMs with peer
    /// bridging ON — the agents and the browser must reach each other (e.g.
    /// the browser loading the agent's dev server). Default true preserves
    /// Web's behaviour.
    private let isolatePeers: Bool
    /// When set, pin the shared switch to `192.168.<octet>.0/24` (fat-client
    /// browser VMs use this so their gateway is a known address for the PAC).
    private let pinnedOctet: UInt8?
    /// Web owns/rebuilds its image, so it boots only a version-matching one.
    /// AC reuses Web's shared image without controlling its version, so it
    /// sets this false to boot whatever complete boot set is present. Default
    /// true preserves Web's behaviour.
    private let requireImageVersion: Bool
    private let experimentalGPU: Bool
    /// Browser disables replacement VMs on hosts with shared browser windows.
    private let automaticallyReplenishes: Bool
    private var warmVM: WarmVM?
    private var shutdownRequested = false
    private var isWarming = false
    private var configListenerDelegate: ConfigListenerDelegate?
    private var configListenerCleanup: (() -> Void)?
    private var rejectListenerDelegate: RejectListenerDelegate?
    private var poolVMDelegate: PoolVMDelegate?
    private var suspendTimer: Timer?
    /// MAC address claimed by an in-flight warmUp() that hasn't set warmVM yet.
    /// Ensures shutdown() can release it even if warmUp is interrupted.
    private var warmingMAC: String?

    public var hasWarmVM: Bool { warmVM != nil }

    /// One claim's outcome: the VM, or — when a VM failed to boot — that
    /// claim's own error (nil when it was cut short by shutdown or had no
    /// VM to give). Per invocation, never shared: concurrent window launches
    /// each claim, and a pool-wide "last error" would let one launch read
    /// (or lose) another's cause. Lets the app show the real cause and retry
    /// network failures when the host network changes.
    public struct ClaimResult {
        public let vm: WarmVM?
        public let error: Error?
    }

    /// Access the pre-warmed VM (e.g. to install serial handlers before claiming).
    public var currentWarmVM: WarmVM? { warmVM }

    public var baseImageExists: Bool { imageManager.baseImageExists }

    /// Update the config used for the next warm-up.
    public func updateConfig(_ config: VMConfig) {
        self.config = config
    }

    public init(config: VMConfig, storageDir: URL? = nil, isolatePeers: Bool = true,
                requireImageVersion: Bool = true, pinnedOctet: UInt8? = nil,
                experimentalGPU: Bool? = nil, automaticallyReplenishes: Bool = true) {
        self.config = config
        self.automaticallyReplenishes = automaticallyReplenishes
        let dir = storageDir ?? VMConfig.defaultStorageDirectory
        self.storageDir = dir
        self.imageManager = LinuxImageManager(storageDir: dir)
        self.isolatePeers = isolatePeers
        self.requireImageVersion = requireImageVersion
        self.pinnedOctet = pinnedOctet
        self.experimentalGPU = experimentalGPU ?? MetalRendererPreference.isEnabled
    }

    /// Pre-warm a VM by booting it to an idle shell prompt.
    ///
    /// The VM boots with no chrome-env, no services — just Alpine at a shell prompt.
    /// The guest xinitrc waits up to 120s for `/tmp/bromure/chrome-ready`, which is
    /// written later by `applyConfig(_:to:)` when the user claims the VM.
    public func warmUp(requestedConfig: VMConfig? = nil) async throws {
        guard !shutdownRequested, !isWarming, warmVM == nil else { return }
        isWarming = true
        defer { isWarming = false }

        let bridgedIface: String?
        if let interface = requestedConfig?.networkInterface, !interface.isEmpty {
            bridgedIface = interface == "nat" ? nil : interface
        } else {
            bridgedIface = Self.defaultBridgedInterface()
        }

        let warm = try await bootVM(bridgedInterface: bridgedIface, requestedConfig: requestedConfig)
        if shutdownRequested {
            _ = await Self.releaseResources(warm)
            warmingMAC = nil
            return
        }
        warmVM = warm
        warmingMAC = nil  // Now tracked by warmVM.macAddress

        // Do NOT inflate the balloon here. Measured on macOS 26 (footprint
        // of the per-VM Virtualization helper): a freshly booted warm VM
        // sits at ~450 MB; inflating the traditional balloon to "keep
        // 512 MB" makes the guest allocate the other 3.5 GB into the
        // balloon, which VZ leaves resident — the helper jumps to the full
        // 4.1 GB within seconds and never comes back down, even after the
        // deflate on claim. The balloon device stays attached (harmless),
        // but inflating it costs memory instead of saving it.

        // Suspend the pre-warmed VM after 30s to save CPU while it waits.
        // VZVirtualMachineView is created at claim time (after resume), so there's
        // no black-screen issue — the view connects to an already-running framebuffer.
        suspendTimer?.invalidate()
        suspendTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let warm = self.warmVM, warm.vm.state == .running else { return }
                Task { @MainActor in
                    do {
                        try await warm.vm.pause()
                        print("[VMPool] Pre-warmed VM suspended to save CPU")
                    } catch {
                        print("[VMPool] Pre-warmed VM suspend failed: \(error)")
                    }
                }
            }
        }
    }

    /// The app-wide network choice (Settings ▸ Network): the interface to
    /// bridge on, or nil for shared NAT.
    private static func defaultBridgedInterface() -> String? {
        let defaults = UserDefaults.standard
        guard defaults.string(forKey: "vm.networkMode") == "bridged",
              let ifName = defaults.string(forKey: "vm.bridgedInterface"),
              !ifName.isEmpty else { return nil }
        return ifName
    }

    /// Boot a fresh VM with the specified network mode.
    /// - Parameter bridgedInterface: Interface name for bridged mode, or nil for NAT.
    /// - Returns: A booted WarmVM ready for claim.
    private func bootVM(bridgedInterface: String?, requestedConfig: VMConfig? = nil) async throws -> WarmVM {
        let config = requestedConfig ?? self.config
        let imageOK = requireImageVersion
            ? imageManager.bootableImageExists   // files + a bootable stamp
            : imageManager.hasBootFiles          // files only (reused image)
        guard imageOK else {
            throw SandboxError.baseImageNotFound
        }

        let ephDisk = EphemeralDisk(baseImageURL: imageManager.linuxDiskURL)
        try ephDisk.create()

        guard let mac = MACAddressPool.shared.claim() else {
            try? ephDisk.destroy()
            throw SandboxError.macPoolExhausted
        }
        warmingMAC = mac

        let bootedNetworkMode = bridgedInterface ?? "nat"

        // Always use VZFileHandleNetworkDeviceAttachment backed by NetworkFilter.
        // This avoids the NO-CARRIER bug from swapping attachment types at runtime.
        // Retry up to 3 times with backoff: on first launch after Gatekeeper approval
        // the vmnet entitlement may not be effective immediately.
        var networkFilter: NetworkFilter?
        for attempt in 1...3 {
            // NAT boots offline too (the shared switch doesn't need the host's
            // details); only bridging needs a real interface.
            if let netInfo = HostNetworkInfo.detect() ?? (bridgedInterface == nil ? .offline : nil) {
                if bridgedInterface == nil {
                    // NAT: route through the process-wide shared switch — one vmnet
                    // interface for the whole app, with our own DHCP handing each
                    // VM a distinct lease (kills #24's same-IP collision and Apple's
                    // bootpd). Web walks the subnet up and keeps VMs isolated; AC's
                    // embedded browser joins the workspace VMs' subnet with peer
                    // bridging on so they can reach each other.
                    VMNetSwitch.shared.configure(ascendingSubnet: isolatePeers,
                                                 bridgePeers: !isolatePeers,
                                                 pinnedOctet: pinnedOctet)
                    if let port = VMNetSwitch.shared.attachPort() {
                        networkFilter = NetworkFilter(networkInfo: netInfo, switchPort: port)
                        if networkFilter == nil { VMNetSwitch.shared.detachPort(port) }
                    }
                    if networkFilter == nil {
                        // Switch couldn't start (e.g. entitlement not yet effective)
                        // — fall back to a per-VM vmnet interface on our own subnet.
                        let subnet = NetworkIdentity.subnet(avoiding: netInfo)
                        networkFilter = NetworkFilter(networkInfo: netInfo, subnet: subnet)
                    }
                } else {
                    networkFilter = NetworkFilter(networkInfo: netInfo, bridgedInterface: bridgedInterface)
                }
            }
            if networkFilter != nil { break }
            if attempt < 3 {
                print("[VMPool] NetworkFilter creation failed (attempt \(attempt)/3), retrying in \(attempt)s...")
                try await Task.sleep(for: .seconds(attempt))
            }
        }
        guard let networkFilter else {
            print("[VMPool] Failed to create NetworkFilter after 3 attempts")
            MACAddressPool.shared.release(mac)
            warmingMAC = nil
            try? ephDisk.destroy()
            throw SandboxError.networkFilterFailed
        }

        let networkAttachment = VZFileHandleNetworkDeviceAttachment(fileHandle: networkFilter.vmFileHandle)
        if bridgedInterface != nil {
            print("[VMPool] Booting VM with bridged networking on \(bridgedInterface!)")
        }

        let vzConfig = try imageManager.buildLinuxVMConfig(
            diskURL: ephDisk.ephemeralURL,
            config: config,
            networkAttachment: networkAttachment,
            macAddress: mac
        )

        var graphicsSession: (any HostGraphicsSession)?
        var additionalGraphicsSessions: [any HostGraphicsSession] = []
        let requestedMetal = experimentalGPU && config.enableGPU && config.enableMetalRenderer &&
            imageManager.supportsExperimentalVirgl && MetalRendererPreference.isSupported
        if requestedMetal, #available(macOS 27.0, *) {
            do {
                guard (1...16).contains(config.experimentalGPUCount), (1...16).contains(config.sharedWindowScanoutCount),
                      config.sharedWindowScanoutCount == 1 || config.experimentalGPUCount == 1 else {
                    throw SandboxError.vmStartFailed("Experimental GPU count must be 1 through 16")
                }
                var sessions: [MacOS27GPUSession] = []
                do {
                    for _ in 0..<config.experimentalGPUCount {
                        sessions.append(try await MacOS27GPUSession.create(
                            width: config.displayWidth, height: config.displayHeight + config.nativeChromeInset,
                            scanoutCount: config.sharedWindowScanoutCount))
                    }
                    vzConfig.customVirtioDevices = sessions.map { $0.configuration }
                    try vzConfig.validate()
                } catch {
                    sessions.forEach { $0.stop() }; vzConfig.customVirtioDevices = []; throw error
                }
                graphicsSession = sessions.first
                additionalGraphicsSessions = Array(sessions.dropFirst())
                print("[VMPool] Sandboxed VirGL/Metal renderer selected (\(sessions.count) GPU devices)")
            } catch {
                print("[VMPool] Experimental GPU unavailable; using software: \(error)")
            }
        }

        let inputPipe = Pipe()
        let outputPipe = Pipe()
        let serial = VZVirtioConsoleDeviceSerialPortConfiguration()
        serial.attachment = VZFileHandleSerialPortAttachment(
            fileHandleForReading: inputPipe.fileHandleForReading,
            fileHandleForWriting: outputPipe.fileHandleForWriting
        )
        vzConfig.serialPorts = [serial]
        try vzConfig.validate()

        let vm = VZVirtualMachine(configuration: vzConfig)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            DispatchQueue.main.async {
                vm.start { result in
                    switch result {
                    case .success: cont.resume()
                    case .failure(let error): cont.resume(throwing: error)
                    }
                }
            }
        }

        let onBoot = "/usr/local/bin/on-boot.sh"
        let waiter = await waitForBoot(outputPipe: outputPipe, inputPipe: inputPipe, onBootDetected: onBoot)

        // Run the in-guest network probe in the background — don't block warm-up.
        // The probe (on-boot.sh) takes ~1–8s on a healthy network and up to ~12s
        // on a broken one. Subscribe via SerialWaiter immediately so the markers
        // aren't lost if the buffer trims, then update the box when one fires.
        let diagnosisBox = NetworkDiagnosisBox()
        Task.detached { [waiter] in
            let diagnosis = await Self.probeNetwork(waiter: waiter, timeout: 15)
            diagnosisBox.set(diagnosis)
            if diagnosis != .ok {
                print("[VMPool] Network diagnosis: \(diagnosis)")
            }
        }

        let poolDelegate = PoolVMDelegate()
        vm.delegate = poolDelegate
        self.poolVMDelegate = poolDelegate

        return WarmVM(
            vm: vm,
            ephemeralDisk: ephDisk,
            serialInput: inputPipe,
            serialOutput: outputPipe,
            networkFilter: networkFilter,
            serialWaiter: waiter,
            macAddress: mac,
            networkDiagnosisBox: diagnosisBox,
            bootedNetworkMode: bootedNetworkMode,
            requestedMetalRenderer: requestedMetal,
            graphicsSession: graphicsSession,
            additionalGraphicsSessions: additionalGraphicsSessions
        )
    }

    /// Claim the pre-warmed VM with a specific config applied at claim time.
    ///
    /// For persistent profiles, the profile disk image is symlinked into the
    /// virtio-fs shared directory so the guest can loop-mount it.
    /// For ephemeral sessions, the shared directory is deleted from the host
    /// so a compromised guest cannot reach any host files.
    ///
    /// Writes chrome-env, starts services, and touches chrome-ready so xinitrc
    /// proceeds. Returns nil if no VM is available; use
    /// ``claimResult(config:profileID:profileImageDir:profileDiskKey:restoreSession:onColdBoot:)``
    /// to learn why.
    public func claim(
        config: VMConfig,
        profileID: UUID? = nil,
        profileImageDir: URL? = nil,
        profileDiskKey: String? = nil,
        restoreSession: Bool = false,
        onColdBoot: (() -> Void)? = nil
    ) async -> WarmVM? {
        await claimResult(config: config, profileID: profileID, profileImageDir: profileImageDir,
                          profileDiskKey: profileDiskKey, restoreSession: restoreSession,
                          onColdBoot: onColdBoot).vm
    }

    /// ``claim(config:profileID:profileImageDir:profileDiskKey:restoreSession:onColdBoot:)``,
    /// also returning this invocation's boot error when it yields no VM.
    public func claimResult(
        config: VMConfig,
        profileID: UUID? = nil,
        profileImageDir: URL? = nil,
        profileDiskKey: String? = nil,
        restoreSession: Bool = false,
        onColdBoot: (() -> Void)? = nil
    ) async -> ClaimResult {
        var failure: Error?
        let vm = await performClaim(config: config, profileID: profileID, profileImageDir: profileImageDir,
                                    profileDiskKey: profileDiskKey, restoreSession: restoreSession,
                                    onColdBoot: onColdBoot, onFailure: { failure = $0 })
        return ClaimResult(vm: vm, error: vm == nil ? failure : nil)
    }

    private func performClaim(
        config: VMConfig,
        profileID: UUID?,
        profileImageDir: URL?,
        profileDiskKey: String?,
        restoreSession: Bool,
        onColdBoot: (() -> Void)?,
        onFailure: (Error) -> Void
    ) async -> WarmVM? {
        guard !shutdownRequested else { return nil }
        var reportedColdBoot = false
        func reportColdBoot() {
            guard !reportedColdBoot else { return }
            reportedColdBoot = true
            onColdBoot?()
        }
        // A parked VM that died (e.g. the pool was restarted) is dropped.
        // Paused is valid (the pool suspends a parked VM after 30s idle).
        if let warm = warmVM, warm.vm.state != .running && warm.vm.state != .paused {
            print("[VMPool] claim: discarding dead warm VM (state=\(warm.vm.state.rawValue))")
            _ = await Self.releaseResources(warm)
            warmVM = nil
        }

        // Check whether the profile needs different networking or rendering than the pool VM.
        // If so, boot a dedicated VM with the right network from the start.
        // The pool VM is left for other profiles that match the global setting.
        let profileNetwork: String
        let profileBridgedIface: String?
        if let profileIface = config.networkInterface, !profileIface.isEmpty {
            if profileIface == "nat" {
                profileNetwork = "nat"
                profileBridgedIface = nil
            } else {
                profileNetwork = profileIface
                profileBridgedIface = profileIface
            }
        } else if let warm = warmVM {
            profileNetwork = warm.bootedNetworkMode
            profileBridgedIface = nil  // will use pool VM as-is
        } else {
            profileBridgedIface = Self.defaultBridgedInterface()
            profileNetwork = profileBridgedIface ?? "nat"
        }

        let profileWantsMetal = experimentalGPU && config.enableGPU && config.enableMetalRenderer &&
            imageManager.supportsExperimentalVirgl && MetalRendererPreference.isSupported
        // Boot a VM for this session when none is parked (the browser
        // never parks one) or the parked one can't serve this config.
        let parkedFits = warmVM.map { warm in
            !(profileNetwork != warm.bootedNetworkMode || profileWantsMetal != warm.requestedMetalRenderer ||
              (profileWantsMetal && (config.experimentalGPUCount > 1 || warm.graphicsSessions.count > 1) &&
               config.experimentalGPUCount != warm.graphicsSessions.count) ||
              (profileWantsMetal && config.sharedWindowScanoutCount != (warm.graphicsSession?.outputCapacity ?? 1)))
        } ?? false
        if !parkedFits {
            reportColdBoot()
            print(warmVM == nil ? "[VMPool] claim: booting a VM for this session"
                  : "[VMPool] claim: profile network or renderer differs from pool — booting dedicated VM")
            if !automaticallyReplenishes, let unused = warmVM {
                warmVM = nil
                suspendTimer?.invalidate()
                suspendTimer = nil
                _ = await Self.releaseResources(unused)
            }
            do {
                let dedicated = try await bootVM(bridgedInterface: profileBridgedIface,
                                                 requestedConfig: config)
                warmingMAC = nil
                guard !shutdownRequested else {
                    _ = await Self.releaseResources(dedicated)
                    return nil
                }
                deflateBalloon(vm: dedicated.vm)
                var warm = dedicated
                warm = applyNetworkFiltering(warm: warm, config: config)
                if let fsDevice = dedicated.vm.directorySharingDevices.first as? VZVirtioFileSystemDevice {
                    if let profileImageDir {
                        fsDevice.share = VZSingleDirectoryShare(directory: VZSharedDirectory(url: profileImageDir, readOnly: false))
                    } else {
                        fsDevice.share = nil
                    }
                }
                await applyConfig(config, to: warm, profileID: profileID, hasProfileDisk: profileImageDir != nil, profileDiskKey: profileDiskKey, restoreSession: restoreSession)
                guard !shutdownRequested else {
                    _ = await Self.releaseResources(warm)
                    return nil
                }
                print("[VMPool] claim: dedicated VM ready")
                // Schedule pool replacement
                scheduleWarmUp(delay: .seconds(3))
                return warm
            } catch {
                print("[VMPool] claim: dedicated VM boot failed: \(error)")
                onFailure(error)
                return nil
            }
        }

        guard var warm = warmVM else {
            print("[VMPool] claim: no warm VM available")
            return nil
        }
        warmVM = nil
        suspendTimer?.invalidate()
        suspendTimer = nil
        print("[VMPool] claim: got warm VM (state=\(warm.vm.state.rawValue))")

        // Resume if the pre-warmed VM was suspended to save CPU
        if warm.vm.state == .paused {
            do {
                try await warm.vm.resume()
                print("[VMPool] Resumed pre-warmed VM for claim")
            } catch {
                print("[VMPool] Failed to resume pre-warmed VM: \(error)")
                _ = await Self.releaseResources(warm)
                return nil
            }
        }

        guard !shutdownRequested else {
            _ = await Self.releaseResources(warm)
            return nil
        }
        // Deflate balloon — give all memory back before running the browser
        deflateBalloon(vm: warm.vm)
        print("[VMPool] claim: balloon deflated")

        // Apply filtering to the existing NetworkFilter (same attachment type,
        // no VZ attachment swap needed — just host-side rule changes).
        warm = applyNetworkFiltering(warm: warm, config: config)
        print("[VMPool] claim: network filtering applied")

        // Point the virtio-fs share to the profile's image directory,
        // or disconnect it entirely for ephemeral sessions.
        if let fsDevice = warm.vm.directorySharingDevices.first as? VZVirtioFileSystemDevice {
            if let profileImageDir {
                fsDevice.share = VZSingleDirectoryShare(
                    directory: VZSharedDirectory(url: profileImageDir, readOnly: false)
                )
            } else {
                fsDevice.share = nil
            }
        }
        print("[VMPool] claim: fs share configured, applying config...")

        await applyConfig(config, to: warm, profileID: profileID, hasProfileDisk: profileImageDir != nil, profileDiskKey: profileDiskKey, restoreSession: restoreSession)
        print("[VMPool] claim: config applied, returning VM")
        guard !shutdownRequested else {
            _ = await Self.releaseResources(warm)
            return nil
        }
        return warm
    }

    /// Schedule a warm-up after a delay, to avoid resource contention with the
    /// session that just launched.
    public func scheduleWarmUp(delay: Duration = .seconds(20)) {
        guard automaticallyReplenishes, !shutdownRequested else { return }
        Task {
            try? await Task.sleep(for: delay)
            try? await warmUp()
        }
    }

    /// Apply a profile's config to a booted-but-idle VM.
    ///
    /// Writes chrome-env, starts network services, unlocks LUKS disk if needed,
    /// and THEN touches chrome-ready to unblock xinitrc.
    /// The output pipe must remain readable (drain handler) to prevent the VM
    /// from blocking on console writes.
    /// Send a shell command over serial and wait for a unique marker in the output.
    private func serialExec(_ cmd: String, marker: String, input: FileHandle, waiter: SerialWaiter, timeout: TimeInterval = 10) async {
        input.write(Data((cmd + " && echo \(marker)\n").utf8))
        await waiter.waitFor(marker, timeout: timeout)
    }

    /// Config agent vsock port — must match config-agent.py.
    private static let configPort: UInt32 = 5000

    private func applyConfig(_ config: VMConfig, to warm: WarmVM, profileID: UUID?, hasProfileDisk: Bool, profileDiskKey: String?, restoreSession: Bool) async {
        let t0 = CFAbsoluteTimeGetCurrent()

        print("[VMPool] Applying config: homePage='\(config.homePage)' forceDarkMode=\(config.forceDarkMode) adBlocking=\(config.enableAdBlocking)")


        // Network filtering is already activated in claim() before applyConfig.

        // Build JSON config for the guest config-agent
        let profileMountPoint = profileID.map { "/home/chrome/.\($0.uuidString)" }
        var cfg: [String: Any] = [
            "chromeURL": config.homePage
        ]

        // Profile disk
        if hasProfileDisk, let mountPoint = profileMountPoint {
            cfg["profileDisk"] = true
            cfg["profileMount"] = mountPoint
            cfg["profileDir"] = mountPoint
            if let profileDiskKey { cfg["profileDiskKey"] = profileDiskKey }
            if restoreSession { cfg["restoreSession"] = true }
        }

        if config.forceDarkMode { cfg["darkMode"] = true }
        // Squid always runs (unless custom proxy is set), so always flag useProxy
        if config.proxyHost == nil { cfg["useProxy"] = true }
        // Direct-connection mode (AC's embedded browser): no proxy flag at all.
        if config.directConnection { cfg["directConnection"] = true }
        // CDP-over-LAN (VM↔VM): let the workspace VM drive Chromium's DevTools
        // straight over vmnet TCP (host out of the CDP path — host-driven CDP
        // wedged the VZ main queue). config-agent turns these into chrome-env
        // vars that gate `cdp-lan-forwarder`. Only on the vmnet switch, where a
        // VMNetSwitch ACL restricts :cdpLanPort to the paired workspace VM; a
        // bridged VM sits on the physical LAN with no such filter, so we skip
        // it there. Absent for every client that doesn't set the flag —
        // including shipped Bromure Web — which keeps this image compatible.
        if config.exposeCDPOverLAN, let secret = config.cdpSecret,
           warm.bootedNetworkMode == "nat" {
            cfg["cdpLanAccess"] = true
            cfg["cdpSecret"] = secret
            cfg["cdpLanPort"] = config.cdpLanPort ?? 9223
            if let allowedIP = config.cdpAllowedIP { cfg["cdpAllowedIP"] = allowedIP }
        }
        // Fat-client browser pane: host-supplied PAC (routes the remote subnet
        // through the SOCKS forwarder). Takes precedence over the above in
        // config-agent, so the browser reaches the remote guest's dev server.
        if let pac = config.proxyPacBase64 { cfg["proxyPacB64"] = pac }
        if warm.graphicsSessions.count > 1 { cfg["experimentalGPUCount"] = warm.graphicsSessions.count }
        cfg["graphicsBackend"] = config.enableGPU ? (warm.graphicsSession?.backendName ?? "software") : "software"
        if !config.enableGPU { cfg["disableGPU"] = true }
        if !config.enableWebGL { cfg["disableWebGL"] = true }
        if config.enableGPU { cfg["gpuAccel"] = true }
        if config.enableZeroCopy { cfg["zeroCopy"] = true }
        // Opt-out key: hosts that never send it keep hardware decoding.
        if !config.hardwareVideoDecode { cfg["disableHardwareVideoDecode"] = true }
        if config.enableSmoothScrolling { cfg["smoothScrolling"] = true }
        if config.phishingWarning { cfg["phishingGuard"] = true }
        if config.swapCmdCtrl { cfg["swapCmdCtrl"] = true }
        if config.enableFileTransfer { cfg["fileTransfer"] = true }
        if config.enableClipboardSharing { cfg["clipboard"] = true }
        if config.enablePasskeys { cfg["passkeys"] = true }
        if config.enablePasswords { cfg["passwords"] = true }
        if config.blockMalwareSites { cfg["blockMalware"] = true }
        if config.enableAdBlocking { cfg["adBlocking"] = true }
        // Absent = chromium; config-agent maps "chrome" / "brave" to the
        // google-chrome-stable / brave-browser binary in chrome-env's
        // BROWSER_BIN.
        if config.browser != .chromium { cfg["browser"] = config.browser.rawValue }
        if let token = config.chromeEnrollmentToken {
            cfg["chromeEnrollmentToken"] = token
        }
        cfg["currentTime"] = Int(Date().timeIntervalSince1970)
        // Per-VM MTU clamp. VPNs (WireGuard ~1420, IKEv2 ~1400) push
        // path MTU below 1500 and PMTUD doesn't always recover. Default
        // 1280 (IPv6 minimum) is safe; override via:
        //   defaults write io.bromure.app vm.mtu -int <value>
        cfg["mtu"] = VMConfig.resolvedNICMTU()

        // Key repeat feel — translate macOS InitialKeyRepeat + KeyRepeat
        // into X11's xset r rate format so typing in Chromium matches
        // typing in Safari on the host.
        let kr = VMConfig.detectKeyRepeat()
        cfg["keyRepeatDelayMs"] = kr.delayMs
        cfg["keyRepeatRateHz"]  = kr.rateHz
        if config.vpnMode == .cloudflareWarp { cfg["enableWarp"] = true }
        if config.warpAutoConnect { cfg["warpAutoConnect"] = true }
        if config.vpnMode == .wireGuard, let wgConf = config.wireGuardConfig, !wgConf.isEmpty {
            cfg["enableWireGuard"] = true
            cfg["wireGuardConfig"] = wgConf
            if config.wireGuardAutoConnect { cfg["wireGuardAutoConnect"] = true }
        }
        if let server = config.ikev2Server, !server.isEmpty {
            cfg["enableIKEv2"] = true
            cfg["ikev2Server"] = server
            if let remoteID = config.ikev2RemoteID { cfg["ikev2RemoteID"] = remoteID }
            if let method = config.ikev2AuthMethod { cfg["ikev2AuthMethod"] = method }
            if let username = config.ikev2Username { cfg["ikev2Username"] = username }
            if let password = config.ikev2Password { cfg["ikev2Password"] = password }
            if let psk = config.ikev2PSK { cfg["ikev2PSK"] = psk }
            if let cert = config.ikev2ClientCert { cfg["ikev2ClientCert"] = cert }
            if let pass = config.ikev2CertPassphrase { cfg["ikev2CertPassphrase"] = pass }
            cfg["ikev2UseDNS"] = config.ikev2UseDNS
            if config.ikev2AutoConnect { cfg["ikev2AutoConnect"] = true }
            if let proxyHost = config.ikev2ProxyHost, !proxyHost.isEmpty,
               let proxyPort = config.ikev2ProxyPort, proxyPort > 0 {
                cfg["ikev2ProxyHost"] = proxyHost
                cfg["ikev2ProxyPort"] = proxyPort
                if let u = config.ikev2ProxyUsername { cfg["ikev2ProxyUsername"] = u }
                if let p = config.ikev2ProxyPassword { cfg["ikev2ProxyPassword"] = p }
            }
        }
        if config.vpnMode == .openVPN, let ovpn = config.openVPNConfig, !ovpn.isEmpty {
            cfg["enableOpenVPN"] = true
            cfg["openVPNConfig"] = ovpn
            if let username = config.openVPNUsername { cfg["openVPNUsername"] = username }
            if let password = config.openVPNPassword { cfg["openVPNPassword"] = password }
            if config.openVPNAutoConnect { cfg["openVPNAutoConnect"] = true }
        }
        if let proxyHost = config.proxyHost, let proxyPort = config.proxyPort {
            cfg["proxyHost"] = proxyHost
            cfg["proxyPort"] = proxyPort
            if let u = config.proxyUsername { cfg["proxyUsername"] = u }
            if let p = config.proxyPassword { cfg["proxyPassword"] = p }
        }
        if config.enableLinkSender {
            cfg["linkSender"] = true
        }
        if config.enableWebcam {
            cfg["webcam"] = true
            let probeT0 = CFAbsoluteTimeGetCurrent()
            let res = Self.webcamResolutionProbe?(config.webcamDeviceID, config.webcamQuality)
                ?? (width: 1280, height: 720)
            print("[VMPool] webcam probe: \(res.width)x\(res.height) in \(Int((CFAbsoluteTimeGetCurrent() - probeT0) * 1000))ms")
            cfg["webcamWidth"] = res.width
            cfg["webcamHeight"] = res.height
        }
        if config.enableAudio {
            cfg["audio"] = true
            if config.audioVolume < 100 { cfg["audioVolume"] = config.audioVolume }
        }
        if config.enableMicrophone { cfg["microphone"] = true }
        if config.blockDownloads { cfg["blockDownloads"] = true }
        if config.enableAutomation { cfg["automation"] = true }
        if config.nativeChrome { cfg["nativeChrome"] = true }
        if config.allowPrinting { cfg["allowPrinting"] = true }
        if ProcessInfo.processInfo.environment["BROMURE_DEBUG_CLAUDE"] != nil {
            cfg["debugShell"] = true
        }
        if config.traceLevel != .disabled { cfg["traceLevel"] = config.traceLevel.rawValue }
        if !config.rootCAs.isEmpty { cfg["rootCAs"] = config.rootCAs }

        // Managed-profile mTLS: if this session's profile has a server-issued
        // leaf cert on disk, hand the cert + key + CA to the guest so it can
        // import them into the chrome user's NSS database before Chromium
        // starts. The private key material is kept in Keychain on the host
        // and copied into the (ephemeral) guest only for this session.
        //
        // We also pass the analytics endpoint's scheme+host so the guest can
        // drop a Chromium `AutoSelectCertificateForUrls` policy — that's
        // what stops Chrome from showing a cert-picker dialog every time
        // something under the guest hits the endpoint in-browser.
        if let pid = profileID,
           let mtls = ManagedProfileStore.shared.mtlsMaterial(profileId: pid) {
            var mtlsCfg: [String: Any] = [
                "certPem": mtls.certPem,
                "keyPem":  mtls.keyPem,
                "caPem":   mtls.caPem,
            ]
            let endpoint = CloudTracePolicy.defaultEndpoint
            if let scheme = endpoint.scheme, let host = endpoint.host {
                mtlsCfg["autoSelectURL"] = "\(scheme)://\(host)"
            }
            cfg["mtls"] = mtlsCfg

            // Corporate-site gating. `corporateWebsites` is a list of
            // hostnames (with or without www., scheme, port, path — the
            // guest-side extension normalizes them). `openExternalInPrivate`
            // toggles between the redirect-to-private and banner behaviors.
            // Managed sessions only; unmanaged flows don't get the extension
            // loaded at all (config-agent gates on cfg["corporateGuard"]).
            if let profile = ManagedProfileStore.shared.profile(id: pid) {
                var guardCfg: [String: Any] = [:]
                if case .array(let arr) = profile.settings["corporateWebsites"] {
                    let hosts = arr.compactMap { entry -> String? in
                        if case .string(let s) = entry { return s }
                        return nil
                    }
                    guardCfg["corporateWebsites"] = hosts
                }
                if case .bool(let b) = profile.settings["openExternalInPrivate"] {
                    guardCfg["openExternalInPrivate"] = b
                }
                // Only plumb when the admin actually configured at least
                // one of the keys. Absence of both → extension stays off.
                if !guardCfg.isEmpty {
                    cfg["corporateGuard"] = guardCfg
                }
            }
        }

        // Corporate-guard's `openExternalInPrivate` flow hands URLs back to
        // the host via the same cross-profile-open plumbing LinkSender uses.
        // Force link-sender on when the managed profile requires it — the
        // two features share infrastructure (vsock relay + host-side bridge),
        // and without it the handoff silently drops on the floor. Must run
        // AFTER cfg["corporateGuard"] is populated above.
        if let g = cfg["corporateGuard"] as? [String: Any],
           (g["openExternalInPrivate"] as? Bool) == true {
            cfg["linkSender"] = true
        }
        cfg["locale"] = config.locale

        let validExtIDs = config.userExtensionIDs.filter { ExtensionCache.isValidExtensionID($0) }
        if !validExtIDs.isEmpty {
            cfg["userExtensionIDs"] = validExtIDs
        }

        // Display scale: resolved from UserDefaults override or host detection.
        // Must stay in sync with the nativeChromeInset baked into VMConfig.
        cfg["displayScale"] = VMConfig.resolvedDisplayScale()

        // Developer perf knobs, applied by config-agent in the guest:
        //   defaults write io.bromure.app vm.extraChromeFlags -string "--foo --bar"
        //   defaults write io.bromure.app vm.chromeEnvExtra -string "LP_NUM_THREADS=8"
        var extraChromeFlags = UserDefaults.standard.string(forKey: "vm.extraChromeFlags") ?? ""
        if warm.graphicsSession?.backendName == "virgl" {
            // The Metal renderer exposes GLES; Chromium's desktop GL path needs a core profile.
            extraChromeFlags = "--use-angle=gles " + extraChromeFlags
        }
        // Software display compositing. The guest has no GPU: virtio-gpu
        // offers no 3D, so "GPU acceleration" runs Chromium's GL compositor
        // on llvmpipe (CPU). Measured while flinging a page (7 vCPUs, 2x
        // display): the GL compositor burns ~150% CPU at 60 Hz / ~280% at
        // 120 Hz; the software compositor does the same frames at ~46% /
        // ~90% with identical frame timing. Less CPU per frame is also
        // what keeps 120 Hz scrolling from dropping frames.
        // Escape hatch: defaults write io.bromure.app vm.gpuCompositing -bool YES
        if config.enableGPU, warm.graphicsSession == nil,
           !(UserDefaults.standard.object(forKey: "vm.gpuCompositing") as? Bool ?? false) {
            extraChromeFlags = (extraChromeFlags + " --disable-gpu-compositing")
                .trimmingCharacters(in: .whitespaces)
        }
        // GPU off (--disable-gpu) with WebGL on: Chromium no longer falls back
        // to SwiftShader for WebGL on its own, so WebGL would silently vanish.
        if !config.enableGPU, config.enableWebGL {
            extraChromeFlags = (extraChromeFlags + " --enable-unsafe-swiftshader")
                .trimmingCharacters(in: .whitespaces)
        }
        // Profile opt-out of strict site isolation (Performance pane). The
        // switch is the only host-side lever: `--disable-features=
        // SitePerProcess` is overridden by config-agent's later
        // `--disable-features=LcdText`, and `--renderer-process-limit` is
        // a soft cap that strict isolation ignores (64 vs 70 renderers).
        // `--test-type` only suppresses Chromium's "unsupported command-line
        // flag" infobar that the switch would otherwise show in the page
        // area (it is what chromedriver passes for the same reason); it
        // also skips the default-browser and first-run prompts, both
        // already disabled here.
        if !config.strictSiteIsolation {
            extraChromeFlags = (extraChromeFlags + " --disable-site-isolation-trials --test-type")
                .trimmingCharacters(in: .whitespaces)
        }
        // Direct connection: force DIRECT even on an already-built image whose
        // baked config-agent still emits --proxy-server. Chromium honors
        // --no-proxy-server over --proxy-server regardless of order, and
        // config-agent appends extraChromeFlags AFTER its proxy flag.
        if config.directConnection {
            extraChromeFlags = (extraChromeFlags + " --no-proxy-server")
                .trimmingCharacters(in: .whitespaces)
        }
        if !extraChromeFlags.isEmpty {
            cfg["extraChromeFlags"] = extraChromeFlags
        }
        // Host screen refresh rate → guest display mode. resize-watcher.sh
        // (images that ship it) synthesises a matching modeline so a
        // ProMotion Mac gets 120 Hz scrolling instead of virtio-gpu's
        // 60 Hz. Older images ignore the variable.
        // Override: defaults write io.bromure.app vm.displayHz -int 60
        var envExtra = UserDefaults.standard.string(forKey: "vm.chromeEnvExtra") ?? ""
        let hz: Int = {
            let forced = UserDefaults.standard.integer(forKey: "vm.displayHz")
            if forced > 0 { return forced }
            let screens = NSScreen.screens.map(\.maximumFramesPerSecond)
            return min(max(screens.max() ?? 60, 60), 120)
        }()
        if hz > 60 {
            // config-agent splits entries on newlines / semicolons.
            envExtra = (envExtra + "\nDISPLAY_HZ=\(hz)").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if !envExtra.isEmpty {
            cfg["chromeEnvExtra"] = envExtra
        }

        // App version — used by config-agent for the EV device-identity
        // file (not the user-agent, which no longer carries a Bromure tag).
        if let version = Bundle.main.infoDictionary?["CFBundleVersion"] as? String {
            cfg["appVersion"] = version
        }

        // User-Agent: empty = the guest's Linux Chrome identity; non-empty
        // overrides verbatim, except that a preset's Chrome version follows
        // the installed browser. Always pass it so the guest knows the choice.
        cfg["userAgent"] = config.userAgent
        if ProfileSettings.userAgentTracksBrowser(config.userAgent) { cfg["userAgentTracksBrowser"] = true }
        // A macOS identity's Client Hints report this Mac's OS version, as
        // Chrome on this Mac would.
        let os = ProcessInfo.processInfo.operatingSystemVersion
        cfg["hostOSVersion"] = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"

        // Test suite: inject TEST_SUITE flag and expectations for guest test-runner.sh
        if config.testSuite {
            cfg["TEST_SUITE"] = "1"
            cfg["TEST_EXPECT_URL"] = config.homePage
            cfg["TEST_EXPECT_DARK_MODE"] = config.forceDarkMode ? "1" : "0"
            cfg["TEST_EXPECT_GPU"] = config.enableGPU ? "1" : "0"
            cfg["TEST_EXPECT_WEBGL"] = config.enableWebGL ? "1" : "0"
            cfg["TEST_EXPECT_AUDIO"] = config.enableAudio ? "1" : "0"
            if config.enableAudio && config.audioVolume < 100 {
                cfg["TEST_EXPECT_VOLUME"] = "\(config.audioVolume)"
            }
            cfg["TEST_EXPECT_CLIPBOARD"] = config.enableClipboardSharing ? "1" : "0"
            cfg["TEST_EXPECT_FILE_TRANSFER"] = config.enableFileTransfer ? "1" : "0"
            cfg["TEST_EXPECT_BLOCK_DOWNLOADS"] = config.blockDownloads ? "1" : "0"
            if let proxyHost = config.proxyHost {
                cfg["TEST_EXPECT_PROXY_HOST"] = proxyHost
            }
            let needsInternalProxy = config.enableAdBlocking || config.vpnMode == .cloudflareWarp || config.blockMalwareSites
            cfg["TEST_EXPECT_INTERNAL_PROXY"] = needsInternalProxy && config.proxyHost == nil ? "1" : "0"
            cfg["TEST_EXPECT_DNSMASQ"] = needsInternalProxy ? "1" : "0"
            cfg["TEST_EXPECT_SQUID"] = needsInternalProxy ? "1" : "0"
            cfg["TEST_EXPECT_MALWARE_DNS"] = config.blockMalwareSites ? "1" : "0"
            cfg["TEST_EXPECT_PHISHING"] = config.phishingWarning ? "1" : "0"
            cfg["TEST_EXPECT_LINK_SENDER"] = config.enableLinkSender ? "1" : "0"
            cfg["TEST_EXPECT_WEBCAM"] = config.enableWebcam ? "1" : "0"
            cfg["TEST_EXPECT_MICROPHONE"] = config.enableMicrophone ? "1" : "0"
            cfg["TEST_EXPECT_WEBRTC_BLOCKED"] = (!config.enableWebcam && !config.enableMicrophone) ? "1" : "0"
            cfg["TEST_EXPECT_LOCALE"] = config.locale
            cfg["TEST_EXPECT_CA_COUNT"] = "\(config.rootCAs.count)"
            cfg["TEST_EXPECT_SWAP_CMD_CTRL"] = config.swapCmdCtrl ? "1" : "0"
            cfg["TEST_EXPECT_USER_AGENT"] = "1"
        }

        // Send config to guest via vsock.
        // Host listens on port 5000; guest config-agent.py connects to it.
        guard let socketDevice = warm.vm.socketDevices.first as? VZVirtioSocketDevice else {
            print("[VMPool] ERROR: no vsock device available for config agent")
            return
        }

        do {
            let jsonData = try JSONSerialization.data(withJSONObject: cfg)
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                // Guard against double-resume (timeout vs cancel handler race)
                let resumed = OSAllocatedUnfairLock(initialState: false)
                let safeResume = {
                    let alreadyResumed = resumed.withLock { val -> Bool in
                        if val { return true }
                        val = true
                        return false
                    }
                    if !alreadyResumed { cont.resume() }
                }

                let cleanup = {
                    socketDevice.removeSocketListener(forPort: Self.configPort)
                    self.configListenerDelegate = nil
                    self.configListenerCleanup = nil
                }
                let delegate = ConfigListenerDelegate(jsonData: jsonData, onDone: {
                    cleanup()
                    safeResume()
                })
                let listener = VZVirtioSocketListener()
                listener.delegate = delegate
                socketDevice.setSocketListener(listener, forPort: Self.configPort)
                self.configListenerDelegate = delegate
                self.configListenerCleanup = cleanup

                // No timeout — the config-agent retries indefinitely and will
                // always connect eventually. A timeout here would silently
                // leave the VM without config (black screen, no Chrome).
            }
        } catch {
            print("[VMPool] ERROR: failed to serialize config JSON: \(error)")
        }

        // Close vsock for disabled agents so they exit cleanly instead of retrying.
        // Agents started at boot will connect and get an immediate EOF → clean exit.
        // For link-sender: also keep 5300 open if corporate-guard forced it on,
        // otherwise the guest's link-agent would get EOF and corporate-guard's
        // cross-profile handoff (which routes through the same channel) would
        // silently break.
        let linkSenderOn = config.enableLinkSender || (cfg["linkSender"] as? Bool == true)
        let rejectPorts: [UInt32] = [
            config.enableFileTransfer ? 0 : 5100,
            linkSenderOn              ? 0 : 5300,
            config.enableWebcam       ? 0 : 5400,
        ].filter { $0 != 0 }

        if !rejectPorts.isEmpty {
            let rejectDelegate = RejectListenerDelegate()
            for port in rejectPorts {
                let listener = VZVirtioSocketListener()
                listener.delegate = rejectDelegate
                socketDevice.setSocketListener(listener, forPort: port)
            }
            self.rejectListenerDelegate = rejectDelegate
            // Remove reject listeners after a few seconds (agents will have connected and exited)
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                for port in rejectPorts {
                    socketDevice.removeSocketListener(forPort: port)
                }
                self?.rejectListenerDelegate = nil
            }
        }

        print("[VMPool] applyConfig total: \(String(format: "%.1f", CFAbsoluteTimeGetCurrent() - t0))s")
    }

    // MARK: - Network hot-swap

    /// Read DNS override servers from UserDefaults.
    private static func readDNSOverride() -> [UInt32] {
        guard let dnsString = UserDefaults.standard.string(forKey: "vm.dnsServers"),
              !dnsString.trimmingCharacters(in: .whitespaces).isEmpty else { return [] }
        return dnsString.split(separator: ",")
            .compactMap { HostNetworkInfo.parseIPv4(String($0).trimmingCharacters(in: .whitespaces)) }
    }

    /// Enable filtering rules on the VM's existing NetworkFilter.
    /// The attachment type is never changed — only host-side filter rules are applied.
    private func applyNetworkFiltering(warm: WarmVM, config: VMConfig) -> WarmVM {
        let warm = warm

        if config.isolateFromLAN {
            if let filter = warm.networkFilter {
                // A VPN server the user pointed this profile at must stay
                // reachable even when it sits on the LAN / a private range
                // (a home WireGuard box, a corporate OpenVPN concentrator).
                // Set before activating so the first packet already sees it.
                filter.allowVPNEndpoints(Self.vpnEndpointAddresses(for: config))
                filter.activateFiltering()
            }
        }
        if let allowedPorts = config.allowedPorts {
            if let filter = warm.networkFilter {
                // If a VPN is configured, its tunnel endpoint must stay
                // reachable regardless of how strict the user's allowlist is —
                // otherwise locking the list to e.g. "80,443" would prevent
                // WARP / WireGuard / IKEv2 from ever connecting.
                let vpnPorts = Self.vpnEndpointPorts(for: config)
                let merged: String
                if vpnPorts.isEmpty {
                    merged = allowedPorts
                } else {
                    let vpnSpec = vpnPorts.map(String.init).joined(separator: ",")
                    merged = allowedPorts.isEmpty ? vpnSpec : "\(allowedPorts),\(vpnSpec)"
                }
                filter.activatePortFiltering(merged)
            }
        }

        return warm
    }

    /// Ports the restrict-outgoing-ports filter must always allow so the
    /// configured VPN can establish its tunnel. Pure function — safe to call
    /// from any context.
    nonisolated static func vpnEndpointPorts(for config: VMConfig) -> [UInt16] {
        switch config.vpnMode {
        case .none:
            return []
        case .cloudflareWarp:
            // WARP's MASQUE tunnel runs over UDP/2408.
            return [2408]
        case .wireGuard:
            // Parse the `Endpoint = host:port` line(s) from the .conf.
            // Fall back to WireGuard's conventional port if missing.
            guard let conf = config.wireGuardConfig, !conf.isEmpty else { return [51820] }
            let ports = parseWireGuardEndpointPorts(conf)
            return ports.isEmpty ? [51820] : ports
        case .ikev2:
            // strongSwan defaults: IKE on UDP/500, NAT traversal on UDP/4500.
            return [500, 4500]
        case .openVPN:
            // Parse `remote host port [proto]` line(s) from the .ovpn.
            // Fall back to OpenVPN's conventional UDP/1194.
            guard let conf = config.openVPNConfig, !conf.isEmpty else { return [1194] }
            let ports = parseOpenVPNRemotePorts(conf)
            return ports.isEmpty ? [1194] : ports
        }
    }

    /// The configured VPN server(s) given as literal IPv4 addresses, with the
    /// port the tunnel uses — what LAN isolation must let through. Hostnames
    /// are skipped: they resolve to public addresses in practice, and those
    /// are never blocked. Pure function — safe to call from any context.
    nonisolated static func vpnEndpointAddresses(for config: VMConfig) -> [VPNEndpoint] {
        switch config.vpnMode {
        case .none, .cloudflareWarp:
            // WARP's endpoints are Cloudflare's public anycast addresses.
            return []
        case .wireGuard:
            guard let conf = config.wireGuardConfig else { return [] }
            var out: [VPNEndpoint] = []
            for line in conf.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard trimmed.lowercased().hasPrefix("endpoint"),
                      let eq = trimmed.firstIndex(of: "=") else { continue }
                let value = trimmed[trimmed.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                guard let colon = value.lastIndex(of: ":"),
                      let ip = HostNetworkInfo.parseIPv4(String(value[..<colon])),
                      let port = UInt16(value[value.index(after: colon)...]) else { continue }
                out.append(VPNEndpoint(ip: ip, port: port))
            }
            return out
        case .ikev2:
            guard let server = config.ikev2Server?.trimmingCharacters(in: .whitespaces),
                  let ip = HostNetworkInfo.parseIPv4(server) else { return [] }
            return [VPNEndpoint(ip: ip, port: 500), VPNEndpoint(ip: ip, port: 4500)]
        case .openVPN:
            guard let conf = config.openVPNConfig else { return [] }
            let lines = conf.split(whereSeparator: { $0 == "\n" || $0 == "\r" })
                .map { $0.trimmingCharacters(in: .whitespaces) }
            // A bare `remote host` uses the config-wide `port N` (default 1194).
            var defaultPort: UInt16 = 1194
            for line in lines {
                let tokens = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
                if tokens.count >= 2, tokens[0].lowercased() == "port", let p = UInt16(tokens[1]) {
                    defaultPort = p
                }
            }
            var out: [VPNEndpoint] = []
            for line in lines {
                let tokens = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
                guard tokens.count >= 2, tokens[0].lowercased() == "remote",
                      let ip = HostNetworkInfo.parseIPv4(String(tokens[1])) else { continue }
                let port = tokens.count >= 3 ? (UInt16(tokens[2]) ?? defaultPort) : defaultPort
                out.append(VPNEndpoint(ip: ip, port: port))
            }
            return out
        }
    }

    nonisolated private static func parseOpenVPNRemotePorts(_ conf: String) -> [UInt16] {
        var ports: [UInt16] = []
        for line in conf.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.lowercased().hasPrefix("remote ") else { continue }
            // "remote host port [proto]" — the port is the 3rd whitespace token.
            let tokens = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard tokens.count >= 3, let port = UInt16(tokens[2]) else { continue }
            ports.append(port)
        }
        return ports
    }

    nonisolated private static func parseWireGuardEndpointPorts(_ conf: String) -> [UInt16] {
        var ports: [UInt16] = []
        for line in conf.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.lowercased().hasPrefix("endpoint") else { continue }
            guard let eq = trimmed.firstIndex(of: "=") else { continue }
            let value = trimmed[trimmed.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            // IPv6 endpoints look like [::1]:51820; strip the bracketed host.
            let portPart: Substring
            if value.hasPrefix("["), let closeBracket = value.firstIndex(of: "]") {
                portPart = value[value.index(after: closeBracket)...].drop(while: { $0 == ":" })
            } else if let lastColon = value.lastIndex(of: ":") {
                portPart = value[value.index(after: lastColon)...]
            } else {
                continue
            }
            if let port = UInt16(portPart) { ports.append(port) }
        }
        return ports
    }

    /// Discard the currently-pooled warm VM (e.g. after a vmnet repair, since
    /// its existing NetworkFilter is bound to the now-restarted shared-
    /// networking stack). Releases MAC, destroys ephemeral disk, stops the
    /// VM. Caller is responsible for triggering a fresh warm-up.
    public func discardWarmVM() async {
        guard let warm = warmVM else { return }
        warmVM = nil
        suspendTimer?.invalidate()
        suspendTimer = nil
        _ = await Self.releaseResources(warm)
    }

    /// Tear down a WarmVM that was already handed out via `claim()` (so it's
    /// no longer in `self.warmVM`). Use this when a claimed-but-unused VM
    /// must be discarded — e.g. user cancelled or the network was wedged
    /// and we're about to repair + re-claim.
    public func retire(_ warm: WarmVM) async {
        _ = await Self.releaseResources(warm)
    }

    /// All copies of WarmVM share this owner. Timeout leaves the task alive;
    /// it reaps resources only after an explicit terminal VZ state.
    public static func releaseResources(_ warm: WarmVM) async -> Bool {
        let state = warm.retirement
        if state.completed { return true }
        if state.task == nil {
            state.task = Task { @MainActor in
                var stopRequested = false
                while warm.vm.state != .stopped && warm.vm.state != .error {
                    if !stopRequested && (warm.vm.state == .running || warm.vm.state == .paused) {
                        stopRequested = true
                        DispatchQueue.main.async {
                            warm.vm.stop { error in
                                if let error {
                                    print("[VMPool] Stop failed; retaining ownership: \(error)")
                                }
                            }
                        }
                    }
                    try? await Task.sleep(for: .milliseconds(50))
                }
                if let mac = warm.macAddress { MACAddressPool.shared.release(mac) }
                warm.networkFilter?.stop()
                warm.graphicsSessions.forEach { $0.stop() }
                warm.serialOutput.fileHandleForReading.readabilityHandler = nil
                warm.serialInput.fileHandleForWriting.readabilityHandler = nil
                try? warm.serialOutput.fileHandleForReading.close()
                try? warm.serialOutput.fileHandleForWriting.close()
                try? warm.serialInput.fileHandleForReading.close()
                try? warm.serialInput.fileHandleForWriting.close()
                try? warm.ephemeralDisk.destroy()
                state.completed = true
                state.task = nil
            }
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 30
        while !state.completed && ProcessInfo.processInfo.systemUptime < deadline {
            do { try await Task.sleep(for: .milliseconds(50)) }
            catch { return false } // The independent retirement owner keeps running.
        }
        if !state.completed { print("[VMPool] Cleanup timed out; owner will reap after VM stops") }
        return state.completed
    }

    /// Shut down the pool and clean up.
    public func shutdown() async {
        suspendTimer?.invalidate()
        suspendTimer = nil

        // An in-flight boot retains its lease; warmUp retires its result rather
        // than publishing it after shutdown. Never release a bare boot MAC.
        shutdownRequested = true

        if let warm = warmVM {
            // Release DHCP lease so vmnet reclaims the address
            if warm.vm.state == .running {
                warm.serialInput.fileHandleForWriting.write(Data("udhcpc -R -i eth0 2>/dev/null\n".utf8))
                try? await Task.sleep(for: .milliseconds(500))
            }
            if await Self.releaseResources(warm) { warmVM = nil }
        }
    }

    // MARK: - Private

    /// Mutable state shared between the readability handler and timeout callback.
    private final class BootState: @unchecked Sendable {
        var resolved = false
        var accumulated = ""
    }

    /// Tracks pending marker waits so the drain handler can resolve them.
    public final class SerialWaiter: @unchecked Sendable {
        private let lock = NSLock()
        private var buffer = ""
        private var pending: [(marker: String, continuation: CheckedContinuation<Void, Never>)] = []
        private var probes: [(marker: String, continuation: CheckedContinuation<Bool, Never>)] = []

        /// Optional observer callback — called with every chunk of text fed to the waiter.
        public var observer: ((String) -> Void)?

        public func feed(_ text: String) {
            observer?(text)
            lock.lock()
            buffer += text
            var resolved: [CheckedContinuation<Void, Never>] = []
            pending.removeAll { entry in
                if buffer.contains(entry.marker) {
                    resolved.append(entry.continuation)
                    return true
                }
                return false
            }
            var probeResolved: [CheckedContinuation<Bool, Never>] = []
            probes.removeAll { entry in
                if buffer.contains(entry.marker) {
                    probeResolved.append(entry.continuation)
                    return true
                }
                return false
            }
            // Clear old data but keep the tail for partial marker matches
            if buffer.count > 4096 {
                buffer = String(buffer.suffix(1024))
            }
            lock.unlock()
            for cont in resolved { cont.resume() }
            for cont in probeResolved { cont.resume(returning: true) }
        }

        public func waitFor(_ marker: String, timeout: TimeInterval = 10) async {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                self.lock.lock()
                if self.buffer.contains(marker) {
                    self.lock.unlock()
                    cont.resume()
                    return
                }
                self.pending.append((marker: marker, continuation: cont))
                self.lock.unlock()

                // Timeout fallback
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                    guard let self else { return }
                    self.lock.lock()
                    if let idx = self.pending.firstIndex(where: { $0.marker == marker }) {
                        let entry = self.pending.remove(at: idx)
                        self.lock.unlock()
                        print("[VMPool] Marker wait timed out: \(marker)")
                        entry.continuation.resume()
                    } else {
                        self.lock.unlock()
                    }
                }
            }
        }

        /// Wait for a marker, returning `true` if found within the timeout, `false` if timed out.
        public func probe(for marker: String, timeout: TimeInterval) async -> Bool {
            await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                self.lock.lock()
                if self.buffer.contains(marker) {
                    self.lock.unlock()
                    cont.resume(returning: true)
                    return
                }
                self.probes.append((marker: marker, continuation: cont))
                self.lock.unlock()

                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                    guard let self else { return }
                    self.lock.lock()
                    if let idx = self.probes.firstIndex(where: { $0.marker == marker }) {
                        let entry = self.probes.remove(at: idx)
                        self.lock.unlock()
                        entry.continuation.resume(returning: false)
                    } else {
                        self.lock.unlock()
                    }
                }
            }
        }
    }

    /// Race the three network probe markers emitted by on-boot.sh and return
    /// the first one that fires. Returns `.unknown` if none appear in time.
    private static func probeNetwork(waiter: SerialWaiter, timeout: TimeInterval) async -> NetworkDiagnosis {
        await withTaskGroup(of: NetworkDiagnosis?.self) { group in
            group.addTask { await waiter.probe(for: "BROMURE_NET_OK", timeout: timeout) ? .ok : nil }
            group.addTask { await waiter.probe(for: "BROMURE_NET_NO_IP", timeout: timeout) ? .noIP : nil }
            group.addTask { await waiter.probe(for: "BROMURE_NET_NO_TRAFFIC", timeout: timeout) ? .noTraffic : nil }
            for await result in group {
                if let result {
                    group.cancelAll()
                    return result
                }
            }
            return .unknown
        }
    }

    /// Wait for the VM to boot (shell prompt), then switch to a drain handler
    /// that keeps reading output so the pipe buffer never fills up.
    /// Returns a SerialWaiter that continues to monitor drain output for markers.
    private func waitForBoot(outputPipe: Pipe, inputPipe: Pipe, onBootDetected: String) async -> SerialWaiter {
        let waiter = SerialWaiter()
        let t0 = CFAbsoluteTimeGetCurrent()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let state = BootState()

            outputPipe.fileHandleForReading.readabilityHandler = { [waiter] handle in
                let data = handle.availableData
                guard !data.isEmpty else { return }
                let text = String(data: data, encoding: .utf8)
                if bromureDebug, let text {
                    print(text, terminator: "")
                }

                // After boot, feed the waiter so applyConfig can wait on markers
                if state.resolved {
                    if let text { waiter.feed(text) }
                    return
                }

                if let text {
                    state.accumulated += text

                    // Shell prompt means Alpine has booted
                    if state.accumulated.contains("localhost:~#") || state.accumulated.contains("login:") {
                        state.resolved = true
                        inputPipe.fileHandleForWriting.write(Data((onBootDetected + "\n").utf8))
                        // Brief delay for the command to execute, then resume.
                        // The readabilityHandler stays active as a drain — this is
                        // critical to prevent the pipe buffer from filling up and
                        // blocking the VM's shell when it writes console output.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                            print("[VMPool] Boot detected in \(String(format: "%.1f", CFAbsoluteTimeGetCurrent() - t0))s")
                            cont.resume()
                        }
                    }
                }
            }

            // Timeout after 60s — proceed anyway
            DispatchQueue.main.asyncAfter(deadline: .now() + 60) {
                if !state.resolved {
                    state.resolved = true
                    print("[VMPool] Boot timed out after 60s")
                    cont.resume()
                }
            }
        }
        // NOTE: Do NOT nil out readabilityHandler here.
        // It must keep draining output or the VM will block.
        return waiter
    }

    // MARK: - Memory Balloon

    /// Inflate the balloon to reclaim unused guest memory.
    /// Keeps a small amount (128 MB) for the idle shell and kernel.
    private func inflateBalloon(vm: VZVirtualMachine) {
        guard let balloon = vm.memoryBalloonDevices.first
                as? VZVirtioTraditionalMemoryBalloonDevice else { return }
        let keep: UInt64 = 512 * 1024 * 1024  // 512 MB for idle guest
        let total = config.memorySize
        let target = total > keep ? total - keep : 0
        balloon.targetVirtualMachineMemorySize = keep
        if bromureDebug {
            print("[VMPool] Balloon inflated: reclaiming \(target / 1024 / 1024) MB, guest keeps \(keep / 1024 / 1024) MB")
        }
    }

    /// Deflate the balloon to return all memory to the guest.
    private func deflateBalloon(vm: VZVirtualMachine) {
        guard let balloon = vm.memoryBalloonDevices.first
                as? VZVirtioTraditionalMemoryBalloonDevice else { return }
        balloon.targetVirtualMachineMemorySize = config.memorySize
        if bromureDebug {
            print("[VMPool] Balloon deflated: guest has full \(config.memorySize / 1024 / 1024) MB")
        }
    }
}

/// Delegate that logs when a pre-warmed VM stops unexpectedly.
private final class PoolVMDelegate: NSObject, VZVirtualMachineDelegate {
    func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        print("[VMPool] WARNING: pre-warmed VM stopped unexpectedly (guestDidStop)")
    }

    func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        print("[VMPool] WARNING: pre-warmed VM crashed: \(error)")
    }
}

// MARK: - Config agent vsock listener delegate

/// Accepts a single vsock connection from the guest config-agent,
/// sends length-prefixed JSON config, waits for "OK", then calls onDone.
private final class ConfigListenerDelegate: NSObject, VZVirtioSocketListenerDelegate {
    private let jsonData: Data
    private let onDone: () -> Void
    private var handled = false

    init(jsonData: Data, onDone: @escaping () -> Void) {
        self.jsonData = jsonData
        self.onDone = onDone
    }

    func listener(
        _ listener: VZVirtioSocketListener,
        shouldAcceptNewConnection conn: VZVirtioSocketConnection,
        from socketDevice: VZVirtioSocketDevice
    ) -> Bool {
        guard !handled else { return false }
        handled = true

        let fd = conn.fileDescriptor
        // Send [u32be length][json]
        var length = UInt32(jsonData.count).bigEndian
        _ = withUnsafeBytes(of: &length) { Darwin.write(fd, $0.baseAddress!, 4) }
        jsonData.withUnsafeBytes { buf in
            var sent = 0
            while sent < buf.count {
                let n = Darwin.write(fd, buf.baseAddress! + sent, buf.count - sent)
                if n <= 0 { break }
                sent += n
            }
        }

        // Wait for "OK" response on a background queue
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler {
            var buf = [UInt8](repeating: 0, count: 16)
            let n = Darwin.read(fd, &buf, buf.count)
            if n > 0 {
                print("[VMPool] config-agent responded: \(String(bytes: buf[0..<n], encoding: .utf8) ?? "?")")
            }
            source.cancel()
        }
        source.setCancelHandler {
            _ = conn  // prevent conn from being deallocated before cancel
            self.onDone()
        }
        source.resume()
        return true
    }
}

/// Accepts vsock connections and immediately closes them,
/// signalling pre-started guest agents to exit for disabled features.
private final class RejectListenerDelegate: NSObject, VZVirtioSocketListenerDelegate {
    func listener(
        _ listener: VZVirtioSocketListener,
        shouldAcceptNewConnection conn: VZVirtioSocketConnection,
        from socketDevice: VZVirtioSocketDevice
    ) -> Bool {
        // Close the fd immediately so the guest agent gets EOF and exits.
        conn.close()   // VZ owns the fd: closing it here closed it twice
        return true
    }
}
