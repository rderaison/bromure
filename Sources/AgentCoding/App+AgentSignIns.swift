import ArgumentParser
import Cocoa
import Crypto
import Foundation
import IOKit
import SandboxEngine
import Sparkle
import SwiftUI
@preconcurrency import Virtualization

// The sign-ins given to each agent.

extension ACAppDelegate {
    /// Build a session token plan, enabling Claude subscription mode when a
    /// shared subscription credential is registered, and register the minted
    /// bogus `ANTHROPIC_API_KEY` so the proxy recognizes it. Use this instead
    /// of calling `profile.makeTokenPlan` directly at session-launch sites.
    func sessionTokenPlan(for profile: Profile, salt: Data) -> SessionTokenPlan {
        let available = mitmEngine?.claudeSubscriptionStore.hasCredential(for: profile.id) ?? false
        var plan = profile.makeTokenPlan(salt: salt, claudeSubscriptionAvailable: available)
        if let bogus = plan.claudeSubscriptionBogusKey {
            mitmEngine?.claudeSubscriptionStore.registerBogusKey(bogus, for: profile.id)
            // Account features on: an OAuth stand-in instead of the API key.
            if ClaudeStandIn.isEnabled {
                plan.claudeOAuthStandIn = ClaudeStandIn.credentialsJSON(ClaudeStandIn.mint(profileID: profile.id))
            }
        }
        return plan
    }

    /// Codex subscription mode: write a bogus `~/.codex/auth.json` into the
    /// profile's (host-side, pre-boot) home dir so the guest runs Codex without
    /// logging in. The bogus access/id JWTs carry a far-future `exp` so the
    /// guest never refreshes; the host owns the real token + refresh and the
    /// proxy swaps the bogus Bearer for the live one on chatgpt.com/openai.com.
    /// No-op unless this profile is Codex+subscription with a registered cred.
    ///
    /// `homeRoot` — where "~" lives for this write: nil = the profile's
    /// host-side virtiofs home (legacy model); ext4-model launches pass the
    /// home-seed `files/` staging dir instead (the guest agent copies it in).
    func seedCodexAuthFile(for profile: Profile, homeRoot: URL? = nil) {
        guard profile.allToolSpecs.contains(where: { $0.tool == .codex && $0.authMode == .subscription }),
              let data = codexStandInAuth(for: profile.id) else { return }
        let dir = (homeRoot ?? store.homeDirectory(for: profile))
            .appendingPathComponent(".codex", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("auth.json")
        try? data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o600)], ofItemAtPath: url.path)
    }

    /// A signed-in Codex, straight into a RUNNING machine: the stand-in
    /// `~/.codex/auth.json` is otherwise written only at boot, so a session
    /// relaunched after its sign-in started on the stale (or missing) file
    /// and Codex asked to log out and sign in again. Returns whether it wrote.
    @discardableResult
    func pushCodexAuth(profileID: UUID) async -> Bool {
        guard let data = codexStandInAuth(for: profileID) else { return false }
        let b64 = data.base64EncodedString()
        let out = try? await guestExec(
            profileID: profileID,
            command: "mkdir -p ~/.codex && umask 077 && echo \(b64) | base64 -d > ~/.codex/auth.json.tmp "
                + "&& mv -f ~/.codex/auth.json.tmp ~/.codex/auth.json && echo ok",
            timeout: 15)
        return out?.contains("ok") == true
    }

    /// Claude with account features, into a RUNNING machine: its OAuth
    /// stand-in (`~/.claude/.credentials.json`), written at boot otherwise.
    @discardableResult
    func pushClaudeStandIn(profileID: UUID) async -> Bool {
        guard ClaudeStandIn.isEnabled,
              mitmEngine?.claudeSubscriptionStore.hasCredential(for: profileID) == true else { return false }
        let b64 = ClaudeStandIn.credentialsJSON(ClaudeStandIn.mint(profileID: profileID)).base64EncodedString()
        let out = try? await guestExec(
            profileID: profileID,
            command: "mkdir -p ~/.claude && chmod 700 ~/.claude && umask 077 && echo \(b64) | base64 -d > ~/.claude/.credentials.json.tmp "
                + "&& mv -f ~/.claude/.credentials.json.tmp ~/.claude/.credentials.json && echo ok",
            timeout: 15)
        return out?.contains("ok") == true
    }

    /// The stand-in `~/.codex/auth.json` for a workspace's Codex login — the
    /// bogus tokens registered with the proxy — or nil when there's no login.
    func codexStandInAuth(for profileID: UUID) -> Data? {
        guard let engine = mitmEngine,
              let real = engine.codexSubscriptionStore.record(for: profileID) else { return nil }
        guard let standIn = CodexStandIn.mint(real, profileID: profileID) else {
            FileHandle.standardError.write(Data(
                "[codex-sub] seed skipped — stored tokens aren't JWT-shaped\n".utf8))
            return nil
        }
        let bogusAccess = standIn.access, bogusID = standIn.id, bogusRefresh = standIn.refresh
        engine.codexSubscriptionStore.registerBogusKey(bogusAccess, for: profileID)

        var tokens: [String: Any] = [
            "id_token": bogusID, "access_token": bogusAccess, "refresh_token": bogusRefresh,
        ]
        if let accountID = Self.codexAccountID(fromIDToken: real.idToken) {
            tokens["account_id"] = accountID
        }
        let doc: [String: Any] = [
            "OPENAI_API_KEY": NSNull(),
            "tokens": tokens,
            "last_refresh": ISO8601DateFormatter().string(from: Date()),
        ]
        return try? JSONSerialization.data(withJSONObject: doc, options: [.prettyPrinted])
    }

    /// Grok subscription mode: the guest's `~/.grok/auth.json` stand-in
    /// (SubscriptionStandInFiles.seedGrok), in the profile's host-side home.
    /// `homeRoot`: see seedCodexAuthFile.
    func seedGrokAuthFile(for profile: Profile, homeRoot: URL? = nil) {
        guard let engine = mitmEngine,
              profile.allToolSpecs.contains(where: { $0.tool == .grok && $0.authMode == .subscription }),
              engine.grokSubscriptionStore.record(for: profile.id) != nil else { return }
        SubscriptionStandInFiles.seedGrok(store: engine.grokSubscriptionStore, profileID: profile.id,
                                          homeRoot: homeRoot ?? store.homeDirectory(for: profile))
    }

    /// Kimi subscription mode: write a bogus
    /// `~/.kimi-code/credentials/<name>.json` (plus, if captured, the managed
    /// `config.toml` the CLI's own `/login` writes) into the profile's
    /// host-side home so the guest runs Kimi Code without logging in. The
    /// bogus token carries a far-future `expires_at` so the guest never
    /// refreshes; the host owns refresh and the proxy swaps the bogus Bearer
    /// for the live one on api.kimi.ai. `homeRoot`: see seedCodexAuthFile.
    /// A Kimi subscription workspace whose record carries no managed config
    /// — the seed would leave the guest without a `default_model`.
    func kimiNeedsProvisioning(_ profile: Profile) -> Bool {
        guard let engine = mitmEngine,
              profile.allToolSpecs.contains(where: { $0.tool == .kimi && $0.authMode == .subscription }),
              let real = engine.kimiSubscriptionStore.record(for: profile.id) else { return false }
        return !Self.kimiConfigIsProvisioned(real.configTOML ?? "")
    }

    /// Provision every Kimi record that lacks its managed config — at launch
    /// and whenever a subscription store changes (a registration or an
    /// in-session sign-in just landed). Each credential is fetched once; the
    /// boot-time gate in `launch` covers whatever this misses.
    func provisionKimiRecordsIfNeeded() {
        guard let engine = mitmEngine else { return }
        var scopes: [UUID?] = []
        if engine.kimiSubscriptionStore.record(for: nil) != nil { scopes.append(nil) }
        for p in profiles where engine.kimiSubscriptionStore.hasProfileRecord(p.id) { scopes.append(p.id) }
        for scope in scopes where !engine.kimiProvisioner.isProvisioned(for: scope) {
            Task { await engine.kimiProvisioner.ensureProvisioned(for: scope) }
        }
    }

    /// Hermes on Nous Portal: the login, as stand-ins, for the guest's
    /// `~/.hermes/auth.json` (`providers.nous`), so its Hermes runs without
    /// signing in. The access stand-in is the invoke JWT re-minted with a
    /// far-future `exp` (Hermes never refreshes); the proxy swaps it on the
    /// Nous hosts and answers a refresh itself. Seeded as a sidecar
    /// (`Profile.hermesNousSidecar`) the managed .bashrc merges into
    /// auth.json — that file also holds the user's other Hermes logins, so
    /// the seed (which overwrites what it manages) never owns it. A live
    /// (virtiofs) home also gets the merge here, at once. Either way an
    /// auth.json already holding a Bromure stand-in is left alone (it stays
    /// good: the proxy knows the mark). `homeRoot`: see seedCodexAuthFile.
    func seedNousAuthFile(for profile: Profile, homeRoot: URL? = nil) {
        let home = homeRoot ?? store.homeDirectory(for: profile)
        let dir = home.appendingPathComponent(".hermes", isDirectory: true)
        let sidecar = home.appendingPathComponent(Profile.hermesNousSidecar)
        guard let engine = mitmEngine, SessionDisk.hermesUsesNous(profile),
              let real = engine.nousSubscriptionStore.record(for: profile.id) else {
            // Off Nous (or signed out): no stand-ins left behind. (An ext4
            // seed's manifest deletes it in the guest.)
            if homeRoot == nil { try? FileManager.default.removeItem(at: sidecar) }
            return
        }
        let fresh = NousStandIn.authFile(existing: nil, record: real, profileID: profile.id)
        guard let nous = (fresh["providers"] as? [String: Any])?["nous"] as? [String: Any],
              let access = nous["access_token"] as? String else { return }
        engine.nousSubscriptionStore.registerBogusKey(access, for: profile.id)
        func write(_ obj: [String: Any], to url: URL) {
            guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])
            else { return }
            try? data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: 0o600)], ofItemAtPath: url.path)
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o700)], ofItemAtPath: dir.path)
        write(nous, to: sidecar)
        guard homeRoot == nil else { return }
        let url = dir.appendingPathComponent("auth.json")
        var existing: [String: Any]? = nil
        if let data = try? Data(contentsOf: url) {
            guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                return   // a file we can't read: never written over
            }
            if let held = (obj["providers"] as? [String: Any])?["nous"] as? [String: Any],
               let a = held["access_token"] as? String, NousStandIn.isAccess(a) {
                return
            }
            existing = obj
        }
        write(NousStandIn.authFile(existing: existing, record: real, profileID: profile.id), to: url)
    }

    func seedKimiAuthFile(for profile: Profile, homeRoot: URL? = nil) {
        guard let engine = mitmEngine,
              profile.allToolSpecs.contains(where: { $0.tool == .kimi && $0.authMode == .subscription }),
              engine.kimiSubscriptionStore.record(for: profile.id) != nil else { return }
        SubscriptionStandInFiles.seedKimi(store: engine.kimiSubscriptionStore, profileID: profile.id,
                                          homeRoot: homeRoot ?? store.homeDirectory(for: profile))
    }

    /// Pull `chatgpt_account_id` out of a Codex id-token JWT (best effort).
    static func codexAccountID(fromIDToken jwt: String) -> String? {
        let parts = jwt.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var s = String(parts[1]).replacingOccurrences(of: "-", with: "+")
                                .replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s += "=" }
        guard let d = Data(base64Encoded: s),
              let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return nil }
        if let auth = obj["https://api.openai.com/auth"] as? [String: Any],
           let acct = auth["chatgpt_account_id"] as? String { return acct }
        return obj["chatgpt_account_id"] as? String
    }

    func populateMCPBearerTokens(in profile: inout Profile) {
        for i in profile.mcpServers.indices {
            guard profile.mcpServers[i].enabled,
                  profile.mcpServers[i].transport == .http,
                  var oauth = profile.mcpServers[i].oauthState else { continue }
            guard !oauth.accessToken.isEmpty else { continue }
            if let exp = oauth.expiresAt, exp.timeIntervalSinceNow < 60,
               oauth.refreshToken != nil {
                // The refresh's result crosses threads through a locked box
                // (it used to be written into a captured `var` the waiter
                // read after a timeout -- a data race). One that lands after
                // the 10 s wait isn't used by this boot, but it has spent the
                // stored refresh token on a rotating server, so it's kept.
                let old = oauth
                let profileID = profile.id, serverID = profile.mcpServers[i].id
                let box = MCPRefreshBox()
                let sem = DispatchSemaphore(value: 0)
                Task.detached { [weak self] in
                    let refreshed = try? await MCPOAuthBroker.refresh(state: old)
                    let late = box.deliver(refreshed)
                    sem.signal()
                    if late, let refreshed {
                        await self?.keepRefreshedMCPOAuth(refreshed, from: old,
                                                          serverID: serverID, profileID: profileID)
                    }
                }
                _ = sem.wait(timeout: .now() + 10)
                if let refreshed = box.collect() {   // nil: failed or still running: keep the stale token
                    oauth = refreshed
                    profile.mcpServers[i].oauthState = refreshed
                    keepRefreshedMCPOAuth(refreshed, from: old, serverID: serverID, profileID: profileID)
                }
            }
            profile.mcpServers[i].bearerToken = oauth.accessToken
        }
    }

    /// A refreshed MCP OAuth state kept: in the saved workspace (only that
    /// server's state, re-read from disk -- `persistRefreshedMCPOAuth`) and
    /// in the in-memory copies a later save writes back whole (`profiles`,
    /// the running session), each only while it still holds the state the
    /// refresh started from.
    private func keepRefreshedMCPOAuth(_ refreshed: MCPOAuthState, from old: MCPOAuthState,
                                       serverID: UUID, profileID: Profile.ID) {
        do {
            try store.persistRefreshedMCPOAuth(refreshed, from: old, serverID: serverID, profileID: profileID)
        } catch {
            NSLog("[bromure-ac] MCP OAuth: couldn't save the refreshed token: \(error)")
        }
        if let p = profiles.firstIndex(where: { $0.id == profileID }) {
            var copy = profiles[p]
            if ProfileStore.mergeRefreshedMCPOAuth(refreshed, from: old, serverID: serverID, into: &copy) {
                profiles[p] = copy
            }
        }
        if var copy = runningSessions[profileID]?.profile,
           ProfileStore.mergeRefreshedMCPOAuth(refreshed, from: old, serverID: serverID, into: &copy) {
            runningSessions[profileID]?.profile = copy
        }
    }
}

// MARK: - Sign-in health (Settings › Models, /state)

extension ModelProvider {
    /// The subscription-store key (`/state.subscriptions.<key>`), or nil for
    /// providers without a host-kept sign-in.
    var subscriptionKey: String? {
        switch self {
        case .anthropic: return "claude"
        case .openai:    return "codex"
        case .xai:       return "grok"
        case .moonshot:  return "kimi"
        case .nous:      return "hermes"
        case .zai, .bedrock, .openrouter, .custom, .meta: return nil
        }
    }
}

extension RemoteHostController.SubscriptionState {
    /// The remote host's view of this sign-in, for Settings › Models.
    var loginHealth: SubscriptionLoginHealth {
        SubscriptionLoginHealth(lastRefreshedAt: lastRefreshedAt, accessExpiresAt: accessExpiresAt,
                                reauthRequiredAt: reauthRequiredAt, storeUnreadable: storeUnreadable)
    }
}

extension ACAppDelegate {
    /// This Mac's view of the sign-in `profileID` reads for `provider`.
    @MainActor func localSubscriptionHealth(_ provider: ModelProvider, profileID: UUID?) -> SubscriptionLoginHealth? {
        guard let e = mitmEngine else { return nil }
        switch provider {
        case .anthropic: return e.claudeSubscriptionStore.health(for: profileID)
        case .openai:    return e.codexSubscriptionStore.health(for: profileID)
        case .xai:       return e.grokSubscriptionStore.health(for: profileID)
        case .moonshot:  return e.kimiSubscriptionStore.health(for: profileID)
        case .nous:      return e.nousSubscriptionStore.health(for: profileID)
        case .zai, .bedrock, .openrouter, .custom, .meta: return nil
        }
    }
}
