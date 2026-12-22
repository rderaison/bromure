import AppKit
import Foundation
import Observation
import SandboxEngine
import Virtualization

@MainActor
@Observable
final class AppState: @unchecked Sendable {
    enum Phase: Equatable {
        case checking
        case needsSetup
        case initializing(status: String, progress: Double?)
        case warmingUp
        case ready
        case error(String)

        static func == (lhs: Phase, rhs: Phase) -> Bool {
            switch (lhs, rhs) {
            case (.checking, .checking), (.needsSetup, .needsSetup),
                 (.warmingUp, .warmingUp), (.ready, .ready):
                return true
            case (.initializing(let a, let ap), .initializing(let b, let bp)):
                return a == b && ap == bp
            case (.error(let a), .error(let b)):
                return a == b
            default:
                return false
            }
        }
    }

    var phase: Phase = .checking
    var poolReady = false
    var sessionCount = 0
    var profileVersion = 0
    var initSteps: [InitStep] = []
    var consoleLog: String = ""

    /// Why the image is being (re)installed — only changes the setup
    /// window's wording; every path runs the same install.
    enum InstallReason { case firstRun, rebuild, refresh, update }
    var installReason: InstallReason = .firstRun

    /// Last-observed managed-profile sync state, surfaced in Settings.
    var managedSyncStatus: String = ""
    var managedLastSyncedAt: Date?
    var managedSyncInFlight: Bool = false

    /// Current list of enrollments. Updated after enroll/unenroll/sync so the
    /// menu bar and Settings can reflect multi-org state without re-reading
    /// the keychain on every tick.
    var managedEnrollments: [InstallIdentity] = InstallIdentityStore.loadAll()

    struct InitStep: Identifiable {
        let id = UUID()
        let name: String
        var done: Bool
    }

    private(set) var pool: VMPool?
    private let imageManager: LinuxImageManager
    private let storageDir: URL
    private var initTask: Task<Void, Never>?
    /// Which install the progress on screen belongs to.
    private var installID = 0

    /// Profile management
    let profileManager: ProfileManager
    var selectedProfileID: UUID?

    /// Preference: the profile a new window opens with when no browser
    /// window is in front (launch, Dock click, ⌘N). Empty = the profile
    /// used most recently. Set in Settings › General or the profile chip.
    static let launchProfileKey = "launch.defaultProfileID"

    var launchProfileID: UUID? {
        get { UserDefaults.standard.string(forKey: Self.launchProfileKey).flatMap(UUID.init(uuidString:)) }
        set { UserDefaults.standard.set(newValue?.uuidString ?? "", forKey: Self.launchProfileKey) }
    }

    /// Called by the app delegate when sessions need to be closed for image rebuild.
    var onCloseAllSessions: (() async -> Void)?
    var onPoolReady: (() -> Void)?
    var onOpenProfileSettings: ((_ profileID: UUID, _ category: String?) -> Void)?
    /// Called when UI (settings pane, etc.) wants to open the enrollment
    /// window. Wired up by the app delegate so the same window can be reached
    /// from the menu item and from Settings.
    var onShowEnrollment: (() -> Void)?

    /// Periodic managed-profile sync timer; invalidated at teardown.
    private var managedSyncTimer: Timer?

    init() {
        self.storageDir = VMConfig.defaultStorageDirectory
        self.imageManager = LinuxImageManager(storageDir: storageDir)
        self.profileManager = ProfileManager(storageDir: storageDir)

        // Refresh the sidebar whenever sync writes to disk.
        ManagedProfileSync.onSyncComplete = { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                self.profileManager.reloadManaged()
                self.managedEnrollments = InstallIdentityStore.loadAll()
                self.profileVersion &+= 1
            }
        }

        // Profiles load asynchronously (iCloud discovery happens in background).
        // Defer migration and default-profile creation until profiles are ready.
        profileManager.onReady = { [weak self] in
            guard let self else { return }
            // Migrate v1.0.x UserDefaults settings into a Default profile
            if let migrated = self.profileManager.migrateFromUserDefaults() {
                self.selectedProfileID = migrated.id
            }
            // Ensure a Private Browsing profile always exists
            if self.profileManager.allProfiles.isEmpty {
                var settings = ProfileSettings()
                settings.enableGPU = true
                settings.enableAudio = true
                settings.enableClipboardSharing = true
                settings.enableLinkSender = true
                settings.allowAutomation = true
                let defaultProfile = self.profileManager.createProfile(
                    name: "Private Browsing",
                    comments: "Fully stateless browsing. Nothing is saved between sessions \u{2014} no cookies, no history, no cache. Only the clipboard is shared with your Mac.",
                    color: nil,
                    settings: settings
                )
                self.selectedProfileID = defaultProfile.id
            }
            // Select first profile if none selected
            if self.selectedProfileID == nil {
                self.selectedProfileID = self.profileManager.allProfiles.first?.id
            }
            // The pool may have been waiting on the roster.
            self.markReadyIfProfilesLoaded()
        }
    }

    /// A state for offscreen renders (`bromure __shot-ui`): backed by a
    /// scratch directory, with no migration, no default profile and no
    /// managed-profile sync, so rendering never touches the user's profiles.
    init(previewStorage dir: URL) {
        self.storageDir = dir
        self.imageManager = LinuxImageManager(storageDir: dir)
        self.profileManager = ProfileManager(storageDir: dir, managedProfiles: false)
        self.managedEnrollments = []
    }

    // MARK: - Managed profile sync

    /// Kick off an initial sync (no-op if not enrolled) and schedule a
    /// periodic refresh every 15 min while the app is running.
    func startManagedSync() {
        syncManagedProfiles(trigger: "launch")
        managedSyncTimer?.invalidate()
        managedSyncTimer = Timer.scheduledTimer(withTimeInterval: 15 * 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.syncManagedProfiles(trigger: "timer") }
        }
    }

    /// Fire a manual sync, e.g. after the user enrolls or clicks "Sync now".
    func syncManagedProfiles(trigger: String) {
        managedEnrollments = InstallIdentityStore.loadAll()
        guard !managedEnrollments.isEmpty else {
            managedSyncStatus = ""
            return
        }
        guard !managedSyncInFlight else { return }
        managedSyncInFlight = true
        managedSyncStatus = NSLocalizedString("Syncing…", comment: "Managed profile sync in progress")
        Task { @MainActor in
            defer { self.managedSyncInFlight = false }
            do {
                let profiles = try await ManagedProfileSync.shared.syncProfiles()
                self.managedLastSyncedAt = Date()
                self.managedSyncStatus = profiles.isEmpty
                    ? NSLocalizedString("Enrolled — no profiles assigned.",
                                        comment: "Managed profile sync status when no profiles assigned")
                    : String(format: NSLocalizedString("Synced %lld profile(s).",
                                        comment: "Managed profile sync status (count)"),
                             profiles.count)
                self.profileManager.reloadManaged()
                self.profileVersion &+= 1
                print("[managed] sync (\(trigger)) ok: \(profiles.count) profile(s)")
            } catch {
                self.managedSyncStatus = String(
                    format: NSLocalizedString("Sync failed: %@",
                                              comment: "Managed profile sync error"),
                    error.localizedDescription)
                print("[managed] sync (\(trigger)) failed: \(error)")
            }
        }
    }

    func enrollManagedProfile(code: String, serverURL: URL?, deviceName: String? = nil) async throws {
        managedSyncInFlight = true
        defer {
            managedSyncInFlight = false
            managedEnrollments = InstallIdentityStore.loadAll()
        }
        let url = serverURL ?? ManagedProfileSync.defaultServerURL
        let trimmed = deviceName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = trimmed.isEmpty
            ? (Host.current().localizedName ?? "unnamed")
            : trimmed
        _ = try await ManagedProfileSync.shared.enroll(
            code: code, serverURL: url, deviceName: name,
        )
        managedLastSyncedAt = Date()
        profileManager.reloadManaged()
        profileVersion &+= 1
    }

    /// Delete a profile the caller checked is neither managed nor in use.
    func deleteProfile(id: UUID) {
        profileManager.deleteProfile(id: id)
        if selectedProfileID == id { selectedProfileID = profileManager.allProfiles.first?.id }
        if launchProfileID == id { launchProfileID = nil }  // back to the last-used profile
        profileVersion &+= 1
    }

    /// Remove a single enrollment. Other enrollments are untouched.
    func unenrollManagedProfile(installId: String) {
        ManagedProfileSync.shared.unenroll(installId: installId)
        managedEnrollments = InstallIdentityStore.loadAll()
        if managedEnrollments.isEmpty {
            managedLastSyncedAt = nil
            managedSyncStatus = ""
        }
        profileManager.reloadManaged()
        profileVersion &+= 1
    }


    func checkState() {
        if pool != nil {
            return
        }
        if imageManager.baseImageExists {
            phase = .warmingUp
            startPool()
            scheduleImageMaintenance()
        } else if imageManager.hasImageFiles {
            // Image files exist but version mismatch — auto-reinstall. The
            // old image stays in place until the replacement is promoted.
            installReason = .update
            startInit()
        } else {
            phase = .needsSetup
        }
    }

    /// Cancel the install, if one is running, and run `next` once it has
    /// stopped: two of them would write and delete the same files.
    private func replaceInstall(_ next: @escaping @MainActor () async -> Void) {
        installID += 1
        let previous = initTask
        previous?.cancel()
        initTask = Task {
            await previous?.value
            await next()
        }
    }

    func startInit() {
        phase = .initializing(status: "Preparing...", progress: nil)
        initSteps = []
        consoleLog = ""

        let defaults = UserDefaults.standard
        let keyboard = defaults.string(forKey: "vm.keyboardLayout")
        let scrolling = defaults.object(forKey: "vm.naturalScrolling") as? Bool
        let scale = defaults.object(forKey: "vm.displayScale") as? Int
        let kernelOpts = defaults.string(forKey: "vm.extraKernelOptions") ?? VMConfig.defaultExtraKernelOptions

        replaceInstall { [self] in
            guard !Task.isCancelled else { return }
            let install = installID
            // Download path: one continuous phase-weighted bar for the
            // whole install (download → verify → expand → boot files →
            // postinstall/personalisation), driven by the shared
            // SandboxEngine mapper.
            let mapper = BrowserInstallProgress()
            let handleDownload: (ProgressEvent) -> Void = { [weak self] event in
                DispatchQueue.main.async {
                    guard self?.installID == install else { return }
                    self?.handleDownloadProgress(event, mapper: mapper)
                }
            }
            // Local-bake fallback: the legacy per-phase handler (step
            // checklist + netboot download bar + console).
            let handleBake: (ProgressEvent) -> Void = { [weak self] event in
                DispatchQueue.main.async {
                    guard self?.installID == install else { return }
                    self?.handleProgress(event)
                }
            }
            do {
                // Prefer the prebuilt image published weekly to
                // dl.bromure.io/browser-images/ (a few minutes of
                // download) over the ~10 min local Alpine build. Only
                // download-side failures (offline, CDN outage, checksum)
                // fall back to building locally — a postinstall-VM
                // failure would hit the identical machinery in the local
                // bake and fail again after ~10 wasted minutes.
                do {
                    try await imageManager.downloadBaseImage(
                        personalization: .init(keyboardLayout: keyboard,
                                               naturalScrolling: scrolling),
                        progress: handleDownload
                    )
                } catch let error where LinuxImageManager.isDownloadSideFailure(error) {
                    guard !Task.isCancelled else { return }
                    handleBake(.message("Prebuilt image unavailable — building locally instead."))
                    // The local build applies the same catalog postinstall
                    // steps the download path would, so both converge on
                    // the same image.
                    let store = ImageCatalogStore.browser
                    _ = await store.refresh()
                    let catalog = store.effective()
                    try await imageManager.createBaseImage(
                        diskSizeMB: 5120,
                        keyboardLayout: keyboard,
                        naturalScrolling: scrolling,
                        displayScale: scale,
                        extraKernelOptions: kernelOpts,
                        postinstallSteps: catalog.sortedSteps,
                        progress: handleBake
                    )
                }
                guard !Task.isCancelled else { return }
                self.phase = .warmingUp
                self.startPool()
            } catch {
                guard !Task.isCancelled else { return }
                // Both install paths promote all boot files as one unit
                // (ImagePromotion), so a failure leaves the previous image
                // whole. Keep browsing on it when the pool can boot it
                // (bootableImageExists, the pool's own check): the current
                // image, or the previous one still within
                // minimumBootableImageVersion — the upgrade is retried at the
                // next launch. Finding: "A failed 504 upgrade prevents
                // browsing with an intact 503 image".
                if self.installReason != .firstRun, self.imageManager.bootableImageExists {
                    let message = Self.localizedMessage(for: error)
                    NSLog("Bromure: image install failed, keeping the previous image: %@", message)
                    self.consoleLog += "\nImage install failed (\(message)); keeping the previous image.\n"
                    self.phase = .warmingUp
                    self.startPool()
                    return
                }
                self.phase = .error(Self.localizedMessage(for: error))
            }
        }
    }

    /// Download-path progress: the mapper folds every event into one
    /// monotonic fraction + narrated status, so the bar never disappears
    /// between phases; the step checklist and console log keep updating
    /// alongside it.
    private func handleDownloadProgress(_ event: ProgressEvent, mapper: BrowserInstallProgress) {
        mapper.note(event)
        switch event {
        case .stepStart(let text):
            initSteps.append(InitStep(name: text, done: false))
        case .stepDone(let text):
            if let idx = initSteps.lastIndex(where: { $0.name == text }) {
                initSteps[idx].done = true
            }
        case .consoleOutput(let text):
            consoleLog.append(text)
            if consoleLog.count > 8192 {
                consoleLog = String(consoleLog.suffix(4096))
            }
        default:
            break
        }
        phase = .initializing(status: mapper.status, progress: mapper.fraction)
    }

    /// Launch-time catalog maintenance for an up-to-date image: newly
    /// published browser-img-catalog postinstall steps (uuids missing
    /// from image-state.json) require explicit consent, then are applied
    /// to an APFS clone of the base image and swapped atomically.
    private func scheduleImageMaintenance() {
        Task { [weak self] in
            guard let self else { return }
            self.imageManager.migrateLegacyImageStateIfNeeded()
            let store = ImageCatalogStore.browser
            guard let catalog = await store.refresh() ?? store.remote() else { return }
            let applied = self.imageManager.loadImageState()?.appliedStepUUIDs ?? []
            let pending = catalog.pendingSteps(appliedUUIDs: applied)
            if !pending.isEmpty {
                // One dialog per launch: applying steps also rewrites the
                // base image (fresh mtime), which resets the age check.
                await self.promptAndApplyPostinstallSteps(pending)
                return
            }
            self.maybePromptForImageRefresh()
        }
    }

    /// Wired by the app delegate to Sparkle: true while an update check /
    /// update alert is in progress, so the image-refresh prompt never
    /// stacks on top of an app-update dialog.
    var updateAlertActive: () -> Bool = { false }

    /// How old the base image may get before suggesting a reinstall —
    /// the weekly publish means a 30-day-old image is ~4 Ubuntu package
    /// syncs and several Chrome releases behind.
    private static let imageRefreshMaxAge: TimeInterval = 30 * 24 * 3600

    /// Once linux-base.img is over 30 days old on disk, offer to
    /// redownload the current image. At most one ask per 30 days;
    /// the suppression checkbox is a permanent opt-out.
    private func maybePromptForImageRefresh() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: "imageRefresh.neverAsk") else { return }
        if let last = defaults.object(forKey: "imageRefresh.lastPromptAt") as? Date,
           Date().timeIntervalSince(last) < Self.imageRefreshMaxAge {
            return
        }
        guard let mtime = (try? FileManager.default.attributesOfItem(
                  atPath: imageManager.linuxDiskURL.path))?[.modificationDate] as? Date,
              Date().timeIntervalSince(mtime) > Self.imageRefreshMaxAge else {
            return
        }
        // Never stack on an app-update alert (or any other modal) —
        // dismissing two upgrade prompts in a row is worse than asking
        // a day later.
        guard !updateAlertActive(), NSApp.modalWindow == nil else { return }

        defaults.set(Date(), forKey: "imageRefresh.lastPromptAt")

        let alert = NSAlert()
        alert.messageText = NSLocalizedString(
            "Your browser image is over a month old",
            comment: "Title of the stale-base-image refresh prompt")
        alert.informativeText = NSLocalizedString(
            "A newer image with the latest security updates for Linux and the browser is available. Downloading it takes a few minutes; your profiles and their data are kept, and open sessions keep running.",
            comment: "Body of the stale-base-image refresh prompt")
        alert.addButton(withTitle: NSLocalizedString(
            "Download Latest", comment: "Consent button of the stale-base-image refresh prompt"))
        alert.addButton(withTitle: NSLocalizedString(
            "Not Now", comment: "Decline button of the stale-base-image refresh prompt"))
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = NSLocalizedString(
            "Never ask me again", comment: "Suppression checkbox of the stale-base-image refresh prompt")

        let response = alert.runModal()
        if alert.suppressionButton?.state == .on {
            defaults.set(true, forKey: "imageRefresh.neverAsk")
        }
        guard response == .alertFirstButtonReturn else { return }

        // Same teardown restartPool() uses, then the normal install flow —
        // open sessions run on clones and keep going; new windows boot
        // from the fresh image once startInit finishes.
        poolReady = false
        let oldPool = pool
        pool = nil
        Task { await oldPool?.shutdown() }
        installReason = .refresh
        startInit()
    }

    private func promptAndApplyPostinstallSteps(_ steps: [PostinstallStep]) async {
        let alert = NSAlert()
        alert.messageText = NSLocalizedString(
            "New packages are recommended to be installed",
            comment: "Title of the new-postinstall-steps consent prompt")
        let names = steps.map { "• \($0.description)" }.joined(separator: "\n")
        alert.informativeText = String(
            format: NSLocalizedString(
                "%@\n\nThey will be added to the browser base image (a few minutes). Sessions already open keep running.",
                comment: "Body of the new-postinstall-steps consent prompt (%@ = bullet list of packages)"),
            names)
        alert.addButton(withTitle: NSLocalizedString(
            "Install", comment: "Consent button of the new-postinstall-steps prompt"))
        alert.addButton(withTitle: NSLocalizedString(
            "Not Now", comment: "Decline button of the new-postinstall-steps prompt"))
        // A synchronous modal loop prevents the pool's MainActor startup task
        // from resuming. Keep optional maintenance from blocking browser boot.
        let response: NSApplication.ModalResponse
        if let parent = NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first(where: { $0.isVisible }) {
            response = await withCheckedContinuation { continuation in
                alert.beginSheetModal(for: parent) { continuation.resume(returning: $0) }
            }
        } else {
            response = alert.runModal()
        }
        guard response == .alertFirstButtonReturn else { return }

        installReason = .update
        phase = .initializing(status: "Installing packages...", progress: nil)
        do {
            try await imageManager.applyPostinstallSteps(steps) { [weak self] event in
                DispatchQueue.main.async {
                    self?.handleProgress(event)
                }
            }
            // New windows boot from the updated base.
            phase = .warmingUp
            restartPool()
        } catch {
            // The image in use wasn't touched, and neither was the pool.
            phase = poolReady ? .ready : .warmingUp
            let failure = NSAlert()
            failure.messageText = NSLocalizedString("The packages couldn\u{2019}t be installed", comment: "Postinstall steps failed")
            failure.informativeText = Self.localizedMessage(for: error)
            failure.runModal()
        }
    }

    private func handleProgress(_ event: ProgressEvent) {
        switch event {
        case .stepStart(let text):
            initSteps.append(InitStep(name: text, done: false))
            phase = .initializing(status: text, progress: nil)
        case .stepDone(let text):
            if let idx = initSteps.lastIndex(where: { $0.name == text }) {
                initSteps[idx].done = true
            }
            phase = .initializing(status: text, progress: nil)
        case .message(let text):
            // The prebuilt-image path reports byte progress as messages
            // with a trailing percentage ("Downloading … image (1.5 GB)…
            // 37%", "Expanding image… 45%"). Surface it as the determinate
            // bar — the view renders its own % caption, so strip it from
            // the status line.
            if let pct = Self.trailingPercent(of: text) {
                phase = .initializing(status: Self.strippingTrailingPercent(from: text),
                                      progress: pct)
            } else {
                phase = .initializing(status: text, progress: nil)
            }
        case .download(let received, let total):
            if total > 0 {
                let pct = Double(received) / Double(total)
                phase = .initializing(status: "Downloading...", progress: pct)
            } else {
                let mb = Double(received) / 1_000_000
                phase = .initializing(status: String(format: "Downloaded %.0f MB", mb), progress: nil)
            }
        case .install(let fraction):
            phase = .initializing(status: "Installing...", progress: fraction)
        case .consoleOutput(let text):
            consoleLog.append(text)
            if consoleLog.count > 8192 {
                consoleLog = String(consoleLog.suffix(4096))
            }
        }
    }

    /// "…foo… 37%" → 0.37. nil when the message doesn't end in a percent.
    private static func trailingPercent(of msg: String) -> Double? {
        guard msg.hasSuffix("%") else { return nil }
        let digits = msg.dropLast().reversed().prefix(while: { $0.isNumber })
        guard !digits.isEmpty, let value = Int(String(digits.reversed())) else { return nil }
        return min(1.0, Double(value) / 100.0)
    }

    /// Drop a trailing " NN%" so the status line doesn't show a second
    /// percentage next to the bar's caption.
    private static func strippingTrailingPercent(from msg: String) -> String {
        guard msg.hasSuffix("%") else { return msg }
        var s = msg.dropLast()
        let digitsEnd = s.endIndex
        while let c = s.last, c.isNumber { s = s.dropLast() }
        guard s.endIndex != digitsEnd else { return msg }  // bare "%" — leave it
        while s.last == " " { s = s.dropLast() }
        return String(s)
    }

    func setMetalRendererEnabled(_ enabled: Bool) {
        guard MetalRendererPreference.isSupported, MetalRendererPreference.isEnabled != enabled else { return }
        MetalRendererPreference.isEnabled = enabled
        restartPool()
    }

    /// Shut down the current pool and start a fresh one with updated config.
    /// No-op if an image build is in progress (no base image to warm up).
    func restartPool() {
        if case .initializing = phase { return }
        guard imageManager.bootableImageExists else {
            // Image was deleted or never created — show setup screen
            pool = nil
            poolReady = false
            phase = .needsSetup
            return
        }
        poolReady = false
        Task {
            await pool?.shutdown()
            pool = nil
            startPool()
        }
    }

    /// Ready the pool. Nothing boots ahead of time: each window's VM boots
    /// after the profile chooser, with that profile's config (claim boots
    /// on demand), so no idle VM sits around in a profile nobody picked.
    func startPool() {
        pool = VMPool(config: buildBaseConfig(), storageDir: storageDir,
                      automaticallyReplenishes: false)
        markReadyIfProfilesLoaded()
    }

    /// Windows may open once the pool exists AND the profile roster has
    /// loaded (iCloud discovery can take seconds). Until then the phase
    /// stays .warmingUp, so anything asking for a window — a link that
    /// launched the app, ⌘N, the launch chooser — waits instead of
    /// booting a VM outside the user's profiles. Called from both sides.
    private func markReadyIfProfilesLoaded() {
        guard pool != nil, !poolReady, profileManager.isReady else { return }
        poolReady = true
        phase = .ready
        onPoolReady?()
    }

    /// The host's network changed: a pool that failed for want of a
    /// network tries again.
    func hostNetworkDidChange() {
        if pool == nil, case .error = phase {
            checkState()
        }
        // Every window whose VM couldn't get a network tries again.
        if pool != nil, poolReady {
            for retry in networkRetries.takeAll() { retry() }
        }
    }

    /// Windows whose VM failed to boot for want of a network, one entry per
    /// launch; each reopens once on the next host network change.
    var networkRetries = NetworkRetryQueue()

    static func localizedMessage(for error: Error) -> String {
        if let sandbox = error as? SandboxError {
            switch sandbox {
            case .diskFull(let mb, _):
                return String(
                    format: NSLocalizedString(
                        "Not enough disk space (%llu MB available). Free up space and try again.",
                        comment: "Error shown when the host disk is nearly full"
                    ),
                    mb
                )
            case .profileKeyMissing:
                return NSLocalizedString(
                    "This profile\u{2019}s browsing data is encrypted, and its key isn\u{2019}t in this Mac\u{2019}s Keychain. Restore the key, or delete the profile\u{2019}s browsing data to start over.",
                    comment: "Error shown when an encrypted profile can't be unlocked"
                )
            case .networkFilterFailed:
                return NSLocalizedString(
                    "Couldn't set up networking. Bromure tries again when your network changes, or click Try Again.",
                    comment: "Error shown when VM networking couldn't be set up"
                )
            default:
                break
            }
        }
        return error.localizedDescription
    }

    /// Minimal config for booting a VM (hardware only — no browser-specific flags).
    /// Always enables vsock so clipboard/file-transfer are available regardless of profile.
    /// Software config (chrome-env, services) is applied at claim time.
    func buildBaseConfig() -> VMConfig {
        let defaults = UserDefaults.standard
        let memGB = defaults.integer(forKey: "vm.memoryGB")
        let cpus = defaults.integer(forKey: "vm.cpuCount")
        return VMConfig(
            cpuCount: cpus > 0 ? cpus : nil,
            memorySize: UInt64(memGB > 0 ? memGB : VMConfig.defaultMemoryGB) * 1024 * 1024 * 1024,
            enableAudio: true,
            enableFileTransfer: true,
            enableClipboardSharing: true
        )
    }

    /// Build a VMConfig from a profile's settings (merges with app-wide hardware settings).
    func buildConfig(for profile: Profile) -> VMConfig {
        sharedWindowConfig(profile.settings.toVMConfig(profileID: profile.id))
    }

    /// Build a default VMConfig when no profile is selected.
    func buildDefaultConfig() -> VMConfig {
        sharedWindowConfig(ProfileSettings().toVMConfig())
    }

    private func sharedWindowConfig(_ original: VMConfig) -> VMConfig {
        var config = original
        if #available(macOS 27.0, *), config.enableMetalRenderer,
           MetalRendererPreference.isEnabled, imageManager.supportsSharedWindows {
            config.sharedWindowScanoutCount = 16
            if !config.extraKernelOptions.split(separator: " ").contains(where: { $0.hasPrefix("bromure.shared_windows=") }) {
                config.extraKernelOptions += " bromure.shared_windows=16"
            }
        }
        return config
    }

    /// Close all sessions, delete the base image, and rebuild with new settings.
    func regenerateImage() {
        installReason = .rebuild
        replaceInstall { [self] in
            // Close all browser sessions first
            await onCloseAllSessions?()

            // Shut down pool
            await pool?.shutdown()
            pool = nil
            poolReady = false

            // Rebuild. The current image is only replaced once the new
            // one has been downloaded or built.
            startInit()
        }
    }

    func resetBaseImage() {
        replaceInstall { [self] in
            await onCloseAllSessions?()
            await pool?.shutdown()
            pool = nil
            poolReady = false
            deleteImageFiles()
        }
        initSteps = []
        phase = .needsSetup
    }

    private func deleteImageFiles() {
        let fm = FileManager.default
        try? fm.removeItem(at: storageDir.appendingPathComponent("linux-base.img"))
        try? fm.removeItem(at: storageDir.appendingPathComponent("vmlinuz"))
        try? fm.removeItem(at: storageDir.appendingPathComponent("initrd"))
        try? fm.removeItem(at: storageDir.appendingPathComponent("image-version"))
        try? fm.removeItem(at: storageDir.appendingPathComponent("image-state.json"))
    }

    /// Current keyboard layout stored in preferences (or auto-detected).
    var currentKeyboardLayout: String {
        UserDefaults.standard.string(forKey: "vm.keyboardLayout")
            ?? VMConfig.detectKeyboardLayout()
    }

    /// Current natural scrolling stored in preferences (or auto-detected).
    var currentNaturalScrolling: Bool {
        UserDefaults.standard.object(forKey: "vm.naturalScrolling") as? Bool
            ?? VMConfig.detectNaturalScrolling()
    }

    /// Current display scale stored in preferences (or auto-detected).
    var currentDisplayScale: Int {
        VMConfig.resolvedDisplayScale()
    }

    var diskUsage: String {
        let fm = FileManager.default
        let paths = ["linux-base.img", "vmlinuz", "initrd"]
        var total: UInt64 = 0
        for name in paths {
            let url = storageDir.appendingPathComponent(name)
            if let attrs = try? fm.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? UInt64 {
                total += size
            }
        }
        if total == 0 { return "No base image" }
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: Int64(total))
    }
}
