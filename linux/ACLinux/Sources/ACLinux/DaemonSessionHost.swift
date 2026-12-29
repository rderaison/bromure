import Foundation
import CACLinuxShims
import NIOConcurrencyHelpers

/// What the shared agent-session engine asks of its host (macOS: the app
/// delegate), done the daemon's way: a workspace is a VM record, its shell
/// is GuestShell. Shaped after ACAppDelegate's members; the AgentSessionHost
/// conformance wraps these once that protocol lands.
extension Daemon {
    /// A command in a workspace's guest failed to run, or ran and failed.
    enum GuestCommandError: Error, CustomStringConvertible, LocalizedError {
        case unavailable(String)
        case failed(exitCode: Int, stderr: String)
        // @port-skip linux-only: guest exec errors
        var description: String {
            switch self {
            case .unavailable(let why): return why
            case .failed(let code, let err): return "exit \(code): \(err.trimmingCharacters(in: .whitespacesAndNewlines))"
            }
        }
        /// The guest's own message, from its start (macOS:
        /// GuestExecError.errorDescription): what reads a refusal off it
        /// (`[Errno 13] …`: FolderUpload.refusedByFilesystem, the web
        /// client's permissionDenied) needs it as the guest said it.
        // @port-skip linux-only: guest exec errors
        var errorDescription: String? {
            switch self {
            case .unavailable(let why): return why
            case .failed(let code, let err):
                let said = err.trimmingCharacters(in: .whitespacesAndNewlines)
                return said.isEmpty ? "Command failed (exit \(code))" : said
            }
        }
    }

    /// `command` in the workspace's guest (bash, as the workspace user); its
    /// stdout. A non-zero exit throws with stderr, as on macOS.
    // partial: GuestShell over Firecracker vsock; attached-machine branch kept
    // @port ACAppDelegate.guestExec(profileID: Profile.ID, command: String, timeout: Int) h=77e3035b58c5a63a @d3ebbda2
    func guestExec(profileID: UUID, command: String, timeout: Int = 30) async throws -> String {
        // An attached machine (Bromure Sidecar) runs it on that machine: the
        // board's worktree lookups and reviews reach its sessions too.
        if let out = try await LinuxMachines.exec(profileID: profileID, command: command, timeout: timeout) {
            return out
        }
        guard let l = live.first(where: { $0.key.caseInsensitiveCompare(profileID.uuidString) == .orderedSame })?.value else {
            throw guestUnavailableError(profileID)
        }
        let r: GuestShell.Result
        do { r = try await l.shell.exec(command, timeout: timeout, wait: .seconds(GuestPriority.wait)) }
        catch GuestShell.ShellError.notReady {
            // Up, but every connection stayed in use: not unreachable.
            guard await l.shell.isReady else { throw GuestShell.ShellError.notReady }
            throw GuestCommandError.unavailable(GuestExecError.busy.errorDescription ?? "busy")
        }
        guard r.exitCode == 0 else { throw GuestCommandError.failed(exitCode: r.exitCode, stderr: r.stderr) }
        return r.stdout
    }

    /// The error for a guest that can't be reached: its VM's actual state
    /// (off / suspended), so the file explorer and a fat client say "The VM
    /// is suspended" instead of a generic "isn't running".
    // @port ACAppDelegate.guestUnavailableError(_: Profile.ID) h=9156eeec09ec726a @d3ebbda2
    func guestUnavailableError(_ profileID: UUID) -> GuestCommandError {
        let error: GuestExecError
        switch registry.find(profileID.uuidString.lowercased())?.state {
        case .suspended?: error = .vmSuspended
        case .stopped?: error = .vmOff
        default: error = .vmNotRunning
        }
        return .unavailable(error.errorDescription ?? "The VM isn't running")
    }

    /// One native file op (`{"file": {...}}`, the file browser's data plane)
    /// in the workspace's guest: agentd's reply as it came. The op failing
    /// in the guest throws with its error, as on macOS.
    // partial: `wake` is the route's (DaemonVMRoutes.guestFileRoute -> startForCopy), not here: only that route sends it
    // @port ACAppDelegate.guestFileOp(profileID: Profile.ID, op: [String:Any], timeout: Int) h=4ab93deed81cdc8c @cafe63b0b
    func guestFileOp(profileID: UUID, op: [String: Any], timeout: Int = 30) async throws -> [String: Any] {
        if let reply = try await LinuxMachines.fileOp(profileID: profileID, op: op, timeout: timeout) { return reply }
        guard let l = live.first(where: { $0.key.caseInsensitiveCompare(profileID.uuidString) == .orderedSame })?.value else {
            if let r = try await offlineFileOp(profileID: profileID, op: op) { return r }
            throw guestUnavailableError(profileID)
        }
        // A copy under way: memory saver must not turn the VM off in it.
        let copy = MemorySaver.Copies.target(op)
        if let copy { LinuxMemorySaver.noteCopy(profileID, copy, done: false) }
        defer { if let copy { LinuxMemorySaver.noteCopy(profileID, copy, done: true) } }
        let o = try await l.shell.request(["file": op, "timeout": timeout], wait: .seconds(10),
                                          deadline: .seconds(timeout + 15))
        if let err = o["error"] as? String {
            throw GuestCommandError.failed(exitCode: o["exit_code"] as? Int ?? 1, stderr: err)
        }
        return o
    }

    /// `list` and `read` for a workspace that is off or suspended, from its home image
    /// and its shared folders (OfflineFiles). A shared folder is judged as
    /// at a start (ShareRules), and opened as one is: never through a link,
    /// and checked by what was opened. nil: another op, a workspace that
    /// isn't either (or is suspended, and the disk wasn't asked for), or no
    /// home image.
    // partial: the VM dir's home.img (no homeModel check); shares judged (ShareRules) and opened without links, as at a start
    // @port ACAppDelegate.offlineFileOp(profileID: Profile.ID, op: [String:Any]) h=0184a9e262dfa6ae @434955294
    private func offlineFileOp(profileID: UUID, op: [String: Any]) async throws -> [String: Any]? {
        guard let rec = registry.find(profileID.uuidString.lowercased()),
              rec.state == .stopped || rec.state == .suspended,
              GuestExecError.answeredOff(op, suspended: rec.state == .suspended), !rec.managed, let profile = existingProfile(for: rec) else { return nil }
        let image = vmDir(rec.id) + "/home.img"
        guard FileManager.default.fileExists(atPath: image) else { return nil }
        let pin = sharePin(rec), names = SessionDisk.sharedFolders(profile.folderPaths).map(\.mountName)
        // One refused refuses the start: then none is read here either.
        let judged = (try? judgedShareFolders(rec)) ?? []
        let shares = names.enumerated().map { i, name in
            OfflineFiles.Share(name: name) {
                guard judged.indices.contains(i) else { return -1 }
                let fd = acl_open_dir_nofollow(judged[i])
                guard fd >= 0 else { return -1 }
                do { try pin(judged[i], fd) } catch { close(fd); return -1 }
                return fd
            }
        }
        do {
            return try await Task.detached(priority: .userInitiated) {
                try OfflineFiles.reply(op, image: image, shares: shares)
            }.value
        } catch {
            throw GuestCommandError.failed(exitCode: 1, stderr: error.localizedDescription)
        }
    }

    /// Boots the workspace's VM if it isn't running (macOS: startProfile,
    /// startProfileQuietly, startProfileRemotely, which differ only in where
    /// a boot's questions are asked; a server has no screen to ask on).
    /// Nil when it's up (or was already), else why not.
    // @port ACAppDelegate.startProfileRemotely(_: Profile.ID) h=b41392c8b01a656d @7dd92fdf
    /// `unattended`: an agent's or automation's start (macOS:
    /// startProfileQuietly, startProfileForAutomation): nothing is asked.
    func startWorkspace(_ id: UUID, unattended: Bool = false) async -> String? {
        guard let rec = registry.find(id.uuidString.lowercased()) else { return "no workspace \(id.uuidString)" }
        if rec.state == .running || live[rec.id] != nil { return nil }
        let r = await start(rec, unattended: unattended)
        return r.status < 300 ? nil : (r.body["error"]?.stringValue ?? "couldn't start (\(r.status))")
    }

    /// The workspace's guest address on the switch, while it runs: what a
    /// client's `forward <ip> <port>` dials.
    // @port-skip linux-only: the daemon's DHCP lease for a workspace
    func guestIP(_ id: UUID) -> String? {
        guard let rec = registry.find(id.uuidString.lowercased()), rec.state == .running else { return nil }
        return sw.dhcp.leasedIP(for: rec.mac)
    }

    /// Codex's login, into a running machine: the stand-in
    /// `~/.codex/auth.json` (its bogus tokens registered with the proxy).
    // @port ACAppDelegate.pushCodexAuth(profileID: UUID) h=b989b5fc6a033b6a @dd7ba30d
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

    /// The stand-in `~/.codex/auth.json` for a workspace's Codex login — the
    /// bogus tokens registered with the proxy — or nil when there's no login.
    // @port ACAppDelegate.codexStandInAuth(for: UUID) h=58363fc1bd492534 @dd7ba30d
    func codexStandInAuth(for profileID: UUID) -> Data? {
        guard let mitm, let real = mitm.codexStore.record(for: profileID) else { return nil }
        guard let standIn = CodexStandIn.mint(real, profileID: profileID) else {
            FileHandle.standardError.write(Data("[codex-sub] seed skipped — stored tokens aren't JWT-shaped\n".utf8))
            return nil
        }
        let bogusAccess = standIn.access, bogusID = standIn.id, bogusRefresh = standIn.refresh
        mitm.codexStore.registerBogusKey(bogusAccess, for: profileID)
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

    /// A launch's token plan, with Claude's subscription mode when a login
    /// is stored: its bogus key registered with the proxy, and with account
    /// features the OAuth stand-in. nil without a proxy (the guest then
    /// runs on whatever it has). The plan only, as macOS's: the swap map is
    /// set once, by the kubeconfig step (installKube) -- fresh at launch,
    /// merged on a live refresh, so a token the map already holds (an exec
    /// plugin's) is never dropped first.
    // @port ACAppDelegate.sessionTokenPlan(for: Profile, salt: Data) h=71b1ca7b397c2cf6 @dd7ba30d
    func sessionTokenPlan(for profile: Profile) -> SessionTokenPlan? {
        mitm.map { Self.makeSessionTokenPlan(for: profile, mitm: $0) }
    }

    // @port-skip linux-only: sessionTokenPlan's body over a given proxy (the refresh path's, testable)
    static func makeSessionTokenPlan(for profile: Profile, mitm: MitmProxy) -> SessionTokenPlan {
        let available = mitm.claudeStore.hasCredential(for: profile.id)
        var plan = profile.makeTokenPlan(salt: mitm.fakeTokenSalt, claudeSubscriptionAvailable: available)
        if let bogus = plan.claudeSubscriptionBogusKey {
            mitm.claudeStore.registerBogusKey(bogus, for: profile.id)
            if ClaudeStandIn.isEnabled {
                plan.claudeOAuthStandIn = ClaudeStandIn.credentialsJSON(ClaudeStandIn.mint(profileID: profile.id))
            }
        }
        return plan
    }

    /// Codex subscription mode: the stand-in `~/.codex/auth.json` in the
    /// home seed's `files/` (agentd copies it into the ext4 home). No-op
    /// unless the workspace runs Codex on a subscription with a stored login.
    // @port ACAppDelegate.seedCodexAuthFile(for: Profile, homeRoot: URL?) h=803c67f8b98a1ef5 @dd7ba30d
    func seedCodexAuthFile(for profile: Profile, homeRoot: URL) {
        guard profile.allToolSpecs.contains(where: { $0.tool == .codex && $0.authMode == .subscription }),
              let data = codexStandInAuth(for: profile.id) else { return }
        let dir = homeRoot.appendingPathComponent(".codex", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("auth.json")
        try? data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o600)], ofItemAtPath: url.path)
    }

    /// Grok subscription mode: the stand-in `~/.grok/auth.json` in the home
    /// seed's `files/` (SubscriptionStandInFiles.seedGrok). No-op unless the
    /// workspace runs Grok on a subscription with a stored login.
    // @port ACAppDelegate.seedGrokAuthFile(for: Profile, homeRoot: URL?) h=75fb1b3064604e02 @645bad15
    func seedGrokAuthFile(for profile: Profile, homeRoot: URL) {
        guard let mitm, profile.allToolSpecs.contains(where: { $0.tool == .grok && $0.authMode == .subscription }),
              mitm.grokStore.record(for: profile.id) != nil else { return }
        SubscriptionStandInFiles.seedGrok(store: mitm.grokStore, profileID: profile.id, homeRoot: homeRoot)
    }

    /// Kimi subscription mode: the stand-in credentials (and the managed
    /// config.toml, if captured) in the home seed's `files/`
    /// (SubscriptionStandInFiles.seedKimi).
    // @port ACAppDelegate.seedKimiAuthFile(for: Profile, homeRoot: URL?) h=3793d09178fcc611 @645bad15
    func seedKimiAuthFile(for profile: Profile, homeRoot: URL) {
        guard let mitm, profile.allToolSpecs.contains(where: { $0.tool == .kimi && $0.authMode == .subscription }),
              mitm.kimiStore.record(for: profile.id) != nil else { return }
        SubscriptionStandInFiles.seedKimi(store: mitm.kimiStore, profileID: profile.id, homeRoot: homeRoot)
    }

    /// Hermes on its Nous Portal sign-in: the stand-in login as the sidecar
    /// (`Profile.hermesNousSidecar`) the managed .bashrc merges into
    /// ~/.hermes/auth.json, in the home seed's `files/`. Off Nous (or signed
    /// out): nothing (the seed's manifest deletes an old one in the guest).
    // @port ACAppDelegate.seedNousAuthFile(for: Profile, homeRoot: URL?) h=16c3babce57e2c69 @d7bd69f51
    // partial: the seed's files/ only (the Linux home is the ext4 image, never a live host-mounted home)
    func seedNousAuthFile(for profile: Profile, homeRoot: URL) {
        guard let mitm, SessionDisk.hermesUsesNous(profile),
              let real = mitm.nousStore.record(for: profile.id) else { return }
        let fresh = NousStandIn.authFile(existing: nil, record: real, profileID: profile.id)
        guard let nous = (fresh["providers"] as? [String: Any])?["nous"] as? [String: Any],
              let access = nous["access_token"] as? String,
              let data = try? JSONSerialization.data(withJSONObject: nous, options: [.prettyPrinted, .sortedKeys])
        else { return }
        mitm.nousStore.registerBogusKey(access, for: profile.id)
        let dir = homeRoot.appendingPathComponent(".hermes", isDirectory: true)
        let sidecar = homeRoot.appendingPathComponent(Profile.hermesNousSidecar)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o700)], ofItemAtPath: dir.path)
        try? data.write(to: sidecar, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o600)], ofItemAtPath: sidecar.path)
    }

    /// A Kimi subscription workspace whose record carries no managed config:
    /// the seed would leave the guest without a `default_model`.
    // @port ACAppDelegate.kimiNeedsProvisioning(_: Profile) h=7c098e19f617b8fc @9ece43f6
    // partial: calls KimiProvisioner.isProvisioned directly
    // @port ACAppDelegate.static kimiConfigIsProvisioned(_: String) h=0de015f9727331fe @6c6cd9cf
    func kimiNeedsProvisioning(_ profile: Profile) -> Bool {
        guard let mitm, profile.allToolSpecs.contains(where: { $0.tool == .kimi && $0.authMode == .subscription }),
              let real = mitm.kimiStore.record(for: profile.id) else { return false }
        return !KimiProvisioner.isProvisioned(real.configTOML)
    }

    /// Tests: provisioning instead of the network (/models with the real token).
    static let kimiProvisionForTesting = NIOLockedValueBox<(@Sendable (UUID) async -> Void)?>(nil)

    /// Before a launch's seed: a Kimi record without its managed config is
    /// provisioned from /models with the real credential (a second or two,
    /// once per credential; the result is stored on the record), as macOS's
    /// launch does before it boots. A failure is logged and the guest boots
    /// without a default model, to be retried on the next boot. An e2e
    /// daemon skips it.
    // partial: provisions at launch only, not eagerly at startup or on store change (first launch after a Kimi sign-in waits ~1-2 s)
    // @port ACAppDelegate.provisionKimiRecordsIfNeeded() h=44f99da9802aafd6 @d3ebbda2
    func provisionKimiIfNeeded(_ profile: Profile) async {
        guard kimiNeedsProvisioning(profile), let mitm else { return }
        if let hook = Self.kimiProvisionForTesting.withLockedValue({ $0 }) { return await hook(profile.id) }
        // An e2e daemon reaches no real host (the provisioner's /models call
        // isn't the proxy's, which refuses them).
        guard !mitm.refusesRealUpstreams else {
            FileHandle.standardError.write(Data("bromure-ac daemon: '\(profile.name)': e2e: Kimi provisioning skipped (no real hosts)\n".utf8))
            return
        }
        await mitm.kimiProvisioner.ensureProvisioned(for: profile.id)
    }

    /// Pull `chatgpt_account_id` out of a Codex id-token JWT (best effort).
    // @port ACAppDelegate.static codexAccountID(fromIDToken: String) h=feb12e2521f81dfb @dd7ba30d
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

    /// Claude with account features, into a running machine: its OAuth
    /// stand-in (`~/.claude/.credentials.json`), which the proxy swaps for
    /// the host's live token.
    // @port ACAppDelegate.pushClaudeStandIn(profileID: UUID) h=dc39248e17ca452c @5f46a841
    func pushClaudeStandIn(profileID: UUID) async -> Bool {
        guard ClaudeStandIn.isEnabled, mitm?.claudeStore.hasCredential(for: profileID) == true else { return false }
        let b64 = ClaudeStandIn.credentialsJSON(ClaudeStandIn.mint(profileID: profileID)).base64EncodedString()
        let out = try? await guestExec(
            profileID: profileID,
            command: "mkdir -p ~/.claude && chmod 700 ~/.claude && umask 077 && echo \(b64) | base64 -d > ~/.claude/.credentials.json.tmp "
                + "&& mv -f ~/.claude/.credentials.json.tmp ~/.claude/.credentials.json && echo ok",
            timeout: 15)
        return out?.contains("ok") == true
    }
}
