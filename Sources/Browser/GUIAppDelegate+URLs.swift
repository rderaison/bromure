import Cocoa
import Foundation
import SandboxEngine
import SwiftUI

extension GUIAppDelegate {
    // MARK: - Profile Picker for URL

    /// What the user chose in the picker: a Bromure profile or another
    /// browser on the host.
    enum LinkTarget {
        case profile(Profile)
        case externalApp(url: URL, name: String)
    }

    /// Other browsers installed on the host that can open http(s) URLs.
    /// Bromure itself is filtered out. Ordered as macOS returns them
    /// (typically default browser first).
    static func externalBrowsers() -> [(name: String, url: URL)] {
        guard let probe = URL(string: "https://example.com") else { return [] }
        let apps = NSWorkspace.shared.urlsForApplications(toOpen: probe)
        let ourBundleID = Bundle.main.bundleIdentifier ?? "io.bromure.app"
        var out: [(name: String, url: URL)] = []
        for appURL in apps {
            guard let bundle = Bundle(url: appURL) else { continue }
            if bundle.bundleIdentifier == ourBundleID { continue }
            let rawName = FileManager.default.displayName(atPath: appURL.path)
            let name = rawName.hasSuffix(".app") ? String(rawName.dropLast(4)) : rawName
            // Skip other Bromure copies on disk (dev builds, etc.)
            if name.lowercased().contains("bromure") { continue }
            out.append((name: name, url: appURL))
        }
        return out
    }

    /// Shows a modal dialog asking which profile (or external browser) to
    /// use when opening a URL. Returns the chosen target, or nil if the
    /// user cancels.
    func promptTargetForURL(
        _ url: URL,
        profiles: [Profile],
        externals: [(name: String, url: URL)],
    ) -> LinkTarget? {
        let urlString = url.absoluteString
        let truncatedURL = urlString.count > 60
            ? String(urlString.prefix(57)) + "..."
            : urlString

        let alert = NSAlert()
        alert.messageText = NSLocalizedString("Choose where to open this link", comment: "")
        alert.informativeText = String(format: NSLocalizedString("Which application should open %@?", comment: ""), truncatedURL)
        alert.addButton(withTitle: NSLocalizedString("Open", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        alert.alertStyle = .informational

        let containerWidth: CGFloat = 400

        // Target picker — profiles first, then a separator, then other
        // installed browsers. Each menu item's representedObject is a
        // LinkTarget so we can map the selection back without relying
        // on indices across the separator.
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: containerWidth, height: 25), pullsDown: false)
        let menu = popup.menu ?? NSMenu()
        for profile in profiles {
            let colorDot = profile.color.map { Self.colorDot(for: $0) } ?? ""
            let item = NSMenuItem(title: "\(colorDot)\(profile.name)", action: nil, keyEquivalent: "")
            item.representedObject = LinkTarget.profile(profile)
            menu.addItem(item)
        }
        if !externals.isEmpty {
            if !profiles.isEmpty {
                menu.addItem(NSMenuItem.separator())
                let header = NSMenuItem(title: NSLocalizedString("Other browsers", comment: ""), action: nil, keyEquivalent: "")
                header.isEnabled = false
                menu.addItem(header)
            }
            for app in externals {
                let item = NSMenuItem(title: app.name, action: nil, keyEquivalent: "")
                item.image = {
                    let icon = NSWorkspace.shared.icon(forFile: app.url.path)
                    icon.size = NSSize(width: 16, height: 16)
                    return icon
                }()
                item.representedObject = LinkTarget.externalApp(url: app.url, name: app.name)
                menu.addItem(item)
            }
        }
        popup.menu = menu
        // Default-select the first real (profile or external) item, skipping any
        // disabled header row we inserted.
        if let first = menu.items.firstIndex(where: { $0.representedObject != nil }) {
            popup.selectItem(at: first)
        }

        // Full URL label (small, grey, multiline).
        // URLs have no natural word-break points, so insert zero-width spaces
        // after slashes, dots, hyphens, and query/fragment delimiters to let
        // NSTextField wrap at those positions.
        let breakableURL = urlString.flatMap { c -> [Character] in
            if "/.-?&=#".contains(c) { return [c, "\u{200B}"] }
            return [c]
        }
        // Measure how tall the URL text will be
        let urlFont = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        let urlAttr = NSAttributedString(string: String(breakableURL), attributes: [.font: urlFont])
        let measuredHeight = urlAttr.boundingRect(
            with: NSSize(width: containerWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        ).height

        let lineHeight = urlFont.boundingRectForFont.height
        let maxURLHeight = ceil(lineHeight * 10)
        let urlHeight = min(ceil(measuredHeight) + 4, maxURLHeight)

        // Use a scrollable text view for the URL so NSAlert respects the height
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: containerWidth, height: urlHeight))
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: containerWidth, height: urlHeight))
        textView.string = String(breakableURL)
        textView.font = urlFont
        textView.textColor = .secondaryLabelColor
        textView.isEditable = false
        textView.isSelectable = true
        textView.backgroundColor = .clear
        textView.drawsBackground = false
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.textContainer?.widthTracksTextView = true
        scrollView.documentView = textView
        scrollView.hasVerticalScroller = measuredHeight > maxURLHeight
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false

        // Container with explicit frame-based layout
        let totalHeight = popup.frame.height + 8 + urlHeight
        let container = NSView(frame: NSRect(x: 0, y: 0, width: containerWidth, height: totalHeight))

        scrollView.frame.origin = .zero
        popup.frame.origin = NSPoint(x: 0, y: urlHeight + 8)

        container.addSubview(popup)
        container.addSubview(scrollView)

        alert.accessoryView = container
        // Force the alert to lay out with the accessory view's size
        alert.layout()

        let response = alert.runModal()
        guard response == .alertFirstButtonReturn else { return nil }
        return popup.selectedItem?.representedObject as? LinkTarget
    }

    /// Opens a URL in a non-Bromure browser installed on the host.
    func openInExternalApp(url: URL, appURL: URL) {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: config) { _, err in
            if let err { print("[URL] external app open failed: \(err)") }
        }
    }

    /// Returns a colored circle character for a profile color.
    private static func colorDot(for color: ProfileColor) -> String {
        switch color {
        case .blue:   return "🔵 "
        case .red:    return "🔴 "
        case .green:  return "🟢 "
        case .orange: return "🟠 "
        case .purple: return "🟣 "
        case .pink:   return "🩷 "
        case .teal:   return "🩵 "
        case .gray:   return "⚪ "
        }
    }

    // MARK: - Cross-Profile URL Opening

    /// Handles a request from a guest VM to open a URL in a different
    /// profile (or another browser on the host).
    @MainActor func handleOpenInProfile(url: URL) {
        let profiles = state.profileManager.allProfiles
        guard state.phase == .ready else { return }
        let externals = Self.externalBrowsers()

        // With exactly one destination available, skip the picker.
        if profiles.count + externals.count <= 1 {
            if let profile = profiles.first {
                let existingSession = openSession(for: profile)
                if let session = existingSession {
                    session.navigateTo(url: url)
                } else {
                    openNewBrowser(with: profile, initialURL: url)
                }
            } else if let app = externals.first {
                openInExternalApp(url: url, appURL: app.url)
            }
            return
        }

        guard let choice = promptTargetForURL(url, profiles: profiles, externals: externals) else { return }
        switch choice {
        case .profile(let chosen):
            let existingSession = openSession(for: chosen)
            if let session = existingSession {
                session.navigateTo(url: url)
            } else {
                openNewBrowser(with: chosen, initialURL: url)
            }
        case .externalApp(let appURL, _):
            openInExternalApp(url: url, appURL: appURL)
        }
    }

    /// Called by ManagedProfileSync after a fresh leaf cert has landed
    /// on disk + keychain for the given managed profile. Purges the
    /// host-side SecIdentity cache so the next CloudTraceUploader
    /// handshake uses the new leaf, then pushes the new material over
    /// vsock to every live session for this profile.
    @MainActor func handleMTLSRenewed(profileId: UUID) {
        AnalyticsMTLSIdentity.purge(profileId: profileId)
        guard let material = ManagedProfileStore.shared.mtlsMaterial(profileId: profileId) else {
            return
        }
        for session in sessions where !session.closing && session.profile?.id == profileId {
            session.pushMTLSUpdate(
                certPem: material.certPem,
                keyPem: material.keyPem,
                caPem: material.caPem,
            )
        }
    }
}
