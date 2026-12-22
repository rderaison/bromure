import ArgumentParser
import Cocoa
import Crypto
import Foundation
import IOKit
import SandboxEngine
import Sparkle
import SwiftUI
@preconcurrency import Virtualization

// Booting a workspace, and relaunching it.

extension ACAppDelegate {
    func showRunningRefusal(profile: Profile, what: String) {
        let alert = NSAlert()
        alert.messageText = "Close “\(profile.name)” first."
        alert.informativeText = "The \(what) is in use by the running VM. Changing it now would corrupt the live session — close the session window and try again."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    func deleteProfile(_ profile: Profile) {
        if diskInUse(profile.id) {
            showRunningRefusal(profile: profile, what: "workspace")
            return
        }
        let alert = NSAlert()
        alert.messageText = "Delete workspace “\(profile.name)”?"
        alert.informativeText = "Removes its disk, settings, and SSH key. The mounted host folder is untouched."
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        guard !diskInUse(profile.id) else { showRunningRefusal(profile: profile, what: "workspace"); return }

        do {
            try store.delete(profile)
            profiles = store.loadAll()
            kubeClusterEngine.workspaceDeleted(profile.id)
            refreshSidebar()
        } catch {
            showError(error, message: "Couldn't delete the workspace.")
        }
    }

    /// If any local model this profile would load is still downloading, returns
    /// its display name + repo so callers can refuse to boot. nil once every
    /// selected model is fully present. The single source of truth for the
    /// "don't boot mid-download" guard (GUI `launch` + CLI `vm run`).
    @MainActor func downloadingModel(for profile: Profile) -> (name: String, repo: String)? {
        for modelID in profile.distinctLocalModelIDs {
            let resolved = CatalogStore.shared.resolve(modelID)
            let repo = resolved?.repo ?? modelID
            if ModelDownloadManager.shared.isDownloading(repo: repo) {
                return (resolved?.name ?? repo, repo)
            }
        }
        return nil
    }

    /// Boot (or reveal) a profile's session. When `detached` is true the VM
    /// boots window-less — no pane is hosted, the session runs headless from the
    /// start (the `vm run -d` / login-boot / remote-menu path), reattachable
    /// later. `remoteInitiated` marks a launch driven over the control socket
    /// by a fat client: its decision prompts (wipe / drift / storage upgrade)
    /// are routed to that client via `PendingPromptBroker` instead of a local
    /// NSAlert — the interface that interacted last gets the question.
    /// `unattended`: an automation or a task is starting the workspace and
    /// nobody is at the Mac to answer a prompt — the gates below that would
    /// ask one take the safe answer (a base-image drift launches as-is) or
    /// refuse with a reason (`unattendedLaunchRefusal`) instead of blocking
    /// on a modal until the caller's boot timeout reads as "did not boot".
    /// `kimiProvisioned`: the async Kimi config provisioning below already
    /// ran for this launch (it re-enters with the flag set).
    func launch(_ profile: Profile, detached: Bool = false,
                freshBootFallback: Bool = true, remoteInitiated: Bool = false,
                preflightResolved: Bool = false, unattended: Bool = false,
                quiet: Bool = false, kimiProvisioned: Bool = false) {
        if unattended { unattendedLaunchRefusals[profile.id] = nil }
        // Already shown → just focus + select it (unless we were asked to detach,
        // in which case drop the window and leave the VM running headless).
        // `quiet`: an agent set this off (a delegate in another workspace, a
        // peer woken for a notice) — the workspace comes up, but the stage
        // stays on whatever the user is looking at.
        if isAttached(profile.id) {
            if detached { detachSession(profile.id) } else if !quiet { revealSession(profile.id) }
            return
        }
        // Running but detached (window was closed, VM kept alive). Asked to
        // detach → it already is, nothing to do. Otherwise reattach a fresh
        // window onto the live VM, with its tabs intact. Checked before the
        // remote preflight: a live workspace is never asked the drift
        // question (its answer would reset the disk under a running VM).
        if let session = runningSessions[profile.id] {
            if !detached { attachWindow(to: session, quiet: quiet) }
            return
        }
        // Already booting (a detached boot has no pane to find above): one
        // boot per disk.
        if bootsInFlight.contains(profile.id) { return }
        // Deleted by the other process (its `vm run --rm` sweep): the row
        // is stale. Booting it would save it back as a kept workspace.
        guard store.exists(profile) else { forgetDeletedProfile(profile, unattended: unattended); return }
        // Open in the other Bromure process (the app, or its login agent):
        // it runs there, and this process's copy of it is stale.
        if workspaceOpenElsewhere(profile.id) {
            refuseOpenElsewhere(profile, unattended: unattended || remoteInitiated)
            return
        }
        // A Kimi subscription whose record has no managed config (registration
        // captured the credential but not what `kimi login` provisions) would
        // boot a guest that can't start its agent at all — "LLM not set". Ask
        // /models with the real credential first (a second or two, once per
        // credential; the result is stored on the record), then re-enter.
        if !kimiProvisioned, kimiNeedsProvisioning(profile) {
            // The disk is held (booting) through the provisioning — up to
            // 30 s on the network, before this launch claims it below: a
            // delete, reset or revert in that gap went through and the
            // re-entered launch booted whatever was left (a detached reboot
            // had just dropped its own mark to call us). Released in the
            // same turn as the re-entry, which claims it again.
            Task { @MainActor [weak self] in
                guard let self else { return }
                let stop = await self.whileHoldingDisk(profile.id) {
                    await self.mitmEngine?.kimiProvisioner.ensureProvisioned(for: profile.id)
                }
                // Stopped while it provisioned: it stays off.
                guard stop == nil, self.profiles.contains(where: { $0.id == profile.id }) else {
                    self.dropAbandonedEphemeral(profile.id); return
                }
                self.launch(profile, detached: detached, freshBootFallback: freshBootFallback,
                            remoteInitiated: remoteInitiated, preflightResolved: preflightResolved,
                            unattended: unattended, quiet: quiet, kimiProvisioned: true)
            }
            return
        }
        // The compromise-wipe and base-image upgrade questions go to every
        // surface — this Mac's panel and every connected client — whoever
        // started the launch: resolve them by SUSPENDING first, then re-enter
        // with `preflightResolved` so the gates below don't re-ask. (A modal
        // here asked this Mac only, and a remote-initiated launch runs on a
        // main-queue callout, where a modal or the sync broker's run-loop
        // pump wedged `/state` and the answer route for every client.) An
        // unattended launch asks nobody: the gates below decide.
        if !unattended, !preflightResolved, launchNeedsPreflightPrompt(profile) {
            Task { @MainActor [weak self] in
                await self?.resolveLaunchPrompts(
                    profile, detached: detached, freshBootFallback: freshBootFallback,
                    remoteInitiated: remoteInitiated, quiet: quiet)
            }
            return
        }

        // Refuse to boot while any local model this profile needs is still
        // downloading — the agent would come up pointed at an engine that
        // can't load yet, producing a wall of connection errors.
        if let dl = downloadingModel(for: profile) {
            if unattended {
                refuseUnattendedLaunch(profile, String(
                    format: NSLocalizedString("“%@” is still downloading — the workspace can't start until it has.",
                                              comment: "unattended start refused"), dl.name))
                return
            }
            // Remote-initiated: the client sees the refusal in its own UI
            // (the create call reports it); never modal-alert the server.
            if !remoteInitiated {
                let alert = NSAlert()
                alert.messageText = NSLocalizedString("Model still downloading", comment: "")
                alert.informativeText = String(
                    format: NSLocalizedString(
                        "“%@” is still downloading. Wait for it to finish, then launch “%@”.",
                        comment: ""),
                    dl.name, profile.name)
                alert.alertStyle = .warning
                alert.addButton(withTitle: NSLocalizedString("OK", comment: ""))
                alert.runModal()
            }
            return
        }

        // Compromised profiles refuse to boot until the user confirms
        // a wipe of the disk + home (the parts the malware could have
        // modified). Tokens, ssh material, and the rest of profile.json
        // are kept — the user wants to keep the profile around. Shared
        // folders are NOT touched (they live outside Bromure's storage
        // and may legitimately hold the user's source); the alert
        // surfaces this so the user knows where to look next.
        if SessionDisk.isCompromised(profile: profile, store: store) {
            // Nobody is there to confirm the wipe: the workspace stays as it
            // is until its owner starts it by hand.
            if unattended {
                refuseUnattendedLaunch(profile, NSLocalizedString(
                    "The workspace is marked compromised — start it yourself to confirm the wipe.",
                    comment: "unattended start refused"))
                return
            }
            // Local NSAlert only: a remote-initiated launch resolved (and
            // performed) the wipe in the async preflight, so this gate is
            // already clear when it re-enters.
            guard launchQuestions.begin(profile.id) else { return }
            let wipe = confirmWipeAndProceed(profile: profile)
            launchQuestions.end(profile.id)
            switch wipe {
            case .wiped: break
            case .cancelled: dropAbandonedEphemeral(profile.id); return
            case .diskInUse:
                // Confirmed, but not carried out: say so, never wipe the open disk.
                showWipeSkipped(profile)
                return
            case .failed(let left):
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = String(format: NSLocalizedString("Couldn't wipe “%@”", comment: "compromised workspace"), profile.name)
                alert.informativeText = Self.wipeFailedMessage(left)
                alert.runModal()
                dropAbandonedEphemeral(profile.id)
                return
            case .markCleared:
                showMarkCleared(profile)
                dropAbandonedEphemeral(profile.id)
                return
            }
            // Fall through — disk + home are gone, flag is cleared,
            // launch path now treats this like any first launch.
        }

        var profile = profile

        let currentBaseVersion = readCurrentBaseVersion()
        // The user chose "Update" for this workspace after a base-image
        // install: reset its disk onto the new base now, unasked — attended
        // or not, it was the owner's answer. Another boot holding the disk
        // owns the workspace: this launch stops, as after the drift prompt.
        // A crash restore brings the workspace back as it was: no base-image
        // reset, no drift question (the next start by hand decides).
        let asIs = restoringAsIs.contains(profile.id)
        if !asIs, acceptedBaseImageUpgradeDue(profile, current: currentBaseVersion),
           let current = currentBaseVersion {
            if case .diskInUse = applyBaseImageUpgradeAnswer(0, profile: &profile, current: current) {
                return
            }
            profile.baseImageUpgradeAcceptedFor = nil
            if var stored = store.loadAll().first(where: { $0.id == profile.id }) {
                stored.baseImageUpgradeAcceptedFor = nil
                try? store.save(stored)
                profiles = store.loadAll()
            }
        }

        // Drift check: if the base image has been rebuilt since this
        // profile's disk was cloned, offer the upgrade — unless the user
        // already answered for this base or asked to be reminded later.
        if !preflightResolved, baseImageUpgradeOfferDue(profile, current: currentBaseVersion),
           let recorded = profile.baseImageVersionAtClone,
           let current = currentBaseVersion {
            if unattended || asIs {
                // Nobody to ask: launch as-is — the disk is kept, the way the
                // prompt's "No" keeps it; an upgrade is the owner's call.
                FileHandle.standardError.write(Data(
                    "[ac] '\(profile.name)' is on base v\(recorded), current v\(current) — unattended start launches as-is\n".utf8))
            } else {
                // Local NSAlert only: a remote-initiated launch resolved this in
                // the async preflight above and re-entered with preflightResolved.
                // The same question already up for this workspace: that one decides.
                guard launchQuestions.begin(profile.id) else { return }
                let (title, message) = Self.driftPromptParts(recorded: recorded, current: current)
                let alert = NSAlert()
                alert.messageText = title
                alert.informativeText = message
                for b in Self.baseImageUpgradeButtons { alert.addButton(withTitle: b) }
                let index: Int
                switch alert.runModal() {
                case .alertFirstButtonReturn: index = 0
                case .alertSecondButtonReturn: index = 1
                default: index = 2
                }
                launchQuestions.end(profile.id)
                // Another boot began during the modal: it owns the disk now.
                if case .diskInUse(let skipped) = applyBaseImageUpgradeAnswer(index, profile: &profile,
                                                                               current: current) {
                    if skipped { showUpgradeSkipped(profile) }
                    return
                }
            }
        }

        // Held from here until the VM is gone (or its boot fails): the other
        // process sees it open and leaves it alone. Taken after the
        // questions above, which wait on the user.
        guard WorkspaceLease.acquire(profile.id, dir: store.profileDirectory(for: profile)) else {
            refuseOpenElsewhere(profile, unattended: unattended || remoteInitiated)
            return
        }
        leasePins.clear(profile.id)   // a reboot's pin: this boot holds it now
        // No VM of it runs anywhere now: an until-stop rule still on was
        // left by one that's gone (Finding CWE-693). Its grants' lock out of
        // reach: no boot, rather than one with rules nobody could check
        // (Finding CWE-362, "Next-boot grant updates run without a lock when
        // lock acquisition fails").
        do { try endStaleUntilStopRules(booting: &profile) } catch {
            releaseLeaseIfIdle(profile.id)
            reportLaunchFailure(profile, error, unattended: unattended)
            return
        }
        // Again after the questions above: they wait on the user, and the
        // other process may have deleted it meanwhile. The stamp keeps the
        // minted credentials on disk, which this copy may predate (the other
        // process's VM minted them): the boot registers those.
        do {
            let written = try store.touch(profile)
            if written.mintedCredentials != profile.mintedCredentials {
                profile.mintedCredentials = written.mintedCredentials
                if let i = profiles.firstIndex(where: { $0.id == profile.id }) {
                    profiles[i].mintedCredentials = written.mintedCredentials
                }
            }
        } catch is ProfileStore.ProfileGone {
            releaseLeaseIfIdle(profile.id)
            forgetDeletedProfile(profile, unattended: unattended)
            return
        } catch {}

        // Home-storage migration (virtiofs → ext4 image) is MANDATORY: a
        // legacy virtiofs home is live-mounted as the guest's `/home/ubuntu`,
        // which is the surface C1 abused (a host-side write into that dir is a
        // guest-visible file). Every virtiofs workspace migrates to a private
        // ext4 image on its next boot, no prompt — the guest agent copies the
        // old home into a fresh image before the session starts, and only on a
        // verified copy is the profile stamped `.ext4` and the old home parked
        // as a backup (`wireHomeMigration`/`onHomeMigrated`). A failed or
        // interrupted copy leaves the profile on virtiofs with its data intact
        // and simply retries next boot — data is never stranded.
        //
        // Applies to every launch type. There's no prompt to block a headless
        // or fat-client boot (removing it is what fixes the old reboot-hang),
        // and the boot-overlay progress is wired whenever a pane exists.
        // Registration's throwaway virtiofs VM boots on its own path (it never
        // reaches this `launch`), so it stays virtiofs as its flow requires.
        var migrateHomeThisBoot = false
        if profile.homeModel == .virtiofs {
            migrateHomeThisBoot = true
            // The dual-attach migrate config can't restore a snapshot saved
            // against the old single-home config — boot fresh.
            SessionDisk(profile: profile, store: store,
                        baseDiskURL: imageManager.baseDiskURL).clearSavedState()
        }

        // Build the per-session token plan up front: real values stay
        // here (and on the host's MITM engine); fakes flow into the VM
        // via prepareHomeDirectory and the meta share. The plan is
        // deterministic in (real value, install salt) so Claude Code
        // doesn't see the fake rotate session-to-session.
        populateMCPBearerTokens(in: &profile)
        // Project the global model settings onto the launch-time profile so the
        // whole staging pipeline (token plan, home dir, meta share, routing)
        // stages the models + credentials the user configured in "Models".
        noteSubscriptionAuth(for: profile)
        profile = profile.overlaidWithGlobalModels(ModelSettingsStore.shared.effective(for: profile),
                                                   subscribed: subscribedProviders(for: profile))
        lastStagedProfiles[profile.id] = profile
        let salt = mitmEngine?.fakeTokenSalt ?? Data(repeating: 0, count: 32)
        let plan = self.sessionTokenPlan(for: profile, salt: salt)
        // (prepareHomeDirectory call moved below — needs the
        // materialized kubeconfig YAML produced by the engine block.)

        // Push the plan + ssh keys to the engine before VM start, so
        // the listeners we register after boot have something to swap.
        var kubeYAMLForVM: String?
        if let engine = mitmEngine {
            // Materialize the synthetic kubeconfig + extract bearer
            // swaps + client identities + exec contexts. Bromure-run
            // clusters this workspace may use ride along as direct contexts.
            let kubeMat = KubeconfigMaterializer().materialize(
                profile: profile, bromureCAPEM: engine.ca.certificatePEM,
                directClusters: kubeClusterEngine.directClusters(for: profile.id))
            kubeYAMLForVM = kubeMat.yaml

            // Token map = the profile-derived plan + the kubeconfig
            // bearer/exec swap entries.
            var tokenMap = plan.tokenMap()
            // Credentials the VM minted in an earlier boot (`MintedCredential`).
            tokenMap.entries += MintedCredential.tokenEntries(profile.mintedCredentials, salt: salt)
            engine.awsCreds.setMinted(profile.mintedCredentials, for: profile.id)
            for swap in kubeMat.bearerSwaps {
                tokenMap.entries.append(TokenMap.Entry(
                    fake: swap.fakeToken, real: swap.realToken, host: swap.host,
                    consentCredentialID: swap.consentCredentialID,
                    consentDisplayName: swap.consentDisplayName))
            }
            engine.swapper.setMap(tokenMap, for: profile.id)

            // Client identities for upstream mTLS (kubectl → API server),
            // each cluster's own CA (private API-server certs don't chain to
            // macOS roots), and the exec-credential pollers.
            engine.applyKubeMaterial(kubeMat, profileID: profile.id)

            // 1Password: credentials whose value is an `op://` reference are
            // resolved host-side. The plan already gave each a stable fake (from
            // the reference string, or an OpenShell placeholder); the refresher
            // resolves the real secret at that fake now (and every 120s), so the
            // guest only ever holds the fake and only the op:// path is on disk.
            // First-resolution failures surface here.
            let opRefs = OnePasswordRefresher.refs(in: tokenMap.entries)
            engine.opRefresher.start(
                profileID: profile.id, refs: opRefs, swapper: engine.swapper,
                onFirstError: { [weak self] err in
                    self?.presentOnePasswordError(err, profileName: profile.name)
                })
        }
        // Drop the synthetic kubeconfig + every other managed dotfile
        // where the guest picks them up. virtiofs (and migrate) boots
        // write the live host-side home directly — a migrate boot then
        // copies that home into the image. Pure-ext4 boots can't be
        // written from here; they get a home-seed staged into the meta
        // share after sandbox.prepare() below (which builds the share).
        if profile.homeModel == .virtiofs {
            try? store.prepareHomeDirectory(for: profile,
                                            terminalDefaults: terminalDefaults,
                                            tokenPlan: plan,
                                            kubeconfigYAML: kubeYAMLForVM)
            // Codex subscription: seed a bogus ~/.codex/auth.json before boot
            // so the guest runs without logging in (host owns the real token).
            seedCodexAuthFile(for: profile)
            seedGrokAuthFile(for: profile)
            seedKimiAuthFile(for: profile)
            seedNousAuthFile(for: profile)
        }
        if let engine = mitmEngine {
            // Tell the trace store what level + session id to record
            // under for traffic from this profile.
            engine.setSessionTrace(
                MitmEngine.SessionTrace(sessionID: UUID(), level: profile.traceLevel),
                for: profile.id)
            // Profile name lookup for the consent dialog ("Profile X
            // wants to use credential Y").
            let broker = engine.consent
            let pidCopy = profile.id
            let nameCopy = profile.name
            Task.detached { await broker.setProfileName(nameCopy, for: pidCopy) }
            // Same plumbing for the guardrails prompt — "Allow write
            // on <scope> from profile <name>?"
            let gBroker = engine.guardrailsBroker
            Task.detached { await gBroker.setProfileName(nameCopy, for: pidCopy) }
            // And for the supply-chain prompts.
            let scBroker = engine.supplyChainBroker
            Task.detached { await scBroker.setProfileName(nameCopy, for: pidCopy) }
            // And the prompt-injection prompt (B68: it read "in “this
            // workspace”" — nothing ever told it the name).
            Task.detached {
                await HTTPMitmConnection.promptInjectionBroker.setProfileName(nameCopy, for: pidCopy)
            }
            let agentKeys = loadAgentKeys(for: profile)
            engine.sshAgent.setKeys(agentKeys, for: profile.id)
            // AWS creds: pushed to the host-side server. The guest's
            // ~/.aws/config points at a credential_process helper that
            // gets the real AKID + a fake secret; the host AWSResigner
            // re-signs each AWS request with the real material so the
            // secret never lives in the VM at all. setCredentials clears
            // the slot when the profile has no usable AWS creds.
            pushAWSCredentials(for: profile, engine: engine)
            FileHandle.standardError.write(Data(
                "[mitm] session launch for '\(profile.name)': loaded \(agentKeys.count) agent key(s)\n".utf8))
            // Mirror the per-profile key into our private bromure
            // ssh-agent so the in-VM ssh client can sign with it
            // through the vsock-bridged agent socket.
            for key in agentKeys {
                addKeyToHostAgent(seed: key.seed,
                                  publicKey: key.publicKey,
                                  comment: "bromure-ac:\(profile.name)",
                                  profileID: profile.id)
            }
            // Plus any pre-existing keys the user imported via the
            // editor — passphrase-protected ones use the macOS Keychain
            // for the password, fed through SSH_ASKPASS.
            loadImportedSSHKeys(for: profile)
            // Register approval metadata for imported keys whose flag
            // is on. The agent forwards SIGN_REQUESTs for these to the
            // host's bromure ssh-agent (we don't hold the seed in
            // process), so the broker is consulted just before that
            // forward. Keys without `publicKeyText` (no .pub on import)
            // can't be matched by blob and will sign without a prompt.
            engine.sshAgent.setImportedKeyApprovals(Self.importedKeyApprovals(profile), for: profile.id)
            // Keys picked out of a host agent (YubiKey & co.): the allow-
            // list of blobs the VM may see and sign with through that
            // agent. Nothing else it holds is reachable.
            engine.sshAgent.setHostAgentKeys(Self.hostAgentKeys(profile), for: profile.id)
        } else {
            FileHandle.standardError.write(Data(
                "[mitm] session launch for '\(profile.name)': MITM ENGINE IS NIL — nothing will be wired\n".utf8))
        }

        // Create the pane that draws this VM. It's hosted in the shared unified
        // window (the unpeel-style source-list of every running VM) unless this
        // is a detached login-boot — then it boots window-less and the session
        // lives on detached. Promote to a regular app first in case we're
        // launching from a headless/background agent.
        // One boot per disk — claimed before the pane exists: a boot that
        // began during a prompt above keeps the disk, and this launch leaves
        // no pane behind.
        guard bootsInFlight.begin(profile.id) else { return }
        // A `--rm` workspace this process boots is this process's to sweep --
        // and one a live other process owns (the login agent's, the GUI's:
        // it may be up there, or in its reboot gap) isn't booted here at all:
        // its owner would delete the disk out from under this VM.
        if store.isEphemeral(profile), !store.claimEphemeral(profile) {
            bootsInFlight.end(profile.id)
            releaseLeaseIfIdle(profile.id)
            refreshSidebar()
            FileHandle.standardError.write(Data(
                "[launch] '\(profile.name)' is a vm run --rm workspace another Bromure process owns; not booting it here\n".utf8))
            return
        }
        let win = SessionPane(profile: profile, acDelegate: self)
        if detached {
            // Boots window-less: the pane binds the VZ view through boot, then
            // drops once the VM registers, leaving the session running detached.
            // Reattach via the menu-bar item or `vm attach`.
        } else {
            let unified = ensureUnifiedWindow()
            unified.addPane(win, select: !quiet)
            if !quiet {
                NSApp.setActivationPolicy(.regular)
                unified.makeKeyAndOrderFront(nil)
            }
        }
        // Newly-registered window — sync its streaming indicator
        // with the current enrollment + privateMode state.
        refreshStreamingState()
        refreshSidebar()

        // Pre-load saved tabs alongside the saved RAM snapshot. If
        // both exist, the resumed VM already has matching kittys
        // running (each one was started with `--class bromure-<UUID>`)
        // — we rebuild the host's tab bar against those instead of
        // spawning a brand-new kitty on top.
        let probeDisk = SessionDisk(
            profile: profile,
            store: store,
            baseDiskURL: imageManager.baseDiskURL
        )
        let savedTabs: SessionDisk.TabsState? =
            probeDisk.hasSavedState ? probeDisk.loadTabs() : nil

        if let saved = savedTabs, !saved.tabs.isEmpty {
            win.rehydrateTabs(from: saved)
        } else {
            // Fresh boot: show one placeholder pill while VZ + tmux come up.
            // The agent auto-creates tmux window 0; the roster reconciles this
            // placeholder to the real window list within a tick.
            win.model.rosterLive = false
            win.model.tabs = [TabsModel.Tab(label: "shell")]
        }

        refreshSidebar()
        Task { @MainActor [self] in
            defer {
                bootsInFlight.end(profile.id)
                releaseLeaseIfIdle(profile.id)   // the boot failed: no VM holds it
                refreshSidebar()
            }
            let sessionDisk = SessionDisk(
                profile: profile,
                store: store,
                baseDiskURL: imageManager.baseDiskURL
            )
            sessionDisk.tokenPlan = plan
            sessionDisk.retiredWorktreeBranches = automationWorktreeBranches
            sessionDisk.migrateHomeThisBoot = migrateHomeThisBoot
            sessionDisk.extraNoProxy = kubeClusterEngine.extraNoProxy(for: profile.id)
            sessionDisk.extraInsecureRegistries = kubeClusterEngine.registryAddresses(for: profile.id)
            if let engine = mitmEngine, let scriptURL = bridgeScriptURL {
                sessionDisk.mitmAssets = SessionDisk.MitmSessionAssets(
                    caCertificatePEM: engine.ca.certificatePEM,
                    bridgeScriptURL: scriptURL,
                    awsCredsHelperURL: awsCredsHelperURL,
                    claudeTokenAgentURL: claudeTokenAgentURL,
                    codexTokenAgentURL: codexTokenAgentURL,
                    // Always ship the shell agent now — `exec` is a first-class
                    // CLI verb, gated by the owner-only control socket.
                    shellAgentURL: shellAgentURL,
                    loopbackRelayAgentURL: loopbackRelayAgentURL,
                    agentdURL: agentdURL)
            }
            let sandbox = UbuntuSandboxVM(imageManager: imageManager, sessionDisk: sessionDisk)
            do {
                try sandbox.prepare()
                // ext4 home (and migrate boots, so post-migration seed
                // refreshes have a full baseline): stage the managed
                // dotfiles + manifest into the meta share prepare() just
                // built. The guest agent applies them before the session
                // starts.
                if profile.homeModel == .ext4 || migrateHomeThisBoot,
                   let seedDir = sessionDisk.homeSeedDirectory {
                    do {
                        try store.writeHomeSeedFiles(
                            for: profile, into: seedDir,
                            terminalDefaults: terminalDefaults,
                            tokenPlan: plan, kubeconfigYAML: kubeYAMLForVM)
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
                        // Bump even on a fresh boot (harmless — the agent
                        // baselines after its startup apply): on a RESTORE
                        // boot this is what tells the resumed agent that the
                        // seed changed while the workspace was suspended.
                        sessionDisk.bumpSeedGeneration()
                    } catch {
                        FileHandle.standardError.write(Data(
                            "[ac] home-seed staging failed: \(error)\n".utf8))
                    }
                }
                // Migration progress → the pane's boot overlay; completion
                // stamps the profile so the next boot is image-only.
                if migrateHomeThisBoot {
                    self.wireHomeMigration(sandbox: sandbox, pane: win, profile: profile)
                }
                // Investigation mode: the saved snapshot was taken with
                // a NIC attached, but `prepare()` just built a config
                // with no network device — VZ would reject `restore`
                // for config drift. Boot fresh from the persisted disk
                // (the home dir + filesystem state are intact) so the
                // user can inspect on-disk artifacts offline.
                if sandbox.hasSavedState {
                    do {
                        try await sandbox.restore()
                        FileHandle.standardError.write(Data(
                            "[ac] restored '\(profile.name)' from saved state\n".utf8))
                        // Its agents are the suspended processes, though the
                        // guest's clock catching up moves their start time:
                        // the sessions keep their tabs (checkAgentProcess).
                        self.agentSessionStore.noteRestored(profileID: profile.id)
                    } catch {
                        // Restore failed — bad snapshot, configuration
                        // drift (an app or base-image update since the
                        // suspend), or VZ refused. No path brings that
                        // state back: a manual start lands in this same
                        // fresh boot. So an unattended start (an
                        // automation, a delegate) boots fresh too, rather
                        // than failing its run for the user to do the
                        // same by hand — loudly: the VZ error and what
                        // changed since the suspend go to the log.
                        let drift = sandbox.lastRestoreDrift.map {
                            " — configuration changed since the suspend: \($0)" } ?? ""
                        let who = freshBootFallback ? "" : " (unattended start)"
                        FileHandle.standardError.write(Data(
                            "[ac] restore failed (\(error))\(drift) — booting fresh\(who)\n".utf8))
                        AppLog.stamp("restore of '\(profile.name)' failed: \(error.localizedDescription)\(drift) — booting fresh\(who)")
                        sessionDisk.clearSavedState()
                        // VZ leaves the VM in an indeterminate state
                        // after a failed restore: stop it (it may hold the
                        // disk, and its later stop isn't this boot's), then
                        // rebuild it.
                        await sandbox.discardFailedRestore()
                        try sandbox.prepare()
                        try await sandbox.start()
                        // Restore failed → this is now a fresh boot. Drop the
                        // rehydrated pills; the agent creates tmux window 0 and
                        // the roster repopulates the bar.
                        win.model.rosterLive = false
                        win.model.tabs = [TabsModel.Tab(label: "shell")]
                        win.model.activeIndex = 0
                    }
                } else {
                    try await sandbox.start()
                }
            } catch {
                self.reportLaunchFailure(profile, error, unattended: unattended)
                self.unifiedWindow?.removePane(profile.id)
                self.unregisterPane(profile.id, ifMatches: win)
                return
            }
            // Register the per-VM vsock listeners on the freshly-booted
            // VM. Done after start so the socket device is live.
            if let engine = self.mitmEngine, let dev = sandbox.socketDevice {
                engine.register(socketDevice: dev, profileID: profile.id)
                engine.setGuardrailsConfig(Self.makeGuardrailsConfig(for: profile), for: profile.id)
                engine.setSupplyChainPolicy(profile.supplyChain, for: profile.id)
                engine.setPromptInjectionPolicy(profile.promptInjection, for: profile.id)
                if profile.promptInjection.detectSourceInjection { PromptInjectionModels.ensureInstalledInBackground(.promptGuard) }
                if profile.promptInjection.detectRulesInjection { PromptInjectionModels.ensureInstalledInBackground(.claudeMdGuard) }
                engine.setPIIPolicy(profile.pii, for: profile.id)
                if profile.pii.isActive { PromptInjectionModels.ensureInstalledInBackground(.piiRampart) }
                // Fusion: show the title-bar toggle when configured, but
                // start disengaged — the user clicks the lightning bolt to
                // turn it on for the session.
                win.model.fusionConfigurable = self.fusionConfigurable(profile)
                win.model.fusionEngaged = false
                engine.setFusionEngaged(false, for: profile.id)
                engine.setFusionConfig(self.makeFusionConfig(for: profile), for: profile.id)
                self.applyRouting(engine, for: profile)
                self.startLocalEngineIfNeeded(for: profile)
            }
            // Shell-exec bridge (vsock 5800). Always created now — powers
            // `bromure-ac exec` and the control socket's /exec route. The guest
            // ships shell-agent.py unconditionally; the surface is gated by the
            // owner-only control socket, not the debug env var.
            if let dev = sandbox.socketDevice {
                let bridge = ShellBridge(socketDevice: dev)
                self.shellBridges[profile.id] = bridge
                self.attachIdentityBridge(profile: profile, socketDevice: dev,
                                          restoring: sandbox.didRestore)
                // Browser MCP listener (vsock 5830): the agents' stdio shim
                // connects here; we serve the browser tools, driving the
                // unified window's embedded browser (opening it on demand).
                let pid = profile.id
                let mcpServer = BrowserMCPServer(
                    browser: { [weak self] in self?.unifiedWindow?.existingBrowserController(for: pid) },
                    ensureBrowser: { [weak self] in self?.unifiedWindow?.ensureBrowserForMCP(pid) },
                    disabled: { [weak self] in self?.browserDisabled(pid) ?? true })
                self.browserMCPBridges[pid] =
                    BrowserMCPVsockBridge(socketDevice: dev, server: mcpServer, profileID: pid)
                // Coding-board MCP listener (vsock 5831): typed task tools
                // for board runs (plan, subtasks, hand-to-review).
                self.taskMCPBridges[pid] = TaskMCPVsockBridge(
                    socketDevice: dev, profileID: pid,
                    server: TaskBoardMCPServer(
                        profileID: pid,
                        store: { [weak self] in self?.codingTaskStore },
                        engine: { [weak self] in self?.codingTaskEngine }))
                // Automations MCP listener (vsock 5833): every agent in this
                // workspace can list / create / edit / delete / run the
                // workspace's OWN automations — the bridge is per machine,
                // so the scope is the VM the call came from, not an argument.
                self.automationMCPBridges[pid] = TaskMCPVsockBridge(
                    socketDevice: dev, profileID: pid,
                    server: AutomationMCPServer(
                        profileID: pid,
                        store: { [weak self] in self?.scheduledAutomationStore },
                        profile: { [weak self] in self?.profiles.first { $0.id == pid } },
                        save: { [weak self] a in self?.saveAutomation(a) },
                        remove: { [weak self] id in self?.scheduledAutomationStore.remove(id) },
                        runNow: { [weak self] id in self?.runAutomationNow(id) },
                        watches: { [weak self] in self?.repoWatchEngine },
                        readyTools: { [weak self] p in
                            (self?.readyToolSpecs(for: p) ?? p.allToolSpecs).map(\.tool)
                        }),
                    port: SessionDisk.automationMCPVsockPort)
                // Infrastructure MCP listener (vsock 5834): the Kubernetes
                // clusters and container registries this workspace may use,
                // with the docs to use them; agents can create new ones.
                self.kubeMCPBridges[pid] = TaskMCPVsockBridge(
                    socketDevice: dev, profileID: pid,
                    server: KubeMCPServer(
                        profileID: pid,
                        store: { [weak self] in self?.kubeClusterStore },
                        engine: { [weak self] in self?.kubeClusterEngine }),
                    port: SessionDisk.kubeMCPVsockPort)
                // Delegation MCP listener (vsock 5835): an agent hands work
                // to another agent's session and hears back; the caller is
                // the session bound to the tmux window the shim announces.
                self.delegationMCPBridges[pid] = TaskMCPVsockBridge(
                    socketDevice: dev, profileID: pid,
                    server: DelegationMCPServer(
                        profileID: pid,
                        sessions: { [weak self] in self?.agentSessionStore },
                        engine: { [weak self] in self?.delegationEngine }),
                    port: SessionDisk.delegationMCPVsockPort)
                // Switchboard MCP listener (vsock 5836): only the Switchboard's
                // tab is launched with its shim, and only it is answered.
                self.switchboardMCPBridges[pid] = TaskMCPVsockBridge(
                    socketDevice: dev, profileID: pid,
                    server: SwitchboardMCPServer(
                        profileID: pid,
                        engine: { [weak self] in self?.switchboardEngine }),
                    port: SessionDisk.switchboardMCPVsockPort)
                // Plan-stream listener (vsock 5832): streamed planning
                // drivers (claude SDK / codex app-server / grok ACP).
                let planBridge = PlanEventBridge(socketDevice: dev)
                self.wirePlanBridge(planBridge, pid: pid)
                self.planEventBridges[pid] = planBridge
            }
            if sessionDisk.didCloneOnLastEnsure, let current = currentBaseVersion {
                self.stampBaseImageVersionAtClone(current, profileID: profile.id)
            }
            self.wireSandboxCallbacks(sandbox)
            self.registerSession(sandbox, profile: profile)
            win.sandbox = sandbox

            // No host-driven spawn/raise any more: the guest agent launches
            // the one fullscreen kitty → tmux session at X start (fresh boot),
            // and a restored snapshot already has that session with its windows
            // and last-active window intact. The roster repopulates the bar.

        }
    }

    /// Wire a migrate boot's guest-agent signals: progress → the pane's
    /// boot overlay, completion → stamp the profile `.ext4`, park the old
    /// host-side home as a backup, and mark the session so close-time
    /// suspend becomes a clean shutdown (the migrate boot's dual-attach
    /// config won't exist next launch, so its snapshot couldn't restore).
    @MainActor
    private func wireHomeMigration(sandbox: UbuntuSandboxVM,
                                   pane: SessionPane,
                                   profile: Profile) {
        pane.updateBootStatus(
            NSLocalizedString("UPGRADING HOME STORAGE", comment: ""), progress: nil)
        sandbox.onHomeMigrationProgress = { [weak pane] phase, done, total in
            guard phase == "copy" || phase == "verify" else { return }
            let text: String
            let fraction: Double?
            if total > 0 {
                let pct = min(100, Int((Double(done) / Double(total)) * 100))
                text = String(
                    format: NSLocalizedString("MOVING HOME — %d%% OF %@", comment: ""),
                    pct, ByteCountFormatter.string(fromByteCount: total, countStyle: .file))
                fraction = min(1.0, Double(done) / Double(total))
            } else {
                text = String(
                    format: NSLocalizedString("MOVING HOME — %@ COPIED", comment: ""),
                    ByteCountFormatter.string(fromByteCount: done, countStyle: .file))
                fraction = nil
            }
            pane?.updateBootStatus(text, progress: fraction)
        }
        sandbox.onHomeMigrated = { [weak self, weak pane] in
            guard let self else { return }
            pane?.updateBootStatus(nil, progress: nil)
            // Stamp: from now on this workspace boots from home.img and
            // never attaches the old virtiofs home again.
            if var p = self.profiles.first(where: { $0.id == profile.id }) {
                p.homeModel = .ext4
                try? self.store.update(p)
                self.profiles = self.store.loadAll()
            }
            self.runningSessions[profile.id]?.homeJustMigrated = true
            // Park the old home as a backup (inode is unchanged, so the
            // still-attached — but now fully shadowed — virtiofs share in
            // THIS session keeps working). Surfaced in the storage UI.
            let old = self.store.homeDirectory(for: profile)
            let backup = self.store.homeBackupDirectory(for: profile)
            if FileManager.default.fileExists(atPath: old.path),
               !FileManager.default.fileExists(atPath: backup.path) {
                try? FileManager.default.moveItem(at: old, to: backup)
            }
            FileHandle.standardError.write(Data(
                "[ac] '\(profile.name)' home migrated to ext4 image\n".utf8))
        }
    }

    /// Confirm + execute the wipe of a compromised profile. Returns
    /// true if the user accepted and the wipe ran, false on cancel.
    /// On true, the caller proceeds with the regular launch path —
    /// the disk + home no longer exist, so it'll mint fresh ones.
    @MainActor
    /// Title + body for the base-image drift prompt, shared by the local
    /// NSAlert and the fat-client (broker) rendering.
    private static func driftPromptParts(recorded: String, current: String)
        -> (title: String, message: String) {
        ("A newer base image is available.",
         "This workspace runs base v\(recorded); v\(current) is on disk. Upgrade it now? Upgrading resets the workspace disk — anything installed inside the VM is wiped; your project folder is untouched. “No” keeps this base until the next one ships; “Remind me later” asks again on the first boot after tomorrow.")
    }

    /// True when `launch` would have to ask the user something before booting
    /// (compromise wipe or base-image drift) — a remote-initiated launch
    /// resolves these asynchronously before re-entering `launch`.
    @MainActor private func launchNeedsPreflightPrompt(_ profile: Profile) -> Bool {
        if SessionDisk.isCompromised(profile: profile, store: store) { return true }
        return baseImageUpgradeOfferDue(profile, current: readCurrentBaseVersion())
    }

    /// Async preflight for a REMOTE launch: run the compromise-wipe and
    /// drift-reset prompts over the broker (suspending, so /state and the
    /// answer route keep flowing to the fat client), apply the chosen
    /// actions, then re-enter `launch` with `preflightResolved` so the sync
    /// gates don't re-ask.
    @MainActor private func resolveLaunchPrompts(
        _ profile: Profile, detached: Bool, freshBootFallback: Bool,
        remoteInitiated: Bool, quiet: Bool = false) async {
        var profile = profile
        // A question already up for this workspace (another start's): that
        // one decides, and its launch boots.
        guard launchQuestions.begin(profile.id) else { return }
        var asking = true
        defer { if asking { launchQuestions.end(profile.id) } }
        if SessionDisk.isCompromised(profile: profile, store: store) {
            switch await confirmWipeAndProceedAsync(profile: profile) {
            case .wiped: break
            case .cancelled: dropAbandonedEphemeral(profile.id); return
            case .diskInUse:
                // The start already returned to the client: it hears it
                // through the same prompt channel the question came on.
                launchQuestions.end(profile.id); asking = false
                let (title, message) = Self.wipeSkippedParts(profile.name)
                // A notice on every surface; the launch doesn't wait for its OK.
                Task { await EverywherePrompt.notice(
                    profileID: profile.id, title: title, message: message) }
                dropAbandonedEphemeral(profile.id)
                return
            case .failed(let left):
                launchQuestions.end(profile.id); asking = false
                // A notice on every surface; the launch doesn't wait for its OK.
                Task { await EverywherePrompt.notice(
                    profileID: profile.id,
                    title: String(format: NSLocalizedString("Couldn't wipe “%@”", comment: "compromised workspace"), profile.name),
                    message: Self.wipeFailedMessage(left)) }
                dropAbandonedEphemeral(profile.id)
                return
            case .markCleared:
                launchQuestions.end(profile.id); asking = false
                let (title, message) = Self.markClearedParts(profile.name)
                // A notice on every surface; the launch doesn't wait for its OK.
                Task { await EverywherePrompt.notice(
                    profileID: profile.id, title: title, message: message) }
                dropAbandonedEphemeral(profile.id)
                return
            }
        }
        let current = readCurrentBaseVersion()
        if baseImageUpgradeOfferDue(profile, current: current),
           let recorded = profile.baseImageVersionAtClone, let current {
            let (title, message) = Self.driftPromptParts(recorded: recorded, current: current)
            // Nobody listening answers "Remind me later": launch as-is, ask
            // again after a day.
            let index = await EverywherePrompt.ask(
                profileID: profile.id, title: title, message: message,
                buttons: Self.baseImageUpgradeButtons, fallback: 2)
            launchQuestions.end(profile.id); asking = false
            if case .diskInUse(let skipped) = applyBaseImageUpgradeAnswer(index, profile: &profile,
                                                                           current: current) {
                // The start already returned to the client: it hears it
                // through the same prompt channel the question came on.
                if skipped {
                    let (title, message) = Self.upgradeSkippedParts(profile.name)
                    // A notice on every surface; the launch doesn't wait for its OK.
                    Task { await EverywherePrompt.notice(
                        profileID: profile.id, title: title, message: message) }
                }
                dropAbandonedEphemeral(profile.id)
                return
            }
        }
        // Deleted while the prompts were up: nothing to boot.
        guard profiles.contains(where: { $0.id == profile.id }) else { return }
        launch(profile, detached: detached, freshBootFallback: freshBootFallback,
               remoteInitiated: remoteInitiated, preflightResolved: true, quiet: quiet)
    }

    /// Build a fresh sandbox in `win` after the previous one stopped.
    /// Used post-reboot to replace the dead VM in place without
    /// closing/reopening the host window. Skips drift checks and the
    /// network-healer watch — both are first-launch concerns; the
    /// disk + base image version are unchanged across a reboot.
    @MainActor
    func relaunchVM(in win: SessionPane) {
        // As saved (see rebootMachine): the pane's copy can predate an edit.
        var profile = currentProfile(win.profile.id) ?? win.profile
        // Cancel the outgoing sandbox's outbox poller explicitly. A
        // dropped Task keeps running in Swift — without this the old
        // poller would keep racing the new one on the same shared
        // directory and removing closed-* files out from under it.
        win.sandbox?.stopPolling()
        // Retire the native terminal surfaces up front: their attach-pump
        // children are already dead (VM stopped), so leaving them mounted
        // just makes the controller thrash reattach with backoff against a
        // down VM. The container's solid backing shows through cleanly until
        // the fresh roster re-mounts a surface for the active tab.
        win.retireNativeTerminals()
        // Reboot the workspace's attached web browser too. The browser VM
        // shares the workspace's vmnet subnet and reaches the workspace by IP;
        // a reboot re-leases that network (new switch port / possibly new IP),
        // so a browser left running keeps stale ARP / connections / tabs
        // pointed at the old workspace. No-op if this workspace never opened a
        // browser. (The fat client reboots its OWN mirrored browser when it
        // sees the reboot in /state — this only covers the local pane.)
        unifiedWindow?.rebootBrowser(for: profile.id)
        // Drop the old VM from the registry (and the window borrow) so it
        // deallocates (its deinit detaches the vmnet switch port). The fresh
        // sandbox is registered below once it's built.
        // Out of runningSessions, but the remedy, the fresh VM's prepare() and
        // start() still own the disk until it registers: in use (booting) for
        // the whole gap, or a delete / reset / revert landed under the new VM.
        // Held before the old VM leaves the registry, so the workspace's lease
        // stays with this process across the reboot (the other one would boot
        // its stale copy into the gap).
        let release = holdDiskForRelaunch(profile.id)
        unregisterSession(profile.id)
        // The old VM stopped, and its "until the workspace stops" rules with
        // it: not in the copy the fresh VM boots from either, taken before
        // (Finding CWE-693). No lock on its grants: no fresh VM (below).
        var firewallUnlocked: Error?
        do { try endStaleUntilStopRules(booting: &profile) } catch { firewallUnlocked = error }
        // The reboot killed any streamed planning driver with the guest;
        // without this the hub session stays un-ended forever (no terminal
        // event, the dead driver never reconnects), pinning the plan
        // watchdog "live" until its 1-hour cap and blocking a Plan retry.
        planEventBridges[profile.id]?.stop()
        planEventBridges.removeValue(forKey: profile.id)
        planStreamHub.removeSessions(profileID: profile.id)
        win.sandbox = nil
        win.model.activeIndex = 0
        win.model.ipAddress = nil
        // Reusing this pane for a fresh VM: reset boot-detection so the new VM's
        // pre-tmux empty roster isn't mistaken for "all tabs closed" (which would
        // power the freshly-relaunched VM straight back off).
        win.resetBootDetection()
        // Placeholder pill while the fresh VM boots; the agent creates tmux
        // window 0 and the roster repopulates the bar.
        win.model.rosterLive = false
        win.model.tabs = [TabsModel.Tab(label: "shell")]
        if let firewallUnlocked {
            release()
            showError(firewallUnlocked, message: "Couldn't restart the VM for “\(profile.name)”.")
            win.host?.paneRequestsClose(win)
            return
        }

        Task { @MainActor [self, profile] in
            defer { release() }
            // A queued boot-failure remedy (native fsck / disk reset) runs
            // first, against the stopped VM's disk, with the pane's boot
            // overlay narrating. Only then does the fresh VM build.
            if let remedy = self.pendingBootRemedies.removeValue(forKey: profile.id) {
                await self.executeBootRemedy(remedy, profile: profile, pane: win)
            }
            // Brief settle before reusing the per-profile shared dirs
            // (meta-share, outbox) while the old VZ virtiofs daemon
            // releases its handles after the previous VM stopped. The
            // black-screen wedge this used to guard against — the
            // cmd-spawn-kitty file landing in a directory the new
            // agent couldn't see — is now fixed at the source:
            // prepareMetadataShare/prepareOutboxDirectory clear their
            // contents in place instead of removing+recreating the
            // directory, so the inode the daemon holds never changes.
            // This delay is kept only as cheap defense-in-depth.
            try? await Task.sleep(for: .milliseconds(500))

            var profile = profile
            self.populateMCPBearerTokens(in: &profile)
            // Global model settings drive the reboot too (see launch()). The
            // pane's profile is the raw one after any live edit, so a reboot
            // without this lost the keys and models set in Preferences › Models.
            profile = profile.overlaidWithGlobalModels(ModelSettingsStore.shared.effective(for: profile),
                                                       subscribed: self.subscribedProviders(for: profile))
            self.lastStagedProfiles[profile.id] = profile
            // The reboot restages the home seed: give a Kimi record its
            // managed config first if registration never captured one.
            if self.kimiNeedsProvisioning(profile) {
                await self.mitmEngine?.kimiProvisioner.ensureProvisioned(for: profile.id)
            }

            let sessionDisk = SessionDisk(
                profile: profile,
                store: store,
                baseDiskURL: imageManager.baseDiskURL
            )
            let salt = self.mitmEngine?.fakeTokenSalt ?? Data(repeating: 0, count: 32)
            let plan = self.sessionTokenPlan(for: profile, salt: salt)
            sessionDisk.tokenPlan = plan
            sessionDisk.retiredWorktreeBranches = self.automationWorktreeBranches
            if profile.homeModel == .virtiofs {
                self.seedCodexAuthFile(for: profile)
                self.seedGrokAuthFile(for: profile)
                self.seedKimiAuthFile(for: profile)
                self.seedNousAuthFile(for: profile)
            }
            if let engine = self.mitmEngine, let scriptURL = self.bridgeScriptURL {
                sessionDisk.mitmAssets = SessionDisk.MitmSessionAssets(
                    caCertificatePEM: engine.ca.certificatePEM,
                    bridgeScriptURL: scriptURL,
                    awsCredsHelperURL: awsCredsHelperURL,
                    claudeTokenAgentURL: claudeTokenAgentURL,
                    codexTokenAgentURL: codexTokenAgentURL,
                    shellAgentURL: self.shellAgentURL,   // always ship (see warm-boot path)
                    loopbackRelayAgentURL: loopbackRelayAgentURL,
                    agentdURL: self.agentdURL)
            }
            let sandbox = UbuntuSandboxVM(imageManager: imageManager,
                                          sessionDisk: sessionDisk)
            do {
                try sandbox.prepare()
                // ext4 home: the reboot wiped the meta share, so restage the
                // home-seed the guest agent applies before the session starts
                // (same block as the warm-boot path; no kubeconfig here — the
                // reboot path never rebuilt it, dotfiles persist in the image).
                if profile.homeModel == .ext4, let seedDir = sessionDisk.homeSeedDirectory {
                    do {
                        try store.writeHomeSeedFiles(
                            for: profile, into: seedDir,
                            terminalDefaults: self.terminalDefaults,
                            tokenPlan: plan, kubeconfigYAML: nil)
                        let files = seedDir.appendingPathComponent("files", isDirectory: true)
                        self.seedCodexAuthFile(for: profile, homeRoot: files)
                        self.seedGrokAuthFile(for: profile, homeRoot: files)
                        self.seedKimiAuthFile(for: profile, homeRoot: files)
                        self.seedNousAuthFile(for: profile, homeRoot: files)
                        try store.finalizeHomeSeed(
                            for: profile, seedDir: seedDir,
                            anthropicEnvKey: plan.fakeForAnthropic()
                                ?? plan.claudeSubscriptionBogusKey,
                            bedrockBearerFake: plan.fakeForBedrock())
                    } catch {
                        FileHandle.standardError.write(Data(
                            "[ac] home-seed staging (reboot) failed: \(error)\n".utf8))
                    }
                }
                // The new switch port exists once configured: a quarantined
                // workspace's is cut before the VM runs a cycle on it.
                if WorkspaceQuarantine.shared.contains(profile.id) { sandbox.setNetworkQuarantined(true) }
                try await sandbox.start()
            } catch {
                self.showError(error, message:
                    "Couldn't restart the VM for “\(profile.name)”.")
                win.host?.paneRequestsClose(win)
                return
            }
            // A guest reboot gets a new switch port: a quarantined workspace's
            // stays cut (only Release opens it, as before the reboot).
            if WorkspaceQuarantine.shared.contains(profile.id) { sandbox.setNetworkQuarantined(true) }
            // `prepare()` above CoW-clones a fresh disk from base.img when
            // there isn't one — which is exactly what a Reset System Disk
            // remedy sets up. Re-stamp the recorded base version like
            // launch() does, or the next launch's drift check compares a
            // stale version and asks the user to reset a disk that was just
            // cloned from that very base.
            if sessionDisk.didCloneOnLastEnsure, let current = self.readCurrentBaseVersion() {
                self.stampBaseImageVersionAtClone(current, profileID: profile.id)
            }
            if let engine = self.mitmEngine, let dev = sandbox.socketDevice {
                engine.register(socketDevice: dev, profileID: profile.id)
                engine.setGuardrailsConfig(Self.makeGuardrailsConfig(for: profile), for: profile.id)
                engine.setSupplyChainPolicy(profile.supplyChain, for: profile.id)
                engine.setPromptInjectionPolicy(profile.promptInjection, for: profile.id)
                if profile.promptInjection.detectSourceInjection { PromptInjectionModels.ensureInstalledInBackground(.promptGuard) }
                if profile.promptInjection.detectRulesInjection { PromptInjectionModels.ensureInstalledInBackground(.claudeMdGuard) }
                engine.setPIIPolicy(profile.pii, for: profile.id)
                if profile.pii.isActive { PromptInjectionModels.ensureInstalledInBackground(.piiRampart) }
                // Fusion: keep the toggle visible when configured, but reset
                // to disengaged on reboot (user re-engages on demand).
                win.model.fusionConfigurable = self.fusionConfigurable(profile)
                win.model.fusionEngaged = false
                engine.setFusionEngaged(false, for: profile.id)
                engine.setFusionConfig(self.makeFusionConfig(for: profile), for: profile.id)
                self.applyRouting(engine, for: profile)
                self.startLocalEngineIfNeeded(for: profile)
            }
            // Shell-exec bridge — see the matching block on the warm-boot path.
            if let dev = sandbox.socketDevice {
                let bridge = ShellBridge(socketDevice: dev)
                self.shellBridges[profile.id] = bridge
                self.attachIdentityBridge(profile: profile, socketDevice: dev,
                                          restoring: sandbox.didRestore)
                // Browser MCP listener (vsock 5830): the agents' stdio shim
                // connects here; we serve the browser tools, driving the
                // unified window's embedded browser (opening it on demand).
                let pid = profile.id
                // Reboot reuses this pid: explicitly stop the OUTGOING bridge
                // first (its listener is on the now-dead socket device, but its
                // fat-client relay fd would otherwise leak) so a mirroring
                // client's relay drops and redials onto this fresh bridge.
                self.browserMCPBridges[pid]?.stop()
                let mcpServer = BrowserMCPServer(
                    browser: { [weak self] in self?.unifiedWindow?.existingBrowserController(for: pid) },
                    ensureBrowser: { [weak self] in self?.unifiedWindow?.ensureBrowserForMCP(pid) },
                    disabled: { [weak self] in self?.browserDisabled(pid) ?? true })
                self.browserMCPBridges[pid] =
                    BrowserMCPVsockBridge(socketDevice: dev, server: mcpServer, profileID: pid)
                // Coding-board MCP listener (vsock 5831): typed task tools
                // for board runs (plan, subtasks, hand-to-review).
                self.taskMCPBridges[pid] = TaskMCPVsockBridge(
                    socketDevice: dev, profileID: pid,
                    server: TaskBoardMCPServer(
                        profileID: pid,
                        store: { [weak self] in self?.codingTaskStore },
                        engine: { [weak self] in self?.codingTaskEngine }))
                // Automations MCP listener (vsock 5833): every agent in this
                // workspace can list / create / edit / delete / run the
                // workspace's OWN automations — the bridge is per machine,
                // so the scope is the VM the call came from, not an argument.
                self.automationMCPBridges[pid] = TaskMCPVsockBridge(
                    socketDevice: dev, profileID: pid,
                    server: AutomationMCPServer(
                        profileID: pid,
                        store: { [weak self] in self?.scheduledAutomationStore },
                        profile: { [weak self] in self?.profiles.first { $0.id == pid } },
                        save: { [weak self] a in self?.saveAutomation(a) },
                        remove: { [weak self] id in self?.scheduledAutomationStore.remove(id) },
                        runNow: { [weak self] id in self?.runAutomationNow(id) },
                        watches: { [weak self] in self?.repoWatchEngine },
                        readyTools: { [weak self] p in
                            (self?.readyToolSpecs(for: p) ?? p.allToolSpecs).map(\.tool)
                        }),
                    port: SessionDisk.automationMCPVsockPort)
                // Infrastructure MCP listener (vsock 5834): the Kubernetes
                // clusters and container registries this workspace may use,
                // with the docs to use them; agents can create new ones.
                self.kubeMCPBridges[pid] = TaskMCPVsockBridge(
                    socketDevice: dev, profileID: pid,
                    server: KubeMCPServer(
                        profileID: pid,
                        store: { [weak self] in self?.kubeClusterStore },
                        engine: { [weak self] in self?.kubeClusterEngine }),
                    port: SessionDisk.kubeMCPVsockPort)
                // Delegation MCP listener (vsock 5835) — see the matching
                // block on the warm-boot path.
                self.delegationMCPBridges[pid] = TaskMCPVsockBridge(
                    socketDevice: dev, profileID: pid,
                    server: DelegationMCPServer(
                        profileID: pid,
                        sessions: { [weak self] in self?.agentSessionStore },
                        engine: { [weak self] in self?.delegationEngine }),
                    port: SessionDisk.delegationMCPVsockPort)
                // Switchboard MCP listener (vsock 5836) — see the warm-boot path.
                self.switchboardMCPBridges[pid] = TaskMCPVsockBridge(
                    socketDevice: dev, profileID: pid,
                    server: SwitchboardMCPServer(
                        profileID: pid,
                        engine: { [weak self] in self?.switchboardEngine }),
                    port: SessionDisk.switchboardMCPVsockPort)
                // Plan-stream listener (vsock 5832) — see the matching block
                // on the warm-boot path.
                let planBridge = PlanEventBridge(socketDevice: dev)
                self.wirePlanBridge(planBridge, pid: pid)
                self.planEventBridges[pid] = planBridge
            }
            self.wireSandboxCallbacks(sandbox)
            self.registerSession(sandbox, profile: profile)
            win.sandbox = sandbox
            // The guest daemon creates the tmux session itself; the roster
            // fills the bar. No host-driven spawn.
        }
    }

    func readCurrentBaseVersion() -> String? {
        try? String(contentsOf: imageManager.versionStampURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
