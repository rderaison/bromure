import ArgumentParser
import Cocoa
import Crypto
import Foundation
import IOKit
import SandboxEngine
import Sparkle
import SwiftUI
@preconcurrency import Virtualization

// Stopping a workspace, and what follows a stop.

extension ACAppDelegate {
    // MARK: - Session lifetime (persistent-agent model)

    /// Tear down a profile's host-side session registrations — the MITM
    /// engine maps, ssh-agent keys, SSO refresh loop, and shell bridge. Moved
    /// out of `windowWillClose` (which now only *detaches*): these must outlive
    /// a mere detach and only drop when the VM actually stops.
    @MainActor
    private func cleanupSessionRegistrations(for profile: Profile) {
        // Best-effort key removal; `unregister` below kills this
        // workspace's whole agent process anyway, which is what actually
        // guarantees the keys are gone.
        for key in loadAgentKeys(for: profile) {
            removeKeyFromHostAgent(publicKey: key.publicKey, profileID: profile.id)
        }
        ssoRefreshTasks[profile.id]?.cancel()
        ssoRefreshTasks.removeValue(forKey: profile.id)
        mitmEngine?.clearSessionTrace(for: profile.id)
        mitmEngine?.unregister(profileID: profile.id)
        mitmEngine?.claudeSubscriptionStore.unregisterBogusKeys(for: profile.id)
        mitmEngine?.codexSubscriptionStore.unregisterBogusKeys(for: profile.id)
        mitmEngine?.grokSubscriptionStore.unregisterBogusKeys(for: profile.id)
        mitmEngine?.kimiSubscriptionStore.unregisterBogusKeys(for: profile.id)
        mitmEngine?.nousSubscriptionStore.unregisterBogusKeys(for: profile.id)
        shellBridges[profile.id]?.stop()
        shellBridges.removeValue(forKey: profile.id)
        BinaryIdentityService.shared.detach(profileID: profile.id, socketDevice: nil)
        KernelSentryService.shared.detach(profileID: profile.id, socketDevice: nil)
        GuestSandboxStatusStore.shared.reset(profileID: profile.id)
        OpenShellAdvisor.shared.reset(profileID: profile.id)
        AgentWatchdog.shared.reset(profileID: profile.id)
        agentSessionStore.clearShipWatches(profileID: profile.id)
        ShipWatchAwake.shared.refresh()
        UnmanagedCredentialGuard.shared.reset(profileID: profile.id)
        PolicySteering.shared.reset(profileID: profile.id)
        browserMCPBridges[profile.id]?.stop()
        browserMCPBridges.removeValue(forKey: profile.id)
        taskMCPBridges[profile.id]?.stop()
        taskMCPBridges.removeValue(forKey: profile.id)
        automationMCPBridges[profile.id]?.stop()
        automationMCPBridges.removeValue(forKey: profile.id)
        kubeMCPBridges[profile.id]?.stop()
        kubeMCPBridges.removeValue(forKey: profile.id)
        delegationMCPBridges[profile.id]?.stop()
        delegationMCPBridges.removeValue(forKey: profile.id)
        switchboardMCPBridges[profile.id]?.stop()
        switchboardMCPBridges.removeValue(forKey: profile.id)
        planEventBridges[profile.id]?.stop()
        planEventBridges.removeValue(forKey: profile.id)
        planStreamHub.removeSessions(profileID: profile.id)
        unifiedWindow?.teardownBrowser(for: profile.id)
        // Drop this workspace's local models from the engine's union, unloading
        // any no longer wanted by an open workspace (stops the engine if none
        // remain). The engine keeps serving the others.
        Task { await InferenceService.shared.clearWorkspace(profile.id) }
        InferenceRepairProxy.shared.clearActiveModel(profile.id)
        InferenceRepairProxy.shared.setExternalEngine(profile.id, nil)
    }

    /// Whether `stopped` stopping ends the workspace's session: it is the
    /// session's sandbox, or no session has one yet (a boot still on its
    /// way). Pure.
    /// A one-shot a sandbox reported (a reboot intent, a URL, a status, an
    /// error) is for the workspace's session only while that session still
    /// runs on it. A poll a relaunch stopped still applies what it had taken
    /// from the outbox, and these callbacks are keyed by the workspace:
    /// without this, the old guest's events reached the replacement
    /// (CWE-367). No session registered (a relaunch between unregistering
    /// the old and registering the new) is nobody's either, unlike a stop's
    /// (`stopEndsSession`): a sandbox's callbacks are wired just before it
    /// registers, with no wait between, so its own events always find it.
    nonisolated static func eventIsForCurrent(_ sandbox: AnyObject?, current: AnyObject?) -> Bool {
        guard let sandbox, let current else { return false }
        return sandbox === current
    }

    nonisolated static func stopEndsSession(of stopped: AnyObject?, current: AnyObject?) -> Bool {
        guard let current else { return true }
        return stopped === current
    }

    /// The VM for `profileID` stopped (guest poweroff, crash, or the tail of an
    /// explicit stop). Idempotent: runs per-session teardown once, drops the
    /// registry entry, and closes any attached window.
    @MainActor
    /// A launch that gave up before booting -- a stop asked while it waited
    /// (Kimi provisioning, a boot remedy), a remote or local prompt
    /// cancelled or skipped: a `vm run --rm` workspace that isn't running is
    /// over, and goes as its stop would have taken it. (A reboot keeps it
    /// through its teardown -- `rebootingProfiles` -- so it can boot again;
    /// abandoned, nothing else would ever delete it.)
    /// A workspace the other process deleted (`ProfileStore.ProfileGone`):
    /// drop the stale row instead of acting on it.
    func forgetDeletedProfile(_ profile: Profile, unattended: Bool) {
        ephemeralProfiles.remove(profile.id)
        rebootingProfiles.remove(profile.id)
        if unattended {
            refuseUnattendedLaunch(profile, ProfileStore.ProfileGone(name: profile.name).localizedDescription)
        }
        profiles = store.loadAll()
        refreshSidebar()
    }

    func dropAbandonedEphemeral(_ id: Profile.ID) {
        // Not while a boot holds the disk (begun, not registered yet): that
        // boot is the workspace's, and its stop deletes it.
        guard runningSessions[id] == nil, !diskInUse(id), !rebootingProfiles.contains(id),
              let p = profiles.first(where: { $0.id == id }), takeEphemeral(p) else { return }
        try? store.delete(p)
        profiles = store.loadAll()
        refreshSidebar()
    }

    /// `p` is a `vm run --rm` workspace (marked on disk, or in memory when
    /// the marker couldn't be written): its stop deletes it. Memory saver
    /// leaves it alone.
    func isEphemeralWorkspace(_ p: Profile) -> Bool {
        ephemeralProfiles.contains(p.id) || store.isEphemeral(p)
    }

    /// `p` is a `vm run --rm` workspace this process may delete: its
    /// on-disk mark is ours, or its owner is gone -- never a live other
    /// process's (the login agent's or the GUI's: it may be running it).
    /// Forgets the in-memory mark (which alone still counts if the marker
    /// couldn't be written: then nobody else has one either).
    private func takeEphemeral(_ p: Profile) -> Bool {
        let inMemory = ephemeralProfiles.remove(p.id) != nil
        return store.isEphemeral(p) ? store.mayTakeEphemeral(p) : inMemory
    }

    /// Delete the `vm run --rm` workspaces that are over: at a quit or a
    /// caught signal (`atLaunch` false; a reboot's relaunch can't finish
    /// then), the ones THIS process owns that aren't running and whose disk
    /// no boot of its holds; at launch, the ones whose owning process is
    /// gone (it quit uncleanly or crashed: their VM died with it). Another
    /// live process's -- the login agent's, the GUI's -- are never touched:
    /// running sessions and disk holds are per process. A running one's
    /// stop deletes it; a boot under way is left to the next launch's sweep.
    func sweepStoppedEphemeral(atLaunch: Bool = false) {
        var deleted = false
        for p in profiles where runningSessions[p.id] == nil && !diskInUse(p.id)
            && store.ephemeralSweepable(p, mine: !atLaunch) {
            ephemeralProfiles.remove(p.id)
            rebootingProfiles.remove(p.id)
            try? store.delete(p)
            deleted = true
        }
        if deleted { profiles = store.loadAll() }
    }

    func handleSessionStopped(profileID: Profile.ID) {
        guard let session = runningSessions[profileID] else { return }   // already handled
        // A quarantine ends with its session.
        WorkspaceQuarantine.shared.set(false, for: profileID)
        // The boot-failure cycle (if any) dies with the session. A queued
        // remedy only survives on the reboot-relaunch path, which never
        // reaches here.
        activeBootFailures.removeValue(forKey: profileID)
        pendingBootRemedies.removeValue(forKey: profileID)
        cleanupSessionRegistrations(for: session.profile)
        unregisterSession(profileID)
        if let win = profileWindows[profileID] {
            win.sandbox = nil
            profileWindows.removeValue(forKey: profileID)
            unregisterPane(profileID, ifMatches: win.pane)
            win.orderOut(nil)
        }
        // Drop the pane regardless of host (unified-window teardown removes its
        // own view in `removePane`, wired in the unified-window phase).
        unifiedWindow?.removePane(profileID)
        unregisterPane(profileID)
        // `vm run --rm`: delete the ephemeral profile + its disk now it stopped
        // -- not when it is only rebooting (it stays ephemeral).
        if !rebootingProfiles.contains(profileID),
           let p = profiles.first(where: { $0.id == profileID }), takeEphemeral(p) {
            try? store.delete(p)
            profiles = store.loadAll()
        }
        refreshSidebar()
        updateStatusMenu()
        updateActivationPolicy()
    }

    /// Explicitly stop a running session's VM (honoring `action`), then tear it
    /// down. This is the *only* path that powers a VM off — window close is a
    /// detach. Invoked by `vm kill`, the ⌘Q drain, the status-item, and the
    /// guest "all shells exited" signal.
    /// Returns why a suspend was refused (the VM is still running), else nil.
    @MainActor @discardableResult
    func stopSession(_ profileID: Profile.ID, action: Profile.CloseAction) async -> String? {
        // Still booting: no session yet, so nothing to stop — and the VM that
        // registers after would stay up. Stopped when it registers instead.
        if runningSessions[profileID] == nil, bootsInFlight.deferStop(profileID, action: action) {
            return nil
        }
        guard let session = runningSessions[profileID], !session.stopping,
              let vm = session.sandbox.vm else { return nil }
        let sandbox = session.sandbox
        let name = session.profile.name
        // `.ask` and `.background` both collapse to `.suspend` — a programmatic
        // stop isn't the moment for a modal, and "background" can't survive the
        // agent exiting, so suspend keeps state and the user decides next launch.
        var resolved: Profile.CloseAction = (action == .ask || action == .background) ? .suspend : action
        // A boot that just migrated its home ran with the one-time dual-attach
        // config (virtiofs + image); the next launch is image-only and could
        // never restore that snapshot. Shut down cleanly instead of writing a
        // doomed vm.state.
        if session.homeJustMigrated && resolved == .suspend { resolved = .shutdown }
        // The RAM snapshot needs room: below the 1 GB free-space floor a
        // suspend is refused before anything is touched. The VM keeps running
        // and the user is told why. On quit it can't keep running: it shuts
        // down cleanly instead (no state is saved, the disk stays consistent).
        if resolved == .suspend,
           let stateDir = sandbox.sessionDisk?.savedStateURL.deletingLastPathComponent() {
            do { try EphemeralDisk.checkDiskSpace(at: stateDir.path) }
            catch {
                if quitPhase == .draining {
                    AppLog.stamp("'\(name)': \(error.localizedDescription) — shutting down instead of suspending")
                    resolved = .shutdown
                } else {
                    reportSuspendRefused(name: name, error.localizedDescription)
                    return error.localizedDescription
                }
            }
        }
        session.stopping = true
        func shutDown() async {
            sandbox.sessionDisk?.clearSavedState()
            do { try vm.requestStop() }
            catch {
                await Self.forceStop(vm)
                return
            }
            // A cluster node or a registry (containerd, etcd, Longhorn)
            // takes longer to power off than a workspace; cutting it at 15 s
            // left its filesystem dirty for the next boot.
            let grace: TimeInterval = session.kubeClusterID != nil ? 60 : 15
            let deadline = Date().addingTimeInterval(grace)
            while vm.state == .running && Date() < deadline {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            if vm.state == .running {
                FileHandle.standardError.write(Data(
                    "[ac] '\(name)' didn't poweroff in \(Int(grace))s — forcing stop\n".utf8))
                await Self.forceStop(vm)
            }
        }
        switch resolved {
        case .suspend:
            sandbox.sessionDisk?.saveTabs(currentTabsSnapshot(for: profileID))
            // A saved state that can't be restored is a power cut to the
            // guest's disk: what it wrote last goes to it first.
            _ = await QuitDeadline.run(seconds: 5, label: "sync '\(name)'", timeoutValue: false) { @MainActor in
                (try? await self.guestExec(profileID: profileID, command: "sync", timeout: 5)) != nil
            }
            // Bound the suspend. vm.pause()/saveMachineStateTo can hang against a
            // wedged or CPU-pegged guest (e.g. a runaway autorepeat loop), which
            // would strand quit in `.terminateLater` forever — the dialog is
            // answered but the app never exits. Race the suspend against a
            // deadline and force-stop if it doesn't land, exactly like the
            // .shutdown watchdog below. 20s comfortably covers a legit multi-GB
            // RAM save on SSD while still guaranteeing quit terminates.
            // QuitDeadline, not a task-group race: the group would await the
            // hung suspend child anyway, so the "watchdog" never fired (QH-1).
            let outcome = await QuitDeadline.run(
                seconds: 20, label: "suspend '\(name)'", timeoutValue: SuspendOutcome.failed
            ) { @MainActor in
                do { try await sandbox.suspend(); return SuspendOutcome.saved }
                catch let error as SandboxError {
                    if case .diskFull = error { return .diskFull(error.localizedDescription) }
                    return .failed
                }
                catch { return .failed }
            }
            switch outcome {
            case .saved:
                FileHandle.standardError.write(Data("[ac] suspended '\(name)'\n".utf8))
            case .diskFull(let why):
                // The snapshot ran out of room partway (it passed the floor,
                // the guest's memory didn't fit). suspend() dropped the partial
                // file and left the VM paused; it is resumed here, within the
                // deadline, so no abandoned resume can land after a forced
                // stop. Then, as for a refusal up front: keep it running and
                // say why, or on quit shut it down cleanly.
                let running = await QuitDeadline.run(
                    seconds: 10, label: "resume '\(name)'", timeoutValue: false
                ) { @MainActor in await sandbox.resumeAfterFailedSuspend() }
                if running && quitPhase != .draining {
                    sandbox.restartOutboxPollAfterFailedSuspend()
                    session.stopping = false
                    reportSuspendRefused(name: name, why)
                    return why
                }
                if running {
                    AppLog.stamp("'\(name)': \(why) — shutting down instead of suspending")
                    await shutDown()
                } else {
                    FileHandle.standardError.write(Data(
                        "[ac] suspend '\(name)' failed (\(why)) and the VM didn't resume — forcing stop\n".utf8))
                    sandbox.sessionDisk?.clearSavedState()
                    await Self.forceStop(vm)
                }
            case .failed:
                FileHandle.standardError.write(Data(
                    "[ac] suspend '\(name)' failed or timed out — forcing stop\n".utf8))
                sandbox.sessionDisk?.clearSavedState()
                await Self.forceStop(vm)
            }
        case .shutdown:
            await shutDown()
        case .ask, .background:
            break   // unreachable: both collapse to .suspend above
        }
        // A suspended/off VM can't serve its ports; tear down any Cloudflare
        // exposures pointing at it (the SSH front door tunnel is unaffected).
        // Only now, with the VM stopped: a suspend that fails for lack of disk
        // space returns above with the VM running again, and its tunnels must
        // still be up. Re-exposing them later would mint new quick-tunnel
        // URLs and break the published ones.
        CloudflareTunnelSupervisor.shared.unexposeAll(prefix: "ws:\(profileID.uuidString):")
        // A clean guest poweroff fires onStopped → handleSessionStopped, but
        // suspend and a forced vm.stop() do NOT — so finish teardown here too.
        // Idempotent: a no-op if onStopped already ran.
        handleSessionStopped(profileID: profileID)
        return nil
    }

    /// How a bounded suspend ended: the disk-full case is told apart, because
    /// the VM is left running then rather than force-stopped.
    private enum SuspendOutcome: Sendable {
        case saved
        case diskFull(String)
        case failed
    }

    /// A suspend refused for lack of disk space: the VM is still running. Logged,
    /// and shown once the stop path has returned (a modal inside it would hold
    /// whoever awaits the stop). `showError` logs instead of alerting where no
    /// one here could dismiss it.
    @MainActor
    private func reportSuspendRefused(name: String, _ why: String) {
        AppLog.stamp("'\(name)': suspend refused — \(why) The VM keeps running.")
        let detail = why + " " + NSLocalizedString(
            "The workspace is still running.", comment: "Suspend refused: the VM was left running")
        Task { @MainActor in
            self.showError(SuspendRefused(detail: detail), message: String(format: NSLocalizedString(
                "Couldn't suspend “%@”: the disk is almost full.", comment: "Suspend refused for lack of disk space"),
                name))
        }
    }

    private struct SuspendRefused: LocalizedError {
        let detail: String
        var errorDescription: String? { detail }
    }

    /// Fire-and-forget `stopSession` for non-async callers (the guest
    /// "all shells exited" path, status item, CLI control plane).
    @MainActor
    func requestStopSession(_ profileID: Profile.ID, action: Profile.CloseAction) {
        Task { @MainActor in await self.stopSession(profileID, action: action) }
    }

    /// Rebuild a fresh VM after a guest-initiated reboot. Idempotent: the two
    /// stop signals that can arrive (our own `vm.stop` completion and, if VZ
    /// surfaces it, `guestDidStop`) both call this, but it consumes the reboot
    /// flag so the relaunch happens exactly once.
    @MainActor
    func relaunchAfterGuestReboot(_ profileID: Profile.ID) {
        let paneReboot = pane(for: profileID)?.rebootRequested ?? false
        let sessionReboot = runningSessions[profileID]?.rebootRequested ?? false
        guard paneReboot || sessionReboot else { return }   // already handled
        runningSessions[profileID]?.rebootRequested = false
        if let pane = pane(for: profileID) {
            pane.rebootRequested = false
            relaunchVM(in: pane)
        } else {
            // Detached (window-less, e.g. a remote/TUI session): clean teardown +
            // fresh window-less boot. Take the queued remedy BEFORE the
            // teardown — handleSessionStopped clears the remedy queue.
            let profile = currentProfile(profileID) ?? runningSessions[profileID]?.profile
            let remedy = pendingBootRemedies.removeValue(forKey: profileID)
            rebootingProfiles.insert(profileID)
            pinLease(profileID)   // kept from this stop to the next boot
            handleSessionStopped(profileID: profileID)
            rebootingProfiles.remove(profileID)
            if let profile {
                if let remedy {
                    // In use while the remedy works on the disk; handed to
                    // launch's own mark (it refuses while one is set).
                    Task { @MainActor in
                        // Held while the remedy works on the disk; a stop
                        // asked meanwhile leaves the workspace off.
                        let stop = await self.whileHoldingDisk(profileID) {
                            await self.executeBootRemedy(remedy, profile: profile, pane: nil)
                        }
                        if stop != nil { self.unpinLease(profileID) }   // left off: no boot follows
                        guard stop == nil else { self.dropAbandonedEphemeral(profileID); return }
                        self.launch(profile, detached: true)
                    }
                } else {
                    launch(profile, detached: true)
                }
            } else {
                unpinLease(profileID)
            }
        }
    }
}
