import ArgumentParser
import Cocoa
import Crypto
import Foundation
import IOKit
import SandboxEngine
import Sparkle
import SwiftUI
@preconcurrency import Virtualization

// The models a workspace's agents run on.

extension ACAppDelegate {
    /// If `url` is an OAuth authorize URL whose `redirect_uri` is a loopback
    /// callback (`http://127.0.0.1:<port>` or `localhost`), return that port —
    /// the signal to bridge the host's loopback into the guest. Otherwise nil.
    /// Resolve a profile's Guardrails policy into the runtime config the MITM
    /// enforces — the kube mode plus the concrete kube API hostnames pulled
    /// from the profile's kubeconfigs.
    /// Build the per-session Fusion config from a profile, or nil if the
    /// profile isn't fusion-configurable (<2 usable providers). Legs = the
    /// selected set intersected with usable providers (falling back to all
    /// usable if the selection is too small); judge falls back to the first
    /// usable provider + engine default model.
    /// Push the profile's routing mode into the MITM
    /// engine at session launch (docs/local-models.md §4). The model label (catalog id
    /// or repo) is what the `served-by` trace marker shows.
    /// Providers with a real interactive-subscription login usable by this
    /// profile (its own, or the shared one it inherits). Fed to the model
    /// overlay so a signed-in subscription authenticates at launch even when the
    /// Models pane's mirror flag hasn't synced.
    /// The agents a workspace can run, for every agent picker (automation,
    /// task, a new session): the same set a new session counts as ready. A
    /// plain Mac runs whatever agent its user installed.
    func readyToolSpecs(for p: Profile) -> [Profile.ToolSpec] {
        if attachedMachines[p.id] != nil {
            return p.allToolSpecs + Profile.Tool.allCases
                .filter { t in !p.allToolSpecs.contains { $0.tool == t } }
                .map { Profile.ToolSpec(tool: $0, authMode: .token) }
        }
        return p.readyToolSpecs(ModelSettingsStore.shared.effective(for: p),
                                subscribed: subscribedProviders(for: p))
    }

    func subscribedProviders(for profile: Profile) -> Set<ModelProvider> {
        guard let e = mitmEngine else { return [] }
        var s = Set<ModelProvider>()
        if e.claudeSubscriptionStore.hasCredential(for: profile.id) { s.insert(.anthropic) }
        if e.codexSubscriptionStore.hasCredential(for: profile.id)  { s.insert(.openai) }
        if e.grokSubscriptionStore.hasCredential(for: profile.id)   { s.insert(.xai) }
        if e.kimiSubscriptionStore.hasCredential(for: profile.id)   { s.insert(.moonshot) }
        if e.nousSubscriptionStore.hasCredential(for: profile.id)   { s.insert(.nous) }
        return s
    }

    /// Record how each subscription agent of `rawProfile` (the stored
    /// workspace, BEFORE the model overlay) authenticates at this launch. A
    /// workspace set to "subscription" that runs on the Settings › Models API
    /// key instead is fine (the user's key, used on purpose) — it only gets a
    /// neutral "using API key" note in the log / Security Timeline / `/state`.
    func noteSubscriptionAuth(for rawProfile: Profile) {
        let verdicts = rawProfile.subscriptionResolutions(
            ModelSettingsStore.shared.effective(for: rawProfile),
            subscribed: subscribedProviders(for: rawProfile))
        subscriptionAuthNotes[rawProfile.id] = verdicts.isEmpty ? nil : verdicts
        for (tool, verdict) in verdicts.sorted(by: { $0.key.rawValue < $1.key.rawValue })
        where verdict == .apiKeyFallback {
            NSLog("[bromure-ac] \(tool.rawValue): \(rawProfile.name) is set to its subscription but none is signed in — using the API key from Settings › Models")
            BACEventEmitter.shared.emitDetached(
                profileID: rawProfile.id, eventType: "credential.subscription_auth",
                eventData: ["agent": .string(tool.rawValue),
                            "verdict": .string("api_key_fallback")])
        }
    }

    func applyRouting(_ engine: MitmEngine, for rawProfile: Profile) {
        // Model config is global: project it onto the profile so routing reflects
        // the tiers/providers the user set in "Models", not stale per-workspace
        // fields. (No-op when nothing is configured globally.)
        let profile = rawProfile.overlaidWithGlobalModels(ModelSettingsStore.shared.effective(for: rawProfile),
                                                                  subscribed: subscribedProviders(for: rawProfile))
        // `effectiveModelRouting`, not the raw flag: a pure-local route with no
        // `.local` agent (e.g. a subscription Claude with a leftover model
        // selected) must NOT reroute the agent's real cloud traffic into the
        // on-host engine.
        engine.setRouting(profile.effectiveModelRouting,
                          modelLabel: profile.activeModelID ?? "default",
                          localCloudHosts: profile.localProviderCloudHosts,
                          for: profile.id)
    }

    /// Start (or switch) the on-host vllm-mlx engine for a session that
    /// needs local inference — any tool in `.local` mode, or Local/Hybrid
    /// routing. Runs in the background so it warms while the VM boots; the
    /// guest reaches it once ready via the vsock-8446 bridge. No-op when the
    /// profile needs no local model. (Single-engine phase: one model.)
    @MainActor func startLocalEngineIfNeeded(for rawProfile: Profile) {
        registerTaskRoutes(for: rawProfile)
        // Same global-model projection as applyRouting: the local engine spins up
        // when the global tiers/local-server (not per-workspace fields) call for it.
        let profile = rawProfile.overlaidWithGlobalModels(ModelSettingsStore.shared.effective(for: rawProfile),
                                                                  subscribed: subscribedProviders(for: rawProfile))
        let ids = profile.distinctLocalModelIDs
        guard !ids.isEmpty else { return }
        // A user-supplied external engine (vLLM/Ollama/LM Studio/…): nothing
        // to spawn, download, or RAM-gate on this Mac — register the endpoint
        // + active model with the repair proxy (which translates the guest's
        // wire formats to the server's OpenAI chat API) and probe it so the
        // title-bar badge shows real reachability.
        if let base = profile.localEngineBaseURL {
            let pid = profile.id
            let apiKey = profile.localEngineAPIKey
            // Amazon Bedrock as the engine: a pasted Bedrock API key is a plain
            // bearer; without one the host signs each request (SigV4) with the
            // workspace's AWS credentials, resolved like any other AWS call.
            var config = ExternalEngine.Config(base: base, apiKey: apiKey)
            let bedrock = config.isBedrock
            if bedrock, (apiKey ?? "").isEmpty, let region = Bedrock.region(fromHost: base.host ?? "") {
                config.auth = .sigV4(profileID: pid, region: region)
            }
            InferenceRepairProxy.shared.setExternalEngine(pid, config)
            if let activeID = profile.activeModelID, !activeID.isEmpty {
                InferenceRepairProxy.shared.setActiveModel(pid, repo: activeID)
                // Refresh the cached context window (async): staging reads
                // the cache, so the next restage/boot carries the server's
                // real number instead of the 128k default. (Not Bedrock: no
                // model endpoints to ask.)
                if !bedrock { EngineModelMeta.refresh(base: base, apiKey: apiKey, model: activeID) }
            }
            if bedrock {
                Task { await InferenceService.shared.clearWorkspace(pid) }
                InferenceRepairProxy.shared.startIfNeeded()
                pane(for: pid)?.model.engineStatus = .ready(profile.activeModelID ?? "Amazon Bedrock")
                InferenceLog.shared.record("[inference] Amazon Bedrock engine \(base.absoluteString) registered")
                return
            }
            // A workspace that previously ran the BUILT-IN engine leaves its
            // model registration behind when it switches to an external
            // server — the engine keeps serving (and holding RAM for) models
            // nobody local wants, and its LRU budget fights other workspaces'
            // models. Drop it and reconcile.
            Task { await InferenceService.shared.clearWorkspace(pid) }
            InferenceRepairProxy.shared.startIfNeeded()
            let label = profile.activeModelID ?? base.host ?? "external engine"
            pane(for: pid)?.model.engineStatus = .starting("Checking \(base.host ?? "engine")…")
            Task.detached(priority: .userInitiated) {
                do {
                    let served = try await ExternalEngine.listModels(base: base, apiKey: apiKey)
                    await MainActor.run { self.pane(for: pid)?.model.engineStatus = .ready(label) }
                    InferenceLog.shared.record(
                        "[inference] external engine \(base.absoluteString) reachable — \(served.count) model(s), serving \(label)")
                } catch {
                    await MainActor.run {
                        self.pane(for: pid)?.model.engineStatus = .failed(error.localizedDescription)
                    }
                    InferenceLog.shared.record(
                        "[inference] external engine \(base.absoluteString) unreachable: \(error.localizedDescription)")
                }
            }
            return
        }
        // Back on (or still on) the built-in engine: drop any stale external
        // registration from a previous settings round-trip.
        InferenceRepairProxy.shared.setExternalEngine(profile.id, nil)
        // Resolve each selected model to a registry entry (name = repo, so
        // existing model env/config keeps working). estMemGB = its weight
        // footprint for the engine's LRU budget.
        let models: [InferenceModel] = ids.map { id in
            let m = CatalogStore.shared.resolve(id)
            let repo = m?.repo ?? id
            let est = Int((m?.downloadGB ?? 8).rounded(.up))
            return InferenceModel(name: repo, repo: repo, estMemGB: est,
                                  toolParser: m?.toolParser ?? "auto",
                                  reasoningParser: m?.reasoningParser)
        }
        // Budget for parallel models: most of unified memory, leaving room
        // for the OS + the VMs. vllm-mlx evicts idle models LRU under this.
        let budget = max(8, HostMemory.unifiedMemoryGB() - 16)
        let pid = profile.id
        let label = models.first.map { CatalogStore.shared.resolve($0.repo)?.name ?? $0.repo } ?? ""
        // Register the active model with the proxy: guests send the real name,
        // and this map (plus its retired-name history) keeps running agents
        // working across a live model switch — and resolves the legacy
        // `bromure-local` sentinel from old guests. Set synchronously (before
        // the engine warms) so a request that races the load still routes right.
        if let activeID = profile.activeModelID, !activeID.isEmpty {
            // Fall back to the raw id for the "paste any HF repo" escape
            // hatch — the engine's model list is built the same way.
            InferenceRepairProxy.shared.setActiveModel(
                pid, repo: CatalogStore.shared.resolve(activeID)?.repo ?? activeID)
        }
        pane(for: pid)?.model.engineStatus = .starting("Starting local engine…")
        Task.detached(priority: .userInitiated) {
            do {
                // Register this workspace's models; the engine serves the UNION
                // of all open workspaces. If an engine is already up for another
                // workspace, this adds our model to it (hot reconfigure) instead
                // of restarting and dropping the others.
                try await InferenceService.shared.setWorkspaceModels(
                    pid, models, memoryBudgetGB: budget)
                await MainActor.run { self.pane(for: pid)?.model.engineStatus = .ready(label) }
                InferenceLog.shared.record(
                    "[inference] engine serving \(models.map(\.repo).joined(separator: ", "))")
            } catch {
                await MainActor.run { self.pane(for: pid)?.model.engineStatus = .failed("\(error)") }
                InferenceLog.shared.record(
                    "[inference] engine start failed: \(error) — see the Inference Engine Log above for the reason")
            }
        }
    }

    /// The workspace as Fusion sees it: its effective model settings
    /// (Preferences › Models + the workspace's override) projected on, exactly
    /// as the agents are staged — so leg usability, auth modes and the swap-map
    /// credentials Fusion reads all agree. Legacy per-workspace credentials
    /// survive for providers the settings don't register (the overlay leaves
    /// those agents alone). Idempotent on an already-projected launch copy.
    func fusionEffectiveProfile(_ profile: Profile) -> Profile {
        profile.overlaidWithGlobalModels(ModelSettingsStore.shared.effective(for: profile),
                                         subscribed: subscribedProviders(for: profile))
    }

    /// Whether Fusion can be engaged for this workspace (≥ 2 usable legs),
    /// judged on its effective model settings — gates the ⚡ toolbar toggle.
    func fusionConfigurable(_ profile: Profile) -> Bool {
        fusionEffectiveProfile(profile).fusionConfigurable
    }

    func makeFusionConfig(for rawProfile: Profile) -> Fusion.Config? {
        let profile = fusionEffectiveProfile(rawProfile)
        guard profile.fusionConfigurable else { return nil }
        let usable = profile.fusionUsableProviders   // cloud providers with creds
        var legs = Profile.Tool.allCases.filter {
            profile.fusionLegs.contains($0) && usable.contains($0)
        }
        // The local Fusion leg (a model served by the on-host engine).
        let localLegModel: String? = {
            guard let id = profile.fusionLocalLeg, !id.isEmpty else { return nil }
            return CatalogStore.shared.resolve(id)?.repo ?? id
        }()
        // Need ≥2 drafts to fuse (cloud legs + the local leg). If the user
        // under-specified, default to fusing every usable cloud provider.
        if legs.count + (localLegModel != nil ? 1 : 0) < 2 { legs = usable }

        var authModes: [Profile.Tool: Profile.AuthMode] = [:]
        for spec in profile.allToolSpecs { authModes[spec.tool] = spec.authMode }

        // Oh My Pi: fused on the provider it's switched to, with the model the
        // Models settings pick for it there (else that provider's default).
        let ompProvider = profile.allToolSpecs.first { $0.tool == .omp }?.effectiveOmpProvider ?? .default
        var legModels: [Profile.Tool: String] = [:]
        if let ref = ModelSettingsStore.shared.effective(for: rawProfile).ref(for: .omp, tier: .medium),
           case .provider(let prov) = ref.source,
           prov == ModelProvider.from(omp: ompProvider), !ref.modelID.isEmpty {
            legModels[.omp] = ref.modelID
        }

        // Judge: the local engine, or a chosen cloud provider.
        let judgeLocal = profile.fusionJudgeLocal
        let judgeProvider = (profile.fusionJudgeProvider.flatMap { usable.contains($0) ? $0 : nil })
            ?? usable.first ?? .claude
        let judgeModel: String
        if judgeLocal {
            let id = profile.fusionJudgeModel ?? profile.fusionLocalLeg ?? ""
            judgeModel = CatalogStore.shared.resolve(id)?.repo ?? id
        } else if judgeProvider == .omp {
            // An omp judge speaks omp's provider — default to its leg model,
            // not the Claude-only engine default.
            judgeModel = profile.fusionJudgeModel ?? legModels[.omp]
                ?? Fusion.defaultLegModel(.omp, .token, ompProvider: ompProvider)
        } else {
            judgeModel = profile.fusionJudgeModel ?? Fusion.defaultJudgeModel
        }

        return Fusion.Config(legs: legs, judgeProvider: judgeProvider,
                             judgeModel: judgeModel, authModes: authModes,
                             legModels: legModels, localLegModel: localLegModel, judgeLocal: judgeLocal,
                             localEngineBase: profile.localEngineBaseURL?.absoluteString,
                             localEngineKey: profile.localEngineAPIKey,
                             ompProvider: ompProvider)
    }
}
