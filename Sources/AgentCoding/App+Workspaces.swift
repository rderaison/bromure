import ArgumentParser
import Cocoa
import Crypto
import Foundation
import IOKit
import SandboxEngine
import Sparkle
import SwiftUI
@preconcurrency import Virtualization

// Workspaces: starting, stopping, leases, and which ones run.

extension ACAppDelegate {
    /// Boot (or focus) the profile with this id — wired to the dropdown.
    func startProfile(_ id: Profile.ID) {
        guard let profile = profiles.first(where: { $0.id == id }) else { return }
        launch(profile)
    }

    /// A fat client's start (a session started or resumed over the control
    /// socket): the same launch, but its decision prompts (compromise wipe,
    /// base-image drift) go to that client through `PendingPromptBroker`
    /// instead of an NSAlert on the server — a modal raised from the control
    /// socket's main-queue callout holds the whole control plane, and the
    /// client then reads "the server dropped the connection" while the
    /// server sits on "A newer base image is available" until someone at
    /// the Mac answers it. Quiet, like an agent's start: the booted workspace
    /// joins this Mac's sidebar WITHOUT taking its stage — a non-quiet launch
    /// selected the new pane, mounting the remote user's raw agent terminal
    /// under whatever session this Mac's user had on stage (its header
    /// stayed, its body swapped).
    func startProfileRemotely(_ id: Profile.ID) {
        guard let profile = profiles.first(where: { $0.id == id }) else { return }
        launch(profile, remoteInitiated: true, quiet: true)
    }

    /// Automation-initiated start: boots an off workspace and resumes a
    /// suspended one, but never trades saved state for a cold boot — if the
    /// snapshot won't restore (config drift after an update, bad state), the
    /// workspace boots fresh like an interactive start would — the saved
    /// state can't come back by any path — with the reason in the log.
    /// `detached: true` boots the VM headless — used by flows that have
    /// their own surface (the plan window) and must not raise the session
    /// window over it. The terminal can be attached later on demand.
    func startProfileForAutomation(_ id: Profile.ID, detached: Bool = false) {
        guard let profile = profiles.first(where: { $0.id == id }) else { return }
        launch(profile, detached: detached, freshBootFallback: false, unattended: true)
    }

    /// An agent's start (a delegate in another workspace, a peer woken for
    /// a notice): unattended like an automation's, and the booted workspace
    /// joins the sidebar without taking the stage from what the user is
    /// reading — the reported bug was a delegation into another workspace
    /// swapping the delegator's chat for the new session's.
    func workspaceStopping(_ id: Profile.ID) -> Bool {
        runningSessions[id]?.stopping == true || MemorySaverMonitor.shared.isShuttingDown(id)
    }

    func workspaceUp(_ id: Profile.ID) -> Bool? {
        // An attached Mac's isn't one of this host's VMs (no running
        // session here, up or not): it can't say, as documented -- a "down"
        // would have every live session there resumed for each message.
        guard profiles.contains(where: { $0.id == id }), attachedMachines[id] == nil else { return nil }
        return runningSessions[id] != nil && !workspaceStopping(id)
    }

    func startProfileQuietly(_ id: Profile.ID) {
        guard let profile = profiles.first(where: { $0.id == id }) else { return }
        launch(profile, freshBootFallback: false, unattended: true, quiet: true)
    }

    func unattendedLaunchRefusal(_ id: Profile.ID) -> String? { unattendedLaunchRefusals[id] }

    /// The workspace is booting or running in the other Bromure process.
    func workspaceOpenElsewhere(_ id: Profile.ID) -> Bool {
        guard !diskInUse(id), let p = profiles.first(where: { $0.id == id }) else { return false }
        return WorkspaceLease.heldElsewhere(id, dir: store.profileDirectory(for: p))
    }

    /// This process's VM of `id` is gone: let the other process have it --
    /// unless a reboot is between its stop and its next boot.
    func releaseLeaseIfIdle(_ id: Profile.ID) {
        if leasePins.isLive(id) { return }
        leasePins.clear(id)
        if !diskInUse(id) { WorkspaceLease.release(id) }
    }

    static let pinLeaseSeconds: TimeInterval = 600
    /// How often a pin whose reboot is still waiting is looked at again.
    static let pinRecheckSeconds: TimeInterval = 30

    func pinLease(_ id: Profile.ID) {
        var until = leasePins.pin(id, for: Self.pinLeaseSeconds)
        Task { @MainActor [weak self] in
            while true {
                try? await Task.sleep(until: until, clock: .continuous)
                // Lapsed, unless re-pinned or taken over meanwhile: cleared
                // here, so releaseLeaseIfIdle sees no pin.
                guard let self, self.leasePins.lapse(id, deadline: until) else { return }
                // The reboot's launch may still be waiting: a local wipe or
                // base-image alert has no timeout, and the lease went with
                // it on screen -- the other process then booted its stale
                // copy (Finding CWE-667, "Reboot pin drops the workspace lease
                // while a local prompt is still up"). Kept while it asks or
                // holds the disk; only a launch that gave up lets it go.
                guard Self.pinOutlivesWait(questionUp: self.launchQuestions.isUp(id),
                                           diskInUse: self.diskInUse(id)) else {
                    self.releaseLeaseIfIdle(id)
                    return
                }
                until = self.leasePins.pin(id, for: Self.pinRecheckSeconds)
            }
        }
    }

    /// At a pin's deadline: keep it (true) while its reboot's launch still
    /// asks a question or holds the disk (a boot under way, Kimi
    /// provisioning), else let it lapse.
    nonisolated static func pinOutlivesWait(questionUp: Bool, diskInUse: Bool) -> Bool {
        questionUp || diskInUse
    }

    /// The reboot gave up before any boot (nothing left to launch).
    func unpinLease(_ id: Profile.ID) {
        leasePins.clear(id)
        releaseLeaseIfIdle(id)
    }

    func refuseOpenElsewhere(_ profile: Profile, unattended: Bool) {
        let reason = String(format: NSLocalizedString(
            "“%@” is open in the other Bromure process (the app or its login agent). Use it there, or shut it down there first.",
            comment: "launch refused: the workspace runs in the other process"), profile.name)
        if unattended { refuseUnattendedLaunch(profile, reason); return }
        FileHandle.standardError.write(Data("[launch] \(reason)\n".utf8))
        let alert = NSAlert()
        alert.messageText = reason
        alert.alertStyle = .informational
        alert.addButton(withTitle: NSLocalizedString("OK", comment: ""))
        alert.runModal()
    }

    func refuseUnattendedLaunch(_ profile: Profile, _ reason: String) {
        unattendedLaunchRefusals[profile.id] = reason
        FileHandle.standardError.write(Data(
            "[ac] unattended start of '\(profile.name)' refused: \(reason)\n".utf8))
    }

    /// A launch that failed: an unattended one records why (its caller reads
    /// it) and logs it; only an attended one gets the alert. Both used to
    /// alert -- in a local GUI process, a modal no automation could dismiss,
    /// holding the scheduled start and the main thread until someone did
    /// (Finding: "Failed grant consumption opens a modal during unattended
    /// VM start").
    func reportLaunchFailure(_ profile: Profile, _ error: Error, unattended: Bool) {
        if unattended {
            refuseUnattendedLaunch(profile, String(
                format: NSLocalizedString("Couldn't start the VM: %@", comment: "unattended start refused"),
                error.localizedDescription))
        } else {
            showError(error, message: "Couldn't start the VM for “\(profile.name)”.")
        }
    }

    /// Duplicate a workspace for a clone-first automation run: settings,
    /// credentials, and the home (ext4 home.img / legacy home dir) travel as
    /// an APFS CoW copy — same store.duplicate the sidebar's Duplicate uses.
    /// The clone is a regular workspace (visible in the sidebar for the
    /// run's duration) — the engine destroys it when the run finishes.
    func cloneWorkspaceForAutomation(_ baseID: Profile.ID, runSlug: String) async -> Profile? {
        guard let base = profiles.first(where: { $0.id == baseID }) else { return nil }
        // A running source is cloned live — crash-consistent, like a power
        // cut; the clone's ext4 journal replays at its first mount. Flush
        // the guest's page cache first so the snapshot carries everything
        // the workspace has written up to this moment.
        if runningSessions[baseID] != nil {
            _ = try? await guestExec(profileID: baseID, command: "sync")
        }
        do {
            var clone = try store.duplicate(base, named: "\(base.name) ⌁ \(runSlug)")
            // A leftover clone (run never finished, app quit mid-run) must
            // not boot itself on the next app launch.
            if clone.bootAtStartup {
                clone.bootAtStartup = false
                try? store.save(clone)
            }
            // Subscription credentials (Claude, Codex, Grok alike) live in
            // the engine's stores keyed by profile id, not in profile.json.
            // A clone must use the base's credential WITHOUT copying it: an
            // OAuth refresh token rotates, so two copies of one grant
            // refreshed independently log each other out. A base on the
            // shared login needs nothing (the clone has no override, so it
            // resolves to shared too); a base with its own login gets an
            // alias (destroyAutomationClone forgets it again).
            if let engine = mitmEngine {
                if engine.claudeSubscriptionStore.hasProfileRecord(baseID) {
                    try? engine.claudeSubscriptionStore.alias(clone.id, to: baseID)
                }
                if engine.codexSubscriptionStore.hasProfileRecord(baseID) {
                    try? engine.codexSubscriptionStore.alias(clone.id, to: baseID)
                }
                if engine.grokSubscriptionStore.hasProfileRecord(baseID) {
                    try? engine.grokSubscriptionStore.alias(clone.id, to: baseID)
                }
                if engine.kimiSubscriptionStore.hasProfileRecord(baseID) {
                    try? engine.kimiSubscriptionStore.alias(clone.id, to: baseID)
                }
                if engine.nousSubscriptionStore.hasProfileRecord(baseID) {
                    try? engine.nousSubscriptionStore.alias(clone.id, to: baseID)
                }
            }
            profiles = store.loadAll()
            refreshSidebar()
            return clone
        } catch {
            BACDebug.log("automation", "workspace clone failed: \(error)")
            return nil
        }
    }

    /// Tear down a clone-first run's disposable workspace: power the VM off
    /// and delete the profile (and its cloned home) once the session is gone.
    func destroyAutomationClone(_ id: Profile.ID) {
        guard let profile = profiles.first(where: { $0.id == id }) else { return }
        BACDebug.log("automation", "destroying clone workspace “\(profile.name)”")
        requestStopSession(id, action: .shutdown)
        Task { [weak self] in
            // Wait for the session to wind down (bounded) before deleting
            // its storage out from under a live VM. A boot still under way
            // is stopped when it registers (the stop above is deferred), so
            // its time doesn't count — up to a hard cap.
            var waited = 0
            for _ in 0..<120 {
                guard let self else { return }
                if !self.diskInUse(id) { break }
                if self.runningSessions[id] != nil { waited += 1 }
                if waited >= 24 { break }
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
            guard let self else { return }
            guard !self.diskInUse(id) else {
                BACDebug.log("automation",
                             "clone “\(profile.name)” still running — leaving it for manual cleanup")
                return
            }
            do {
                try self.store.delete(profile)
                // Drop the subscription aliases + bogus-key registrations
                // made for the clone at creation.
                if let engine = self.mitmEngine {
                    try? engine.claudeSubscriptionStore.forget(for: id)
                    try? engine.codexSubscriptionStore.forget(for: id)
                    try? engine.grokSubscriptionStore.forget(for: id)
                    try? engine.kimiSubscriptionStore.forget(for: id)
                    try? engine.nousSubscriptionStore.forget(for: id)
                    engine.claudeSubscriptionStore.unregisterBogusKeys(for: id)
                    engine.codexSubscriptionStore.unregisterBogusKeys(for: id)
                    engine.grokSubscriptionStore.unregisterBogusKeys(for: id)
                    engine.kimiSubscriptionStore.unregisterBogusKeys(for: id)
                    engine.nousSubscriptionStore.unregisterBogusKeys(for: id)
                }
                self.profiles = self.store.loadAll()
                self.refreshSidebar()
            } catch {
                BACDebug.log("automation", "clone delete failed: \(error)")
            }
        }
    }

    /// Picker "Stop": power the VM down, honoring `.shutdown` but mapping the
    /// keep-running actions (`.background`/`.ask`) to `.suspend` so Stop always
    /// actually stops.
    func stopProfile(_ id: Profile.ID) {
        guard let profile = profiles.first(where: { $0.id == id }) else { return }
        let action: Profile.CloseAction = profile.closeAction == .shutdown ? .shutdown : .suspend
        requestStopSession(id, action: action)
    }

    /// Menu "Shutdown": always power the VM off, regardless of the close-action
    /// default (which is what made the old "Stop" ambiguous). Confirmed first —
    /// it stops running processes (unlike Suspend, which is recoverable).
    func shutdownProfile(_ id: Profile.ID) {
        guard let profile = profiles.first(where: { $0.id == id }),
              confirmDisruptiveLifecycle(verb: "Shut Down", profile: profile,
                body: "Powers off the VM and stops everything running inside it. The system disk is kept; in-progress work in running processes is lost.")
        else { return }
        requestStopSession(id, action: .shutdown)
    }

    /// Menu "Suspend": always save RAM state to disk, regardless of the default.
    /// No confirmation — it's recoverable (resume picks up where you left off).
    func suspendProfile(_ id: Profile.ID) {
        requestStopSession(id, action: .suspend)
    }

    /// "Reboot", everywhere it's offered: shut the machine down cleanly (forced
    /// after a grace period) and boot it fresh through the normal launch.
    /// Holding ⌥ while choosing it forces it — the power is cut at once, for a
    /// machine that doesn't respond. `force` nil reads ⌥ from the click.
    /// An off machine just starts.
    func restartProfile(_ id: Profile.ID, force: Bool? = nil, confirm: Bool = true) {
        guard let profile = profiles.first(where: { $0.id == id }) else { return }
        let force = force ?? NSEvent.modifierFlags.contains(.option)
        guard runningSessions[id] != nil else { launch(profile); return }
        if confirm, !Self.confirmReboot(profile.name, force: force) { return }
        Task { @MainActor in _ = await self.rebootMachine(id, force: force, remoteInitiated: false) }
    }

    /// The reboot question, the same on this Mac and in a fat client.
    static func confirmReboot(_ name: String, force: Bool) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        if force {
            alert.messageText = String(format: NSLocalizedString("Force reboot “%@”?", comment: "reboot"), name)
            alert.informativeText = NSLocalizedString(
                "Cuts the machine's power at once and boots it fresh, like pulling the plug: anything unsaved inside it is lost. For a machine that doesn't respond.",
                comment: "reboot")
            alert.addButton(withTitle: NSLocalizedString("Force Reboot", comment: "reboot"))
        } else {
            alert.messageText = String(format: NSLocalizedString("Reboot “%@”?", comment: ""), name)
            alert.informativeText = NSLocalizedString(
                "Shuts the machine down cleanly and boots it fresh. Everything running inside it stops. (Hold ⌥ while choosing Reboot to force it.)",
                comment: "reboot")
            alert.addButton(withTitle: NSLocalizedString("Reboot", comment: "machine menu"))
        }
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Modal confirmation for a disruptive lifecycle action (Shut Down / Reboot)
    /// that stops the guest. Returns true if the user confirmed.
    private func confirmDisruptiveLifecycle(verb: String, profile: Profile, body: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = "\(verb) “\(profile.name)”?"
        alert.informativeText = body
        alert.alertStyle = .warning
        alert.addButton(withTitle: verb)
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Picker "Connect/Show": surface a running VM — attaches a window if it's
    /// detached, or brings the existing one to the front.
    func connectProfile(_ id: Profile.ID) {
        guard let session = runningSessions[id] else { return }
        attachWindow(to: session)
    }

    /// Disk + uptime for the workspace VM dashboard. Disk sizes come from the
    /// profile's disk.img (allocated on-disk vs the image's full capacity);
    /// `startedAt` from the running session (nil when off).
    /// The saved profile for an id — works whether or not the VM is running, so
    /// the dashboard can render an off/suspended workspace's config.
    func profile(for id: Profile.ID) -> Profile? { profiles.first { $0.id == id } }

    /// From `FileFacts`: never waits on the disk (0 until first read).
    func vmDashboardData(for id: Profile.ID) -> (diskAllocated: Int64, diskCapacity: Int64, startedAt: Date?) {
        var alloc: Int64 = 0, cap: Int64 = 0
        if let profile = profiles.first(where: { $0.id == id }),
           let f = FileFacts.shared.facts(store.diskURL(for: profile)), f.exists {
            alloc = f.allocated
            cap = f.size
        }
        return (alloc, cap, runningSessions[id]?.startedAt)
    }

    // MARK: Boot filesystem-failure remedies

    //
    // The guest is headless: when its boot-time fsck fails, systemd drops to
    // an emergency shell nobody can type at and the boot hangs forever. The
    // serial-console scanner (UbuntuSandboxVM.onBootFilesystemFailure) detects
    // it; these track the remedy flow — native fsck on the system disk, or a
    // re-clone from base — chosen locally (boot overlay) or remotely
    // (fat client / iOS via the pending-prompt broker).

    /// What to run against the disk after the wedged VM stops, before the
    /// relaunch builds the fresh VM. Consumed by `relaunchVM`.
    enum BootRemedy { case repairDisk, resetDisk }

    /// The running VM for a profile, or nil if it isn't running. The control
    /// plane (and any window-less caller) resolves a profile's VM through here.
    func sandbox(for id: Profile.ID) -> UbuntuSandboxVM? {
        runningSessions[id]?.sandbox
    }

    /// Register (or update) the running session for a profile. The registry
    /// is the strong owner that keeps the VM alive independent of any window.
    @discardableResult
    func registerSession(_ sandbox: UbuntuSandboxVM, profile: Profile) -> RunningSession {
        // Every running VM holds its workspace's lease (`launch` took it
        // already; a boot that didn't come through there takes it here).
        if !WorkspaceLease.acquire(profile.id, dir: store.profileDirectory(for: profile)),
           store.exists(profile) {
            FileHandle.standardError.write(Data(
                "[launch] '\(profile.name)' registered while the other Bromure process holds its lease\n".utf8))
        }
        // A stop asked for during the boot (it had no session to stop then):
        // honored now that there is one.
        if let action = bootsInFlight.takeStop(profile.id) {
            requestStopSession(profile.id, action: action)
        }
        if let existing = runningSessions[profile.id] {
            existing.sandbox = sandbox
            existing.profile = profile
            existing.bootProfile = profile   // a new boot
            return existing
        }
        let session = RunningSession(profileID: profile.id, profile: profile, sandbox: sandbox)
        runningSessions[profile.id] = session
        journalRunningWorkspacesSoon()
        // The boot created the home image an open editor may still think absent.
        NotificationCenter.default.post(name: .bromureWorkspaceStorageChanged, object: profile.id)
        updateStatusMenu()
        // Boot completes asynchronously after the launch path's initial render,
        // so refresh the picker now that the VM is actually running (Start →
        // Stop/Restart/Connect).
        refreshSidebar()
        return session
    }

    /// On disk, what this process has running (`RunningJournal`), so a start
    /// after a crash can offer it back. Written on the next main-queue turn:
    /// a Kubernetes node is marked as one (`kubeClusterID`) right after it
    /// registers, and those come back with their clusters, not from here.
    private func journalRunningWorkspacesSoon() {
        guard !journalWriteQueued else { return }
        journalWriteQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.journalWriteQueued = false
            guard !self.journalClosed else { return }
            RunningJournal.write(self.runningSessions.values
                .filter { $0.kubeClusterID == nil }
                .map { RunningJournal.Entry(profileID: $0.profileID, name: $0.profile.name) }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending })
        }
    }

    /// Drop the registry's strong reference to a profile's VM. The VM
    /// deallocates once any in-flight stop/suspend task also releases it
    /// (its `deinit` then detaches the vmnet switch port).
    func unregisterSession(_ id: Profile.ID) {
        // Its OAuth callback listeners go with it: a stopped VM must not keep
        // a sign-in's port (the next one couldn't bind it, and the browser's
        // redirect would be reset or relayed into a VM shutting down).
        if let dev = runningSessions[id]?.sandbox.socketDevice { stopLoopbackForwarders(of: dev) }
        GuestLivenessStore.shared.clear(id)
        runningSessions.removeValue(forKey: id)
        releaseLeaseIfIdle(id)
        journalRunningWorkspacesSoon()
        updateStatusMenu()
        // "Until the workspace stops" firewall rules end here.
        endUntilStopFirewallRules(for: id)
        // An open editor's Erase / Reset come back now it's stopped.
        NotificationCenter.default.post(name: .bromureWorkspaceStorageChanged, object: id)
    }
}
