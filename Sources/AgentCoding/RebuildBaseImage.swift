import ArgumentParser
import Cocoa
import Crypto
import Foundation
import IOKit
import SandboxEngine
import Sparkle
import SwiftUI
@preconcurrency import Virtualization

// MARK: - Base image customize script (issue #34)

/// A script of the user's, run as root inside the base image after
/// Bromure's setup and the agent installs — so every workspace created or
/// reset from the image has their toolchain. Set up from File → Rebuild
/// Base Image only (a power-user option); applied on every full build.
enum BaseImageCustomize {
    static let enabledKey = "image.customizeScript.enabled"
    static let pathKey = "image.customizeScript.path"

    /// The script to run (nil: off), or why it couldn't be read.
    static func load(defaults: UserDefaults = .standard) -> (script: String?, problem: String?) {
        guard defaults.bool(forKey: enabledKey) else { return (nil, nil) }
        let path = (defaults.string(forKey: pathKey) ?? "").trimmingCharacters(in: .whitespaces)
        guard !path.isEmpty else { return (nil, nil) }
        guard let text = try? String(contentsOfFile: (path as NSString).expandingTildeInPath, encoding: .utf8),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return (nil, String(format: NSLocalizedString("Your customize script (%@) can't be read — the image is built without it.", comment: "base image customize"), path))
        }
        return (text, nil)
    }
}

/// File → Rebuild Base Image: how to get the new image, and the power
/// user's customize script. A window of its own (run modally from the
/// menu), not an alert.
enum RebuildBaseImageWindow {
    enum Method { case download, local }

    /// The method, and for a download whether to discard the saved stock
    /// image (re-download, reinstall the agents) even if it's current.
    @MainActor
    static func run() -> (method: Method, fresh: Bool)? {
        var chosen: (method: Method, fresh: Bool)?
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 480),
                           styleMask: [.titled, .closable, .fullSizeContentView],
                           backing: .buffered, defer: false)
        win.titlebarAppearsTransparent = true
        win.titleVisibility = .hidden
        win.isMovableByWindowBackground = true
        win.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: RebuildBaseImageView(
            onStart: { m, fresh in chosen = (m, fresh); NSApp.stopModal() },
            onCancel: { NSApp.stopModal() }))
        win.contentView = host
        win.setContentSize(host.fittingSize)
        win.center()
        // Closing with the red button is a cancel.
        let close = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: win, queue: .main) { _ in NSApp.stopModal() }
        NSApp.runModal(for: win)
        NotificationCenter.default.removeObserver(close)
        win.orderOut(nil)
        return chosen
    }
}

struct RebuildBaseImageView: View {
    let onStart: (RebuildBaseImageWindow.Method, Bool) -> Void
    let onCancel: () -> Void

    @State private var method: RebuildBaseImageWindow.Method = .download
    @State private var fresh = false
    @AppStorage(BaseImageCustomize.enabledKey) private var customize = false
    @AppStorage(BaseImageCustomize.pathKey) private var path = ""
    @State private var showCustomize = UserDefaults.standard.bool(forKey: BaseImageCustomize.enabledKey)

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 24)
                .padding(.top, 28)
                .padding(.bottom, 18)
            VStack(spacing: 10) {
                methodCard(.download,
                           icon: "arrow.down.circle.fill",
                           title: NSLocalizedString("Download prebuilt", comment: "rebuild base image"),
                           detail: NSLocalizedString("The latest published image, then the recommended packages. A few minutes.", comment: "rebuild base image"),
                           badge: NSLocalizedString("Recommended", comment: "rebuild base image"))
                methodCard(.local,
                           icon: "hammer.circle.fill",
                           title: NSLocalizedString("Rebuild locally", comment: "rebuild base image"),
                           detail: NSLocalizedString("Built from scratch on this Mac with the full installer. About 10 minutes.", comment: "rebuild base image"),
                           badge: nil)
            }
            .padding(.horizontal, 24)
            if method == .download {
                VStack(alignment: .leading, spacing: 2) {
                    Toggle(NSLocalizedString("Re-download and reinstall the agents", comment: "rebuild base image"),
                           isOn: $fresh)
                        .font(.system(size: 12))
                    Text(NSLocalizedString("Otherwise, while the published image hasn't changed, the saved copy is reused: only new packages and your customize script run.", comment: "rebuild base image"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 20)
                }
                .padding(.horizontal, 24)
                .padding(.top, 10)
            }
            Label(NSLocalizedString("Your workspaces aren't touched — each one offers a reset onto the new image the next time it starts.", comment: "rebuild base image"),
                  systemImage: "checkmark.shield")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 24)
                .padding(.top, 12)
            customizeSection
                .padding(.horizontal, 24)
                .padding(.top, 16)
            Spacer(minLength: 20)
            Divider()
            HStack {
                Spacer()
                Button(NSLocalizedString("Cancel", comment: ""), action: onCancel)
                    .keyboardShortcut(.cancelAction)
                    .controlSize(.large)
                Button(method == .download
                       ? NSLocalizedString("Download & Update", comment: "rebuild base image")
                       : NSLocalizedString("Rebuild", comment: "rebuild base image")) { onStart(method, fresh) }
                    .keyboardShortcut(.defaultAction)
                    .controlSize(.large)
                    .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
        }
        .frame(width: 540)
        .background(.background)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(LinearGradient(colors: [Color.accentColor, Color.accentColor.opacity(0.7)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
                .frame(width: 48, height: 48)
                .overlay(Image(systemName: "shippingbox.fill")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(.white))
                .shadow(color: Color.accentColor.opacity(0.35), radius: 8, y: 3)
            VStack(alignment: .leading, spacing: 4) {
                Text(NSLocalizedString("Update the base image", comment: "rebuild base image"))
                    .font(.system(size: 19, weight: .semibold))
                Text(NSLocalizedString("New workspaces start from this image: the system, the coding agents and their tools.", comment: "rebuild base image"))
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func methodCard(_ m: RebuildBaseImageWindow.Method, icon: String, title: String,
                            detail: String, badge: String?) -> some View {
        let selected = method == m
        return Button { method = m } label: {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 24))
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                    .frame(width: 30)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(title).font(.system(size: 13.5, weight: .semibold))
                        if let badge {
                            Text(badge)
                                .font(.system(size: 10, weight: .semibold))
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Capsule().fill(Color.accentColor.opacity(0.15)))
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                    Text(detail)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 17))
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary.opacity(0.5))
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(selected ? Color.accentColor.opacity(0.08) : Color.primary.opacity(0.035)))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(selected ? Color.accentColor.opacity(0.7) : Color.primary.opacity(0.08),
                              lineWidth: selected ? 1.5 : 1))
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .animation(.easeOut(duration: 0.15), value: method)
    }

    // MARK: Customize (power users)

    private var customizeSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.easeOut(duration: 0.18)) { showCustomize.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .bold))
                        .rotationEffect(.degrees(showCustomize ? 90 : 0))
                    Text(NSLocalizedString("Customize the image", comment: "rebuild base image"))
                        .font(.system(size: 12.5, weight: .semibold))
                    if customize, !path.isEmpty {
                        Text(NSLocalizedString("On", comment: "rebuild base image: customize script on"))
                            .font(.system(size: 10, weight: .semibold))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Capsule().fill(Color.green.opacity(0.18)))
                            .foregroundStyle(.green)
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if showCustomize {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 12) {
                        Image(systemName: "terminal.fill")
                            .font(.system(size: 15))
                            .foregroundStyle(.white)
                            .frame(width: 32, height: 32)
                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(LinearGradient(colors: [Color(white: 0.28), Color(white: 0.12)],
                                                     startPoint: .top, endPoint: .bottom)))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(path.isEmpty
                                 ? NSLocalizedString("No script chosen", comment: "base image customize")
                                 : (path as NSString).lastPathComponent)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(path.isEmpty ? .secondary : .primary)
                            if !path.isEmpty {
                                Text(((path as NSString).deletingLastPathComponent as NSString).abbreviatingWithTildeInPath)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                        Spacer(minLength: 8)
                        Toggle("", isOn: $customize)
                            .toggleStyle(.switch)
                            .labelsHidden()
                            .disabled(path.isEmpty)
                            .help(NSLocalizedString("Run my customize script after Bromure's setup", comment: "base image customize"))
                    }
                    HStack(spacing: 8) {
                        Button(path.isEmpty
                               ? NSLocalizedString("Choose Script…", comment: "base image customize")
                               : NSLocalizedString("Change…", comment: "base image customize"), action: choose)
                        if FileManager.default.fileExists(atPath: UbuntuImageManager.customizeLogURL.path) {
                            Button(NSLocalizedString("Last Log", comment: "base image customize")) {
                                NSWorkspace.shared.open(UbuntuImageManager.customizeLogURL)
                            }
                        }
                        Spacer()
                    }
                    .controlSize(.small)
                    Text(NSLocalizedString("Runs as root inside the image after the agents are installed, on every rebuild or update, so new and reset workspaces have what it installs. Traced with bash -x into ~/Library/Logs/BromureAC/base-image-customize.log. If it fails, the current image is kept.", comment: "base image customize"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.035)))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = NSLocalizedString("Choose the shell script to run inside the base image", comment: "base image customize")
        if panel.runModal() == .OK, let url = panel.url {
            path = url.path
            customize = true
        }
    }
}
