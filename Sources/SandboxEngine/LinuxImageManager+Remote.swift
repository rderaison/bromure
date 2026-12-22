import Darwin
import Foundation
@preconcurrency import Virtualization

// MARK: - Prebuilt browser-image download + postinstall
//
// The fast path for new Bromure Web installations: instead of the ~10 min
// local Alpine/Chromium build, fetch the prebuilt free-software image the
// weekly Jenkins pipeline publishes (browser-img-catalog.json →
// browser-images/<uuid>/{base.img.gz, vmlinuz.gz, initrd.gz} on
// dl.bromure.io), verify, expand, and apply the catalog's postinstall
// steps (the non-free software — Cloudflare WARP) plus the user-machine
// personalisation (macOS fonts, keyboard/locale) in a chroot via
// vm-setup/postinstall.sh.
//
// Lives in SandboxEngine — not the browser executable — so Bromure
// Agentic Coding can drive the exact same download + postinstall when the
// user opts into the embedded web browser (AC already boots this image
// via `hasBootFiles`).

extension LinuxImageManager {

    /// Free host space required before starting a download install: the
    /// 4.5 GB raw disk (dense — the Alpine image has no big holes) + the
    /// ~1.5-2 GB compressed download living side by side, plus headroom.
    public static let minimumDownloadFreeBytes: UInt64 = 8 * 1024 * 1024 * 1024  // 8 GB

    /// User-machine personalisation applied to a downloaded image (a
    /// published build bakes neutral defaults; the local build bakes
    /// these directly in setup.sh).
    public struct Personalization: Sendable {
        public var keyboardLayout: String?
        public var naturalScrolling: Bool?
        public var locale: String?

        public init(keyboardLayout: String? = nil,
                    naturalScrolling: Bool? = nil,
                    locale: String? = nil) {
            self.keyboardLayout = keyboardLayout
            self.naturalScrolling = naturalScrolling
            self.locale = locale
        }
    }

    // MARK: - Image state

    /// Records where the installed image came from (the catalog image
    /// uuid for downloads, nil for local builds) and which postinstall
    /// step uuids have been applied. The diff between the catalog's
    /// steps and `appliedStepUUIDs` drives the "new packages are
    /// recommended" flow.
    public var imageStateURL: URL { storageDir.appendingPathComponent("image-state.json") }

    public func loadImageState() -> BaseImageState? {
        guard let data = try? Data(contentsOf: imageStateURL) else { return nil }
        return try? JSONDecoder().decode(BaseImageState.self, from: data)
    }

    /// Best-effort persist — the state is advisory (it only gates the
    /// new-steps flow, never whether the image boots), so a write failure
    /// must not fail a build that already promoted successfully.
    public func writeImageState(_ state: BaseImageState) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(state) {
            try? data.write(to: imageStateURL, options: .atomic)
        }
    }

    /// One-time migration for images that predate image-state.json: those
    /// were built with everything baked in by the old setup.sh (WARP
    /// included), so every step in the *bundled baseline* catalog is
    /// de-facto applied. Only steps added to the catalog later should
    /// surface as new.
    public func migrateLegacyImageStateIfNeeded(baseline: ImageCatalog = ImageDistribution.browser.loadBaseline()) {
        guard hasBootFiles, loadImageState() == nil else { return }
        let stored = (try? String(contentsOf: imageVersionURL, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        writeImageState(BaseImageState(
            imageUUID: nil,
            version: stored ?? Self.imageVersion,
            appliedStepUUIDs: baseline.postinstall.map(\.uuid)))
    }

    // MARK: - Failure classification

    /// True when a `downloadBaseImage` failure is download-side — the
    /// catalog fetch, the transfer itself, checksum verification, or
    /// expansion — i.e. the cases where building the image locally is a
    /// genuine remedy. VM-side failures (the postinstall boot), disk
    /// space, and cancellation return false: a local bake runs the exact
    /// same machinery, so falling back would burn ~10 minutes before
    /// failing identically.
    public static func isDownloadSideFailure(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if error is ImageFetchError { return true }
        return error is URLError
    }

    // MARK: - Download install

    /// End-to-end "new installation" download. Always fetches the latest
    /// browser-img-catalog.json first, then the three artifacts it names
    /// (disk + vmlinuz + initrd, each sha256-verified). Mirrors
    /// `createBaseImage`'s crash-safety: everything lands in .partial
    /// files, the live image is only touched by the final atomic swap.
    ///
    /// The download is retried (with a fresh catalog fetch in between) up
    /// to 3 times: the weekly publish deletes the previous build's objects
    /// right after the new catalog goes live, so a client that fetched the
    /// catalog just before the switch can see its download 404/truncate —
    /// the refetch lands on the new build.
    /// `includeStep` filters which catalog postinstall steps run —
    /// Bromure Web installs them all (default); Bromure Agentic Coding
    /// passes `{ $0.appliesToAgentCoding }` so only steps explicitly
    /// marked `"bromureac": true` execute in its copy of the image
    /// (fonts + personalisation always run regardless).
    public func downloadBaseImage(
        catalogStore: ImageCatalogStore = .browser,
        personalization: Personalization = Personalization(),
        includeStep: @escaping @Sendable (PostinstallStep) -> Bool = { _ in true },
        progress: @escaping (ProgressEvent) -> Void
    ) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: storageDir, withIntermediateDirectories: true)
        try EphemeralDisk.checkDiskSpace(at: storageDir.path,
                                         minimumFreeBytes: Self.minimumDownloadFreeBytes)

        let scratchGz = storageDir.appendingPathComponent("linux-base.img.gz.partial")
        let scratchDisk = storageDir.appendingPathComponent("linux-base.img.partial")
        let scratchKernelGz = storageDir.appendingPathComponent("vmlinuz.gz.partial")
        let scratchKernel = storageDir.appendingPathComponent("vmlinuz.partial")
        let scratchInitrdGz = storageDir.appendingPathComponent("initrd.gz.partial")
        let scratchInitrd = storageDir.appendingPathComponent("initrd.partial")
        let scratches = [scratchGz, scratchDisk, scratchKernelGz,
                         scratchKernel, scratchInitrdGz, scratchInitrd]

        let hadCompletePriorImage = hasBootFiles
        let text: (String) -> Void = { progress(.message($0)) }

        do {
            // 1. Catalog + artifacts, with the delete-race retry loop.
            var catalog: ImageCatalog?
            var lastError: Error = ImageFetchError.catalogUnavailable
            for attempt in 1...3 {
                try Task.checkCancellation()
                if attempt > 1 { text("Retrying download (attempt \(attempt)/3)…") }
                text("Fetching image catalog…")
                guard let fetched = await catalogStore.refresh(),
                      let image = fetched.image else {
                    lastError = ImageFetchError.catalogUnavailable
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    continue
                }
                do {
                    try await fetchArtifacts(
                        image: image,
                        scratchGz: scratchGz, scratchDisk: scratchDisk,
                        scratchKernelGz: scratchKernelGz, scratchKernel: scratchKernel,
                        scratchInitrdGz: scratchInitrdGz, scratchInitrd: scratchInitrd,
                        progress: progress
                    )
                    catalog = fetched
                    break
                } catch {
                    lastError = error
                    for f in scratches { try? fm.removeItem(at: f) }
                }
            }
            guard let catalog, let image = catalog.image else { throw lastError }

            // 1b. The self-contained provisioner published with the image,
            //     so the postinstall boot below needs nothing from the
            //     Alpine CDN. Non-fatal: without it runPostinstall falls
            //     back to the netboot.
            await Provisioner.fetch(from: image,
                                    kernelDest: provisionerKernelURL,
                                    initrdDest: provisionerInitrdURL,
                                    progress: text)

            // 2. Postinstall: every catalog step, unprompted — the setup
            //    screen the user clicked through is the consent for the
            //    initial set. Runs even with zero steps: the same boot
            //    also copies the user's macOS fonts, applies their
            //    keyboard/locale, and e2fsck-gates the downloaded image
            //    before promotion.
            let steps = catalog.sortedSteps.filter(includeStep)
            progress(.stepStart("Personalizing image"))
            // The step count lets progress UIs weight the postinstall
            // segment (they watch for "…(N step(s))…" + the guest's
            // per-step BEGIN/END markers).
            text(steps.isEmpty
                ? "Personalizing image (fonts, keyboard, locale)…"
                : "Installing recommended packages (\(steps.count) step(s)) and personalizing…")
            let graphicsCapabilities = try await runPostinstall(
                steps: steps,
                targetDisk: scratchDisk,
                copyFonts: true,
                personalize: personalization,
                progress: progress
            )
            progress(.stepDone("Personalizing image"))

            // 3. Promote all three artifacts, then stamp. The stamp is
            //    the app's own imageVersion constant — not the catalog's
            //    version — so the freshly installed image can never look
            //    stale to `baseImageExists` (the catalog's exact version,
            //    which may lead or lag the constant around release week,
            //    is recorded in image-state.json instead).
            //    As one unit: removing each live file before its move left
            //    a mix, or nothing, on a failure or crash between them.
            try? fm.removeItem(at: graphicsCapabilitiesURL)
            try promote([(scratchDisk, linuxDiskURL), (scratchKernel, linuxKernelURL),
                         (scratchInitrd, linuxInitrdURL)])
            try Self.imageVersion.write(to: imageVersionURL, atomically: true, encoding: .utf8)
            if let graphicsCapabilities { try graphicsCapabilities.write(to: graphicsCapabilitiesURL, options: .atomic) }
            writeImageState(BaseImageState(
                imageUUID: image.uuid,
                version: image.version,
                appliedStepUUIDs: steps.map(\.uuid)))

            text("Base image ready at \(linuxDiskURL.path) (\(image.description))")
        } catch {
            for f in scratches { try? fm.removeItem(at: f) }
            // Never while a promotion is pending: its live files may be
            // the only copy of the previous image.
            if !hadCompletePriorImage, !ImagePromotion.isPending(in: storageDir) {
                try? fm.removeItem(at: linuxDiskURL)
                try? fm.removeItem(at: linuxKernelURL)
                try? fm.removeItem(at: linuxInitrdURL)
                try? fm.removeItem(at: imageVersionURL)
                try? fm.removeItem(at: imageStateURL)
            }
            throw error
        }
    }

    /// Apply newly-published browser-img-catalog postinstall steps to the
    /// existing linux-base.img. Works on an APFS clone and promotes
    /// atomically, so live sessions keep a bootable image throughout.
    /// The kernel/initrd are untouched (steps run in a chroot on the root
    /// filesystem only).
    public func applyPostinstallSteps(
        _ steps: [PostinstallStep],
        progress: @escaping (ProgressEvent) -> Void
    ) async throws {
        guard !steps.isEmpty else { return }
        guard hasBootFiles else {
            throw SandboxError.diskCreationFailed("no base image to amend")
        }
        let fm = FileManager.default
        try EphemeralDisk.checkDiskSpace(at: storageDir.path,
                                         minimumFreeBytes: Self.minimumDownloadFreeBytes)

        let scratchDisk = storageDir.appendingPathComponent("linux-base.img.partial")
        try? fm.removeItem(at: scratchDisk)
        // clonefile(2): instant CoW copy; only diverged blocks cost space.
        if clonefile(linuxDiskURL.path, scratchDisk.path, 0) != 0 {
            try fm.copyItem(at: linuxDiskURL, to: scratchDisk)  // non-APFS fallback
        }

        do {
            progress(.stepStart("Installing recommended packages"))
            progress(.message("Installing recommended packages (\(steps.count) step(s))…"))
            let graphicsCapabilities = try await runPostinstall(
                steps: steps,
                targetDisk: scratchDisk,
                copyFonts: false,
                personalize: nil,
                progress: progress
            )
            progress(.stepDone("Installing recommended packages"))

            try ImagePromotion.replace(scratchDisk, over: linuxDiskURL)

            try? fm.removeItem(at: graphicsCapabilitiesURL)
            if let graphicsCapabilities { try graphicsCapabilities.write(to: graphicsCapabilitiesURL, options: .atomic) }

            var state = loadImageState()
                ?? BaseImageState(imageUUID: nil, version: Self.imageVersion,
                                  appliedStepUUIDs: [])
            state.appliedStepUUIDs = (Set(state.appliedStepUUIDs)
                .union(steps.map(\.uuid))).sorted()
            writeImageState(state)
        } catch {
            try? fm.removeItem(at: scratchDisk)
            throw error
        }
    }

    // MARK: - Artifact fetch

    private func fetchArtifacts(
        image: RemoteBaseImage,
        scratchGz: URL, scratchDisk: URL,
        scratchKernelGz: URL, scratchKernel: URL,
        scratchInitrdGz: URL, scratchInitrd: URL,
        progress: @escaping (ProgressEvent) -> Void
    ) async throws {
        // The browser image boots via VZLinuxBootLoader — a catalog
        // without both boot artifacts is unusable, so fail the download
        // path (and let the caller fall back to a local build) rather
        // than promote an unbootable install.
        guard let kernel = image.bootFile(named: "vmlinuz"),
              let initrd = image.bootFile(named: "initrd") else {
            throw ImageFetchError.expandFailed(
                "catalog names no vmlinuz/initrd boot artifacts")
        }
        let text: (String) -> Void = { progress(.message($0)) }

        try await ImageFetch.fetchVerifiedArtifact(
            path: image.disk.path,
            sha256: image.disk.sha256,
            compression: image.disk.compression,
            compressedBytes: image.disk.compressedBytes,
            uncompressedBytes: image.disk.uncompressedBytes,
            label: "\(image.description) image",
            scratchGz: scratchGz,
            destination: scratchDisk,
            progress: text
        )
        for (file, gz, dest) in [(kernel, scratchKernelGz, scratchKernel),
                                 (initrd, scratchInitrdGz, scratchInitrd)] {
            try await ImageFetch.fetchVerifiedArtifact(
                path: file.path,
                sha256: file.sha256,
                compression: file.compression,
                compressedBytes: file.compressedBytes,
                uncompressedBytes: file.uncompressedBytes,
                label: file.name,
                scratchGz: gz,
                destination: dest,
                progress: text
            )
        }
    }

    // MARK: - Postinstall provisioner

    /// Boot the Alpine netboot installer against an already-installed
    /// browser disk and run vm-setup/postinstall.sh: chroot into the
    /// image and execute the given catalog steps, optionally copying the
    /// user's macOS fonts and applying their keyboard/locale (both
    /// needed for downloaded images — a published build carries neither).
    @MainActor
    @discardableResult
    func runPostinstall(
        steps: [PostinstallStep],
        targetDisk: URL,
        copyFonts: Bool,
        personalize: Personalization?,
        environmentOverride: InstallerEnvironment? = nil,
        progress: @escaping (ProgressEvent) -> Void
    ) async throws -> Data? {
        // Materialise the steps as NNNN-<uuid8>.sh files in a temp dir the
        // guest mounts as the `postinstall` virtiofs share; lexical order
        // is execution order. Line 1 of each file is the human description
        // postinstall.sh echoes around the run.
        let fm = FileManager.default
        let shareDir = fm.temporaryDirectory
            .appendingPathComponent("bromure-postinstall-\(UUID().uuidString)", isDirectory: true)
        let outputDir = shareDir.appendingPathComponent("output", isDirectory: true)
        try fm.createDirectory(at: outputDir, withIntermediateDirectories: true)
        let stepsDir = shareDir.appendingPathComponent("steps", isDirectory: true)
        try fm.createDirectory(at: stepsDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: shareDir) }

        for step in steps.sorted(by: { ($0.seq, $0.uuid) < ($1.seq, $1.uuid) }) {
            let file = stepsDir.appendingPathComponent(
                String(format: "%04d-%@.sh", step.seq, String(step.uuid.prefix(8))))
            let title = step.description.replacingOccurrences(of: "\n", with: " ")
            let body = "# \(title)\nset -e\n\(step.command)\n"
            try body.write(to: file, atomically: true, encoding: .utf8)
        }

        // Prefer the published provisioner (fetched alongside the image by
        // the download path) — it boots with no network fetches at all.
        // Otherwise the Alpine netboot, which may not be cached yet: on the
        // download path this runs on a fresh machine before any local
        // build ever did.
        let environment: InstallerEnvironment
        if let override = environmentOverride {
            environment = override
        } else if hasProvisioner {
            environment = .provisioner(kernel: provisionerKernelURL,
                                       initrd: provisionerInitrdURL)
        } else {
            try await ensureNetbootFiles(progress: progress)
            environment = .netboot
        }

        // Script arguments. A nil personalization keeps whatever the
        // image already carries (postinstall.sh treats "-" as "skip").
        let hostConfig = VMConfig()
        let fontsArg = copyFonts ? "1" : "0"
        let personalizeArgs: String
        if let p = personalize {
            let kb = Self.shellEscape(p.keyboardLayout ?? hostConfig.keyboardLayout)
            let nat = (p.naturalScrolling ?? hostConfig.naturalScrolling) ? "true" : "false"
            let loc = Self.shellEscape(p.locale ?? hostConfig.locale)
            personalizeArgs = "\(kb) \(nat) \(loc)"
        } else {
            personalizeArgs = "- - -"
        }

        try await runProvisioner(
            environment: environment,
            stage: "Customizing the image",
            runLabel: steps.isEmpty ? "applying your settings" : "installing packages",
            targetDisk: targetDisk,
            command: "sh /tmp/vm-setup/postinstall.sh \(fontsArg) \(personalizeArgs)",
            stepShareDir: shareDir,
            outShareDir: outputDir,
            shareFonts: copyFonts,
            successMarker: "SANDBOX_POSTINSTALL_DONE",
            failureMarker: "SANDBOX_POSTINSTALL_FAILED",
            markerTimeout: 20 * 60,
            progress: progress
        )
        let marker = outputDir.appendingPathComponent("graphics-capabilities.json")
        guard let attributes = try? fm.attributesOfItem(atPath: marker.path),
              let size = attributes[.size] as? NSNumber, size.intValue <= 8192,
              let data = try? Data(contentsOf: marker), Self.validGraphicsCapabilities(data) else { return nil }
        return data
    }

    var netbootKernelURL: URL { storageDir.appendingPathComponent("netboot-vmlinuz") }
    var netbootInitrdURL: URL { storageDir.appendingPathComponent("netboot-initramfs") }

    private func ensureNetbootFiles(progress: @escaping (ProgressEvent) -> Void) async throws {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: netbootKernelURL.path) ||
              !fm.fileExists(atPath: netbootInitrdURL.path) else { return }
        progress(.message("Customizing the image: downloading tools…"))
        try await downloadNetbootFiles(
            kernelDest: netbootKernelURL,
            initrdDest: netbootInitrdURL,
            progress: progress
        )
    }

    /// Publish-pipeline step: turn the Alpine netboot into the
    /// self-contained provisioner (vm-setup/build-provisioner.sh) and land
    /// it at `provisionerKernelURL` / `provisionerInitrdURL`. The kernel
    /// is the netboot's own — the initramfs carries that kernel's modules,
    /// so the two ship (and must be used) as a pair.
    @MainActor
    public func buildProvisioner(progress: @escaping (ProgressEvent) -> Void) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: storageDir, withIntermediateDirectories: true)
        try await ensureNetbootFiles(progress: progress)

        let outDir = storageDir.appendingPathComponent("provisioner-build", isDirectory: true)
        try? fm.removeItem(at: outDir)
        try fm.createDirectory(at: outDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: outDir) }

        progress(.message("Building the customization tools…"))
        try await runProvisioner(
            environment: .netboot,
            stage: "Building the customization tools",
            runLabel: "packing",
            targetDisk: nil,
            command: "sh /tmp/vm-setup/build-provisioner.sh",
            stepShareDir: nil,
            outShareDir: outDir,
            shareFonts: false,
            successMarker: "SANDBOX_PROVISIONER_DONE",
            failureMarker: "SANDBOX_PROVISIONER_FAILED",
            markerTimeout: 15 * 60,
            progress: progress
        )

        let builtInitrd = outDir.appendingPathComponent(Provisioner.initrdName)
        guard fm.fileExists(atPath: builtInitrd.path) else {
            throw SandboxError.diskCreationFailed(
                "build-provisioner.sh reported success but wrote no \(Provisioner.initrdName)")
        }
        try? fm.removeItem(at: provisionerInitrdURL)
        try fm.moveItem(at: builtInitrd, to: provisionerInitrdURL)
        try? fm.removeItem(at: provisionerKernelURL)
        try fm.copyItem(at: netbootKernelURL, to: provisionerKernelURL)
        progress(.message("Provisioner ready: \(Provisioner.kernelName) + \(Provisioner.initrdName)"))
    }

    /// Boot `environment` with `targetDisk` (if any) attached as vda, log
    /// in over serial, mount the vm-setup share (+ postinstall steps +
    /// fonts + a writable `out` share), run `command` and wait for its
    /// marker. A lean sibling of `installLinux` — no transfer disk, and
    /// the target disk already carries a filesystem.
    @MainActor
    /// `stage` names what the user is waiting on ("Customizing the image");
    /// progress lines read "<stage>: <what's happening>…", `runLabel` for
    /// the script itself.
    private func runProvisioner(
        environment: InstallerEnvironment,
        stage: String,
        runLabel: String,
        targetDisk: URL?,
        command: String,
        stepShareDir: URL?,
        outShareDir: URL? = nil,
        shareFonts: Bool,
        successMarker: String,
        failureMarker: String,
        markerTimeout: TimeInterval,
        progress: @escaping (ProgressEvent) -> Void
    ) async throws {
        let vzConfig = VZVirtualMachineConfiguration()

        // Same MTU-clamping initramfs shim as the install boot — the
        // postinstall steps download packages, so a VPN-shrunk path MTU
        // would blackhole them identically. Pinned at 1280 (the IPv6
        // minimum — safe on any path) rather than resolvedNICMTU(): the
        // postinstall VM must succeed on VPN'd hosts regardless of the
        // vm.mtu preference, and throughput barely matters for its
        // ~100 MB of downloads.
        let installerMTU = 1280
        // The provisioner's own /init takes the same shim hand-off — it
        // just has nothing left to fetch afterwards.
        let kernelURL, initrdURL, shimmedURL: URL
        switch environment {
        case .netboot:
            (kernelURL, initrdURL, shimmedURL) = (netbootKernelURL, netbootInitrdURL, netbootInitrdShimmedURL)
        case .provisioner(let kernel, let initrd):
            (kernelURL, initrdURL, shimmedURL) = (kernel, initrd, provisionerInitrdShimmedURL)
        }
        try InitrdShim.writeShimmedInitrd(
            original: initrdURL,
            mtu: installerMTU,
            to: shimmedURL
        )

        // Same network path as the bake (VMNetSwitch + NetworkFilter,
        // honoring vm.networkMode / vm.dnsServers) — NOT Apple's NAT.
        // The postinstall steps download packages from inside the guest,
        // so this VM needs exactly the network reliability the bake VM
        // gets; Apple's bootpd/DNS is the documented-flaky last resort.
        let (net, networkFilter, guestProxyHost) = LinuxImageManager.makeProvisionerNetwork()
        vzConfig.networkDevices = [net]
        defer {
            withExtendedLifetime(networkFilter) { networkFilter?.stop() }
        }

        // Host-side HTTP→HTTPS package proxy, exactly like the bake: the
        // netboot's modloop fetch and the chroot's package downloads
        // (apk, the pinned WARP deb) ride plain HTTP to this in-process
        // listener, which re-emits them as HTTPS through Apple's stack —
        // the proven channel on VPN'd hosts and the build server. Falls
        // back to guest-direct HTTPS when the proxy can't start or the
        // interface is bridged.
        let proxy = AlpinePackageProxy()
        var alpineRepoBase: String?
        if let host = guestProxyHost {
            do {
                try proxy.start(guestGateway: host)
                alpineRepoBase = proxy.guestBase(host: host)?.absoluteString
            } catch {
                print("[postinstall] Alpine package proxy failed to start (\(error)) — guest fetches go direct")
            }
        }
        defer { proxy.stop() }
        let repoBase = alpineRepoBase ?? "https://dl-cdn.alpinelinux.org"

        let bootLoader = VZLinuxBootLoader(kernelURL: kernelURL)
        bootLoader.initialRamdiskURL = shimmedURL
        switch environment {
        case .netboot:
            bootLoader.commandLine = "console=hvc0 rdinit=/init.bromure alpine_repo=\(repoBase)/alpine/v\(LinuxImageManager.alpineVersion)/main modloop=\(repoBase)/alpine/v\(LinuxImageManager.alpineVersion)/releases/aarch64/netboot-\(LinuxImageManager.alpineRelease)/modloop-virt modules=loop,squashfs,virtio-net,virtio-blk"
        case .provisioner:
            bootLoader.commandLine = "console=hvc0 rdinit=/init.bromure"
        }
        vzConfig.bootLoader = bootLoader

        vzConfig.platform = VZGenericPlatformConfiguration()
        vzConfig.cpuCount = max(2, ProcessInfo.processInfo.processorCount / 2)
        vzConfig.memorySize = 2 * 1024 * 1024 * 1024

        if let targetDisk {
            let diskAttachment = try VZDiskImageStorageDeviceAttachment(
                url: targetDisk, readOnly: false
            )
            vzConfig.storageDevices = [
                VZVirtioBlockDeviceConfiguration(attachment: diskAttachment),
            ]
        }

        let consolePipe = Pipe()
        let inputPipe = Pipe()
        let serial = VZVirtioConsoleDeviceSerialPortConfiguration()
        serial.attachment = VZFileHandleSerialPortAttachment(
            fileHandleForReading: inputPipe.fileHandleForReading,
            fileHandleForWriting: consolePipe.fileHandleForWriting
        )
        vzConfig.serialPorts = [serial]
        vzConfig.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]

        // Shares: vm-setup (postinstall.sh + configs), the step files,
        // and — for downloaded images — the user's macOS fonts.
        guard let setupDir = Self.resourceBundle.url(forResource: "vm-setup", withExtension: nil) else {
            throw SandboxError.diskCreationFailed("vm-setup resources not found in bundle")
        }
        let setupFS = VZVirtioFileSystemDeviceConfiguration(tag: "setup")
        setupFS.share = VZSingleDirectoryShare(
            directory: VZSharedDirectory(url: setupDir, readOnly: true))
        var shares: [VZDirectorySharingDeviceConfiguration] = [setupFS]
        if let stepShareDir {
            let stepsFS = VZVirtioFileSystemDeviceConfiguration(tag: "postinstall")
            stepsFS.share = VZSingleDirectoryShare(
                directory: VZSharedDirectory(url: stepShareDir, readOnly: true))
            shares.append(stepsFS)
        }
        if let outShareDir {
            let outFS = VZVirtioFileSystemDeviceConfiguration(tag: "out")
            outFS.share = VZSingleDirectoryShare(
                directory: VZSharedDirectory(url: outShareDir, readOnly: false))
            shares.append(outFS)
        }
        if shareFonts {
            let fontsFS = VZVirtioFileSystemDeviceConfiguration(tag: "fonts")
            fontsFS.share = VZSingleDirectoryShare(
                directory: VZSharedDirectory(
                    url: URL(fileURLWithPath: "/System/Library/Fonts"), readOnly: true))
            shares.append(fontsFS)
            let userFontsURL = URL(fileURLWithPath: "/Library/Fonts")
            if FileManager.default.fileExists(atPath: userFontsURL.path) {
                let userFontsFS = VZVirtioFileSystemDeviceConfiguration(tag: "userfonts")
                userFontsFS.share = VZSingleDirectoryShare(
                    directory: VZSharedDirectory(url: userFontsURL, readOnly: true))
                shares.append(userFontsFS)
            }
        }
        vzConfig.directorySharingDevices = shares

        try vzConfig.validate()

        let vm = VZVirtualMachine(configuration: vzConfig)

        // Same main-thread pump as installLinux: VZ needs the real main
        // run loop serviced while we await on the main actor.
        let runLoopPump = DispatchSource.makeTimerSource(queue: .main)
        runLoopPump.schedule(deadline: .now(), repeating: .milliseconds(100))
        runLoopPump.setEventHandler {
            RunLoop.main.run(mode: .default, before: Date())
        }
        runLoopPump.resume()
        defer { runLoopPump.cancel() }

        try await vm.start()

        let consoleOutput = ConsoleBuffer()
        consolePipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if !data.isEmpty {
                let text = String(decoding: data, as: UTF8.self)
                consoleOutput.append(text)
                progress(.consoleOutput(text))
                if ProcessInfo.processInfo.environment["BROMURE_DEBUG"] != nil {
                    FileHandle.standardError.write(data)
                }
            }
        }
        defer { consolePipe.fileHandleForReading.readabilityHandler = nil }

        let writer = inputPipe.fileHandleForWriting

        progress(.message("\(stage): waiting for the prompt…"))
        do {
            try await consoleOutput.waitFor(
                marker: "localhost login:", timeout: 120, progress: progress,
                failMarkers: [
                    (marker: "Kernel panic", error: .diskCreationFailed(
                        "The postinstall VM crashed while booting.")),
                ]
            )

            progress(.message("\(stage): signing in…"))
            writer.write(Data("root\n".utf8))
            try await consoleOutput.waitFor(marker: "localhost:~#", timeout: 30, progress: progress)

            // Authoritative MTU clamp via `ip link set` AFTER login (and
            // after the shim's DHCP), so whatever the lease carried, the
            // interface runs the postinstall at 1280. Same belt-and-
            // suspenders pattern as installLinux.
            writer.write(Data("NIC=$(ip route show default 2>/dev/null | awk '/default/ {print $5; exit}'); [ -n \"$NIC\" ] && ip link set dev \"$NIC\" mtu \(installerMTU) 2>/dev/null || true\n".utf8))
            try await consoleOutput.waitFor(marker: "localhost:~#", timeout: 10, progress: progress)

            progress(.message("\(stage): mounting setup files…"))
            writer.write(Data("modprobe virtiofs\n".utf8))
            try await consoleOutput.waitFor(marker: "localhost:~#", timeout: 30, progress: progress)
            writer.write(Data("mkdir -p /tmp/vm-setup && mount -t virtiofs setup /tmp/vm-setup\n".utf8))
            try await consoleOutput.waitFor(marker: "localhost:~#", timeout: 60, progress: progress)

            progress(.message("\(stage): \(runLabel)…"))
            // ALPINE_REPO_BASE routes the chroot's package downloads
            // (apk, the pinned WARP deb) through the host proxy; unset,
            // postinstall.sh goes direct.
            let envPrefix = alpineRepoBase.map { "ALPINE_REPO_BASE='\($0)' " } ?? ""
            writer.write(Data("\(envPrefix)\(command)\n".utf8))
            try await consoleOutput.waitFor(
                marker: successMarker,
                timeout: markerTimeout,
                progress: progress,
                failMarkers: [
                    (marker: failureMarker, error: .diskCreationFailed(
                        "Postinstall failed inside the VM. Check your internet connection and try again.")),
                    (marker: "Kernel panic", error: .diskCreationFailed(
                        "The postinstall VM crashed.")),
                    (marker: "Internal error: Oops", error: .diskCreationFailed(
                        "The postinstall VM crashed.")),
                ]
            )
        } catch {
            writer.write(Data("poweroff\n".utf8))
            try? await Task.sleep(for: .seconds(2))
            if vm.state != .stopped { try? await vm.stop() }
            throw error
        }

        progress(.message("\(stage): shutting down…"))
        writer.write(Data("poweroff\n".utf8))
        try await Task.sleep(for: .seconds(3))
        let deadline = Date().addingTimeInterval(30)
        while vm.state != .stopped && Date() < deadline {
            try await Task.sleep(for: .milliseconds(500))
        }
        if vm.state != .stopped {
            try? await vm.stop()
        }
    }

    // MARK: - Boot verification

    /// Boot a browser disk the way a real session does (direct kernel
    /// boot via VZLinuxBootLoader) and wait for the root shell prompt on
    /// the serial console — the image's inittab auto-logs-in root on
    /// hvc0, so the prompt is proof the kernel, initramfs, root
    /// filesystem, and OpenRC all came up.
    ///
    /// The publish pipeline runs this against an APFS clone of the
    /// freshly built image with the real kernel/initrd artifacts:
    /// booting dirties the disk, and the published artifact must stay
    /// byte-identical to what was checksummed.
    @MainActor
    public func verifyImageBoots(
        diskURL: URL,
        kernelURL: URL,
        initrdURL: URL,
        timeout: TimeInterval,
        progress: @escaping (ProgressEvent) -> Void
    ) async throws {
        let vzConfig = VZVirtualMachineConfiguration()

        let bootLoader = VZLinuxBootLoader(kernelURL: kernelURL)
        bootLoader.initialRamdiskURL = initrdURL
        // Boot EXACTLY as a real session does (buildLinuxVMConfig) so the
        // verify gates what users actually get: net.ifnames=0 (the guest
        // network config addresses eth0) and the default extra options
        // (arm64.nosme — the Ubuntu generic kernel can early-fault probing
        // SME on Apple Silicon without it). Uses the default extra options,
        // not the local host's tweaks — the verify gates the published
        // artifact, not one machine's overrides.
        bootLoader.commandLine = "console=tty1 console=hvc0 root=/dev/vda rootfstype=ext4 modules=virtio_blk,virtiofs,loop,dm-crypt rw net.ifnames=0 \(VMConfig.defaultExtraKernelOptions)"
        vzConfig.bootLoader = bootLoader

        vzConfig.platform = VZGenericPlatformConfiguration()
        vzConfig.cpuCount = 2
        vzConfig.memorySize = 2 * 1024 * 1024 * 1024

        let diskAttachment = try VZDiskImageStorageDeviceAttachment(
            url: diskURL, readOnly: false
        )
        vzConfig.storageDevices = [
            VZVirtioBlockDeviceConfiguration(attachment: diskAttachment),
        ]
        let net = VZVirtioNetworkDeviceConfiguration()
        net.attachment = VZNATNetworkDeviceAttachment()
        vzConfig.networkDevices = [net]
        vzConfig.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]

        let consolePipe = Pipe()
        let inputPipe = Pipe()
        let serial = VZVirtioConsoleDeviceSerialPortConfiguration()
        serial.attachment = VZFileHandleSerialPortAttachment(
            fileHandleForReading: inputPipe.fileHandleForReading,
            fileHandleForWriting: consolePipe.fileHandleForWriting
        )
        vzConfig.serialPorts = [serial]

        try vzConfig.validate()
        let vm = VZVirtualMachine(configuration: vzConfig)

        let runLoopPump = DispatchSource.makeTimerSource(queue: .main)
        runLoopPump.schedule(deadline: .now(), repeating: .milliseconds(100))
        runLoopPump.setEventHandler {
            RunLoop.main.run(mode: .default, before: Date())
        }
        runLoopPump.resume()
        defer { runLoopPump.cancel() }

        try await vm.start()

        let consoleOutput = ConsoleBuffer()
        consolePipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if !data.isEmpty {
                let text = String(decoding: data, as: UTF8.self)
                consoleOutput.append(text)
                progress(.consoleOutput(text))
                if ProcessInfo.processInfo.environment["BROMURE_DEBUG"] != nil {
                    FileHandle.standardError.write(data)
                }
            }
        }
        defer { consolePipe.fileHandleForReading.readabilityHandler = nil }

        progress(.message("Booting image (waiting for the root serial prompt)…"))
        do {
            // systemd's serial-getty@hvc0 autologs root in; bash's PS1 is
            // `\u@\h:\w\$ ` → `root@bromure:~#`. Match only the `:~#` tail
            // so it holds regardless of hostname (and still covered the old
            // Alpine `localhost:~#` / `(none):~#` prompts).
            try await consoleOutput.waitFor(
                marker: ":~#",
                timeout: timeout,
                progress: progress,
                failMarkers: [
                    (marker: "Kernel panic", error: .vmStartFailed(
                        "Kernel panic during boot verification.")),
                    (marker: "Internal error: Oops", error: .vmStartFailed(
                        "Guest kernel crashed during boot verification.")),
                ]
            )
        } catch {
            if vm.state != .stopped { try? await vm.stop() }
            throw error
        }

        progress(.message("Boot verified — powering off…"))
        inputPipe.fileHandleForWriting.write(Data("poweroff\n".utf8))
        let deadline = Date().addingTimeInterval(30)
        while vm.state != .stopped && Date() < deadline {
            try await Task.sleep(for: .milliseconds(500))
        }
        if vm.state != .stopped {
            try? await vm.stop()
        }
    }
}
