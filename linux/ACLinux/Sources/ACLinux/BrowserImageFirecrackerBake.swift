import Foundation

/// The Bromure (web) browser's amd64 guest image for Windows, baked on a
/// Linux KVM host (`bromure-ac image bake-browser`, Jenkinsfile.browser-image-amd64):
/// InterimBake's Alpine netboot installer under Firecracker, running the
/// browser's vm-setup/setup.sh (Sources/SandboxEngine/Resources/vm-setup)
/// instead of AC's, onto an empty whole-disk ext4 target (/dev/vda).
/// Windows' own BrowserImageBake needed a Linux VM to bake in, and Hyper-V
/// can't boot Alpine; this host can.
///
/// Output in `outputDir`, what the Windows app consumes (BrowserImageBake's):
/// `base.vhdx` (dynamic, qemu-img's), `vmlinuz`, `initrd.img`,
/// `kernel-release`, `image-version`, `bake.log`. Optionally `base.img`, the
/// raw disk (`keepRaw`, for a boot check).
// @port-skip linux-only: the Windows browser image's bake on a Linux host (macOS: LinuxImageManager.createBaseImage; Windows: BrowserImageBake)
public enum BrowserImageFirecrackerBake {
    // @port-skip linux-only: see BrowserImageFirecrackerBake
    public struct Options: Sendable {
        public var outputDir: String
        /// The browser's vm-setup.
        public var vmSetupDir: String
        /// LinuxImageManager.imageVersion, written to `image-version`.
        public var imageVersion: String
        /// The Alpine netboot download's cache.
        public var cacheDir: String
        public var cpus = 6
        public var memoryMiB = 6144
        public var diskGiB = 12
        public var mtu = 1500
        public var keyboardLayout = "us"
        public var naturalScrolling = true
        public var locale = "en_US"
        public var displayScale = 1
        public var ubuntuRelease = "noble"
        /// setup.sh's BUILD_MODE: `foss`, redistributable (and a failed
        /// v4l2loopback build fails the bake).
        public var buildMode = "foss"
        public var ubuntuMirror: String?
        public var alpineReleasesBase: String?
        public var setupTimeout: Duration = .seconds(5400)
        /// qemu-img, for the raw disk's VHDX.
        public var qemuImg = "/usr/bin/qemu-img"
        /// Leave the raw disk as `base.img` beside the VHDX.
        public var keepRaw = false
        // @port-skip linux-only: see BrowserImageFirecrackerBake
        public init(outputDir: String, vmSetupDir: String, imageVersion: String, cacheDir: String) {
            self.outputDir = outputDir
            self.vmSetupDir = vmSetupDir
            self.imageVersion = imageVersion
            self.cacheDir = cacheDir
        }
    }

    /// setup.sh's command line for the image (what Windows' bake ran):
    /// `TARGET_DISK=/dev/vda DEB_ARCH=amd64 … setup.sh KEYBOARD_LAYOUT
    /// NATURAL_SCROLLING LOCALE DISPLAY_SCALE UBUNTU_RELEASE BUILD_MODE`.
    // @port-skip linux-only: see BrowserImageFirecrackerBake
    public static func foreignSetup(_ o: Options) -> InterimBake.Options.ForeignSetup {
        .init(environment: ["TARGET_DISK": "/dev/vda", "DEB_ARCH": "amd64"],
              arguments: [o.keyboardLayout, o.naturalScrolling ? "true" : "false", o.locale,
                          String(o.displayScale), o.ubuntuRelease, o.buildMode],
              rootDevice: "/dev/vda")
    }

    /// Runs the bake: `progress` gets a line per step, `output` the console.
    // @port-skip linux-only: see BrowserImageFirecrackerBake
    public static func bake(_ o: Options, progress: @escaping @Sendable (String) -> Void = { _ in },
                            output: @escaping @Sendable (Data) -> Void = { _ in }) async throws -> InterimBake.Result {
        let fm = FileManager.default
        guard fm.fileExists(atPath: o.vmSetupDir + "/setup.sh") else {
            throw BakeError.staging("no setup.sh in \(o.vmSetupDir)")
        }
        guard fm.isExecutableFile(atPath: o.qemuImg) else {
            throw BakeError.staging("no qemu-img at \(o.qemuImg) (apt install qemu-utils), for base.vhdx")
        }
        try fm.createDirectory(atPath: o.outputDir, withIntermediateDirectories: true)
        // InterimBake's own output (base.img, its boot files and stamps) in
        // a scratch directory; this image's set is made from it.
        let scratch = o.outputDir + "/.firecracker-bake"
        var b = InterimBake.Options(outputDir: scratch, cacheDir: o.cacheDir, vmSetupDir: o.vmSetupDir,
                                    imageVersion: o.imageVersion)
        b.cpus = o.cpus
        b.memoryMiB = o.memoryMiB
        b.diskGiB = o.diskGiB
        b.mtu = o.mtu
        b.ubuntuMirror = o.ubuntuMirror
        if let r = o.alpineReleasesBase { b.alpineReleasesBase = r }
        b.setupTimeout = o.setupTimeout
        b.foreignSetup = foreignSetup(o)
        defer { try? fm.removeItem(atPath: scratch) }
        let failedLog = scratch + "/bake.log.failed"
        let r: InterimBake.Result
        do {
            r = try await InterimBake.bake(b, progress: progress, output: output)
        } catch {
            try? fm.removeItem(atPath: o.outputDir + "/bake.log.failed")
            try? fm.copyItem(atPath: failedLog, toPath: o.outputDir + "/bake.log.failed")
            throw error
        }

        progress("Converting the disk to VHDX…")
        let vhdx = o.outputDir + "/base.vhdx"
        try? fm.removeItem(atPath: vhdx + ".partial")
        try await ChildProcess.run(o.qemuImg, ["convert", "-f", "raw", "-O", "vhdx", "-o", "subformat=dynamic",
                                               scratch + "/base.img", vhdx + ".partial"])
        // The set: the boot files, the disk, the stamp last.
        for f in ["vmlinuz", "initrd.img", "kernel-release", "bake.log"] {
            try? fm.removeItem(atPath: o.outputDir + "/" + f)
            try fm.copyItem(atPath: scratch + "/" + f, toPath: o.outputDir + "/" + f)
        }
        try? fm.removeItem(atPath: o.outputDir + "/image-version")
        try? fm.removeItem(atPath: vhdx)
        try fm.moveItem(atPath: vhdx + ".partial", toPath: vhdx)
        try? fm.removeItem(atPath: o.outputDir + "/base.img")
        if o.keepRaw { try fm.moveItem(atPath: scratch + "/base.img", toPath: o.outputDir + "/base.img") }
        try (o.imageVersion + "\n").write(toFile: o.outputDir + "/image-version", atomically: true, encoding: .utf8)
        try? fm.removeItem(atPath: o.outputDir + "/bake.log.failed")
        progress("Browser image ready in \(o.outputDir)")
        return r
    }
}
