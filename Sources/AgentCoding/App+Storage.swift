import ArgumentParser
import Cocoa
import Crypto
import Foundation
import IOKit
import SandboxEngine
import Sparkle
import SwiftUI
@preconcurrency import Virtualization

// A workspace's disks: checkpoints, rewind, reset.

extension ACAppDelegate {
    // MARK: - Profile actions

    /// Editor "Upgrade storage…" for a legacy (virtiofs-home) workspace.
    /// The actual migration runs through the launch-time dialog + migrate
    /// boot (which re-offers itself every launch), so this just points the
    /// user at the next launch.
    @MainActor
    func armHomeStorageUpgrade(_ profile: Profile) {
        let p = profiles.first(where: { $0.id == profile.id }) ?? profile
        guard p.homeModel == .virtiofs else { return }
        let alert = NSAlert()
        alert.messageText = NSLocalizedString("Home storage upgrade armed", comment: "")
        alert.informativeText = String(
            format: NSLocalizedString(
                "The next time “%@” launches, Bromure will offer to move its home folder onto a private ext4 disk image (with a one-time copy and a kept backup).",
                comment: ""),
            p.name)
        alert.alertStyle = .informational
        alert.addButton(withTitle: NSLocalizedString("OK", comment: ""))
        alert.runModal()
    }

    /// ⌥ on the machine menu: "Delete All Checkpoints…". Every checkpoint of
    /// the workspace, disk and home, kept or already retired, is unlinked
    /// whole, one after another, off the main thread: what cleared a server
    /// whose paced deletes kept stalling APFS. Each unlink can itself stall the
    /// disk for a while on a large, long-used image, so the alert says so.
    @MainActor
    func deleteAllCheckpoints(_ id: Profile.ID, from window: NSWindow?) {
        guard let p = profile(for: id), !ProfileStore.isPurgingCheckpoints(id) else { return }
        let files = store.allCheckpointFiles(for: p)
        let alert = NSAlert()
        guard !files.isEmpty else {
            alert.messageText = String(format: NSLocalizedString("“%@” has no checkpoints.", comment: "delete checkpoints"), p.name)
            alert.addButton(withTitle: NSLocalizedString("OK", comment: ""))
            present(alert, on: window) { _ in }
            return
        }
        alert.alertStyle = .warning
        alert.messageText = String(format: NSLocalizedString("Delete all %d checkpoints of “%@”?", comment: "delete checkpoints"),
                                   files.count, p.name)
        alert.informativeText = NSLocalizedString(
            "You won't be able to rewind its disk or home to an earlier point. The workspace itself isn't touched.\n\nEach checkpoint is deleted at once, not in small steps. On a large image used for a long time, one delete can keep the Mac's disk busy for a while: the app and the other machines may stall until it's done. Best with the machines shut down.",
            comment: "delete checkpoints")
        alert.addButton(withTitle: NSLocalizedString("Delete All", comment: "delete checkpoints"))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        alert.buttons.first?.hasDestructiveAction = true
        let go: (NSApplication.ModalResponse) -> Void = { [weak self] r in
            guard r == .alertFirstButtonReturn else { return }
            self?.purgeCheckpoints(p, files, window: window)
        }
        present(alert, on: window, go)
    }

    /// As a sheet when the window has none up (Rewind home, another alert),
    /// else app-modal: a second sheet on one window throws.
    @MainActor
    func present(_ alert: NSAlert, on window: NSWindow?,
                         _ done: @escaping (NSApplication.ModalResponse) -> Void) {
        if let window, window.attachedSheet == nil {
            alert.beginSheetModal(for: window, completionHandler: done)
        } else {
            done(alert.runModal())
        }
    }

    @MainActor
    private func purgeCheckpoints(_ p: Profile, _ files: [URL], window: NSWindow?) {
        let name = p.name
        let started = ProfileStore.purgeCheckpointsInBackground(files, of: p.id, name: name, why: "Delete All Checkpoints") { [weak self] result, _ in
            guard let self else { return }
            let done = NSAlert()
            done.messageText = result.failed.isEmpty
                ? String(format: NSLocalizedString("Deleted %d checkpoints of “%@”.", comment: "delete checkpoints"), result.deleted, name)
                : String(format: NSLocalizedString("Deleted %d checkpoints of “%@”; %d couldn't be deleted.", comment: "delete checkpoints"),
                         result.deleted, name, result.failed.count)
            if !result.failed.isEmpty {
                done.informativeText = result.failed.map(\.path).joined(separator: "\n")
            }
            done.addButton(withTitle: NSLocalizedString("OK", comment: ""))
            self.present(done, on: window) { _ in }
        }
        // A delete already under way (a home resize's): say so, don't vanish.
        if !started {
            let busy = NSAlert()
            busy.messageText = String(format: NSLocalizedString("“%@” is already deleting checkpoints.", comment: "delete checkpoints"), name)
            busy.informativeText = NSLocalizedString("Try again once it's done (the log says when).", comment: "delete checkpoints")
            busy.addButton(withTitle: NSLocalizedString("OK", comment: ""))
            present(busy, on: window) { _ in }
        }
    }

    /// A workspace's home rollback points, newest first — the sidebar's
    /// Rewind sheet.
    func homeCheckpoints(for id: Profile.ID) -> [HomeCheckpoint] {
        guard let p = profiles.first(where: { $0.id == id }) else { return [] }
        return store.listHomeCheckpoints(for: p)
            .map { HomeCheckpoint(id: $0.id, createdAt: $0.createdAt, allocatedBytes: $0.allocatedBytes) }
            .sorted { $0.createdAt > $1.createdAt }
    }

    /// Roll a workspace's home back to one of its checkpoints, the home as
    /// it is now checkpointed first. nil when done, else why not.
    func rewindHome(_ id: Profile.ID, to checkpointID: String) -> String? {
        guard let p = profiles.first(where: { $0.id == id }) else {
            return NSLocalizedString("Workspace not found.", comment: "rewind home")
        }
        guard p.homeModel == .ext4 else {
            return NSLocalizedString("This machine keeps its home on the Mac, not in an image — nothing to rewind.", comment: "rewind home")
        }
        guard !diskInUse(p.id) else {
            return NSLocalizedString("Shut the machine down first — its home can't be swapped while it's in use.", comment: "rewind home")
        }
        guard !ProfileStore.isPurgingCheckpoints(p.id) else {
            return NSLocalizedString("Its checkpoints are being deleted.", comment: "rewind home")
        }
        do {
            _ = try store.snapshotHomeImage(for: p, at: Date())
            try store.revertHomeImage(for: p, to: checkpointID)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Editor "Restore home…" for an ext4-home workspace: pick one of the
    /// per-boot home checkpoints and roll the home image back to it. The
    /// current home is checkpointed first, so the restore can itself be
    /// undone from the same menu.
    @MainActor
    func restoreHomeStorage(_ profile: Profile) {
        let p = profiles.first(where: { $0.id == profile.id }) ?? profile
        guard p.homeModel == .ext4 else { return }
        guard !diskInUse(p.id) else { return }   // row is disabled while running
        guard !ProfileStore.isPurgingCheckpoints(p.id) else { return }
        let checkpoints = store.listHomeCheckpoints(for: p)
        guard !checkpoints.isEmpty else {
            let alert = NSAlert()
            alert.messageText = NSLocalizedString("No home checkpoints yet", comment: "")
            alert.informativeText = NSLocalizedString(
                "A checkpoint of the home is taken on each successful boot of this workspace. Launch it once, and rollback points will appear here.",
                comment: "")
            alert.alertStyle = .informational
            alert.addButton(withTitle: NSLocalizedString("OK", comment: ""))
            alert.runModal()
            return
        }

        let alert = NSAlert()
        alert.messageText = String(
            format: NSLocalizedString("Restore “%@”’s home folder?", comment: ""), p.name)
        alert.informativeText = NSLocalizedString(
            "Pick a rollback point below — each one is the home as it was when that session started (the last few boots are kept, then one per day for a week, then one per week for a month). The current home is checkpointed first, so restoring can itself be undone.",
            comment: "")
        alert.alertStyle = .warning

        let relative = RelativeDateTimeFormatter()
        relative.unitsStyle = .abbreviated
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 280, height: 25))
        for cp in checkpoints {
            popup.addItem(withTitle: String(
                format: "%@  (%@)",
                cp.createdAt.formatted(date: .abbreviated, time: .shortened),
                relative.localizedString(for: cp.createdAt, relativeTo: Date())))
        }
        alert.accessoryView = popup

        alert.addButton(withTitle: NSLocalizedString("Restore", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        guard alert.runModal() == .alertFirstButtonReturn,
              checkpoints.indices.contains(popup.indexOfSelectedItem) else { return }
        let choice = checkpoints[popup.indexOfSelectedItem]
        // The modal ran the run loop: a boot may have started meanwhile.
        guard !diskInUse(p.id) else { showRunningRefusal(profile: p, what: "home folder"); return }
        guard !ProfileStore.isPurgingCheckpoints(p.id) else { return }   // the modal ran the run loop too

        do {
            // Safety net first: the pre-restore home becomes a checkpoint.
            _ = try store.snapshotHomeImage(for: p, at: Date())
            try store.revertHomeImage(for: p, to: choice.id)
            let done = NSAlert()
            done.messageText = NSLocalizedString("Home restored", comment: "")
            done.informativeText = String(
                format: NSLocalizedString(
                    "“%1$@” now has its home from %2$@. The next launch boots from it.",
                    comment: "workspace name, checkpoint date"),
                p.name, choice.createdAt.formatted(date: .abbreviated, time: .shortened))
            done.alertStyle = .informational
            done.addButton(withTitle: NSLocalizedString("OK", comment: ""))
            done.runModal()
        } catch {
            showError(error, message: "Couldn't restore the home checkpoint.")
        }
    }

    func resetProfile(_ profile: Profile) {
        if diskInUse(profile.id) {
            showRunningRefusal(profile: profile, what: "system disk")
            return
        }
        let alert = NSAlert()
        alert.messageText = "Reset “\(profile.name)” system disk to base?"
        alert.informativeText = """
        Wipes the per-profile read-write copy of the OS:
        • Anything you `sudo apt install`ed inside the VM
        • Modifications to /etc, /var, /usr, /opt
        • System-wide config edits

        Your home folder is untouched — projects, dotfiles, .ssh keys, \
        npm-global, .cargo, and shell history all survive.
        """
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Reset to base")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        // The modal ran the run loop: a boot may have started meanwhile.
        guard !diskInUse(profile.id) else { showRunningRefusal(profile: profile, what: "system disk"); return }

        do {
            try store.resetDisk(for: profile)
            emitDiskResetEvent(profile: profile, reason: "user_requested")
        } catch {
            showError(error, message: "Couldn't reset the disk.")
        }
    }

    /// Wipe the per-profile home directory. Inverse blast-radius from
    /// `resetProfile`: system layer survives, but everything personal
    /// the user accumulated under /home/ubuntu is gone.
    func resetHomeProfile(_ profile: Profile) {
        if diskInUse(profile.id) {
            showRunningRefusal(profile: profile, what: "home folder")
            return
        }
        let alert = NSAlert()
        alert.messageText = "Erase the home folder for “\(profile.name)”?"
        alert.informativeText = """
        Wipes everything under /home/ubuntu inside the VM:
        • Project clones and files anywhere in your home dir
        • Shell history and .bashrc.local customizations
        • npm-global, ~/.cargo, language-server caches
        • SSH keypair (regenerate from the Credentials pane)

        Bromure-managed files (.bashrc, kitty config, .gitconfig, \
        .git-credentials, gh / glab CLI configs) are rebuilt from your \
        profile settings on next launch. The system disk is untouched.
        """
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Erase Home")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        guard !diskInUse(profile.id) else { showRunningRefusal(profile: profile, what: "home folder"); return }

        do {
            try store.resetHome(for: profile)
            // The private SSH key lived only in profiles/<id>/home/.ssh.
            // It's gone now — clear the public key too so the editor's
            // Credentials pane doesn't keep claiming we have a keypair
            // on file. The user can regenerate from the same place.
            if profile.sshPublicKey != nil {
                var p = profile
                p.sshPublicKey = nil
                try? store.update(p)
                profiles = store.loadAll()
                refreshSidebar()
            }
        } catch {
            showError(error, message: "Couldn't erase the home folder.")
        }
    }
}
