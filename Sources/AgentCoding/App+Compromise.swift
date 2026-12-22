import ArgumentParser
import Cocoa
import Crypto
import Foundation
import IOKit
import SandboxEngine
import Sparkle
import SwiftUI
@preconcurrency import Virtualization

// When a workspace may be compromised.

extension ACAppDelegate {
    /// Title + body for the compromise-wipe prompt, shared by the local
    /// NSAlert and the fat-client (broker) rendering.
    private static func compromisePromptParts(profile: Profile) -> (title: String, info: String) {
        let title = String(
            format: NSLocalizedString("⛔ “%@” is marked as compromised", comment: ""),
            profile.name)
        var info = NSLocalizedString(
            "Bromure refused to boot this VM because the proxy detected an outbound credential leak in a previous session.",
            comment: "")
        info += "\n\n"
        info += NSLocalizedString(
            "To continue, the VM disk image and the persistent home folder must be wiped. Your tokens, ssh keys, and workspace settings are preserved.",
            comment: "")
        // Surface the shared-folder warning. Listing the paths
        // explicitly is cheap and makes "where do I look?" obvious.
        let shares = profile.folderPaths
        if !shares.isEmpty {
            info += "\n\n"
            info += NSLocalizedString(
                "WARNING: shared folders are NOT wiped. Compromised packages or files may still be present in:",
                comment: "")
            info += "\n"
            for path in shares {
                info += "  • \(path)\n"
            }
            info += NSLocalizedString(
                "Inspect those folders before launching anything that re-uses them.",
                comment: "")
        }
        return (title, info)
    }

    /// The wipe a confirmed compromise prompt performs (disk + home, keep
    /// tokens/settings), plus the bookkeeping that goes with it. The mark is
    /// looked at again: the question was up a while, and a clear (the
    /// sidebar, another window, a fat client) may have answered it the other
    /// way meanwhile -- that disk is the user's to keep. `.failed`: some of
    /// it couldn't be erased, so it stays marked.
    @MainActor func wipeCompromised(profile: Profile) -> CompromiseWipeStep {
        let session = SessionDisk(
            profile: profile, store: store,
            baseDiskURL: imageManager.baseDiskURL)
        switch Self.compromiseStep(.wipe, marked: session.isCompromised,
                                   last: session.lastCompromiseResolution) {
        case .already: return .alreadyWiped
        case .undone: return .markCleared
        case .perform: break
        }
        if diskInUse(profile.id) { return .diskInUse }
        do {
            try session.wipeForCompromise()
        } catch let e as SessionDisk.WipeIncomplete {
            FileHandle.standardError.write(Data("[compromise] wipe of \(profile.name) left \(e.left.map(\.path)) -- still marked\n".utf8))
            refreshSidebar()
            return .failed(e.left.map(\.lastPathComponent))
        } catch {
            refreshSidebar()
            return .failed([])
        }
        emitDiskResetEvent(profile: profile, reason: "compromised")
        // Re-render so the badge disappears immediately. (`launch`
        // continues right after this, but the picker behind the
        // session window will reflect the change once focus returns.)
        refreshSidebar()
        return .wiped
    }

    /// Why a wipe that ran left the workspace marked.
    static func wipeFailedMessage(_ left: [String]) -> String {
        String(format: NSLocalizedString("Some of its files couldn't be erased (%@), so it's still marked compromised. Shut it down and try again.",
                                         comment: "compromise wipe failed"),
               left.isEmpty ? "?" : left.joined(separator: ", "))
    }

    /// What a wipe or a clear does about the mark it was asked to resolve.
    enum CompromiseStep: Equatable {
        /// Still marked: do it.
        case perform
        /// Gone the way asked (wiped since the mark, or cleared): nothing to do.
        case already
        /// Gone the other way (or nobody knows how): the asked one didn't happen.
        case undone
    }

    /// The mark is checked when the answer comes, not when the question was put.
    static func compromiseStep(_ action: CompromiseRemedy, marked: Bool,
                               last: CompromiseRemedy?) -> CompromiseStep {
        if marked { return .perform }
        if last == action { return .already }
        // Unmarked with no record: a clear has nothing left to do; a wipe
        // can't say the disk was erased.
        return action == .clear && last == nil ? .already : .undone
    }

    /// How `wipeCompromised` ended.
    enum CompromiseWipeStep: Equatable {
        case wiped
        /// Another wipe got there first: the disk is erased all the same.
        case alreadyWiped
        /// Cleared as a false alarm while the question was up: kept as is.
        case markCleared
        /// A boot has the disk open: nothing was wiped.
        case diskInUse
        /// Wiped, but these (file names) couldn't be erased: still marked.
        case failed([String])
    }

    /// The sidebar's "Wipe and Restore…" / "Clear Compromised Mark…" on a
    /// workspace marked compromised. nil when done, else why not. A wipe
    /// needs the disk closed; clearing keeps the disk as it is. Two of them
    /// (two windows, a fat client) can be confirmed at once: the second one
    /// hears what the first did, never a success for what it didn't do.
    @MainActor func resolveCompromise(_ profile: Profile, _ action: CompromiseRemedy) -> String? {
        switch action {
        case .wipe:
            switch wipeCompromised(profile: profile) {
            case .wiped, .alreadyWiped: break
            case .diskInUse:
                return NSLocalizedString("Shut the workspace down first: its disk is in use.",
                                         comment: "compromised workspace")
            case .markCleared:
                return NSLocalizedString("Its compromised mark was cleared meanwhile, so nothing was wiped: it starts on its current disk.",
                                         comment: "compromised workspace")
            case .failed(let left):
                return Self.wipeFailedMessage(left)
            }
        case .clear:
            let session = SessionDisk(profile: profile, store: store, baseDiskURL: imageManager.baseDiskURL)
            switch Self.compromiseStep(.clear, marked: session.isCompromised,
                                       last: session.lastCompromiseResolution) {
            case .already: return nil
            case .undone:
                return NSLocalizedString("It was already wiped: its disk and home were erased, and it boots fresh next time.",
                                         comment: "compromised workspace")
            case .perform: break
            }
            session.clearCompromisedAsFalseAlarm()
            // A "Wipe and Launch" still up for it is answered now.
            compromiseQuestionDismissers.removeValue(forKey: profile.id)?()
            FileHandle.standardError.write(Data("[compromise] mark cleared on \(profile.name) (\(profile.id)) by the user\n".utf8))
            BACEventEmitter.shared.emitDetached(profileID: profile.id, eventType: "vm.compromise_cleared",
                                                eventData: ["reason": .string("false alarm")])
            refreshSidebar()
        }
        return nil
    }

    /// The confirmation for `resolveCompromise`, on this Mac.
    static func compromiseActionParts(_ action: CompromiseRemedy, name: String) -> (title: String, message: String, button: String) {
        switch action {
        case .wipe:
            return (String(format: NSLocalizedString("Wipe “%@”?", comment: "compromised workspace"), name),
                    NSLocalizedString("Its system disk, home, and saved state are erased; its settings and credentials stay, and so do the project folders it mounts. It's no longer marked compromised and boots fresh next time.", comment: "compromised workspace"),
                    NSLocalizedString("Wipe", comment: "compromised workspace"))
        case .clear:
            return (String(format: NSLocalizedString("Clear the compromised mark on “%@”?", comment: "compromised workspace"), name),
                    NSLocalizedString("Only if it was a false alarm: the workspace starts on its current disk and home, without the wipe, as if nothing had happened. The leak itself was blocked either way; the Security Timeline keeps the event.", comment: "compromised workspace"),
                    NSLocalizedString("Clear Mark", comment: "compromised workspace"))
        }
    }

    func sidebarCompromise(_ id: Profile.ID, _ action: CompromiseRemedy) {
        guard let p = profiles.first(where: { $0.id == id }) else { return }
        let (title, message, button) = Self.compromiseActionParts(action, name: p.name)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        alert.buttons.first?.hasDestructiveAction = true
        alert.buttons.first?.keyEquivalent = ""   // an explicit click, never Return
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        if let why = resolveCompromise(p, action) {
            let fail = NSAlert()
            fail.messageText = String(format: action == .wipe
                    ? NSLocalizedString("Couldn't wipe “%@”", comment: "compromised workspace")
                    : NSLocalizedString("Couldn't clear the mark on “%@”", comment: "compromised workspace"), p.name)
            fail.informativeText = why
            fail.runModal()
        }
    }

    /// POST /profiles/{id}/compromised {"action": "wipe" | "clear"}: a fat
    /// client's "Wipe and Restore…" / "Clear Compromised Mark…" (it asked).
    @MainActor func automationCompromise(_ key: String, _ action: String) -> [String: Any] {
        guard let a = CompromiseRemedy(rawValue: action) else { return ["ok": false, "error": "action must be wipe or clear"] }
        guard let p = profiles.first(where: { $0.id.uuidString == key || $0.name == key }) else {
            return ["ok": false, "error": "workspace not found"]
        }
        if let why = resolveCompromise(p, a) { return ["ok": false, "error": why] }
        return ["ok": true]
    }

    /// How a compromise-wipe question ended.
    enum CompromiseWipe: Equatable {
        case cancelled
        case wiped
        /// "Wipe and Launch", but a boot began while the question was up and
        /// has the disk open: nothing was wiped, and the user is told so.
        case diskInUse
        /// Wiped, but these (file names) couldn't be erased: still marked,
        /// and nothing boots.
        case failed([String])
        /// The mark was cleared as a false alarm while the question was up
        /// (which takes it down): nothing was wiped, nothing boots.
        case markCleared
    }

    static func compromiseWipe(confirmed: Bool, wiped: () -> CompromiseWipeStep) -> CompromiseWipe {
        guard confirmed else { return .cancelled }
        switch wiped() {
        case .wiped, .alreadyWiped: return .wiped
        case .diskInUse: return .diskInUse
        case .markCleared: return .markCleared
        case .failed(let left): return .failed(left)
        }
    }

    static func markClearedParts(_ name: String) -> (title: String, message: String) {
        (String(format: NSLocalizedString("“%@” wasn't wiped", comment: "compromise wipe skipped"), name),
         NSLocalizedString(
            "Its compromised mark was cleared as a false alarm while the question was up, so nothing was wiped and it didn't start. Start it again to boot it on its current disk.",
            comment: "compromise wipe skipped"))
    }

    func showMarkCleared(_ profile: Profile) {
        let (title, message) = Self.markClearedParts(profile.name)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: NSLocalizedString("OK", comment: ""))
        alert.runModal()
    }

    static func wipeSkippedParts(_ name: String) -> (title: String, message: String) {
        (String(format: NSLocalizedString("“%@” wasn't wiped", comment: "compromise wipe skipped"), name),
         NSLocalizedString(
            "It started on its current disk while the question was up (an automation launched it), so nothing was wiped and it's still marked compromised. Shut it down and start it again to wipe it.",
            comment: "compromise wipe skipped"))
    }

    func showWipeSkipped(_ profile: Profile) {
        let (title, message) = Self.wipeSkippedParts(profile.name)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: NSLocalizedString("OK", comment: ""))
        alert.runModal()
    }

    func confirmWipeAndProceed(profile: Profile) -> CompromiseWipe {
        let (title, info) = Self.compromisePromptParts(profile: profile)
        do {
            let alert = NSAlert()
            alert.alertStyle = .critical
            if let symbol = NSImage(
                systemSymbolName: "exclamationmark.octagon.fill",
                accessibilityDescription: "Compromised VM warning") {
                let cfg = NSImage.SymbolConfiguration(pointSize: 64, weight: .bold)
                    .applying(.init(paletteColors: [.systemRed]))
                alert.icon = symbol.withSymbolConfiguration(cfg)
            }
            alert.messageText = title
            alert.informativeText = info
            alert.addButton(withTitle: NSLocalizedString("Wipe and Launch", comment: ""))
            alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
            // Esc → Cancel. Don't let an enter-press auto-confirm a
            // destructive wipe; remove the default keyEquivalent on the
            // first button so the user has to click it explicitly.
            alert.buttons.first?.keyEquivalent = ""
            NSApp.activate(ignoringOtherApps: true)
            compromiseQuestionDismissers[profile.id] = { [weak alert] in
                if let alert, NSApp.modalWindow === alert.window { NSApp.abortModal() }
            }
            let answer = alert.runModal()
            compromiseQuestionDismissers[profile.id] = nil
            if answer == .abort { return .markCleared }
            return Self.compromiseWipe(confirmed: answer == .alertFirstButtonReturn,
                                       wiped: { wipeCompromised(profile: profile) })
        }
    }

    /// Async twin of `confirmWipeAndProceed` for remote-initiated launches:
    /// suspends on the broker (the main queue keeps draining, so the fat
    /// client actually receives and can answer the prompt) instead of pumping
    /// the run loop from inside a control-socket callout.
    @MainActor func confirmWipeAndProceedAsync(profile: Profile) async -> CompromiseWipe {
        let (title, info) = Self.compromisePromptParts(profile: profile)
        // Fallback (timeout / client gone) is Cancel — never auto-wipe.
        // Every surface (this Mac's panel and every client); cancelled — the
        // mark cleared elsewhere, or the start cancelled — it's withdrawn
        // everywhere and counts as Cancel.
        let ask = Task { @MainActor in
            await EverywherePrompt.ask(
                profileID: profile.id, title: title, message: info,
                buttons: [NSLocalizedString("Wipe and Launch", comment: ""),
                          NSLocalizedString("Cancel", comment: "")],
                fallback: 1, style: .critical)
        }
        final class Dismissed { var yes = false }
        let dismissed = Dismissed()
        compromiseQuestionDismissers[profile.id] = { dismissed.yes = true; ask.cancel() }
        // The start's own cancellation still reaches the question.
        let answer = await withTaskCancellationHandler { await ask.value } onCancel: { ask.cancel() }
        compromiseQuestionDismissers[profile.id] = nil
        if dismissed.yes { return .markCleared }
        return Self.compromiseWipe(confirmed: answer == 0, wiped: { wipeCompromised(profile: profile) })
    }

    /// Handle a compromise event: pause the VM immediately so no further
    /// outbound bytes flow, then present the alert. The user picks
    /// Shutdown / Save for Investigation / Continue and we drive the
    /// VM accordingly.
    @MainActor
    func handleCompromise(_ event: CompromiseEvent) {
        if compromiseAlertsActive.contains(event.profileID) { return }
        // Per-workspace opt-out. The proxy already blocked the leak (451) and
        // recorded it in the Security Timeline; this flag only suppresses the
        // interruptive modal + VM pause. Read live (pane, then session snapshot)
        // so toggling it takes effect without a reboot.
        let liveProfile = pane(for: event.profileID)?.profile
            ?? runningSessions[event.profileID]?.profile
        if liveProfile?.disableExfiltrationAlerts == true { return }
        // The VM may be detached (no pane, VM still running). A compromise must
        // still pause it and surface the alert, so force a reattach first — that
        // binds a view to the live VM so the user sees the frozen frame.
        if !isAttached(event.profileID),
           let session = runningSessions[event.profileID] {
            attachWindow(to: session)
        }
        guard let window = pane(for: event.profileID),
              let sandbox = window.sandbox,
              let vm = sandbox.vm else { return }
        // Surface the compromised VM (select it in the unified window / bring
        // its pop-out forward) so the frozen frame is actually on screen.
        revealSession(event.profileID)

        compromiseAlertsActive.insert(event.profileID)

        // Pause now — synchronous from the user's perspective. If pause
        // is unavailable (already paused or VM in error state) we just
        // proceed: the proxy already wrote a 451 back to the guest, so
        // the malicious request was blocked regardless.
        Task { @MainActor in
            defer { self.compromiseAlertsActive.remove(event.profileID) }
            if vm.canPause {
                do { try await vm.pause() }
                catch {
                    FileHandle.standardError.write(Data(
                        "[ac] compromise: pause failed (\(error))\n".utf8))
                }
            }
            // Tint goes on AFTER pause so the user sees the
            // last-rendered frame freeze and bloom red, not the
            // tint flash before the framebuffer stops.
            window.setSuspendedTint(true)

            let action = await self.presentCompromiseAlert(event: event,
                                                            profileName: window.profile.name)
            switch action {
            case .shutdown:
                // No export, but the disk + home are still presumed
                // contaminated. Mark compromised; the next launch will
                // refuse to boot until the user wipes.
                sandbox.sessionDisk?.markCompromised()
                sandbox.sessionDisk?.clearSavedState()
                vm.stop(completionHandler: { _ in })
                self.detachSession(event.profileID)

            case .saveForInvestigation:
                // Pick a destination folder, then bundle (1) the disk
                // image, (2) a tar.gz of the per-profile home dir,
                // (3) one tar.gz per shared folder. Whether the export
                // succeeds or not, the profile gets the compromised
                // mark — the user has already classified this VM as
                // suspicious and shouldn't be allowed to launch it
                // again without an explicit wipe.
                if let dest = await self.askForInvestigationDestination(profileName: window.profile.name),
                   let session = sandbox.sessionDisk {
                    do {
                        try self.exportForInvestigation(
                            session: session,
                            destination: dest)
                        FileHandle.standardError.write(Data(
                            "[ac] investigation export complete → \(dest.path)\n".utf8))
                    } catch {
                        FileHandle.standardError.write(Data(
                            "[ac] investigation export failed: \(error)\n".utf8))
                        self.showError(error,
                                       message: "Couldn't export the VM for investigation. The workspace will still be marked compromised.")
                    }
                }
                sandbox.sessionDisk?.markCompromised()
                sandbox.sessionDisk?.clearSavedState()
                vm.stop(completionHandler: { _ in })
                self.detachSession(event.profileID)

            case .block:
                // Block just this request and keep running. The proxy
                // already returned 451 for the leaking request — if the
                // VM tries again, the detector fires again and the alert
                // re-opens. Nothing is added to the session allowlist.
                window.setSuspendedTint(false)
                if vm.state == .paused {
                    do { try await vm.resume(); sandbox.signalClockResync() }
                    catch {
                        FileHandle.standardError.write(Data(
                            "[ac] compromise: resume failed (\(error))\n".utf8))
                    }
                }

            case .allow where !event.unmanagedFingerprints.isEmpty:
                // Strict credential mode: approve exactly these credentials for
                // this session (not the host for every other credential).
                UnmanagedCredentialGuard.shared.allowForSession(event.unmanagedFingerprints,
                                                                profileID: event.profileID)
                BACEventEmitter.shared.emitDetached(
                    profileID: event.profileID,
                    eventType: "credential.exfiltration_allowed",
                    eventData: ["observed_host": .string(event.observedHost),
                                "scope": .string("session"), "unmanaged": .bool(true)])
                window.setSuspendedTint(false)
                if vm.state == .paused {
                    do { try await vm.resume(); sandbox.signalClockResync() }
                    catch {
                        FileHandle.standardError.write(Data(
                            "[ac] compromise: resume failed (\(error))\n".utf8))
                    }
                }

            case .allow:
                // User vouches for this destination. Authorize the observed
                // host(s) as extra swap destinations FOR THIS SESSION ONLY
                // (cleared on VM teardown), so the retry both passes the
                // compromise check and gets the real credential swapped in.
                let hosts = Array(Set(event.leaks.map { $0.observedHost }))
                self.mitmEngine?.swapper.allowSessionHosts(hosts, for: event.profileID)
                for host in hosts {
                    BACEventEmitter.shared.emitDetached(
                        profileID: event.profileID,
                        eventType: "credential.exfiltration_allowed",
                        eventData: ["observed_host": .string(host),
                                    "scope": .string("session")])
                }
                window.setSuspendedTint(false)
                if vm.state == .paused {
                    do { try await vm.resume(); sandbox.signalClockResync() }
                    catch {
                        FileHandle.standardError.write(Data(
                            "[ac] compromise: resume failed (\(error))\n".utf8))
                    }
                }
            }
        }
    }

    /// Modal NSOpenPanel asking the user where to drop the
    /// investigation bundle. Returns nil if the user cancels.
    @MainActor
    private func askForInvestigationDestination(profileName: String) async -> URL? {
        // Only this Mac's panel offers "Save for Investigation" (a folder
        // picker can't be relayed to a client); the headless agent has none,
        // so this is a backstop: skip the export (nil). The VM is still shut down.
        guard EverywherePrompt.hasLocalSurface else { return nil }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = NSLocalizedString("Save Investigation Here", comment: "")
        panel.message = String(
            format: NSLocalizedString(
                "Choose a folder to receive the disk image, home archive, and shared-folder archives for “%@”.",
                comment: ""),
            profileName)
        NSApp.activate(ignoringOtherApps: true)
        // `begin`, never `runModal()`: this runs in a main-actor Task, where a
        // modal loop would hold every main-queue job (`/state`, the control
        // socket) until the user picks.
        let response = await withCheckedContinuation { cont in
            panel.begin { cont.resume(returning: $0) }
        }
        guard response == .OK, let dir = panel.url else { return nil }
        return dir
    }

    /// Copy the disk + tar-gzip the home dir + tar-gzip each shared
    /// folder into `destination`. Throws on the first hard failure;
    /// the caller surfaces the error and proceeds to mark compromised
    /// regardless. Layout under the destination:
    ///
    ///   destination/
    ///     disk.img
    ///     home.tar.gz
    ///     shares/
    ///       <basename>.tar.gz   (one per profile.folderPaths entry)
    ///
    /// VM is paused on entry, so the disk + home are quiescent — a
    /// straight file copy / tar is consistent with no extra locking.
    private func exportForInvestigation(session: SessionDisk,
                                          destination: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)

        // 1. Disk image — straight copy. APFS clonefile would be ideal
        //    when source + dest are on the same volume, but we don't
        //    know the destination volume so the safe move is copyItem,
        //    which uses clonefile under the hood when applicable.
        let diskDst = destination.appendingPathComponent("disk.img")
        if fm.fileExists(atPath: diskDst.path) {
            try fm.removeItem(at: diskDst)
        }
        try fm.copyItem(at: session.diskURL, to: diskDst)

        // 2. Home dir → home.tar.gz. Skip silently if the dir doesn't
        //    exist (e.g. the user reset home recently and never relaunched).
        let homeURL = session.homeDirectory
        if fm.fileExists(atPath: homeURL.path) {
            let homeDst = destination.appendingPathComponent("home.tar.gz")
            try Self.tarGzip(source: homeURL, destination: homeDst)
        }

        // 3. Shared folders → shares/<basename>.tar.gz. Each one is the
        //    user's project dir, so the tarball preserves that. We name
        //    by the dedup'd basename `SessionDisk.SharedFolder.mountName`
        //    — same names the user sees in the welcome banner.
        let shares = session.sharedFolders
        if !shares.isEmpty {
            let sharesDir = destination.appendingPathComponent("shares")
            try fm.createDirectory(at: sharesDir, withIntermediateDirectories: true)
            for share in shares {
                guard fm.fileExists(atPath: share.url.path) else { continue }
                let archive = sharesDir.appendingPathComponent("\(share.mountName).tar.gz")
                try Self.tarGzip(source: share.url, destination: archive)
            }
        }
    }

    /// Shell out to bsdtar (always present on macOS) to produce a
    /// gzip-compressed tarball. We invoke `tar -C parent -czf out base`
    /// so the archive contains a single root entry named after the
    /// source — extracts cleanly into `<basename>/...` rather than
    /// dumping its contents in the cwd.
    private static func tarGzip(source: URL, destination: URL) throws {
        let parent = source.deletingLastPathComponent()
        let base = source.lastPathComponent
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        task.arguments = [
            "-C", parent.path,
            "-czf", destination.path,
            base
        ]
        let errPipe = Pipe()
        task.standardError = errPipe
        try task.run()
        task.waitUntilExit()
        if task.terminationStatus != 0 {
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            let msg = String(data: errData, encoding: .utf8) ?? "tar failed (\(task.terminationStatus))"
            throw NSError(domain: "BromureAC.Investigation", code: Int(task.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: "tar \(base): \(msg.trimmingCharacters(in: .whitespacesAndNewlines))"])
        }
    }

    /// Modal alert. Big red banner + per-leak detail line. Returns
    /// the user's chosen action.
    @MainActor
    private func presentCompromiseAlert(event: CompromiseEvent,
                                         profileName: String) async -> CompromiseAction {
        let title = NSLocalizedString(
            "This environment may have been compromised",
            comment: "Compromise alert title")
        var info = String(
            format: NSLocalizedString(
                "Bromure detected an outbound attempt to leak a session credential from “%@” to a host it was not minted for. The VM has been paused.",
                comment: ""),
            profileName) + "\n\n"
        info += NSLocalizedString(
            "Detected leaks:", comment: "") + "\n"
        for leak in event.leaks {
            info += String(
                format: NSLocalizedString(
                    "  • %1$@ (%2$@) — expected %3$@, sent to %4$@\n",
                    comment: "Compromise leak detail line: fake preview, credential name, expected host, observed host"),
                leak.fakeTokenPreview,
                leak.credentialDisplayName,
                leak.declaredHost,
                leak.observedHost)
        }

        // Every surface at once — this Mac's panel and every connected client
        // — first answer wins, the others are withdrawn. Never a modal: this
        // runs in a main-actor Task, where `runModal()` held every main-queue
        // job (`/state`, the control socket), so no client could see the
        // prompt and the whole app froze until someone clicked here. "Save
        // for Investigation" needs a folder picker on this Mac: local only.
        // Closing the panel, or no answer at all from the clients of a
        // headless agent, contains the breach: shut the VM down.
        let choice = await EverywherePrompt.ask(
            profileID: event.profileID,
            title: title,
            message: info + "\n" + NSLocalizedString(
                "Allow trusts this destination for the rest of this session only — the credential will be swapped in and sent there (and future requests to it won't be flagged). Block stops just this request and keeps the VM running. Save for Investigation copies the disk image and gzipped archives of the home directory and shared folders to a folder you pick; the VM's RAM state is discarded, the VM is shut down, and the workspace is marked compromised.",
                comment: ""),
            buttons: [NSLocalizedString("Shut down", comment: ""),
                      NSLocalizedString("Block", comment: ""),
                      NSLocalizedString("Allow", comment: "")],
            localOnlyButtons: [NSLocalizedString("Save for Investigation", comment: "")],
            fallback: 0, remoteTimeout: 180, style: .critical)
        switch choice {
        case 1:  return .block
        case 2:  return .allow
        case 3:  return .saveForInvestigation
        default: return .shutdown
        }
    }

    enum CompromiseAction { case allow, block, shutdown, saveForInvestigation }

    /// The agent watchdog tripped. Quarantine mode: cut the VM off the network
    /// at the switch first (immediate — before any UI), pause it, then ask.
    @MainActor
    /// Kernel sentry modules come from the CDN. The guest reports its kernels
    /// (running + installed); the host caches their modules and drops them
    /// into the running VM's meta share, where a guest waiting at boot picks
    /// them up. Known kernels of sentry workspaces are prefetched at launch,
    /// so a normal boot never waits.
    func wireSentryModules() {
        guard let setupDir = agentdURL?.deletingLastPathComponent(),
              let hash = SentryModuleStore.shippedSourceHash(setupDir: setupDir) else { return }
        let store = SentryModuleStore.shared
        GuestSandboxStatusStore.shared.onKernels = { [weak self] pid, kernels, waiting in
            // Status reports repeat; act on a new kernel set or a waiting guest
            // (boot staging already covers every kernel known before the boot).
            guard store.record(kernels: kernels, for: pid) || waiting else { return }
            Task { @MainActor [weak self] in
                let meta = self?.runningSessions[pid]?.sandbox.sessionDisk?.metadataDirectory
                Task.detached {
                    // Only a workspace whose spec is active has a sentry dir.
                    let dir = meta?.appendingPathComponent("sentry", isDirectory: true)
                    await store.settle(profileID: pid, kernels: kernels, waiting: waiting, hash: hash, sentryDir: dir)
                }
            }
        }
        let prefetch = profiles.filter { $0.effectiveKernelSentry != .off }
            .map { store.knownKernels(for: $0.id) }.flatMap { $0 }
        Task.detached { await store.prefetch(prefetch, hash: hash) }
    }

    @MainActor
    func handleWatchdogTrip(_ pid: UUID, mode: AgentWatchdogMode, signals: [AgentWatchdog.Signal]) {
        guard mode == .quarantine, let session = runningSessions[pid] else { return }
        let sandbox = session.sandbox
        sandbox.setNetworkQuarantined(true)
        // Every other host channel that reaches the network too: the proxy
        // (its open connections cut), the SSH agent, the MCP servers, the
        // browser, the model bridge, the AWS credentials.
        WorkspaceQuarantine.shared.set(true, for: pid)
        FileHandle.standardError.write(Data("[watchdog] quarantined \(session.profile.name)\n".utf8))
        Task { @MainActor in
            if let vm = sandbox.vm, vm.canPause { try? await vm.pause() }
            let kinds = Array(Set(signals.map(\.kind))).sorted().joined(separator: ", ")
            let title = NSLocalizedString("The agent watchdog quarantined this workspace", comment: "watchdog alert title")
            var info = String(format: NSLocalizedString(
                "“%@” behaved outside its normal pattern (%@) within a minute. Its network is cut and the VM is paused.",
                comment: "watchdog alert body"), session.profile.name, kinds) + "\n\n"
            for s in signals.suffix(8) { info += "  • \(s.kind): \(s.detail)\n" }
            let buttons = [NSLocalizedString("Shut down", comment: ""),
                           NSLocalizedString("Keep quarantined", comment: "watchdog: resume with network cut"),
                           NSLocalizedString("Release", comment: "watchdog: restore network and resume")]
            // Every surface at once, never a modal (a `runModal()` in this
            // Task froze the app and hid the prompt from every client). With
            // no answer it stays quarantined.
            let choice = await EverywherePrompt.ask(
                profileID: pid, title: title,
                message: info + "\n" + NSLocalizedString(
                    "Keep quarantined resumes the VM with its network still cut, so you can look inside. Release restores the network.",
                    comment: ""),
                buttons: buttons, fallback: 1, remoteTimeout: 180, style: .critical)
            // The VM the answer is about now: a relaunch (a guest reboot)
            // while the prompt was up replaced the one captured at the trip.
            let current = self.runningSessions[pid]?.sandbox ?? sandbox
            switch choice {
            case 2:
                current.setNetworkQuarantined(false)
                WorkspaceQuarantine.shared.set(false, for: pid)
                AgentWatchdog.shared.release(profileID: pid)
                if let vm = current.vm, vm.state == .paused, (try? await vm.resume()) != nil { current.signalClockResync() }
            case 1:
                if let vm = current.vm, vm.state == .paused, (try? await vm.resume()) != nil { current.signalClockResync() }
            default:
                // A forced stop (the guest is paused and untrusted, so no clean
                // poweroff) fires no delegate callback: finish the teardown here,
                // or the session stays listed as running with no VM behind it.
                if let vm = current.vm { await Self.forceStop(vm) }
                handleSessionStopped(profileID: pid)
            }
        }
    }

    /// Wire the standard set of sandbox callbacks for `win`. Used by
    /// both the initial launch and the post-reboot relaunch — the
    /// reboot path needs identical wiring on the freshly-built
    /// sandbox, and `onStopped` keying off `rebootRequested` is the
    /// hinge that turns "VM stopped" into "rebuild VM in place"
    /// instead of "close window".
    @MainActor
    /// Wire the sandbox's guest-event callbacks. Keyed off the profile id
    /// (resolved from the sandbox's own session disk) rather than a captured
    /// window, so the callbacks keep working while the session is detached
    /// (no window). UI-affecting events look up the attached window lazily and
    /// no-op when there isn't one; state (IP, roster) is mirrored into the
    /// registry so a reattaching window can render it.
    func wireSandboxCallbacks(_ sandbox: UbuntuSandboxVM) {
        guard let pid = sandbox.sessionDisk?.profile.id else { return }
        sandbox.onStopped = { [weak self, weak sandbox] _ in
            Task { @MainActor in
                guard let self else { return }
                // Only the workspace's current sandbox stopping ends it: an
                // earlier one's late stop (a launch since replaced it) tore
                // the newer boot down — a resume "found itself off", and the
                // next start shut down too.
                guard Self.stopEndsSession(of: sandbox, current: self.runningSessions[pid]?.sandbox) else {
                    FileHandle.standardError.write(Data(
                        "[ac] an earlier VM of this workspace stopped — the running one stays\n".utf8))
                    return
                }
                // A reboot — whether requested from the app (pane.rebootRequested)
                // or initiated inside the guest (`reboot`, which sets the session
                // flag via onGuestReboot) — rebuilds a fresh VM in place. An
                // EXPLICIT stop (stopSession sets `stopping`) always wins, so a
                // user Shutdown that lands mid-reboot still tears down. Otherwise
                // it's a real stop (guest poweroff, crash): tear the session down
                // and close any attached window.
                let explicitStop = self.runningSessions[pid]?.stopping ?? false
                if !explicitStop,
                   (self.pane(for: pid)?.rebootRequested ?? false)
                    || (self.runningSessions[pid]?.rebootRequested ?? false) {
                    self.relaunchAfterGuestReboot(pid)
                } else {
                    self.handleSessionStopped(profileID: pid)
                }
            }
        }
        sandbox.onGuestReboot = { [weak self, weak sandbox] in
            Task { @MainActor in
                guard let self, let session = self.runningSessions[pid],
                      !session.rebootRequested else { return }   // dedupe repeats
                // The old guest's intent, read by a poll a relaunch stopped,
                // isn't the replacement's: it marked the new boot rebooting
                // (saved state cleared, its shutdown taken for a reboot).
                guard Self.eventIsForCurrent(sandbox, current: session.sandbox) else { return }
                // Flag the reboot so the empty rosters the guest publishes on its
                // way down don't trigger the close-action shutdown
                // (SessionPane.applyTabList guards on rebootRequested). Then just
                // let it happen: VZ restarts a guest `reboot` in place, so the VM
                // comes back by itself — no host stop/relaunch needed. The dip
                // tracking in onTabList clears the flags when tmux reappears; if
                // VZ *does* stop the VM instead, onStopped relaunches.
                session.rebootRequested = true
                session.sawRebootDip = false
                self.pane(for: pid)?.rebootRequested = true
                // A stale suspend image is invalid across a guest reboot.
                session.sandbox.sessionDisk?.clearSavedState()
                // The pooled shell connections belong to the boot that's going
                // away — flush them so the first exec after the reboot doesn't
                // dequeue a dead socket ("Shell command execution failed").
                self.shellBridges[pid]?.flushPool()
                FileHandle.standardError.write(Data(
                    "[ac] guest reboot detected for '\(session.profile.name)' — riding it out\n".utf8))
            }
        }
        sandbox.onBootFilesystemFailure = { [weak self] detail in
            Task { @MainActor in
                self?.handleBootFilesystemFailure(profileID: pid, detail: detail)
            }
        }
        sandbox.onURLOpen = { [weak self, weak sandbox] url in
            Task { @MainActor in
                guard let self,
                      Self.eventIsForCurrent(sandbox, current: self.runningSessions[pid]?.sandbox) else { return }
                // A quarantined workspace opens nothing on the host.
                if WorkspaceQuarantine.shared.refusesURLOpen(url, for: pid) { return }
                // If this is an OAuth login URL whose redirect_uri points at a
                // guest loopback port, stand up a forwarder so the host
                // browser's callback reaches the in-VM CLI before we open it
                // -- and when this workspace can't have that port, never open it.
                if let refused = self.loopbackCallbackRefusal(for: url, device: sandbox?.socketDevice) {
                    if let signIn = self.proxySignIns[pid], !signIn.finished {
                        // Ended, not just reported: the card said "failed"
                        // while the sign-in stayed in flight -- its capture
                        // armed, and the retry refused as "another sign-in"
                        // until the 5-minute timeout (Finding CWE-459, "A
                        // refused workspace sign-in stays in flight, so retry
                        // is blocked for five minutes").
                        self.endProxySignIn(signIn, success: false, message: refused)
                    } else {
                        self.unifiedWindow?.showNotice(refused)
                    }
                    return
                }
                // A sign-in card is waiting on this very page.
                if let signIn = self.proxySignIns[pid], !signIn.finished {
                    // A page on this Mac's loopback or network is never
                    // opened: the sign-in ends instead of waiting out its
                    // timeout on a page nobody will see.
                    guard Self.opensInRealBrowser(url) else {
                        self.endProxySignIn(signIn, success: false, message: NSLocalizedString(
                            "The sign-in page the agent opened points at this Mac or its local network, so Bromure didn't open it.",
                            comment: "sign-in refused: the guest's sign-in URL has a local or private host"))
                        Self.openGuestRelayedURL(url)   // logs the refusal
                        return
                    }
                    signIn.onEvent?(.status(NSLocalizedString(
                        "Finish signing in in your browser…", comment: "sign-in")))
                }
                // A sign-in card's own page: bound to its agent (a device
                // page carrying a code opens unasked only then).
                let waiting = self.proxySignIns[pid].flatMap { $0.finished ? nil : $0.provider.rawValue }
                Self.openGuestRelayedURL(url, workspace: self.profile(for: pid)?.name, signInFor: waiting)
            }
        }
        sandbox.onTabList = { [weak self] tabs in
            Task { @MainActor in
                guard let self else { return }
                // Guest-initiated reboot in flight: VZ restarts the VM in place,
                // so "reboot finished" is the roster dipping empty (tmux gone on
                // the way down / not yet up early in the second boot) and then
                // coming back. Track the dip here — this callback fires for
                // detached sessions too, unlike the pane — and clear both flags
                // when tmux reappears so normal close handling resumes.
                if let session = self.runningSessions[pid], session.rebootRequested {
                    if tabs.isEmpty {
                        session.sawRebootDip = true
                    } else if session.sawRebootDip {
                        session.rebootRequested = false
                        session.sawRebootDip = false
                        self.pane(for: pid)?.rebootRequested = false
                        FileHandle.standardError.write(Data(
                            "[ac] guest reboot of '\(session.profile.name)' completed\n".utf8))
                    }
                }
                // A roster means the guest booted all the way to tmux — any
                // filesystem-failure cycle (detection, escalation) is over.
                if !tabs.isEmpty {
                    self.activeBootFailures.removeValue(forKey: pid)
                    self.bootRepairAttempted.remove(pid)
                }
                // Mirror for detached `vm ls` / API / SSH, and drive the tab bar.
                self.runningSessions[pid]?.tabs = tabs
                self.runningSessions[pid]?.tabListsApplied += 1
                self.pane(for: pid)?.applyTabList(tabs)
                // Keep the grid membership in sync even when the grid isn't the
                // active stage — closing a tab in the workspace must prune its
                // cell from the sidebar's Grid list live, not only when the grid
                // is next shown. Skip empty rosters (reboot dip / shutdown):
                // off/suspended workspaces keep their cells as placeholders.
                if !tabs.isEmpty {
                    self.unifiedWindow?.gridStore.reconcile(
                        profileID: pid,
                        tabs: tabs.map { ($0.index, $0.display?.isEmpty == false ? $0.display! : $0.label) })
                }
                // First non-empty roster = the guest booted to kitty/tmux, so the
                // disk is proven bootable. Snapshot it (once per session) as a
                // rollback point — a later bad shutdown can revert here instead of
                // a full reset. The ext4 home gets the same treatment: a per-boot
                // rollback point capturing the home as this session started, so
                // "the agent trashed my files" can go back in time. clonefile is
                // instant; run it off the main actor.
                if !tabs.isEmpty,
                   let session = self.runningSessions[pid], !session.didCheckpoint,
                   let profile = self.profiles.first(where: { $0.id == pid }) {
                    session.didCheckpoint = true
                    // BROMURE_NO_REAPER=1: no clone, and so no delete later.
                    guard CheckpointReaper.shared.enabled else {
                        AppLog.stamp("'\(profile.name)': BROMURE_NO_REAPER=1 — no session-start checkpoint")
                        return
                    }
                    // Off the main actor; after any checkpoint delete under way.
                    self.store.takeSessionStartCheckpoints(for: profile)
                }
            }
        }
        // Agents' PreToolUse hooks: each tool call before it runs, with its
        // provider id and the agent's pid (network lineage).
        sandbox.onAgentToolCall = { [weak self] line, window in
            guard let o = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let id = o["tool_use_id"] as? String, !id.isEmpty else { return }
            // Which tab this agent is: a policy note about a process in its
            // tree goes to it. The host's own agent tabs come first when the
            // guest-writable lines have filled every slot.
            if let window, let agentPid = o["pid"] as? Int {
                let host = MainActor.assumeIsolated { self?.hostAgentWindows(profileID: pid) ?? [] }
                PolicySteering.shared.noteAgent(profileID: pid, pid: agentPid, window: window, hostWindows: host)
            }
            NetworkLineage.shared.noteToolCall(
                profileID: pid, id: String(id.prefix(128)), tool: o["tool"] as? String ?? "tool",
                command: (o["command"] as? String).map { String($0.prefix(4000)) }, reasoning: "",
                agentPid: o["pid"] as? Int, agent: o["agent"] as? String)
        }
        sandbox.onDockerList = { [weak self] containers in
            Task { @MainActor in
                self?.runningSessions[pid]?.mirrorDockerList(containers)
                self?.pane(for: pid)?.applyDockerList(containers)
            }
        }
        sandbox.onDockerStats = { [weak self] stats in
            Task { @MainActor in
                self?.runningSessions[pid]?.mirrorDockerStats(stats)
                self?.pane(for: pid)?.applyDockerStats(stats)
            }
        }
        sandbox.onVMMemoryPressure = { [weak self] some, full in
            Task { @MainActor in
                guard let s = self?.runningSessions[pid] else { return }
                s.vmMemPressureSome = some; s.vmMemPressureFull = full
            }
        }
        sandbox.onGuestResponsive = { [weak self] responsive in
            Task { @MainActor in
                self?.runningSessions[pid]?.guestUnresponsive = !responsive
                GuestLivenessStore.shared.mark(pid, unresponsive: !responsive) { [weak self] in
                    self?.restartProfile(pid, force: true)
                }
            }
        }
        sandbox.onVMStats = { [weak self] cpu, used, total, load, diskUsed, diskTotal in
            Task { @MainActor in
                guard let self else { return }
                self.runningSessions[pid]?.vmStatsAt = Date()
                MemorySaverMonitor.shared.noteCPU(pid, cpu)
                // Mirror into the session so /vms reports vitals even detached
                // (a fat client reads these; there may be no local pane).
                if let s = self.runningSessions[pid] {
                    s.vmCPU = cpu; s.vmMemUsedKB = used; s.vmMemTotalKB = total
                    s.vmLoad = load; s.vmDiskUsedKB = diskUsed; s.vmDiskTotalKB = diskTotal
                }
                self.pane(for: pid)?.applyVMStats(cpu: cpu, memUsedKB: used, memTotalKB: total,
                                                  load: load, diskUsedKB: diskUsed, diskTotalKB: diskTotal)
            }
        }
        sandbox.onPortsList = { [weak self] ports in
            Task { @MainActor in
                guard let self else { return }
                self.runningSessions[pid]?.listeningPorts = ports
                self.pane(for: pid)?.applyListeningPorts(ports)
            }
        }
        sandbox.onDockerImages = { [weak self] images in
            Task { @MainActor in
                self?.runningSessions[pid]?.dockerImages = images
                self?.pane(for: pid)?.applyDockerImages(images)
            }
        }
        sandbox.onDockerVolumes = { [weak self] volumes in
            Task { @MainActor in
                self?.runningSessions[pid]?.dockerVolumes = volumes
                self?.pane(for: pid)?.applyDockerVolumes(volumes)
            }
        }
        sandbox.onDockerError = { [weak self, weak sandbox] message in
            Task { @MainActor in
                guard let self,
                      Self.eventIsForCurrent(sandbox, current: self.runningSessions[pid]?.sandbox) else { return }
                self.pane(for: pid)?.applyDockerError(message)
            }
        }
        sandbox.onWorktreeError = { [weak self, weak sandbox] raw in
            Task { @MainActor in
                guard let self,
                      Self.eventIsForCurrent(sandbox, current: self.runningSessions[pid]?.sandbox) else { return }
                // An automation (or task) run's refusal names its slug on the
                // first line: that run failed — it isn't left "launched".
                let (slug, message) = Self.splitWorktreeError(raw)
                SupplyChainLog.shared.record("[worktree] \(ScheduledAutomationEngine.guestReported(message))")
                if let slug {
                    // A claim from the guest: a run whose tab is up isn't failed.
                    let live = self.openWorktreeBranches(profileID: pid)
                    let outcomes = [
                        self.scheduledAutomationEngine.runRefused(profileID: pid, slug: slug, reason: message, liveBranches: live),
                        self.codingTaskEngine.runRefused(profileID: pid, slug: slug, reason: message, liveBranches: live),
                    ]
                    // Held for the tab grace, or ignored (its tab is up): no
                    // failure to tell the user about -- not yet, maybe never.
                    guard ScheduledAutomationEngine.showsWorktreeFailure(outcomes) else { return }
                }
                // NON-BLOCKING. A modal runModal() here froze the main run loop
                // — and with it the automation server that POST /sessions waits
                // on — so one failed worktree wedged the whole app (and hung the
                // E2E for 600s). Present as a sheet on the session's on-screen
                // window; headless / detached runs just get the log line above.
                guard let win = self.hostWindow(for: pid) ?? self.unifiedWindow,
                      win.isVisible else { return }
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = NSLocalizedString("Worktree action failed", comment: "")
                alert.informativeText = ScheduledAutomationEngine.guestReported(message)
                alert.addButton(withTitle: NSLocalizedString("OK", comment: ""))
                alert.beginSheetModal(for: win) { _ in }
            }
        }
        sandbox.onAgentStatus = { [weak self, weak sandbox] index, signal in
            Task { @MainActor in
                guard let self, let status = AgentStatus(signal: signal),
                      Self.eventIsForCurrent(sandbox, current: self.runningSessions[pid]?.sandbox) else { return }
                // Line 2 names the hook's conversation: a report Codex's
                // shared server filed under another tab goes to its own.
                let lines = signal.split(whereSeparator: \.isNewline)
                let conversation = lines.count > 1 ? String(lines[1]).trimmingCharacters(in: .whitespaces) : nil
                guard let route = AgentSessionStore.statusRoute(
                    index: index, conversation: conversation, profileID: pid,
                    sessions: self.agentSessionStore.sessions) else { return }
                let w = route.window
                let branch = Self.turnBranch(signal: signal, filedUnder: index, route: route)
                self.setTabAgentStatus(pid, index: w, status,
                                       turnEnded: AgentStatus.endsTurn(signal: signal),
                                       reportedBranch: branch,
                                       routedTab: branch == nil && w != index ? route.owner.flatMap(TabIdentity.init) : nil,
                                       handIn: AgentStatus.handsIn(signal: signal))
                // Line 3, at a turn's end: the tab's /ship watch, if any.
                if case .some(let ref) = ClaudeShip.watch(inStatus: signal),
                   let s = self.agentSessionStore.session(profileID: pid, windowIndex: w) {
                    self.agentSessionStore.setShipWatch(s.id, ref)
                    ShipWatchAwake.shared.refresh()
                }
            }
        }
        sandbox.onDockerBinfmt = { [weak self] arches in
            Task { @MainActor in
                self?.runningSessions[pid]?.dockerBinfmt = arches
                self?.pane(for: pid)?.applyDockerBinfmt(arches)
            }
        }
        sandbox.onDockerArch = { [weak self] list in
            Task { @MainActor in
                self?.runningSessions[pid]?.mirrorDockerArch(list)
                self?.pane(for: pid)?.applyDockerArch(list)
            }
        }
        sandbox.onDockerRunStatus = { [weak self] s in
            Task { @MainActor in
                self?.pane(for: pid)?.applyDockerRunStatus(s)
            }
        }
        sandbox.onIPUpdate = { [weak self] ip in
            Task { @MainActor in
                guard let self else { return }
                self.runningSessions[pid]?.lastIP = ip
                self.pane(for: pid)?.model.ipAddress = ip
            }
        }
    }
}
