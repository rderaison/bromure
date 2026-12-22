import Cocoa
import Foundation
import SandboxEngine
import BrowserBridges
import SwiftUI

extension GUIAppDelegate {
    // MARK: - Phishing Consent

    func showPhishingConsent(onAccepted: @escaping () -> Void) {
        let serverURLString = UserDefaults.standard.string(forKey: PhishingAnalysisBridge.serverURLKey)
            ?? PhishingAnalysisBridge.defaultServerBaseURL.absoluteString
        let serverHost = URL(string: serverURLString)?.host ?? serverURLString

        let consentView = PhishingConsentView(
            serverHost: serverHost,
            onAccept: { [weak self] in
                UserDefaults.standard.set(true, forKey: "phishingConsentAccepted")
                DispatchQueue.main.async {
                    self?.consentWindow?.orderOut(nil)
                    self?.consentWindow = nil
                    onAccepted()
                }
            },
            onDecline: { [weak self] in
                DispatchQueue.main.async {
                    self?.consentWindow?.orderOut(nil)
                    self?.consentWindow = nil
                }
            }
        )

        let hostingView = NSHostingView(rootView: consentView)
        let window = NSWindow(
            contentRect: .zero,
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = hostingView
        window.title = NSLocalizedString("AI Phishing Detection", comment: "")
        window.animationBehavior = .none
        window.center()
        window.makeKeyAndOrderFront(nil)
        self.consentWindow = window
    }

    // MARK: - WARP EULA

    func showWarpEULA(onAccepted: @escaping () -> Void) {
        let eulaView = WarpEULAView(
            onAccept: { [weak self] in
                UserDefaults.standard.set(true, forKey: "warpEULAAccepted")
                UserDefaults.standard.set(true, forKey: "vm.enableWarp")
                DispatchQueue.main.async {
                    self?.eulaWindow?.orderOut(nil)
                    onAccepted()
                }
            },
            onDecline: { [weak self] in
                UserDefaults.standard.set(false, forKey: "vm.enableWarp")
                DispatchQueue.main.async {
                    self?.eulaWindow?.orderOut(nil)
                }
            }
        )

        let hostingView = NSHostingView(rootView: eulaView)
        let window = NSWindow(
            contentRect: .zero,
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = hostingView
        window.title = NSLocalizedString("Cloudflare WARP Terms of Service", comment: "")
        window.animationBehavior = .none
        window.center()
        window.makeKeyAndOrderFront(nil)
        self.eulaWindow = window
    }

    // MARK: - Windows

    /// Progress window for first-run setup, image rebuilds and warm-up.
    /// Never shown once the pool is ready — browser windows open directly.
    func showSetupWindow() {
        if let setupWindow, setupWindow.isVisible {
            setupWindow.makeKeyAndOrderFront(nil)
            return
        }

        let hostingView = NSHostingView(rootView: MainView(state: state))
        // Full-size content: MainView lays itself out under the titlebar,
        // so don't let the hosting view inset it (or size the window for)
        // the titlebar's safe area.
        hostingView.safeAreaRegions = []
        let window = NSWindow(
            contentRect: .zero,
            styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.contentView = hostingView
        window.title = "Bromure"
        // The brand rail runs up under the traffic lights; MainView pads
        // its content clear of them.
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.center()
        window.makeKeyAndOrderFront(nil)

        window.isReleasedWhenClosed = false
        window.delegate = self
        self.setupWindow = window
    }

    /// Reuse the initial boot animation without changing global setup state.
    func showBrowserStartingWindow() -> NSWindow {
        let view = NSHostingView(rootView: StartingPanel())
        view.safeAreaRegions = []
        let window = NSWindow(contentRect: .zero,
            styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        window.contentView = view
        window.title = "Bromure"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.center()
        window.makeKeyAndOrderFront(nil)
        return window
    }

    /// `BROMURE_DEBUG_SETUP_SHOT=<path.png>` (with BROMURE_DEBUG_SETUP_UI)
    /// writes the setup window's content to a PNG once it has settled.
    func snapshotSetupWindowIfRequested() {
        guard let path = ProcessInfo.processInfo.environment["BROMURE_DEBUG_SETUP_SHOT"] else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let view = self?.setupWindow?.contentView,
                  let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
            view.cacheDisplay(in: view.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: path))
        }
    }

    func hideSetupWindow() {
        setupWindow?.orderOut(nil)
        setupWindow = nil
    }

    @MainActor @objc func showSettings(_ sender: Any?) {
        if let settingsWindow, settingsWindow.isVisible {
            settingsWindow.makeKeyAndOrderFront(nil)
            return
        }

        let settingsView = SettingsView(state: state)
        let hostingView = NSHostingView(rootView: settingsView)

        let window = NSWindow(
            contentRect: .zero,
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = hostingView
        window.title = NSLocalizedString("Settings", comment: "")
        window.center()
        window.makeKeyAndOrderFront(nil)

        self.settingsWindow = window
    }
}
