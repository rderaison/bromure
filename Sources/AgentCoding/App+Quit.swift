import ArgumentParser
import Cocoa
import Crypto
import Foundation
import IOKit
import SandboxEngine
import Sparkle
import SwiftUI
@preconcurrency import Virtualization

// Quitting, closing the last window, and starting at boot.

extension ACAppDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Quit only when literally every window is gone — picker + all
        // session windows. Closing one session shouldn't take the others
        // down with it.
        false
    }

    // MARK: - Quit

    //
    // Entry points: the quit Apple Event (Dock, `osascript`, log-out/restart),
    // which we handle ourselves (handleQuitAppleEvent); the Quit menu item and
    // the status item's Quit (quitAction); the guest-bounced ⌘Q
    // (performBouncedQuit). Each goes through `QuitFlow.request` first. AppKit
    // refuses to terminate while any window has a sheet attached, and it does
    // so without calling the delegate (QH-2), so sheets must be gone before
    // `NSApp.terminate`.

    /// Install our handler for the core 'quit' Apple Event. AppKit's own
    /// handler checks for attached sheets before the delegate and fails the
    /// event with -128 ("App termination blocked by modal sheet" in the
    /// unified log). Ours confirms, dismisses the sheets, then terminates.
    @MainActor
    func installQuitAppleEventHandler() {
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(handleQuitAppleEvent(_:withReplyEvent:)),
            forEventClass: AEEventClass(kCoreEventClass), andEventID: AEEventID(kAEQuitApplication))
    }

    @MainActor @objc private func handleQuitAppleEvent(_ event: NSAppleEventDescriptor,
                                                       withReplyEvent reply: NSAppleEventDescriptor) {
        // kAEQuitReason ('why?') is set on log-out / restart / shut-down.
        let why = event.attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason))
            ?? event.paramDescriptor(forKeyword: AEKeyword(kAEQuitReason))
        let source = why.map { "apple event (reason \(Self.fourCC($0.enumCodeValue)))" } ?? "apple event"
        if !requestQuit(source: source) {
            // What AppKit replies when a quit is refused: the sender sees -128.
            reply.setParam(NSAppleEventDescriptor(int32: Int32(userCanceledErr)),
                           forKeyword: AEKeyword(keyErrorNumber))
        }
    }

    /// The Quit menu item (⌘Q) and the status item's Quit.
    @MainActor @objc func quitAction(_ sender: Any?) {
        requestQuit(source: "menu")
    }

    /// Run one quit request through QuitFlow. Returns false when the quit was
    /// refused (the user cancelled, or AppKit wouldn't terminate). Returns
    /// true when the app is terminating or a quit already in progress
    /// absorbed the request. With `.terminateLater` it doesn't return at all
    /// in the success case: `NSApp.terminate` exits the process.
    @discardableResult @MainActor
    private func requestQuit(source: String) -> Bool {
        let sheets = attachedSheetCount()
        let decision = QuitFlow.request(phase: quitPhase, attachedSheets: sheets)
        AppLog.stamp("quit: requested via \(source) — phase \(quitPhase), \(sheets) sheet(s) attached → \(decision)")
        switch decision {
        case .refrontConfirmation:
            NSApp.activate(ignoringOtherApps: true)
            quitAlert?.window.makeKeyAndOrderFront(nil)
            return true
        case .awaitDrain:
            // Never cancel or restart a drain that is already in progress.
            // AppKit would answer this Quit with -128; we let it wait for the
            // same quit instead.
            FileHandle.standardError.write(Data(
                "[quit] quit requested again while the VMs drain — still quitting\n".utf8))
            return true
        case .terminate:
            NSApp.terminate(nil)
        case .confirmThenDismissSheets:
            guard runQuitConfirmation() else {
                AppLog.stamp("quit: cancelled by the user (sheets left in place)")
                quitRequested = false
                return false
            }
            quitPreconfirmed = true
            let dismissed = dismissAttachedSheets()
            AppLog.stamp("quit: dismissed \(dismissed) sheet(s) blocking termination")
            NSApp.terminate(nil)
        }
        // terminate returned, so this quit didn't happen: cancelled in
        // applicationShouldTerminate, or blocked by AppKit (a sheet came back).
        quitPreconfirmed = false
        let left = attachedSheetCount()
        if left > 0 {
            AppLog.stamp("quit: AppKit refused to terminate — \(left) sheet(s) still attached")
            FileHandle.standardError.write(Data(
                "[quit] terminate refused: \(left) sheet(s) still attached\n".utf8))
        }
        return false
    }

    /// Sheets attached to any window, visible or not, including a sheet
    /// stacked on another sheet.
    @MainActor
    private func attachedSheetCount() -> Int {
        NSApp.windows.reduce(0) { $0 + ($1.attachedSheet != nil ? 1 : 0) }
    }

    /// End every attached sheet with `.abort`. Their completion handlers see
    /// abort, which the remote-prompt sheets already treat as "answered
    /// elsewhere". A queued sheet that attaches next is ended too. Returns
    /// how many were ended.
    @discardableResult @MainActor
    private func dismissAttachedSheets() -> Int {
        var ended = 0
        for window in NSApp.windows {
            var guardCount = 0
            while let sheet = window.attachedSheet, guardCount < 16 {
                guardCount += 1
                window.endSheet(sheet, returnCode: .abort)
                sheet.orderOut(nil)
                ended += 1
                if window.attachedSheet === sheet { break }   // refused to detach
            }
        }
        return ended
    }

    /// ⌘Q (and Quit menu) confirmation. Skip the prompt if no VMs are
    /// running — quitting an idle app should be friction-free.
    ///
    /// With running VMs we return `.terminateLater` and drive an
    /// async drain (clean ACPI poweroff with a force-stop watchdog)
    /// before replying. AppKit holds the termination until we call
    /// `NSApp.reply(toApplicationShouldTerminate:)`. This is the
    /// documented async-shutdown pattern and it fixes the
    /// "NSActivity was ended multiple times" warning Foundation
    /// emits when VZ's framework teardown races our in-flight
    /// `vm.stop()` callbacks: drained-first means VZ ends its
    /// internal activity exactly once, in order.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Menu / window-close / system-quit path: invoked directly by AppKit
        // (not from a Task), so the `.terminateLater` nested runloop CAN service
        // the drain job. (The guest-bounced ⌘Q can't use this — see
        // performBouncedQuit — so it pre-drains and hits `.terminateNow`.)
        let phaseOnEntry = quitPhase
        let confirmed: Bool
        if phaseOnEntry != .idle {
            confirmed = false   // the verdict is cancel regardless (see below)
        } else if quitPreconfirmed {
            quitPreconfirmed = false
            confirmed = true
        } else {
            confirmed = runQuitConfirmation()
        }
        let running = runningSessions.values.filter { $0.sandbox.vm?.state == .running }
        // Browser VMs live outside `runningSessions` (the window owns them), so
        // they need counting here too — otherwise a workspace with only its
        // browser up took `.terminateNow` and we exited with a VZ VM still
        // running, which is what left `handle_unresponsive_connection` crashes
        // behind after quit.
        // Every window's: a fat-client mirror's browser pane is a VZ VM in this
        // process too (QH-1 — only the local window's used to count).
        let workRunning = !running.isEmpty || anyBrowserVMsRunning
        let verdict = QuitFlow.shouldTerminate(phase: phaseOnEntry, confirmed: confirmed,
                                               workRunning: workRunning)
        switch verdict {
        case .cancel:
            if phaseOnEntry != .idle {
                // A terminate is already owed by the drain, or the
                // confirmation on screen will decide. Don't start a second
                // quit (AppKit doesn't normally ask twice).
                AppLog.stamp("quit: terminate asked again while \(phaseOnEntry) — the quit in progress continues")
            } else {
                AppLog.stamp("quit: cancelled by the user")
                quitRequested = false
            }
            return .terminateCancel
        case .now:
            AppLog.stamp("quit: nothing running — terminating now")
            return .terminateNow
        case .later:
            break
        }

        // From here on a reply is OWED: never leave `.terminateLater` pending.
        // Every wait below is bounded, and a watchdog delivers the reply via a
        // run-loop block if the drain Task can't (e.g. it never gets the main
        // queue) — see armTerminateWatchdog.
        quitPhase = .draining
        terminateGeneration &+= 1
        let generation = terminateGeneration
        terminateReplyPending = true
        AppLog.stamp("quit: draining \(running.count) VM(s)\(anyBrowserVMsRunning ? " + browser VM(s)" : "") — reply owed within \(Int(Self.terminateHardCap))s")
        armTerminateWatchdog(generation: generation)
        Task { @MainActor in
            await self.drainRunningVMs()
            // Awaited, not detached: `applicationWillTerminate`'s teardown fires
            // a Task that never runs this late, orphaning the browser VM.
            await self.teardownAllBrowserVMs()
            self.replyToPendingTerminate(generation: generation, reason: "drain complete")
        }
        return .terminateLater
    }

    /// Hard cap on the whole quit drain before we reply anyway. Covers the
    /// longest legit path (a k8s node's 60 s poweroff grace + force stop + the
    /// browser teardown deadline) with margin.
    private static let terminateHardCap: TimeInterval = 100

    /// Bound on tearing down every browser VM at quit.
    static let browserTeardownDeadline: TimeInterval = 10

    /// Reply to a pending `.terminateLater` exactly once.
    @MainActor
    private func replyToPendingTerminate(generation: UInt, reason: String) {
        guard terminateReplyPending, generation == terminateGeneration else { return }
        terminateReplyPending = false
        quitPhase = .idle
        AppLog.stamp("quit: replying to terminate (\(reason))")
        NSApp.reply(toApplicationShouldTerminate: true)
    }

    /// Last-resort reply for a `.terminateLater` whose drain never finishes.
    /// Scheduled off-main and delivered with `CFRunLoopPerformBlock` in the
    /// common modes, NOT through the main dispatch queue / MainActor: if quit
    /// was entered from inside a main-queue block, the nested
    /// `.terminateLater` run loop never drains the main queue (it isn't
    /// re-entrant), so a Task/`DispatchQueue.main` reply would never run. A
    /// run-loop block is serviced by that nested loop (NSModalPanelRunLoopMode
    /// is a common mode).
    private func armTerminateWatchdog(generation: UInt) {
        let cap = Self.terminateHardCap
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + cap) { [weak self] in
            let main = CFRunLoopGetMain()
            CFRunLoopPerformBlock(main, CFRunLoopMode.commonModes.rawValue) {
                MainActor.assumeIsolated {
                    guard let self, self.terminateReplyPending,
                          generation == self.terminateGeneration else { return }
                    FileHandle.standardError.write(Data(
                        "[quit] drain did not finish within \(Int(cap))s — terminating anyway\n".utf8))
                    self.replyToPendingTerminate(generation: generation, reason: "watchdog")
                }
            }
            CFRunLoopWakeUp(main)
        }
    }

    /// Any browser VM in this process: the local window's AND every fat-client
    /// mirror window's (their browser panes boot local VZ VMs).
    @MainActor
    private var anyBrowserVMsRunning: Bool {
        (unifiedWindow?.hasRunningBrowserVMs ?? false)
            || remoteHostWindows.values.contains { $0.hasRunningBrowserVMs }
    }

    /// Awaited teardown of every browser VM (local + every mirror window), in
    /// parallel, bounded by `browserTeardownDeadline`: a `vm.stop` that never
    /// completes must not hold quit. Past the deadline we log and move on —
    /// the abandoned stop keeps running until the process exits.
    @MainActor
    private func teardownAllBrowserVMs() async {
        let local = unifiedWindow
        let mirrors = Array(remoteHostWindows.values)
        guard local != nil || !mirrors.isEmpty else { return }
        await QuitDeadline.run(seconds: Self.browserTeardownDeadline,
                               label: "browser VM teardown") { @MainActor in
            await withTaskGroup(of: Void.self) { group in
                if let local {
                    group.addTask { @MainActor in await local.teardownBrowserVMsAwaiting() }
                }
                for w in mirrors {
                    group.addTask { @MainActor in await w.teardownBrowserVMsAwaiting() }
                }
            }
        }
    }

    /// confirmQuit with the phase held at `.confirming` while it is up, so a
    /// Quit that arrives during its `runModal` brings it forward instead of
    /// stacking a second one.
    @MainActor
    private func runQuitConfirmation() -> Bool {
        let previous = quitPhase
        quitPhase = .confirming
        defer { quitPhase = previous; quitAlert = nil }
        let ok = confirmQuit()
        AppLog.stamp("quit: confirmation → \(ok ? "Quit" : "Cancel")")
        return ok
    }

    /// The shared "N VMs running — quit anyway?" confirmation. Returns true to
    /// proceed (nothing running, or the user clicked Quit), false to abort.
    @MainActor
    private func confirmQuit() -> Bool {
        // A quit AppKit refused after an earlier confirmation must not leave
        // its answer to a later one (that may not even ask).
        restorePlanAtQuit = nil
        restoreDecidedAtQuit = false
        let running = runningSessions.values.filter { $0.sandbox.vm?.state == .running }
        if running.isEmpty { return true }
        // A background agent (`--headless`: no window, nobody at the Mac to
        // click) never asks — a modal there would wedge the quit for good.
        if headless {
            AppLog.stamp("quit: headless — no confirmation, \(running.count) VM(s) close per their close action")
            return true
        }
        let alert = NSAlert()
        alert.messageText = NSLocalizedString("Quit Bromure Agentic Coding?", comment: "")
        // Workspaces close per their own close action; the infrastructure
        // machines (Kubernetes nodes, registries, the messaging connector —
        // `kubeClusterID` set) aren't workspaces and are suspended.
        let workspaces = running.filter { $0.kubeClusterID == nil }
            .map { (name: $0.profile.name, action: $0.homeJustMigrated ? .shutdown : $0.profile.closeAction) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let machines = running.filter { $0.kubeClusterID != nil }.map(\.profile.name).sorted()
        alert.informativeText = Self.quitConfirmationText(workspaces: workspaces, machines: machines)
        alert.alertStyle = .warning
        alert.addButton(withTitle: NSLocalizedString("Quit", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        // Bring the workspaces (and the sessions open in them) back at the
        // next start. The infrastructure machines come up with their
        // clusters, not from here.
        let restoreBox: NSButton? = workspaces.isEmpty ? nil : {
            let b = NSButton(checkboxWithTitle: NSLocalizedString(
                "Restore these workspaces and their sessions at next start",
                comment: "quit confirmation checkbox"), target: nil, action: nil)
            b.state = UserDefaults.standard.object(forKey: LaunchRestorePlan.preferenceKey) as? Bool ?? true ? .on : .off
            return b
        }()
        alert.accessoryView = restoreBox
        // Come forward first. Quit usually arrives as an Apple Event (menu,
        // ⌘Q, Dock, `osascript`) while another app is frontmost, and a modal
        // put up from that handler can end up unfocused and behind whatever
        // the user is looking at — the app then just sits there, which reads
        // as "quitting doesn't work". Activating makes the sheet the thing
        // they're actually being asked about.
        NSApp.activate(ignoringOtherApps: true)
        quitAlert = alert
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        if let restoreBox {
            let restore = restoreBox.state == .on
            UserDefaults.standard.set(restore, forKey: LaunchRestorePlan.preferenceKey)
            // Taken now, before the drain: shutting a workspace down unbinds
            // its sessions' tabs. Written at applicationWillTerminate, so a
            // quit AppKit refuses after this leaves nothing behind.
            restorePlanAtQuit = restore ? LaunchRestorePlan.make(
                running: running.filter { $0.kubeClusterID == nil }
                    .map { (id: $0.profileID, name: $0.profile.name) }
                    .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending },
                sessions: agentSessionStore.sessions) : nil
            restoreDecidedAtQuit = true
        }
        return true
    }

    /// The quit confirmation's body: what happens to each running workspace,
    /// grouped by what its close action does at quit (shut down; anything
    /// else — suspend, ask, run in the background — is suspended, as
    /// `stopSession` does), and the infrastructure machines (suspended).
    /// Each group has its own singular / plural sentence.
    nonisolated static func quitConfirmationText(workspaces: [(name: String, action: Profile.CloseAction)],
                                                 machines: [String]) -> String {
        func list(_ names: [String]) -> String {
            ListFormatter.localizedString(byJoining: names)
        }
        let down = workspaces.filter { $0.action == .shutdown }.map(\.name)
        let suspended = workspaces.filter { $0.action != .shutdown }.map(\.name)
        var parts: [String] = []
        if down.count == 1 {
            parts.append(String(format: NSLocalizedString(
                "The workspace %@ will be shut down.",
                comment: "quit confirmation: one running workspace whose close action is Shut down"), down[0]))
        } else if down.count > 1 {
            parts.append(String(format: NSLocalizedString(
                "The workspaces %@ will be shut down.",
                comment: "quit confirmation: several running workspaces (a list of names) whose close action is Shut down"),
                list(down)))
        }
        if suspended.count == 1 {
            parts.append(String(format: NSLocalizedString(
                "The workspace %@ will be suspended and resume where it left off.",
                comment: "quit confirmation: one running workspace that is suspended at quit"), suspended[0]))
        } else if suspended.count > 1 {
            parts.append(String(format: NSLocalizedString(
                "The workspaces %@ will be suspended and resume where they left off.",
                comment: "quit confirmation: several running workspaces (a list of names) suspended at quit"),
                list(suspended)))
        }
        // A machine's name ("connector") reads as a word of the sentence
        // unless it's quoted — in each language's own quotation marks.
        let machines = machines.map {
            String(format: NSLocalizedString("“%@”", comment: "a name quoted inside a sentence (a machine's name in the quit confirmation); use your language's quotation marks"), $0)
        }
        if machines.count == 1 {
            parts.append(String(format: NSLocalizedString(
                "The infrastructure machine %@ is running and will be suspended.",
                comment: "quit confirmation: one infrastructure machine (cluster node, registry, messaging connector) running"),
                machines[0]))
        } else if machines.count > 1 {
            parts.append(String(format: NSLocalizedString(
                "%1$d infrastructure machines are running (%2$@) and will be suspended.",
                comment: "quit confirmation: several infrastructure machines running"),
                machines.count, machines.joined(separator: ", ")))
        }
        return parts.joined(separator: " ")
    }

    /// Quit driven from the guest-bounced ⌘Q. Runs on its own MainActor Task so
    /// it can drain the VMs with async/await — every `await` frees the main
    /// thread, so VZ's pause/stop completions actually run. Only once the VMs
    /// are down do we call terminate, which then takes the synchronous
    /// `.terminateNow` path (no `.terminateLater` nested-runloop wait, hence no
    /// deadlock against this same actor).
    @MainActor
    func performBouncedQuit() async {
        let sheets = attachedSheetCount()
        let decision = QuitFlow.request(phase: quitPhase, attachedSheets: sheets)
        AppLog.stamp("quit: requested via guest ⌘Q — phase \(quitPhase), \(sheets) sheet(s) attached → \(decision)")
        switch decision {
        case .refrontConfirmation:
            NSApp.activate(ignoringOtherApps: true)
            quitAlert?.window.makeKeyAndOrderFront(nil)
            quitRequested = false
            return
        case .awaitDrain:
            quitRequested = false
            return
        case .terminate, .confirmThenDismissSheets:
            break
        }
        guard runQuitConfirmation() else {
            AppLog.stamp("quit: cancelled by the user")
            quitRequested = false
            return
        }
        quitPhase = .draining
        await drainRunningVMs()
        await teardownAllBrowserVMs()
        quitPhase = .idle
        // A sheet that is up now (or appeared during the drain) would make
        // terminate a silent no-op with every VM already stopped.
        let dismissed = dismissAttachedSheets()
        if dismissed > 0 { AppLog.stamp("quit: dismissed \(dismissed) sheet(s) blocking termination") }
        quitPreconfirmed = true
        NSApp.terminate(nil)
        // Still here: AppKit refused.
        quitPreconfirmed = false
        quitRequested = false
        AppLog.stamp("quit: terminate returned after the guest ⌘Q drain — \(attachedSheetCount()) sheet(s) attached")
    }

    /// FourCC of an Apple Event enum code, for the log.
    private static func fourCC(_ code: OSType) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((code >> $0) & 0xff) }
        return String(bytes: bytes, encoding: .macOSRoman) ?? String(code)
    }

    /// Stop every running VM in parallel on quit via `stopSession`, honoring
    /// each profile's close action (`.ask` → `.suspend`). Iterates the
    /// registry, so it drains *detached* VMs too — not just windowed ones.
    @MainActor
    private func drainRunningVMs() async {
        let ids = runningSessions.values
            .filter { $0.sandbox.vm?.state == .running }
            .map { $0.profileID }
        await withTaskGroup(of: Void.self) { group in
            for id in ids {
                let action = runningSessions[id]?.profile.closeAction ?? .suspend
                group.addTask { @MainActor in await self.stopSession(id, action: action) }
            }
        }
    }

    /// Bounded: a wedged VM whose `stop` completion never fires must not hold
    /// the quit drain (it is the watchdogs' own fallback).
    @MainActor
    static func forceStop(_ vm: VZVirtualMachine) async {
        await QuitDeadline.run(seconds: 10, label: "force stop") { @MainActor in
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                vm.stop { _ in cont.resume() }
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        AppLog.stamp("applicationWillTerminate (clean quit)")
        // A clean quit: nothing to offer back at the next start (the quit's
        // own restore plan, below, is what it asked to bring back).
        journalClosed = true
        RunningJournal.remove()
        if restoreDecidedAtQuit {
            if let plan = restorePlanAtQuit {
                LaunchRestorePlan.save(plan)
                AppLog.stamp("quit: \(plan.workspaces.count) workspace(s) to restore at next start")
            } else {
                LaunchRestorePlan.discard()
            }
        }
        SquelchLedger.shared.flush()
        ModelSpendLedger.shared.flush()
        SecurityTimeline.shared.flushForQuit()
        // This Mac's helper goes with us (it would on its own too); its
        // agents keep running in tmux for the next launch.
        LocalMachineHost.shared.stop()
        // `vm run --rm` workspaces whose VM is off (a reboot's relaunch
        // waiting, a boot that gave up): over with the app.
        sweepStoppedEphemeral()
        // Discard the ephemeral browser VM (if any) so we don't orphan it.
        unifiedWindow?.teardownBrowserVM()
        // Nuke every workspace's ssh-agent. The orphaned-process risk is
        // small (they're idle and tiny) but worth tidying up at least
        // for the clean-quit path.
        mitmEngine?.terminateAllSSHAgents()
        // Synchronously kill the local inference engine — a detached
        // Task wouldn't run before the process exits, orphaning vllm-mlx
        // (and its large RAM footprint).
        InferenceService.killIfRunning()
        // Tear down the optional SSH front door so we don't orphan sshd,
        // and its Cloudflare tunnel so we don't orphan cloudflared.
        RemoteAccessServer.shared.stop()
        CloudflareTunnelSupervisor.killIfRunning()
    }

    /// Catch the catchable abnormal-termination signals so we still
    /// run ssh-agent cleanup before dying. Without this, anything
    /// other than a user-initiated ⌘Q (which goes through
    /// `applicationWillTerminate`) — a SIGTERM from `kill`, a Ctrl-C
    /// in the terminal launching us, a `pkill`, an enclosing
    /// `launchctl` stop — orphans `/usr/bin/ssh-agent` because the
    /// default disposition just exits the process.
    ///
    /// SIGKILL and macOS jetsam (low-memory kill) are uncatchable;
    /// `PrivateSSHAgent.reapOrphans()` at the next launch is the
    /// safety net for those.
    func installCleanupSignalHandlers() {
        let catchable: [Int32] = [SIGTERM, SIGINT, SIGHUP]
        for sig in catchable {
            // `signal(sig, SIG_IGN)` first so the default
            // disposition doesn't kill us in the window between this
            // function returning and the dispatch source activating
            // (or in case the source is somehow released early).
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { [weak self] in
                FileHandle.standardError.write(Data(
                    "[bromure-ac] caught signal \(sig); terminating ssh-agent + engine + exiting\n".utf8))
                // Asked to stop (`kill`, `pkill`, Ctrl-C, launchctl): not a
                // crash, so the next start doesn't offer these workspaces
                // back. Only what can't be caught (a crash, SIGKILL, jetsam)
                // leaves the journal behind.
                MainActor.assumeIsolated { self?.journalClosed = true }
                RunningJournal.remove()
                self?.mitmEngine?.terminateAllSSHAgents()
                InferenceService.killIfRunning()
                CloudflareTunnelSupervisor.killIfRunning()
                MainActor.assumeIsolated { self?.sweepStoppedEphemeral() }
                // Exit with a non-zero code so callers can distinguish
                // signal-driven shutdown from a clean ⌘Q.
                exit(128 + sig)
            }
            src.activate()
            cleanupSignalSources.append(src)
        }
    }

    /// Vetoable close. For VM session windows we always confirm, because
    /// closing tears down the disposable VM and any unsaved guest state
    /// goes with it. The picker / inspector windows close freely.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        // The setup/picker window during an in-flight rebuild: the
        // install Task keeps pushing model updates to a SwiftUI view
        // that's about to be torn down — that's been observed to
        // over-release in the autorelease pool. Confirm + cancel the
        // Task; instead of closing the window, swap its contentView
        // back to the picker (or setup, if no image yet) so the user
        // lands somewhere usable rather than on a closed window.
        if sender === mainWindow, let task = installTask {
            let alert = NSAlert()
            alert.messageText = NSLocalizedString("Cancel base-image rebuild?", comment: "")
            alert.informativeText = NSLocalizedString(
                "The image will be left in an incomplete state. You'll need to re-run the rebuild before launching new sessions.",
                comment: "")
            alert.alertStyle = .warning
            alert.addButton(withTitle: NSLocalizedString("Cancel rebuild", comment: ""))
            alert.addButton(withTitle: NSLocalizedString("Keep building", comment: ""))
            guard alert.runModal() == .alertFirstButtonReturn else { return false }
            task.cancel()
            self.installTask = nil
            initProgress.stop()
            initProgress.isRunning = false
            // Client only's "Set Up Agents on This Mac…" cancelled: still client
            // only, which has no home here -- the window just closes, and
            // windowWillClose turns off the This Mac it may have turned on.
            if ClientOnlyMode.isOn, onboarding != nil { return true }
            if imageManager.hasBaseImage {
                // The previous base image is still usable — drop the installer
                // window and return to the unified home.
                self.mainWindow = nil
                showUnifiedWindowAsHome()
                return true
            }
            renderSetup()
            return false
        }

        guard let session = sender as? TabbedSessionWindow else { return true }
        // Resolve the profile's "When closing the window" preference (.ask is
        // turned into a prompt). nil = the user cancelled → keep the window open.
        guard let action = resolveCloseAction(for: session) else { return false }
        session.closeIntent = action
        return true
    }

    /// Resolve a session window's close action from its profile preference,
    /// prompting when it's `.ask`. Returns nil if the user cancelled.
    @MainActor private func resolveCloseAction(for session: TabbedSessionWindow) -> Profile.CloseAction? {
        let pref = session.profile.closeAction
        guard pref == .ask else { return pref }
        return promptCloseAction(for: session)
    }

    /// Three-way prompt for `.ask` profiles (+ Cancel). Returns the chosen
    /// action, or nil on cancel.
    @MainActor func promptCloseAction(for session: TabbedSessionWindow) -> Profile.CloseAction? {
        promptCloseAction(forName: session.profile.name)
    }

    /// Sync variant, for run-loop callouts ONLY (window-close delegate, the
    /// sidebar ×) — there the broker's run-loop pump still services the main
    /// queue, so `/state` keeps flowing while a mirrored server waits for the
    /// fat client's answer. Control-socket callers run inside a Task job (a
    /// main-queue block) where that pump starves the main queue and wedges
    /// `/state`; they must use `promptCloseActionAsync` instead.
    @MainActor func promptCloseAction(forName name: String) -> Profile.CloseAction? {
        let (title, message, buttons) = Self.closePromptParts(name: name)
        // Mirrored or headless: relay the choice instead of opening a modal
        // nobody here can dismiss. No listener → fall back to Suspend: it
        // closes the session but preserves its state on disk, the least-
        // surprising non-destructive outcome for a close request.
        guard canPresentBlockingModal else {
            return Self.closeAction(forChoice: PendingPromptBroker.shared.ask(
                profileID: nil, title: title, message: message,
                buttons: buttons, fallback: 1))
        }
        return presentCloseActionModal(title: title, message: message, buttons: buttons)
    }

    /// Async twin for control-socket callers (a fat client's destroy-session
    /// request): suspends on the broker instead of pumping, so the automation
    /// server's main.sync snapshot build keeps running and the client actually
    /// receives the prompt it has to answer. Same fallback as the sync path.
    @MainActor func promptCloseActionAsync(forName name: String) async -> Profile.CloseAction? {
        let (title, message, buttons) = Self.closePromptParts(name: name)
        guard canPresentBlockingModal else {
            return Self.closeAction(forChoice: await PendingPromptBroker.shared.askAsync(
                profileID: nil, title: title, message: message,
                buttons: buttons, fallback: 1))
        }
        return presentCloseActionModal(title: title, message: message, buttons: buttons)
    }

    private static func closePromptParts(name: String) -> (title: String, message: String, buttons: [String]) {
        (String(format: NSLocalizedString("Close “%@”?", comment: ""), name),
         NSLocalizedString(
            "Run in the background keeps the VM running so you can reattach later. Suspend saves its state to disk. Shut down powers it off.",
            comment: ""),
         [NSLocalizedString("Run in the Background", comment: ""),
          NSLocalizedString("Suspend", comment: ""),
          NSLocalizedString("Shut Down", comment: ""),
          NSLocalizedString("Cancel", comment: "")])
    }

    /// Button index (broker choice) → close action; Cancel/timeout-cancel = nil.
    static func closeAction(forChoice choice: Int) -> Profile.CloseAction? {
        switch choice {
        case 0:  return .background
        case 1:  return .suspend
        case 2:  return .shutdown
        default: return nil
        }
    }

    @MainActor private func presentCloseActionModal(
        title: String, message: String, buttons: [String]) -> Profile.CloseAction? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        for button in buttons { alert.addButton(withTitle: button) }
        switch alert.runModal() {
        case .alertFirstButtonReturn:  return .background
        case .alertSecondButtonReturn: return .suspend
        case .alertThirdButtonReturn:  return .shutdown
        default:                       return nil
        }
    }

    // MARK: - Boot at startup

    /// Install/remove the login LaunchAgent to match whether any profile wants
    /// startup boot. Called at launch and whenever a profile is saved.
    @MainActor func reconcileBootLaunchAgent() {
        BootLaunchAgent.reconcile(
            wantsStartupBoot: !ClientOnlyMode.isOn && profiles.contains { $0.bootAtStartup },
            agentExecutable: Bundle.main.executableURL)
    }

    /// Boot every profile flagged `bootAtStartup`, detached (window-less). Only
    /// the headless login agent does this: the GUI doesn't auto-boot when the
    /// user opens it, and gating to the one process that the LaunchAgent starts
    /// avoids two agents racing to boot the same profile onto the same disk.
    @MainActor func bootFlaggedProfilesAtStartup() {
        guard headless else { return }
        for profile in profiles where profile.bootAtStartup {
            guard runningSessions[profile.id] == nil else { continue }
            FileHandle.standardError.write(Data(
                "[boot] starting '\(profile.name)' at login\n".utf8))
            // `detached: true` boots window-less and leaves the app in its
            // `.accessory` (menu-bar-only) state — without it the unified window
            // pops up at login and promotes the app to a regular Dock app.
            launch(profile, detached: true)
            detachAfterBoot(profile.id)   // belt-and-suspenders; no window to close now
        }
    }

    /// Once the session for `id` registers, close its (possibly never-shown)
    /// window so the VM runs detached in the background. No-op if already
    /// detached. Used by start-in-background launches and login boots.
    @MainActor private func detachAfterBoot(_ id: Profile.ID) {
        Task { @MainActor in
            for _ in 0..<600 {   // up to ~60s for the first boot to register
                if runningSessions[id] != nil { break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            if let win = profileWindows[id] { win.close() }
        }
    }

    /// Quit once `closing` was the last window, when nothing on this Mac needs
    /// the app to stay up. Client only: always (there's nothing local). A full
    /// install quits only from a closing fat-client window, and only with no
    /// VM running here and no scheduled automation that would need the app
    /// to fire it — otherwise it stays in the menu bar as before. Remote
    /// Access alone doesn't keep it up.
    /// Whether closing the last window quits: never while something runs
    /// here. This Mac counts: its agents run under the app's embedded
    /// Sidecar, which the quit stops -- closing the last remote mirror quit
    /// with local sessions live and cut them off (Finding: "Closing the last
    /// remote mirror quits while This Mac is serving agents"). A client-only
    /// install runs no VM or schedule, but can serve This Mac too.
    nonisolated static func lastWindowCloseQuits(clientOnly: Bool, vmsRunning: Bool, browserVMsRunning: Bool,
                                                 automationsEnabled: Bool, thisMacServing: Bool) -> Bool {
        if thisMacServing { return false }
        if clientOnly { return true }
        return !vmsRunning && !browserVMsRunning && !automationsEnabled
    }

    @MainActor private func quitIfNothingLeft(closing: NSWindow) {
        guard !headless else { return }
        let fromMirror = closing is RemoteHostWindow
        guard ClientOnlyMode.isOn || fromMirror else { return }
        // After the close has finished, so the window (and its sheets) are gone.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.quitPhase == .idle else { return }
            let windowLeft = NSApp.windows.contains {
                $0 !== closing && $0.isVisible && $0.sheetParent == nil
                    && $0.styleMask.contains(.titled) && !($0 is NSPanel)
            }
            guard !windowLeft else { return }
            guard Self.lastWindowCloseQuits(
                clientOnly: ClientOnlyMode.isOn,
                vmsRunning: !self.runningSessions.isEmpty,
                browserVMsRunning: self.anyBrowserVMsRunning,
                automationsEnabled: self.scheduledAutomationStore.automations.contains(where: \.enabled),
                thisMacServing: LocalMachineHost.shared.servesFromThisApp)
            else { return }
            AppLog.stamp("quit: last window closed with nothing running here")
            self.requestQuit(source: "last window closed")
        }
    }

    func windowWillClose(_ notification: Notification) {
        guard let win = notification.object as? NSWindow else { return }
        if win === sysopsWindow {
            sysopsWindow = nil
            return
        }
        // Fat-client mirror window: drop the retained window + stop its poller.
        if let rw = win as? RemoteHostWindow {
            remoteHostWindows[rw.controller.host.id] = nil
            updateActivationPolicy()
            quitIfNothingLeft(closing: win)
            return
        }
        if win === remoteConnectWindow {
            remoteConnectWindow = nil
            quitIfNothingLeft(closing: win)
            return
        }
        if win === preferencesWindow {
            preferencesWindow = nil
            quitIfNothingLeft(closing: win)
            return
        }
        // Registration throwaway window: route to its own teardown (destroys
        // the scratch VM + dir) instead of the normal per-profile session
        // cleanup, which would suspend/save state and could terminate the app.
        if let reg = claudeRegistration, win === reg.window {
            teardownClaudeRegistration(reason: .windowClosed)
            return
        }
        if win === mainWindow {
            mainWindow = nil
            // Client only's "Set Up Agents on This Mac…" left unfinished: still
            // client only (only finishing leaves it), so This Mac, which the
            // wizard may have turned on, goes off again.
            if ClientOnlyMode.isOn, onboarding != nil {
                onboarding?.agentsModel?.stopPolling()
                onboarding = nil
                LocalMachineHost.shared.endForClientOnly()
            }
            updateActivationPolicy()
            quitIfNothingLeft(closing: win)
            return
        }
        if win === credentialApprovalsWindow {
            credentialApprovalsWindow = nil
            return
        }
        if win === securityTimelineWindow {
            securityTimelineWindow = nil
            return
        }
        if win === inferenceLogWindow {
            inferenceLogWindow = nil
            return
        }
        if win === traceInspectorWindow {
            traceInspectorWindow = nil
            return
        }
        if win === enrollmentWindow {
            enrollmentWindow = nil
            return
        }
        if win === unifiedWindow {
            // The ephemeral browser VM is window-scoped and disposable — tear
            // it down (unlike the workspace VMs, which detach and keep running).
            unifiedWindow?.teardownBrowserVM()
            // Closing the shared window detaches every hosted VM to the
            // background (persistent-agent model): the VMs keep running and are
            // reattachable via the menu bar / `vm attach`. Per-VM stop happens
            // via the sidebar's × control, not by closing the whole window.
            let ids = panes.values
                .filter { $0.host === unifiedWindow }
                .map { $0.profile.id }
            for id in ids { detachSession(id) }
            updateActivationPolicy()
            return
        }
        if let session = win as? TabbedSessionWindow {
            // Re-dock in flight: the pane was already handed back to the unified
            // window. Don't touch the VM — just forget the popped-out window.
            if session.redocking {
                profileWindows.removeValue(forKey: session.profile.id)
                updateActivationPolicy()
                return
            }
            // Always tear down the window UI + snapshot tabs (so a reattaching
            // window rebuilds the bar against the kittys still alive in the
            // guest). Then act on the VM per the resolved close action.
            let id = session.profile.id
            if runningSessions[id] != nil {
                runningSessions[id]?.lastTabsSnapshot = session.snapshotTabs()
            }
            session.sandbox = nil
            profileWindows.removeValue(forKey: id)
            unregisterPane(id, ifMatches: session.pane)
            // `.background` (and a programmatic close, closeIntent == nil) leave
            // the VM running, detached. `.suspend` / `.shutdown` stop it via the
            // explicit stop path. `.ask` was already resolved in
            // windowShouldClose, so it never reaches here.
            switch session.closeIntent {
            case .suspend, .shutdown:
                if let action = session.closeIntent, runningSessions[id]?.stopping != true {
                    requestStopSession(id, action: action)
                }
            case .background, .ask, .none:
                break
            }
            session.closeIntent = nil
            refreshSidebar()
            updateStatusMenu()
            updateActivationPolicy()
        }
    }
}
