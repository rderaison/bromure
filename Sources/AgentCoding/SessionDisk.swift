import AppKit
import Foundation
import SandboxEngine

/// Manages a profile's persistent disk and the per-launch metadata share.
///
/// The disk is a CoW clone of the base image — first-launch creates it via
/// APFS clonefile (instant, no copy). Subsequent launches reuse the
/// clone, which keeps any modifications the user (or claude) made.
///
/// The metadata share is a small temp directory recreated each launch.
/// It carries the API key (api_key.env), the profile's SSH keys, and an
/// init script the guest sources on login.
public final class SessionDisk {
    /// Claude Code 2.1.322+: lets bypass mode run dangerous rm commands
    /// without a prompt. Exported from api_key.env (the process env every
    /// guest launch sources; Claude Code won't take it from settings.json).
    static let claudeYoloEnv = "CLAUDE_CODE_EVEN_MORE_DANGEROUSLY_SKIP_PERMISSIONS"
    /// Claude Code 2.1.281+: `0` keeps auto mode's classifier checks in
    /// Claude Code (its own requests) instead of asking the API to run them
    /// server-side, and the request carries no `safeguards` field
    /// (code.claude.com/docs/en/auto-mode-classifier-billing).
    static let claudeAutoModeServerEnv = "CLAUDE_CODE_AUTO_MODE_SERVER"
    /// This session has had a Mac folder shared in (writable): set once
    /// seen, so a live refresh that drops the folders (a change that needs a
    /// restart -- the share stays mounted until then) doesn't bring back
    /// `claudeYoloEnv` over it.
    private var hadHostShares = false
    /// Whether api_key.env exports `claudeYoloEnv`: only while nothing of
    /// the Mac's is writable from the guest. A shared folder is the user's
    /// real files, mounted read-write at ~/<name>: a dangerous rm there
    /// isn't undone by discarding the VM, so Claude Code's last check stays
    /// (Finding "Dangerous rm bypass can delete writable host shared
    /// folders").
    var exportsClaudeYoloEnv: Bool {
        if !sharedFolders.isEmpty { hadHostShares = true }
        return !hadHostShares
    }
    /// The profile this session was launched with. Mutable so a live
    /// refresh (env-var / credential / guardrail edit on a running
    /// session) can swap in the edited profile and re-emit the meta
    /// share without a reboot. The `id` never changes, so all
    /// path/MAC derivations stay stable across a refresh.
    public private(set) var profile: Profile
    private let store: ProfileStore
    private let baseDiskURL: URL
    private let fm = FileManager.default

    /// The fake↔real token plan for this session. Populated by the
    /// caller before `prepareMetadataShare()` so the meta share carries
    /// fakes (not the real values). nil = no MITM rewriting (used by
    /// the smoke-test path that bypasses the engine).
    public var tokenPlan: SessionTokenPlan?

    /// CA + bridge resources to drop into the meta share. Populated by
    /// the caller alongside `tokenPlan`. nil = MITM not configured for
    /// this session.
    public var mitmAssets: MitmSessionAssets?

    /// True only for a "Register with …" throwaway VM. Emits
    /// `BROMURE_AC_REGISTER=1` into the guest env so `.bashrc` auto-launches the
    /// agent (to start its OAuth login). Normal sessions leave this false and
    /// land at a plain shell.
    public var registrationMode = false

    /// Worktree branches ("wt/<slug>") of the host's automation runs, staged
    /// as retired-worktrees.txt: the guest drops them from its boot-restore
    /// registry instead of reopening a tab (and a session) for each old run.
    public var retiredWorktreeBranches: [String] = []
    /// Extra NO_PROXY entries for proxy.env — the VM subnet and the node
    /// addresses of the Kubernetes clusters this workspace may use. kubectl
    /// honours HTTPS_PROXY, and the host MITM can't dial into the VM LAN, so
    /// those destinations must bypass the cooperative proxy.
    public var extraNoProxy: [String] = []
    /// Plain-HTTP registries ("<ip>:<port>") this workspace may push to —
    /// the bromure registries its access lists allow. Staged as
    /// docker-registries.txt for the guest agent's dockerd config; the first
    /// one is also exported as BROMURE_REGISTRY for agents and scripts.
    public var extraInsecureRegistries: [String] = []

    public struct MitmSessionAssets: Sendable {
        public let caCertificatePEM: String
        public let bridgeScriptURL: URL
        /// AWS `credential_process` helper. Referenced from the
        /// per-profile ~/.aws/config; pulls JSON creds on demand from
        /// the bridge's Unix socket.
        public let awsCredsHelperURL: URL?
        /// Claude subscription-token agent. Reads/writes
        /// ~/.claude/.credentials.json under host instruction over
        /// vsock 8446. nil = managed-mode subscription swap not
        /// available (e.g., no AC bundle / older base image).
        public let claudeTokenAgentURL: URL?
        /// Codex subscription-token agent. Same delivery pattern as
        /// `claudeTokenAgentURL`, talks vsock 8447, edits
        /// ~/.codex/auth.json.
        public let codexTokenAgentURL: URL?
        /// Shell-exec agent. Vsock 5800. Always shipped now; powers
        /// `bromure-ac exec` and the control socket's /vms/{id}/exec route.
        /// The exec surface is gated host-side by the owner-only control socket.
        public let shellAgentURL: URL?
        /// Loopback-callback relay. Vsock 5010 (guest listens, host
        /// connects). Lets the host reach a 127.0.0.1:<port> listener the
        /// guest opened — used to deliver OAuth redirect callbacks (grok-cli,
        /// gh, gcloud, …) back into the in-VM CLI. nil = no AC bundle.
        public let loopbackRelayAgentURL: URL?
        /// The consolidated guest daemon (bromure-agentd.py). Staged every
        /// session prep; the running daemon watches this file's hash and
        /// exits for systemd to respawn the new version (hot upgrade).
        public let agentdURL: URL?
        public init(caCertificatePEM: String,
                    bridgeScriptURL: URL,
                    awsCredsHelperURL: URL? = nil,
                    claudeTokenAgentURL: URL? = nil,
                    codexTokenAgentURL: URL? = nil,
                    shellAgentURL: URL? = nil,
                    loopbackRelayAgentURL: URL? = nil,
                    agentdURL: URL? = nil) {
            self.caCertificatePEM = caCertificatePEM
            self.bridgeScriptURL = bridgeScriptURL
            self.awsCredsHelperURL = awsCredsHelperURL
            self.claudeTokenAgentURL = claudeTokenAgentURL
            self.codexTokenAgentURL = codexTokenAgentURL
            self.shellAgentURL = shellAgentURL
            self.loopbackRelayAgentURL = loopbackRelayAgentURL
            self.agentdURL = agentdURL
        }
    }

    public init(profile: Profile, store: ProfileStore, baseDiskURL: URL) {
        self.profile = profile
        self.store = store
        self.baseDiskURL = baseDiskURL
    }

    public var diskURL: URL { store.diskURL(for: profile) }

    /// Persistent host-side /home/ubuntu mirror, shared into the guest.
    public var homeDirectory: URL { store.homeDirectory(for: profile) }

    // MARK: - Home storage model

    /// How this boot provides /home/ubuntu.
    public enum HomeAttachMode: String {
        /// Legacy: virtiofs share of the host home dir (pre-upgrade profiles).
        case virtiofs
        /// Sparse ext4 image as a second virtio-blk device; the virtiofs
        /// `bromure-home` tag carries only the tiny bootstrap home.
        case ext4
        /// One-time upgrade boot: BOTH the old virtiofs home and a blank
        /// image are attached; the guest agent copies across, then mounts
        /// the image over /home/ubuntu for the rest of the session.
        case migrate
    }

    /// Set by the launcher when the user accepted the storage upgrade
    /// for this boot. Cleared implicitly on the next launch (the profile
    /// is stamped `.ext4` once the guest reports the copy done).
    public var migrateHomeThisBoot = false

    public var homeAttachMode: HomeAttachMode {
        if migrateHomeThisBoot { return .migrate }
        return profile.homeModel == .ext4 ? .ext4 : .virtiofs
    }

    public var homeImageURL: URL { store.homeImageURL(for: profile) }
    public var bootstrapHomeDirectory: URL { store.bootstrapHomeDirectory(for: profile) }

    /// Write (or refresh) the bootstrap home dir shared as `bromure-home`
    /// on ext4-model boots. See ProfileStore.prepareBootstrapHomeDirectory.
    public func prepareBootstrapHomeDirectory() throws {
        try store.prepareBootstrapHomeDirectory(for: profile)
    }

    /// Apparent (guest-visible) size of a freshly-created home image, GiB:
    /// `vm.homeImageGB` when set, else scaled to `freeBytes` (the free space
    /// on the volume the workspaces live on; nil = unknown, the full default).
    /// The host file is sparse, so this costs nothing up front -- but it is
    /// how far the guest can fill the host's disk; growing it later is an
    /// online truncate + resize2fs, shrinking is not supported.
    /// Override: defaults write io.bromure.agentic-coding vm.homeImageGB -int 128
    public static func resolvedHomeImageGB(freeBytes: UInt64? = nil) -> Int {
        min(1024, max(8, homeImageOverrideGB ?? scaledHomeImageGB(freeBytes: freeBytes)))
    }

    /// The size a new home gets on THIS Mac (its `vm.homeImageGB`, else its
    /// free space where the workspaces live): what a workspace with no size of
    /// its own is created with here. A workspace on another Mac is sized by
    /// that Mac — its editor shows the server's (`GET /storage/defaults`).
    public static func newHomeDefaultGB() -> Int {
        resolvedHomeImageGB(freeBytes: freeBytes(near: ProfileStore().profilesDirectory))
    }

    /// `vm.homeImageGB`, when the user set it.
    static var homeImageOverrideGB: Int? {
        UserDefaults.standard.object(forKey: "vm.homeImageGB") as? Int
    }

    /// A new home's size for the free space it will draw on:
    ///   < 64 GB free  →  8 GB
    ///   < 128 GB free → 12 GB
    ///   otherwise     → 16 GB (`defaultHomeImageGB`)
    /// 8 GB is the floor (`ProfileEditorView.minHomeGB`): the agents' CLIs, a
    /// toolchain and one project's dependencies already take several.
    public static func scaledHomeImageGB(freeBytes: UInt64?) -> Int {
        guard let freeBytes else { return defaultHomeImageGB }
        let gb = freeBytes >> 30
        if gb < 64 { return 8 }
        if gb < 128 { return 12 }
        return defaultHomeImageGB
    }

    /// Free space where `url` is, or at its nearest existing parent (a new
    /// workspace's directory doesn't exist yet).
    static func freeBytes(near url: URL) -> UInt64? {
        var dir = url
        while !FileManager.default.fileExists(atPath: dir.path), dir.pathComponents.count > 1 {
            dir = dir.deletingLastPathComponent()
        }
        return EphemeralDisk.freeBytes(at: dir.path)
    }

    /// The largest a new home gets, GiB, unless `vm.homeImageGB` says otherwise.
    public static let defaultHomeImageGB = 16
    /// A legacy (virtiofs) home is copied into a fresh image on its next
    /// boot, and that home can hold far more than a new one starts with: a
    /// workspace with no size of its own migrates into the size the image
    /// default had before it dropped to 16 GB (a copy that doesn't fit fails
    /// and retries every boot).
    public static let migrationHomeImageGB = 64

    /// Create the sparse home image if missing. ftruncate on APFS makes an
    /// all-holes file — apparent size fixed, allocated size ~0. The guest
    /// agent detects the blank device and mkfs.ext4's it on first boot.
    public func ensureHomeImageExists() throws {
        guard !fm.fileExists(atPath: homeImageURL.path) else { return }
        try fm.createDirectory(at: homeImageURL.deletingLastPathComponent(),
                               withIntermediateDirectories: true)
        try EphemeralDisk.checkDiskSpace(at: homeImageURL.deletingLastPathComponent().path)
        guard fm.createFile(atPath: homeImageURL.path, contents: nil),
              let handle = FileHandle(forWritingAtPath: homeImageURL.path) else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { try? handle.close() }
        try handle.truncate(atOffset: homeImageTargetBytes)
        ProfileStore.homeImageChanged(profile.id)
    }

    /// The home image's guest-visible size: the workspace's own setting,
    /// else the app-wide default for the free space where it lives (at least
    /// `migrationHomeImageGB` for a legacy home's migration).
    public var homeImageTargetBytes: UInt64 {
        let free = Self.freeBytes(near: homeImageURL.deletingLastPathComponent())
        let gb = profile.homeImageGB.map { min(1024, max(8, $0)) }
            ?? (migrateHomeThisBoot ? max(Self.migrationHomeImageGB, Self.resolvedHomeImageGB(freeBytes: free))
                                    : Self.resolvedHomeImageGB(freeBytes: free))
        return UInt64(gb) * 1024 * 1024 * 1024
    }

    /// Whether an existing home follows `homeImageTargetBytes` up: a size of
    /// its own, or a migration. Not the app-wide default, free-space scaled or
    /// `vm.homeImageGB` (which the manual says sizes new homes only): a home
    /// made 8 GB on a full disk would otherwise grow at whichever cold boot
    /// found more room, and a grow drops the home's checkpoints.
    var homeGrowsToTarget: Bool {
        profile.homeImageGB != nil || migrateHomeThisBoot
    }

    /// Grow an existing home image to its target size (never shrinks). The
    /// file stays sparse; the guest agent runs resize2fs after mounting.
    /// Cold boots only: a saved state was taken against the old geometry.
    /// Returns what it did, for the log — a grow that doesn't happen must
    /// say why (a cold boot once left a 128 GB setting at 64 GB, silently).
    @discardableResult
    public func growHomeImageIfNeeded() throws -> String {
        let gib = { (b: UInt64) in "\(b >> 30) GiB" }
        let target = homeImageTargetBytes
        guard let attrs = try? fm.attributesOfItem(atPath: homeImageURL.path),
              let size = (attrs[.size] as? NSNumber)?.uint64Value else {
            return "home image unreadable at \(homeImageURL.path) — not grown (target \(gib(target)))"
        }
        guard size < target else {
            return "home image \(gib(size)) (setting \(profile.homeImageGB.map { "\($0) GB" } ?? "default"), target \(gib(target))) — nothing to grow"
        }
        guard homeGrowsToTarget else {
            return "home image \(gib(size)) (default size, kept: the default only sizes a new home) — nothing to grow"
        }
        try EphemeralDisk.checkDiskSpace(at: homeImageURL.deletingLastPathComponent().path)
        guard let handle = FileHandle(forWritingAtPath: homeImageURL.path) else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { try? handle.close() }
        try handle.truncate(atOffset: target)
        ProfileStore.homeImageChanged(profile.id)
        // The checkpoints of the smaller home go, once it has grown: one from
        // before is the old home (rewinding to it undoes the resize), and on a
        // server whose 128 GB home had grown over time, its full set is what
        // stalled APFS. Not when the size is saved: the grow waits for a cold
        // boot (a saved state defers it, the size can be set back), and until
        // it happens they're the only rollback points. The delete is marked
        // before this returns, so no revert reads one meanwhile. Off the main
        // thread.
        let stale = ProfileStore.checkpointFiles(in: [store.homeCheckpointsDirectory(for: profile)])
        if !stale.isEmpty {
            ProfileStore.purgeCheckpointsInBackground(stale, of: profile.id, name: profile.name,
                                                      why: "home grown to \(gib(target))")
        }
        let now = ((try? fm.attributesOfItem(atPath: homeImageURL.path))?[.size] as? NSNumber)?.uint64Value ?? 0
        return "home image grown \(gib(size)) → \(gib(now)) (target \(gib(target)))"
    }

    /// Saved-state file path for VM suspend/restore. Lives in the profile
    /// directory so it survives across app launches. The matching
    /// configuration is reconstructed deterministically from the
    /// per-profile MAC + machine identifier files, so no sidecar JSON
    /// is needed.
    public var savedStateURL: URL {
        store.profileDirectory(for: profile).appendingPathComponent("vm.state", isDirectory: false)
    }
    public var hasSavedState: Bool {
        fm.fileExists(atPath: savedStateURL.path)
    }

    /// Marker file written when the proxy detected an outbound
    /// credential leak from this profile's VM and the user picked
    /// either "Shut Down" or "Save for Investigation". The next
    /// launch refuses to boot until the user confirms a wipe — the
    /// disk + home are presumed contaminated; only the profile's
    /// declared tokens / config (which live in profile.json, NOT
    /// here) are kept.
    /// What the sidebar offers on a workspace marked compromised.
    public enum CompromiseRemedy: String, Sendable {
        /// Wipe its disk, home and saved state now (as "Wipe and Launch"
        /// would), without booting it.
        case wipe
        /// A false alarm: drop the mark, keep everything.
        case clear
    }

    public var compromisedFlagURL: URL {
        store.profileDirectory(for: profile).appendingPathComponent("compromised.flag")
    }
    public var isCompromised: Bool {
        fm.fileExists(atPath: compromisedFlagURL.path)
    }
    public func markCompromised() {
        let dir = compromisedFlagURL.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try? Data().write(to: compromisedFlagURL, options: .atomic)
        try? fm.removeItem(at: compromiseResolutionURL)
    }
    public func clearCompromised() {
        try? fm.removeItem(at: compromisedFlagURL)
    }

    /// How the latest mark went away: a wipe, or a clear as a false alarm.
    /// A wipe or a clear confirmed while the other one ran finds the mark
    /// gone, and this tells it whether the disk was erased. nil: never
    /// marked, or the mark predates the record.
    public var compromiseResolutionURL: URL {
        store.profileDirectory(for: profile).appendingPathComponent("compromise.resolved")
    }
    public var lastCompromiseResolution: CompromiseRemedy? {
        (try? String(contentsOf: compromiseResolutionURL, encoding: .utf8)).flatMap(CompromiseRemedy.init(rawValue:))
    }
    private func recordCompromiseResolution(_ how: CompromiseRemedy) {
        try? Data(how.rawValue.utf8).write(to: compromiseResolutionURL, options: .atomic)
    }

    /// "Clear Compromised Mark…": a false alarm, the disk is kept.
    public func clearCompromisedAsFalseAlarm() {
        clearCompromised()
        recordCompromiseResolution(.clear)
    }

    /// Static lookup used by the picker to badge profiles whose
    /// per-profile dir holds a compromised flag — saves the picker
    /// from having to construct a SessionDisk just to read one bit.
    public static func isCompromised(profile: Profile, store: ProfileStore) -> Bool {
        FileManager.default.fileExists(atPath: compromiseMarkURL(profile: profile, store: store).path)
    }

    public static func compromiseMarkURL(profile: Profile, store: ProfileStore) -> URL {
        store.profileDirectory(for: profile).appendingPathComponent("compromised.flag", isDirectory: false)
    }

    /// Wipe everything that could carry contamination from a
    /// compromised session: the system disk, the persistent home,
    /// the saved RAM snapshot, the tab state, the per-launch meta
    /// share + outbox. Profile config (profile.json, MAC binding,
    /// machine-identifier) is intentionally left alone — the user
    /// keeps their tokens and ssh material so they can immediately
    /// re-launch a fresh VM after the wipe.
    ///
    /// Shared folders (the user's project dirs) are NOT touched —
    /// they live outside Bromure's storage and may legitimately
    /// hold the user's source. The caller surfaces a warning about
    /// this in the wipe-confirmation alert.
    ///
    /// The boot checkpoints (disk and home) go too: they are copies of the
    /// same images, and Rewind would put them back once the mark is gone.
    /// The mark is cleared only when everything is gone; anything left
    /// throws, and the workspace stays marked.
    public func wipeForCompromise() throws {
        let dir = store.profileDirectory(for: profile)
        let contaminated = [
            diskURL, homeDirectory,
            // ext4-model home + its bootstrap dir + any pre-migration backup
            // are all just as contaminated as the virtiofs home was.
            homeImageURL, bootstrapHomeDirectory, store.homeBackupDirectory(for: profile),
            // Rollback images of both (checkpoints/ holds home/).
            store.checkpointsDirectory(for: profile),
            // The saved RAM image + its fingerprint, and the EFI variable
            // store the guest could write (the next boot copies the base's).
            savedStateURL, savedStateURL.appendingPathExtension("json"), efiVarsURL,
            dir.appendingPathComponent("tabs.json"),
            dir.appendingPathComponent("meta-share"),
            dir.appendingPathComponent("outbox"),
        ]
        let hadHomeImage = fm.fileExists(atPath: homeImageURL.path)
        for url in contaminated { try? fm.removeItem(at: url) }
        if hadHomeImage { ProfileStore.homeImageChanged(profile.id) }
        let left = contaminated.filter { fm.fileExists(atPath: $0.path) }
        guard left.isEmpty else { throw WipeIncomplete(left: left) }
        clearCompromised()
        recordCompromiseResolution(.wipe)
    }

    /// A compromise wipe that couldn't erase everything: still marked.
    public struct WipeIncomplete: Error, Equatable {
        public let left: [URL]
    }

    /// Per-tab snapshot persisted alongside `vm.state` so the host
    /// can rebuild its tab bar with the same UUIDs the in-VM kittys
    /// were started under (`--class bromure-<UUID>`). Without this,
    /// every restore spawned a brand-new kitty even though the
    /// resumed snapshot already had the originals running.
    public struct TabSnapshot: Codable {
        public let id: UUID
        public var label: String
    }

    public struct TabsState: Codable {
        public var tabs: [TabSnapshot]
        public var activeIndex: Int
    }

    public var tabsURL: URL {
        store.profileDirectory(for: profile).appendingPathComponent("tabs.json")
    }

    /// Snapshot the host's tab model alongside `vm.state` so restore
    /// can rebuild it. No-ops on encode failures — losing the tab
    /// snapshot just means restore falls back to spawning a fresh
    /// first tab, which is the old behaviour.
    public func saveTabs(_ state: TabsState) {
        guard let data = try? JSONEncoder().encode(state) else { return }
        let dir = tabsURL.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: tabsURL, options: .atomic)
    }

    /// Read the saved tabs file, or nil if missing / unreadable.
    /// Callers should only consume this when `hasSavedState` is true —
    /// a tabs.json without a matching vm.state is stale (the kittys
    /// it references don't exist on a fresh boot).
    public func loadTabs() -> TabsState? {
        guard fm.fileExists(atPath: tabsURL.path),
              let data = try? Data(contentsOf: tabsURL),
              let state = try? JSONDecoder().decode(TabsState.self, from: data)
        else { return nil }
        return state
    }

    /// Stable per-profile VZGenericMachineIdentifier persisted on disk.
    /// `VZGenericMachineIdentifier()` returns a fresh random ID on each
    /// call — using that meant every `prepare()` got a different machine
    /// identity, which made `restoreMachineStateFrom` fail with VZ
    /// Code 12 (invalid argument) because the saved RAM expects the
    /// original ID. Generating once + persisting fixes that AND gives
    /// the guest a stable machine-id across launches.
    public var machineIdentifierURL: URL {
        store.profileDirectory(for: profile)
            .appendingPathComponent("machine-identifier.bin")
    }

    /// Load (or mint + persist) the deterministic MAC for this profile.
    /// Backed by `MACBindings` — a single `profile-macs.json` keyed by
    /// profile UUID, so the mapping is inspectable in one place.
    public func persistentMACAddress() -> String {
        MACBindings.shared.macAddress(for: profile.id)
    }

    /// Per-launch directory shared into the guest as the "bromure-meta"
    /// virtiofs tag. Wiped + recreated on each call so old API keys / SSH
    /// keys don't leak across reset cycles.
    public private(set) var metadataDirectory: URL?

    /// Per-launch writable directory shared into the guest as the
    /// "bromure-outbox" virtiofs tag. The guest drops one file per URL it
    /// wants the host to open (e.g. when the user clicks a URL in kitty);
    /// the host polls + relays to NSWorkspace.
    public private(set) var outboxDirectory: URL?
    /// The outbox's folder for URL relay requests (`urls/url-*.txt`).
    public static let outboxURLRelayFolder = "urls"
    /// The outbox's folder for the agents' hooks (agent-status.sh): tab
    /// status (`agent-status-<win>.txt`), tool-call lineage
    /// (`agent-tool-<win>.jsonl`) and its own owed-note marks. The hooks run
    /// inside the OpenShell sandbox when one is on, which may write here
    /// (bromure-sandboxd) and nowhere else in the outbox.
    public static let outboxAgentFolder = "agent"

    /// True if `ensureDiskExists()` had to clonefile() a fresh disk on the
    /// most recent call. Caller uses this to stamp the profile with the
    /// base-image version that was just cloned, for drift detection later.
    public private(set) var didCloneOnLastEnsure: Bool = false

    /// Resolved set of (host folder URL, guest mount basename) pairs for
    /// every folder this profile shares into the VM. Capped at 8 to match
    /// the base image's pre-allocated fstab slots.
    public struct SharedFolder: Sendable {
        public let url: URL
        public let mountName: String  // basename used for ~ubuntu/<name>
    }

    public var sharedFolders: [SharedFolder] { Self.sharedFolders(profile.folderPaths) }

    public static func sharedFolders(_ folderPaths: [String]) -> [SharedFolder] {
        var seen: Set<String> = []
        var result: [SharedFolder] = []
        for path in folderPaths.prefix(8) {
            let url = URL(fileURLWithPath: path)
            var name = url.lastPathComponent
            if name.isEmpty { name = "share" }
            // De-dup basenames so two folders named "src" don't both
            // try to symlink to ~ubuntu/src.
            var unique = name
            var n = 2
            while seen.contains(unique) {
                unique = "\(name)-\(n)"
                n += 1
            }
            seen.insert(unique)
            result.append(SharedFolder(url: url, mountName: unique))
        }
        return result
    }

    // MARK: - EFI variable store

    /// This workspace's own EFI variable store. Every VM used to boot on the
    /// one `efivars.bin` beside the base image, which VZ writes in place;
    /// macOS 27 holds it for the running VM, so a second VM failed with
    /// "Invalid virtual machine configuration. The boot loader is invalid."
    public var efiVarsURL: URL {
        diskURL.deletingLastPathComponent().appendingPathComponent("efivars.bin")
    }

    /// The store this boot uses: the workspace's own, copied from the base
    /// store the first time. A suspended VM with no copy yet resumes on the
    /// shared one it was saved with (a different store is a different
    /// configuration); its next cold boot takes its own.
    public func efiVariableStoreURL(base: URL) throws -> URL {
        if fm.fileExists(atPath: efiVarsURL.path) { return efiVarsURL }
        if hasSavedState { return base }
        try fm.createDirectory(at: efiVarsURL.deletingLastPathComponent(),
                               withIntermediateDirectories: true)
        try fm.copyItem(at: base, to: efiVarsURL)
        return efiVarsURL
    }

    // MARK: - Disk

    /// Create the per-profile disk if it doesn't exist. Uses APFS
    /// clonefile() for an instant zero-cost copy of base.img.
    public func ensureDiskExists() throws {
        if fm.fileExists(atPath: diskURL.path) {
            didCloneOnLastEnsure = false
            return
        }
        try fm.createDirectory(
            at: diskURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        // The clone starts at ~0 bytes (CoW) but grows as the guest writes,
        // so a nearly-full host will wedge the session mid-run. Refuse to
        // launch with a clear message rather than booting into a disk that
        // can't be written to. Throws SandboxError.diskFull, which the
        // session-launch site surfaces via showError().
        try EphemeralDisk.checkDiskSpace(at: diskURL.deletingLastPathComponent().path)
        // clonefile is the APFS CoW primitive. Falls back to copyItem on
        // non-APFS volumes (slow but correct).
        let result = clonefile(baseDiskURL.path, diskURL.path, 0)
        if result != 0 {
            try fm.copyItem(at: baseDiskURL, to: diskURL)
        }
        // A fresh disk from the base: its EFI variables come from the base
        // again too (re-copied on this boot).
        try? fm.removeItem(at: efiVarsURL)
        didCloneOnLastEnsure = true
    }

    // MARK: - Metadata share

    /// Build the metadata share for this launch. Returns the directory
    /// to share via virtiofs (read-only is fine — the guest only reads).
    ///
    /// The path is **stable per-profile** (under the profile dir, not /tmp)
    /// so VZ's saveMachineStateTo / restoreMachineStateFrom configuration
    /// matches across launches when the profile is set to suspend on
    /// close.
    ///
    /// `forRestore` toggles whether stale files are cleared before
    /// rewriting. On fresh boot we clear them so files from older
    /// versions can't leak in; on restore we keep them, since the
    /// resumed guest's already-running processes may reference them.
    ///
    /// Either way the directory itself is preserved — never
    /// removed+recreated. Swapping the inode confuses virtiofs: an
    /// already-running guest (restore) or the just-stopped VM's
    /// still-draining virtiofs daemon (reboot) keeps pointing at the
    /// old node, so host writes silently land where the guest can't
    /// see them — wedging the post-reboot kitty on a black screen.
    /// See `clearContents`.
    /// The guest's cooperative HTTP proxy (bromure-agentd's vm-bridge
    /// listener). 65534: out of the way of anything people run (8080 was
    /// forever colliding with dev servers and containers) and above the
    /// kernel's ephemeral range. 8080 is what daemons before it listened on.
    static let guestProxyPort = 65534
    static let legacyGuestProxyPort = 8080

    /// Which port this boot's guest proxy listens on, recorded when the
    /// machine cold-boots so a snapshot restore — or a live re-stage of the
    /// share — keeps pointing proxy.env at the daemon actually running. A
    /// snapshot from before the record existed ran a daemon on 8080.
    private var guestProxyPortURL: URL {
        store.profileDirectory(for: profile).appendingPathComponent("guest-proxy-port")
    }

    private func guestProxyPort(coldBoot: Bool) -> Int {
        if coldBoot {
            try? String(Self.guestProxyPort).writeIfChanged(to: guestProxyPortURL)
            return Self.guestProxyPort
        }
        if let raw = try? String(contentsOf: guestProxyPortURL, encoding: .utf8),
           let n = Int(raw.trimmingCharacters(in: .whitespacesAndNewlines)), (1...65535).contains(n) {
            return n
        }
        return Self.legacyGuestProxyPort
    }

    @MainActor
    public func prepareMetadataShare(forRestore: Bool = false) throws -> URL {
        let tmp = store.profileDirectory(for: profile)
            .appendingPathComponent("meta-share", isDirectory: true)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        if !forRestore {
            clearContents(of: tmp)
        }
        // The daemon reads the port from here; proxy.env below points at it.
        let proxyPort = guestProxyPort(coldBoot: !forRestore)
        try String(proxyPort).writeIfChanged(to: tmp.appendingPathComponent("proxy_port"))

        // api_key.env — sourced by .bashrc inside the guest. Exports
        // the env var for every enabled tool in token mode. The values
        // are FAKE tokens minted by SessionTokenPlan: the host's MITM
        // engine swaps each fake for the real key on the wire. The VM
        // only ever holds the fake, so the worst case of a guest leak
        // is a useless string.
        var lines: [String] = ["# Generated by Bromure AC; do not edit."]
        var exported: Set<String> = []
        for spec in profile.allToolSpecs {
            guard spec.authMode == .token, let real = spec.apiKey, !real.isEmpty else { continue }
            let value: String
            switch spec.tool {
            case .claude:
                // Through a gateway (OpenRouter): ANTHROPIC_BASE_URL, the
                // stand-in key as a bearer (swapped on the gateway's host), an
                // explicitly EMPTY ANTHROPIC_API_KEY so the two never conflict,
                // and the gateway's model ids pinned per tier.
                if let base = profile.claudeGatewayBaseURL, let host = URL(string: base)?.host {
                    let fake = tokenPlan?.fakeForCloud(host: host) ?? real
                    lines.append("export ANTHROPIC_BASE_URL=\(shellQuote(base))")
                    lines.append("export ANTHROPIC_AUTH_TOKEN=\(shellQuote(fake))")
                    lines.append("export ANTHROPIC_API_KEY=''")
                    exported.insert("ANTHROPIC_API_KEY")
                    let m = profile.claudeGatewayModels
                    if let main = m["medium"] ?? m["large"] ?? m["small"] {
                        let small = m["small"] ?? main
                        lines.append("export ANTHROPIC_MODEL=\(shellQuote(main))")
                        lines.append("export ANTHROPIC_DEFAULT_SONNET_MODEL=\(shellQuote(m["medium"] ?? main))")
                        lines.append("export ANTHROPIC_DEFAULT_OPUS_MODEL=\(shellQuote(m["large"] ?? main))")
                        lines.append("export ANTHROPIC_DEFAULT_HAIKU_MODEL=\(shellQuote(small))")
                        lines.append("export ANTHROPIC_SMALL_FAST_MODEL=\(shellQuote(small))")
                    }
                    continue
                }
                value = tokenPlan?.fakeForAnthropic() ?? real
            case .codex:
                value = tokenPlan?.fakeForOpenAI() ?? real
            case .grok:
                value = tokenPlan?.fakeForXAI() ?? real
            case .kimi:
                value = tokenPlan?.fakeForKimi() ?? real
            case .omp:
                value = tokenPlan?.fakeForOmp() ?? real
            case .hermes:
                // Under a variable of its own: the bashrc `hermes()` wrapper
                // hands it to Hermes as its provider's variable at launch, so
                // a sibling agent's export of that variable (a Claude
                // subscription's ANTHROPIC_API_KEY stand-in, Codex's
                // OPENAI_API_KEY) never becomes Hermes's key, nor Hermes's
                // theirs.
                let fake = tokenPlan?.fakeForHermes() ?? real
                lines.append("export \(Self.hermesKeyVariable)=\(shellQuote(fake))")
                continue
            }
            // omp is provider-agnostic: write the SELECTED provider's env var
            // (ANTHROPIC_API_KEY by default, OPENAI_API_KEY/XAI_API_KEY/… when
            // switched), not the tool's default.
            let envVar = spec.tool.switchesProvider
                ? spec.effectiveOmpProvider.apiKeyEnvVar
                : spec.tool.apiKeyEnvVar
            lines.append("export \(envVar)=\(shellQuote(value))")
            exported.insert(envVar)
        }
        // omp's other providers (Settings → Models): their keys, never over
        // a variable another agent already set (a local Codex's OPENAI_API_KEY
        // is the engine's key, not OpenAI's). A keyless custom server still
        // needs a value for omp's `apiKey:`.
        // Claude's subscription placeholder takes ANTHROPIC_API_KEY below.
        if tokenPlan?.claudeSubscriptionBogusKey != nil, profile.claudeGatewayBaseURL == nil,
           tokenPlan?.claudeOAuthStandIn == nil {
            exported.insert("ANTHROPIC_API_KEY")
        }
        // A key with no stand-in (its base URL names no host the proxy can
        // swap on, e.g. "10.0.0.5:8000/v1" with no scheme) never goes in as
        // itself: the VM gets "none", as for a keyless server.
        for extra in profile.ompExtraProviders where !exported.contains(extra.envVar) {
            let value = extra.apiKey.isEmpty
                ? "none"
                : (extra.host.flatMap { tokenPlan?.fakeForCloud(host: $0) } ?? "none")
            lines.append("export \(extra.envVar)=\(shellQuote(value))")
            exported.insert(extra.envVar)
        }
        // Claude subscription mode: export the bogus ANTHROPIC_API_KEY so Claude
        // Code runs in API-key mode (never doing OAuth in the guest). The proxy
        // swaps it for a live subscription OAuth Bearer token held on the host.
        // Only present when a subscription credential is registered (see
        // makeTokenPlan); otherwise the guest logs in interactively as before.
        // With account features on, Claude signs in with the OAuth stand-in
        // (`~/.claude/.credentials.json`) instead — and an ANTHROPIC_API_KEY
        // in the environment would win over it.
        if let bogus = tokenPlan?.claudeSubscriptionBogusKey, profile.claudeGatewayBaseURL == nil,
           tokenPlan?.claudeOAuthStandIn == nil {
            lines.append("export ANTHROPIC_API_KEY=\(shellQuote(bogus))")
        }
        // Claude on Anthropic itself (API key or subscription): the model(s)
        // chosen in Preferences → Models. Only what was picked is pinned —
        // nothing picked = Claude Code's own default, and an in-session
        // /model still wins.
        if profile.claudeGatewayBaseURL == nil, !profile.bedrockEnabled,
           profile.allToolSpecs.contains(where: {
               $0.tool == .claude && ($0.authMode == .token || $0.authMode == .subscription)
           }) {
            let m = profile.claudeGatewayModels
            if let main = m["medium"] {
                lines.append("export ANTHROPIC_MODEL=\(shellQuote(main))")
            }
            if let large = m["large"] {
                lines.append("export ANTHROPIC_DEFAULT_OPUS_MODEL=\(shellQuote(large))")
            }
            if let small = m["small"] {
                lines.append("export ANTHROPIC_DEFAULT_HAIKU_MODEL=\(shellQuote(small))")
                lines.append("export ANTHROPIC_SMALL_FAST_MODEL=\(shellQuote(small))")
            }
        }
        // Manual tokens defined in the editor's Advanced section.
        // Same trick as above: we inject the fake; the host swaps it
        // for the real value at the proxy.
        if let plan = tokenPlan {
            for (envName, fake) in plan.manualEnvExports {
                lines.append("export \(envName)=\(shellQuote(fake))")
            }
            // HTTPS-database secrets: inject the fake under the user-named
            // env var(s); the host swaps it to the real value on the wire.
            for (envName, fake) in plan.httpDatabaseEnvExports {
                lines.append("export \(envName)=\(shellQuote(fake))")
            }
            // Postgres / MySQL: a connection URL carrying the fake password;
            // the host's database proxy signs in with the real one.
            for (envName, url) in plan.wireDatabaseURLExports {
                lines.append("export \(envName)=\(shellQuote(url))")
            }
            // MCP bearer tokens — Claude Code reads bearerTokenEnvVar
            // from the system environment for HTTP servers, not from
            // the config's env block.
            for entry in plan.mcpBearerFakes where !entry.envVarName.isEmpty {
                lines.append("export \(entry.envVarName)=\(shellQuote(entry.fake))")
            }
        }

        // Claude Code's bypass mode (--dangerously-skip-permissions: unattended
        // runs, a session switched to it) still stops at a dangerous rm: it
        // asks, waits 2 min, then denies, which stalls a run nobody watches.
        // This VM is disposable, so that last check goes too -- unless a Mac
        // folder is shared in, which isn't (`exportsClaudeYoloEnv`). Process
        // env only: Claude Code ignores it from settings.json, and strips it
        // from the commands it runs. No effect in auto mode, the interactive
        // default.
        if exportsClaudeYoloEnv { lines.append("export \(Self.claudeYoloEnv)=1") }
        // PII swapping on: the MITM passes the server-side checks' fields
        // through untouched (they must arrive as sent), so whatever Claude
        // Code put in `safeguards` would reach the API unswapped. Its own
        // classifier requests are ordinary model requests, swapped like the
        // rest -- at the price of billed classifier tokens on an API key.
        if profile.pii.isActive { lines.append("export \(Self.claudeAutoModeServerEnv)=0") }
        lines.append("export BROMURE_AC_TOOL=\(profile.tool.rawValue)")
        lines.append("export BROMURE_AC_AUTH=\(profile.authMode.rawValue)")
        if registrationMode { lines.append("export BROMURE_AC_REGISTER=1") }
        try lines.joined(separator: "\n").appending("\n").writeIfChanged(to: tmp.appendingPathComponent("api_key.env"))

        // MITM assets (if configured): CA cert + bridge script +
        // proxy.env. The xinitrc / bashrc snippets in Profile reach
        // into the meta share to pick these up at boot.
        if let assets = mitmAssets {
            try assets.caCertificatePEM.writeIfChanged(to: tmp.appendingPathComponent("bromure-ca.pem"))
            // Copy bridge.py from the SPM resource bundle into the meta
            // share so the guest sees it under a stable path. We
            // explicitly remove any prior copy first because on
            // restore we no longer wipe the share dir, so a previous
            // launch's file would still be sitting at the destination
            // and `copyItem` errors on a pre-existing target.
            let scriptDest = tmp.appendingPathComponent("bromure-vm-bridge.py")
            try? fm.removeItem(at: scriptDest)
            try fm.copyItem(at: assets.bridgeScriptURL, to: scriptDest)
            try fm.setAttributes(
                [.posixPermissions: NSNumber(value: 0o755)],
                ofItemAtPath: scriptDest.path)

            if let awsURL = assets.awsCredsHelperURL {
                let awsDest = tmp.appendingPathComponent("bromure-aws-creds.py")
                try? fm.removeItem(at: awsDest)
                try fm.copyItem(at: awsURL, to: awsDest)
                try fm.setAttributes(
                    [.posixPermissions: NSNumber(value: 0o755)],
                    ofItemAtPath: awsDest.path)
            }

            if let tokURL = assets.claudeTokenAgentURL {
                let tokDest = tmp.appendingPathComponent("claude-token-agent.py")
                try? fm.removeItem(at: tokDest)
                try fm.copyItem(at: tokURL, to: tokDest)
                try fm.setAttributes(
                    [.posixPermissions: NSNumber(value: 0o755)],
                    ofItemAtPath: tokDest.path)
            }

            if let cxURL = assets.codexTokenAgentURL {
                let cxDest = tmp.appendingPathComponent("codex-token-agent.py")
                try? fm.removeItem(at: cxDest)
                try fm.copyItem(at: cxURL, to: cxDest)
                try fm.setAttributes(
                    [.posixPermissions: NSNumber(value: 0o755)],
                    ofItemAtPath: cxDest.path)
            }

            if let lrURL = assets.loopbackRelayAgentURL {
                let lrDest = tmp.appendingPathComponent("loopback-relay-agent.py")
                try? fm.removeItem(at: lrDest)
                try fm.copyItem(at: lrURL, to: lrDest)
                try fm.setAttributes(
                    [.posixPermissions: NSNumber(value: 0o755)],
                    ofItemAtPath: lrDest.path)
            }

            // Consolidated guest daemon. Only rewrite when the content
            // actually changed: the running daemon re-hashes on mtime
            // change and exits to upgrade — a byte-identical rewrite is
            // harmless, but skipping it keeps resume-from-suspend quiet.
            if let adURL = assets.agentdURL {
                let adDest = tmp.appendingPathComponent("bromure-agentd.py")
                let newData = try Data(contentsOf: adURL)
                if (try? Data(contentsOf: adDest)) != newData {
                    try newData.write(to: adDest, options: .atomic)
                    try fm.setAttributes(
                        [.posixPermissions: NSNumber(value: 0o755)],
                        ofItemAtPath: adDest.path)
                }
                // Strict sandbox: the root attestor and the (runtime-only)
                // privilege revocation ship beside agentd, and the marker
                // tells agentd to start the one and apply the other.
                for name in ["bromure-attestd.py", "bromure-strict.py"] {
                    let src = adURL.deletingLastPathComponent().appendingPathComponent(name)
                    let dest = tmp.appendingPathComponent(name)
                    if let data = try? Data(contentsOf: src), (try? Data(contentsOf: dest)) != data {
                        try data.write(to: dest, options: .atomic)
                        try fm.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: dest.path)
                    }
                }
                let marker = tmp.appendingPathComponent("strict-sandbox")
                if profile.effectiveStrictSandbox {
                    try "1\n".writeIfChanged(to: marker)
                } else {
                    try? fm.removeItem(at: marker)
                }
                // attestd builds `sandbox_status` with this module: a strict
                // workspace without a sandbox spec needs it too, or its state
                // never reaches the host.
                let statusModule = "bromure_sandbox_status.py"
                // Package installs under the OpenShell engine (no root):
                // `home-packages` makes pip default to the home folder;
                // `pkg-bin/` puts the apt / apt-get / sudo shims ahead of the
                // real commands, turning `apt-get install` into a request the
                // user approves and the root supervisor carries out.
                let homePackages = tmp.appendingPathComponent("home-packages")
                if profile.effectiveSandboxHomePackages {
                    try "1\n".writeIfChanged(to: homePackages)
                } else {
                    try? fm.removeItem(at: homePackages)
                }
                let pkgBin = tmp.appendingPathComponent("pkg-bin")
                let shimSrc = adURL.deletingLastPathComponent().appendingPathComponent("bromure-pkg-shim")
                if profile.effectiveSandboxSystemPackages, let shim = try? Data(contentsOf: shimSrc) {
                    try fm.createDirectory(at: pkgBin, withIntermediateDirectories: true)
                    for name in ["apt", "apt-get", "sudo"] {
                        let dst = pkgBin.appendingPathComponent(name)
                        if (try? Data(contentsOf: dst)) != shim {
                            try shim.write(to: dst, options: .atomic)
                            try fm.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: dst.path)
                        }
                    }
                } else {
                    try? fm.removeItem(at: pkgBin)
                }
                // OpenShell filesystem_policy / landlock / process + the
                // kernel sentry: the guest's root launcher applies them before
                // any agent code runs. Absent → behave exactly as before.
                let spec = OpenShellSandboxSpec(
                    policyYAML: profile.networkPolicy,
                    workdirs: sharedFolders.map { "/home/ubuntu/\($0.mountName)" },
                    strictSandbox: profile.effectiveStrictSandbox,
                    sentry: profile.effectiveKernelSentry.rawValue)
                let specDest = tmp.appendingPathComponent(OpenShellSandboxSpec.fileName)
                // `policy.local` (the OpenShell policy advisor) serves every
                // workspace whose firewall is an OpenShell policy, with or
                // without sandbox sections: the guest maps the name whenever
                // this file is present.
                let advisorDest = tmp.appendingPathComponent("advisor.json")
                if profile.usesOpenShellPolicy {
                    try #"{"host":"policy.local","address":"\#(EgressPolicy.advisorAddressString)"}"#
                        .appending("\n").writeIfChanged(to: advisorDest)
                } else {
                    try? fm.removeItem(at: advisorDest)
                }
                // The guest side: the root launcher + supervisor, the kernel
                // sentry loader, their Python modules, and the prebuilt sentry
                // module (+ its source for an on-guest rebuild when the guest
                // kernel differs). Staged only with an active spec.
                let setupDir = adURL.deletingLastPathComponent()
                let guestFiles = ["bromure-sandboxd", "bromure-sentryd", "bromure_openshell.py",
                                  "bromure_idmap.py", statusModule]
                let sentryDest = tmp.appendingPathComponent("sentry")
                if spec.isActive {
                    for name in guestFiles {
                        let src = setupDir.appendingPathComponent(name)
                        let dst = tmp.appendingPathComponent(name)
                        guard let data = try? Data(contentsOf: src) else { continue }
                        if (try? Data(contentsOf: dst)) != data {
                            try data.write(to: dst, options: .atomic)
                            try fm.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: dst.path)
                        }
                    }
                    // Modules come from the CDN (SentryModuleStore), not the
                    // bundle: the verified cached module of every kernel this
                    // workspace is known to have. A kernel the host hasn't seen
                    // yet is fetched while the guest waits for it. The source
                    // ships for the guest's last-resort local build.
                    let sentrySrc = setupDir.appendingPathComponent("sentry-dist/src")
                    try? fm.removeItem(at: sentryDest)
                    try fm.createDirectory(at: sentryDest, withIntermediateDirectories: true)
                    if fm.fileExists(atPath: sentrySrc.path) {
                        try fm.copyItem(at: sentrySrc, to: sentryDest.appendingPathComponent("src"))
                    }
                    if let hash = SentryModuleStore.shippedSourceHash(setupDir: setupDir) {
                        let known = SentryModuleStore.shared.knownKernels(for: profile.id)
                        let staged = SentryModuleStore.shared.stage(kernels: known, hash: hash, into: sentryDest)
                        if staged.count < known.count {
                            SentryModuleStore.log("\(profile.id.uuidString.prefix(8)): staged \(staged) of known \(known); the guest will wait for the rest")
                        }
                    }
                    let data = spec.jsonData()
                    if (try? Data(contentsOf: specDest)) != data { try data.write(to: specDest, options: .atomic) }
                } else {
                    try? fm.removeItem(at: specDest)
                    for name in guestFiles where !(name == statusModule && profile.effectiveStrictSandbox) {
                        try? fm.removeItem(at: tmp.appendingPathComponent(name))
                    }
                    try? fm.removeItem(at: sentryDest)
                    if profile.effectiveStrictSandbox {
                        let src = setupDir.appendingPathComponent(statusModule)
                        let dst = tmp.appendingPathComponent(statusModule)
                        if let data = try? Data(contentsOf: src), (try? Data(contentsOf: dst)) != data {
                            try data.write(to: dst, options: .atomic)
                            try fm.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: dst.path)
                        }
                    }
                }
            }

            if let shURL = assets.shellAgentURL {
                let shDest = tmp.appendingPathComponent("shell-agent.py")
                try? fm.removeItem(at: shDest)
                try fm.copyItem(at: shURL, to: shDest)
                try fm.setAttributes(
                    [.posixPermissions: NSNumber(value: 0o755)],
                    ofItemAtPath: shDest.path)
            }

            // proxy.env — sourced by .bashrc to set HTTPS_PROXY etc.
            // for every shell. Also set the per-language CA bundle
            // hints so node, python, go, rust, curl all trust our CA.
            //
            // For each git HTTPS cred, we ALSO export the matching
            // gh/glab env-var token. These take priority over the
            // YAML config files (whose schema gh has changed across
            // versions), so `gh auth status` / `gh api …` works even
            // if hosts.yml is stale or in the wrong format. Values
            // are FAKES — proxy swaps them on the wire.
            var ghEnv: [String] = []
            if let plan = tokenPlan {
                for cred in profile.gitHTTPSCredentials where cred.isUsable {
                    guard let fake = plan.fakeForGitHTTPS(host: cred.host,
                                                          username: cred.effectiveUsername) else {
                        continue
                    }
                    let h = cred.host.lowercased()
                    if h == "github.com" || h.hasSuffix(".github.com") {
                        ghEnv.append("export GH_TOKEN=\(shellQuote(fake))")
                        ghEnv.append("export GITHUB_TOKEN=\(shellQuote(fake))")
                    } else if h == "gitlab.com" || h.hasPrefix("gitlab.") {
                        ghEnv.append("export GITLAB_TOKEN=\(shellQuote(fake))")
                        ghEnv.append("export GLAB_TOKEN=\(shellQuote(fake))")
                    }
                }
                // DigitalOcean: doctl + most terraform / SDK clients
                // honour DIGITALOCEAN_ACCESS_TOKEN — env beats the
                // ~/.config/doctl/config.yaml path.
                if let doFake = plan.fakeForDigitalOcean() {
                    ghEnv.append("export DIGITALOCEAN_ACCESS_TOKEN=\(shellQuote(doFake))")
                }
                // Linear: the SDK, MCP servers and CLI tools all read
                // LINEAR_API_KEY. No config file to write — env only.
                if let linFake = plan.fakeForLinear() {
                    ghEnv.append("export LINEAR_API_KEY=\(shellQuote(linFake))")
                }
                // Twilio: the Twilio helper libraries + CLI read
                // TWILIO_ACCOUNT_SID + TWILIO_AUTH_TOKEN. The SID is identity
                // (not a secret) so it's exported verbatim; the token is the
                // FAKE — the proxy swaps the Basic blob to the real secret on
                // api.twilio.com.
                if let twFake = plan.fakeForTwilio() {
                    let sid = profile.twilioCredential.sid
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !sid.isEmpty {
                        ghEnv.append("export TWILIO_ACCOUNT_SID=\(shellQuote(sid))")
                    }
                    ghEnv.append("export TWILIO_AUTH_TOKEN=\(shellQuote(twFake))")
                }
            }
            // AWS: secret stays on host. The SDK pulls credentials on
            // demand via the `credential_process` line in ~/.aws/config,
            // which shells out to /mnt/bromure-meta/bromure-aws-creds.py.
            // We must NOT export AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY
            // / AWS_SESSION_TOKEN here: env vars beat credential_process
            // in the SDK's chain, and they'd also defeat the
            // no-secret-on-disk guarantee (envs leak via /proc, ps -E,
            // and shell history). Region is fine — it's not a secret.
            let aws = profile.awsCredentials
            if aws.isUsable {
                let region = aws.region.trimmingCharacters(in: .whitespaces)
                if !region.isEmpty {
                    ghEnv.append("export AWS_DEFAULT_REGION=\(shellQuote(region))")
                    ghEnv.append("export AWS_REGION=\(shellQuote(region))")
                }
            }

            var proxyLines: [String] = [
                "# Generated by Bromure AC; do not edit.",
            ]
            // Point proxy-aware tools at the host MITM. ALWAYS set — even when
            // `disableTransparentProxy` is on. That flag governs only the
            // TRANSPARENT (IP-stack) divert at the switch: with it on, traffic
            // that ignores the proxy env (raw sockets, cert-pinned clients)
            // reaches the real network directly, but the COOPERATIVE proxy stays
            // live so apt/git/pip/curl/node — and the agent's own API calls with
            // their credential/token swap — still go through Bromure and get
            // tracing + guardrails. (Previously this dropped the env too, which
            // made "disable transparent interception" silently kill the proxy +
            // token swap entirely.)
            // Two exceptions, where everything goes through transparent
            // interception and the workload sees no proxy variables at all
            // (NO_PROXY included — it means nothing without the others):
            // - the strict sandbox: a connection through the local proxy
            //   bridge can't be attributed to the executable behind it;
            // - an OpenShell policy with transparent interception on: OpenShell
            //   sandboxes have no proxy environment (its no_proxy e2e test
            //   asserts it), and the transparent path enforces the same rules.
            let cooperativeProxy = !profile.effectiveStrictSandbox
                && !(profile.usesOpenShellPolicy && !profile.effectiveDisableTransparentProxy)
            if cooperativeProxy {
                let noProxy = (["localhost", "127.0.0.1", "::1"] + extraNoProxy).joined(separator: ",")
                proxyLines += [
                    "export http_proxy=http://127.0.0.1:\(proxyPort)",
                    "export https_proxy=http://127.0.0.1:\(proxyPort)",
                    "export HTTP_PROXY=http://127.0.0.1:\(proxyPort)",
                    "export HTTPS_PROXY=http://127.0.0.1:\(proxyPort)",
                    "export NO_PROXY=\(noProxy)",
                    "export no_proxy=\(noProxy)",
                ]
            }
            proxyLines += [
                "export NODE_EXTRA_CA_CERTS=/etc/ssl/certs/bromure-ca.pem",
                "export REQUESTS_CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt",
                "export SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt",
                "export CARGO_HTTP_CAINFO=/etc/ssl/certs/ca-certificates.crt",
                "export GIT_SSL_CAINFO=/etc/ssl/certs/ca-certificates.crt",
                // pip vendors its own certifi and ignores SSL_CERT_FILE /
                // REQUESTS_CA_BUNDLE — PIP_CERT is the only env knob it reads.
                "export PIP_CERT=/etc/ssl/certs/ca-certificates.crt",
                // curl links the system bundle already, but a statically
                // built curl (or one in a stripped env) honors this instead.
                "export CURL_CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt",
                // Deno + AWS CLI each ignore SSL_CERT_FILE and read their own.
                "export DENO_CERT=/etc/ssl/certs/ca-certificates.crt",
                "export AWS_CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt",
                // gcloud bundles its own certifi — this is the only knob it reads.
                "export CLOUDSDK_CORE_CUSTOM_CA_CERTS_FILE=/etc/ssl/certs/ca-certificates.crt",
                // gRPC clients (some Google SDKs, buf, etc.) read their own roots.
                "export GRPC_DEFAULT_SSL_ROOTS_FILE_PATH=/etc/ssl/certs/ca-certificates.crt",
                // OpenSSL dir-based lookups (belt-and-suspenders alongside SSL_CERT_FILE).
                "export SSL_CERT_DIR=/etc/ssl/certs",
                // No private key in the VM — use the host-bridged agent.
                "export SSH_AUTH_SOCK=/tmp/bromure-agent.sock",
            ]
            proxyLines.append(contentsOf: ghEnv)
            if let first = extraInsecureRegistries.first {
                proxyLines.append("export BROMURE_REGISTRY=\(shellQuote(first))")
            }
            // The registries dockerd may talk plain HTTP to (guest agent →
            // /etc/docker/daemon.json). Always written so a removal lands too.
            try (extraInsecureRegistries.joined(separator: "\n") + "\n").writeIfChanged(to: tmp.appendingPathComponent("docker-registries.txt"))

            // Local inference (Path 1, vLLM.md §3.3). For each tool the user
            // set to "Local model", pin it at the on-host engine via the
            // vsock bridge (127.0.0.1:11434 → vsock 8446 → loopback engine)
            // and point every model slot at the selected model. 127.0.0.1 is
            // already in NO_PROXY above, so these bypass the MITM proxy and
            // hit the bridge directly. The auth token is this profile's
            // persistent per-VM engine key — it authenticates the call and
            // identifies the VM to the engine (for per-VM tracing), and is
            // stable across reboots/suspend-reset so a resumed VM's baked key
            // still validates after the app relaunches.
            // (This is the explicit per-tool path; transparent Hybrid routing
            // is handled separately by the MITM engine, not here.)
            // Every "Local model" agent serves the profile's single active
            // model (chosen in Local Models) — agents no longer pick their own.
            if let localModel = profile.localAgentModelName {
                // Agents get the REAL model name (the repo the engine serves /
                // the custom server's id), not the old `bromure-local`
                // sentinel: agents key capability lookups, context sizing, and
                // their UI off the name, so opacity here made them misbehave.
                // Switching the model live still works — the refresh restages
                // these files, and the repair proxy remaps the RETIRED name
                // for the still-running agent (its env is frozen at exec).
                let key = EngineKey.perVM(profileID: profile.id)
                for spec in profile.allToolSpecs where spec.authMode == .local {
                    for export in spec.tool.localEnvExports(model: localModel, key: key) {
                        proxyLines.append("export \(export.name)=\(shellQuote(export.value))")
                    }
                }
            }

            // Kimi Code region — force the international `global` endpoints for
            // a Kimi subscription (see `kimiRegionEnvExports`).
            proxyLines.append(contentsOf: Self.kimiRegionEnvExports(for: profile))

            // User-defined env vars from the profile. No substitution
            // — values land in the VM verbatim. Names are filtered to
            // POSIX shape at the boundary so an invalid character in
            // the editor can't produce an unsourceable shell line.
            for env in profile.environmentVariables where env.isUsable {
                let name = env.name.trimmingCharacters(in: .whitespaces)
                proxyLines.append("export \(name)=\(shellQuote(env.value))")
            }

            try proxyLines.joined(separator: "\n").appending("\n").writeIfChanged(to: tmp.appendingPathComponent("proxy.env"))
        }

        // ssh keys (if any) — copied into ~/.ssh by the init script.
        let sshSrc = store.sshDirectory(for: profile)
        if fm.fileExists(atPath: sshSrc.path) {
            let sshDst = tmp.appendingPathComponent("ssh", isDirectory: true)
            // Same no-pre-existing-target rule as the bridge script
            // above — drop any leftover from a previous launch.
            try? fm.removeItem(at: sshDst)
            try fm.copyItem(at: sshSrc, to: sshDst)
        }

        // welcome.txt — printed at first session login. Includes setup
        // hints based on auth mode.
        let welcome = makeWelcomeMessage()
        try welcome.writeIfChanged(to: tmp.appendingPathComponent("welcome.txt"))

        // shares.txt — one share per line: "<slot-index> <basename>".
        // Read by xinitrc to symlink /mnt/bromure-share-N → ~/<basename>.
        let shareLines: [String] = sharedFolders.enumerated().map { (i, share) in
            "\(i + 1) \(share.mountName)"
        }
        let sharesContent: String = shareLines.isEmpty
            ? ""
            : shareLines.joined(separator: "\n") + "\n"
        try sharesContent.write(
            to: tmp.appendingPathComponent("shares.txt"),
            atomically: true,
            encoding: String.Encoding.utf8
        )

        // hostname.txt — sanitized profile name, applied at boot by
        // xinitrc via `sudo hostname` + /etc/hosts patch. Hostname
        // limits: lowercase a-z 0-9 hyphen, no leading/trailing
        // hyphens, capped at 32 chars (well under POSIX 64).
        try Self.sanitizeHostname(profile.name).appending("\n").writeIfChanged(to: tmp.appendingPathComponent("hostname.txt"))

        // tz — host's current TimeZone identifier (e.g. "Europe/Paris").
        // xinitrc passes it to timedatectl so date/log timestamps inside
        // the VM match what the user sees on macOS. Re-read each session
        // so DST transitions and travel are reflected without rebuilds.
        let tzID = TimeZone.current.identifier
        try "\(tzID)\n".writeIfChanged(to: tmp.appendingPathComponent("tz"))

        // mtu — clamp for the VM's primary NIC. Default 1280 covers most
        // VPNs (WireGuard ~1420, IKEv2 ~1400) plus the corp-network paths
        // that push effective PMTU below 1400 (DMVPN, Cisco AnyConnect,
        // 6-in-4 tunnels). Override via:
        //   defaults write io.bromure.agentic-coding vm.mtu -int <value>
        let mtu = VMConfig.resolvedNICMTU(default: 1280)
        try "\(mtu)\n".writeIfChanged(to: tmp.appendingPathComponent("mtu"))

        // natural_scroll — host's macOS preference. xinitrc applies
        // via `xinput set-prop "libinput Natural Scrolling Enabled"`
        // so wheel events from VZ's USB HID end up in the right
        // direction inside the terminal (libinput defaults to OFF
        // regardless of the host).
        let natural = VMConfig.detectNaturalScrolling() ? "1" : "0"
        try "\(natural)\n".writeIfChanged(to: tmp.appendingPathComponent("natural_scroll"))

        // key_repeat — macOS InitialKeyRepeat + KeyRepeat translated to
        // X11's `xset r rate <delay-ms> <rate-Hz>` format. Profile-
        // level overrides win over global defaults / NSEvent values.
        // Why per-profile: the X-server pipeline often makes the host's
        // own cadence feel laggier than typing in a Cocoa app, so users
        // bump the rate. ~2× the macOS value matches the perceived
        // speed for most setups.
        let kr = VMConfig.detectKeyRepeat(
            delayMsOverride: profile.keyRepeatDelayMs,
            rateHzOverride: profile.keyRepeatRateHz)
        try "\(kr.delayMs) \(kr.rateHz)\n".writeIfChanged(to: tmp.appendingPathComponent("key_repeat"))

        // MCP servers — write agent-specific config files so Claude Code
        // or Codex discovers them on launch. Claude Code uses JSON
        // (~/.claude.json mcpServers key), Codex uses TOML
        // (~/.codex/config.toml [mcp_servers.*] tables).
        // Always write the MCP configs (and the browser shim): the built-in
        // `browser` server is included even when the user configured none, so
        // every agent can drive the embedded browser.
        let enabledMCP = profile.mcpServers.filter(\.enabled)
        do {
            let mcpDir = tmp.appendingPathComponent("mcp", isDirectory: true)
            try fm.createDirectory(at: mcpDir, withIntermediateDirectories: true)

            // Build a lookup of fake tokens by server name so the
            // config files carry fakes, not real secrets.
            var mcpFakes: [String: (envVar: String, fake: String)] = [:]
            if let plan = tokenPlan {
                for entry in plan.mcpBearerFakes {
                    mcpFakes[entry.serverName] = (entry.envVarName, entry.fake)
                }
            }

            // Claude Code format (browser + user servers).
            try Self.claudeCodeMCPConfig(servers: enabledMCP, fakes: mcpFakes, browser: !profile.browserDisabled).writeIfChanged(to: mcpDir.appendingPathComponent("claude.json"))

            // Codex format.
            try Self.codexMCPConfig(servers: enabledMCP, fakes: mcpFakes, browser: !profile.browserDisabled).writeIfChanged(to: mcpDir.appendingPathComponent("codex.toml"))

            // Browser MCP server (runs in this workspace VM). Drives CDP-heavy
            // tools directly over VM↔VM TCP (host out of the CDP path — see the
            // file header) and forwards navigate/tabs/etc. to the host over
            // vsock 5830. Shipped from the AC resource bundle (no image bake);
            // falls back to the reconnecting stdio↔vsock shim if the resource
            // is somehow missing.
            // The display MCP (show the user a picture/video/chart in the
            // chat): a plain stdio server run in the guest, no host bridge —
            // the chat renders its calls straight from the transcript.
            let displayMCPDest = tmp.appendingPathComponent("bromure-display-mcp.py")
            try? fm.removeItem(at: displayMCPDest)
            if let src = acResourceBundle.url(forResource: "vm-setup/bromure-display-mcp",
                                              withExtension: "py") {
                try fm.copyItem(at: src, to: displayMCPDest)
            }
            let browserMCPDest = tmp.appendingPathComponent("bromure-browser-mcp.py")
            try? fm.removeItem(at: browserMCPDest)
            if let src = acResourceBundle.url(forResource: "vm-setup/bromure-browser-mcp",
                                              withExtension: "py") {
                try fm.copyItem(at: src, to: browserMCPDest)
            } else {
                try Self.browserMCPShimScript.writeIfChanged(to: browserMCPDest)
            }
        }

        // Task-board MCP shim — staged unconditionally (coding tasks can run
        // in any workspace); agentd only wires it into a run's --mcp-config
        // for board tasks.
        try Self.taskMCPShimScript.write(
            to: tmp.appendingPathComponent("bromure-task-mcp.py"),
            atomically: true, encoding: .utf8)
        // Automations MCP shim — always on, for every agent (it's declared in
        // the user-scope MCP configs next to the browser server).
        try Self.automationMCPShimScript.write(
            to: tmp.appendingPathComponent("bromure-automations-mcp.py"),
            atomically: true, encoding: .utf8)
        // Infrastructure MCP shim — the clusters and registries this
        // workspace may use, with the documentation to use them.
        try Self.kubeMCPShimScript.write(
            to: tmp.appendingPathComponent("bromure-infra-mcp.py"),
            atomically: true, encoding: .utf8)
        // Delegation MCP shim — every agent tab: hand work to another
        // agent's session, hear back from it.
        try Self.delegationMCPShimScript.write(
            to: tmp.appendingPathComponent("bromure-delegation-mcp.py"),
            atomically: true, encoding: .utf8)
        // Switchboard MCP shim + the config its session's command line names
        // (--mcp-config). No agent config lists it: only the Switchboard is
        // launched with it, and the host refuses every other caller.
        try Self.switchboardMCPShimScript.write(
            to: tmp.appendingPathComponent("bromure-switchboard-mcp.py"),
            atomically: true, encoding: .utf8)
        try Self.switchboardMCPConfigJSON.write(
            to: tmp.appendingPathComponent("bromure-switchboard-mcp.json"),
            atomically: true, encoding: .utf8)

        // Plan-stream driver assets — staged unconditionally, like the task
        // MCP shim. bromure-plan-driver.py adapts codex/grok (and bridges
        // the node claude driver) to the plan-stream v1 NDJSON protocol on
        // vsock 5832; plan-driver-package.json pins the claude-agent-sdk
        // agentd npm-installs into ~/.bromure/plan-driver on first use.
        for name in ["bromure-plan-driver.py", "claude-plan-driver.mjs",
                     "plan-driver-package.json"] {
            let base = (name as NSString).deletingPathExtension
            let ext = (name as NSString).pathExtension
            if let src = acResourceBundle.url(forResource: "vm-setup/\(base)",
                                              withExtension: ext) {
                let dest = tmp.appendingPathComponent(name)
                try? fm.removeItem(at: dest)
                try fm.copyItem(at: src, to: dest)
            }
        }
        // Feature marker: agentd routes plan runs through the stream driver
        // only when this file exists (the tmux transcript path stays the
        // fallback for old guests/tools). Ships on unconditionally.
        try "".write(to: tmp.appendingPathComponent("plan-stream-enabled"),
                     atomically: true, encoding: .utf8)
        try retiredWorktreeBranches.map { $0 + "\n" }.joined()
            .write(to: tmp.appendingPathComponent("retired-worktrees.txt"),
                   atomically: true, encoding: .utf8)

        // terminal-graphics-enabled — opt-in marker (defaults write
        // io.bromure.agentic-coding terminal.allowGraphics -bool YES): agentd
        // flips tmux allow-passthrough on so kitty-graphics escapes reach the
        // host surface, whose ghostty config likewise lifts its image-protocol
        // block (see TerminalAppDefaults.terminalGraphicsAllowed). Absent (the
        // default) = guest bytes can never render as host-side images.
        let gfxMarker = tmp.appendingPathComponent("terminal-graphics-enabled")
        if TerminalAppDefaults.terminalGraphicsAllowed() {
            try "".write(to: gfxMarker, atomically: true, encoding: .utf8)
        } else {
            try? fm.removeItem(at: gfxMarker)
        }

        // Codex local inference: Codex uses the Responses API via a config-file
        // provider, so env vars don't redirect it. Write a model_provider with
        // wire_api="responses" targeting the endpoint vllm-mlx serves on the
        // loopback (the guest init lays this down before the MCP block so the
        // top-level keys stay valid TOML).
        if profile.allToolSpecs.contains(where: { $0.tool == .codex && $0.authMode == .local }),
           let localModel = profile.localAgentModelName {
            // Send the real served model id (not the old sentinel) so Codex
            // knows what it's talking to; a model switch restages this file
            // and the proxy remaps the retired name for the running agent.
            // Carry the model's real context window (catalog / probed server
            // value) so Codex sizes compaction correctly.
            try Self.codexLocalProviderTOML(model: localModel,
                                            contextWindow: Self.localModelContext(profile: profile)).write(
                to: tmp.appendingPathComponent("codex-local.toml"),
                atomically: true, encoding: .utf8)
        }

        // Grok local inference: GROK_MODELS_BASE_URL + XAI_API_KEY (env) point
        // grok at the engine, but grok still sends its default model id
        // "grok-build" — which the engine 404s. A [model.grok-build] override
        // in config.toml rewrites that to the served repo (guest init appends).
        if profile.allToolSpecs.contains(where: { $0.tool == .grok && $0.authMode == .local }),
           let localModel = profile.localAgentModelName {
            // Map grok-build → the real served model id (not the old
            // sentinel); a model switch restages this file and the proxy
            // remaps the retired name for the running agent.
            try Self.grokLocalModelMapTOML(model: localModel).write(
                to: tmp.appendingPathComponent("grok-local.toml"),
                atomically: true, encoding: .utf8)
        }

        // Kimi Code managed config block, merged marker-guarded into
        // ~/.kimi-code/config.toml by the guest init. Always carries the
        // status `[[hooks]]` (working/done/needsInput → sidebar dot, and the
        // automation done signal); token mode adds the open-platform provider
        // with the FAKE key, since kimi reads provider credentials only from
        // config.toml — never from the shell environment.
        if let kimiSpec = profile.allToolSpecs.first(where: { $0.tool == .kimi }) {
            var toml = Self.kimiHooksTOML
            if kimiSpec.authMode == .token,
               let fake = tokenPlan?.fakeForKimi() {
                toml += Self.kimiTokenProviderTOML(fakeKey: fake)
            }
            try toml.write(to: tmp.appendingPathComponent("kimi.toml"),
                           atomically: true, encoding: .utf8)
        }
        // Kimi's approval mode flag (`--auto` / `--yolo`), read by the .bashrc
        // tab launcher for the launches the guest builds itself (board tasks,
        // plans, branch sessions). Host-typed launches carry it inline
        // (AgentSessionEngine.roleFlags). Rewritten on a live refresh, so a
        // changed setting reaches the next launch without a reboot.
        try (profile.kimiApprovals.launchFlag + "\n")
            .write(to: tmp.appendingPathComponent(Self.kimiApprovalsMetaFile),
                   atomically: true, encoding: .utf8)

        // omp: stage the resolved `--model` (bashrc reads it at launch) and,
        // for a `.custom` OpenAI-compatible provider or local mode, a
        // models.yml so omp knows the endpoint + model. The default Anthropic
        // path needs neither — omp uses ANTHROPIC_API_KEY + a provider model.
        if let ompSpec = profile.allToolSpecs.first(where: { $0.tool == .omp }) {
            // Local fallback is the REAL served model id (not the old
            // `bromure-local` sentinel) — omp keys its provider entry and
            // token accounting off the name.
            let localFallback = profile.localAgentModelName
            if let model = ompSpec.resolvedOmpModel(localFallback: localFallback) {
                try (model + "\n").write(to: tmp.appendingPathComponent("omp-model"),
                                         atomically: true, encoding: .utf8)
            }
            // models.yml for custom / local: an OpenAI-compatible provider
            // entry pointing omp at the user's base URL (custom) or the on-host
            // engine through the MITM sentinel host (local).
            let prov = ompSpec.effectiveOmpProvider
            let modelName = ompSpec.resolvedOmpModel(localFallback: localFallback)
                ?? localFallback ?? "default"
            var yaml: String? = nil
            if ompSpec.authMode == .local {
                // Capability flags come from the engine probe: omp gates
                // image attachments on `input` and its thinking-effort UI on
                // `reasoning`, so a vision-capable Ollama model is unusable
                // for images without them.
                let meta = Self.localModelMeta(profile: profile)
                // Built-in MLX: advertise thinking only for models that
                // actually reason — the catalog marks them with a
                // `reasoning_parser` (Qwen3-8B yes; Qwen3-Coder-Next no).
                // A blanket flag made omp treat coder models as reasoning
                // models, showing an effort UI the model can't honor.
                // BROMURE_THINKING=0 still disables it (the engine child
                // inherits this env). External: the server's capability.
                let thinkEnv = ProcessInfo.processInfo.environment["BROMURE_THINKING"]
                let builtinThinking = profile.localEngineBaseURL == nil
                    && profile.activeModelID.flatMap { CatalogStore.shared.resolve($0)?.reasoningParser } != nil
                    && !(thinkEnv == "0" || thinkEnv?.lowercased() == "false")
                yaml = Self.ompModelsYAML(
                    base: "https://\(InferenceService.localMitmHost)/v1",
                    model: modelName,
                    contextWindow: Self.ompLocalContext(profile: profile),
                    vision: meta?.vision == true,
                    reasoning: meta?.thinking == true || builtinThinking,
                    extras: profile.ompExtraProviders)
            } else if prov == .custom, let base = ompSpec.ompBaseURL,
                      !base.trimmingCharacters(in: .whitespaces).isEmpty {
                yaml = Self.ompModelsYAML(base: base, model: modelName,
                                          contextWindow: profile.ompContextWindow,
                                          extras: profile.ompExtraProviders)
            }
            // The other providers in Settings → Models stay on offer next
            // to the assigned one, which remains the default (`--model`).
            if yaml == nil {
                let extras = profile.ompExtraProviders.compactMap(OmpYAMLProvider.init(extra:))
                if !extras.isEmpty { yaml = Self.ompModelsYAML(providers: extras) }
            }
            if let yaml {
                try yaml.write(to: tmp.appendingPathComponent("omp-models.yml"),
                               atomically: true, encoding: .utf8)
            }
            // Settings overlay every omp launch loads (the bashrc omp()
            // wrapper passes --config):
            //  • browser.enabled:false — the built-in puppeteer browser tool
            //    must be OFF or omp filters browser-automation MCP servers,
            //    cutting the agent off from the embedded browser pane.
            //  • setupVersion — skips omp's first-run 5-step onboarding wizard
            //    ("Set up your providers", pick a model). Bromure fully manages
            //    the provider (proxy-injected auth) and the model (--model at
            //    launch + models.yml), so that wizard is never appropriate. The
            //    wizard runs only when setupVersion is ABSENT (verified live);
            //    a high value keeps it skipped across omp version bumps.
            //  • modelRoles.default — pins the model even for a bare `omp` (no
            //    --model, e.g. the user typing `omp` in the shell). omp persists
            //    the last resolved model to ~/.omp/agent/config.yml and would
            //    otherwise keep using a stale one (e.g. an old "glm" default that
            //    resolved to the flagship GLM-5.3 rather than GLM-5.3-Flash). The
            //    overlay overrides that persisted value (verified); an explicit
            //    --model still wins over both. Cloud providers fuzzy-match the
            //    bare model; local/custom need the models.yml provider qualifier.
            //  • enabledModels — scope omp's model universe to the configured
            //    provider so no role can silently fall back to a cloud model
            //    whose key is only present for a sibling agent (see the helper).
            let overlay = Self.ompConfigOverlay(authMode: ompSpec.authMode,
                                                provider: prov, modelName: modelName,
                                                extraProviders: profile.ompExtraProviders.map(\.ompSlug))
            try overlay.write(
                to: tmp.appendingPathComponent("omp-config.yml"),
                atomically: true, encoding: .utf8)
            // Key env vars omp must not see (a sibling agent's / an unused
            // provider's): the bashrc omp() wrapper unsets them per launch.
            try Self.ompHiddenKeyEnvVars(profile: profile).map { $0 + "\n" }.joined().write(
                to: tmp.appendingPathComponent(Self.ompEnvUnsetMetaFile),
                atomically: true, encoding: .utf8)
        }

        // Hermes Agent: the provider/model it runs on (applied to
        // ~/.hermes/config.yaml by the bashrc `hermes()` wrapper when it
        // changes) and the key variables it must not see. Stale files go when
        // the workspace no longer has Hermes.
        let hermesSettingsURL = tmp.appendingPathComponent(Self.hermesSettingsMetaFile)
        let hermesUnsetURL = tmp.appendingPathComponent(Self.hermesEnvUnsetMetaFile)
        let hermesKeyVarURL = tmp.appendingPathComponent(Self.hermesKeyVarMetaFile)
        if let settings = Self.hermesSettings(profile: profile),
           let data = try? JSONSerialization.data(withJSONObject: settings, options: [.sortedKeys]) {
            try data.write(to: hermesSettingsURL, options: .atomic)
            try Self.hermesHiddenKeyEnvVars(profile: profile).map { $0 + "\n" }.joined().write(
                to: hermesUnsetURL, atomically: true, encoding: .utf8)
            try ((settings["key_var"] as? String ?? "") + "\n").write(
                to: hermesKeyVarURL, atomically: true, encoding: .utf8)
        } else {
            for url in [hermesSettingsURL, hermesUnsetURL, hermesKeyVarURL] {
                try? FileManager.default.removeItem(at: url)
            }
        }

        // home.mode — tells the guest agent how /home/ubuntu arrives this
        // boot: "virtiofs" (legacy, agent does nothing), "ext4" (format if
        // blank + mount + seed), or "migrate" (copy the virtiofs home into
        // the blank image first). Rewritten every prep — it's derived
        // state, and a restore's mode can't differ from the saved boot's.
        try (homeAttachMode.rawValue + "\n").write(
            to: tmp.appendingPathComponent("home.mode"),
            atomically: true, encoding: .utf8)

        // env.generation — the counter the guest's .bashrc PROMPT_COMMAND
        // polls to know when to re-source the env files. Only *initialize*
        // it here (1 on a fresh boot, where the wipe removed it; left as-is
        // on resume so resumed shells don't see a phantom bump). The
        // explicit live-refresh path is what increments it.
        ensureEnvGeneration(in: tmp)
        // seed.generation — same pattern for the home-seed dir: the guest
        // agent re-applies the seed when this bumps (live refresh of
        // .git-credentials & co. on an ext4 home the host can't write to).
        ensureGenerationCounter(named: "seed.generation", in: tmp)

        self.metadataDirectory = tmp
        return tmp
    }

    /// Create `env.generation` with a starting value of 1 if it's missing.
    /// Never overwrites an existing counter — a resume preserves the dir,
    /// and rewriting would falsely signal a refresh to resumed shells.
    private func ensureEnvGeneration(in dir: URL) {
        ensureGenerationCounter(named: "env.generation", in: dir)
    }

    /// Create a generation counter file with a starting value of 1 if it's
    /// missing. Never overwrites an existing counter — a resume preserves
    /// the dir, and rewriting would falsely signal a refresh.
    private func ensureGenerationCounter(named name: String, in dir: URL) {
        let url = dir.appendingPathComponent(name)
        guard !fm.fileExists(atPath: url.path) else { return }
        try? "1\n".write(to: url, atomically: true, encoding: .utf8)
    }

    /// Read the current `env.generation` value (0 if absent/garbage) and
    /// write back `value + 1`. Strictly increasing regardless of the wall
    /// clock, so two refreshes never collide on the same token.
    private func bumpEnvGeneration(in dir: URL) {
        bumpGenerationCounter(named: "env.generation", in: dir)
    }

    private func bumpGenerationCounter(named name: String, in dir: URL) {
        let url = dir.appendingPathComponent(name)
        let current = (try? String(contentsOf: url, encoding: .utf8))
            .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0
        try? "\(current + 1)\n".write(to: url, atomically: true, encoding: .utf8)
    }

    /// Signal the guest agent to re-apply the home seed (ext4 homes only;
    /// the virtiofs path writes dotfiles straight into the host dir and
    /// needs no signal). Call after rewriting `home-seed/` on a running
    /// session.
    public func bumpSeedGeneration() {
        guard let dir = metadataDirectory else { return }
        bumpGenerationCounter(named: "seed.generation", in: dir)
    }

    /// The home-seed directory inside the (already prepared) meta share.
    /// nil before `prepareMetadataShare()` ran for this launch.
    public var homeSeedDirectory: URL? {
        metadataDirectory?.appendingPathComponent("home-seed", isDirectory: true)
    }

    /// Re-emit the metadata share for a *running* session after an env-var,
    /// credential, or guardrail edit — no reboot. Swaps in the edited
    /// profile + freshly-minted token plan, rewrites api_key.env / proxy.env
    /// / MCP configs into the stable share directory (without wiping it, so
    /// the guest's virtiofs mount stays valid), and bumps env.generation so
    /// in-VM shells re-source on their next prompt.
    ///
    /// The already-running agent process keeps its launch-time environment
    /// (Unix env is frozen at exec); only new shells and newly-spawned
    /// child processes pick up the change.
    @MainActor
    public func refreshMetadataShare(profile newProfile: Profile,
                                     tokenPlan newPlan: SessionTokenPlan?) throws {
        precondition(newProfile.id == profile.id,
                     "refreshMetadataShare must keep the same profile id")
        self.profile = newProfile
        self.tokenPlan = newPlan
        let dir = try prepareMetadataShare(forRestore: true)
        bumpEnvGeneration(in: dir)
    }

    // MARK: - Built-in browser MCP server

    /// Host vsock port the guest browser-MCP stdio shim connects to (host CID
    /// 2). The host serves line-delimited JSON-RPC (BrowserMCPServer) there.
    public static let browserMCPVsockPort: UInt32 = 5830
    /// Guest path of the stdio shim, staged into the (read-only) meta share.
    static let browserMCPShimGuestPath = "/mnt/bromure-meta/bromure-browser-mcp.py"
    /// Meta-share file holding Kimi's approval-mode flag (see KimiApprovals).
    public static let kimiApprovalsMetaFile = "kimi-approvals"
    /// Host vsock port for the coding-board MCP (TaskBoardMCPServer): the
    /// task tools coding-task agents get (set plan, create subtasks, hand to
    /// review). Sibling of the browser MCP, one port over.
    public static let taskBoardMCPVsockPort: UInt32 = 5831
    /// The automations MCP (AutomationMCPServer): every agent in the
    /// workspace can list / create / edit / delete / run ITS automations.
    public static let automationMCPVsockPort: UInt32 = 5833
    static let automationMCPShimGuestPath = "/mnt/bromure-meta/bromure-automations-mcp.py"
    /// The infrastructure MCP (KubeMCPServer): what clusters / registries
    /// this workspace can use and how, plus creating new ones.
    public static let kubeMCPVsockPort: UInt32 = 5834
    static let kubeMCPShimGuestPath = "/mnt/bromure-meta/bromure-infra-mcp.py"
    static var kubeMCPClaudeEntry: [String: Any] {
        ["command": "python3", "args": [kubeMCPShimGuestPath]]
    }
    static var kubeMCPShimScript: String {
        taskMCPShimScript
            .replacingOccurrences(of: "PORT = \(taskBoardMCPVsockPort)", with: "PORT = \(kubeMCPVsockPort)")
            .replacingOccurrences(of: "bromure-task-mcp", with: "bromure-infra-mcp")
            .replacingOccurrences(of: "task-board MCP", with: "infrastructure MCP")
    }
    /// The display MCP: show_media / show_chart, rendered by the chat from
    /// the transcript. `alwaysLoad` like delegation — two small tools.
    static let displayMCPGuestPath = "/mnt/bromure-meta/bromure-display-mcp.py"
    static var displayMCPClaudeEntry: [String: Any] {
        ["command": "python3", "args": [displayMCPGuestPath], "alwaysLoad": true]
    }
    /// The delegation MCP (DelegationMCPServer): an agent hands work to
    /// another agent's session and hears back. Every agent tab gets it.
    public static let delegationMCPVsockPort: UInt32 = 5835
    static let delegationMCPShimGuestPath = "/mnt/bromure-meta/bromure-delegation-mcp.py"
    /// `alwaysLoad`: Claude Code otherwise defers MCP tools behind its
    /// ToolSearch tool, and every agent spent a whole model turn loading
    /// these before its first request / deliver. They're few and small.
    static var delegationMCPClaudeEntry: [String: Any] {
        ["command": "python3", "args": [delegationMCPShimGuestPath], "alwaysLoad": true]
    }
    /// The task shim on the delegation port, announcing not a branch but
    /// the tmux window it runs in — read from its own $TMUX_PANE, so the
    /// host binds the connection to the session shown in that window and
    /// the agent can't claim to be another.
    static var delegationMCPShimScript: String {
        taskMCPShimScript
            .replacingOccurrences(of: "PORT = \(taskBoardMCPVsockPort)", with: "PORT = \(delegationMCPVsockPort)")
            .replacingOccurrences(of: "bromure-task-mcp", with: "bromure-delegation-mcp")
            .replacingOccurrences(of: "task-board MCP", with: "delegation MCP")
            .replacingOccurrences(of: "import socket, sys, threading, time",
                                  with: "import os, socket, subprocess, sys, threading, time")
            .replacingOccurrences(of: "HELLO = sys.argv[1] if len(sys.argv) > 1 else \"\"",
                                  with: delegationMCPHelloBlock)
            // Hermes: the window is re-read at each dial, and a change
            // (another tab took this Hermes home over) redials.
            .replacingOccurrences(of: "        existing = current()\n        if existing is not None:\n            return existing\n",
                                  with: "        existing = current()\n        if existing is not None:\n            return existing\n        refresh_hello()\n")
            .replacingOccurrences(of: "        line = sys.stdin.buffer.readline()\n        if not line:\n            break\n",
                                  with: "        line = sys.stdin.buffer.readline()\n        if not line:\n            break\n        redial_if_moved()\n")
    }
    /// The Switchboard's MCP (SwitchboardMCPServer): the delegation shim — same
    /// window announcement, since the host checks the caller is the
    /// Switchboard's tab — on its own port.
    public static let switchboardMCPVsockPort: UInt32 = 5836
    static let switchboardMCPShimGuestPath = "/mnt/bromure-meta/bromure-switchboard-mcp.py"
    static let switchboardMCPConfigGuestPath = "/mnt/bromure-meta/bromure-switchboard-mcp.json"
    static var switchboardMCPShimScript: String {
        delegationMCPShimScript
            .replacingOccurrences(of: "PORT = \(delegationMCPVsockPort)", with: "PORT = \(switchboardMCPVsockPort)")
            .replacingOccurrences(of: "bromure-delegation-mcp", with: "bromure-switchboard-mcp")
            .replacingOccurrences(of: "delegation MCP", with: "switchboard MCP")
    }
    static var switchboardMCPConfigJSON: String {
        let cfg: [String: Any] = ["mcpServers": ["switchboard": [
            "command": "python3", "args": [switchboardMCPShimGuestPath],
            // Loaded up front, not behind ToolSearch (a turn saved).
            "alwaysLoad": true]]]
        let data = (try? JSONSerialization.data(withJSONObject: cfg, options: [.prettyPrinted, .sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
    static let delegationMCPHelloBlock = """
    HERMES = len(sys.argv) > 1 and sys.argv[1] == "--hermes"
    def _hello():
        # Who am I: the tmux window this agent runs in (its pane is in the
        # environment), so the host binds the connection to the session
        # shown there. An explicit argv[1] wins (tests).
        if HERMES:
            # Hermes starts its MCP servers from a gateway that serves every
            # Hermes home, never from the tab: each tab chats in a home of its
            # own, and the bashrc wrapper writes there which window that is.
            home = os.environ.get("HERMES_HOME") or os.path.expanduser("~/.hermes")
            try:
                with open(os.path.join(home, "bromure-window")) as f:
                    v = f.read(16).strip()
            except OSError:
                return ""
            return v if v.startswith("w") and v[1:].isdigit() else ""
        if len(sys.argv) > 1 and sys.argv[1]:
            return sys.argv[1]
        pane = os.environ.get("TMUX_PANE", "")
        if not pane:
            return ""
        try:
            out = subprocess.run(["tmux", "display-message", "-p", "-t", pane, "w#{window_index}"],
                                 capture_output=True, text=True, timeout=5).stdout.strip()
        except Exception:
            return ""
        return out if out.startswith("w") and out[1:].isdigit() else ""
    HELLO = _hello()
    def refresh_hello():
        # Hermes starts this as soon as a new home appears, a moment before
        # the wrapper writes its window there: the first dial waits for it.
        global HELLO
        if HERMES:
            HELLO = _hello()
            waited = 0
            while not HELLO and waited < 25:
                time.sleep(0.2)
                waited += 1
                HELLO = _hello()
    def redial_if_moved():
        if HERMES and _hello() != HELLO:
            s = current()
            if s is not None:
                # shutdown, not just close: it wakes the reader blocked in
                # recv on it, which then moves to the new connection.
                try:
                    s.shutdown(socket.SHUT_RDWR)
                except OSError:
                    pass
                drop(s)
    """
    static var automationMCPClaudeEntry: [String: Any] {
        ["command": "python3", "args": [automationMCPShimGuestPath]]
    }
    /// The task shim, pointed at the automations port (same reconnecting
    /// stdio↔vsock pump). It announces the git branch of the directory the
    /// agent runs in when that's a worktree branch — a repository-watch
    /// scan's findings are tied to their run through it.
    static var automationMCPShimScript: String {
        taskMCPShimScript
            .replacingOccurrences(of: "PORT = \(taskBoardMCPVsockPort)", with: "PORT = \(automationMCPVsockPort)")
            .replacingOccurrences(of: "bromure-task-mcp", with: "bromure-automations-mcp")
            .replacingOccurrences(of: "task-board MCP", with: "automations MCP")
            .replacingOccurrences(of: "import socket, sys, threading, time",
                                  with: "import socket, subprocess, sys, threading, time")
            .replacingOccurrences(of: "HELLO = sys.argv[1] if len(sys.argv) > 1 else \"\"",
                                  with: automationMCPHelloBlock)
    }
    static let automationMCPHelloBlock = """
    def _hello():
        # Which run am I: the worktree branch of the agent's directory (the
        # shim inherits its cwd). Only wt/ branches mean anything to the host.
        if len(sys.argv) > 1 and sys.argv[1]:
            return sys.argv[1]
        try:
            out = subprocess.run(["git", "rev-parse", "--abbrev-ref", "HEAD"],
                                 capture_output=True, text=True, timeout=5).stdout.strip()
        except Exception:
            return ""
        return out if out.startswith("wt/") else ""
    HELLO = _hello()
    """
    static let taskMCPShimGuestPath = "/mnt/bromure-meta/bromure-task-mcp.py"
    /// Host vsock port for the plan-stream channel (plan-stream protocol
    /// v1): guest plan drivers connect here and exchange NDJSON events/
    /// commands with the host's planning UI. One port over from the board
    /// MCP.
    public static let planStreamVsockPort: UInt32 = 5832

    /// `vsock_connect`, as the shims use it: direct, or through agentd's relay
    /// when an OpenShell sandbox refuses AF_VSOCK (bromure-agentd.py §4b).
    static let shimVsockConnect = """
    VSOCK_RELAY = os.environ.get("BROMURE_VSOCK_RELAY") or "/tmp/bromure-vsock.sock"
    def vsock_connect(port):
        # The host's `port` over vsock. Under an OpenShell sandbox the seccomp
        # filter refuses AF_VSOCK (EPERM): then through agentd's relay, which
        # runs outside it (bromure-agentd.py §4b). The bytes are the same.
        try:
            s = socket.socket(getattr(socket, "AF_VSOCK", 40), socket.SOCK_STREAM)
        except OSError as e:
            if e.errno not in (errno.EPERM, errno.EACCES, errno.EAFNOSUPPORT):
                raise
            return vsock_relay_connect(port)
        try:
            s.connect((HOST_CID, port))
        except BaseException:
            s.close()
            raise
        return s
    def vsock_relay_connect(port):
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            s.settimeout(60)
            s.connect(VSOCK_RELAY)
            s.sendall(("bromure-vsock %d\\n" % port).encode())
            line = b""
            while not line.endswith(b"\\n") and len(line) < 256:
                b = s.recv(1)
                if not b:
                    break
                line += b
            if line != b"ok\\n":
                raise ConnectionRefusedError(errno.ECONNREFUSED, "vsock relay: %s"
                                             % (line.decode("utf-8", "replace").strip() or "closed"))
            s.settimeout(None)
            return s
        except BaseException:
            s.close()
            raise
    """

    /// The built-in `browser` MCP server entry (Claude JSON shape): a stdio
    /// shim the agent launches, which pipes JSON-RPC over vsock to the host.
    static var browserMCPClaudeEntry: [String: Any] {
        ["command": "python3", "args": [browserMCPShimGuestPath]]
    }

    /// Guest stdio ⇄ host-vsock shim. The MCP client (claude/codex/grok)
    /// launches this; it connects to the host over vsock and pipes the
    /// agent's stdin/stdout to the host BrowserMCPServer. Kept tiny and
    /// dependency-free (stdlib only).
    ///
    /// RECONNECTS on any vsock drop instead of exiting: MCP clients
    /// (Claude Code) permanently withdraw a stdio server's tools when
    /// its process dies, so this process must survive host-side hiccups
    /// and browser-VM restarts. The host handler is stateless per
    /// request line (no session to re-handshake); at worst one in-flight
    /// request errors per drop and the agent just retries the tool call.
    /// It also retries the INITIAL connect (the host listener can come
    /// up moments after the agent), and only exits once its own stdin
    /// closes (the MCP client shutting the server down on purpose).
    static let browserMCPShimScript = """
    #!/usr/bin/env python3
    # Bromure AC — browser MCP stdio↔vsock shim. Generated; do not edit.
    # Bridges an MCP client's stdio to the host's BrowserMCPServer over
    # vsock, reconnecting on drops so the MCP server never dies with the
    # transport (see SessionDisk.browserMCPShimScript).
    import socket, sys, threading, time
    HOST_CID = socket.VMADDR_CID_HOST if hasattr(socket, "VMADDR_CID_HOST") else 2
    PORT = \(browserMCPVsockPort)
    import errno, os
    \(shimVsockConnect)
    state_lock = threading.Lock()
    conn_lock = threading.Lock()
    sock = None
    stdin_open = True
    reported = False
    def current():
        with state_lock:
            return sock
    def drop(s):
        global sock
        with state_lock:
            if sock is s:
                sock = None
        try:
            s.close()
        except OSError:
            pass
    def ensure_conn():
        # Serialize dials; whoever loses the race reuses the winner's
        # socket. Backoff 0.2s -> 5s, forever while stdin is open.
        global sock, reported
        with conn_lock:
            existing = current()
            if existing is not None:
                return existing
            delay = 0.2
            while stdin_open:
                try:
                    s = vsock_connect(PORT)
                    with state_lock:
                        sock = s
                    return s
                except OSError as e:
                    if not reported:
                        reported = True
                        sys.stderr.write("bromure-browser-mcp: host not reachable yet (%s) — retrying\\n" % e)
                    time.sleep(delay)
                    delay = min(delay * 2, 5.0)
            return None
    def stdin_to_sock():
        global stdin_open
        while True:
            line = sys.stdin.buffer.readline()
            if not line:
                break
            while True:
                s = current() or ensure_conn()
                if s is None:
                    return
                try:
                    s.sendall(line)
                    break
                except OSError:
                    drop(s)
        stdin_open = False
        s = current()
        if s is not None:
            try:
                s.shutdown(socket.SHUT_WR)
            except OSError:
                pass
    threading.Thread(target=stdin_to_sock, daemon=True).start()
    while True:
        s = current() or ensure_conn()
        if s is None:
            break
        try:
            chunk = s.recv(65536)
        except OSError:
            chunk = b""
        if not chunk:
            drop(s)
            if not stdin_open:
                break
            time.sleep(0.2)
            continue
        sys.stdout.buffer.write(chunk)
        sys.stdout.buffer.flush()

    """

    /// The task-board twin of `browserMCPShimScript`: same reconnecting
    /// stdio↔vsock bridge, two differences — the port, and a
    /// "bromure-hello <branch>" line sent after every (re)connect so the
    /// host can bind the connection to its coding task. The branch arrives
    /// as argv[1], baked into the per-run --mcp-config by agentd.
    static let taskMCPShimScript = """
    #!/usr/bin/env python3
    # Bromure AC — task-board MCP stdio↔vsock shim. Generated; do not edit.
    # Sibling of bromure-browser-mcp.py (see SessionDisk.taskMCPShimScript).
    import socket, sys, threading, time
    HOST_CID = socket.VMADDR_CID_HOST if hasattr(socket, "VMADDR_CID_HOST") else 2
    PORT = \(taskBoardMCPVsockPort)
    import errno, os
    \(shimVsockConnect)
    HELLO = sys.argv[1] if len(sys.argv) > 1 else ""
    state_lock = threading.Lock()
    conn_lock = threading.Lock()
    sock = None
    stdin_open = True
    reported = False
    def current():
        with state_lock:
            return sock
    def drop(s):
        global sock
        with state_lock:
            if sock is s:
                sock = None
        try:
            s.close()
        except OSError:
            pass
    def ensure_conn():
        # Serialize dials; whoever loses the race reuses the winner's
        # socket. Backoff 0.2s -> 5s, forever while stdin is open.
        global sock, reported
        with conn_lock:
            existing = current()
            if existing is not None:
                return existing
            delay = 0.2
            while stdin_open:
                try:
                    s = vsock_connect(PORT)
                    if HELLO:
                        s.sendall(("bromure-hello %s\\n" % HELLO).encode())
                    with state_lock:
                        sock = s
                    return s
                except OSError as e:
                    if not reported:
                        reported = True
                        sys.stderr.write("bromure-task-mcp: host not reachable yet (%s) — retrying\\n" % e)
                    time.sleep(delay)
                    delay = min(delay * 2, 5.0)
            return None
    def stdin_to_sock():
        global stdin_open
        while True:
            line = sys.stdin.buffer.readline()
            if not line:
                break
            while True:
                s = current() or ensure_conn()
                if s is None:
                    return
                try:
                    s.sendall(line)
                    break
                except OSError:
                    drop(s)
        stdin_open = False
        s = current()
        if s is not None:
            try:
                s.shutdown(socket.SHUT_WR)
            except OSError:
                pass
    threading.Thread(target=stdin_to_sock, daemon=True).start()
    while True:
        s = current() or ensure_conn()
        if s is None:
            break
        try:
            chunk = s.recv(65536)
        except OSError:
            chunk = b""
        if not chunk:
            drop(s)
            if not stdin_open:
                break
            time.sleep(0.2)
            continue
        sys.stdout.buffer.write(chunk)
        sys.stdout.buffer.flush()

    """

    /// Serialize MCP servers into Claude Code's ~/.claude.json format.
    /// `fakes` maps server name → (envVarName, fake token). When present
    /// the fake is set as an env var value so the real token never
    /// reaches the VM; the MITM proxy swaps it on the wire. The built-in
    /// `browser` server is included unless the workspace's browser is
    /// turned off (`browser: false`).
    static func claudeCodeMCPConfig(
        servers: [MCPServer],
        fakes: [String: (envVar: String, fake: String)] = [:],
        browser: Bool = true
    ) -> String {
        var mcpServers: [String: Any] = [
            "automations": automationMCPClaudeEntry,
            "infrastructure": kubeMCPClaudeEntry,
            "delegation": delegationMCPClaudeEntry,
            "display": displayMCPClaudeEntry,
        ]
        if browser { mcpServers["browser"] = browserMCPClaudeEntry }
        for server in servers {
            // Raw JSON mode: parse and use as-is (allows OAuth blocks,
            // custom fields, or any config shape the form can't express).
            // Skip raw JSON if a fake token is available — the structured
            // path handles token injection; raw JSON can't.
            if !server.rawJSON.isEmpty, fakes[server.name] == nil,
               let data = server.rawJSON.data(using: .utf8),
               let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                mcpServers[server.name] = raw
                continue
            }
            var entry: [String: Any] = [:]
            var env = server.environment.filter(\.isUsable)
                .reduce(into: [String: String]()) { $0[$1.name] = $1.value }
            switch server.transport {
            case .stdio:
                entry["command"] = server.command
                if !server.arguments.isEmpty {
                    entry["args"] = server.arguments
                }
            case .http:
                entry["type"] = "http"
                entry["url"] = server.url
                // OAuth-brokered servers: proxy injects the real
                // Authorization header transparently — no auth fields
                // in the config. Static bearer tokens still use the
                // env var path.
                if server.oauthState == nil {
                    if let swap = fakes[server.name] {
                        if !swap.envVar.isEmpty {
                            entry["bearerTokenEnvVar"] = swap.envVar
                            env[swap.envVar] = swap.fake
                        }
                    } else if !server.bearerTokenEnvVar.isEmpty {
                        entry["bearerTokenEnvVar"] = server.bearerTokenEnvVar
                    }
                }
            }
            if !env.isEmpty {
                entry["env"] = env
            }
            mcpServers[server.name] = entry
        }
        let root: [String: Any] = ["mcpServers": mcpServers]
        guard let data = try? JSONSerialization.data(
            withJSONObject: root, options: [.prettyPrinted, .sortedKeys]
        ), let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }

    /// Codex `~/.codex/config.toml` top matter that points Codex at the
    /// on-host engine. `wire_api = "responses"` — Codex's native Responses
    /// API, which vllm-mlx serves at /v1/responses (verified working).
    /// Top-level keys come first so it stays valid TOML when the MCP
    /// `[mcp_servers.*]` tables are appended after it.
    static func codexLocalProviderTOML(model: String, contextWindow: Int) -> String {
        // Cap Codex's context window to the active local model's real size. Codex
        // can't find the `bromure-local` sentinel in its model registry, so it
        // warns and uses fallback metadata (a generic 272k window); model_context_
        // window pins it to what the model actually supports (e.g. 40k for an 8B).
        // The warning itself is unavoidable for an unknown slug, and is harmless:
        // the fallback is non-reasoning with default tools, which suits a local
        // model better than masquerading as a known (reasoning) Codex model would.
        // (model_max_output_tokens is NOT a Codex config key — it's ignored.)
        return """
        # Generated by Bromure AC — local inference provider.
        check_for_update_on_startup = false
        model = \(tomlQuote(model))
        model_provider = "bromure-local"
        model_context_window = \(contextWindow)

        [model_providers.bromure-local]
        name = "Bromure Local"
        base_url = "https://\(InferenceService.localMitmHost)/v1"
        wire_api = "responses"
        env_key = "OPENAI_API_KEY"

        """
    }

    /// Grok `~/.grok/config.toml` fragment mapping grok's default model id
    /// (`grok-build`) to the served repo. The guest init APPENDS this (grok's
    /// config already has [cli]/[ui]); the sentinel markers let re-boots strip
    /// the prior block so it stays idempotent. Per grok's "Custom Models"
    /// docs: when `model` is set on a `[model.*]` entry, that value is the id
    /// sent to the API, so grok-build → the served repo.
    static func grokLocalModelMapTOML(model: String) -> String {
        """
        # >>> bromure-local
        [model.grok-build]
        model = \(tomlQuote(model))
        # <<< bromure-local
        """
    }

    /// Status hooks for Kimi Code — its `[[hooks]]` events mirror Claude
    /// Code's hook names, and the commands reuse the same reporter script
    /// `prepareHomeDirectory` writes for Claude. Stop doubles as the
    /// automation done signal.
    static let kimiHooksTOML = """
    [[hooks]]
    event = "UserPromptSubmit"
    command = "/home/ubuntu/.bromure/agent-status.sh working"

    [[hooks]]
    event = "PreToolUse"
    command = "/home/ubuntu/.bromure/agent-status.sh working"

    [[hooks]]
    event = "Stop"
    command = "/home/ubuntu/.bromure/agent-status.sh done"

    [[hooks]]
    event = "PermissionRequest"
    command = "/home/ubuntu/.bromure/agent-status.sh needsInput"

    # Answered: back to work (else "needs you" until the turn ends).
    [[hooks]]
    event = "PermissionResult"
    command = "/home/ubuntu/.bromure/agent-status.sh working"

    # A turn the provider refused fires StopFailure, not Stop: the user's to fix.
    [[hooks]]
    event = "StopFailure"
    command = "/home/ubuntu/.bromure/agent-status.sh needsInput"

    # Esc: no Stop follows. Idle, not done: the turn didn't finish.
    [[hooks]]
    event = "Interrupt"
    command = "/home/ubuntu/.bromure/agent-status.sh idle"

    # Agent-to-agent traffic (our own delegation MCP to the host) never
    # waits on an approval. Kimi matches a rule's pattern (picomatch) against
    # the tool's qualified name, mcp__<server>__<tool>: a bare server name
    # matches nothing; the glob does. NOTE: Kimi Code 2.1.1 (and 0.43.x)
    # parses and validates these rules but never loads them into its
    # permission gate (nothing calls its rules service's addRules), so they
    # take effect only on a Kimi that wires them up.
    [[permission.rules]]
    decision = "allow"
    pattern = "mcp__delegation__*"

    # The same server where a folder declares it under its project name.
    [[permission.rules]]
    decision = "allow"
    pattern = "mcp__bromure-delegation__*"

    # Showing the user a picture or a chart needs no approval either.
    [[permission.rules]]
    decision = "allow"
    pattern = "mcp__display__*"

    # A Switchboard's own tools (only its tab has the server) — Claude's
    # Switchboard runs them unprompted (--allowedTools mcp__switchboard).
    [[permission.rules]]
    decision = "allow"
    pattern = "mcp__switchboard__*"

    """

    /// Open-platform provider entry for token-mode Kimi: config.toml is the
    /// ONLY place kimi reads provider credentials from (shell env vars are
    /// deliberately ignored by the CLI), so the fake key lands here and the
    /// proxy swaps it on requests to api.moonshot.ai.
    static func kimiTokenProviderTOML(fakeKey: String) -> String {
        """

        [providers.kimi]
        type = "kimi"
        base_url = "https://api.moonshot.ai/v1"
        api_key = \(tomlQuote(fakeKey))

        """
    }

    /// The `omp-config.yml` overlay staged for every omp launch (the bashrc
    /// `omp()` wrapper passes it as `--config`). Three jobs:
    ///
    ///  • `browser.enabled: false` — omp filters browser-automation MCP servers
    ///    while its built-in browser tool is on, cutting the agent off from the
    ///    embedded browser pane.
    ///  • `setupVersion` — skips omp's first-run onboarding wizard (Bromure
    ///    manages provider + model, so it's never appropriate). A high value
    ///    keeps it skipped across omp version bumps.
    ///  • `enabledModels` — scope omp's model universe to the provider this
    ///    workspace configured it for, so NO role ever silently falls back to a
    ///    cloud model whose key is only present for a sibling agent. A workspace
    ///    can enable several agents (e.g. Claude on Anthropic + omp on a local
    ///    model), so `api_key.env` exports ANTHROPIC_API_KEY alongside omp's own
    ///    key. omp reads whatever provider keys it sees and, whenever
    ///    `modelRoles.default` can't be resolved — most often a cold custom
    ///    server whose `/v1/models` probe hasn't landed yet — picks a
    ///    *credentialed* provider as its default, quietly running (and billing)
    ///    on Anthropic instead of the local model the user chose. A `default`
    ///    pin alone doesn't stop this (the fallback fires when the pin itself
    ///    can't resolve), and `enabledProviders` doesn't gate the fallback
    ///    either; only an `enabledModels` glob does (all verified live against
    ///    omp 18.2.x). `web`/`local` (omp's own search + tts/stt providers) stay
    ///    enabled so those tools keep working.
    ///  • `modelRoles.default` — pins the model even for a bare `omp` (no
    ///    `--model`); the overlay overrides omp's persisted `config.yml` value,
    ///    while an explicit `--model` still wins over both. Cloud providers
    ///    fuzzy-match the bare model; local/custom need the `bromure/` qualifier.
    ///
    /// Pure (no I/O) so it's unit-tested — see `OmpAgentTests`.
    ///
    /// `extraProviders`: the other providers configured in Settings → Models
    /// (omp's slug for each — `zai`, `bromure-openrouter`…), enabled next to
    /// its own so its picker offers them (issue #37); the guest adds the
    /// providers the user defined in omp's models.yml. The default stays
    /// pinned to the assigned model.
    static func ompConfigOverlay(authMode: Profile.AuthMode,
                                 provider: Profile.OmpProvider,
                                 modelName: String,
                                 extraProviders: [String] = []) -> String {
        // A local model (on-device engine or a custom OpenAI-compatible server)
        // is served under the `bromure` provider written into models.yml; a
        // cloud omp uses its own provider slug (which equals the raw case name).
        let local = (authMode == .local || provider == .custom)
        let providerSlug = local ? "bromure" : provider.rawValue
        var overlay = "# Generated by Bromure AC; do not edit.\n"
            + "browser.enabled: false\n"
            + "setupVersion: 99\n"
            + "enabledModels:\n"
            + "  - \"\(providerSlug)/*\"\n"
            + extraProviders.filter { $0 != providerSlug }.map { "  - \"\($0)/*\"\n" }.joined()
            + "  - \"web/*\"\n"
            + "  - \"local/*\"\n"
        // Every built-in provider omp isn't configured for is DISABLED: omp
        // otherwise polls ~a dozen model catalogs on each launch (real keys
        // swapped in for any provider whose env var it sees), and lists their
        // models in /model. disabledProviders is the one switch that gates
        // both discovery and selection (verified in omp 18.6.1's
        // model-registry). The guest merge drops any name the user defined
        // in omp's own models.yml from this list.
        let keep = Set([providerSlug, "web", "local"] + extraProviders)
        overlay += "disabledProviders:\n"
            + ompBuiltInProviders.filter { !keep.contains($0) }.map { "  - \"\($0)\"\n" }.joined()
        // No update / plugin-marketplace polling (npm) and no "Update
        // Available" banner: omp is baked into the image and Bromure updates
        // it, so `omp update` in a session is never the right advice.
        overlay += "startup:\n  checkUpdate: false\n"
            + "marketplace:\n  autoUpdate: \"off\"\n"
        if modelName != "default", !modelName.isEmpty {
            let qualify = local && !modelName.contains("/")
            let role = qualify ? "bromure/\(modelName)" : modelName
            overlay += "modelRoles:\n  default: \(role)\n"
        }
        return overlay
    }

    /// omp's built-in providers (omp 18.6.1: pi-catalog's model-manager
    /// descriptors + bundled/models.dev catalog providers + the special
    /// OAuth-discovered ones), minus `web`/`local` (its search and tts/stt
    /// tools). An id a later omp drops is ignored; one it adds stays enabled
    /// until listed here, but `enabledModels` still hides its models.
    /// Meta-share file listing the env vars the omp() wrapper unsets.
    static let ompEnvUnsetMetaFile = "omp-env-unset"

    /// Meta-share files for Hermes Agent: the settings the bashrc `hermes()`
    /// wrapper applies to ~/.hermes/config.yaml, and the key variables it
    /// unsets for Hermes alone.
    static let hermesSettingsMetaFile = "hermes-settings.json"
    static let hermesEnvUnsetMetaFile = "hermes-env-unset"
    static let hermesKeyVarMetaFile = "hermes-key-var"
    /// The variable carrying Hermes's (stand-in) provider key in the guest.
    static let hermesKeyVariable = Profile.Tool.hermesKeyVariable

    /// Hermes's own id for each provider it reaches natively.
    static func hermesProviderID(_ p: Profile.OmpProvider) -> String {
        switch p {
        case .anthropic: return "anthropic"
        case .openai:    return "openai-api"
        case .xai:       return "xai"
        case .zai:       return "zai"
        case .custom:    return "custom"
        case .nous:      return "nous"
        }
    }

    /// Whether this workspace's Hermes runs on its Nous Portal sign-in: the
    /// Models pane switched it to Nous, or the workspace picked Hermes's
    /// subscription (Nous is its only one). Never in local mode.
    static func hermesUsesNous(_ profile: Profile) -> Bool {
        guard let spec = profile.allToolSpecs.first(where: { $0.tool == .hermes }) else { return false }
        return hermesUsesNous(spec)
    }

    static func hermesUsesNous(_ spec: Profile.ToolSpec) -> Bool {
        guard spec.tool == .hermes, spec.authMode != .local else { return false }
        return spec.authMode == .subscription || spec.effectiveOmpProvider == .nous
    }

    /// The variable Hermes reads its provider key from ("" on Nous: a
    /// sign-in, kept in auth.json — no key at all).
    static func hermesKeyVar(_ spec: Profile.ToolSpec) -> String {
        if hermesUsesNous(spec) { return "" }
        return (spec.authMode == .local || spec.effectiveOmpProvider == .custom)
            ? "OPENAI_API_KEY" : spec.effectiveOmpProvider.apiKeyEnvVar
    }

    /// What Hermes runs on in this workspace, as the `model.*` keys of its
    /// config.yaml (`provider`, `default` when a model is chosen, and for a
    /// custom endpoint or the local engine `base_url` + `key_env`), plus
    /// `adopt_external_logins: false` -- left on, Hermes borrows Claude
    /// Code's and Codex's logins in the VM (a subscription used outside its
    /// own agent). nil: the workspace has no Hermes. Pure -- see
    /// `HermesAgentTests`.
    static func hermesSettings(profile: Profile) -> [String: Any]? {
        guard let spec = profile.allToolSpecs.first(where: { $0.tool == .hermes }) else { return nil }
        let chosen = spec.ompModel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var model: [String: String] = [:]
        if spec.authMode == .local {
            model["provider"] = "custom"
            model["base_url"] = "https://\(InferenceService.localMitmHost)/v1"
            model["key_env"] = "OPENAI_API_KEY"
            let local = chosen.isEmpty ? (profile.localAgentModelName ?? spec.localModelID ?? "") : chosen
            if !local.isEmpty { model["default"] = local }
        } else if hermesUsesNous(spec) {
            // The Portal's own base URL comes with the login (auth.json).
            model["provider"] = hermesProviderID(.nous)
            if !chosen.isEmpty { model["default"] = chosen }
        } else {
            let prov = spec.effectiveOmpProvider
            model["provider"] = hermesProviderID(prov)
            if prov == .custom {
                let base = spec.ompBaseURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !base.isEmpty else { return nil }
                model["base_url"] = base
                model["key_env"] = "OPENAI_API_KEY"
            }
            if !chosen.isEmpty { model["default"] = chosen }
        }
        // The variable Hermes reads its provider's key from: the wrapper sets
        // it from `hermesKeyVariable` for the launch.
        // The status hook + transcript mirror (`Profile.hermesHookScript`),
        // registered and approved by the bashrc's apply.
        let hooks: [String: Any] = ["command": Profile.hermesHookGuestPath,
                                    "events": Profile.hermesHookEvents]
        return ["model": model, "adopt_external_logins": false, "key_var": hermesKeyVar(spec), "hooks": hooks]
    }

    /// Provider key variables in the shared guest env that Hermes must not
    /// see: it reads every provider key it finds (and falls back across
    /// them), so a sibling agent's key would let it run -- and bill -- on a
    /// provider the workspace didn't give it. Everything but the variable
    /// its own provider reads. Integration keys (web search, image
    /// generation, …) stay. Pure -- see `HermesAgentTests`.
    static func hermesHiddenKeyEnvVars(profile: Profile) -> [String] {
        guard let spec = profile.allToolSpecs.first(where: { $0.tool == .hermes }) else { return [] }
        let used = hermesKeyVar(spec)
        var all: [String] = []
        for v in Profile.Tool.allCases.map(\.apiKeyEnvVar)
            + Profile.OmpProvider.allCases.map(\.apiKeyEnvVar)
            + ["ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_TOKEN", "CLAUDE_CODE_OAUTH_TOKEN", "MOONSHOT_API_KEY",
               "KIMI_API_KEY", "OPENROUTER_API_KEY", "GLM_API_KEY", "Z_AI_API_KEY", "NOUS_API_KEY",
               "AWS_BEARER_TOKEN_BEDROCK"]
        where !v.isEmpty && !all.contains(v) && v != used {
            all.append(v)
        }
        return all
    }

    static let ompBuiltInProviders: [String] = [
        "abliteration", "aiand", "aimlapi", "alibaba-coding-plan", "alibaba-token-plan",
        "amazon-bedrock", "anthropic", "azure", "baseten", "bedrock-mantle", "cerebras",
        "charm-hyper", "cline-pass", "cloudflare-ai-gateway", "commandcode", "coreweave",
        "cursor", "deepinfra", "deepseek", "devin", "factory-droid", "firepass", "fireworks",
        "github-copilot", "gitlab-duo", "gitlab-duo-agent", "gmi-cloud", "google",
        "google-antigravity", "google-gemini-cli", "google-vertex", "groq", "helmcode",
        "huggingface", "kilo", "kimi-code", "litellm", "lm-studio", "meta", "minimax",
        "minimax-cn", "minimax-code", "minimax-code-cn", "mistral", "moonshot", "muse-code",
        "nanogpt", "novita", "nvidia", "ollama", "ollama-cloud", "openai", "openai-codex",
        "opencode-go", "opencode-zen", "openrouter", "qianfan", "qwen-portal", "sakana",
        "siliconflow", "siliconflow-cn", "singularityapi-dev", "singularityapi-tech",
        "stepfun", "synthetic", "together", "typesafe", "umans", "venice",
        "vercel-ai-gateway", "vllm", "wafer-serverless", "xai", "xai-oauth", "xiaomi",
        "xiaomi-token-plan-ams", "xiaomi-token-plan-cn", "xiaomi-token-plan-sgp",
        "yolo-auto", "zai", "zenmux", "zhipu-coding-plan",
    ]

    /// Provider key env vars present in the shared guest env (exported for a
    /// sibling agent, or a registered provider) that omp must NOT see: every
    /// agent/provider key var except the ones omp's configured providers
    /// read. The bashrc `omp()` wrapper `env -u`s them, so omp can neither
    /// poll those providers' catalogs with the real (swapped) key nor fall
    /// back onto them. Pure — see `OmpAgentTests`.
    static func ompHiddenKeyEnvVars(profile: Profile) -> [String] {
        guard let omp = profile.allToolSpecs.first(where: { $0.tool == .omp }) else { return [] }
        var used: Set<String> = []
        if omp.authMode == .local || omp.effectiveOmpProvider == .custom {
            used.insert("OPENAI_API_KEY")   // models.yml `bromure` apiKey
        } else {
            used.insert(omp.effectiveOmpProvider.apiKeyEnvVar)
        }
        for extra in profile.ompExtraProviders { used.insert(extra.envVar) }
        var all: [String] = []
        for v in Profile.Tool.allCases.map(\.apiKeyEnvVar)
            + Profile.OmpProvider.allCases.map(\.apiKeyEnvVar)
            + ["ANTHROPIC_AUTH_TOKEN", "MOONSHOT_API_KEY", "KIMI_API_KEY", "OPENROUTER_API_KEY"]
        where !v.isEmpty && !all.contains(v) && !used.contains(v) {
            all.append(v)
        }
        return all
    }

    /// The guest env exports that pin a Kimi **subscription** to the CLI's
    /// international (`global`) region — empty for any other configuration.
    ///
    /// The `@moonshot-ai/kimi-code` CLI defaults to the mainland-China region
    /// (`auth.kimi.com` / `api.kimi.com`), which rejects a non-China account.
    /// `KIMI_CODE_OAUTH_HOST` / `KIMI_CODE_BASE_URL` are its own authoritative
    /// region override (verified live), so setting them makes `kimi login`'s
    /// device flow hit `auth.kimi.ai` (in the registration VM) and the managed
    /// API calls hit `api.kimi.ai/coding` (in every session). Token (moonshot
    /// API-key) mode is left alone — it already uses the international
    /// `api.moonshot.ai`. The host side (refresh + proxy swap) follows the same
    /// hosts via ``KimiRegion``. Pure so it's unit-tested (see KimiAgentTests).
    static func kimiRegionEnvExports(for profile: Profile) -> [String] {
        guard profile.allToolSpecs.contains(where: { $0.tool == .kimi && $0.authMode == .subscription })
        else { return [] }
        return [
            "export KIMI_CODE_OAUTH_HOST=https://\(KimiRegion.oauthHost)",
            "export KIMI_CODE_BASE_URL=\(KimiRegion.baseURL)",
        ]
    }

    /// omp `~/.omp/agent/models.yml` declaring one OpenAI-compatible provider
    /// (`bromure`) at `base` serving `model`. Used for the `.custom` provider
    /// and local-inference modes; the guest init copies it into place.
    /// Schema per omp v18 (validated live against 18.0.8): `api` must name a
    /// wire (`openai-completions` = the /v1/chat/completions shape both the
    /// built-in engine and external vLLM/Ollama serve), and `apiKey` names
    /// the env var the key resolves from — the per-VM EngineKey SessionDisk
    /// exports as OPENAI_API_KEY, which the proxy needs to identify the
    /// workspace (so `auth: none` is not an option).
    ///
    /// Reasoning models need `reasoning: true` AND a `thinking` block: omp
    /// clamps its session thinking level against `thinking.efforts`, and a
    /// bare `reasoning: true` resolves to an EMPTY effort list → level Off →
    /// the TUI hides the thinking block even though `delta.reasoning` chunks
    /// stream in fine (verified live against omp 18.0.8). The engine treats
    /// thinking as binary and ignores the effort value, so the tiers only
    /// drive omp's effort UI.
    static func ompModelsYAML(base: String, model: String,
                              contextWindow: Int? = nil,
                              vision: Bool = false,
                              reasoning: Bool = false,
                              extras: [Profile.OmpExtraProvider] = []) -> String {
        ompModelsYAML(providers: [OmpYAMLProvider(
            name: "bromure", base: base, apiKeyEnv: "OPENAI_API_KEY",
            models: [OmpYAMLModel(id: model, contextWindow: contextWindow,
                                  vision: vision, reasoning: reasoning)])]
            + extras.compactMap(OmpYAMLProvider.init(extra:)))
    }

    /// One provider entry in omp's models.yml.
    struct OmpYAMLProvider {
        var name: String
        var base: String
        /// The env var omp reads the key from.
        var apiKeyEnv: String
        var models: [OmpYAMLModel]

        init(name: String, base: String, apiKeyEnv: String, models: [OmpYAMLModel]) {
            self.name = name; self.base = base; self.apiKeyEnv = apiKeyEnv; self.models = models
        }
        /// An OpenAI-compatible provider omp isn't on (a native one needs no entry).
        init?(extra: Profile.OmpExtraProvider) {
            guard let base = extra.baseURL, !extra.models.isEmpty else { return nil }
            self.init(name: extra.yamlName, base: base, apiKeyEnv: extra.envVar,
                      models: extra.models.map { OmpYAMLModel(id: $0) })
        }
    }
    struct OmpYAMLModel {
        var id: String
        var contextWindow: Int? = nil
        var vision = false
        var reasoning = false
    }

    /// Bromure's providers sit between these lines in omp's models.yml; the
    /// guest swaps that block in at each launch and keeps everything else
    /// (providers the user added in omp) as it is.
    static let ompManagedBegin = "# >>> bromure-managed (rewritten at every launch; providers outside this block are yours)"
    static let ompManagedEnd = "# <<< bromure-managed"

    static func ompModelsYAML(providers: [OmpYAMLProvider]) -> String {
        var lines = ["# Generated by Bromure AC; do not edit.", "providers:", "  " + ompManagedBegin]
        for p in providers {
            lines += ["  \(p.name):",
                      "    api: openai-completions",
                      "    baseUrl: \(yamlQuote(p.base))",
                      "    apiKey: \(p.apiKeyEnv)",
                      "    models:"]
            for m in p.models {
                lines += ["      - id: \(yamlQuote(m.id))", "        name: \(yamlQuote(m.id))"]
                if let c = m.contextWindow { lines.append("        contextWindow: \(c)") }
                if m.vision { lines.append("        input: [\"text\", \"image\"]") }
                if m.reasoning {
                    lines += ["        reasoning: true",
                              "        thinking:",
                              "          mode: \"effort\"",
                              "          efforts: [\"low\", \"medium\", \"high\"]"]
                }
            }
        }
        lines.append("  " + ompManagedEnd)
        return lines.joined(separator: "\n") + "\n"
    }

    /// Metadata of the profile's active local model on a custom engine: the
    /// probed/cached server values (a first boot against an unprobed server
    /// does one 1.5s-capped synchronous probe; the launch-path probe heals
    /// the cache after that). nil for the built-in engine or no model.
    static func localModelMeta(profile: Profile) -> ExternalEngine.ModelMeta? {
        guard let id = profile.activeModelID, !id.isEmpty,
              let base = profile.localEngineBaseURL else { return nil }
        if let m = EngineModelMeta.meta(base: base, model: id) { return m }
        return EngineModelMeta.refresh(base: base, apiKey: profile.localEngineAPIKey,
                                       model: id, waitUpTo: 1.5)
    }

    /// The context window staged in omp's models.yml on the local route: the
    /// value on omp's own Models row (what Settings shows), else the shared
    /// local model's. One source for both, so they never disagree.
    static func ompLocalContext(profile: Profile) -> Int {
        if let c = profile.ompContextWindow, c > 0 { return c }
        return localModelContext(profile: profile)
    }

    /// Context window of the profile's active local model: the catalog's
    /// number for built-in models; the probed/cached server value for a
    /// custom engine. 128k when nothing better is known.
    static func localModelContext(profile: Profile) -> Int {
        if let set = profile.localModelContextWindow, set > 0 { return set }
        guard let id = profile.activeModelID, !id.isEmpty else { return 128_000 }
        if profile.localEngineBaseURL != nil {
            return localModelMeta(profile: profile)?.context ?? 128_000
        }
        return CatalogStore.shared.resolve(id)?.context ?? 128_000
    }

    /// Minimal YAML scalar quoting (double-quote + escape backslash/quote).
    static func yamlQuote(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// Serialize MCP servers into Codex's ~/.codex/config.toml format.
    static func codexMCPConfig(
        servers: [MCPServer],
        fakes: [String: (envVar: String, fake: String)] = [:],
        browser: Bool = true
    ) -> String {
        var lines: [String] = ["# Generated by Bromure AC; do not edit.", ""]
        if browser {
            lines += [
                "[mcp_servers.browser]",
                "command = \"python3\"",
                "args = [\(tomlQuote(browserMCPShimGuestPath))]",
                "",
            ]
        }
        lines += [
            "[mcp_servers.automations]",
            "command = \"python3\"",
            "args = [\(tomlQuote(automationMCPShimGuestPath))]",
            "",
            "[mcp_servers.infrastructure]",
            "command = \"python3\"",
            "args = [\(tomlQuote(kubeMCPShimGuestPath))]",
            "",
            "[mcp_servers.delegation]",
            "command = \"python3\"",
            "args = [\(tomlQuote(delegationMCPShimGuestPath))]",
            // Codex starts MCP servers with a filtered environment: without
            // these the shim can't name its tmux window, the host can't tell
            // which session is calling, and every call is refused ("no
            // Bromure session identity"). TMUX too: `tmux display-message`
            // finds its server through it.
            "env_vars = [\"TMUX\", \"TMUX_PANE\"]",
            // Agent-to-agent traffic never waits on an approval prompt.
            "default_tools_approval_mode = \"approve\"",
            "",
            "[mcp_servers.display]",
            "command = \"python3\"",
            "args = [\(tomlQuote(displayMCPGuestPath))]",
            "default_tools_approval_mode = \"approve\"",
        ]
        for server in servers {
            // Raw JSON servers are written to Claude Code config only;
            // TOML can't represent arbitrary JSON shapes.
            if !server.rawJSON.isEmpty { continue }
            lines.append("")
            lines.append("[mcp_servers.\(tomlKey(server.name))]")
            switch server.transport {
            case .stdio:
                lines.append("command = \(tomlQuote(server.command))")
                if !server.arguments.isEmpty {
                    let args = server.arguments.map { tomlQuote($0) }.joined(separator: ", ")
                    lines.append("args = [\(args)]")
                }
            case .http:
                lines.append("url = \(tomlQuote(server.url))")
                if server.oauthState == nil {
                    if let swap = fakes[server.name], !swap.envVar.isEmpty {
                        lines.append("bearer_token_env_var = \(tomlQuote(swap.envVar))")
                    } else if !server.bearerTokenEnvVar.isEmpty {
                        lines.append("bearer_token_env_var = \(tomlQuote(server.bearerTokenEnvVar))")
                    }
                }
            }
            var env = server.environment.filter(\.isUsable)
                .reduce(into: [String: String]()) { $0[$1.name] = $1.value }
            if let swap = fakes[server.name], !swap.envVar.isEmpty {
                env[swap.envVar] = swap.fake
            }
            if !env.isEmpty {
                lines.append("")
                lines.append("[mcp_servers.\(tomlKey(server.name)).env]")
                for (k, v) in env.sorted(by: { $0.key < $1.key }) {
                    lines.append("\(k) = \(tomlQuote(v))")
                }
            }
            if let t = server.startupTimeoutSec {
                lines.append("startup_timeout_sec = \(t)")
            }
            if let t = server.toolTimeoutSec {
                lines.append("tool_timeout_sec = \(t)")
            }
        }
        lines.append("")
        return lines.joined(separator: "\n")
    }

    private static func tomlQuote(_ s: String) -> String {
        let escaped = s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    private static func tomlKey(_ s: String) -> String {
        let safe = s.lowercased()
            .replacingOccurrences(of: " ", with: "-")
            .filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        return safe.isEmpty ? "server" : safe
    }

    /// Coerce an arbitrary profile name into a valid POSIX hostname.
    /// Lower-cases, **drops** every char outside `[a-z0-9-]`, strips
    /// leading/trailing hyphens, caps at 32 chars. Empty inputs fall
    /// back to `bromure`.
    ///
    /// "Renaud's Mac" → "renaudsmac"; "My Profile!" → "myprofile" —
    /// dropping is more readable than replacing every special char
    /// with a hyphen and ending up with run-on dashes.
    static func sanitizeHostname(_ name: String) -> String {
        let allowed: Set<Character> = Set("abcdefghijklmnopqrstuvwxyz0123456789-")
        var s = String(name.lowercased().filter { allowed.contains($0) })
        while s.hasPrefix("-") { s.removeFirst() }
        while s.hasSuffix("-") { s.removeLast() }
        if s.isEmpty { s = "bromure" }
        if s.count > 32 { s = String(s.prefix(32)) }
        // Hostname must start with an alphanumeric (RFC 1123).
        if let first = s.first, !first.isLetter && !first.isNumber {
            s = "x" + s
        }
        return s
    }

    /// Host backingScaleFactor (1 on a regular display, 2 on Retina).
    /// MainActor because NSScreen access requires it.
    @MainActor
    private static func detectDisplayScale() -> Int {
        if let screen = NSScreen.main {
            return Int(screen.backingScaleFactor)
        }
        return 2
    }

    public func cleanupMetadataShare() {
        if let tmp = metadataDirectory {
            try? fm.removeItem(at: tmp)
        }
        metadataDirectory = nil
        if let tmp = outboxDirectory {
            try? fm.removeItem(at: tmp)
        }
        outboxDirectory = nil
    }

    /// Drop the saved-state file (if any). Called on full shutdown so
    /// the next launch boots fresh, and from `resetDisk` so a wiped
    /// disk image isn't paired with a stale RAM snapshot.
    public func clearSavedState() {
        try? fm.removeItem(at: savedStateURL)
        try? fm.removeItem(at: savedStateURL.appendingPathExtension("json"))
        // tabs.json is only meaningful paired with a saved RAM
        // snapshot — without one the recorded UUIDs reference
        // kittys that no longer exist on a fresh boot.
        try? fm.removeItem(at: tabsURL)
    }

    /// Build the writable outbox dir for this launch. World-writable so
    /// the guest's `ubuntu` user (UID 1000) can write to it regardless of
    /// how virtiofs maps host UID 501.
    ///
    /// Same stable-path + inode-preservation rationale as
    /// `prepareMetadataShare()`: the directory is reused in place and
    /// only its contents are cleared (on fresh boot / reboot), never
    /// removed+recreated. See `clearContents` for the inode-swap race
    /// this avoids — on the reboot relaunch the just-stopped VM's
    /// virtiofs daemon is still releasing its handles, and swapping
    /// the inode out from under it left the new guest's first kitty
    /// wedged on a black screen until a second reboot.
    public func prepareOutboxDirectory(forRestore: Bool = false) throws -> URL {
        let tmp = store.profileDirectory(for: profile)
            .appendingPathComponent("outbox", isDirectory: true)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: NSNumber(value: 0o777)])
        if !forRestore {
            clearContents(of: tmp)
        } else {
            // On restore the outbox is intentionally preserved (the resumed
            // guest's live processes + the just-stopped VM's still-draining
            // virtiofs daemon — see clearContents). But one-shot guest→host
            // *event* files (closed-<uuid> / diag-<uuid>) are stale by
            // definition on a new launch, and restored tabs reuse their
            // UUIDs — so a leftover closed-* reads as "the user closed this
            // tab" and powers the VM off right after it resumes. Purge just
            // those; leave the live roster (tabs-alive.txt) and host commands.
            purgeStaleEvents(in: tmp)
        }
        // Where the guest's URL relay (bromure-open, xdg-open, $BROWSER)
        // drops its requests: a folder of its own, so a sandboxed agent can
        // be let write there (bromure-sandboxd) and nowhere else in the
        // outbox, where agentd's own signals (tabs, status, liveness) live.
        try? fm.createDirectory(at: tmp.appendingPathComponent(Self.outboxURLRelayFolder, isDirectory: true),
                                withIntermediateDirectories: true,
                                attributes: [.posixPermissions: NSNumber(value: 0o777)])
        // Same for the agents' hooks (status, tool calls): they run in the
        // sandbox too, so they get a folder of their own.
        try? fm.createDirectory(at: tmp.appendingPathComponent(Self.outboxAgentFolder, isDirectory: true),
                                withIntermediateDirectories: true,
                                attributes: [.posixPermissions: NSNumber(value: 0o777)])
        outboxDirectory = tmp
        return tmp
    }

    /// Remove stale one-shot guest→host event files (closed-*, diag-*,
    /// shortcut-*) left in the outbox by a prior session. See
    /// `prepareOutboxDirectory`. `shortcut-*` is a host-owned keychord the
    /// guest bounced (⌘T/⌘W/⌘N/⌘1-9); a leftover one means the VM was
    /// suspended in the sub-tick window before the host drained it, and
    /// replaying a pre-suspend chord after resume (a phantom ⌘T) is wrong —
    /// so it's stale-by-definition here too.
    private func purgeStaleEvents(in dir: URL) {
        guard let entries = try? fm.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil) else { return }
        for entry in entries {
            let name = entry.lastPathComponent
            if name.hasPrefix("closed-") || name.hasPrefix("diag-")
                || name.hasPrefix("shortcut-") || name == "reboot-intent" {
                try? fm.removeItem(at: entry)
            }
        }
    }

    /// Empty a directory in place without removing the directory
    /// itself, preserving its inode. Removing+recreating swaps the
    /// inode, which races a still-draining virtiofs daemon (a resumed
    /// guest's live processes, or the just-stopped VM's daemon on a
    /// reboot relaunch): host writes can land in a node the guest's
    /// mount no longer sees. Clearing contents gives the same
    /// "no stale files" guarantee a wipe did, without the swap.
    private func clearContents(of dir: URL) {
        guard let entries = try? fm.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil) else { return }
        for entry in entries {
            try? fm.removeItem(at: entry)
        }
    }

    private func makeWelcomeMessage() -> String {
        var s = "Bromure Agentic Coding — workspace: \(profile.name)\n"
        let specs = profile.allToolSpecs
        if specs.count == 1 {
            let spec = specs[0]
            s += "Tool: \(spec.tool.displayName) (\(spec.authMode.displayName))\n"
        } else {
            s += "Tools:\n"
            for (i, spec) in specs.enumerated() {
                let tag = i == 0 ? " (primary, auto-launches)" : ""
                s += "  • \(spec.tool.displayName) — \(spec.authMode.displayName)\(tag)\n"
            }
        }
        let shares = sharedFolders
        if !shares.isEmpty {
            s += "Mounted folders:\n"
            for share in shares {
                s += "  ~/\(share.mountName) → \(share.url.path)\n"
            }
        }
        let usableCreds = profile.gitHTTPSCredentials.filter { $0.isUsable }
        if !usableCreds.isEmpty {
            s += "Git HTTPS auth configured for: "
            s += usableCreds.map { $0.host }.joined(separator: ", ")
            s += "\n"
        }
        if let plan = tokenPlan, !plan.manualEntries.isEmpty {
            s += "Manual token fakes (host swaps to real on the wire):\n"
            for entry in plan.manualEntries {
                if entry.envVarName.isEmpty {
                    s += "  • \(entry.name): \(entry.fake)\n"
                } else {
                    s += "  • \(entry.name) → $\(entry.envVarName)\n"
                }
            }
        }
        s += "\n"
        // Per-tool getting-started hints. Token-mode just runs;
        // subscription-mode needs a one-time login.
        for spec in specs {
            switch spec.authMode {
            case .token:
                s += "• `\(spec.tool.rawValue)` — API key already in env.\n"
            case .subscription:
                s += "• `\(spec.tool.rawValue) login` once, then `\(spec.tool.rawValue)`.\n"
            case .bedrock:
                s += "• `\(spec.tool.rawValue)` — using AWS Bedrock credentials.\n"
            case .local:
                s += "• `\(spec.tool.rawValue)` — using the local model (on-device).\n"
            }
        }
        return s
    }
}

// MARK: - Helpers

private func shellQuote(_ s: String) -> String {
    "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

// `clonefile(2)` is auto-imported from <sys/clonefile.h> by Foundation
// in modern SDKs — no shim needed. Older SDKs needed an
// @_silgen_name("clonefile") shim, but on macOS 14+ SDKs the C
// import collides with the shim (different optionality on the
// pointer args) and causes a function-type-mismatch build failure.
// `Sources/SandboxEngine/EphemeralDisk.swift` already uses the
// auto-import successfully; this file follows the same path.

extension String {
    /// Write a meta-share file only when its content changed. The guest reads
    /// these over virtiofs while they're re-staged on every profile save; an
    /// unconditional atomic replace (temp file + rename) opens a window where
    /// a guest lookup of the name fails with ENOENT (seen as a command
    /// failing to source proxy.env right after a live policy update).
    func writeIfChanged(to url: URL) throws {
        let data = Data(utf8)
        if (try? Data(contentsOf: url)) == data { return }
        try data.write(to: url, options: .atomic)
    }
}
