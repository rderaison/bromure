import ArgumentParser
import Cocoa
import Crypto
import Foundation
import IOKit
import SandboxEngine
import Sparkle
import SwiftUI
@preconcurrency import Virtualization

// Preferences and the workspace editor.

extension ACAppDelegate {
    /// Which Bromure a Preferences window edits: this Mac's template, or a
    /// connected remote's (its `/preferences` over the mirror's tunnel).
    enum PreferencesTarget: Hashable {
        case local
        case remote(UUID)
    }

    /// Bromure → Preferences… (⌘,). With no mirror window open this is the
    /// plain local editor. With remotes open, a picker at the top chooses
    /// whose defaults the window edits — preselected to the remote whose
    /// mirror window had focus when the menu fired, else this Mac — so ⌘,
    /// from a fat-client window edits THAT server's settings, not this Mac's.
    /// About, with the Jenkins build and commit (BuildInfo).
    @objc func showAboutPanelAction(_ sender: Any?) { BuildInfo.showAboutPanel() }

    @objc func openPreferencesAction(_ sender: Any?) {
        if let win = preferencesWindow {
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let focusedMirror = (NSApp.keyWindow as? RemoteHostWindow)
            ?? (NSApp.mainWindow as? RemoteHostWindow)
        let initial: PreferencesTarget = focusedMirror.map { .remote($0.controller.host.id) } ?? .local
        let hosts = remoteHostWindows.values
            .map { PreferencesRemoteHost(id: $0.controller.host.id, name: $0.controller.host.name) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        let pickerBar: CGFloat = hosts.isEmpty ? 0 : 44
        let ideal = ProfileEditorView.idealWindowSize
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: ideal.width, height: ideal.height + pickerBar),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        win.contentMinSize = NSSize(width: ProfileEditorView.minWindowSize.width,
                                    height: ProfileEditorView.minWindowSize.height + pickerBar)
        win.title = Self.preferencesTitle(for: initial, hosts: hosts)
        placeSettingsWindow(win, avoiding: editorWindow)
        win.isReleasedWhenClosed = false
        win.delegate = self
        // Whether there is a Billing pane.
        Task { await CloudAccount.shared.refresh() }
        win.contentView = NSHostingView(rootView: PreferencesWindowView(
            hosts: hosts,
            initialTarget: initial,
            makeLocalEditor: { [weak self] in
                self.map { AnyView($0.makeLocalPreferencesEditor()) } ?? AnyView(EmptyView())
            },
            loadRemote: { [weak self] hostID in
                guard let self, let c = self.remoteController(for: hostID) else {
                    throw GuestExecError.connectionFailed
                }
                let doc = try await c.fetchPreferencesDoc()
                let data = try JSONSerialization.data(withJSONObject: doc)
                let profile = try JSONDecoder.iso8601().decode(Profile.self, from: data)
                let refs = (doc["configuredCredentialRefs"] as? [String])?
                    .compactMap { CredentialRef(wireID: $0) }
                let models = try await c.fetchModelSettings()
                return RemotePreferences(profile: profile, credentialRefs: refs, modelSettings: models)
            },
            makeRemoteEditor: { [weak self] hostID, prefs in
                self.map { AnyView($0.makeRemotePreferencesEditor(hostID: hostID, prefs)) }
                    ?? AnyView(EmptyView())
            },
            onTargetChange: { [weak win] target in
                win?.title = Self.preferencesTitle(for: target, hosts: hosts)
            }
        ))
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        preferencesWindow = win
    }

    /// Center a Preferences / workspace-editor window — cascaded off the other
    /// one when it's on screen, so the two never open exactly stacked.
    private func placeSettingsWindow(_ win: NSWindow, avoiding other: NSWindow?) {
        // The ideal size fits the whole sidebar; on a short screen, shrink to
        // the visible area (never below the window's minimum).
        if let vis = (NSApp.keyWindow?.screen ?? NSScreen.main)?.visibleFrame {
            var f = win.frame
            let minFrame = win.frameRect(forContentRect: NSRect(origin: .zero, size: win.contentMinSize))
            f.size.height = max(minFrame.height, min(f.height, vis.height - 40))
            f.size.width = max(minFrame.width, min(f.width, vis.width - 40))
            win.setFrame(f, display: false)
        }
        win.center()
        guard let other, other.isVisible else { return }
        // Top-left 28 pt right/down of the other window's.
        var f = win.frame
        f.origin.x = other.frame.minX + 28
        f.origin.y = other.frame.maxY - 28 - f.height
        if let vis = (other.screen ?? NSScreen.main)?.visibleFrame {
            f.origin.x = min(max(f.origin.x, vis.minX), max(vis.minX, vis.maxX - f.width))
            f.origin.y = min(max(f.origin.y, vis.minY), max(vis.minY, vis.maxY - f.height))
        }
        win.setFrame(f, display: false)
    }

    private static func preferencesTitle(for target: PreferencesTarget,
                                         hosts: [PreferencesRemoteHost]) -> String {
        if case .remote(let id) = target, let h = hosts.first(where: { $0.id == id }) {
            return String(format: NSLocalizedString("Preferences — %@",
                                                    comment: "Preferences window title for a remote host"),
                          h.name)
        }
        return NSLocalizedString("Bromure — Preferences", comment: "Preferences window title")
    }

    /// The mirror controller for an open remote-host window.
    func remoteController(for hostID: UUID) -> RemoteHostController? {
        remoteHostWindows[hostID]?.controller
    }

    private func closePreferencesWindow() {
        preferencesWindow?.close()
        preferencesWindow = nil
    }

    /// The editor over THIS Mac's template — what Preferences… always was.
    private func makeLocalPreferencesEditor() -> ProfileEditorView {
        let template = store.loadTemplate()
        return ProfileEditorView(
            profile: template,
            terminalDefaults: terminalDefaults,
            storageContext: nil,
            onSave: { [weak self] updated, _ in
                guard let self else { return }
                do {
                    try self.store.saveTemplate(updated)
                } catch {
                    self.showError(error,
                                    message: "Couldn't save preferences.")
                    return
                }
                self.closePreferencesWindow()
            },
            onCancel: { [weak self] in self?.closePreferencesWindow() },
            // File import stays off here (a key file is copied into ONE
            // workspace's folder; the template has none), but a host-agent
            // key is only a public key + socket, so new workspaces can
            // inherit it. The editor discovers sockets off the main thread.
            onListHostAgentKeys: { socket in try Self.listHostAgentKeys(socket: socket) },
            claudeAccountSavedAt: { [weak self] in self?.mitmEngine?.claudeSubscriptionStore.record(for: nil)?.savedAt },
            claudeReauthRequiredAt: { [weak self] in self?.mitmEngine?.claudeSubscriptionStore.reauthRequiredAt(for: nil) },
            codexReauthRequiredAt: { [weak self] in self?.mitmEngine?.codexSubscriptionStore.reauthRequiredAt(for: nil) },
            grokReauthRequiredAt: { [weak self] in self?.mitmEngine?.grokSubscriptionStore.reauthRequiredAt(for: nil) },
            kimiReauthRequiredAt: { [weak self] in self?.mitmEngine?.kimiSubscriptionStore.reauthRequiredAt(for: nil) },
            onRegisterClaude: { [weak self] in
                self?.beginSubscriptionRegistration(provider: .claude, scope: .alwaysShared)
            },
            onForgetClaude: { [weak self] in
                try? self?.mitmEngine?.claudeSubscriptionStore.forget(for: nil)
                NotificationCenter.default.post(name: .bromureSubscriptionStoresChanged, object: nil)
            },
            codexAccountSavedAt: { [weak self] in self?.mitmEngine?.codexSubscriptionStore.record(for: nil)?.savedAt },
            onRegisterCodex: { [weak self] in
                self?.beginSubscriptionRegistration(provider: .codex, scope: .alwaysShared)
            },
            onForgetCodex: { [weak self] in
                try? self?.mitmEngine?.codexSubscriptionStore.forget(for: nil)
                NotificationCenter.default.post(name: .bromureSubscriptionStoresChanged, object: nil)
            },
            grokAccountSavedAt: { [weak self] in self?.mitmEngine?.grokSubscriptionStore.record(for: nil)?.savedAt },
            onRegisterGrok: { [weak self] in
                self?.beginSubscriptionRegistration(provider: .grok, scope: .alwaysShared)
            },
            onForgetGrok: { [weak self] in
                try? self?.mitmEngine?.grokSubscriptionStore.forget(for: nil)
                NotificationCenter.default.post(name: .bromureSubscriptionStoresChanged, object: nil)
            },
            kimiAccountSavedAt: { [weak self] in self?.mitmEngine?.kimiSubscriptionStore.record(for: nil)?.savedAt },
            onRegisterKimi: { [weak self] in
                self?.beginSubscriptionRegistration(provider: .kimi, scope: .alwaysShared)
            },
            onForgetKimi: { [weak self] in
                try? self?.mitmEngine?.kimiSubscriptionStore.forget(for: nil)
                NotificationCenter.default.post(name: .bromureSubscriptionStoresChanged, object: nil)
            },
            nousAccountSavedAt: { [weak self] in self?.mitmEngine?.nousSubscriptionStore.record(for: nil)?.savedAt },
            nousReauthRequiredAt: { [weak self] in self?.mitmEngine?.nousSubscriptionStore.reauthRequiredAt(for: nil) },
            onRegisterNous: { [weak self] in
                self?.beginSubscriptionRegistration(provider: .nous, scope: .alwaysShared)
            },
            onForgetNous: { [weak self] in
                try? self?.mitmEngine?.nousSubscriptionStore.forget(for: nil)
                NotificationCenter.default.post(name: .bromureSubscriptionStoresChanged, object: nil)
            },
            onFetchFusionModels: { provider, authMode, apiKey, completion in
                Task {
                    let m = await Fusion.listModels(provider: provider, authMode: authMode,
                                                    apiKey: apiKey, profileID: nil)
                    await MainActor.run { completion(m) }
                }
            }
        )
        .withSubscriptionHealth({ [weak self] provider in self?.localSubscriptionHealth(provider, profileID: nil) })
    }

    /// The same editor over a REMOTE's template, round-tripped through its
    /// `/preferences` (secrets blanked on the way in, preserved on save —
    /// exactly like the mirror window's workspace editor). Subscription
    /// registration runs on the remote into its SHARED store (profile nil);
    /// the Local Models pane targets the remote's engine. Host-only affordances
    /// with no remote counterpart (forget, SSH-key import) stay hidden.
    private func makeRemotePreferencesEditor(hostID: UUID, _ prefs: RemotePreferences) -> ProfileEditorView {
        let controller = remoteController(for: hostID)
        let window = remoteHostWindows[hostID]
        return ProfileEditorView(
            profile: prefs.profile,
            isNew: false,
            terminalDefaults: terminalDefaults,
            storageContext: nil,
            remoteCredentialRefs: prefs.credentialRefs,
            onSave: { [weak self] edited, _ in
                guard let self, let controller else { return }
                guard var doc = Self.codableToDict(edited) else { return }
                // An empty kubeconfigs array is omitted by the encoder; send it
                // explicitly so removing the last context sticks server-side.
                if edited.kubeconfigs.isEmpty { doc["kubeconfigs"] = [[String: Any]]() }
                Task { @MainActor [weak self] in
                    do {
                        try await controller.savePreferencesDoc(doc)
                        self?.closePreferencesWindow()
                    } catch {
                        self?.showError(error, message: String(
                            format: NSLocalizedString("Couldn't save the preferences on %@.", comment: ""),
                            controller.host.name))
                    }
                }
            },
            onCancel: { [weak self] in self?.closePreferencesWindow() },
            claudeAccountSavedAt: { [weak controller] in controller?.subscriptionStatus["claude"]?.registeredAt },
            claudeReauthRequiredAt: { [weak controller] in controller?.subscriptionStatus["claude"]?.reauthRequiredAt },
            codexReauthRequiredAt: { [weak controller] in controller?.subscriptionStatus["codex"]?.reauthRequiredAt },
            grokReauthRequiredAt: { [weak controller] in controller?.subscriptionStatus["grok"]?.reauthRequiredAt },
            kimiReauthRequiredAt: { [weak controller] in controller?.subscriptionStatus["kimi"]?.reauthRequiredAt },
            onRegisterClaude: { [weak window] in window?.beginRemoteRegistration(.claude, nil) },
            onForgetClaude: { [weak controller] in controller?.forgetRemoteSubscription(provider: "claude", profileID: nil) },
            codexAccountSavedAt: { [weak controller] in controller?.subscriptionStatus["codex"]?.registeredAt },
            onRegisterCodex: { [weak window] in window?.beginRemoteRegistration(.codex, nil) },
            onForgetCodex: { [weak controller] in controller?.forgetRemoteSubscription(provider: "codex", profileID: nil) },
            grokAccountSavedAt: { [weak controller] in controller?.subscriptionStatus["grok"]?.registeredAt },
            onRegisterGrok: { [weak window] in window?.beginRemoteRegistration(.grok, nil) },
            onForgetGrok: { [weak controller] in controller?.forgetRemoteSubscription(provider: "grok", profileID: nil) },
            kimiAccountSavedAt: { [weak controller] in controller?.subscriptionStatus["kimi"]?.registeredAt },
            onRegisterKimi: { [weak window] in window?.beginRemoteRegistration(.kimi, nil) },
            onForgetKimi: { [weak controller] in controller?.forgetRemoteSubscription(provider: "kimi", profileID: nil) },
            nousAccountSavedAt: { [weak controller] in controller?.subscriptionStatus["hermes"]?.registeredAt },
            nousReauthRequiredAt: { [weak controller] in controller?.subscriptionStatus["hermes"]?.reauthRequiredAt },
            onRegisterNous: { [weak window] in window?.beginRemoteRegistration(.nous, nil) },
            onForgetNous: { [weak controller] in controller?.forgetRemoteSubscription(provider: "hermes", profileID: nil) },
            localModelsRemoteAny: controller?.modelBackend(),
            // The remote's Preferences → Models: edited as a draft here, PUT
            // back on Save (keys the user didn't retype stay redacted → kept).
            modelsPane: .remoteGlobal(prefs.modelSettings),
            onSaveGlobalModels: { [weak self] settings in
                guard let controller else { return }
                Task { @MainActor [weak self] in
                    do {
                        try await controller.saveModelSettings(settings)
                    } catch {
                        self?.showError(error, message: String(
                            format: NSLocalizedString("Couldn't save the model settings on %@.", comment: ""),
                            controller.host.name))
                    }
                }
            }
        )
        .withHostFolders(controller.map { .remote($0.host) })
        .withHostOffer(controller?.hostOffer ?? .everything)
        .withSubscriptionHealth({ [weak controller] provider in provider.subscriptionKey.flatMap { controller?.subscriptionStatus[$0]?.loginHealth } })
    }

    @objc func openRemoteAccessAction(_ sender: Any?) {
        if let win = remoteAccessWindow {
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 560),
            styleMask: [.titled, .closable],
            backing: .buffered, defer: false)
        win.title = NSLocalizedString("Remote Access", comment: "Remote access window title")
        win.center()
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.contentView = NSHostingView(rootView: RemoteAccessSettingsView(
            status: { [weak self] in MainActor.assumeIsolated { self?.remoteAccessStatus() ?? [:] } },
            apply: { [weak self] spec in MainActor.assumeIsolated { self?.remoteAccessApply(spec) ?? ["error": "unavailable"] } },
            addKey: { [weak self] key in MainActor.assumeIsolated { self?.remoteAccessAddKey(key) ?? ["error": "unavailable"] } },
            removeKey: { [weak self] sel in MainActor.assumeIsolated { self?.remoteAccessRemoveKey(sel) ?? ["error": "unavailable"] } }
        ))
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        remoteAccessWindow = win
    }

    /// A workspace's editor opened on one pane: a freshly built editor reads
    /// `pendingWorkspaceCategory` on init; one already open for this
    /// workspace is switched by the targeted notification.
    func openEditorWindow(editing profile: Profile, category: EditorCategory) {
        ProfileEditorView.pendingWorkspaceCategory = (profile.id, category)
        openEditorWindow(editing: profile)
        DispatchQueue.main.async {
            ProfileEditorView.pendingWorkspaceCategory = nil
            NotificationCenter.default.post(
                name: .bromureACSelectEditorCategory,
                object: "workspace:\(profile.id.uuidString.lowercased()):\(category.rawValue.lowercased())")
        }
    }

    func openEditorWindow(editing: Profile?) {
        // Reuse the open editor ONLY when it's already editing this same
        // profile; for a different profile (or a new-profile draft) tear the
        // old one down and rebuild. The previous guard re-surfaced whatever
        // editor was open regardless of `editing`, so once any profile's
        // Settings had been opened, every later "Settings" click re-showed
        // that same window. Only an OPEN editor is reused: a closed one is
        // forgotten (its session), so reopening reads the rules in force.
        if let existing = editorWindow {
            if editorEditingProfile?.id == editing?.id {
                existing.makeKeyAndOrderFront(nil)
                return
            }
            closeEditorWindow()
        }
        editorEditingProfile = editing

        let ideal = ProfileEditorView.idealWindowSize
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: ideal.width, height: ideal.height),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        win.contentMinSize = NSSize(width: ProfileEditorView.minWindowSize.width,
                                    height: ProfileEditorView.minWindowSize.height)
        win.title = editing?.name ?? NSLocalizedString("New workspace", comment: "editor window title")
        placeSettingsWindow(win, avoiding: preferencesWindow)
        // For new profiles, hand the editor a draft pre-populated from
        // the user's preferences template (Bromure → Preferences…)
        // and a numbered placeholder name so the user can save
        // immediately without typing one. Existing profiles keep
        // their own values.
        let initialDraft: Profile? = editing
            ?? store.newProfileFromTemplate(name: nextDefaultProfileName())
        // An existing workspace's firewall edits apply as they're made (a
        // new one has nothing running to apply them to).
        let live = editing.map { p in
            FirewallLiveEdit(profileID: p.id, opening: p.egressRules) { [weak self] text in
                self?.commitFirewallRules(text, profileID: p.id) ?? false
            }
        }
        win.contentView = NSHostingView(rootView: ProfileEditorView(
            profile: initialDraft,
            isNew: editing == nil,
            terminalDefaults: terminalDefaults,
            storageContext: makeStorageContext(for: editing),
            siblingWorkspaces: profiles.filter { $0.id != editing?.id }
                .map { WorkspaceRef(id: $0.id, name: $0.name) },
            onSave: { profile, generateSSH in
                self.handleEditorSave(profile: profile, generateSSH: generateSSH, editing: editing)
            },
            onCancel: { self.closeEditorWindow() },
            onFirewallEdited: live.map { live in { live.edited($0) } },
            onTitleChange: { [weak win] title in win?.title = title },
            onImportSSHKey: { [weak self] url, passphrase, label in
                // Import requires a saved profile (we need an id for
                // the on-disk path + keychain account). For new
                // profiles, save once first.
                guard let self else {
                    throw NSError(domain: "BromureAC", code: 1, userInfo: [
                        NSLocalizedDescriptionKey: "App not available"])
                }
                let target = editing ?? self.store.newProfileFromTemplate(name: "")
                if editing == nil {
                    try self.store.save(target)
                }
                return try self.importSSHKey(at: url, passphrase: passphrase,
                                              label: label, for: target)
            },
            onRemoveSSHKey: { [weak self] key in
                guard let self, let editing else { return }
                self.removeImportedSSHKey(key, for: editing)
            },
            // Socket discovery runs off the main thread inside the editor.
            onListHostAgentKeys: { socket in try Self.listHostAgentKeys(socket: socket) },
            consentGrants: editing.flatMap { p in
                mitmEngine.map { Self.consentGrantControls($0.consent, profileID: p.id) }
            },
            claudeAccountSavedAt: (editing ?? initialDraft).map { p in
                { [weak self] in
                    self?.mitmEngine?.claudeSubscriptionStore.record(for: p.id)?.savedAt
                        ?? self?.mitmEngine?.claudeSubscriptionStore.record(for: nil)?.savedAt
                }
            },
            claudeReauthRequiredAt: (editing ?? initialDraft).map { p in
                { [weak self] in self?.mitmEngine?.claudeSubscriptionStore.reauthRequiredAt(for: p.id) }
            },
            codexReauthRequiredAt: (editing ?? initialDraft).map { p in
                { [weak self] in self?.mitmEngine?.codexSubscriptionStore.reauthRequiredAt(for: p.id) }
            },
            grokReauthRequiredAt: (editing ?? initialDraft).map { p in
                { [weak self] in self?.mitmEngine?.grokSubscriptionStore.reauthRequiredAt(for: p.id) }
            },
            kimiReauthRequiredAt: (editing ?? initialDraft).map { p in
                { [weak self] in self?.mitmEngine?.kimiSubscriptionStore.reauthRequiredAt(for: p.id) }
            },
            onRegisterClaude: (editing ?? initialDraft).map { p in
                { [weak self] in self?.beginSubscriptionRegistration(provider: .claude, scope: .askPerSession(p.id)) }
            },
            onForgetClaude: (editing ?? initialDraft).map { p in
                { [weak self] in
                    // Clear the scope actually in effect: this workspace's own
                    // per-profile login if it has one, otherwise the shared/global
                    // one it was inheriting (so "Log out" is never a no-op).
                    let store = self?.mitmEngine?.claudeSubscriptionStore
                    if store?.hasProfileRecord(p.id) == true { try? store?.forget(for: p.id) }
                    else { try? store?.forget(for: nil) }
                    NotificationCenter.default.post(name: .bromureSubscriptionStoresChanged, object: nil)
                }
            },
            codexAccountSavedAt: (editing ?? initialDraft).map { p in
                { [weak self] in
                    self?.mitmEngine?.codexSubscriptionStore.record(for: p.id)?.savedAt
                        ?? self?.mitmEngine?.codexSubscriptionStore.record(for: nil)?.savedAt
                }
            },
            onRegisterCodex: (editing ?? initialDraft).map { p in
                { [weak self] in self?.beginSubscriptionRegistration(provider: .codex, scope: .askPerSession(p.id)) }
            },
            onForgetCodex: (editing ?? initialDraft).map { p in
                { [weak self] in
                    // Clear the scope actually in effect: this workspace's own
                    // per-profile login if it has one, otherwise the shared/global
                    // one it was inheriting (so "Log out" is never a no-op).
                    let store = self?.mitmEngine?.codexSubscriptionStore
                    if store?.hasProfileRecord(p.id) == true { try? store?.forget(for: p.id) }
                    else { try? store?.forget(for: nil) }
                    NotificationCenter.default.post(name: .bromureSubscriptionStoresChanged, object: nil)
                }
            },
            grokAccountSavedAt: (editing ?? initialDraft).map { p in
                { [weak self] in
                    self?.mitmEngine?.grokSubscriptionStore.record(for: p.id)?.savedAt
                        ?? self?.mitmEngine?.grokSubscriptionStore.record(for: nil)?.savedAt
                }
            },
            onRegisterGrok: (editing ?? initialDraft).map { p in
                { [weak self] in self?.beginSubscriptionRegistration(provider: .grok, scope: .askPerSession(p.id)) }
            },
            onForgetGrok: (editing ?? initialDraft).map { p in
                { [weak self] in
                    // Clear the scope actually in effect: this workspace's own
                    // per-profile login if it has one, otherwise the shared/global
                    // one it was inheriting (so "Log out" is never a no-op).
                    let store = self?.mitmEngine?.grokSubscriptionStore
                    if store?.hasProfileRecord(p.id) == true { try? store?.forget(for: p.id) }
                    else { try? store?.forget(for: nil) }
                    NotificationCenter.default.post(name: .bromureSubscriptionStoresChanged, object: nil)
                }
            },
            kimiAccountSavedAt: (editing ?? initialDraft).map { p in
                { [weak self] in
                    self?.mitmEngine?.kimiSubscriptionStore.record(for: p.id)?.savedAt
                        ?? self?.mitmEngine?.kimiSubscriptionStore.record(for: nil)?.savedAt
                }
            },
            onRegisterKimi: (editing ?? initialDraft).map { p in
                { [weak self] in self?.beginSubscriptionRegistration(provider: .kimi, scope: .askPerSession(p.id)) }
            },
            onForgetKimi: (editing ?? initialDraft).map { p in
                { [weak self] in
                    // Clear the scope actually in effect: this workspace's own
                    // per-profile login if it has one, otherwise the shared/global
                    // one it was inheriting (so "Log out" is never a no-op).
                    let store = self?.mitmEngine?.kimiSubscriptionStore
                    if store?.hasProfileRecord(p.id) == true { try? store?.forget(for: p.id) }
                    else { try? store?.forget(for: nil) }
                    NotificationCenter.default.post(name: .bromureSubscriptionStoresChanged, object: nil)
                }
            },
            nousAccountSavedAt: (editing ?? initialDraft).map { p in
                { [weak self] in
                    self?.mitmEngine?.nousSubscriptionStore.record(for: p.id)?.savedAt
                        ?? self?.mitmEngine?.nousSubscriptionStore.record(for: nil)?.savedAt
                }
            },
            nousReauthRequiredAt: (editing ?? initialDraft).map { p in
                { [weak self] in self?.mitmEngine?.nousSubscriptionStore.reauthRequiredAt(for: p.id) }
            },
            onRegisterNous: (editing ?? initialDraft).map { p in
                { [weak self] in self?.beginSubscriptionRegistration(provider: .nous, scope: .askPerSession(p.id)) }
            },
            onForgetNous: (editing ?? initialDraft).map { p in
                { [weak self] in
                    let store = self?.mitmEngine?.nousSubscriptionStore
                    if store?.hasProfileRecord(p.id) == true { try? store?.forget(for: p.id) }
                    else { try? store?.forget(for: nil) }
                    NotificationCenter.default.post(name: .bromureSubscriptionStoresChanged, object: nil)
                }
            },
            onFetchFusionModels: { provider, authMode, apiKey, completion in
                let pid = (editing ?? initialDraft)?.id
                Task {
                    let m = await Fusion.listModels(provider: provider, authMode: authMode,
                                                    apiKey: apiKey, profileID: pid)
                    await MainActor.run { completion(m) }
                }
            }
        )
        .withSubscriptionHealth({ [weak self] provider in self?.localSubscriptionHealth(provider, profileID: editing?.id) }))
        win.isReleasedWhenClosed = false
        win.makeKeyAndOrderFront(nil)
        // Closed any way but a save (Cancel, the close button, another
        // workspace's editor taking its place): the firewall edits go back,
        // and the window is forgotten.
        editorSession = SettingsWindowSession(window: win, live: live) { [weak self] gone in
            guard let self, self.editorSession === gone else { return }
            self.editorSession = nil
            self.editorEditingProfile = nil
        }
    }

    /// Snapshot of where this profile's data lives + how to nuke it.
    /// Re-read each time the editor opens so sizes / version reflect the
    /// latest state. Closures route to the existing reset handlers,
    /// which own their own confirmation alerts.
    func makeStorageContext(for editing: Profile?) -> ProfileStorageContext {
        let baseURL = imageManager.baseDiskURL
        let buildDate = (try? FileManager.default.attributesOfItem(
            atPath: imageManager.versionStampURL.path)[.modificationDate]) as? Date
        guard let editing else {
            return ProfileStorageContext(
                baseImageURL: baseURL,
                baseImageVersion: readCurrentBaseVersion(),
                baseImageBuildDate: buildDate,
                profileDiskURL: nil,
                profileHomeURL: nil,
                profileHomeImageURL: nil,
                isRunning: false,
                onResetDisk: {},
                onResetHome: {},
                onUpgradeHome: nil,
                onRestoreHome: nil
            )
        }
        let homeImage = store.homeImageURL(for: editing)
        let hasHomeImage = editing.homeModel == .ext4
            && FileManager.default.fileExists(atPath: homeImage.path)
        var context = ProfileStorageContext(
            baseImageURL: baseURL,
            baseImageVersion: readCurrentBaseVersion(),
            baseImageBuildDate: buildDate,
            profileDiskURL: store.diskURL(for: editing),
            profileHomeURL: editing.homeModel == .virtiofs
                ? store.homeDirectory(for: editing) : nil,
            profileHomeImageURL: hasHomeImage ? homeImage : nil,
            isRunning: isAttached(editing.id),
            onResetDisk: { [weak self] in self?.resetProfile(editing) },
            onResetHome: { [weak self] in self?.resetHomeProfile(editing) },
            onUpgradeHome: editing.homeModel == .virtiofs
                ? { [weak self] in self?.armHomeStorageUpgrade(editing) }
                : nil,
            onRestoreHome: editing.homeModel == .ext4
                ? { [weak self] in self?.restoreHomeStorage(editing) }
                : nil
        )
        context.homeImageFile = editing.homeModel == .ext4 ? homeImage : nil
        context.remeasure = { [weak self] in self?.makeStorageContext(for: editing) }
        return context
    }

    func closeEditorWindow() {
        editorSession?.close()
        editorSession = nil
        editorEditingProfile = nil
    }

    func openSSHWindow(for profile: Profile) {
        guard let pub = profile.sshPublicKey else { return }
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 280),
            styleMask: [.titled, .closable],
            backing: .buffered, defer: false
        )
        win.title = "SSH public key"
        win.center()
        win.contentView = NSHostingView(rootView: SSHKeyView(
            profileName: profile.name,
            publicKey: pub,
            onDone: { self.sshWindow?.close(); self.sshWindow = nil }
        ))
        win.isReleasedWhenClosed = false
        win.makeKeyAndOrderFront(nil)
        sshWindow = win
    }
}
