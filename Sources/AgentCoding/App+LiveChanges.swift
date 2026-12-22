import ArgumentParser
import Cocoa
import Crypto
import Foundation
import IOKit
import SandboxEngine
import Sparkle
import SwiftUI
@preconcurrency import Virtualization

// A saved change reaching running workspaces.

extension ACAppDelegate {
    /// Per-field categories that change behaviour inside the booted
    /// VM (and therefore need a restart to take effect). Used to
    /// coalesce diffs into a small, user-facing list of bullet points.
    enum RestartChange: CaseIterable {
        case memory
        case homeSize
        case networking
        case sharedFolders
        case primaryTool
        case additionalTools
        case sshPublicKey
        case httpsGitCredentials
        case manualTokens
        case importedSSHKeys
        case environmentVariables
        case traceLevel
        case kubernetes
        case digitalOcean
        case awsCredentials
        case containerRegistries
        case keyboardSettings
        case terminalAppearance
        case gitIdentity
        case strictSandbox
        case guestSandbox
    }

    private func restartLabel(for change: RestartChange) -> String {
        switch change {
        case .strictSandbox:
            return NSLocalizedString("Strict sandbox", comment: "restart-required change")
        case .guestSandbox:
            return NSLocalizedString("Filesystem / process sandbox or kernel sentry", comment: "restart-required change")
        case .memory:
            return NSLocalizedString("VM memory", comment: "")
        case .homeSize:
            return NSLocalizedString("Home folder size", comment: "")
        case .networking:
            return NSLocalizedString("Network mode", comment: "")
        case .sharedFolders:
            return NSLocalizedString("Shared folders", comment: "")
        case .primaryTool:
            return NSLocalizedString("Primary tool / auth mode", comment: "")
        case .additionalTools:
            return NSLocalizedString("Additional tools", comment: "")
        case .sshPublicKey:
            return NSLocalizedString("SSH public key", comment: "")
        case .httpsGitCredentials:
            return NSLocalizedString("HTTPS git credentials", comment: "")
        case .manualTokens:
            return NSLocalizedString("Manual token rules", comment: "")
        case .importedSSHKeys:
            return NSLocalizedString("Imported SSH keys", comment: "")
        case .environmentVariables:
            return NSLocalizedString("Environment variables", comment: "")
        case .traceLevel:
            return NSLocalizedString("Trace level", comment: "")
        case .kubernetes:
            return NSLocalizedString("Kubernetes contexts", comment: "")
        case .digitalOcean:
            return NSLocalizedString("DigitalOcean token", comment: "")
        case .awsCredentials:
            return NSLocalizedString("AWS credentials", comment: "")
        case .containerRegistries:
            return NSLocalizedString("Container registry credentials", comment: "")
        case .keyboardSettings:
            return NSLocalizedString("Cursor / keyboard settings", comment: "")
        case .terminalAppearance:
            return NSLocalizedString("Terminal font and colors", comment: "")
        case .gitIdentity:
            return NSLocalizedString("Git author identity", comment: "")
        }
    }

    /// Diff two profiles and return the user-facing categories that
    /// require a VM restart. Cosmetic / host-side fields (name,
    /// color, comments, windowOpacity, closeAction, privateMode,
    /// timestamps, default-token caches, subscription swap state,
    /// `baseImageVersionAtClone`) are intentionally omitted — the
    /// caller has already applied them live or they're consulted at
    /// host-side decision points where re-reading the saved profile
    /// is enough.
    ///
    /// Both sides are compared through the global-model overlay. The running
    /// pane holds the LAUNCH-TIME copy (`overlaidWithGlobalModels` appends
    /// every agent to `additionalTools` and recomputes auth modes/keys from
    /// Preferences › Models), while the editor hands back the STORED profile —
    /// diffing those raw made the first save after every launch report
    /// "Additional tools" (and often "Primary tool / auth mode") even when
    /// nothing tool-related was touched. Projecting both through the same
    /// settings compares like with like (the overlay is idempotent, so an
    /// already-overlaid `old` is unaffected).
    func restartRequiringChanges(from old: Profile, to new: Profile,
                                         booted: Profile? = nil) -> [String] {
        let settings = ModelSettingsStore.shared.effective(for: new)
        let subscribed = subscribedProviders(for: new)
        let project = { (p: Profile) in
            p.overlaidWithGlobalModels(settings, subscribed: subscribed)
        }
        return Self.restartChangesToPrompt(previous: project(old), new: project(new),
                                           booted: booted.map(project))
            .map { restartLabel(for: $0) }
    }

    /// What a save should prompt a restart for: what THIS edit changed
    /// (previous → new) that the running VM doesn't already have — a value
    /// put back to what it booted with (memory 6 → 4 GB on a VM booted
    /// with 4) needs nothing, and a setting changed earlier (restart
    /// declined) isn't asked about again on an unrelated save.
    nonisolated static func restartChangesToPrompt(previous: Profile, new: Profile,
                                                   booted: Profile?) -> [RestartChange] {
        let edited = restartRequiringChangeKinds(from: previous, to: new)
        guard let booted else { return edited }
        let pending = Set(restartRequiringChangeKinds(from: booted, to: new))
        return edited.filter { pending.contains($0) }
    }

    /// The pure diff behind `restartRequiringChanges` (callers project both
    /// profiles through the model overlay first).
    nonisolated static func restartRequiringChangeKinds(from old: Profile, to new: Profile) -> [RestartChange] {
        var changes: [RestartChange] = []
        if old.memoryGB != new.memoryGB { changes.append(.memory) }
        if old.homeImageGB != new.homeImageGB { changes.append(.homeSize) }
        if old.networkMode != new.networkMode
            || old.bridgedInterfaceID != new.bridgedInterfaceID {
            changes.append(.networking)
        }
        if old.folderShareSignature != new.folderShareSignature { changes.append(.sharedFolders) }
        if old.effectiveStrictSandbox != new.effectiveStrictSandbox { changes.append(.strictSandbox) }
        if old.effectiveKernelSentry != new.effectiveKernelSentry
            || OpenShellSandboxSpec.sectionsFingerprint(yaml: old.networkPolicy)
                != OpenShellSandboxSpec.sectionsFingerprint(yaml: new.networkPolicy) {
            changes.append(.guestSandbox)
        }
        // Note: a plain API-key change is NOT here — it's applied live
        // (api_key.env + swap map). Only switching the tool itself or its
        // auth mode needs a restart, since that re-runs the agent
        // auto-launch and the token/subscription wiring.
        if old.tool != new.tool || old.authMode != new.authMode {
            changes.append(.primaryTool)
        }
        if old.additionalTools != new.additionalTools { changes.append(.additionalTools) }
        if old.sshPublicKey != new.sshPublicKey { changes.append(.sshPublicKey) }
        if old.importedSSHKeys != new.importedSSHKeys { changes.append(.importedSSHKeys) }
        // Applied live by applyLiveSessionRefresh — no restart needed:
        //   env vars, guardrails (incl. per-endpoint HTTPS-database modes),
        //   the primary API key, manual tokens, HTTPS git credentials,
        //   DigitalOcean PAT, container-registry creds, git identity, and the
        //   trace level (the proxy re-reads the per-session level live).
        // All of these are header/env/file credentials that re-read live
        // off the meta + home virtiofs shares and the swap map.
        // Kube + AWS keep their prompt: the engine-side client-identity /
        // cluster-CA / exec-poller and AWS-SSO refresh-loop wiring is only
        // set up on cold boot, even though their config files refresh live.
        if old.kubeconfigs != new.kubeconfigs { changes.append(.kubernetes) }
        if old.awsCredentials != new.awsCredentials { changes.append(.awsCredentials) }
        // Transparent-interception on/off is NOT here: it's applied live to the
        // running VM's switch port by applyLiveSessionRefresh (no reboot). A
        // later reboot re-reads it from the persisted profile at attach anyway.
        // Credential "ask before use" gates are applied LIVE — no reboot. The
        // api-key / DigitalOcean consent rides on the token swap map's
        // consentCredentialID (rebuilt by applyLiveSessionRefresh), and the
        // ssh-key gate is re-pushed to the ssh-agent there too. (Manual-token /
        // docker-registry / imported-SSH-key gates already ride their own
        // credential diffs.)
        // Terminal appearance (font, colors, cursor shape/blink) is applied
        // LIVE now that ghostty renders host-side — applyLiveProfileUpdates →
        // TerminalSessionController.applyProfile → ghostty_surface_update_config
        // re-themes every open surface on save. Window opacity is applied live
        // too (the pane container's layer). The keyboard-layout / key-repeat
        // fields are dead (no guest X keymap post-framebuffer). None of these
        // need a restart anymore.
        // Git identity (~/.gitconfig) is rewritten live into the home share.
        return changes
    }

    /// Apply env-var / credential / guardrail edits to a running session
    /// in place — no reboot. Three live surfaces are refreshed:
    ///
    ///   1. **Guardrail policy** — read live per request, so an
    ///      off→read-only flip lands on the next proxied call.
    ///   2. **The token swap map** — re-minted fakes are a pure function
    ///      of (real value, install salt), so unchanged credentials keep
    ///      the exact fake the running agent already holds; changed/added
    ///      ones get fresh entries.
    ///   3. **Guest-side files** — `proxy.env` / `api_key.env` / MCP
    ///      configs in the meta share *and* the credential files in the
    ///      `bromure-home` virtiofs share (`~/.git-credentials`, docker /
    ///      gh / glab / doctl / aws / kube configs, `~/.gitconfig`). Both
    ///      shares are live-mounted, and the in-VM tools re-read them per
    ///      command, so a `git push` / `docker pull` uses the new value
    ///      immediately. `env.generation` is bumped so open shells
    ///      re-source the env on their next prompt.
    ///
    /// Remaining caveat: the already-running *foreground agent* keeps its
    /// launch-time process environment (Unix env is frozen at exec) until
    /// it restarts, and the engine-side wiring for a handful of credential
    /// types — the kube client-identity / cluster-CA / exec-poller setup,
    /// the AWS-SSO refresh loop, and the ssh-agent key load — is only done
    /// on cold boot. Those categories keep their restart prompt; env vars
    /// and the common file/header credentials do not.
    /// `window` is nil for a detached (headless) session — engine-side and
    /// guest-file refreshes still apply via `sandbox`; window-only state
    /// (the fusion toggle) reconciles on the next attach.
    func applyLiveSessionRefresh(from old: Profile, to new: Profile,
                                         terminalDefaults: TerminalAppDefaults,
                                         window win: SessionPane?,
                                         sandbox: UbuntuSandboxVM?) {
        // Fusion config can change without tripping the session-refresh guard
        // below (e.g. editing legs/judge), so reconcile it first and
        // unconditionally. Engagement is the user's per-session choice via the
        // title-bar toggle — we don't auto-engage; we only force-off when the
        // profile is no longer configurable.
        _ = old
        let nowConfigurable = fusionConfigurable(new)
        win?.model.fusionConfigurable = nowConfigurable
        mitmEngine?.setFusionConfig(makeFusionConfig(for: new), for: new.id)
        if !nowConfigurable {
            win?.model.fusionEngaged = false
            mitmEngine?.setFusionEngaged(false, for: new.id)
        }

        // Trace level is consulted live by the proxy on every request, so update
        // the running session's level in place (keeping its session id so the
        // trace grouping isn't fragmented). Done unconditionally — a trace-level
        // change on its own doesn't trip the credential/env guard below.
        if old.traceLevel != new.traceLevel, let engine = mitmEngine {
            let sid = engine.sessionTrace(for: new.id)?.sessionID ?? UUID()
            engine.setSessionTrace(.init(sessionID: sid, level: new.traceLevel), for: new.id)
        }

        // Local model / routing: agents are pinned to the `bromure-local`
        // sentinel, so switching the active model, the routing mode, OR the
        // external engine's URL / API key is a host-side remap — re-point the
        // sentinel + engine and update routing, with no reboot and no agent
        // restart. The external URL/key only change the host-side FORWARD target
        // (the guest still calls `bromure.llm`), so re-registering the repair
        // proxy is all that's needed — no restage. Done unconditionally (before
        // the guard) since these fields don't trip the credential/env diff below.
        // A workspace override carries its own local server / model: editing
        // it (e.g. :8888 → :8899) must re-register the engine too, not only
        // restage the guest files.
        if old.activeModelID != new.activeModelID
            || old.modelRouting != new.modelRouting
            || old.localEngineBaseURL != new.localEngineBaseURL
            || old.localEngineAPIKey != new.localEngineAPIKey
            || old.modelOverride != new.modelOverride {
            if let engine = mitmEngine { applyRouting(engine, for: new) }
            startLocalEngineIfNeeded(for: new)
        }

        // The SSH-key "ask before use" gate is host-side (the ssh-agent), not the
        // token swap map, so re-push the default agent key with the new flag in
        // place — no reboot. Done before the guard since this field alone doesn't
        // trip the credential/env diff. (Adding/removing imported keys still
        // cold-boots for the seed load, via the importedSSHKeys restart diff.)
        if old.sshKeyRequiresApproval != new.sshKeyRequiresApproval, let engine = mitmEngine {
            engine.sshAgent.setKeys(loadAgentKeys(for: new), for: new.id)
        }
        // The imported and host-agent keys' gates too: "Require approval"
        // turned on was only read at launch — the key kept signing, and a
        // Guardrails deny (badge and all) was never asked, until a cold boot.
        if old.importedSSHKeys != new.importedSSHKeys, let engine = mitmEngine {
            engine.sshAgent.setImportedKeyApprovals(
                Self.liveImportedKeyApprovals(running: engine.sshAgent.importedKeyApprovals(for: new.id), to: new),
                for: new.id)
            engine.sshAgent.setHostAgentKeys(Self.hostAgentKeys(new), for: new.id)
        }

        // Transparent (IP-stack) interception on/off is a live L3/L4 flip of
        // the VM's switch port — no reboot, and BEFORE the guard so it applies
        // even when it's the only change. Turning it off pulls the port out of
        // the MiTM divert so off-subnet TCP reaches the real network untouched;
        // turning it back on re-arms the divert. proxy.env itself is unchanged
        // by the flag now (HTTP_PROXY is always set), but the change IS listed
        // in sessionRefreshAffectingChange so the meta-share re-emits below and
        // the guest re-sources a consistent env — otherwise a proxy-aware client
        // (kubectl, whose kubeconfig CA trusts the MiTM leaf) could be left
        // pointed the wrong way and fail with "certificate signed by unknown
        // authority".
        if old.effectiveDisableTransparentProxy != new.effectiveDisableTransparentProxy {
            sandbox?.applyInterceptDisabled(new.effectiveDisableTransparentProxy)
        }

        // Outbound-connection rules (add / edit / switch on-off / expiry) go
        // straight to the running VM's switch port and the MiTM — no restart,
        // and before the guard since a rule change alone doesn't trip it.
        if old.egressRules != new.egressRules || old.logAllowedConnections != new.logAllowedConnections
            || old.networkPolicy != new.networkPolicy || old.openShellProviders != new.openShellProviders {
            applyLiveFirewall(for: new, sandbox: sandbox)
        }

        guard Profile.sessionRefreshAffectingChange(from: old, to: new) else { return }
        pushLiveCredentials(for: new, terminalDefaults: terminalDefaults, sandbox: sandbox)
    }

    /// The credential half of a live refresh: mint the token plan (the
    /// stand-in keys, incl. a subscription's bogus key), push the swap map,
    /// rewrite the guest-side credential files and the meta-share env. Also
    /// what a fresh host sign-in needs with NO profile change at all — the
    /// A Kubernetes cluster came up, went away, or changed its access list:
    /// re-materialize `~/.kube/config` (+ proxy.env's NO_PROXY) in every
    /// running workspace so `kubectl` sees the current set of clusters —
    /// the same live restage an editor save triggers.
    @MainActor func refreshKubeAccessForRunningWorkspaces() {
        for session in runningSessions.values where session.kubeClusterID == nil {
            guard let profile = profiles.first(where: { $0.id == session.profileID }) else { continue }
            session.profile = profile
            pushLiveCredentials(for: profile, terminalDefaults: terminalDefaults, sandbox: session.sandbox)
        }
    }

    /// plan changed because a credential now exists.
    func pushLiveCredentials(for new: Profile, terminalDefaults: TerminalAppDefaults,
                                     sandbox: UbuntuSandboxVM?) {
        // Guardrail config is consulted live on every proxied request —
        // update it unconditionally so a mode change lands even when no
        // credential moved.
        mitmEngine?.setGuardrailsConfig(Self.makeGuardrailsConfig(for: new), for: new.id)
        // The L4/switch layer keeps its own copy of the firewall (handed
        // over at VM attach) — push that too, or connection-level rules
        // stay stale until reboot even though the MITM layer just updated.
        sandbox?.applyEgressPolicy(new.resolvedEgressPolicy)
        // Supply-chain policy follows the same live-update rule.
        mitmEngine?.setSupplyChainPolicy(new.supplyChain, for: new.id)
        // Prompt-injection detection policy — same live-update rule. Enabling
        // a detector kicks a background model download if it's not installed.
        mitmEngine?.setPromptInjectionPolicy(new.promptInjection, for: new.id)
        if new.promptInjection.detectSourceInjection { PromptInjectionModels.ensureInstalledInBackground(.promptGuard) }
        if new.promptInjection.detectRulesInjection { PromptInjectionModels.ensureInstalledInBackground(.claudeMdGuard) }
        mitmEngine?.setPIIPolicy(new.pii, for: new.id)
        if new.pii.isActive { PromptInjectionModels.ensureInstalledInBackground(.piiRampart) }

        var profile = new
        populateMCPBearerTokens(in: &profile)
        // Global model settings drive the restage too (see launch()).
        noteSubscriptionAuth(for: profile)
        profile = profile.overlaidWithGlobalModels(ModelSettingsStore.shared.effective(for: profile),
                                                   subscribed: subscribedProviders(for: profile))
        lastStagedProfiles[profile.id] = profile
        let salt = mitmEngine?.fakeTokenSalt ?? Data(repeating: 0, count: 32)
        let plan = self.sessionTokenPlan(for: profile, salt: salt)

        var kubeYAML: String?
        if let engine = mitmEngine {
            // Full map = profile plan + kubeconfig bearer/exec swaps, the
            // same composition the launch path builds.
            var fresh = plan.tokenMap()
            // Credentials the VM minted earlier (`MintedCredential`).
            fresh.entries += MintedCredential.tokenEntries(profile.mintedCredentials, salt: salt)
            engine.awsCreds.setMinted(profile.mintedCredentials, for: profile.id)
            let kubeMat = KubeconfigMaterializer().materialize(
                profile: profile, bromureCAPEM: engine.ca.certificatePEM,
                directClusters: kubeClusterEngine.directClusters(for: profile.id),
                reusingExec: engine.kubeExecContexts(for: profile.id))
            kubeYAML = kubeMat.yaml
            for swap in kubeMat.bearerSwaps {
                fresh.entries.append(TokenMap.Entry(
                    fake: swap.fakeToken, real: swap.realToken, host: swap.host,
                    consentCredentialID: swap.consentCredentialID,
                    consentDisplayName: swap.consentDisplayName))
            }
            // Merge rather than replace. A *changed* credential mints a new
            // fake, but the still-running agent's process env holds the
            // OLD one; preserving the old entries (whose fakes aren't
            // reissued) lets in-flight work finish on the old value instead
            // of erroring, while new shells pick up the new fake. Same
            // additive pattern the subscription / OAuth coordinators use.
            // A placeholder (an exec token not fetched yet, a 1Password
            // reference) keeps the real value already resolved for its fake.
            // Atomic: a credential minted or refreshed meanwhile is kept.
            let freshEntries = fresh.entries
            engine.swapper.updateMap(for: profile.id) {
                TokenMap.liveMerge(fresh: freshEntries, current: $0).entries
            }
            // The 1Password loop follows the new references: one that
            // changed is resolved now; one already resolved keeps its secret.
            engine.opRefresher.start(
                profileID: profile.id, refs: OnePasswordRefresher.refs(in: fresh.entries),
                swapper: engine.swapper,
                onFirstError: { [weak self] err in
                    self?.presentOnePasswordError(err, profileName: profile.name)
                })
            // …and the rest of what the kubeconfigs need, as at launch: a
            // kubeconfig imported while the VM runs must be trusted (its
            // cluster CA) and authenticated (its client certificate) now.
            engine.applyKubeMaterial(kubeMat, profileID: profile.id)
        }

        // Rewrite the guest-side credential files with the freshly-minted
        // fakes. virtiofs homes are written directly; ext4 homes can't be
        // written from the host — restage the home-seed and bump
        // seed.generation so the in-VM agent re-applies it. (Both the editor
        // save and this refresh now write only fakes — prepareHomeDirectory
        // never writes a real token — so there's no real-token window to
        // close here anymore; this just moves a changed credential's fake in
        // place without a reboot.)
        if profile.homeModel == .virtiofs {
            try? store.prepareHomeDirectory(for: profile,
                                            terminalDefaults: terminalDefaults,
                                            tokenPlan: plan,
                                            kubeconfigYAML: kubeYAML)
            // A subscription that arrived while the machine runs: its
            // stand-in credential files, straight into the live home.
            seedCodexAuthFile(for: profile)
            seedGrokAuthFile(for: profile)
            seedKimiAuthFile(for: profile)
            seedNousAuthFile(for: profile)
        }

        // Rewrite api_key.env / proxy.env / MCP configs into the stable
        // meta-share dir and bump env.generation for the guest's
        // PROMPT_COMMAND hook.
        sandbox?.sessionDisk?.extraNoProxy = kubeClusterEngine.extraNoProxy(for: profile.id)
        sandbox?.sessionDisk?.extraInsecureRegistries = kubeClusterEngine.registryAddresses(for: profile.id)
        do {
            try sandbox?.sessionDisk?.refreshMetadataShare(
                profile: profile, tokenPlan: plan)
        } catch {
            NSLog("[bromure-ac] live env refresh failed: \(error)")
        }

        if profile.homeModel == .ext4,
           let session = sandbox?.sessionDisk,
           let seedDir = session.homeSeedDirectory {
            do {
                try store.writeHomeSeedFiles(for: profile, into: seedDir,
                                             terminalDefaults: terminalDefaults,
                                             tokenPlan: plan,
                                             kubeconfigYAML: kubeYAML)
                let files = seedDir.appendingPathComponent("files", isDirectory: true)
                seedCodexAuthFile(for: profile, homeRoot: files)
                seedGrokAuthFile(for: profile, homeRoot: files)
                seedKimiAuthFile(for: profile, homeRoot: files)
                seedNousAuthFile(for: profile, homeRoot: files)
                try store.finalizeHomeSeed(
                            for: profile, seedDir: seedDir,
                            anthropicEnvKey: plan.fakeForAnthropic()
                                ?? plan.claudeSubscriptionBogusKey,
                            bedrockBearerFake: plan.fakeForBedrock())
                session.bumpSeedGeneration()
            } catch {
                NSLog("[bromure-ac] live home-seed refresh failed: \(error)")
            }
        }
    }

    /// Sheet a non-modal alert against the running session window,
    /// listing the changed settings the VM hasn't picked up and
    /// offering a reboot (which routes through `requestReboot`'s
    /// usual soft / hard / cancel chooser). "Later" leaves the VM
    /// alone — the next time it cold-boots it'll inherit the new
    /// values from the saved profile JSON.
    @MainActor
    func promptRestartForChanges(items: [String], window: SessionPane) {
        let alert = NSAlert()
        alert.messageText = String(
            format: NSLocalizedString(
                "Restart “%@” to apply these changes?", comment: ""),
            window.profile.name)
        let bullets = items.map { "• " + $0 }.joined(separator: "\n")
        alert.informativeText = String(
            format: NSLocalizedString(
                "These settings are baked into the VM at boot, so the running session won't pick them up until it restarts:\n\n%@",
                comment: ""),
            bullets)
        alert.alertStyle = .informational
        alert.addButton(withTitle: NSLocalizedString("Restart Now…", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Later", comment: ""))
        guard let host = window.host?.paneHostWindow else {
            // No window to anchor a sheet (headless) — fall back to a modal.
            if alert.runModal() == .alertFirstButtonReturn { restartProfile(window.profile.id, force: false, confirm: false) }
            return
        }
        alert.beginSheetModal(for: host) { [weak self, weak window] response in
            guard response == .alertFirstButtonReturn,
                  let self, let window else { return }
            self.restartProfile(window.profile.id, force: false, confirm: false)
        }
    }
}
