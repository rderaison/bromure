import Cocoa
import Foundation
import SandboxEngine
import BrowserBridges
@preconcurrency import Virtualization

extension BrowserSession {
    /// Detach the VM view and disconnect window delegate.
    /// VZVirtualMachineView and NSWindow both require the real main dispatch queue.
    func detachView() {
        guard vmView != nil else { return }
        let work = {
            self.vmView?.virtualMachine = nil
            self.window.contentView = NSView()
            self.window.delegate = nil
            self.vmView = nil
        }
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.sync { work() }
        }
    }

    /// Write a command to the VM's serial pipe. Returns false if the VM is
    /// already dead (pipe broken). Guards against the ObjC NSFileHandle exception
    /// that crashes when writing to a closed pipe.
    @discardableResult
    func serialWrite(_ cmd: String) -> Bool {
        guard let vm = warmVM?.vm, vm.state == .running || vm.state == .paused,
              let input = warmVM?.serialInput.fileHandleForWriting else {
            print("[BrowserSession] serialWrite skipped — VM not running")
            return false
        }
        let fd = input.fileDescriptor
        let data = Array((cmd + "\n").utf8)
        let written = data.withUnsafeBufferPointer { buf -> Int in
            guard let base = buf.baseAddress else { return -1 }
            return Darwin.write(fd, base, buf.count)
        }
        if written < 0 {
            print("[BrowserSession] serialWrite failed — pipe broken")
            return false
        }
        return true
    }

    /// Debug-only root command execution via the hvc0 serial console
    /// (which auto-logs in as root). Fire-and-forget: output is not
    /// captured — redirect to a /tmp/bromure file and read it back via
    /// the shell agent. Exposed through the automation server's
    /// /sessions/{id}/serial endpoint, gated on BROMURE_DEBUG_CLAUDE.
    func debugSerialExec(_ cmd: String) -> Bool {
        serialWrite(cmd)
    }

    /// Flush a persistent profile's disk, then stop the VM, close its pipes and
    /// destroy its disk clone.
    @MainActor private func releaseVM() async {
        if let warm = warmVM, let profile, profile.isPersistent, warm.vm.state == .running,
           serialWrite(ProfileDisk.unmountCommand(profileID: profile.id)) {
            _ = await warm.serialWaiter.probe(for: ProfileDisk.unmountedMarker, timeout: 5)
        }
        // Disconnect the delegate so VZ doesn't call back into us
        warmVM?.vm.delegate = nil
        if let warm = warmVM, !(await VMPool.releaseResources(warm)) {
            print("[shared-window] VM cleanup remains owned until terminal state")
            return
        }
        warmVM = nil
    }

    /// Toggle the file transfer drawer visibility.
    func toggleDrawer() {
        guard let drawerHost, let splitView else { return }
        if drawerHost.isHidden {
            drawerHost.isHidden = false
            var frame = window.frame
            frame.size.width += 280
            window.setFrame(frame, display: true, animate: true)
        } else {
            drawerHost.isHidden = true
            var frame = window.frame
            frame.size.width -= 280
            window.setFrame(frame, display: true, animate: true)
        }
        splitView.adjustSubviews()
    }

    @MainActor func closeSharedView() {
        closing = true
        window.orderOut(nil)
        rendererStatusTimer?.invalidate(); rendererStatusTimer = nil
        cjkInputBridge?.stop(); cjkInputBridge = nil
        scrollBridge?.stop(); scrollBridge = nil
        gestureBridge = nil
        if serviceRoot != nil { tabBridge?.stop(); tabBridge = nil; graphicsOverride?.stop(); graphicsOverride = nil }
        removeKeyMonitors()
        detachView()
        if serviceRoot != nil { warmVM = nil }
        reportClosed()
    }

    /// Tell the app once: a shared VM's first window closes before the VM does.
    @MainActor private func reportClosed() {
        onClosed?(self)
        onClosed = nil
    }

    @MainActor func enableWindowSizeMemory() {
        let defaults = UserDefaults.standard
        let width = defaults.double(forKey: "browser.lastWindowWidth")
        let height = defaults.double(forKey: "browser.lastWindowHeight")
        if width.isFinite, height.isFinite, width >= 800, height >= 600 {
            let visible = (window.screen ?? NSScreen.main)?.visibleFrame.size ?? NSSize(width: 1440, height: 900)
            window.setContentSize(NSSize(width: min(width, visible.width), height: min(height, max(600, visible.height - 50))))
        }
        remembersWindowSize = true
    }

    func closeConfirmedWindow() {
        confirmed = true
        window.performClose(nil)
    }

    @MainActor var hasReleasedVMResources: Bool {
        if warmVM?.resourcesReleased == true { warmVM = nil }
        return warmVM == nil
    }
    var isCleaningUpVMResources: Bool { (serviceRoot ?? self).vmCleanupStarted }
    func markVMResourcesClosing() { vmCleanupStarted = true }
    var hasSharedWindowOwner: Bool { sharedOwner != nil }
    func shutdownSharedWindows() async { await sharedOwner?.shutdown() }
    @MainActor func waitForClosingVMResources() async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 30
        while vmCleanupStarted && !hasReleasedVMResources {
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                throw NSError(domain: "BromureSharedWindows", code: 12,
                              userInfo: [NSLocalizedDescriptionKey: "VM cleanup did not complete"])
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    /// End the session and return once nothing of it is left. The same work
    /// runs once however many callers there are, whatever ended the session:
    /// the window's close button, the guest shutting down, quit, automation.
    @MainActor func teardown() async {
        if let owner = sharedOwner {
            await owner.shutdown()
            return
        }
        await beginTeardown().value
    }

    /// Take the window down now and the VM right after.
    @discardableResult
    @MainActor func beginTeardown() -> Task<Void, Never> {
        if let teardownTask { return teardownTask }
        closing = true
        vmCleanupStarted = true
        // Hidden first, so the user doesn't see a blank window during cleanup.
        window.orderOut(nil)
        let autoSuspend = autoSuspend
        let uploader = cloudTraceUploader
        releaseBridges()
        detachView()
        let task = Task { @MainActor in
            // The last events still make it to analytics.
            async let uploaded: Void? = uploader?.close()
            // A paused guest can't flush its disk.
            await autoSuspend?.stopAndResume()
            await releaseVM()
            _ = await uploaded
            delegateHelper = nil
            reportClosed()
        }
        teardownTask = task
        return task
    }

    /// Stop every channel, observer and timer of the session, and delete the
    /// files it received.
    @MainActor private func releaseBridges() {
        fileDrawerModel?.detach()
        fileDrawerModel = nil
        fileTransferBridge?.stop()
        fileTransferBridge = nil
        credentialBridge?.stop()
        credentialBridge = nil
        phishingAnalysisBridge?.stop()
        phishingAnalysisBridge = nil
        linkSenderBridge?.stop()
        linkSenderBridge = nil
        mtlsReloadBridge?.stop()
        mtlsReloadBridge = nil
        filePickerBridge?.stop()
        filePickerBridge = nil
        vpnBridge?.stop()
        vpnBridge = nil
        if let nrb = networkRefreshBridge {
            HostNetworkWatcher.shared.unregister(nrb)
            nrb.stop()
        }
        networkRefreshBridge = nil
        webcamBridge?.stop()
        webcamBridge = nil
        // Before the CDP bridge: closes the direct wheel socket and
        // stops its reconnect loop, which would otherwise poll the
        // (stopped) pool forever from the retired session.
        pointerBridge?.stop()
        pointerBridge = nil
        scrollBridge?.stop()
        scrollBridge = nil
        gestureBridge = nil
        cdpBridge?.stop()
        cdpBridge = nil
        tabBridge?.stop()
        tabBridge = nil
        nativeTabBar = nil
        removeKeyMonitors()
        shellBridge?.stop()
        shellBridge = nil
        traceBridge?.stop()
        traceBridge = nil
        cloudTraceUploader = nil
        keyboardBridge?.stop()
        keyboardBridge = nil
        cjkInputBridge?.stop()
        cjkInputBridge = nil
        autoSuspend = nil
        rendererStatusTimer?.invalidate()
        rendererStatusTimer = nil
        warpPulseTimer?.invalidate()
        warpPulseTimer = nil
        traceWindow?.orderOut(nil)
        traceWindow = nil
        effectsPanel?.orderOut(nil)
        effectsPanel = nil
    }

    @MainActor private func removeKeyMonitors() {
        for monitor in [nativeChromeKeyMonitor, nativeChromeFlagsMonitor, nativeChromeKeyUpMonitor,
                        keyRepeatFilterMonitor].compactMap({ $0 }) {
            NSEvent.removeMonitor(monitor)
        }
        nativeChromeKeyMonitor = nil
        nativeChromeFlagsMonitor = nil
        nativeChromeKeyUpMonitor = nil
        keyRepeatFilterMonitor = nil
    }
}
