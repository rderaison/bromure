import Cocoa
import Foundation
import SandboxEngine
import BrowserBridges
import SwiftUI

extension BrowserSession {
    /// Update the VPN titlebar button to reflect the current WARP state.
    func updateWarpButton(state: VPNConnectionState) {
        guard let button = warpButton else { return }
        switch state {
        case .connected:
            stopWarpPulse()
            button.image = NSImage(systemSymbolName: "powerplug.fill", accessibilityDescription: "VPN Connected")
            button.contentTintColor = .systemGreen
            button.alphaValue = 1.0
            button.toolTip = "VPN: Connected — click to disconnect"
        case .connecting:
            button.image = NSImage(systemSymbolName: "powerplug.fill", accessibilityDescription: "VPN Connecting")
            button.contentTintColor = .systemOrange
            startWarpPulse()
            button.toolTip = "VPN: Connecting\u{2026}"
        case .disconnected:
            stopWarpPulse()
            button.image = NSImage(systemSymbolName: "powerplug", accessibilityDescription: "VPN Disconnected")
            button.contentTintColor = .secondaryLabelColor
            button.alphaValue = 1.0
            button.toolTip = "VPN: Disconnected — click to connect"
        case .notInstalled:
            stopWarpPulse()
            button.image = NSImage(systemSymbolName: "powerplug", accessibilityDescription: "VPN Not Available")
            button.contentTintColor = .systemRed
            button.alphaValue = 1.0
            button.toolTip = "VPN: WARP not installed in this VM"
            button.isEnabled = false
        case .error(let msg):
            stopWarpPulse()
            button.image = NSImage(systemSymbolName: "powerplug", accessibilityDescription: "VPN Error")
            button.contentTintColor = .systemOrange
            button.alphaValue = 1.0
            button.toolTip = "VPN Error: \(msg)"
            // Show an alert so the user notices the error
            if let window = button.window {
                let alert = NSAlert()
                alert.messageText = "VPN Connection Failed"
                alert.informativeText = msg
                alert.alertStyle = .warning
                alert.addButton(withTitle: "OK")
                alert.beginSheetModal(for: window)
            }
        case .unknown:
            stopWarpPulse()
            button.image = NSImage(systemSymbolName: "powerplug", accessibilityDescription: "VPN Status")
            button.contentTintColor = .secondaryLabelColor
            button.alphaValue = 1.0
            button.toolTip = "VPN: checking\u{2026}"
        }
    }

    private func startWarpPulse() {
        guard warpPulseTimer == nil else { return }
        warpPulseTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { [weak self] _ in
            guard let self, let button = self.warpButton else { return }
            DispatchQueue.main.async {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.5
                    button.animator().alphaValue = button.alphaValue > 0.5 ? 0.3 : 1.0
                }
            }
        }
    }

    private func stopWarpPulse() {
        warpPulseTimer?.invalidate()
        warpPulseTimer = nil
    }

    /// Called by the app delegate when the VPN button is clicked.
    func toggleWarp() {
        MainActor.assumeIsolated {
            vpnBridge?.toggle()
        }
    }

    /// Toggle trace recording on/off. No-op when cloud trace is enforced by
    /// managed policy — in that case the record button is disabled upstream
    /// too, but we guard here as well to stay safe against stray callers.
    func toggleTraceRecording() {
        MainActor.assumeIsolated {
            guard !cloudTraceEnforced, let bridge = traceBridge else { return }
            bridge.isRecording.toggle()
            // Update button appearance
            if let btn = traceRecordButton {
                btn.image = Self.traceButtonImage(recording: bridge.isRecording)
                btn.contentTintColor = bridge.isRecording ? .systemRed : .secondaryLabelColor
                btn.toolTip = bridge.isRecording
                    ? NSLocalizedString("Recording \u{2014} click to pause",
                                        comment: "Trace record button tooltip, recording")
                    : NSLocalizedString("Paused \u{2014} click to start recording",
                                        comment: "Trace record button tooltip, paused")
            }
        }
    }

    /// Build the leading-titlebar banner that advertises mandatory corporate
    /// recording. Red-tinted, persistent, and impossible to miss — that's the
    /// point. Click-through opens a popover explaining what's captured.
    static func makeManagedRecordingBanner(orgSlug: String) -> NSView {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 28))
        let icon = NSImageView(image: NSImage(
            systemSymbolName: "eye.fill",
            accessibilityDescription: "Session is being recorded")!)
        icon.contentTintColor = .systemRed
        icon.imageScaling = .scaleProportionallyDown
        icon.translatesAutoresizingMaskIntoConstraints = false

        let label = NSTextField(labelWithString: String(
            format: NSLocalizedString("Recording — shared with %@",
                                      comment: "Titlebar banner text on managed recording sessions"),
            orgSlug,
        ))
        label.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        label.textColor = .systemRed
        label.translatesAutoresizingMaskIntoConstraints = false
        label.toolTip = NSLocalizedString(
            "Every request in this window is recorded and sent to your organization's infosec team. This is required by your administrator and cannot be turned off.",
            comment: "Titlebar banner tooltip explaining managed recording",
        )

        host.addSubview(icon)
        host.addSubview(label)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 8),
            icon.centerYAnchor.constraint(equalTo: host.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 14),
            icon.heightAnchor.constraint(equalToConstant: 14),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 4),
            label.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -8),
            label.centerYAnchor.constraint(equalTo: host.centerYAnchor),
        ])
        return host
    }

    /// Build the trace button image: the base symbol with a red recording dot overlay when active.
    static func traceButtonImage(recording: Bool) -> NSImage {
        let symbolName = recording ? "record.circle.fill" : "record.circle"
        let base = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Toggle Recording")!
        guard recording else { return base }

        // Composite the base symbol with a small red dot in the top-right corner
        let size = NSSize(width: 18, height: 18)
        let composed = NSImage(size: size, flipped: false) { rect in
            base.draw(in: rect)
            let dotSize: CGFloat = 6
            let dotRect = NSRect(x: rect.maxX - dotSize - 1, y: rect.maxY - dotSize - 1,
                                 width: dotSize, height: dotSize)
            NSColor.systemRed.setFill()
            NSBezierPath(ovalIn: dotRect).fill()
            return true
        }
        composed.isTemplate = false
        return composed
    }

    /// Show the trace viewer window.
    func showTraceViewer() {
        MainActor.assumeIsolated {
            if let existing = traceWindow, existing.isVisible {
                existing.makeKeyAndOrderFront(nil)
                return
            }
            guard let traceBridge else { return }
            let name = profile?.name ?? "Session"
            let events = traceBridge.traceEvents
            let hostnames = traceBridge.store.distinctHostnames()

            let traceView = TraceView(
                events: events,
                sessionName: name,
                availableHostnames: hostnames,
                onExport: { [weak self] in self?.exportTrace(traceBridge.traceEvents) },
                onExportDB: { [weak self] in self?.exportTraceDB() },
                onClear: { [weak traceBridge] in traceBridge?.clearTrace() },
                onShowFlowGraph: { [weak traceBridge, weak self] in
                    guard let traceBridge else { return }
                    showFlowGraphWindow(
                        events: traceBridge.traceEvents,
                        sessionName: self?.profile?.name ?? "Session"
                    )
                }
            )

            let hostView = NSHostingView(rootView: traceView)
            hostView.setFrameSize(NSSize(width: 1200, height: 700))

            let win = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1200, height: 700),
                styleMask: [.titled, .closable, .resizable, .miniaturizable],
                backing: .buffered,
                defer: false
            )
            win.title = "Session Recording \u{2014} \(name)"
            win.contentView = hostView
            win.contentMinSize = NSSize(width: 800, height: 400)
            win.animationBehavior = .none
            win.isReleasedWhenClosed = false
            win.center()
            win.makeKeyAndOrderFront(nil)
            self.traceWindow = win

            // No live-update via onNewEvent — the trace viewer reads from
            // the SQLite store on demand. Updating the SwiftUI view on every
            // event causes use-after-free crashes when the window is closed
            // while events are still arriving.
            traceBridge.onNewEvent = nil
        }
    }

    private func exportTraceDB() {
        MainActor.assumeIsolated {
            guard let traceBridge else { return }
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.database]
            panel.nameFieldStringValue = "trace-\(profile?.name ?? "session").sqlite"
            panel.canCreateDirectories = true
            guard panel.runModal() == .OK, let url = panel.url else { return }
            try? traceBridge.store.exportDatabase(to: url)
        }
    }

    private func exportTrace(_ events: [TraceEvent]) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "trace-\(profile?.name ?? "session").json"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let data = try? JSONEncoder().encode(events) else { return }
        try? data.write(to: url)
    }

    /// Prompt to save trace data before closing the session.
    /// Returns true if the caller should proceed with closing.
    func promptSaveTraceIfNeeded() -> Bool {
        MainActor.assumeIsolated {
            // Policy-enforced recording has no user-facing local save path —
            // the trace is shipped to the org, not to the user's disk.
            if cloudTraceEnforced { return true }
            guard let traceBridge, !traceBridge.traceEvents.isEmpty else { return true }
            let alert = NSAlert()
            alert.messageText = NSLocalizedString("Save session recording?", comment: "")
            alert.informativeText = String(format: NSLocalizedString("This session captured %lld HTTP requests. Save the recording before closing?", comment: ""), traceBridge.traceEvents.count)
            alert.alertStyle = .informational
            alert.addButton(withTitle: NSLocalizedString("Save\u{2026}", comment: ""))
            alert.addButton(withTitle: NSLocalizedString("Discard", comment: ""))
            alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
            let response = alert.runModal()
            if response == .alertFirstButtonReturn {
                exportTrace(traceBridge.traceEvents)
                return true
            } else if response == .alertSecondButtonReturn {
                return true
            }
            return false // Cancel
        }
    }

    /// Add or remove the camera effects titlebar button.
    func setEffectsButtonVisible(_ visible: Bool) {
        if visible {
            guard effectsAccessory == nil else { return }
            let button = NSButton(
                image: NSImage(systemSymbolName: "sparkles", accessibilityDescription: "Camera Effects")!,
                target: nil,
                action: #selector(GUIAppDelegate.toggleWebcamEffectsAction(_:))
            )
            button.bezelStyle = NSButton.BezelStyle.recessed
            button.toolTip = "Camera Effects"
            let accessory = NSTitlebarAccessoryViewController()
            accessory.view = button
            accessory.layoutAttribute = .trailing
            window.addTitlebarAccessoryViewController(accessory)
            self.effectsAccessory = accessory
        } else {
            if let accessory = effectsAccessory {
                accessory.removeFromParent()
                self.effectsAccessory = nil
            }
        }
    }

    /// Show or bring forward the camera effects panel for this session.
    func showEffectsPanel() {
        // Reuse existing panel to avoid context leaks
        if let panel = effectsPanel {
            panel.makeKeyAndOrderFront(nil)
            return
        }

        let effectsView = LiveWebcamEffectsView(
            effects: webcamEffects,
            webcamDeviceID: webcamDeviceID,
            onEffectsChanged: { [weak self] newEffects in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.webcamEffects = newEffects
                    self.webcamBridge?.updateEffects(newEffects)
                }
            },
            onDismiss: { [weak self] in
                self?.effectsPanel?.orderOut(nil)
            }
        )

        let hostView = NSHostingView(rootView: effectsView)
        hostView.setFrameSize(NSSize(width: 620, height: 680))

        // Use NSWindow (not NSPanel with .utilityWindow) so that
        // NSOpenPanel from .fileImporter can present properly.
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 620, height: 680),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = "Camera Effects"
        win.contentView = hostView
        win.animationBehavior = .none
        win.level = .floating
        win.hidesOnDeactivate = false
        win.center()
        win.makeKeyAndOrderFront(nil)
        self.effectsPanel = win
    }

    @MainActor func installRendererStatus() {
        guard warmVM?.graphicsSession != nil else { return }
        let label = NSTextField(labelWithString: "GPU")
        label.font = .systemFont(ofSize: 11, weight: .medium)
        label.alignment = .center
        label.frame = NSRect(x: 0, y: 0, width: 100, height: 22)
        let accessory = NSTitlebarAccessoryViewController()
        let icon = NSImageView(frame: NSRect(x: 0, y: 0, width: 22, height: 22))
        icon.image = MetalRendererBadge.image()
        icon.setAccessibilityLabel("Metal acceleration enabled")
        let badge = NSStackView(views: [icon, label])
        badge.orientation = .horizontal
        badge.spacing = 4
        badge.frame = NSRect(x: 0, y: 0, width: 100, height: 22)
        accessory.view = badge
        rendererStatusContainer = badge
        rendererStatusIcon = icon
        accessory.layoutAttribute = .trailing
        window.addTitlebarAccessoryViewController(accessory)
        rendererStatusLabel = label
        updateRendererStatus()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, !self.closing else { timer.invalidate(); return }
                self.updateRendererStatus()
            }
        }
        timer.tolerance = 0.3
        rendererStatusTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    @MainActor private func updateRendererStatus() {
        guard let label = rendererStatusLabel else { return }
        rendererStatusContainer?.isHidden = warmVM?.graphicsSession == nil
        rendererStatusIcon?.isHidden = !usesMetalRenderer
        label.isHidden = usesMetalRenderer
        rendererStatusIcon?.toolTip = "Metal GPU acceleration is active for this window."
        if let graphics = warmVM?.graphicsSession {
            label.stringValue = !graphics.isRendererRunning ? "GPU unavailable" : usesMetalRenderer ? "Metal GPU" : "Starting GPU…"
            label.toolTip = graphics.isRendererRunning ? "This window uses the Metal-backed renderer. Choose Use Metal Renderer in the GPU menu or Settings → Hardware for newly opened windows." : "The renderer stopped. Close and reopen this window to restart it."
        } else {
            label.stringValue = ""
            label.isHidden = true
            label.toolTip = nil
        }
    }

    func show() {
        window.center()
        let offset = CGFloat((BrowserSession.windowCount - 1) % 5) * 25
        if offset > 0 {
            var frame = window.frame
            frame.origin.x += offset
            frame.origin.y -= offset
            window.setFrame(frame, display: false)
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        // Auto-open drawer when a file arrives from the guest
        if let model = fileDrawerModel {
            model.onFileFromGuest = { [weak owner = sharedOwner, weak self] in
                Task { @MainActor in
                    let session = owner?.presentationSession ?? self
                    if let session, !session.closing, session.drawerHost?.isHidden == true {
                        session.toggleDrawer()
                    }
                }
            }
        }

    }
}
