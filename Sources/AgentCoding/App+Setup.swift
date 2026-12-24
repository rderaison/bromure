import ArgumentParser
import Cocoa
import Crypto
import Foundation
import IOKit
import SandboxEngine
import Sparkle
import SwiftUI
@preconcurrency import Virtualization

// First run: the base image's install and its windows.

extension ACAppDelegate {
    // MARK: - Screen wiring

    /// The setup/progress window (`mainWindow`). Created by the first-run
    /// path at launch; re-created on demand when an update or postinstall
    /// flow starts from the unified home, where no setup window exists.
    func ensureInstallWindow() {
        if mainWindow != nil { return }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 500),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered, defer: false
        )
        window.title = "Bromure Agentic Coding"
        window.delegate = self
        window.titlebarAppearsTransparent = false
        // See TabbedSessionWindow for the same fix: AppKit's window
        // close animator can over-release captured block ivars when
        // SwiftUI tears the contentView down concurrently (most
        // visible when the user closes this window mid-rebuild while
        // the InitProgressModel is still updating).
        window.animationBehavior = .none
        // We hold a strong reference (`self.mainWindow = window`).
        // NSWindow defaults to `isReleasedWhenClosed = true` for
        // non-controller windows, which would autorelease the window
        // on close and double-free it against our strong ref —
        // crashing in the next autorelease pool drain. Disable.
        window.isReleasedWhenClosed = false
        window.center()
        window.makeKeyAndOrderFront(nil)
        self.mainWindow = window
    }

    func renderSetup() {
        guard let win = mainWindow else { return }
        win.title = "Bromure Agentic Coding"
        // Same ordering trap as renderPicker: must swap content view
        // first, otherwise the InitializingView's autolayout
        // constraints + contentMinSize=560 (set in renderInitializing)
        // pin the window above the 540 we want here. Cancel-during-
        // bake therefore left the welcome screen oversized.
        let model = onboarding ?? OnboardingWizardModel(needsImage: !imageManager.hasBaseImage)
        // Debug: jump straight to a wizard step so the later screens can be
        // inspected without a real install (sibling of BROMURE_DEBUG_EDITOR).
        if onboarding == nil,
           let want = ProcessInfo.processInfo.environment["BROMURE_DEBUG_WIZARD"] {
            switch want {
            case "scan": model.step = .scanOffer
            case "pick": model.beginScan()
            case "models": model.step = .models
            case "done": model.step = .done
            default: break
            }
        }
        if onboarding == nil, model.purpose == .firstRun { Task { await CloudAccount.shared.refreshOffer(); await CloudAccount.shared.refresh() } }
        onboarding = model
        win.contentView = NSHostingView(rootView: OnboardingWizardView(
            model: model,
            installProgress: initProgress,
            onStartInstall: { [weak self] in self?.startInit(fromWizard: true) },
            onCancelInstall: { [weak self] in self?.renderSetup() },
            onFinish: { [weak self] findings in self?.finishOnboarding(findings) },
            onDone: { [weak self] in self?.leaveOnboarding() },
            onClientOnly: { [weak self] in self?.enterClientOnlyMode() },
            onOpenCloud: { [weak self] in self?.leaveOnboarding(); self?.promptConnectRemoteHost() },
            modelsHooks: wizardModelsHooks(),
            onCancelSignIn: { [weak self] in self?.cancelWizardSignIn() },
            onDismissSignIn: { [weak self] in self?.onboarding?.signIn = nil }))
        win.contentMinSize = .zero
        // Wider than the old welcome pane: the wizard is a two-column
        // setup-assistant layout (artwork rail + content) with a button bar.
        win.setContentSize(NSSize(width: OnboardingWizardView.contentSize.width,
                                  height: OnboardingWizardView.contentSize.height))
        win.center()
    }

    private func renderInitializing(
        title: String = NSLocalizedString("Building base image", comment: "setup window"),
        subtitle: String = NSLocalizedString("This is the one-time install. Don't close the window.", comment: "setup window")
    ) {
        guard let win = mainWindow else { return }
        win.title = "Bromure Agentic Coding — Setup"
        // Sized to the InitializingView's intrinsic layout (header +
        // status pill + 280pt fixed console + footer + paddings). The
        // user can collapse the console disclosure to shrink further.
        let style = win.styleMask.union(.resizable)
        win.styleMask = style
        win.setContentSize(NSSize(width: 640, height: 480))
        win.contentMinSize = NSSize(width: 560, height: 240)
        win.center()
        win.contentView = NSHostingView(rootView: InitializingView(
            model: initProgress,
            title: title,
            subtitle: subtitle,
            onCancel: { [weak self] in self?.renderSetup() }
        ))
    }

    func startInit(force: Bool = false, buildLocal: Bool = false,
                           freshDownload: Bool = false, fromWizard: Bool = false) {
        // Note: we do NOT delete the version stamp here even when
        // force == true. The stamp gates whether existing sessions
        // can launch from the old image — wiping it would brick the
        // image the moment the user clicks "Rebuild Now". Both install
        // paths use .partial files and only swap + rewrite the stamp
        // when the new image is fully in place.
        initProgress.reset()
        armLocalNetworkWarning()
        ensureInstallWindow()
        // The user's customize script, read now: it rides every full build
        // (a rebuild, an image update) so their tools survive it.
        let customize = BaseImageCustomize.load()
        imageManager.customizeScript = customize.script
        if let problem = customize.problem { initProgress.noteHostProgress(problem) }
        // Driven by the wizard, the install runs inside its Install step (the
        // rail keeps the user oriented); the standalone installer view is for
        // rebuilds and CLI-started installs.
        if !fromWizard { renderInitializing() }

        // The SSH front door stays up through a rebuild or an update (see
        // startRemoteAccessIfNeeded); a first install starts it once done.
        installTask = Task { @MainActor in
            defer {
                self.installTask = nil
                // Started only if it isn't up: a start restarts the server,
                // dropping every remote client again.
                if !RemoteAccessServer.shared.isRunning { self.startRemoteAccessIfNeeded() }
            }
            // High-level checkpoints: drive the status pill + weighted
            // progress bar + bookmark the console log with a leading
            // marker so they're easy to find in the firehose.
            let progressCB: (String) -> Void = { msg in
                Task { @MainActor in
                    // Suppress updates after cancellation — the hosted
                    // SwiftUI view is being torn down on the same run
                    // loop tick and we don't want the observation chain
                    // over-releasing.
                    guard self.installTask != nil else { return }
                    self.initProgress.noteHostProgress(msg)
                }
            }
            // Raw guest serial bytes — append as-is so timing and apt's
            // progress lines look the same as on stderr.
            let outputCB: (String) -> Void = { chunk in
                Task { @MainActor in
                    guard self.installTask != nil else { return }
                    self.initProgress.appendLog(chunk)
                }
            }
            do {
                if buildLocal {
                    try await self.buildBaseImageLocally(
                        force: force, progress: progressCB, output: outputCB)
                } else {
                    do {
                        try await self.imageManager.downloadBaseImage(
                            fresh: freshDownload, progress: progressCB, output: outputCB)
                    } catch let error where UbuntuImageManager.isDownloadSideFailure(error) {
                        // No prebuilt image reachable (offline, CDN
                        // outage, bad artifact) — the one class of
                        // failure where a local build is a genuine
                        // remedy. Never fall back silently: from the
                        // user's perspective the download may have just
                        // "finished" (checksum/expansion failures land
                        // after the transfer), and rolling straight into
                        // a 10-minute Alpine + debootstrap bake reads as
                        // the download restarting itself.
                        guard self.confirmLocalBuildFallback(for: error) else {
                            throw error
                        }
                        progressCB("Download unavailable (\(error.localizedDescription)) — building locally instead…")
                        try await self.buildBaseImageLocally(
                            force: force, progress: progressCB, output: outputCB)
                    }
                    // Anything else — the postinstall VM failing, disk
                    // space, cancellation — propagates: the local bake
                    // runs the same machinery and would fail the same
                    // way, ten minutes later.
                }
                self.initProgress.stop()
                self.initProgress.isRunning = false
                FileHandle.standardError.write(Data(
                    "[init] line count: \(self.initProgress.linesSeen)\n".utf8))
                self.profiles = self.store.loadAll()
                // Base image is ready — close the installer window and open the
                // unified home (the standalone picker is gone).
                // Driven by the wizard: stay in the window and move to the
                // credential-scan offer instead of dropping the user at home.
                if fromWizard, let wizard = self.onboarding {
                    wizard.step = .scanOffer
                    self.renderSetup()
                    return
                }
                if let w = self.mainWindow { w.close() }
                self.mainWindow = nil
                self.showUnifiedWindowAsHome()
                if self.profiles.isEmpty { self.openEditorWindow(editing: nil) }
            } catch {
                self.initProgress.stop()
                self.initProgress.isRunning = false
                self.initProgress.error = error.localizedDescription
                // The bake's NAT path can't be repaired mid-flight — we
                // need to tear it down, kickstart vmnet, and start over.
                if case UbuntuImageError.noGuestNetwork = error {
                    await self.presentBakeNetworkHealerPrompt(force: force)
                }
            }
        }
    }

    /// The prebuilt-image download failed. Offer the local bake — with
    /// the actual error front and center — instead of starting it
    /// silently.
    private func confirmLocalBuildFallback(for error: Error) -> Bool {
        let alert = NSAlert()
        alert.messageText = NSLocalizedString("Image download failed", comment: "")
        alert.informativeText = String(
            format: NSLocalizedString(
                "%@\n\nBromure can build the image locally instead (~10 min, same result).",
                comment: "Base-image download failed; offer the local build"),
            error.localizedDescription)
        alert.addButton(withTitle: NSLocalizedString("Build Locally", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Local build with the img-catalog postinstall steps applied on top —
    /// the fallback when the prebuilt-image download isn't available, and
    /// the explicit "Rebuild Locally" menu path. A new installation runs
    /// every step without an extra prompt: the setup screen the user
    /// clicked through is the consent for the initial set.
    private func buildBaseImageLocally(
        force: Bool,
        progress: @escaping (String) -> Void,
        output: @escaping (String) -> Void
    ) async throws {
        var catalog = ImageCatalogStore.shared.remote()
        if catalog == nil { catalog = await ImageCatalogStore.shared.refresh() }
        let steps = (catalog ?? ImageCatalogStore.shared.effective()).baseImageSteps()
        try await imageManager.createBaseImage(
            progress: progress,
            output: output,
            force: force,
            postinstallSteps: steps
        )
    }

    /// Run user-accepted postinstall steps against the existing base
    /// image, reusing the install progress window. The image is amended
    /// on an APFS clone and swapped atomically, so sessions launched
    /// meanwhile keep a bootable base.
    func startPostinstall(_ steps: [PostinstallStep]) {
        initProgress.reset()
        armLocalNetworkWarning()
        ensureInstallWindow()
        renderInitializing(
            title: NSLocalizedString("Installing recommended packages", comment: "setup window"),
            subtitle: NSLocalizedString("The base image is being amended. Existing workspaces keep working.", comment: "setup window")
        )
        NSApp.activate(ignoringOtherApps: true)

        // The SSH front door stays up, as in startInit: the image being
        // amended is swapped in whole, and a boot mid-swap is refused.
        installTask = Task { @MainActor in
            defer {
                self.installTask = nil
                if !RemoteAccessServer.shared.isRunning { self.startRemoteAccessIfNeeded() }
            }
            do {
                try await self.imageManager.applyPostinstallSteps(
                    steps,
                    progress: { msg in
                        Task { @MainActor in
                            guard self.installTask != nil else { return }
                            self.initProgress.noteHostProgress(msg)
                        }
                    },
                    output: { chunk in
                        Task { @MainActor in
                            guard self.installTask != nil else { return }
                            self.initProgress.appendLog(chunk)
                        }
                    }
                )
                self.initProgress.stop()
                self.initProgress.isRunning = false
                if let w = self.mainWindow { w.close() }
                self.mainWindow = nil
            } catch {
                self.initProgress.stop()
                self.initProgress.isRunning = false
                self.initProgress.error = error.localizedDescription
            }
        }
    }

    @MainActor
    /// The installer VM couldn't reach Bromure on this Mac (its package
    /// proxy). On Sequoia that's the Local Network privilege — or its VM
    /// routes going stale — so say what to do; the install carries on
    /// downloading directly. macOS 26 no longer gates the VM's private
    /// interface this way, so nothing to say there.
    private func armLocalNetworkWarning() {
        initProgress.onHostProxyUnreachable = { [weak self] in
            guard ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 15,
                  let self, let win = self.mainWindow else { return }
            let alert = NSAlert()
            alert.messageText = NSLocalizedString(
                "Bromure Needs Local Network Access", comment: "installer alert")
            alert.informativeText = NSLocalizedString(
                "The installer couldn't reach Bromure on this Mac. On macOS Sequoia, allow Bromure Agentic Coding in System Settings › Privacy & Security › Local Network.\n\nThe install carries on, downloading directly. If the switch is already on, turn it off and on again, or restart your Mac — Sequoia's virtual-machine networking can get stuck until then.",
                comment: "installer alert")
            alert.alertStyle = .warning
            alert.addButton(withTitle: NSLocalizedString("Open Local Network Settings", comment: "installer alert"))
            alert.addButton(withTitle: NSLocalizedString("OK", comment: ""))
            // A sheet, not runModal: the install keeps running under it.
            alert.beginSheetModal(for: win) { response in
                guard response == .alertFirstButtonReturn,
                      let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork")
                else { return }
                NSWorkspace.shared.open(url)
            }
        }
    }

    private func presentBakeNetworkHealerPrompt(force: Bool) async {
        let alert = NSAlert()
        alert.messageText = NSLocalizedString(
            "Network Issue During Base-Image Build", comment: "")
        alert.informativeText = NSLocalizedString(
            "The installer VM didn't get a network address from macOS's shared networking (vmnet). The base-image build needs internet access to download packages.",
            comment: ""
        ) + "\n\n" + NSLocalizedString(
            "Bromure can restart the macOS networking daemons and try the build again. You'll be asked for your password.",
            comment: ""
        )
        alert.alertStyle = .warning
        alert.addButton(withTitle: NSLocalizedString("Repair and Retry", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            let ok = await NetworkHealer.shared.repair(.both)
            guard ok else {
                let failed = NSAlert()
                failed.messageText = NSLocalizedString(
                    "Network Repair Cancelled", comment: "")
                failed.informativeText = NSLocalizedString(
                    "The repair was cancelled or failed. Try again from the menu.",
                    comment: "")
                failed.alertStyle = .warning
                failed.addButton(withTitle: NSLocalizedString("OK", comment: ""))
                failed.runModal()
                return
            }
            startInit(force: force)
        default:
            return
        }
    }

    @objc func rebuildBaseImageAction(_ sender: Any?) {
        switch RebuildBaseImageWindow.run() {
        case (.download, let fresh)?: startInit(force: true, freshDownload: fresh)
        case (.local, _)?:            startInit(force: true, buildLocal: true)
        case nil:                     break
        }
    }

    /// Non-blocking nag shown on each launch when the on-disk base image
    /// is older than what's available — either the app ships a newer
    /// `imageVersion`, or img-catalog.json published a newer image
    /// (`catalogVersion`). "Later" dismisses for this launch only — we'll
    /// ask again next time the app starts so the user keeps the option
    /// without being blocked from running stale images.
    @discardableResult
    func promptBaseImageUpdate(catalogVersion: String? = nil) async -> Bool {
        let alert = NSAlert()
        let installed = imageManager.installedImageVersion ?? "?"
        let target = catalogVersion ?? UbuntuImageManager.imageVersion
        alert.messageText = NSLocalizedString("Base image update available", comment: "")
        alert.informativeText = String(
            format: NSLocalizedString(
                "Your base image is at version %@ but version %@ is available. The current image still works — updating downloads the new prebuilt image (a few GB; local rebuild as fallback) and re-applies the recommended packages.",
                comment: ""),
            installed, target)
        alert.addButton(withTitle: NSLocalizedString("Update Now", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Later", comment: ""))
        guard await presentStartupPrompt(alert) == .alertFirstButtonReturn else { return false }
        startInit(force: true)
        return true
    }

    /// A prompt raised at startup, as a sheet on the home window and never a
    /// modal run from a main-actor task: a modal loop entered from inside the
    /// main queue holds every other main-queue job — the control socket, an
    /// automation's or a task's boot of a workspace — until someone at the
    /// Mac dismisses it, and a server nobody is looking at then reads as
    /// "the workspace did not boot in time". Headless: nobody to ask, so
    /// "Later".
    func presentStartupPrompt(_ alert: NSAlert) async -> NSApplication.ModalResponse {
        guard !headless else { return .alertSecondButtonReturn }
        let window: NSWindow = (unifiedWindow as NSWindow?) ?? mainWindow ?? ensureUnifiedWindow()
        return await alert.beginSheetModal(for: window)
    }

    /// Consent gate for postinstall steps published in img-catalog.json
    /// after this image was installed. They run as root inside the base
    /// image, so nothing executes until the user explicitly accepts.
    /// "Later" asks again next launch; "Skip Permanently" never asks about
    /// these again (Workspaces › Base Image… still installs them).
    func promptNewPostinstallSteps(_ steps: [PostinstallStep]) async -> Bool {
        let alert = NSAlert()
        let list = steps.map { "• \($0.description)" }.joined(separator: "\n")
        alert.messageText = NSLocalizedString("New recommended packages", comment: "")
        alert.informativeText = String(
            format: NSLocalizedString(
                "New packages are recommended to be installed:\n\n%@\n\nBromure installs them into the base image (a few minutes, in the background VM). Then you choose which workspaces move to it, and which keep running as they are.",
                comment: ""),
            list) + "\n\n" + NSLocalizedString(
                "To install only some of them, or later, use Workspaces › Base Image…",
                comment: "new packages prompt: where to pick steps")
        alert.addButton(withTitle: NSLocalizedString("Install", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Later", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Skip Permanently", comment: "new packages prompt: never ask about these steps again"))
        switch await presentStartupPrompt(alert) {
        case .alertFirstButtonReturn:
            startPostinstall(steps)
            return true
        case .alertThirdButtonReturn:
            PostinstallSkips().skip(steps.map(\.uuid))
            AppLog.stamp("postinstall: skipped for good: \(steps.map(\.uuid).joined(separator: ","))")
            return false
        default:
            return false
        }
    }

    /// Whether a base-image install or amendment is running.
    var isInstallingBaseImage: Bool { installTask != nil }
    /// The base image version on disk (its stamp), nil without one.
    func currentBaseVersion() -> String? { readCurrentBaseVersion() }

    /// Base Image details' "Install Selected": the steps go into the base
    /// image, come off the skip list once the image has them, and then --
    /// as after the startup prompt -- the user picks which workspaces move
    /// to it. A failed or cancelled install leaves them skipped as they were.
    @MainActor func installPostinstallStepsNow(_ steps: [PostinstallStep]) async {
        guard installTask == nil, !steps.isEmpty, imageManager.hasBaseImage else { return }
        let before = readCurrentBaseVersion()
        startPostinstall(steps)
        await installTask?.value
        PostinstallSkips().unskip(PostinstallSkips.installed(
            steps.map(\.uuid), applied: imageManager.loadImageState()?.appliedStepUUIDs ?? []))
        if let after = readCurrentBaseVersion(), after != before {
            await chooseWorkspacesForNewBase(after)
        }
    }
}
