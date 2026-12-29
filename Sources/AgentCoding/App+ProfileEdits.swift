import ArgumentParser
import Cocoa
import Crypto
import Foundation
import IOKit
import SandboxEngine
import Sparkle
import SwiftUI
@preconcurrency import Virtualization

// Creating, editing and exporting a workspace.

extension ACAppDelegate {
    func handleEditorSave(profile: Profile, generateSSH: Bool, editing: Profile?) {
        var profile = profile

        // Shared-folder edits are incompatible with a suspended VM:
        // virtiofs shares become slot-tagged VZDirectoryShares in the VM
        // config (share-1, share-2, …), and xinitrc — which materializes
        // the symlinks under ~ from /mnt/bromure-meta/shares.txt — only
        // runs on cold boot, not on resume. So changing folderPaths while
        // a saved state exists either crashes the restore or silently
        // ignores the new config. Warn the user and invalidate.
        if let original = editing, original.folderShareSignature != profile.folderShareSignature {
            let stateURL = store.profileDirectory(for: profile)
                .appendingPathComponent("vm.state")
            if FileManager.default.fileExists(atPath: stateURL.path) {
                let alert = NSAlert()
                alert.messageText = String(
                    format: NSLocalizedString("Discard suspended VM for “%@”?", comment: ""),
                    profile.name)
                alert.informativeText = NSLocalizedString(
                    "The shared folders changed since this workspace was suspended. The snapshot was saved against the old share set, so it can't be safely resumed with the new one.\n\nSaving will discard the suspended state. The next launch will cold-boot. Files in the per-workspace home directory and on the shared folders themselves are unaffected.",
                    comment: "")
                alert.alertStyle = .warning
                alert.addButton(withTitle: NSLocalizedString("Discard & save", comment: ""))
                alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
                guard alert.runModal() == .alertFirstButtonReturn else { return }
                try? FileManager.default.removeItem(at: stateURL)
                // tabs.json pairs with the snapshot — without the matching
                // VM, the saved tab UUIDs point at kittys that won't exist
                // on the next cold boot.
                let tabsURL = store.profileDirectory(for: profile)
                    .appendingPathComponent("tabs.json")
                try? FileManager.default.removeItem(at: tabsURL)
            }
        }

        // Flipping stay-signed-in restarts the workspace's browser (the
        // persistence setting only applies at boot) — warn before saving
        // when there's actually a live browser to restart, same pattern
        // as the shared-folders alert above. Cancel aborts the save.
        if let original = editing,
           original.browserBootSettingsDiffer(from: profile),
           let controller = unifiedWindow?.existingBrowserController(for: profile.id),
           controller.state != .idle {
            let alert = NSAlert()
            alert.messageText = String(
                format: NSLocalizedString("Restart the browser for “%@”?", comment: ""),
                profile.name)
            alert.informativeText = NSLocalizedString(
                "Changing the browser's permissions (uploads, downloads, camera, microphone) or “Stay signed in to websites” takes effect by restarting this workspace's browser — its open tabs will close.\n\nSaved sign-ins stay on the encrypted per-workspace disk: they're used while the setting is on and simply ignored while it's off.",
                comment: "")
            alert.alertStyle = .warning
            alert.addButton(withTitle: NSLocalizedString("Restart & Save", comment: ""))
            alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }

        // Editing keeps the original id (already preserved by ProfileEditorView).
        // The shared save/reconcile core is factored into `persistEditedProfile`
        // so the headless control-socket path (create/edit over the CLI + TUI)
        // reuses the exact same persistence and app-state refresh.
        do {
            try persistEditedProfile(&profile, editing: editing, generateSSH: generateSSH)
        } catch {
            showError(error, message: editing == nil
                      ? "Couldn't create the workspace."
                      : "Couldn't save the workspace.")
            return
        }
        editorSession?.live?.keep()
        closeEditorWindow()
        // A machine made on the spot is the one the new-session screen
        // selects when it rebuilds ("New machine…" in its picker).
        if editing == nil {
            UserDefaults.standard.set(profile.id.uuidString, forKey: NewSessionView.lastProfileKey)
        }
        // Show the SSH key viewer right after a brand-new generation so the
        // user can paste it into GitHub before forgetting.
        if generateSSH, profile.sshPublicKey != nil { openSSHWindow(for: profile) }

        // If the user edited a profile that already has a session
        // window open, push the host-side cosmetic bits through live
        // (window title, opacity, accent) and prompt to restart for
        // anything that's baked into the booted VM or its host home
        // dir. Without this, settings appear to "not stick" until the
        // user closes and reopens the session.
        if editing != nil, let win = pane(for: profile.id) {
            let runningProfile = win.profile
            win.applyLiveProfileUpdates(profile)
            // Push env vars, credentials (wire-swap map + guest-side
            // credential files), and guardrail policy into the running
            // MITM engine + live shares — no reboot for these. Only things
            // genuinely baked into the booted VM (memory, mounts, the
            // auto-launched tool, sshd/kube/SSO wiring) fall through to the
            // restart prompt below.
            applyLiveSessionRefresh(from: runningProfile, to: profile,
                                    terminalDefaults: terminalDefaults, window: win,
                                    sandbox: win.sandbox)
            let restartItems = restartRequiringChanges(
                from: runningProfile, to: profile, booted: runningSessions[profile.id]?.bootProfile)
            if !restartItems.isEmpty {
                promptRestartForChanges(items: restartItems, window: win)
            }
        } else if editing != nil, runningSessions[profile.id] != nil {
            // Running without a pane (detached / headless): the live surfaces
            // (firewall rules, env, credentials, guardrails) still apply now.
            applyLiveEditToRunningSession(profile)
        }
    }

    /// Strict sandbox: listen for the VM's root attestor (binary identity).
    /// A fresh boot forgets the previous attestor's pinned secret (a new
    /// attestor mints a new one); a restore keeps it, so only the attestor
    /// that was running when the VM was suspended can reattach.
    @MainActor
    func attachIdentityBridge(profile: Profile, socketDevice: VZVirtioSocketDevice, restoring: Bool) {
        // The attestor also carries the guest sandbox's status, so it runs
        // whenever OpenShell's filesystem / process sections or the kernel
        // sentry are in play, not only under strict sandbox.
        let spec = OpenShellSandboxSpec(policyYAML: profile.networkPolicy, workdirs: [],
                                        strictSandbox: profile.effectiveStrictSandbox,
                                        sentry: profile.effectiveKernelSentry.rawValue)
        if !restoring { GuestSandboxStatusStore.shared.reset(profileID: profile.id) }
        KernelSentryService.shared.attach(profile: profile, socketDevice: socketDevice, restoring: restoring)
        guard profile.effectiveStrictSandbox || spec.isActive else { return }
        let secret = store.profileDirectory(for: profile).appendingPathComponent("attestor.secret")
        if !restoring { try? FileManager.default.removeItem(at: secret) }
        BinaryIdentityService.shared.attach(profileID: profile.id, socketDevice: socketDevice, secretFile: secret,
                                            restoring: restoring, strict: profile.effectiveStrictSandbox)
    }

    /// Connect the OpenShell policy advisor to the live workspaces: mode and
    /// effective policy per workspace, credential scopes for its risk check,
    /// and the approval path (append the rule to the workspace's policy text,
    /// save, apply live — the same route an editor save takes).
    func wireOpenShellAdvisor(_ engine: MitmEngine) {
        let advisor = OpenShellAdvisor.shared
        let modes = OpenShellAdvisorModeCache.shared
        advisor.modeProvider = { modes.mode(for: $0) }
        advisor.policyProvider = { [weak engine] in engine?.guardrailsConfig(for: $0)?.egressPolicy?.openShell }
        advisor.credentialScopesProvider = { [weak engine] pid in
            engine?.swapper.entries(for: pid).compactMap { $0.host } ?? []
        }
        advisor.applyApproved = { [weak self] pid, proposal in
            await MainActor.run { [weak self] () -> String? in
                guard let self, let existing = self.profile(for: pid) else { return "workspace not found" }
                var updated = existing
                do {
                    updated.networkPolicy = try OpenShellPolicy.insertingRules(proposal.yaml, into: existing.networkPolicy)
                    if let result = OpenShellGovernance.shared.check(policyYAML: updated.networkPolicy,
                                                                      providerRules: updated.openShellProviderRules),
                       !result.passed {
                        return "outside the organization boundary — \(result.summary)"
                    }
                    try self.persistEditedProfile(&updated, editing: existing, generateSSH: false, policySource: "advisor")
                } catch {
                    return "\(error)"
                }
                self.applyLiveEditToRunningSession(updated)
                return nil
            }
        }
        // System packages on request: an approved package is installed by
        // the guest's root supervisor (agentd → sandboxd), never by the agent.
        advisor.systemPackagesProvider = { modes.systemPackagesOn($0) }
        advisor.enforceBinariesProvider = { [weak engine] in
            engine?.guardrailsConfig(for: $0)?.egressPolicy?.enforceBinaries == true
        }
        advisor.installPackages = { [weak self] pid, manager, packages in
            guard let self else { return (1, "the app is going away") }
            do {
                // No reply deadline here (guestJSONRequest waits for agentd):
                // the guest answers only once apt has finished or been
                // stopped, so a failure shown is never one still running.
                let reply = try await self.guestJSONRequest(
                    profileID: pid, request: ["apt_install": ["packages": packages], "timeout": 2000])
                return (reply["exit_code"] as? Int ?? 1, reply["output"] as? String ?? "")
            } catch {
                return (1, "\(error)")
            }
        }
        modes.refresh(profiles)
        // A new organization boundary / managed policy re-resolves every
        // running workspace's firewall at once.
        NotificationCenter.default.addObserver(forName: OpenShellGovernance.changedNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reapplyOpenShellGovernance() }
        }
    }

    /// Which workspaces have the Sandbox drawer (the shield): whatever
    /// restricts their traffic now. Recomputed whenever that can change --
    /// any profile save (`profiles`' didSet), a new or cleared organization
    /// boundary -- not only on a sidebar refresh: a boundary set from the
    /// editor started blocking a workspace whose shield stayed hidden, and a
    /// cleared one left a shield for a policy no longer in force (Finding:
    /// "Changing the organization boundary leaves the local Sandbox shield
    /// stale").
    @MainActor
    func refreshShieldState() {
        guard let w = unifiedWindow else { return }
        let unsandboxed = Self.unsandboxedIDs(profiles)
        if w.listModel.unsandboxedProfileIDs != unsandboxed { w.listModel.unsandboxedProfileIDs = unsandboxed }
    }

    nonisolated static func unsandboxedIDs(_ profiles: [Profile]) -> Set<Profile.ID> {
        Set(profiles.filter { !$0.restrictsEgress }.map(\.id))
    }

    @MainActor
    func reapplyOpenShellGovernance() {
        OpenShellAdvisorModeCache.shared.refresh(profiles)
        refreshShieldState()
        for (id, session) in runningSessions {
            let profile = profiles.first { $0.id == id } ?? session.profile
            mitmEngine?.setGuardrailsConfig(Self.makeGuardrailsConfig(for: profile), for: id)
            session.sandbox.applyEgressPolicy(profile.resolvedEgressPolicy)
        }
    }

    // MARK: - Headless profile create / edit / export (control socket)

    /// Create (`idOrName == nil`) or update a workspace from a JSON document
    /// sent over the owner-only control socket — the headless counterpart of
    /// the SwiftUI editor's Save. Returns a describe-style dict on success, or
    /// `{ok:false, error}` (the caller maps that to a 4xx/5xx). Reuses the GUI
    /// persistence via `persistEditedProfile`.
    @MainActor
    /// Apply an already-persisted profile edit to its running session in place
    /// (host-side cosmetic + live-swap surfaces — env, credentials, guardrails,
    /// A host sign-in just landed for `provider`: make sure the workspace's
    /// spec for that agent runs in subscription mode (a workspace created
    /// without a key defaults to a token it doesn't have), save, and push
    /// the stand-in key into the running machine so a relaunched agent picks
    /// it up from its shell env — no reboot.
    func applyRegisteredSubscription(provider: SubscriptionProvider, profileID: UUID) {
        guard var p = profiles.first(where: { $0.id == profileID }) else { return }
        let tool = provider.scratchTool
        var changed = false
        if p.tool == tool, p.authMode != .subscription { p.authMode = .subscription; changed = true }
        for i in p.additionalTools.indices
        where p.additionalTools[i].tool == tool && p.additionalTools[i].authMode != .subscription {
            p.additionalTools[i].authMode = .subscription; changed = true
        }
        // An agent the workspace never had (the new-session screen offers
        // every agent): the sign-in makes it one of the workspace's tools,
        // so its credentials get staged and seeded like the others'.
        if p.tool != tool, !p.additionalTools.contains(where: { $0.tool == tool }) {
            p.additionalTools.append(Profile.ToolSpec(tool: tool, authMode: .subscription))
            changed = true
        }
        if changed {
            do { try store.update(p) } catch { NSLog("[bromure-ac] sign-in: couldn't save profile: \(error)") }
            if let i = profiles.firstIndex(where: { $0.id == p.id }) { profiles[i] = p }
            applyLiveEditToRunningSession(p)
        } else {
            runningSessions[p.id]?.profile = p
            pushLiveCredentials(for: p, terminalDefaults: terminalDefaults,
                                sandbox: runningSessions[p.id]?.sandbox)
        }
    }

    /// transparent-interception toggle), matching the GUI save path but without
    /// the restart prompt. Call after ANY path that writes a profile out of band
    /// — `automationUpsertProfile`, and the `set profile json` / `set profile
    /// setting` AppleScript bridges the e2e suite uses — so an external edit
    /// (e.g. flipping `disableTransparentProxy` on a running VM, ac-e2e 27.3)
    /// takes effect live instead of only on the next reboot. No-op when the
    /// profile has no running session.
    func applyLiveEditToRunningSession(_ new: Profile) {
        // Keep the running session's captured profile current too — a reboot
        // relaunches from `runningSessions[id].profile`, so VM-baked fields must
        // survive an edit made just before it.
        let priorRunning = runningSessions[new.id]?.profile
        runningSessions[new.id]?.profile = new
        // What the agents were last staged with, so the refresh below can tell
        // which of them now run on a different credential or model — those
        // restart in place with their conversation (see LiveModelRefresh).
        let priorStaged = lastStagedProfiles[new.id]
        defer { restartAgentsWhoseModelsChanged(profileID: new.id, priorStaged: priorStaged) }
        if let win = pane(for: new.id) {
            let runningProfile = win.profile
            win.applyLiveProfileUpdates(new)
            applyLiveSessionRefresh(from: runningProfile, to: new,
                                    terminalDefaults: terminalDefaults, window: win,
                                    sandbox: win.sandbox)
        } else if let session = runningSessions[new.id], let old = priorRunning {
            // Detached (headless) session: no pane, but the engine-side configs
            // + guest files still refresh — otherwise a CLI/automation edit to a
            // windowless VM was silently ignored until reboot.
            applyLiveSessionRefresh(from: old, to: new,
                                    terminalDefaults: terminalDefaults, window: nil,
                                    sandbox: session.sandbox)
        }
    }

    /// GET (`body` nil) or POST /profiles/{id}/keys, and this Mac's own panel.
    @MainActor
    func sessionKeys(_ key: String, body: [String: Any]?) -> (status: Int, body: [String: Any]) {
        sessionKeysRoute(key, body: body, others: profiles) { id in
            (runningSessions[id] != nil, runningSessions[id]?.bootProfile)
        }
    }

    /// Full-fidelity profile export for the `kubectl edit`-style round-trip
    /// (CLI `workspaces edit`, the TUI raw-JSON hatch). Emits the entire
    /// `Profile` Codable shape with every secret blanked — so an editor can
    /// change any non-secret field and PUT it back, and `automationUpsertProfile`
    /// preserves the untouched secrets. `describe` stays the compact summary.
    @MainActor
    func automationProfileExport(_ key: String) -> [String: Any]? {
        guard let p = profileByNameOrID(key) else { return nil }
        var stripped = p
        _ = ProfileSecrets.extract(stripping: &stripped)   // blank all secrets
        // `extract` drops kubeconfig entries wholesale (unlike git/docker/db, whose
        // identity survives with just the secret blanked). Re-add each context's
        // identity with its auth + CA redacted so the remote guardrails pane can
        // list it; the save round-trip keeps the stored secret (see overlay).
        stripped.kubeconfigs = p.kubeconfigs.map { $0.redactedIdentity() }
        Self.markRedactedModelKeys(&stripped, from: p)
        guard let data = try? JSONEncoder.iso8601().encode(stripped),
              var dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        // Flag so callers/humans know the secret fields were redacted (blank =
        // keep the stored value on save; type a value to change it).
        dict["_secretsRedacted"] = true
        // The guardrails pane derives its rows from `configuredCredentials()`, which
        // keys off the (now-blanked) secret being present. Ship the list computed from
        // the REAL profile so a remote pane can render every configured credential.
        dict["configuredCredentialRefs"] = p.configuredCredentials().map(\.id)
        return dict
    }

    /// The preferences template (Bromure → Preferences…) in the same redacted
    /// full-document shape as `automationProfileExport`, so a fat client's
    /// Preferences window can edit THIS host's defaults with the same editor
    /// and PUT them back through `automationUpdateTemplate`.
    @MainActor
    func automationTemplateExport() -> [String: Any]? {
        let p = store.loadTemplate()
        var stripped = p
        _ = ProfileSecrets.extract(stripping: &stripped)   // blank all secrets
        stripped.kubeconfigs = p.kubeconfigs.map { $0.redactedIdentity() }
        Self.markRedactedModelKeys(&stripped, from: p)
        guard let data = try? JSONEncoder.iso8601().encode(stripped),
              var dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        dict["_secretsRedacted"] = true
        dict["configuredCredentialRefs"] = p.configuredCredentials().map(\.id)
        return dict
    }

    /// A workspace's own model-provider keys leave the host as the redaction
    /// stand-in rather than blank, so the remote Models pane still shows the
    /// provider as configured ("overridden here"); `ProfileSecrets.apply`
    /// treats the stand-in like a blank — keep the stored key.
    private static func markRedactedModelKeys(_ stripped: inout Profile, from real: Profile) {
        guard var o = stripped.modelOverride, let realO = real.modelOverride else { return }
        for i in o.settings.providers.indices {
            let prov = o.settings.providers[i].provider
            if !(realO.settings.credential(prov)?.apiKey ?? "").isEmpty {
                o.settings.providers[i].apiKey = ModelSettings.redactedSecret
            }
        }
        if o.settings.localServer != nil, !(realO.settings.localServer?.apiKey ?? "").isEmpty {
            o.settings.localServer?.apiKey = ModelSettings.redactedSecret
        }
        stripped.modelOverride = o
    }

    /// Replace the preferences template from a document round-tripped through
    /// `automationTemplateExport`: blank secrets keep their stored value, typed
    /// ones replace it (the same merge `automationUpsertProfile` does for a
    /// workspace). `saveTemplate` re-forces the template's identity, so a
    /// client can't turn the template into a shadow of a real workspace.
    @MainActor
    func automationUpdateTemplate(_ rawDoc: [String: Any]) -> [String: Any] {
        var doc = rawDoc
        doc.removeValue(forKey: "_secretsRedacted")
        doc.removeValue(forKey: "generateSSH")
        doc.removeValue(forKey: "configuredCredentialRefs")
        guard let data = try? JSONSerialization.data(withJSONObject: doc),
              var incoming = try? JSONDecoder.iso8601().decode(Profile.self, from: data) else {
            return ["ok": false, "error": "Invalid preferences document"]
        }
        var existing = store.loadTemplate()
        let existingSecrets = ProfileSecrets.extract(stripping: &existing)
        var incomingCopy = incoming
        let incomingSecrets = ProfileSecrets.extract(stripping: &incomingCopy)
        var merged = existingSecrets
        merged.overlay(with: incomingSecrets)
        merged.apply(to: &incoming)
        // No VM runs on the template: it mints nothing.
        incoming.mintedCredentials = []
        // Only an explicitly-sent kubeconfigs array is authoritative (removing a
        // context in the redacted editor must stick); an absent key = untouched.
        if let sentKube = rawDoc["kubeconfigs"] as? [[String: Any]] {
            let keep = Set(sentKube.compactMap { ($0["id"] as? String).flatMap { UUID(uuidString: $0) } })
            incoming.kubeconfigs.removeAll { !keep.contains($0.id) }
        }
        do {
            try store.saveTemplate(incoming)
        } catch {
            return ["ok": false, "error": error.localizedDescription]
        }
        return ["ok": true]
    }

    /// The global model settings with API keys redacted — what a fat client's
    /// workspace editor inherits from and its remote Preferences window edits.
    @MainActor
    func automationModelSettingsExport() -> [String: Any]? {
        guard let data = try? JSONEncoder().encode(ModelSettingsStore.shared.settings.redacted()),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        return dict
    }

    /// A fat client's "Test Connection" for a custom inference server, run
    /// from this host. The client's copy of a stored key is redacted, so a
    /// blank or redacted key means "the key stored for this server" in the
    /// configuration being edited (`scope`), and only for that exact server,
    /// so a client can't send a stored key anywhere else.
    @MainActor
    func automationProbeEngine(base raw: String, apiKey: String?,
                               scope: EngineProbeScope = .unspecified) async -> [String: Any] {
        guard let base = Profile.normalizedEngineBase(raw),
              ["http", "https"].contains(base.scheme?.lowercased() ?? "") else {
            return ["ok": false, "error": NSLocalizedString("That isn't a valid server URL.", comment: "engine probe")]
        }
        let key = ModelSettings.isRedactedSecret(apiKey) ? storedEngineKey(for: base, scope: scope) : apiKey
        do {
            let models = try await ExternalEngine.listModels(base: base, apiKey: key)
            return ["ok": true, "models": models]
        } catch {
            return ["ok": false, "error": error.localizedDescription]
        }
    }

    /// The API key stored for the custom server at `base` in `scope`'s
    /// configuration (normalized URLs compared), or nil.
    @MainActor
    private func storedEngineKey(for base: URL, scope: EngineProbeScope) -> String? {
        let candidates = Self.engineKeyCandidates(scope: scope,
                                                  global: ModelSettingsStore.shared.settings.localServer,
                                                  profiles: profiles, template: store.loadTemplate())
        return Self.engineKey(for: base, among: candidates)
    }

    /// Where a probe's redacted key is looked up, in order (tested):
    /// - global settings: the global custom server only;
    /// - a workspace: its own custom server (its Models override, then its
    ///   Local Models engine), then the global one if it inherits it (no
    ///   override, or a layered one that doesn't exclude it). A workspace not
    ///   saved yet is the template's copy.
    /// - unspecified (a client older than the scope): every configuration,
    ///   global first, as before.
    /// Two configurations on one server with different keys (tenant keys)
    /// each test their own.
    nonisolated static func engineKeyCandidates(scope: EngineProbeScope, global: LocalServer?,
                                                profiles: [Profile], template: Profile) -> [(url: String?, key: String?)] {
        func own(_ p: Profile) -> [(url: String?, key: String?)] {
            var c: [(url: String?, key: String?)] = []
            if let ls = p.modelOverride?.settings.localServer { c.append((ls.baseURL, ls.apiKey)) }
            c.append((p.localEngineURL, p.localEngineAPIKey))
            return c
        }
        let inherited: [(url: String?, key: String?)] = global.map { [($0.baseURL, $0.apiKey)] } ?? []
        switch scope {
        case .global:
            return inherited
        case .workspace(let id):
            let p = id.flatMap { id in profiles.first { $0.id == id } } ?? template
            let inherits = p.modelOverride.map { $0.inheritsGlobal && !$0.excludedProviders.contains(.custom) } ?? true
            return own(p) + (inherits ? inherited : [])
        case .unspecified:
            return inherited + (profiles + [template]).flatMap(own)
        }
    }

    /// Pure lookup (tested): the first non-blank key whose server URL
    /// normalizes to `base`.
    nonisolated static func engineKey(for base: URL, among candidates: [(url: String?, key: String?)]) -> String? {
        for c in candidates {
            guard let k = c.key, !ModelSettings.isRedactedSecret(k),
                  Profile.normalizedEngineBase(c.url)?.absoluteString == base.absoluteString else { continue }
            return k
        }
        return nil
    }

    /// Replace the global model settings from a document round-tripped
    /// through `automationModelSettingsExport`: a blank or redacted key keeps
    /// the stored one, a typed key replaces it.
    @MainActor
    func automationUpdateModelSettings(_ doc: [String: Any]) -> [String: Any] {
        guard let data = try? JSONSerialization.data(withJSONObject: doc),
              let incoming = try? JSONDecoder().decode(ModelSettings.self, from: data) else {
            return ["ok": false, "error": "Invalid model settings document"]
        }
        let store = ModelSettingsStore.shared
        var merged = incoming.restoringSecrets(from: store.settings)
        // A client older than the environment field sends none: keep ours
        // rather than blank it.
        if doc["agentEnvironment"] == nil { merged.agentEnvironment = store.settings.agentEnvironment }
        store.update { $0 = merged }
        return ["ok": true]
    }
}
