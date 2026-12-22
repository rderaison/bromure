import ArgumentParser
import Cocoa
import Crypto
import Foundation
import IOKit
import SandboxEngine
import Sparkle
import SwiftUI
@preconcurrency import Virtualization

// The menu bar's status item.

extension ACAppDelegate {
    // MARK: - Status-bar item (reachable while detached / accessory)

    /// Stand up the menu-bar item. Created once in `applicationDidFinishLaunching`.
    /// It's the only UI surface once every window is closed and the app has
    /// demoted to `.accessory`, so it must list running sessions + offer Quit.
    @MainActor
    func setupStatusItem() {
        // Client only: nothing runs in the background, so no menu-bar item —
        // the app quits with its last window instead.
        guard statusItem == nil, !ClientOnlyMode.isOn else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            // The app icon's mark (Resources/BromureAC.icon), as a template.
            if let mark = BromureIcons.image("app-mark") {
                let icon = mark.copy() as! NSImage
                let h: CGFloat = 16
                icon.size = NSSize(width: (h * mark.size.width / max(mark.size.height, 1)).rounded(), height: h)
                icon.isTemplate = true
                button.image = icon
            } else {
                button.image = NSImage(systemSymbolName: "shippingbox",
                                       accessibilityDescription: "Bromure Agentic Coding")
                button.image?.isTemplate = true
            }
        }
        statusItem = item
        updateStatusMenu()
    }

    /// The status menu is rebuilt every time it OPENS (menuNeedsUpdate), so
    /// what it shows — the session list and the Remote Access state — is
    /// ground truth at display time, never a stale snapshot. Launch-order
    /// bug this fixes: setupStatusItem() runs before startRemoteAccessIfNeeded()
    /// boots sshd, so a menu baked at setup time showed Remote Access off.
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === statusItem?.menu else { return }
        MainActor.assumeIsolated { updateStatusMenu() }
    }

    /// Rebuild the status-item menu from the current `runningSessions`.
    @MainActor
    func updateStatusMenu() {
        guard let statusItem else { return }
        // Reuse one menu instance (delegate-wired) so menuNeedsUpdate keeps
        // firing on every open; a fresh NSMenu each time would need re-wiring.
        let menu: NSMenu
        if let existing = statusItem.menu {
            menu = existing
            menu.removeAllItems()
        } else {
            menu = NSMenu()
            menu.delegate = self
        }
        let sessions = runningSessions.values
            .filter { $0.kubeClusterID == nil }   // cluster nodes have their own dashboard
            .sorted { $0.profile.name < $1.profile.name }
        if sessions.isEmpty {
            let none = NSMenuItem(title: NSLocalizedString("No running VMs", comment: ""),
                                  action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
        } else {
            for session in sessions {
                let attached = isAttached(session.profileID)
                let title = "\(session.profile.name)\(attached ? "" : " — detached")"
                let header = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                header.isEnabled = false
                menu.addItem(header)

                let reattach = NSMenuItem(
                    title: attached
                        ? NSLocalizedString("    Focus window", comment: "")
                        : NSLocalizedString("    Reattach", comment: ""),
                    action: #selector(statusReattach(_:)), keyEquivalent: "")
                reattach.target = self
                reattach.representedObject = session.profileID.uuidString
                menu.addItem(reattach)

                let stop = NSMenuItem(title: NSLocalizedString("    Shut down", comment: ""),
                                      action: #selector(statusStop(_:)), keyEquivalent: "")
                stop.target = self
                stop.representedObject = session.profileID.uuidString
                menu.addItem(stop)
            }
        }
        menu.addItem(.separator())

        // Remote access (embedded SSH front door) — toggle + where to reach it.
        let remoteOn = RemoteAccessServer.shared.isRunning
        let remote = NSMenuItem(title: NSLocalizedString("Remote Access", comment: ""),
                                action: #selector(statusToggleRemoteAccess(_:)), keyEquivalent: "")
        remote.target = self
        remote.state = remoteOn ? .on : .off
        menu.addItem(remote)
        if remoteOn {
            let reach = NSMenuItem(
                title: String(format: NSLocalizedString("    Bromure is reachable at %@", comment: ""),
                              remoteReachableAddress()),
                action: nil, keyEquivalent: "")
            reach.isEnabled = false
            menu.addItem(reach)
        }
        menu.addItem(.separator())

        let picker = NSMenuItem(title: NSLocalizedString("Open Bromure Agentic Coding", comment: ""),
                                action: #selector(openProfileManagerAction(_:)), keyEquivalent: "")
        picker.target = self
        menu.addItem(picker)
        let quit = NSMenuItem(title: NSLocalizedString("Quit", comment: ""),
                              action: #selector(quitAction(_:)), keyEquivalent: "")
        quit.target = self
        menu.addItem(quit)
        statusItem.menu = menu
    }

    @MainActor @objc private func statusReattach(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let id = UUID(uuidString: raw),
              let session = runningSessions[id] else { return }
        attachWindow(to: session)
    }

    @MainActor @objc private func statusStop(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let id = UUID(uuidString: raw) else { return }
        let action = runningSessions[id]?.profile.closeAction ?? .shutdown
        Task { @MainActor in await self.stopSession(id, action: action) }
    }

    /// Toggle the embedded SSH front door from the menu-bar item.
    @MainActor @objc private func statusToggleRemoteAccess(_ sender: NSMenuItem) {
        let result = remoteAccessApply(["enabled": !RemoteAccessServer.shared.isRunning])
        if let err = result["error"] as? String {
            let alert = NSAlert()
            alert.messageText = NSLocalizedString("Remote Access", comment: "")
            alert.informativeText = err
            alert.runModal()
        }
        updateStatusMenu()
    }
}
