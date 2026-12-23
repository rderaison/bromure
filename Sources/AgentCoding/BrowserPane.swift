import AppKit
import BrowserBridges
import SandboxEngine
import SwiftUI
import Virtualization

// The agentic web browser pane: a right-hand split in the workspace window
// (agent/terminal on the left, live Chromium on the right — see browser.png).
// It renders its own browser chrome (tab strip + URL bar) above a framebuffer
// container that hosts the sidecar browser VM's VZVirtualMachineView. The tab
// list, favicons and navigation are driven by the shared TabBridge (vsock
// 5810) — the same native-tabs machinery Bromure Web uses — wired in by
// WorkspaceBrowserController through the `on*` callbacks. With no VM attached
// it shows a globe placeholder.
//
// See docs/plans/browser-pane.md.

@MainActor
@Observable
final class BrowserPaneModel {
    /// The Safari-compact native-tabs model (ported from Bromure Web), driven
    /// by TabBridge in WorkspaceBrowserController. Owns the tab list, address
    /// field state, and nav callbacks.
    let tabBar = NativeTabBarModel()
    /// Safari-style downloads: files the guest browser downloaded, streamed to
    /// the host's ~/Downloads and surfaced in a toolbar popover. Wired by
    /// WorkspaceBrowserController when the workspace allows downloads.
    let downloads = BrowserDownloadsModel()
    /// True once the VM controller has mounted a framebuffer into
    /// `framebufferContainer`; drives placeholder vs. live view.
    var hasFramebuffer = false
    /// True once the guest is actually painting (Chromium up). The framebuffer
    /// is mounted before that — VZ needs the view in a window to size the
    /// scanout — but kept invisible under the themed placeholder, so a boot
    /// never flashes the guest's black console (B16).
    var framebufferRevealed = false
    /// Placeholder covers the framebuffer until the guest paints.
    var showsPlaceholder: Bool { !(hasFramebuffer && framebufferRevealed) }
    /// Subtitle under the placeholder globe (e.g. "Booting browser…").
    var placeholderStatus = ""
    /// Non-nil while the browser image is being downloaded (first open) —
    /// the placeholder renders the shared installer's live progress
    /// instead of the plain status line.
    var imageInstall: BrowserImageInstaller?
    /// True while the placeholder shows the install-consent card ("the
    /// browser isn't installed — download it?"). The download only
    /// starts after `onAcceptInstall`.
    var installPrompt = false
    /// Consent-card actions, wired by WorkspaceBrowserController.
    var onAcceptInstall: (() -> Void)?
    var onDeclineInstall: (() -> Void)?
    /// Optional action button under the placeholder status (e.g. "Retry"
    /// after a failure, "Install the Browser…" after a declined prompt).
    var actionLabel: String?
    var onAction: (() -> Void)?
    /// Throws the browser VM away and boots a fresh one (the toolbar's
    /// restart button) -- for a browser whose network stopped answering.
    /// Wired by the window that owns the pane; nil hides the button.
    var onRestart: (() -> Void)?

    /// Stable AppKit view the VM controller mounts the VZVirtualMachineView
    /// into. Kept alive by the model so the SwiftUI side can wrap it without
    /// owning the VM's view lifecycle.
    let framebufferContainer = BrowserFramebufferContainer()

    /// Normalize address-bar input to a URL / search (used by the controller's
    /// onNavigate handler). Prepend https:// for a bare host; treat a
    /// spaces-or-no-dot string as a search.
    static func normalize(_ raw: String) -> String {
        let raw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // A local server, as people type it: plain http, and "localhost:3000"
        // is no scheme.
        if raw.range(of: #"^(localhost|127\.0\.0\.1|\[::1\])([:/?#]|$)"#,
                     options: [.regularExpression, .caseInsensitive]) != nil { return "http://" + raw }
        // Already has a scheme (http/https/chrome/about/file/view-source/…) →
        // pass through untouched. `scheme:` (with or without //) counts, so
        // chrome://version and about:blank aren't turned into searches.
        if let colon = raw.firstIndex(of: ":") {
            let scheme = raw[raw.startIndex..<colon]
            if !scheme.isEmpty, scheme.first!.isLetter,
               scheme.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "+" || $0 == "-" || $0 == "." }),
               !scheme.contains(" ") {
                return raw
            }
        }
        let looksLikeURL = raw.contains(".") && !raw.contains(" ")
        if looksLikeURL { return "https://" + raw }
        let q = raw.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? raw
        return "https://www.google.com/search?q=\(q)"
    }
}

/// The AppKit view the browser VM's `VZVirtualMachineView` is added into.
/// Plain container: the controller mounts/unmounts the framebuffer as a
/// full-bleed subview; empty, it's transparent so the SwiftUI placeholder
/// shows through.
@MainActor
final class BrowserFramebufferContainer: NSView {
    override var isFlipped: Bool { true }

    /// The VZVirtualMachineView inside the mounted cropper — hover events
    /// captured by the tracking area below are forwarded to it so the
    /// guest sees pointer movement (the element picker's highlight
    /// depends on it). NOT window.acceptsMouseMovedEvents: that routes
    /// window-level mouseMoved to the FIRST RESPONDER (usually the
    /// terminal), not the view under the cursor.
    private weak var hoverTarget: NSView?

    /// Track the cursor over the whole framebuffer, focus-independent.
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .activeAlways, .inVisibleRect],
            owner: self, userInfo: nil))
    }

    override func mouseMoved(with event: NSEvent) {
        // Deliver to the VZ view (it translates host mouse events into
        // guest pointer events); it sits behind the cropper's clip and
        // never owns a tracking area of its own here.
        if let target = hoverTarget, target.window === window {
            target.mouseMoved(with: event)
        } else {
            super.mouseMoved(with: event)
        }
    }

    /// Mount (or replace) the framebuffer view, pinned to fill.
    func mount(_ view: NSView) {
        subviews.forEach { $0.removeFromSuperview() }
        view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: topAnchor),
            view.leadingAnchor.constraint(equalTo: leadingAnchor),
            view.trailingAnchor.constraint(equalTo: trailingAnchor),
            view.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        // The cropper's subview is the VZVirtualMachineView.
        hoverTarget = view.subviews.first ?? view
        updateTrackingAreas()
    }

    func unmountAll() {
        subviews.forEach { $0.removeFromSuperview() }
        hoverTarget = nil
    }
}

/// Clips Chromium's own chrome (tab strip + omnibox) out of the top of the
/// framebuffer in native-chrome mode. The guest scanout is `displayHeight +
/// inset` tall and Chromium maximizes into it with its chrome in the top
/// `inset` DEVICE-pixel rows; this view is `masksToBounds` and the VZ view is
/// pinned to its bottom with `height == cropper.height + insetPoints`, so the
/// top `insetPoints` extends above the cropper and is clipped. Ported from
/// Bromure Web's NativeChromeCropper.
@MainActor
final class NativeChromeCropper: NSView {
    /// The scanout inset in DEVICE pixels (== VMConfig.nativeChromeInset,
    /// `nativeChromeCSSHeight * displayScale`). The crop in POINTS is this
    /// divided by the view's actual backing scale — 86pt on a 2× display
    /// whose inset was baked at 2×, but different on a 1× display or when the
    /// window moves between displays, so it's recomputed live.
    private var deviceInset: CGFloat = 0
    private var insetConstraint: NSLayoutConstraint?
    /// Framebuffer pixels per view device pixel (B18): above 1 when the pane
    /// is narrower than Chromium's minimum window and the scanout is larger
    /// than the view, scaled down into it — the chrome rows shrink on screen
    /// by the same factor, so the clip does too.
    var overscan: CGFloat = 1 {
        didSet {
            guard overscan != oldValue else { return }
            insetConstraint?.constant = insetPoints()
        }
    }

    func clip(_ vzView: NSView, deviceInset: Int) {
        self.deviceInset = CGFloat(deviceInset)
        wantsLayer = true
        layer?.masksToBounds = true
        subviews.forEach { $0.removeFromSuperview() }
        vzView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(vzView)
        let inset = vzView.heightAnchor.constraint(
            equalTo: heightAnchor, constant: insetPoints())
        insetConstraint = inset
        NSLayoutConstraint.activate([
            vzView.leadingAnchor.constraint(equalTo: leadingAnchor),
            vzView.trailingAnchor.constraint(equalTo: trailingAnchor),
            vzView.bottomAnchor.constraint(equalTo: bottomAnchor),
            inset,
        ])
    }

    /// Device inset → points via the live backing scale (2 on retina, 1 on a
    /// non-retina display).
    private func insetPoints() -> CGFloat {
        let dpr = max(window?.backingScaleFactor
            ?? NSScreen.main?.backingScaleFactor ?? 2, 1)
        return deviceInset / (dpr * max(overscan, 1))
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        insetConstraint?.constant = insetPoints()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        insetConstraint?.constant = insetPoints()
    }
}

// MARK: - SwiftUI

/// Bridges the stable framebuffer container into SwiftUI.
///
/// Wraps the model's container instead of BEING it: a workspace switch
/// swaps the pane's rootView to a same-typed BrowserPaneView, which
/// SwiftUI treats as an update of this representable (makeNSView is NOT
/// called again) — updateNSView re-mounts the new workspace's container,
/// or the previous workspace's framebuffer would stay on screen.
private struct FramebufferHost: NSViewRepresentable {
    let container: BrowserFramebufferContainer

    func makeNSView(context: Context) -> NSView {
        let wrapper = NSView()
        embed(in: wrapper)
        return wrapper
    }

    func updateNSView(_ wrapper: NSView, context: Context) {
        guard container.superview !== wrapper else { return }
        wrapper.subviews.forEach { $0.removeFromSuperview() }
        embed(in: wrapper)
    }

    private func embed(in wrapper: NSView) {
        container.frame = wrapper.bounds
        container.autoresizingMask = [.width, .height]
        wrapper.addSubview(container)
    }
}

/// The pane content: browser chrome over the framebuffer / placeholder.
struct BrowserPaneView: View {
    @Bindable var model: BrowserPaneModel

    var body: some View {
        VStack(spacing: 0) {
            // The exact Safari-compact tab bar from Bromure Web. Native-chrome
            // mode crops Chromium's own chrome out of the framebuffer, so this
            // is the browser's only chrome.
            HStack(spacing: 0) {
                NativeCompactBarView(model: model.tabBar, downloads: model.downloads)
                if let restart = model.onRestart {
                    Button(action: restart) {
                        Image(systemName: "arrow.counterclockwise.circle")
                            .font(.system(size: 14))
                    }
                    .buttonStyle(.borderless)
                    .help(NSLocalizedString("Restart Browser", comment: "browser pane toolbar: reboot the browser VM"))
                    .accessibilityLabel(NSLocalizedString("Restart Browser", comment: "browser pane toolbar: reboot the browser VM"))
                    .padding(.trailing, 8)
                }
            }
            .frame(minHeight: 34)
            .padding(.vertical, 3)
            .background(Color.platformWindowBackground)
            Divider()
            content
        }
        .background(Color.platformWindowBackground)
    }

    @ViewBuilder private var content: some View {
        ZStack {
            // Themed (not black): the placeholder reads as part of the window
            // while the browser boots, in light and dark mode alike.
            Color.platformWindowBackground
            if model.hasFramebuffer {
                // Mounted early but invisible until the guest paints.
                FramebufferHost(container: model.framebufferContainer)
                    .opacity(model.framebufferRevealed ? 1 : 0)
                    .allowsHitTesting(model.framebufferRevealed)
            }
            if model.showsPlaceholder {
                ZStack {
                    Color.platformWindowBackground
                    placeholder
                }
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.18), value: model.framebufferRevealed)
    }

    private var placeholder: some View {
        VStack(spacing: 14) {
            Image(systemName: model.imageInstall != nil ? "arrow.down.circle" : "globe")
                .font(.system(size: 40, weight: .thin))
                .foregroundStyle(.secondary)
            if let installer = model.imageInstall {
                imageInstallCard(installer)
            } else if model.installPrompt {
                installPromptCard
            } else {
                if !model.placeholderStatus.isEmpty {
                    Text(model.placeholderStatus)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 380)
                }
                if let label = model.actionLabel {
                    Button {
                        model.onAction?()
                    } label: {
                        Label(label, systemImage: "arrow.clockwise")
                    }
                    .controlSize(.regular)
                }
            }
        }
        .padding(24)
    }

    /// Consent card shown before the one-time browser download starts —
    /// nothing is fetched until the user accepts.
    private var installPromptCard: some View {
        VStack(spacing: 10) {
            Text("Install the browser?")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(String(format: NSLocalizedString(
                "Chromium runs in its own disposable VM. One-time download (%@), installed to your Library folder.",
                comment: "browser install-consent card body; %@ is the download size"),
                BrowserImageInstaller.shared.downloadSizeDescription))
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
            HStack(spacing: 10) {
                Button("Not Now") {
                    model.onDeclineInstall?()
                }
                Button {
                    model.onAcceptInstall?()
                } label: {
                    Label("Download & Install", systemImage: "arrow.down.circle.fill")
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
            .controlSize(.regular)
        }
    }

    /// One-time browser-image download: title + live status pill +
    /// determinate bar with a percentage, driven by the shared
    /// BrowserImageInstaller (Settings → Browser mirrors the same run).
    private func imageInstallCard(_ installer: BrowserImageInstaller) -> some View {
        VStack(spacing: 10) {
            Text("Setting up the browser")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.secondary)
            Text("One-time download — Chromium runs in its own disposable VM.")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(installer.progress.status)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 12)
                    Text(String(format: "%.0f%%", installer.progress.progress * 100))
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                ProgressView(value: installer.progress.progress, total: 1.0)
                    .progressViewStyle(.linear)
            }
            .frame(width: 320)
        }
    }
}
