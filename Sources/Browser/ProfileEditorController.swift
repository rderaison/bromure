import AppKit
import SandboxEngine
import SwiftUI

/// Owns the profile create / edit / delete windows that used to live
/// inside the launcher's `MainView`. Reached from the tab-bar profile
/// chip, the File menu and AppleScript's `open profile settings`.
@MainActor
final class ProfileEditorController {
    private let state: AppState
    private unowned let delegate: GUIAppDelegate

    private var pickerWindow: NSWindow?
    private var newProfileWindow: NSWindow?
    private var settingsPanel: NSWindow?
    private var settingsDelegateHelper: SettingsWindowDelegate?

    init(state: AppState, delegate: GUIAppDelegate) {
        self.state = state
        self.delegate = delegate
    }

    static func renderPickerPreview(to output: String) throws {
        let state = AppState(previewStorage: FileManager.default.temporaryDirectory.appendingPathComponent("bromure-picker-preview-" + UUID().uuidString))
        var saved = ProfileSettings(); saved.persistent = true
        let work = state.profileManager.createProfile(name: "Work", color: .blue, settings: saved)
        _ = state.profileManager.createProfile(name: "Personal", color: .purple, settings: saved)
        _ = state.profileManager.createProfile(name: "Research", color: .teal, settings: ProfileSettings())
        let hosting = NSHostingView(rootView: ProfilePickerView(state: state,
            isUnavailable: { $0 == work.id }, onOpen: { _ in }, onEdit: { _ in }, onNew: {}, onDelete: { _ in }))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 560),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        hosting.layoutSubtreeIfNeeded(); hosting.displayIfNeeded()
        guard let bitmap = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { throw NSError(domain: "ProfilePickerPreview", code: 1) }
        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { throw NSError(domain: "ProfilePickerPreview", code: 2) }
        try png.write(to: URL(fileURLWithPath: output))
        window.close()
    }

    func presentPicker() {
        if let pickerWindow, pickerWindow.isVisible {
            pickerWindow.makeKeyAndOrderFront(nil); return
        }
        let view = ProfilePickerView(state: state,
            isUnavailable: { [weak self] id in self?.delegate.hasProfileResourcesInUse(id) ?? true },
            onOpen: { [weak self] id in self?.delegate.openWindow(forProfileID: id) },
            onEdit: { [weak self] id in self?.presentSettings(forProfileID: id) },
            onNew: { [weak self] in self?.presentNewProfile() },
            onDelete: { [weak self] ids in self?.confirmDeleteMany(ids) })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 560),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = NSLocalizedString("Profiles", comment: "")
        window.contentView = NSHostingView(rootView: view)
        window.contentMinSize = NSSize(width: 560, height: 420)
        window.isReleasedWhenClosed = false
        window.center(); window.makeKeyAndOrderFront(nil)
        pickerWindow = window
    }

    private func confirmDeleteMany(_ ids: Set<UUID>) {
        let profiles = state.profileManager.allProfiles.filter { ids.contains($0.id) }
        guard !profiles.isEmpty,
              profiles.allSatisfy({ !state.profileManager.isManaged($0.id) && !delegate.hasProfileResourcesInUse($0.id) }) else { return }
        let alert = NSAlert()
        alert.messageText = String(format: NSLocalizedString("Delete %d profiles?", comment: ""), profiles.count)
        alert.informativeText = NSLocalizedString("Their saved browsing data will be permanently deleted.", comment: "")
        alert.alertStyle = .warning
        alert.addButton(withTitle: NSLocalizedString("Delete", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        // Recheck ownership after the confirmation's nested run loop.
        guard profiles.allSatisfy({ !state.profileManager.isManaged($0.id) && !delegate.hasProfileResourcesInUse($0.id) }) else { return }
        for profile in profiles { state.deleteProfile(id: profile.id) }
    }

    // MARK: - New profile

    /// Small name + colour form; on Create the profile is saved and its
    /// settings window opens so the user can tune it before first use.
    /// Colours aren't exclusive, but defaulting to one not in use keeps
    /// profiles distinguishable without the user thinking about it.
    func suggestedColor() -> ProfileColor? {
        let taken = Set(state.profileManager.allProfiles.compactMap(\.color))
        return ProfileColor.allCases.first { !taken.contains($0) } ?? ProfileColor.allCases.first
    }

    /// A new profile with the defaults New Profile gives (persistent,
    /// clipboard and link sharing, passkeys), saved and announced.
    @discardableResult
    func createProfile(name: String, color: ProfileColor?) -> Profile {
        var settings = ProfileSettings()
        settings.persistent = true
        settings.enableClipboardSharing = true
        settings.enableLinkSender = true
        settings.keychainPasskeys = true
        // iCloud Passwords asks for a pairing code each launch: opt-in.
        settings.keychainPasswords = false
        let profile = state.profileManager.createProfile(
            name: name, color: color, settings: settings)
        state.selectedProfileID = profile.id
        state.profileVersion += 1
        return profile
    }

    func presentNewProfile() {
        if let newProfileWindow, newProfileWindow.isVisible {
            newProfileWindow.makeKeyAndOrderFront(nil)
            return
        }
        let form = NewProfileForm(initialColor: suggestedColor()) { [weak self] name, color in
            guard let self else { return }
            let profile = self.createProfile(name: name, color: color)
            self.newProfileWindow?.close()
            self.newProfileWindow = nil
            self.presentSettings(for: profile)
        } onCancel: { [weak self] in
            self?.newProfileWindow?.close()
            self?.newProfileWindow = nil
        }

        let hosting = NSHostingView(rootView: form)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 180),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.contentView = hosting
        window.title = NSLocalizedString("New Profile", comment: "")
        window.isReleasedWhenClosed = false
        window.center()
        window.makeKeyAndOrderFront(nil)
        newProfileWindow = window
    }

    // MARK: - Edit

    func presentSettings(forProfileID id: UUID, category: String? = nil) {
        guard let profile = state.profileManager.profile(withID: id) else { return }
        presentSettings(for: profile, category: category)
    }

    func presentSettings(for profile: Profile, category: String? = nil) {
        settingsPanel?.close()

        let originalProfile = profile
        let initialCat: SettingsCategory
        switch category {
        case "general": initialCat = .general
        case "performance": initialCat = .performance
        case "media": initialCat = .media
        case "fileTransfer": initialCat = .fileTransfer
        case "hostIsolation": initialCat = .hostIsolation
        case "privacy": initialCat = .privacy
        case "extensions": initialCat = .extensions
        case "network": initialCat = .network
        case "vpnAds": initialCat = .vpnAds
        case "enterprise": initialCat = .enterprise
        case "advanced": initialCat = .advanced
        default: initialCat = .general
        }

        let diskURL = state.profileManager.profileDiskURL(for: profile.id)
        let isManaged = state.profileManager.isManaged(profile.id)
        let settingsView = ProfileSettingsView(
            draft: profile,
            profileDiskExists: ProfileDisk.diskExists(at: diskURL),
            hasActiveSession: delegate.hasProfileResourcesInUse(profile.id),
            isReadOnly: isManaged,
            onDeleteProfileDisk: { [weak self] in self?.deleteBrowsingData(of: profile) ?? false },
            onSave: { [weak self] updated in
                guard let self else { return false }
                // The disk is encrypted (or not) when it is first used, so
                // changing that starts over with a new one.
                if updated.settings.encryptOnDisk != originalProfile.settings.encryptOnDisk,
                   ProfileDisk.diskExists(at: diskURL), !self.deleteBrowsingData(of: profile) { return false }
                let hasChanges = updated.settings != originalProfile.settings
                self.state.profileManager.updateProfile(updated)
                self.state.profileVersion += 1
                self.closeSettingsPanel()
                if hasChanges {
                    self.offerSessionRestart(for: updated)
                }
                return true
            },
            onCancel: { [weak self] in
                self?.closeSettingsPanel()
            },
            onShowWarpEULA: { [weak delegate] onAccepted in
                delegate?.showWarpEULA(onAccepted: onAccepted)
            },
            onShowPhishingConsent: { [weak delegate] onAccepted in
                delegate?.showPhishingConsent(onAccepted: onAccepted)
            },
            initialCategory: initialCat
        )

        let hostingView = NSHostingView(rootView: settingsView)
        hostingView.setFrameSize(NSSize(width: 680, height: 560))

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 560),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentView = hostingView
        let titleFormat = isManaged
            ? NSLocalizedString("Managed Profile \u{2014} %@", comment: "")
            : NSLocalizedString("Profile Settings \u{2014} %@", comment: "")
        window.title = String(format: titleFormat, profile.name)
        window.isReleasedWhenClosed = false
        window.center()

        let delegateHelper = SettingsWindowDelegate(
            originalProfile: originalProfile,
            onCancel: { [weak self] in
                self?.settingsPanel = nil
                self?.settingsDelegateHelper = nil
            }
        )
        window.delegate = delegateHelper
        settingsDelegateHelper = delegateHelper

        window.makeKeyAndOrderFront(nil)
        settingsPanel = window
    }

    /// Delete a profile's disk, unless a window is using it (one may have
    /// opened since the settings did). False, and says why, when it is.
    private func deleteBrowsingData(of profile: Profile) -> Bool {
        guard !delegate.hasProfileResourcesInUse(profile.id) else {
            let alert = NSAlert()
            alert.messageText = String(format: NSLocalizedString("\u{201C}%@\u{201D} is open", comment: "Delete-profile refusal title"), profile.name)
            alert.informativeText = NSLocalizedString("Close the session before deleting browsing data", comment: "")
            alert.addButton(withTitle: NSLocalizedString("OK", comment: ""))
            alert.runModal()
            return false
        }
        ProfileDisk.deleteDisk(profileID: profile.id, at: state.profileManager.profileDiskURL(for: profile.id))
        return true
    }

    private func closeSettingsPanel() {
        settingsPanel?.close()
        settingsPanel = nil
        settingsDelegateHelper = nil
    }

    /// Offer to restart active sessions for a profile after settings change.
    private func offerSessionRestart(for profile: Profile) {
        let activeSessions = delegate.sessions.filter { $0.profile?.id == profile.id }
        guard !activeSessions.isEmpty else { return }

        let alert = NSAlert()
        alert.messageText = NSLocalizedString("Restart session?", comment: "")
        let count = activeSessions.count
        alert.informativeText = count == 1
            ? NSLocalizedString("Settings have changed. Restart the browser session to apply them?", comment: "")
            : String(format: NSLocalizedString("Settings have changed. Restart %lld browser sessions to apply them?", comment: ""), count)
        alert.alertStyle = .informational
        alert.addButton(withTitle: NSLocalizedString("Restart", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Later", comment: ""))
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            Task { @MainActor [delegate] in
                for session in activeSessions {
                    await delegate.restartSession(session, profile: profile)
                }
            }
        }
    }

    // MARK: - Delete

    /// Confirm, then delete. A profile with an open window can't go: its
    /// VM holds the disk, so the user closes the window first.
    func confirmDelete(profileID id: UUID) {
        guard let profile = state.profileManager.profile(withID: id),
              !state.profileManager.isManaged(id) else { return }

        let alert = NSAlert()
        if delegate.hasProfileResourcesInUse(id) {
            alert.messageText = String(format: NSLocalizedString("\u{201C}%@\u{201D} is open", comment: "Delete-profile refusal title"), profile.name)
            alert.informativeText = NSLocalizedString("Close its window before deleting the profile.", comment: "")
            alert.alertStyle = .informational
            alert.addButton(withTitle: NSLocalizedString("OK", comment: ""))
            alert.runModal()
            return
        }

        alert.messageText = String(format: NSLocalizedString("Delete \u{201C}%@\u{201D}?", comment: "Delete-profile confirmation title"), profile.name)
        alert.informativeText = profile.isPersistent
            ? NSLocalizedString("This will permanently delete the profile and all its saved browsing data.", comment: "")
            : NSLocalizedString("This will delete the profile.", comment: "")
        alert.alertStyle = .warning
        alert.addButton(withTitle: NSLocalizedString("Delete", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        guard !state.profileManager.isManaged(id), !delegate.hasProfileResourcesInUse(id) else { return }
        state.deleteProfile(id: id)
    }
}

// MARK: - New profile form

struct NewProfileForm: View {
    @State private var name: String
    @State private var color: ProfileColor?
    let onCreate: (String, ProfileColor?) -> Void
    let onCancel: () -> Void

    init(initialName: String = "",
         initialColor: ProfileColor?,
         onCreate: @escaping (String, ProfileColor?) -> Void,
         onCancel: @escaping () -> Void) {
        _name = State(initialValue: initialName)
        _color = State(initialValue: initialColor)
        self.onCreate = onCreate
        self.onCancel = onCancel
    }

    private var trimmed: String { name.trimmingCharacters(in: .whitespaces) }

    var body: some View {
        VStack(spacing: 16) {
            TextField(NSLocalizedString("Profile Name", comment: ""), text: $name)
                .textFieldStyle(.roundedBorder)
                .frame(width: 240)
                .onSubmit { if !trimmed.isEmpty { onCreate(trimmed, color) } }

            Picker(NSLocalizedString("Color", comment: ""), selection: $color) {
                Text("None").tag(ProfileColor?.none)
                Divider()
                ForEach(ProfileColor.allCases, id: \.self) { c in
                    HStack(spacing: 6) {
                        Circle()
                            .fill(ProfileSettingsView.swiftUIColor(for: c))
                            .frame(width: 10, height: 10)
                        Text(LocalizedStringKey(c.label))
                    }
                    .tag(Optional(c))
                }
            }
            .frame(width: 240)

            HStack {
                Button(NSLocalizedString("Cancel", comment: "")) { onCancel() }
                    .keyboardShortcut(.cancelAction)
                Button(NSLocalizedString("Create", comment: "")) { onCreate(trimmed, color) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(trimmed.isEmpty)
            }
        }
        .padding(24)
    }
}

// MARK: - Settings Window Delegate

/// Intercepts close to treat as cancel.
final class SettingsWindowDelegate: NSObject, NSWindowDelegate {
    let originalProfile: Profile
    let onCancel: () -> Void

    init(originalProfile: Profile, onCancel: @escaping () -> Void) {
        self.originalProfile = originalProfile
        self.onCancel = onCancel
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        // The ProfileSettingsView's draft is discarded by onCancel.
        onCancel()
        return true
    }
}
