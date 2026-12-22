import ArgumentParser
import Cocoa
import Crypto
import Foundation
import IOKit
import SandboxEngine
import Sparkle
import SwiftUI
@preconcurrency import Virtualization

// MARK: - init

struct Init: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Install the Ubuntu base image (downloads the prebuilt image; local build as fallback)."
    )

    @Flag(name: .long,
          help: "Skip the prebuilt-image download and build locally with setup.sh (~10 min).")
    var buildLocal = false

    @Flag(name: .long,
          help: ArgumentHelp("Fail when the download fails instead of falling back to a local build.",
                             visibility: .hidden))
    var downloadOnly = false

    @Flag(name: .long,
          help: "Re-download the image and reinstall the agents even when the saved copy of the published image is current.")
    var fresh = false

    @Option(name: .long,
            help: ArgumentHelp("Install into this directory instead of Application Support (pipeline tests).",
                               visibility: .hidden))
    var storageDir: String?

    @Option(name: .long,
            help: "A shell script to run as root inside the image after Bromure's setup (traced; log in ~/Library/Logs/BromureAC/base-image-customize.log). Default: the one set in Rebuild Base Image, if any.")
    var customizeScript: String?

    func run() throws {
        let storageDirURL = storageDir.map { URL(fileURLWithPath: $0, isDirectory: true) }
        let imageManager = try makeImageManager(storageDir: storageDirURL)
        if let path = customizeScript {
            guard let text = try? String(contentsOfFile: (path as NSString).expandingTildeInPath, encoding: .utf8) else {
                throw ValidationError("Can't read the customize script at \(path).")
            }
            imageManager.customizeScript = text
        } else {
            let saved = BaseImageCustomize.load()
            imageManager.customizeScript = saved.script
            if let problem = saved.problem { FileHandle.standardError.write(Data("[init] \(problem)\n".utf8)) }
        }
        // With a custom storage dir, scope the catalog cache there too —
        // a pipeline test must not pollute (or read) the real app's
        // cached catalog in Application Support.
        let catalogStore = storageDirURL.map { ImageCatalogStore(distribution: .agentCoding, supportDir: $0) }
            ?? ImageCatalogStore.shared
        // The install path keeps the existing image usable until the
        // new one is ready (writes go to .partial files, then atomic
        // swap), so we don't pre-delete the version stamp. `init` is
        // an explicit user verb — if they typed it, they want the
        // image reinstalled — so always pass force=true.
        // Pump the main RunLoop while an async Task does the actual work.
        // We can't `semaphore.wait()` here because the provisioner VM is
        // @MainActor — a sync block of the main thread starves the main
        // actor's executor and the install hangs at the first MainActor hop.
        // Driving the RunLoop instead lets MainActor continuations run.
        var result: Result<Void, Error>?
        let buildLocal = self.buildLocal
        let downloadOnly = self.downloadOnly
        let fresh = self.fresh
        Task {
            let progress: (String) -> Void = { msg in
                FileHandle.standardError.write(Data("[init] \(msg)\n".utf8))
            }
            // Local build path: the postinstall steps come from the
            // freshest catalog we can get (remote, else the bundled
            // baseline) — a new installation applies all of them
            // without prompting, per the setup consent.
            func buildLocally() async throws {
                _ = await catalogStore.refresh()
                let catalog = catalogStore.effective()
                try await imageManager.createBaseImage(
                    progress: progress,
                    force: true,
                    postinstallSteps: catalog.baseImageSteps()
                )
            }
            do {
                if buildLocal {
                    try await buildLocally()
                } else {
                    do {
                        try await imageManager.downloadBaseImage(
                            catalogStore: catalogStore, fresh: fresh, progress: progress)
                    } catch let error where !downloadOnly
                        && UbuntuImageManager.isDownloadSideFailure(error) {
                        // Only download-side failures (catalog, transfer,
                        // checksum, expansion) fall back — a postinstall-VM
                        // failure would hit the identical machinery in the
                        // local bake and fail again after ~10 wasted min.
                        progress("Prebuilt-image download unavailable (\(error.localizedDescription)) — building locally instead.")
                        try await buildLocally()
                    }
                }
                result = .success(())
            } catch {
                result = .failure(error)
            }
        }
        while result == nil {
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
        }
        try result!.get()
        print("Base image ready: \(imageManager.baseDiskURL.path)")
    }
}

// MARK: - init-foss-image

/// Publisher-side build (Jenkinsfile.image → scripts/publish-image.sh):
/// produce the redistributable base image containing free software only —
/// no Claude Code / Codex / Grok / gcloud (those are img-catalog.json
/// postinstall steps applied on the end-user's machine). The artifacts
/// land in --output, never in Application Support, so a publish run
/// can't clobber a developer's own base image.
struct InitFossImage: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "init-foss-image",
        abstract: "Build the redistributable free-software base image (publish pipeline)."
    )

    @Option(name: .long,
            help: "Directory the artifacts land in (base.img, base.version, build-info.json, provisioner-vmlinuz, provisioner-initrd).")
    var output: String

    func run() throws {
        let outputDir = URL(fileURLWithPath: output, isDirectory: true)
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        let imageManager = UbuntuImageManager(storageDir: outputDir,
                                              setupDir: try locateSetupDir())

        var result: Result<Void, Error>?
        Task {
            do {
                let progress: (String) -> Void = { msg in
                    FileHandle.standardError.write(Data("[init-foss-image] \(msg)\n".utf8))
                }
                try await imageManager.createBaseImage(
                    progress: progress,
                    force: true,
                    postinstallSteps: []
                )
                // Published next to the image so client postinstall
                // boots never fetch from the Alpine CDN.
                try await imageManager.buildProvisioner(progress: progress)
                result = .success(())
            } catch {
                result = .failure(error)
            }
        }
        while result == nil {
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
        }
        try result!.get()

        // build-info.json: the publish script reads image metadata from
        // here instead of parsing Swift sources.
        let info: [String: String] = [
            "version": UbuntuImageManager.imageVersion,
            "ubuntuRelease": UbuntuImageManager.ubuntuRelease,
            "description": UbuntuImageManager.imageDescription,
            "builtAt": ISO8601DateFormatter().string(from: Date()),
        ]
        let data = try JSONSerialization.data(
            withJSONObject: info, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: outputDir.appendingPathComponent("build-info.json"))
        print("Free-software image ready: \(imageManager.baseDiskURL.path)")
    }
}

// MARK: - build-provisioner

/// Build only the self-contained Alpine provisioner (init-foss-image
/// builds it too, after the image). For iterating on
/// vm-setup/build-provisioner.sh without a full image bake.
struct BuildProvisioner: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "build-provisioner",
        abstract: "Build the image customization tools (provisioner-vmlinuz + provisioner-initrd).",
        shouldDisplay: false
    )

    @Option(name: .long, help: "Directory the provisioner-vmlinuz / provisioner-initrd pair lands in.")
    var output: String

    func run() throws {
        let outputDir = URL(fileURLWithPath: output, isDirectory: true)
        let imageManager = UbuntuImageManager(storageDir: outputDir,
                                              setupDir: try locateSetupDir())
        var result: Result<Void, Error>?
        Task {
            do {
                try await imageManager.buildProvisioner(progress: { msg in
                    FileHandle.standardError.write(Data("[build-provisioner] \(msg)\n".utf8))
                })
                result = .success(())
            } catch {
                result = .failure(error)
            }
        }
        while result == nil {
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
        }
        try result!.get()
        print("Provisioner ready: \(imageManager.provisionerKernelURL.path) + \(imageManager.provisionerInitrdURL.path)")
    }
}

// MARK: - verify-image

/// Publish-pipeline gate: boot a base image headless and require the
/// serial login prompt within the timeout. Run it against a throwaway
/// APFS clone (`cp -c`) — booting dirties the disk (machine-id, journal),
/// and the artifact being published must stay byte-identical to what was
/// checksummed.
struct VerifyImage: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "verify-image",
        abstract: "Boot-check a base image: wait for the serial login prompt (run on a clone)."
    )

    @Option(name: .long, help: "Path to the disk image to boot (a disposable clone).")
    var disk: String

    @Option(name: .long, help: "Boot timeout in seconds.")
    var timeout: Int = 300

    @Option(name: .long,
            help: "Provisioner kernel: first run an empty postinstall on the disk with this provisioner (needs --provisioner-initrd).")
    var provisionerKernel: String?

    @Option(name: .long, help: "Provisioner initramfs paired with --provisioner-kernel.")
    var provisionerInitrd: String?

    func run() throws {
        let diskURL = URL(fileURLWithPath: disk)
        guard FileManager.default.fileExists(atPath: diskURL.path) else {
            throw ValidationError("no disk image at \(diskURL.path)")
        }
        guard (provisionerKernel == nil) == (provisionerInitrd == nil) else {
            throw ValidationError("--provisioner-kernel and --provisioner-initrd go together")
        }
        let provisioner = provisionerKernel.flatMap { k in
            provisionerInitrd.map { InstallerEnvironment.provisioner(
                kernel: URL(fileURLWithPath: k), initrd: URL(fileURLWithPath: $0)) }
        }
        let imageManager = try makeImageManager()
        var result: Result<Void, Error>?
        let timeout = TimeInterval(self.timeout)
        Task {
            do {
                // The provisioner gate: boot it exactly as a client
                // install would (DHCP, login, virtiofs, chroot, e2fsck)
                // with zero steps — then the boot check below also
                // proves it left the disk bootable.
                if let provisioner {
                    try await imageManager.runPostinstall(
                        steps: [],
                        targetDisk: diskURL,
                        environmentOverride: provisioner,
                        progress: { msg in
                            FileHandle.standardError.write(Data("[verify-image] \(msg)\n".utf8))
                        },
                        output: { _ in }
                    )
                }
                try await imageManager.verifyImageBoots(
                    diskURL: diskURL,
                    timeout: timeout,
                    progress: { msg in
                        FileHandle.standardError.write(Data("[verify-image] \(msg)\n".utf8))
                    }
                )
                result = .success(())
            } catch {
                result = .failure(error)
            }
        }
        while result == nil {
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
        }
        try result!.get()
        print("Image boot verification passed: \(diskURL.path)")
    }
}

// MARK: - info

struct Info: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "info",
        abstract: "Show information about the base image (version, size, path)."
    )

    func run() throws {
        let im = try makeImageManager()
        guard im.hasBaseImage else {
            print("No base image yet. Build it with `bromure-ac init`.")
            return
        }
        let version = (try? String(contentsOf: im.versionStampURL, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "unknown"
        let url = im.baseDiskURL
        let attrs = (try? FileManager.default.attributesOfItem(atPath: url.path)) ?? [:]
        let apparent = (attrs[.size] as? NSNumber)?.int64Value
        let onDisk = (try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize
        func human(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
        print("Base image")
        print("  version:  \(version)")
        if let apparent { print("  size:     \(human(apparent)) (virtual)") }
        if let onDisk { print("  on disk:  \(human(Int64(onDisk)))") }
        print("  path:     \(url.path)")
    }
}

// MARK: - run

struct Run: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Boot a session against the base image and open the display window.",
        shouldDisplay: false
    )

    @Flag(name: .long,
          help: "Run as a background agent (no window). Used by the CLI to autostart the VM service.")
    var headless = false

    func run() throws {
        // First: a durable copy of stderr + launch/quit/fatal-signal stamps
        // (~/Library/Logs/BromureAC/bromure-ac.log), so a quit that leaves
        // no crash report is still explained when we weren't started
        // from a terminal.
        AppLog.install()
        let imageManager = try makeImageManager()
        // No base-image gate here. `ACAppDelegate.applicationDidFinishLaunching`
        // checks `imageManager.hasBaseImage` and routes to the in-app
        // setup flow (SetupView → InitializingView) when missing — same
        // path "Rebuild Base Image…" uses. Bouncing the user back to a
        // CLI invocation would defeat the point of having a GUI.

        // Sync subcommand + MainActor.assumeIsolated matches the browser
        // pattern. NSApplication.run() needs to drive the main RunLoop
        // directly; running it inside an async context (`AsyncParsableCommand`
        // + `MainActor.run`) wedges the run loop and the app never appears.
        let headless = self.headless
        MainActor.assumeIsolated {
            FileHandle.standardError.write(Data(
                "[run] launching NSApplication\(headless ? " (headless agent)" : "")…\n".utf8))
            // The first touch makes the app's class ours (an exception that
            // crossed a Swift job stops the app at once — BromureApplication).
            let app = BromureApplication.shared
            if !(app is BromureApplication) {
                FileHandle.standardError.write(Data("[run] NSApp was created before BromureApplication\n".utf8))
            }
            app.setActivationPolicy(headless ? .accessory : .regular)

            let delegate = ACAppDelegate(imageManager: imageManager, headless: headless)
            app.delegate = delegate
            app.mainMenu = makeMainMenu(delegate: delegate)

            app.run()
        }
    }
}

// MARK: - reset

struct Reset: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Delete the base image so the next `init` starts from scratch."
    )

    @Flag(name: .long, help: "Skip the confirmation prompt.")
    var yes: Bool = false

    func run() throws {
        let imageManager = try makeImageManager()
        if !yes {
            print("This will delete \(imageManager.baseDiskURL.path). Continue? [y/N] ", terminator: "")
            guard let line = readLine(), line.lowercased().hasPrefix("y") else {
                print("Aborted.")
                return
            }
        }
        let fm = FileManager.default
        for url in [imageManager.baseDiskURL, imageManager.efiVarsURL,
                    imageManager.versionStampURL, imageManager.imageStateURL,
                    imageManager.stockDiskURL, imageManager.stockStateURL] {
            try? fm.removeItem(at: url)
        }
        print("Base image cleared.")
    }
}
