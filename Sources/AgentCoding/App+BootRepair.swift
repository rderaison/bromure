import ArgumentParser
import Cocoa
import Crypto
import Foundation
import IOKit
import SandboxEngine
import Sparkle
import SwiftUI
@preconcurrency import Virtualization

// A boot stopped by disk errors.

extension ACAppDelegate {
    // MARK: - Boot filesystem-failure handling

    /// The serial console showed the boot dying on filesystem errors (see
    /// UbuntuSandboxVM.onBootFilesystemFailure). Surface it on the pane's boot
    /// overlay AND to any connected remote client (fat client / iPhone / iPad)
    /// via the pending-prompt broker, then run whichever remedy is chosen.
    @MainActor
    func handleBootFilesystemFailure(profileID pid: Profile.ID, detail: String) {
        guard let session = runningSessions[pid] else { return }
        guard activeBootFailures[pid] == nil else { return }   // one cycle per boot
        let profile = session.profile
        activeBootFailures[pid] = detail
        FileHandle.standardError.write(Data(
            "[ac] boot filesystem failure on '\(profile.name)': \(detail)\n".utf8))
        pane(for: pid)?.showFilesystemFailure(detail: detail)

        // Remote surfacing: keep offering the remedy while the workspace stays
        // wedged, so a client that connects minutes later still gets the
        // prompt. iOS collapses prompts to two buttons, so the choice is
        // two-step: repair first; reset only once a repair was already tried.
        Task { @MainActor [weak self] in
            while true {
                // Cycle over: session gone, roster arrived (onTabList clears
                // the failure), or a remedy is already queued.
                guard let self, self.runningSessions[pid] != nil,
                      self.activeBootFailures[pid] != nil,
                      self.pendingBootRemedies[pid] == nil else { return }
                guard PendingPromptBroker.hasLiveListener() else {
                    try? await Task.sleep(for: .seconds(3))
                    continue
                }
                let escalate = self.bootRepairAttempted.contains(pid)
                let title = "“\(profile.name)” can't boot — disk error"
                let message = escalate
                    ? "The filesystem is still failing after a repair.\n\n\(detail)\n\n"
                      + "Reset re-clones the OS from the base image. Anything installed "
                      + "with apt and changes under /etc are lost; the home folder "
                      + "(projects, dotfiles, keys) survives."
                    : "The system disk failed its boot-time filesystem check and the "
                      + "boot cannot continue.\n\n\(detail)\n\n"
                      + "Repair replays the disk's journal on the Mac and boots again. "
                      + "Nothing is deleted."
                let buttons = escalate ? ["Reset System Disk", "Not Now"]
                                       : ["Repair Disk", "Not Now"]
                // fallback -1 distinguishes timeout/disconnect (keep offering)
                // from a real "Not Now" tap (stop nagging this boot).
                let choice = await PendingPromptBroker.shared.askAsync(
                    profileID: pid, title: title, message: message,
                    buttons: buttons, fallback: -1, timeout: 600)
                guard self.runningSessions[pid] != nil,
                      self.activeBootFailures[pid] != nil,
                      self.pendingBootRemedies[pid] == nil else { return }
                switch choice {
                case 0: self.performBootRemedy(pid, escalate ? .resetDisk : .repairDisk)
                        return
                case 1: return                       // explicit "Not Now"
                default: continue                    // timeout / client went away
                }
            }
        }
    }

    /// Boot-overlay "Repair Disk" (also the remote prompt's repair choice).
    @MainActor
    func repairSystemDiskAction(_ pid: Profile.ID) {
        performBootRemedy(pid, .repairDisk)
    }

    /// Boot-overlay "Reset System Disk…": confirm (it discards the OS layer),
    /// then run the reset remedy. Remote prompts confirm via their own alert.
    @MainActor
    func resetSystemDiskAfterBootFailure(_ pid: Profile.ID) {
        guard let profile = runningSessions[pid]?.profile else { return }
        let alert = NSAlert()
        alert.messageText = "Reset “\(profile.name)” system disk to base?"
        alert.informativeText = """
        Wipes the per-profile read-write copy of the OS:
        • Anything you `sudo apt install`ed inside the VM
        • Modifications to /etc, /var, /usr, /opt

        Your home folder is untouched — projects, dotfiles, .ssh keys, \
        npm-global, .cargo, and shell history all survive.
        """
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Reset to base")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        performBootRemedy(pid, .resetDisk)
    }

    /// Stop the wedged VM and queue `remedy` to run before the relaunch.
    /// Rides the guest-reboot relaunch path (rebootRequested), which keeps the
    /// pane alive with the boot overlay showing through stop → remedy → boot.
    @MainActor
    private func performBootRemedy(_ pid: Profile.ID, _ remedy: BootRemedy) {
        guard let session = runningSessions[pid], !session.stopping,
              pendingBootRemedies[pid] == nil else { return }
        pendingBootRemedies[pid] = remedy
        if remedy == .repairDisk { bootRepairAttempted.insert(pid) }
        pane(for: pid)?.showBootRemedyProgress(
            remedy == .repairDisk ? "REPAIRING FILE SYSTEM" : "RESETTING SYSTEM DISK")
        // The emergency shell can't answer an ACPI power button reliably;
        // never suspend it (a RAM snapshot of a wedged boot is worthless).
        session.rebootRequested = true
        pane(for: pid)?.rebootRequested = true
        session.sandbox.sessionDisk?.clearSavedState()
        guard let vm = session.sandbox.vm else { return }
        Task { @MainActor in
            try? vm.requestStop()
            let deadline = Date().addingTimeInterval(5)
            while vm.state == .running && Date() < deadline {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            if vm.state == .running { await Self.forceStop(vm) }
            // onStopped → relaunchAfterGuestReboot → relaunchVM consumes the
            // pending remedy before building the fresh VM.
        }
    }

    /// Run the queued remedy against the (now stopped) VM's disk. Called from
    /// the relaunch paths with the pane still up, before the fresh VM builds.
    @MainActor
    func executeBootRemedy(_ remedy: BootRemedy, profile: Profile, pane: SessionPane?) async {
        activeBootFailures.removeValue(forKey: profile.id)
        switch remedy {
        case .resetDisk:
            do {
                try store.resetDisk(for: profile)
                bootRepairAttempted.remove(profile.id)
                emitDiskResetEvent(profile: profile, reason: "boot_fsck_failure")
                FileHandle.standardError.write(Data(
                    "[ac] system disk of '\(profile.name)' reset to base after boot failure\n".utf8))
            } catch {
                FileHandle.standardError.write(Data(
                    "[ac] disk reset for '\(profile.name)' failed: \(error)\n".utf8))
            }
        case .repairDisk:
            pane?.showBootRemedyProgress("REPAIRING FILE SYSTEM")
            let diskPath = store.diskURL(for: profile).path
            let result = await Task.detached(priority: .userInitiated) {
                try? Ext4Fsck.check(imagePath: diskPath, autoFix: true)
            }.value
            // A repaired or already-clean disk clears the escalation flag —
            // if the NEXT boot fails again anyway, that's when reset is
            // offered. status 4 (errors beyond the journal) keeps it set so
            // the escalation happens immediately.
            if let result {
                FileHandle.standardError.write(Data(
                    "[ac] native fsck on '\(profile.name)': \(result.summary)\n\(result.output)\n".utf8))
            } else {
                FileHandle.standardError.write(Data(
                    "[ac] native fsck on '\(profile.name)' could not open the disk\n".utf8))
            }
            // The RAM snapshot (invalid after any disk mutation) was already
            // dropped by performBootRemedy before the VM stopped.
        }
    }
}
