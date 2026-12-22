import ArgumentParser
import Cocoa
import Crypto
import Foundation
import IOKit
import SandboxEngine
import Sparkle
import SwiftUI
@preconcurrency import Virtualization

// The first workspace, and what older versions left behind.

extension ACAppDelegate {
    /// Deep-copy a profile (new UUID, new MAC) using `ProfileStore.duplicate`.
    /// Includes the system disk + home dir via APFS clonefile, the encrypted
    /// secrets blob, host-only ssh material, and every credential — but
    /// skips the suspended VM state (a snapshot tied to the source's MAC
    /// can't safely resume on the duplicate).
    /// Pick a default name for a brand-new profile that doesn't
    /// collide with any existing profile name. Walks "Default profile",
    /// "Default profile 2", "Default profile 3", … and returns the
    /// first one not currently taken (case-insensitive comparison so
    /// users typing "default profile" don't get an unexpected dupe).
    func nextDefaultProfileName() -> String {
        let base = NSLocalizedString("Default workspace",
                                      comment: "Placeholder name for a new profile")
        let existing = Set(profiles.map { $0.name.lowercased() })
        if !existing.contains(base.lowercased()) { return base }
        var n = 2
        while existing.contains("\(base) \(n)".lowercased()) { n += 1 }
        return "\(base) \(n)"
    }

    func duplicateProfile(_ source: Profile) {
        let copyName = source.name + " " + NSLocalizedString("copy", comment: "")
        do {
            _ = try store.duplicate(source, named: copyName)
        } catch {
            showError(error, message: "Couldn't duplicate “\(source.name)”.")
            return
        }
        profiles = store.loadAll()
        refreshSidebar()
    }

    /// editing == nil → create. editing != nil → modify in place.
    /// End of the onboarding wizard: fold the chosen config files into a first
    /// workspace, finish the parts that need a saved profile (SSH keys) or the
    /// credential stores (subscription logins), then show the summary.
    ///
    /// An empty `findings` means the user declined the scan or ticked nothing —
    /// we still create nothing and simply leave setup, matching "No thanks".
    @MainActor
    func finishOnboarding(_ findings: [ConfigScan.Finding]) {
        guard let wizard = onboarding else { leaveOnboarding(); return }

        if findings.isEmpty {
            // Declined or nothing ticked. For an explicit new-workspace run
            // that means "just give me the editor" — don't make them read a
            // summary of nothing.
            if wizard.purpose == .newWorkspace {
                onboarding = nil
                if let w = mainWindow { w.close() }
                mainWindow = nil
                showUnifiedWindowAsHome()
                openEditorWindow(editing: nil)
                return
            }
            wizard.summary = nil
            // First run still gets the Models step: signing in there is how
            // a fresh Mac with nothing to import ends up with working agents.
            wizard.step = wizard.showsModels ? .models : .done
            renderSetup()
            return
        }

        // First run folds into the one workspace a fresh install will have;
        // an explicit "new workspace" run always mints its own.
        var profile = wizard.purpose == .newWorkspace
            ? store.newProfileFromTemplate(name: nextDefaultProfileName())
            : (profiles.first ?? store.newProfileFromTemplate(name: nextDefaultProfileName()))
        let summary = ConfigScan.apply(findings, to: &profile)
        do { try store.save(profile) } catch {
            FileHandle.standardError.write(Data(
                "[onboarding] couldn't save the workspace: \(error)\n".utf8))
        }
        // First run: what was imported is how you work everywhere, not just
        // in this one workspace — it becomes the settings every workspace
        // starts from (git identity and config, registry, cloud and git
        // credentials). SSH keys copy into a workspace's own folder, so they
        // stay with this one.
        if wizard.purpose != .newWorkspace {
            var template = store.loadTemplate()
            // Not subscriptions (global stores already, and reading one again
            // would ask for keychain access twice) nor SSH keys.
            let shared = findings.filter { f in
                switch f.payload {
                case .keychainSubscription, .subscription, .sshKey: return false
                default: return true
                }
            }
            _ = ConfigScan.apply(shared, to: &template)
            do { try store.saveTemplate(template) } catch {
                FileHandle.standardError.write(Data(
                    "[onboarding] couldn't save the workspace template: \(error)\n".utf8))
            }
        }

        // SSH keys copy into the profile directory, so they need it saved first.
        for key in summary.deferredSSHKeys {
            do {
                let imported = try importSSHKey(at: key.url, passphrase: nil,
                                                label: key.label, for: profile)
                profile.importedSSHKeys.append(imported)
            } catch {
                // A passphrase-protected key can't be imported unattended; the
                // user can add it from the editor, where we can prompt.
                FileHandle.standardError.write(Data(
                    "[onboarding] ssh key \(key.label) skipped: \(error)\n".utf8))
            }
        }
        // Subscription logins live in the MITM stores, not the profile; agent
        // API keys register their provider in the global Models settings, so
        // every workspace (not just this draft) can run that agent.
        for sub in summary.subscriptions { applyImportedSubscription(sub) }
        registerImportedAgentKeys(summary.agentKeys)

        try? store.save(profile)
        profiles = store.loadAll()

        wizard.createdProfileID = profile.id
        wizard.summary = summary
        wizard.step = wizard.showsModels ? .models : .done
        renderSetup()
    }

    /// Hand a workspace's AWS credentials to the host-side credential server:
    /// static keys as they are; an SSO profile (or any Bedrock route, whose
    /// requests the host signs) resolved through the SSO cache, with a refresh
    /// loop that keeps the material current. Used at launch and again when a
    /// live model change moves the workspace onto Bedrock.
    @MainActor
    func pushAWSCredentials(for profile: Profile, engine: MitmEngine) {
        guard profile.awsCredentials.authMode == .ssoProfile || profile.usesBedrockRoute else {
            engine.awsCreds.setCredentials(profile.awsCredentials, for: profile.id)
            return
        }
        guard profile.awsCredentials.authMode == .ssoProfile else {
            // Bedrock on static keys (or a Bedrock API key with no AWS
            // credentials at all): nothing to resolve.
            engine.awsCreds.setCredentials(profile.awsCredentials, for: profile.id)
            return
        }
        let profileID = profile.id
        let ssoProfileName = profile.awsCredentials.ssoProfileName
        let awsCreds = profile.awsCredentials
        ssoRefreshTasks[profileID]?.cancel()
        FileHandle.standardError.write(Data(
            "[sso] resolving credentials for SSO profile '\(ssoProfileName)'\n".utf8))
        Task { [weak engine, weak self] in
            guard let engine else { return }
            do {
                let resolved = try await AWSSSOResolver.resolve(
                    profileName: ssoProfileName,
                    progress: { msg in
                        FileHandle.standardError.write(Data("[sso] \(msg)\n".utf8))
                    }
                )
                var creds = awsCreds
                creds.accessKeyID = resolved.accessKeyID
                creds.secretAccessKey = resolved.secretAccessKey
                creds.sessionToken = resolved.sessionToken
                if creds.region.isEmpty { creds.region = resolved.region }
                engine.awsCreds.setCredentials(creds, for: profileID)

                self?.ssoRefreshTasks[profileID] = AWSSSOResolver.startRefreshLoop(
                    profileName: ssoProfileName,
                    initialExpiration: resolved.expiration,
                    onRefresh: { [weak engine] newCreds in
                        var updated = awsCreds
                        updated.accessKeyID = newCreds.accessKeyID
                        updated.secretAccessKey = newCreds.secretAccessKey
                        updated.sessionToken = newCreds.sessionToken
                        engine?.awsCreds.setCredentials(updated, for: profileID)
                        FileHandle.standardError.write(Data(
                            "[sso] refreshed credentials for '\(ssoProfileName)'\n".utf8))
                    },
                    onError: { error in
                        FileHandle.standardError.write(Data(
                            "[sso] refresh failed: \(error.localizedDescription)\n".utf8))
                    }
                )
            } catch {
                FileHandle.standardError.write(Data(
                    "[sso] credential resolution failed: \(error.localizedDescription)\n".utf8))
                engine.awsCreds.setCredentials(awsCreds, for: profileID)
            }
        }
    }

    /// A workspace whose Claude Code authenticated through Amazon Bedrock under
    /// the old per-agent picker keeps doing so: it gets a per-workspace model
    /// override (the global settings + Bedrock, Claude pointed at it), because
    /// the launch overlay would otherwise re-auth Claude from the global
    /// Anthropic provider. Idempotent — an override, once written, is the
    /// user's to edit.
    @MainActor
    func migrateBedrockWorkspaces() {
        let global = ModelSettingsStore.shared.settings
        var changed = false
        for var p in profiles {
            guard let override = p.bedrockModelOverride(global: global) else { continue }
            p.modelOverride = override
            do {
                try store.update(p)
                changed = true
                InferenceLog.shared.record(
                    "[models] \(p.name): kept Claude Code on Amazon Bedrock via a workspace override")
            } catch {
                FileHandle.standardError.write(Data(
                    "[models] couldn't save the Bedrock override for \(p.name): \(error)\n".utf8))
            }
        }
        if changed { profiles = store.loadAll() }
    }

    /// A workspace that names its own local engine on its record (engine
    /// URL + model, routed local) keeps it: written as its model override,
    /// where the Models pane shows it — the global default no longer
    /// replaces it at launch. Idempotent (the old fields are cleared).
    @MainActor
    func migrateLegacyLocalEngineWorkspaces() {
        let global = ModelSettingsStore.shared.settings
        var changed = false
        for p in profiles {
            guard let moved = p.migratedLegacyLocalEngine(global: global) else { continue }
            do {
                try store.update(moved)
                changed = true
                InferenceLog.shared.record(
                    "[models] \(p.name): kept its own local engine via a workspace override")
            } catch {
                FileHandle.standardError.write(Data(
                    "[models] couldn't save the local-engine override for \(p.name): \(error)\n".utf8))
            }
        }
        if changed { profiles = store.loadAll() }
    }

    /// Pre-5.0 omp custom servers still on a workspace's agent (issue #36):
    /// moved into that workspace's model override, where they're visible
    /// and removable. Idempotent — the agent no longer carries one after.
    @MainActor
    func migrateLegacyOmpWorkspaces() {
        let global = ModelSettingsStore.shared.settings
        var changed = false
        for p in profiles {
            guard let moved = p.migratedLegacyOmpCustom(global: global) else { continue }
            do {
                try store.update(moved)
                changed = true
                InferenceLog.shared.record(
                    "[models] \(p.name): moved omp's custom server into the workspace's model settings")
            } catch {
                FileHandle.standardError.write(Data(
                    "[models] couldn't move omp's custom server for \(p.name): \(error)\n".utf8))
            }
        }
        if changed { profiles = store.loadAll() }
    }

    /// Register imported agent API keys as global model providers. A provider
    /// the user already configured (key or subscription) is never clobbered.
    /// omp is provider-agnostic — no env var maps to it, so nothing to do.
    @MainActor
    private func registerImportedAgentKeys(_ keys: [(tool: Profile.Tool, value: String)]) {
        let models = ModelSettingsStore.shared
        for (tool, value) in keys where !tool.switchesProvider {
            let provider = ModelProvider.native(for: tool)
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if let cred = models.settings.credential(provider), cred.isUsable { continue }
            models.setProvider(provider, apiKey: trimmed)
        }
    }

    /// Reflect a host-side subscription login in the global Models settings:
    /// the provider becomes usable in subscription mode (keeping any key it
    /// already had). Launch consults the real login regardless, but the pane
    /// should tell the truth even before it is opened.
    @MainActor
    func markProviderSubscribed(_ provider: ModelProvider) {
        let models = ModelSettingsStore.shared
        let existing = models.settings.credential(provider)
        guard existing?.useSubscription != true else { return }
        models.setProvider(provider, apiKey: existing?.apiKey, useSubscription: true,
                           baseURL: existing?.baseURL)
    }

    /// Write a subscription login lifted from the user's own CLI config into the
    /// matching store as the SHARED credential. `expiresAt: .distantPast` forces
    /// a proactive refresh on first use, which both establishes the real expiry
    /// and proves the refresh path — the same contract registration uses.
    @MainActor
    private func applyImportedSubscription(_ sub: ConfigScan.SubscriptionImport) {
        guard let engine = mitmEngine else { return }
        switch sub.provider {
        case "claude":
            try? engine.claudeSubscriptionStore.update(
                ClaudeSubscriptionRecord(accessToken: sub.access, refreshToken: sub.refresh,
                                         expiresAt: .distantPast, savedAt: Date()),
                for: nil)
        case "codex":
            try? engine.codexSubscriptionStore.update(
                CodexSubscriptionRecord(accessToken: sub.access, refreshToken: sub.refresh,
                                        idToken: "", expiresAt: .distantPast, savedAt: Date()),
                for: nil)
        case "grok":
            try? engine.grokSubscriptionStore.update(
                GrokSubscriptionRecord(accessToken: sub.access, refreshToken: sub.refresh,
                                       expiresAt: .distantPast, savedAt: Date()),
                for: nil)
        case "kimi":
            try? engine.kimiSubscriptionStore.update(
                KimiSubscriptionRecord(accessToken: sub.access, refreshToken: sub.refresh,
                                       expiresAt: .distantPast, savedAt: Date()),
                for: nil)
        default: break
        }
        switch sub.provider {
        case "claude": markProviderSubscribed(.anthropic)
        case "codex":  markProviderSubscribed(.openai)
        case "grok":   markProviderSubscribed(.xai)
        case "kimi":   markProviderSubscribed(.moonshot)
        default: break
        }
        NotificationCenter.default.post(name: .bromureSubscriptionStoresChanged, object: nil)
    }

    /// Tear the setup window down and land on the unified home.
    @MainActor
    func leaveOnboarding() {
        let created = onboarding?.createdProfileID
        let wasNewWorkspace = onboarding?.purpose == .newWorkspace
        let choseThisMac = onboarding?.mode == .thisMac
        // Back from client only: the wizard set up VMs and/or This Mac.
        if ClientOnlyMode.isOn {
            ClientOnlyMode.isOn = false
            setupStatusItem()
            reconcileBootLaunchAgent()
            refreshClientOnlyMenu()
        }
        onboarding?.agentsModel?.stopPolling()
        onboarding = nil
        if let w = mainWindow { w.close() }
        mainWindow = nil
        // This Mac: no VM, no image — the home is the new-session screen,
        // aimed at the Mac, from this launch on.
        if choseThisMac {
            UserDefaults.standard.set(true, forKey: LocalMachineHost.onboardedKey)
            showUnifiedWindowAsHome()
            if let id = LocalMachineHost.shared.machineID {
                unifiedWindow?.showNewSession(on: id)
            }
            return
        }
        // First run: the wizard asked everything it needs (credentials, then
        // models), so the first machine is created here without a form — the
        // user lands on the new-session screen and just starts.
        if !wasNewWorkspace { ensureFirstWorkspace(created: created) }
        showUnifiedWindowAsHome()
        // A new-workspace run lands in the editor for what it just built, so
        // the user can name it and review what came in.
        if wasNewWorkspace, let id = created,
           let p = profiles.first(where: { $0.id == id }) {
            openEditorWindow(editing: p)
        }
    }

    /// The first machine, created silently at the end of onboarding. Its main
    /// agent is the first one the global Models settings can actually start
    /// (Claude Code, then Codex, Grok, Kimi, omp); with nothing configured it
    /// stays Claude Code, whose in-session sign-in card covers the first start.
    @MainActor
    private func ensureFirstWorkspace(created: UUID?) {
        var p: Profile
        if let id = created, let existing = profiles.first(where: { $0.id == id }) {
            p = existing
        } else if !profiles.isEmpty {
            return
        } else {
            p = store.newProfileFromTemplate(name: nextDefaultProfileName())
        }
        let ready = p.agentsReadyToStart(ModelSettingsStore.shared.effective(for: p),
                                         subscribed: subscribedProviders(for: p))
        let preference: [Profile.Tool] = [.claude, .codex, .grok, .kimi, .omp]
        if !ready.contains(p.tool), let pick = preference.first(where: ready.contains) {
            p.tool = pick
            if p.tool.switchesProvider, p.authMode == .subscription { p.authMode = .token }
        }
        do { try store.save(p) } catch {
            FileHandle.standardError.write(Data(
                "[onboarding] couldn't create the first workspace: \(error)\n".utf8))
        }
        profiles = store.loadAll()
        refreshSidebar()
    }
}
