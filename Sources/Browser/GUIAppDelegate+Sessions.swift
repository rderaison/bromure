import Cocoa
import Foundation
import SandboxEngine
import BrowserBridges
@preconcurrency import Virtualization

extension GUIAppDelegate {
    /// A session's VM failed to boot: say why. A network failure (no host
    /// network, bridged interface gone) offers Try Again and is retried by
    /// itself when the host network changes.
    /// `launch` identifies the window launch across its retries, so its
    /// automatic retry neither replaces nor is cleared by another launch's.
    @MainActor private func showSessionError(_ error: Error?, launch: UUID, retry: @escaping () -> Void) {
        let networkFailure = SandboxError.isNetworkFailure(error)
        if networkFailure { state.networkRetries.register(launch, retry) }
        let alert = NSAlert()
        alert.messageText = NSLocalizedString("Cannot open browser", comment: "")
        if let error, !Self.isSessionLimit(error) {
            alert.informativeText = AppState.localizedMessage(for: error)
        } else {
            alert.informativeText = NSLocalizedString("Too many browser sessions are open. Close some windows and try again.", comment: "")
        }
        alert.alertStyle = .warning
        if networkFailure {
            alert.addButton(withTitle: NSLocalizedString("Try Again", comment: ""))
        }
        alert.addButton(withTitle: NSLocalizedString("OK", comment: ""))
        // A network change while the alert was up may already have retried
        // this launch (taking its entry); Try Again then mustn't open a
        // second window for it.
        if alert.runModal() == .alertFirstButtonReturn, networkFailure,
           state.networkRetries.contains(launch) {
            state.networkRetries.cancel(launch)
            retry()
        }
    }

    private static func isSessionLimit(_ error: Error) -> Bool {
        if case .macPoolExhausted? = error as? SandboxError { return true }
        return false
    }

    @MainActor func openNewBrowser(initialURL: URL? = nil, launch: UUID = UUID()) {
        closeLaunchPicker()
        guard state.pool != nil, state.poolReady else {
            if let url = initialURL { pendingURL = url }
            if state.phase != .ready { showSetupWindow() }
            return
        }
        var config = state.buildDefaultConfig()
        if let initialURL {
            config.homePage = initialURL.absoluteString
        }
        Task { @MainActor [self] in
            var error: Error?
            guard let warm = await claimVM(config: config, error: &error) else {
                guard !isTerminating else { return }
                // A network failure retries with the link; otherwise the
                // link waits for the next window.
                if let url = initialURL, !SandboxError.isNetworkFailure(error) { self.pendingURL = url }
                self.showSessionError(error, launch: launch) { [weak self] in
                    self?.openNewBrowser(initialURL: initialURL, launch: launch)
                }
                return
            }
            // This launch's window opened: its own pending retry is moot
            // (other launches' retries stay queued).
            self.state.networkRetries.cancel(launch)
            let proceed = await self.presentNetworkRepairIfNeeded(warm: warm) { [weak self] in
                self?.openNewBrowser(initialURL: initialURL, launch: launch)
            }
            guard proceed else { return }
            let session = BrowserSession(warmVM: warm, config: config)
            self.present(session, warm: warm)
        }
    }

    /// Boot (or take the parked) VM for a launch, behind the "starting" window.
    /// A window of the same profile that is still closing first lets go of its VM.
    @MainActor func claimVM(
        config: VMConfig, profile: Profile? = nil, disk: ProfileDiskAccess = ProfileDiskAccess(),
        restoreSession: Bool = false, error: inout Error?
    ) async -> VMPool.WarmVM? {
        claimsUnderWay += 1
        defer { claimsUnderWay -= 1 }
        if let profile, profile.isPersistent {
            do {
                for session in sessions + retiredSessions where session.profile?.id == profile.id {
                    try await session.waitForClosingVMResources()
                }
            } catch let waitError {
                error = waitError
                return nil
            }
        }
        var startingWindow: NSWindow?
        defer { startingWindow?.orderOut(nil) }
        let claim = await state.pool?.claimResult(
            config: config,
            profileID: profile?.id,
            profileImageDir: disk.imageDir,
            profileDiskKey: disk.key,
            restoreSession: restoreSession,
            onColdBoot: { startingWindow = self.showBrowserStartingWindow() }
        )
        error = claim?.error
        if isTerminating, let warm = claim?.vm {
            _ = await VMPool.releaseResources(warm)
            return nil
        }
        return claim?.vm
    }

    /// Show a new session's window and keep track of it until it ends.
    @MainActor func present(_ session: BrowserSession, warm: VMPool.WarmVM, restoringSession: Bool = false) {
        session.onClosed = { [weak self] session in
            guard let self else { return }
            self.sessions.removeAll { $0 === session }
            self.state.sessionCount = self.sessions.count
            self.retiredSessions.append(session)
            self.refreshProfileMenus()
        }
        session.onOpenInProfile = { [weak self] url in
            self?.handleOpenInProfile(url: url)
        }
        session.enableWindowSizeMemory()
        sessions.append(session)
        state.sessionCount = sessions.count
        if (warm.graphicsSession?.outputCapacity ?? 1) > 1 {
            do {
                try session.startSharedWindows(restoringSession: restoringSession) { [weak self] child in
                    guard let self else { return }
                    child.enableWindowSizeMemory()
                    self.sessions.append(child)
                    self.state.sessionCount = self.sessions.count
                    self.refreshProfileMenus()
                }
            } catch { print("[shared-window] Failed to initialize owner: \(error)") }
        }
        session.show()
        refreshProfileMenus()
    }

    /// A persistent profile's disk, as the VM pool takes it.
    struct ProfileDiskAccess {
        var imageDir: URL?
        var key: String?
        var isNew = false
    }

    /// Find or create the disk a persistent profile keeps its data on. Throws
    /// rather than open the profile without it: what the user does there would
    /// be gone at close.
    @MainActor func diskAccess(for profile: Profile) throws -> ProfileDiskAccess {
        var access = ProfileDiskAccess()
        guard profile.isPersistent else { return access }
        let diskURL = state.profileManager.profileDiskURL(for: profile.id)
        if !ProfileDisk.diskExists(at: diskURL) {
            access.isNew = true
            try ProfileDisk.createDisk(profileID: profile.id, at: diskURL)
        }
        access.imageDir = state.profileManager.profileImageDir(for: profile.id)
        access.key = try ProfileDisk.unlockKey(profileID: profile.id, at: diskURL, encrypted: profile.isEncrypted)
        return access
    }

    @MainActor func openSession(for profile: Profile) -> BrowserSession? {
        sessions.first { $0.profile?.id == profile.id && !$0.closing && !$0.isCleaningUpVMResources }
    }

    /// The profile's open window when it can have only one VM: persistent
    /// profiles (one owner for the disk) and shared-window ones.
    @MainActor func soleSession(for profile: Profile) -> BrowserSession? {
        openSession(for: profile).flatMap { profile.isPersistent || $0.hasSharedWindowOwner ? $0 : nil }
    }

    /// Whether all of the profile's windows run in one VM.
    func takesOneVM(_ profile: Profile, _ config: VMConfig) -> Bool {
        profile.isPersistent || config.sharedWindowScanoutCount > 1
    }

    /// - Parameter networkOverride: "nat" or a bridged interface id for
    ///   this session only (the launch picker); nil keeps the profile's.
    @MainActor func openNewBrowser(with profile: Profile, initialURL: URL? = nil,
                                   networkOverride: String? = nil, launch: UUID = UUID()) {
        closeLaunchPicker()
        // Re-fetch the profile from the manager to pick up any settings changes
        // that occurred between the UI capture and now (e.g. settings panel save).
        let profile = state.profileManager.profile(withID: profile.id) ?? profile

        guard state.pool != nil, state.poolReady else {
            if let url = initialURL {
                pendingURL = url
            } else {
                pendingLaunch = .profile(profile.id, nil, network: networkOverride)
            }
            if state.phase != .ready { showSetupWindow() }
            return
        }

        // A shared-window profile owns one VM, including private profiles.
        // Persistent legacy profiles also retain their exclusive disk owner.
        if let existing = soleSession(for: profile) {
            existing.window.makeKeyAndOrderFront(nil)
            if existing.window.isMiniaturized { existing.window.deminiaturize(nil) }
            if let url = initialURL {
                existing.navigateTo(url: url)
            }
            return
        }

        state.profileManager.markUsed(id: profile.id)
        var config = state.buildConfig(for: profile)
        if let networkOverride { config.networkInterface = networkOverride }
        // Override homepage so xinitrc launches Chromium with the URL using
        // all proper flags, instead of a bare navigateTo after the fact.
        if let initialURL { config.homePage = initialURL.absoluteString }
        // Its window is already on its way: the link, if any, goes there.
        guard launches.begin(profile.id, exclusive: takesOneVM(profile, config), link: initialURL) else { return }
        let vtKey = profile.settings.virusTotalEnabled ? profile.settings.virusTotalAPIKey : nil

        let disk: ProfileDiskAccess
        do { disk = try diskAccess(for: profile) } catch {
            _ = launches.end(profile.id)
            showSessionError(error, launch: launch) {}
            return
        }

        // Ask whether to restore previous tabs for persistent profiles with existing data.
        // Prior remembered decision (via "Remember my decision" checkbox) skips the prompt.
        var restoreSession = false
        if profile.isPersistent, !disk.isNew, disk.imageDir != nil {
            if let remembered = ProfilePrefs.restoreTabsDecision(for: profile.id) {
                restoreSession = (remembered == .restore)
            } else {
                let alert = NSAlert()
                alert.messageText = NSLocalizedString("Restore previous tabs?", comment: "")
                alert.informativeText = NSLocalizedString("This profile has data from a previous session. Would you like to restore your open tabs?", comment: "")
                alert.addButton(withTitle: NSLocalizedString("Restore", comment: ""))
                alert.addButton(withTitle: NSLocalizedString("Start Fresh", comment: ""))
                alert.alertStyle = .informational
                alert.showsSuppressionButton = true
                alert.suppressionButton?.title = NSLocalizedString("Remember my decision", comment: "")
                let response = alert.runModal()
                restoreSession = (response == .alertFirstButtonReturn)
                if alert.suppressionButton?.state == .on {
                    ProfilePrefs.setRestoreTabsDecision(restoreSession ? .restore : .fresh, for: profile.id)
                }
            }
        }

        // Switch system default audio devices before claiming VM
        // (VZHostAudioInputStreamSource/Sink use system defaults)
        if config.enableMicrophone, let micID = config.microphoneDeviceID {
            MediaDevices.setDefaultAudioInput(deviceID: micID)
        }
        if let speakerID = config.speakerDeviceID {
            MediaDevices.setDefaultAudioOutput(deviceID: speakerID)
        }

        Task { @MainActor [self] in
            var error: Error?
            guard let warm = await claimVM(config: config, profile: profile, disk: disk,
                                           restoreSession: restoreSession, error: &error) else {
                _ = self.launches.end(profile.id)
                guard !isTerminating else { return }
                self.showSessionError(error, launch: launch) { [weak self] in
                    self?.openNewBrowser(with: profile, initialURL: initialURL,
                                         networkOverride: networkOverride, launch: launch)
                }
                return
            }
            self.state.networkRetries.cancel(launch)
            // The launch lasts until its window is up, or its VM is given back.
            var ended = false
            func endLaunch() -> [URL] {
                guard !ended else { return [] }
                ended = true
                return self.launches.end(profile.id)
            }
            defer { _ = endLaunch() }
            let proceed = await self.presentNetworkRepairIfNeeded(warm: warm) { [weak self] in
                _ = endLaunch()
                self?.openNewBrowser(with: profile, initialURL: initialURL,
                                     networkOverride: networkOverride, launch: launch)
            }
            guard proceed else { return }
            let session = BrowserSession(
                warmVM: warm, config: config,
                profile: profile,
                virusTotalAPIKey: vtKey,
                blockThreats: profile.settings.blockThreats,
                blockUnscannable: profile.settings.blockUnscannable
            )
            self.present(session, warm: warm, restoringSession: restoreSession)
            for url in endLaunch() { session.navigateTo(url: url) }
        }
    }

    // MARK: - Network Warning

    private static func showNetworkWarning() {
        let defaults = UserDefaults.standard
        let networkMode = defaults.string(forKey: "vm.networkMode") ?? "nat"
        if networkMode == "bridged" { return }

        let alert = NSAlert()
        alert.messageText = NSLocalizedString("Network Issue", comment: "")
        alert.informativeText = NSLocalizedString(
            "The VM could not obtain an IP address via DHCP. "
            + "Browsing will not work in this session.\n\n"
            + "Try switching to Bridge mode in Settings → Network for more reliable connectivity.",
            comment: ""
        )
        alert.alertStyle = .warning
        alert.addButton(withTitle: NSLocalizedString("OK", comment: ""))
        alert.runModal()
    }

    /// Returns true if the caller should proceed with `warm` (network is
    /// healthy, or user opted to continue anyway). Returns false if the
    /// warm VM was retired — either the user cancelled, or a repair was
    /// triggered and `relaunch` was invoked to start a fresh session.
    @MainActor
    private func presentNetworkRepairIfNeeded(
        warm: SandboxEngine.VMPool.WarmVM,
        relaunch: @escaping @MainActor () -> Void
    ) async -> Bool {
        // The in-guest probe runs in the background during warm-up — it usually
        // finishes long before the user claims a VM, but on a cold start the user
        // can race ahead. Give it a brief moment to land before we decide.
        if !warm.networkDiagnosisBox.resolved {
            for _ in 0..<10 {
                try? await Task.sleep(for: .milliseconds(100))
                if warm.networkDiagnosisBox.resolved { break }
            }
        }
        if warm.networkReady { return true }

        let networkMode = UserDefaults.standard.string(forKey: "vm.networkMode") ?? "nat"
        // In bridged mode the host's network is upstream — kickstarting vmnet
        // wouldn't help. Fall back to the existing passive warning.
        if networkMode != "nat" {
            Self.showNetworkWarning()
            return true
        }

        let action: NetworkHealer.Action
        let problem: String
        switch warm.networkDiagnosis {
        case .noIP, .unknown:
            action = .both
            problem = NSLocalizedString(
                "The VM didn't get a network address. macOS's shared networking stack (vmnet) may be wedged.",
                comment: ""
            )
        case .noTraffic:
            action = .nat
            problem = NSLocalizedString(
                "The VM has an address but can't reach the network. macOS's NAT/vmnet stack may be wedged.",
                comment: ""
            )
        case .ok:
            return true
        }

        let alert = NSAlert()
        alert.messageText = NSLocalizedString("Network Issue", comment: "")
        alert.informativeText = problem + "\n\n" + NSLocalizedString(
            "Bromure can restart the macOS networking daemons. You'll be asked for your password.",
            comment: ""
        )
        alert.alertStyle = .warning
        alert.addButton(withTitle: NSLocalizedString("Repair Network", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Continue Anyway", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))

        let response = alert.runModal()
        switch response {
        case .alertFirstButtonReturn:
            // Repair: retire the broken VM, kickstart, then relaunch.
            if let pool = state.pool { await pool.retire(warm) }
            let ok = await NetworkHealer.shared.repair(action)
            if !ok {
                let failed = NSAlert()
                failed.messageText = NSLocalizedString("Network Repair Cancelled", comment: "")
                failed.informativeText = NSLocalizedString(
                    "The repair was cancelled or failed. Try again from the menu.",
                    comment: ""
                )
                failed.alertStyle = .warning
                failed.addButton(withTitle: NSLocalizedString("OK", comment: ""))
                failed.runModal()
                return false
            }
            relaunch()
            return false
        case .alertSecondButtonReturn:
            // Continue Anyway with the broken VM.
            return true
        default:
            // Cancel.
            if let pool = state.pool { await pool.retire(warm) }
            return false
        }
    }

    /// End every session, including those already on their way out, and return
    /// once their VMs and files are gone.
    @MainActor func closeAllSessions() async {
        let ending = (sessions + retiredSessions).filter { !$0.hasReleasedVMResources }
            .map { session in Task { @MainActor in await session.teardown() } }
        for task in ending { await task.value }
    }

    /// Restart a session with updated profile settings.
    @MainActor func restartSession(_ session: BrowserSession, profile: Profile) async {
        // Close the old session
        await session.teardown()

        // Open a new one via the normal user path. NOT automationCreateSession:
        // that returns early unless the profile opts into automation
        // (`allowAutomation`), which would silently leave the user with no
        // window after the teardown above.
        openNewBrowser(with: profile)
    }
}
