#if os(macOS)
import AppKit
#endif
import Foundation
import SwiftUI

/// `racing`'s first `take()` wins; every later one is false.
private final class SendRaceOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var taken = false
    func take() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if taken { return false }
        taken = true
        return true
    }
}

// MARK: - Fat-client mirror controller

/// Drives the fat-client mirror of ONE remote bromure-ac host. It owns the same
/// model objects the local window uses — `SessionListModel`, `GridLayoutStore`,
/// `ScheduledAutomationStore`, per-workspace `TabsModel` — and keeps them in
/// sync by polling the remote's control-plane over the SSH tunnel. The remote
/// UI therefore renders 1:1 through the very same SwiftUI views
/// (`SessionSidebar`, `GridStageView`). Actions (start/stop, tab/worktree ops,
/// automation edits, layout changes) are sent back over the tunnel; the remote
/// executes them and the next poll reflects the result — so every client
/// converges on the host's authoritative state.
/// A non-isolated home for the poll timer. Because it isn't actor-isolated,
/// its `deinit` can invalidate the timer — which a `@MainActor` controller's
/// own `deinit` cannot do for an isolated stored property. The timer is only
/// ever assigned on the main thread (start/stop), so there's no real races.
private final class PollTimerBox {
    var timer: Timer?
    // Held here too so a controller that deallocs WITHOUT stop() (the iOS
    // "popped mirror reclaims its timer" path) also tears down the push stream.
    var stateStream: StateStream?
    deinit { timer?.invalidate(); stateStream?.stop() }
}

@MainActor
@Observable
final class RemoteHostController {
    let host: RemoteHost
    /// Stamps the Security window's history fetches; the range last asked
    /// for; the stamp of the reply last applied (see `acceptsHistory`).
    @ObservationIgnored var securityHistoryGeneration = 0
    @ObservationIgnored var securityHistoryHours = 0
    @ObservationIgnored var securityHistoryApplied = 0
    /// History fetches under way, and when a failed one may be tried again
    /// (backing off). A fetch that failed -- a restart's refetch, or the
    /// window's first -- is retried by a later snapshot; a marker set before
    /// the reply never was (Finding: "Failed restart history refetch is
    /// never retried").
    @ObservationIgnored var securityHistoryInFlight = 0
    @ObservationIgnored var securityHistoryFailures = 0
    @ObservationIgnored var securityHistoryRetryAt: Date?
    /// The host sends a timeline head in `/state`: it syncs by deltas.
    @ObservationIgnored var securityDeltaHost = false
    /// The host takes files attached to a task (`taskAttachments` in
    /// `/state`). An older one answers the upload "unknown action" after
    /// the task is saved, so the editor doesn't offer it there.
    private(set) var hostTakesAttachments = false
    /// The host has task budgets (`taskBudgets` in `/state`).
    private(set) var hostHasBudgets = false
    /// The host teleports sessions for its clients (`teleport` in `/state`).
    private(set) var hostTeleports = false
    /// …and an attached machine's, and to and from another server.
    private(set) var hostTeleportsAcross = false
    /// The agents and Models providers the host knows, as its /state lists them.
    private(set) var hostOffer = HostOffer(agents: nil, providers: nil)
    /// The window asked for the host's history (kept while the host synced
    /// by deltas, which needs none), and a history fetch is owed: the host
    /// went back to mirroring after deltas.
    @ObservationIgnored var securityHistoryRequested = false
    @ObservationIgnored var securityHistoryOwed = false
    /// The reused source-list model (workspace rows + running entries).
    let listModel = SessionListModel()
    /// Mirror of the remote grid (StageLayout). Persisted to a per-host file so
    /// it never clobbers the local grid.
    let gridStore: GridLayoutStore
    /// Mirror of the remote automations.
    let automationStore: ScheduledAutomationStore
    #if os(macOS)
    /// Mirror of the remote repository watches + findings.
    let findingStore: FindingStore
    #endif
    /// Mirror of the remote Kubernetes clusters (records + live status).
    let kubeStore = KubeClusterStore(mirror: true)
    /// Mirror of the server's delegations between sessions.
    let delegationStore = DelegationStore(mirror: true)

    /// Connection health, surfaced in the window chrome. True while the link
    /// is up OR merely struggling (`linkSlow`); false only once the hysteresis
    /// in `LinkHealthMonitor` calls it down — one slow or failed poll on a
    /// high-latency link no longer flips the window to "Reconnecting…".
    var connected = false
    /// The link is up but slow (high request RTT, or recent polls failing
    /// without the link having gone quiet long enough to call it down): a
    /// calm indicator, content stays live.
    private(set) var linkSlow = false
    /// The chat on screen reads first on the bulk lane (`BulkLanePriority`).
    @ObservationIgnored let bulkPriority = BulkLanePriority()
    /// What the user sent that the host hasn't answered yet (an action, a
    /// typed prompt, a new session), since when — the window's "Sending…"
    /// cue. On a slow link (a train, a tunnel) they wait in the queue
    /// behind a poll, and nothing showed they were still on their way.
    private(set) var outgoing: [UUID: Date] = [:]

    func beginOutgoing() -> UUID {
        let id = UUID()
        outgoing[id] = Date()
        return id
    }

    func endOutgoing(_ id: UUID) { outgoing[id] = nil }
    /// The measured link, one line ("request RTT 820 ms (min 610, ±90) ·
    /// 1.4 MB/s · P2P relay"), for the slow-link indicator's tooltip and the
    /// debug state. Refreshed on every poll outcome.
    private(set) var linkReadout = ""
    var lastError: String?
    /// Why the link is down, when SSH said so (nil while connected, or when
    /// the server answered but not with a snapshot). Only an auth/host-key
    /// verdict needs the user; anything else is a drop that heals itself.
    var linkVerdict: SSHDialer.DialVerdict?

    /// What the window shows for the link's state.
    enum LinkPresentation: Equatable {
        case live
        /// It was up before (the stage holds a mirrored snapshot) and dropped
        /// for a transport reason — Wi-Fi, a sleep, the remote restarting
        /// its remote access: a quiet "Reconnecting…" over the last content.
        case reconnecting
        /// Never connected yet in this window: the first-time screen (spinner,
        /// then how to authorize this Mac's key if it doesn't come up).
        case firstConnect
        /// The remote rejected this Mac's key: the key-authorization help.
        case needsKey
        /// The remote's host key no longer matches the pinned one.
        case hostKeyChanged
#if os(macOS)
        /// A Bromure Cloud environment's own states.
        case cloud(CloudMirror.Screen)
#endif
    }

    static func linkPresentation(connected: Bool, hasSnapshot: Bool,
                                 verdict: SSHDialer.DialVerdict?) -> LinkPresentation {
        if connected { return .live }
        switch verdict {
        case .authFailed?: return .needsKey
        case .hostKeyChanged?: return .hostKeyChanged
        default: return hasSnapshot ? .reconnecting : .firstConnect
        }
    }

    var linkPresentation: LinkPresentation {
#if os(macOS)
        if let s = cloud?.screen(connected: connected) { return .cloud(s) }
#endif
        return Self.linkPresentation(connected: connected, hasSnapshot: hasSnapshot, verdict: linkVerdict)
    }

#if os(macOS)
    /// For a Bromure Cloud environment (RemoteHostController+Cloud.swift).
    let cloud: CloudMirror?
    /// Stops the state feed; the next snapshot starts it again.
    func endStateStream() {
        guard stateStream != nil else { return }
        stateStream?.stop()
        stateStream = nil
        // Not as a drop (setPushActive), which polls at once.
        hasLivePush = false
        if pollTimerBox.timer != nil { setPollInterval(0.75) }
    }
#endif

    /// Per-workspace tab models (live, shared into `VMEntry` by reference so the
    /// sidebar tab rows and the grid update together).
    private var tabsModels: [Profile.ID: TabsModel] = [:]
#if os(macOS)
    /// The server's VMs whose guest it reports as gone silent.
    private var unresponsiveIDs = Set<Profile.ID>()
#endif
    /// Called after a running workspace's tab roster is applied, with the tmux
    /// window indices that exist right now. The mirror window retires cached
    /// surfaces for dead windows — a killed window's grouped view session
    /// silently drifts to another window, so a stale surface (still cached
    /// under the dead index) would keep showing the wrong terminal.
    var onTabsApplied: ((Profile.ID, Set<Int>) -> Void)?
    /// A workspace's VM rebooted (its /state uptime reset). The window rebuilds
    /// that workspace's attached browser, whose network is now stale.
    var onWorkspaceRebooted: ((Profile.ID) -> Void)?

    /// A workspace's derived boot time jumping FORWARD past this floor means its
    /// uptime reset — the VM rebooted. Uptime only ever grows during steady
    /// running, so `newBoot ≈ prevBoot` (kept within the ±3s stable band); a
    /// large forward jump can only come from `startedAt` moving forward, i.e. a
    /// fresh boot. The floor clears poll jitter and clock-offset drift. Static +
    /// internal so it's unit-testable without a live mirror.
    nonisolated static func uptimeDidReset(prevBoot: Date, newBoot: Date) -> Bool {
        newBoot.timeIntervalSince(prevBoot) > 20
    }

    /// The host's own boot stamp (`bootedAt`, its clock) moved forward: a new
    /// boot. Exact, unlike the uptime guess above — a reply that arrives late
    /// (a slow P2P relay: 20 s and more) made `now − uptime` jump forward and
    /// read as a reboot every few seconds (boot screen, browser rebuilt).
    /// Only hosts that don't send the stamp fall back to the guess.
    nonisolated static func bootStampMoved(prev: Double, new: Double) -> Bool {
        new - prev > 1
    }

    /// The stamp moved BACKWARD and the uptime itself started over (well
    /// below the last one reported): a new boot all the same — the host's
    /// clock was set back between the two starts, so the new boot's stamp is
    /// the earlier one. A backward stamp alone isn't one (an agent host
    /// restarted after a clock change re-reads its Mac's boot time, moved by
    /// the change), and the uptime is compared as reported, not as a boot
    /// date: an agent host's uptime pauses through sleep, which moves its
    /// derived date later without any reboot.
    nonisolated static func bootStampWentBack(prev: Double, new: Double,
                                              lastUptime: Int, uptime: Int) -> Bool {
        prev - new > 1 && lastUptime - uptime > 20
    }

    /// The boot date shown for a host that stamps its boot: a moved stamp
    /// takes the new sample; a stable one keeps the earlier of the two —
    /// unless the date kept is `confirmed` (a second sample agreed with it)
    /// and this one is earlier by more than a late reply explains: a host
    /// that counts uptime on its wall clock (before it used a monotonic one)
    /// had its clock stepped forward, and `min` kept that date for the rest
    /// of the boot. An unconfirmed date may be a first reply that came in
    /// late (a stalled first connection): the on-time one corrects it.
    nonisolated static func bootTime(prev: Date, derived: Date, stampMoved: Bool,
                                     confirmed: Bool = false) -> Date {
        if stampMoved { return derived }
        if confirmed, prev.timeIntervalSince(derived) > earlierSampleCap { return prev }
        return min(prev, derived)
    }

    /// A sample within this of the date kept confirms it; one earlier than
    /// a confirmed date by more is a clock step, not a sooner reply.
    nonisolated static let earlierSampleCap: TimeInterval = 120

    /// This Mac's wall clock against a clock that setting it can't move:
    /// a change between two snapshots is a clock step here, and every boot
    /// date kept (on the wall clock) moves by it — or `now − uptime`
    /// samples would sit off by the step (read as a reboot, or refused).
    nonisolated static func wallClockOffset(now: Date = Date()) -> TimeInterval {
        let d = monotonicAnchor.duration(to: .now)
        let mono = Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
        return now.timeIntervalSince1970 - mono
    }
    private nonisolated static let monotonicAnchor = ContinuousClock.now

    /// The step to apply to kept boot dates: the offset's change since the
    /// last snapshot, or 0 within jitter.
    nonisolated static func clockStep(last: TimeInterval?, now: TimeInterval) -> TimeInterval {
        guard let last, abs(now - last) > 2 else { return 0 }
        return now - last
    }
    private var lastWallClockOffset: TimeInterval?
    /// Fired when a mirrored workspace's terminal appearance overrides
    /// (font/colors) change host-side, so the window can restyle its live
    /// surfaces — the remote analog of the local editor's live apply.
    var onAppearanceChanged: ((Profile) -> Void)?
    /// A workspace's browser was turned off or on, or a setting it boots
    /// with changed, on the host.
    var onBrowserSettingsChanged: ((Profile.ID) -> Void)?
    /// Fired after every applied /state snapshot — the window controller
    /// re-attempts the browser-MCP relay dial here, because run-state
    /// transitions (off → booting) happen between selections and the relay
    /// must take the guest's browser stream over BEFORE the agent's first
    /// browser tool call (otherwise the remote services it on its own app,
    /// which may have no window — the "browser MCP fails until I click the
    /// globe" report).
    var onSnapshotApplied: (() -> Void)?
    /// Fat client: show / hide a terminal attached to the remote subscription-
    /// registration throwaway VM, so the user can watch (and complete) a login
    /// whose sign-in URL the provider never surfaces (Codex/ChatGPT). The macOS
    /// window opens a pop-out terminal; other platforms present their own.
    var onRegistrationTerminal: ((_ sessionID: UUID, _ provider: String) -> Void)?
    var onRegistrationTerminalClosed: (() -> Void)?
    /// A sign-in page from the host just opened in this Mac's browser: the
    /// "Starting a sign-in machine…" progress can go.
    var onRegistrationPageOpened: (() -> Void)?
    /// Minimal mirrored profiles (id/name/color/tool) — the grid needs a
    /// `Profile` for appearance and the deleted-workspace check.
    private(set) var profilesByID: [Profile.ID: Profile] = [:]

    /// Spec numbers for the VM dashboard, mirrored per workspace (available
    /// even for off/suspended VMs, which have no `vms` entry).
    struct WorkspaceSpec: Equatable {
        var memoryGB = 4
        var cpus = 0
        var diskAllocatedBytes: Int64 = 0
        var diskCapacityBytes: Int64 = 0
        /// home.img's size on the server (nil: none, or a server that
        /// doesn't say) -- what an open editor's home-size floor is.
        var homeImageBytes: Int64? = nil
    }
    private(set) var specs: [Profile.ID: WorkspaceSpec] = [:]

    /// Workspaces whose open editor should measure the server's storage
    /// again: one booting (its prepare creates the home image), running,
    /// stopped or back off after a failed boot -- and one whose home.img
    /// changed with no run-state change at all (a compromise wipe deletes it
    /// and the row stays off, a reset or a checkpoint rollback rewrites it;
    /// the server's own notification never reaches this process). Finding
    /// (CWE-670): "Compromise wipe deletes the home image without updating
    /// an open editor's size floor".
    nonisolated static func storageChanged(
        rows: (was: [SessionListModel.ProfileRow], now: [SessionListModel.ProfileRow]),
        specs: (was: [Profile.ID: WorkspaceSpec], now: [Profile.ID: WorkspaceSpec])
    ) -> [Profile.ID] {
        let was = Dictionary(rows.was.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return rows.now.compactMap { r in
            guard let old = was[r.id] else { return nil }
            let moved = old.state != r.state || old.compromised != r.compromised
                || specs.was[r.id]?.homeImageBytes != specs.now[r.id]?.homeImageBytes
            return moved ? r.id : nil
        }
    }
    /// Boot time of each running VM, derived from the mirrored uptime (kept
    /// stable across polls so the dashboard's uptime doesn't jitter).
    private(set) var bootTimes: [Profile.ID: Date] = [:]
    /// Each VM's host-side boot stamp (`bootedAt`), for `bootStampMoved`.
    private var bootStamps: [Profile.ID: Double] = [:]
    /// Each VM's last reported uptime, for `bootStampWentBack`.
    private var lastUptimes: [Profile.ID: Int] = [:]
    /// Boot dates a second sample agreed with (`bootTime`'s `confirmed`).
    private var bootConfirmed = Set<Profile.ID>()
    /// Guest links (`guestLinks`) already handled here, by id.
    private var handledGuestLinks: Set<String> = []
    /// The pending prompts as decisions for the inbox (the Mac's mirror
    /// window, the iPhone/iPad app): read there, answered there or on their
    /// sheet or alert — first one wins host-side.
    private(set) var inboxPrompts: [DecisionConsent] = []
    /// Answered from here (its sheet, alert or the inbox) and still in
    /// `/state` until the host has it: kept out of both meanwhile.
    private var answeredPromptIDs: Set<UUID> = []
    /// Answered here, and the answer didn't reach the host: shown again,
    /// saying so, to answer again.
    private var promptRetries: Set<String> = []
    /// The last `/state`'s pending prompts, to show one again at once when
    /// its answer didn't go.
    private var lastPendingPrompts: [[String: Any]] = []
#if os(macOS)
    /// Guest links being asked about as sheets, so a later poll can take one
    /// down when another client handled it (its id in `guestLinksDone`).
    private var openGuestLinks: [String: (alert: NSAlert, window: NSWindow)] = [:]
    /// Guest links waiting for room (three asks up, or no window), logged once.
    private var deferredGuestLinks: Set<String> = []
    /// Decision-prompt ids already surfaced to the user (dedupe across polls).
    private var promptedIDs: Set<String> = []
    /// Decision prompts we're currently showing as sheets, so a later poll can
    /// dismiss one the instant its id leaves /state (answered on another
    /// surface — another fat client, or the host locally).
    private var openPrompts: [String: (alert: NSAlert, window: NSWindow)] = [:]
#else
    /// The remote's pending decision prompts, published for SwiftUI (.alert on
    /// iOS) — same /state + `/prompts/{id}/answer` wire contract as the macOS
    /// NSAlert stack.
    struct DecisionPrompt: Identifiable, Equatable {
        let id: String
        let title: String
        let message: String
        let buttons: [String]
    }
    private(set) var decisionPrompts: [DecisionPrompt] = []
#endif
    // MARK: Remote subscription registration
    //
    // The throwaway VM and the credential store live on the REMOTE; the human
    // is here. So the remote publishes the provider's sign-in URL plus the
    // VM's guest IP and loopback callback port, and this side opens the page
    // in the local browser and tunnels the OAuth callback back through the
    // existing `forward <ip> <port>` verb — which reaches a guest's loopback
    // via the vsock relay, the same path the host uses locally.

    /// Per-tool subscription state mirrored from /state: registeredAt and, when
    /// the provider rejected the credential, reauthRequiredAt.
    struct SubscriptionState: Equatable {
        let registeredAt: Date
        /// Non-nil = the provider rejected this credential; re-register.
        let reauthRequiredAt: Date?
        /// When the remote host last refreshed the real grant, and when its
        /// access token expires (no token data crosses).
        var lastRefreshedAt: Date? = nil
        var accessExpiresAt: Date? = nil
        /// The remote's login store exists but can't be read.
        var storeUnreadable: Bool = false
    }
    private(set) var subscriptionStatus: [String: SubscriptionState] = [:] {
        // The editor's sign-in controls re-read on this notification (the
        // local stores post it too), so a remote sign-in / log-out / expiry
        // shows up without reopening the window.
        didSet {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .bromureSubscriptionStoresChanged, object: nil)
            }
        }
    }
    /// The local listener bridging the OAuth callback to the remote VM, and the
    /// registration it belongs to. Torn down when the flow leaves /state.
    private var registrationCallback: RegistrationCallbackTunnel?
    /// Sign-in URLs already opened, so a repeated poll doesn't reopen the page.
    private var openedRegistrationURLs: Set<String> = []
    /// Sign-in URLs refused so far, only so the refusal is logged once: kept
    /// apart from the opened ones, since the refusal may not last -- /state
    /// can show this client's run before the host's reply binds it here
    /// (Finding "Early state poll permanently suppresses this client's
    /// device-code page").
    private var refusedRegistrationURLs: Set<String> = []
    /// The sign-in run this client started, as the host accepted it (its
    /// run id from `/subscriptions/register`) with its provider: that run's
    /// device page, code and all, opens here unasked; any other run's --
    /// another client's, one the host refused this client -- asks first
    /// (`GuestURLGate.disposition`; Finding CWE-345, "Remote sign-in opens
    /// another client's prefilled device-code URL after a rejected request").
    private(set) var ownRegistration: (id: String, provider: String)?
    /// Sign-in requests sent, numbered, and the one whose accepted run is
    /// `ownRegistration`: a reply only binds if it answers a later request
    /// than the bound one, so a reply that comes late can't take over.
    private var registrationRequestsSent = 0
    private var boundRegistrationRequest = 0
    /// Sign-ins this client started, by the host's run id, each told how it
    /// ended (/state's `registrationEnded`): a refused or failed run
    /// otherwise just left /state, its reason shown only on the host.
    private var registrationWaiters: [String: RegistrationWaiter] = [:]
    private struct RegistrationWaiter {
        let ended: (_ success: Bool, _ message: String?) -> Void
        /// A snapshot showed the run in flight: once it's gone with no end
        /// listed, the end was missed (the host forgot it), not yet to come.
        var seenPending = false
    }
    /// The ends seen, by run id, for a waiter whose reply came late.
    private var registrationEnds: [String: (success: Bool, message: String?)] = [:]
    /// How long a sign-in card waits for its run at most: longer than the
    /// host's own budget (VM boot, agent start, a four-minute credential
    /// wait), so the card never stays on "browser will open" for good.
    static let registrationWaitBudget: TimeInterval = 10 * 60
    /// The scratch login session we've opened a terminal for (nil = none).
    private var registrationTerminalID: UUID?

#if os(macOS)
    // MARK: Local models mirrored from the server
    //
    // The inference engine + model downloads live on the REMOTE host, so the
    // Local Models pane must gate/download against the server, not this Mac.
    // These mirror the server's `/state.localModels`.

    /// The SERVER's unified memory in GB — the RAM-fit gate uses this so a big
    /// model is judged against the machine it will actually run on.
    private(set) var serverUnifiedMemGB = 0
    /// In-flight download state on the server, keyed by HF repo.
    private(set) var serverModelStates: [String: ModelDownloadManager.State] = [:]
    /// Models fully installed on the server, by HF repo.
    private(set) var serverInstalledModels: Set<String> = []
    /// On-disk size (GB) for installed repos, when the server reported one
    /// (today: the uncurated `model pull` repos).
    private(set) var serverModelSizesGB: [String: Double] = [:]

    private func applyLocalModels(_ dict: [String: Any]?) {
        guard let dict else { return }   // key absent → keep last good
        serverUnifiedMemGB = (dict["unifiedMemGB"] as? NSNumber)?.intValue
            ?? (dict["unifiedMemGB"] as? Int) ?? serverUnifiedMemGB
        var states: [String: ModelDownloadManager.State] = [:]
        var installed: Set<String> = []
        var sizes: [String: Double] = [:]
        for (repo, raw) in (dict["models"] as? [String: [String: Any]]) ?? [:] {
            if (raw["installed"] as? Bool) == true { installed.insert(repo) }
            if let gb = (raw["sizeGB"] as? NSNumber)?.doubleValue { sizes[repo] = gb }
            if let st = ModelDownloadManager.State(wire: raw) { states[repo] = st }
        }
        if serverModelStates != states { serverModelStates = states }
        if serverInstalledModels != installed { serverInstalledModels = installed }
        if serverModelSizesGB != sizes { serverModelSizesGB = sizes }
    }

    /// Drive a server-side model action over the tunnel.
    func downloadModel(repo: String, totalBytes: Int64) {
        send("POST", "/models/download", body: ["repo": repo, "totalBytes": totalBytes])
    }
    func cancelModelDownload(repo: String) { send("POST", "/models/cancel", body: ["repo": repo]) }
    func discardModelDownload(repo: String) { send("POST", "/models/discard", body: ["repo": repo]) }
    func removeServerModel(repo: String) { send("POST", "/models/remove", body: ["repo": repo]) }

    /// Route a profile editor's Local Models pane to THIS remote: the engine
    /// and its downloads live on the server, so the RAM-fit gate must use the
    /// server's memory and downloads must run server-side (not fill the
    /// client's disk). Reads observe the mirrored state live. Shared by the
    /// mirror window's workspace editors and the remote-targeted Preferences
    /// window.
    func modelBackend() -> RemoteModelBackend {
        RemoteModelBackend(
            unifiedMemGB: { [weak self] in self?.serverUnifiedMemGB ?? 0 },
            state: { [weak self] repo in self?.serverModelStates[repo] },
            isInstalled: { [weak self] repo in self?.serverInstalledModels.contains(repo) ?? false },
            download: { [weak self] model in
                self?.downloadModel(repo: model.repo,
                                    totalBytes: Int64(model.downloadGB * 1_000_000_000)) },
            cancel: { [weak self] repo in self?.cancelModelDownload(repo: repo) },
            discard: { [weak self] repo in self?.discardModelDownload(repo: repo) },
            remove: { [weak self] model in self?.removeServerModel(repo: model.repo) },
            installedRepos: { [weak self] in Array(self?.serverInstalledModels ?? []) },
            removeRepo: { [weak self] repo in self?.removeServerModel(repo: repo) },
            installedSizeGB: { [weak self] repo in self?.serverModelSizesGB[repo] },
            probeServer: { [host] base, key, scope in
                try await Self.probeServerEngine(host: host, baseURL: base, apiKey: key, scope: scope) },
            taskModelGroups: { [weak self] in
                let all = self?.profiles ?? []
                return (all.first { $0.modelOverride == nil && $0.taskModelGroups != nil } ?? all.first)?.taskModelGroups ?? []
            })
    }

    /// "Test Connection" for a custom inference server, run BY THE REMOTE
    /// (`POST /models/probe-server`): the server's network and source address
    /// are what its launches use, and the client never contacts the engine.
    /// A redacted/blank key makes the remote use the key it stores for that
    /// server in `scope`'s configuration. Throws the remote's reason on failure.
    nonisolated static func probeServerEngine(host: RemoteHost, baseURL: String, apiKey: String?,
                                              scope: EngineProbeScope) async throws -> [String] {
        var body: [String: Any] = scope.wire.merging(["baseURL": baseURL]) { _, new in new }
        if let apiKey, !apiKey.isEmpty { body["apiKey"] = apiKey }
        let payload = body
        let resp = try await Task.detached(priority: .userInitiated) {
            try RemoteTransport.client(for: host).request("POST", "/models/probe-server", body: payload)
        }.value
        if resp.json["ok"] as? Bool == true { return (resp.json["models"] as? [String]) ?? [] }
        let why = resp.json["error"] as? String
        // A server that predates the route answers the generic /models/ action's 400.
        if resp.status == 400, why == "bad action or repo" {
            throw RemoteProbeError(message: NSLocalizedString(
                "This server's Bromure is too old to test the connection. Update Bromure on it, then try again.",
                comment: "engine probe: old server"))
        }
        throw RemoteProbeError(message: (why?.isEmpty == false ? why! : nil)
            ?? String(format: NSLocalizedString("The server couldn't test the connection (HTTP %d).", comment: "engine probe"), resp.status))
    }
#endif

    /// Ask the remote to start a registration; the URL arrives via /state.
    /// `ended` hears how it ends (a host too old to say never calls it).
    func beginRemoteRegistration(provider: String, profileID: UUID?,
                                 ended: ((_ success: Bool, _ message: String?) -> Void)? = nil) {
        var body: [String: Any] = ["provider": provider]
        if let profileID { body["profileId"] = profileID.uuidString }
        let host = self.host
        registrationRequestsSent += 1
        let request = registrationRequestsSent
        Task { @MainActor [weak self] in
            let resp = try? await Task.detached(priority: .userInitiated) {
                try RemoteTransport.client(for: host).request("POST", "/subscriptions/register", body: body)
            }.value
            guard let self else { return }
            self.adoptRegistrationReply(run: resp?.json["registration"] as? String, provider: provider, request: request)
            self.pollOnce()
            guard let ended else { return }
            if let run = resp?.json["registration"] as? String {
                // A run this client gave up ends quietly: the user knows.
                self.awaitRegistration(run) { [weak self] ok, message in
                    if !ok, self?.cancelledRegistrations.remove(run) != nil { return }
                    ended(ok, message)
                }
            } else if resp.map({ $0.status >= 400 }) ?? true {
                // The host's refusal says why (no proxy, one in flight).
                let why = (resp?.json["error"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ended(false, why ?? NSLocalizedString("The sign-in didn't complete. You can try again.", comment: "sign-in"))
            }
        }
    }

    /// Give up the sign-in this client started: the host ends that run (its
    /// machine, its credential wait), so the next sign-in -- this
    /// workspace's or another's -- isn't refused as "already in progress".
    /// Nothing when this client has no run in flight; a run that already
    /// ended, or another client's, isn't touched (the host checks the id).
    func cancelOwnRegistration() {
        guard let own = ownRegistration else { return }
        cancelledRegistrations.insert(own.id)
        send("POST", "/subscriptions/cancel", body: ["registration": own.id])
    }
    /// Runs this client cancelled itself, until their end is heard.
    private(set) var cancelledRegistrations: Set<String> = []

    /// The host's answer to this client's sign-in request `request`: an
    /// accepted run is this client's (by its id). A refused one binds
    /// nothing -- and unbinds nothing: the host refuses a second request
    /// while a run is in flight, which may be this client's own, still
    /// waiting to publish its page (Finding "Refused retry clears an active
    /// sign-in's run binding"); the binding ends with its run
    /// (`applyRegistrationEnded`). Matching by run id, a binding kept never
    /// opens another client's page. A reply to an earlier request than the
    /// bound one, or for a run already over, comes late and changes nothing.
    func adoptRegistrationReply(run: String?, provider: String, request: Int) {
        guard let run, !run.isEmpty, request > boundRegistrationRequest,
              registrationEnds[run] == nil else { return }
        ownRegistration = (run, provider)
        boundRegistrationRequest = request
    }

    /// The agent whose sign-in this client started, for the run `reg`
    /// (/state's pending registration): only when it is that very run.
    func signInFor(pendingRegistration reg: [String: Any]) -> String? {
        guard let own = ownRegistration, (reg["id"] as? String) == own.id else { return nil }
        return own.provider
    }

    /// Tell `ended` how the host's sign-in run `id` ends — at once if it
    /// already has.
    func awaitRegistration(_ id: String, budget: TimeInterval = registrationWaitBudget,
                           _ ended: @escaping (_ success: Bool, _ message: String?) -> Void) {
        if let end = registrationEnds[id] {
            ended(end.success, end.message)
            return
        }
        registrationWaiters[id] = RegistrationWaiter(ended: ended)
        // The deadline: a link down (or a Mac asleep) past the host's memory
        // of the end must not leave the card waiting for ever.
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(budget * 1_000_000_000))
            self?.registrationWaiters.removeValue(forKey: id)?.ended(false, Self.missedRegistrationEnd)
        }
    }

    private static var missedRegistrationEnd: String {
        NSLocalizedString("The sign-in didn't complete. You can try again.", comment: "sign-in")
    }

    /// One /state snapshot's sign-in runs: the ends it lists (every recent
    /// one, or only the last from an older host), then a waiter whose run
    /// was seen in flight and is now neither in flight nor listed — its end
    /// was missed, so it's told the run is over rather than left waiting.
    func applyRegistrationSnapshot(pending: [String: Any]?, ended: [String: Any]?, endedList: [[String: Any]]?) {
        for d in endedList ?? [] { applyRegistrationEnded(d) }
        applyRegistrationEnded(ended)
        let inFlight = pending?["id"] as? String
        for (id, var w) in registrationWaiters {
            if id == inFlight {
                if !w.seenPending { w.seenPending = true; registrationWaiters[id] = w }
            } else if w.seenPending {
                registrationWaiters.removeValue(forKey: id)
                w.ended(false, Self.missedRegistrationEnd)
            }
        }
    }

    /// One end from /state: the run's id and how it ended.
    func applyRegistrationEnded(_ d: [String: Any]?) {
        guard let d, let id = d["id"] as? String, registrationEnds[id] == nil else { return }
        let success = d["success"] as? Bool ?? false
        let message = d["message"] as? String
        registrationEnds[id] = (success, message)
        if ownRegistration?.id == id { ownRegistration = nil }
        if registrationEnds.count > 64, let any = registrationEnds.keys.first(where: { registrationWaiters[$0] == nil }) {
            registrationEnds.removeValue(forKey: any)
        }
        registrationWaiters.removeValue(forKey: id)?.ended(success, message)
    }

    /// Ask the remote to log a subscription out (its store, its scope rules);
    /// the next poll's /state reflects it.
    func forgetRemoteSubscription(provider: String, profileID: UUID?) {
        var body: [String: Any] = ["provider": provider]
        if let profileID { body["profileId"] = profileID.uuidString }
        send("POST", "/subscriptions/forget", body: body)
    }

    private func applySubscriptions(_ dict: [String: Any]) {
        var out: [String: SubscriptionState] = [:]
        for (tool, raw) in dict {
            guard let d = raw as? [String: Any],
                  let ts = d["registeredAt"] as? Double else { continue }
            let reauth = (d["reauthRequiredAt"] as? Double).map(Date.init(timeIntervalSince1970:))
            out[tool] = SubscriptionState(
                registeredAt: Date(timeIntervalSince1970: ts), reauthRequiredAt: reauth,
                lastRefreshedAt: (d["lastRefreshedAt"] as? Double).map(Date.init(timeIntervalSince1970:)),
                accessExpiresAt: (d["accessExpiresAt"] as? Double).map(Date.init(timeIntervalSince1970:)),
                storeUnreadable: (d["storeUnreadable"] as? Bool) ?? false)
        }
        if subscriptionStatus != out { subscriptionStatus = out }
    }

    enum RegistrationPage: Equatable {
        /// No URL, or one already opened.
        case none
        /// Not to open here (GuestURLGate) -- for now: a later snapshot,
        /// once the host's reply has bound this client's run, may open it.
        case refused
        /// Open it now; it counts as opened from here on.
        case open(URL)
    }

    /// What to do with the sign-in URL of the run `reg` (/state's pending
    /// registration), given what this client has opened and its binding.
    func registrationPage(_ reg: [String: Any]) -> RegistrationPage {
        guard let s = reg["url"] as? String, let url = URL(string: s) else { return .none }
        guard GuestURLGate.disposition(for: url, signInFor: signInFor(pendingRegistration: reg)) == .open else {
            if refusedRegistrationURLs.insert(s).inserted {
                FatClientLog.log("remote registration: refused a sign-in URL that isn't an agent sign-in page, or has a local/private host")
            }
            return .refused
        }
        return openedRegistrationURLs.insert(s).inserted ? .open(url) : .none
    }

    /// React to the remote's in-flight registration: stand the callback tunnel
    /// up as soon as we know the VM + port, then open the sign-in page here.
    private func applyPendingRegistration(_ reg: [String: Any]?) {
        guard let reg else {
            // Flow ended (captured or cancelled) — drop the listener + terminal.
            registrationCallback?.stop()
            registrationCallback = nil
            openedRegistrationURLs.removeAll()
            refusedRegistrationURLs.removeAll()
            if registrationTerminalID != nil {
                registrationTerminalID = nil
                onRegistrationTerminalClosed?()
            }
            return
        }
        // Show the throwaway login VM's terminal as soon as we learn its session
        // — BEFORE and INDEPENDENT of any sign-in URL. For providers whose URL
        // never reaches us (Codex/ChatGPT don't feed it through the guest
        // URL-open outbox), this is the only way the user can see the login
        // prompt / device code and complete it. The scratch VM is already a
        // running session in /vms with a live shell bridge, so attach is free.
        if let idStr = reg["profileID"] as? String, let sid = UUID(uuidString: idStr),
           registrationTerminalID != sid {
            registrationTerminalID = sid
            onRegistrationTerminal?(sid, (reg["provider"] as? String) ?? "")
        }
        // A published sign-in URL is the guest's: only an agent's own sign-in
        // page opens here (GuestURLGate.disposition) -- a page on this
        // device's loopback or LAN, or any other page (a public name can
        // resolve to the LAN, a public page redirect there), opens nowhere,
        // and no callback tunnel stands up for it. An older server published
        // such URLs, and Bromure Remote (iPhone, iPad, Vision Pro) opened them
        // unchecked. The VM's terminal (shown above) still has the URL.
        let page = registrationPage(reg)
        if page == .refused {
            registrationCallback?.stop()
            registrationCallback = nil
            return
        }
        // Loopback-callback flows (Claude/Codex sign in via a localhost redirect)
        // need a tunnel from our 127.0.0.1:port to the VM's port so the browser's
        // callback reaches the CLI in the VM. Device-code flows (Grok's
        // accounts.x.ai/oauth2/device, Kimi) have no callback — the CLI polls the
        // provider for the token — so callbackPort is 0 and no tunnel is wanted.
        if let port = reg["callbackPort"] as? Int, port > 0,
           let ip = reg["vmIP"] as? String, !ip.isEmpty {
            if registrationCallback?.port != port || registrationCallback?.vmIP != ip {
                registrationCallback?.stop()
                registrationCallback = RegistrationCallbackTunnel(
                    host: host, vmIP: ip, port: port)
                registrationCallback?.start()
            }
        }
        // If a sign-in URL was published (Claude's flow), open it once — /state
        // repeats it every poll until sign-in lands. Codex has none; the user
        // reads its URL from the VM terminal shown above instead.
        guard case .open(let url) = page else { return }
        let tunnel = registrationCallback.map { "callback 127.0.0.1:\($0.port) -> \($0.vmIP):\($0.port)" }
            ?? "device-code (no callback)"
        FatClientLog.log("remote registration: opening sign-in page locally — \(tunnel)")
#if os(macOS)
        NSWorkspace.shared.open(url)
#else
        UIApplication.shared.open(url)
#endif
        onRegistrationPageOpened?()
    }

    /// Pages a workspace's guest opened on a server with no screen of its
    /// own (a Linux server's `guestLinks`): its user's clients open them
    /// once the user says so (GuestURLGate.relayedDisposition: a local or
    /// private host refused, every other page asked about, a sign-in-shaped
    /// one too -- a real sign-in arrives as `pendingRegistration`). The
    /// Mac's own sheet: Cancel the default, "Open in Browser" enabled after
    /// a second, at most 3 waiting, none without a window. Each one handled
    /// is told back (`/guest-links/<id>/done`), so the user's other clients
    /// drop it; a sheet comes down only when its link was handled elsewhere
    /// (`done`), never because the server dropped it (the next one would
    /// appear under the user's pointer). iOS opens none of them: a Mac asks.
    private func applyGuestLinks(_ links: [[String: Any]]?, done: [String]) {
        let rows = links ?? []
        let current = Set(rows.compactMap { $0["id"] as? String })
        handledGuestLinks.formIntersection(current)
#if os(macOS)
        deferredGuestLinks.formIntersection(current)
        for id in done {
            guard let open = openGuestLinks.removeValue(forKey: id) else { continue }
            open.window.endSheet(open.alert.window, returnCode: .abort)
        }
#endif
        for row in rows {
            guard let id = row["id"] as? String, !handledGuestLinks.contains(id),
                  let s = row["url"] as? String, let url = URL(string: s) else { continue }
            switch GuestURLGate.relayedDisposition(for: url) {
            case .refuse:
                handledGuestLinks.insert(id)
                FatClientLog.log("guest link: refused a page with a local/private host: \(url.host ?? "?")")
                guestLinkDone(id)
            case .open, .ask:
#if os(macOS)
                // Three asks up, or no window: left waiting (shown once
                // there's room), not marked handled.
                guard openGuestLinks.count < 3, let window = promptWindow() else {
                    if deferredGuestLinks.insert(id).inserted {
                        FatClientLog.log("guest link: waiting (no window to ask in, or asks pending): \(url.host ?? "?")")
                    }
                    continue
                }
                handledGuestLinks.insert(id)
                deferredGuestLinks.remove(id)
                let alert = ACAppDelegate.guestURLOpenAlert(url, workspace: row["workspace"] as? String)
                // A click meant for something else can't open it: enabled a
                // second after the sheet is up (a window already showing a
                // sheet queues this one behind it).
                let openButton = alert.buttons.count > 1 ? alert.buttons[1] : nil
                openButton?.isEnabled = false
                let shown = ObserverToken()
                shown.token = NotificationCenter.default.addObserver(
                    forName: NSWindow.didBecomeKeyNotification, object: alert.window, queue: .main) { _ in
                    shown.remove()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { openButton?.isEnabled = true }
                }
                openGuestLinks[id] = (alert, window)
                alert.beginSheetModal(for: window) { [weak self] response in
                    shown.remove()
                    self?.openGuestLinks[id] = nil
                    // Taken down: another client handled it.
                    guard response != .abort else { return }
                    if response == .alertSecondButtonReturn { NSWorkspace.shared.open(url) }
                    self?.guestLinkDone(id)
                }
#else
                continue
#endif
            }
        }
    }

#if os(macOS)
    /// A notification observer's token, removed once (from the observer's
    /// own block, or when the sheet ends first). Main queue only.
    private final class ObserverToken: @unchecked Sendable {
        var token: NSObjectProtocol?
        func remove() {
            if let token { NotificationCenter.default.removeObserver(token) }
            token = nil
        }
    }
#endif

    /// A guest link handled here: the server drops it for every client.
    private func guestLinkDone(_ id: String) {
        send("POST", "/guest-links/\(ControlClient.encodeSegment(id))/done", then: false)
    }

    /// Shared-folder paths per running VM (feeds the remote file browser's
    /// location list — browsed via the guest, since the host dirs live on A).
    private(set) var mounts: [Profile.ID: [String]] = [:]
    /// Last local Fusion toggle per workspace — suppresses the mirrored
    /// `fusionEngaged` for a beat so a stale poll can't flap the ⚡ button.
    private var fusionTouched: [Profile.ID: Date] = [:]
    /// Last local grid edit — `applyGrid` skips while recent, so a stale
    /// in-flight poll can't revert the edit before its POST lands.
    private var gridTouched = Date.distantPast
    /// Tabs dropped optimistically (a Close tap, or a ctrl-D clean exit the
    /// terminal pump reported) so their chip disappears at once instead of on the
    /// next /state poll. Held here and filtered out of incoming snapshots in
    /// `applyWorkspaces` until the server confirms them gone, so an in-flight
    /// stale poll can't flash the chip back. Cleared per-window once a snapshot
    /// no longer lists it (or a reboot legitimately rebuilds it).
    private var pendingTabDrops: [Profile.ID: [Int: Date]] = [:]

    /// The 0.75 s poll timer, held in a non-isolated box so it can be
    /// invalidated when the controller deallocates — a `@MainActor` class can't
    /// touch its own isolated stored properties from `deinit`, but the box's
    /// own `deinit` can. iOS no longer calls `stop()` on child navigation (that
    /// froze the mirror), so dealloc is where a popped mirror reclaims its timer.
    private let pollTimerBox = PollTimerBox()
    private let pollQueue = DispatchQueue(label: "io.bromure.fatclient.poll")
    private var polling = false
    private var hasLivePush = false
    /// Push subscription (GET /state/subscribe), held in pollTimerBox so it's torn
    /// down on dealloc. Started when a snapshot advertises `supportsPush`; while
    /// it's live the poll drops to a slow heartbeat. nil on an older server.
    private var stateStream: StateStream? {
        get { pollTimerBox.stateStream }
        set { pollTimerBox.stateStream = newValue }
    }
    /// Observes .bromureP2PPathChanged (a network switch) to re-poll at once.
    private var pathObserver: NSObjectProtocol?
    /// Consecutive failed polls on a PEER host. The broker caches the winning
    /// path and re-dials it per connection, so once that path dies (relay
    /// expired, listener restarted, network change) it never heals on its own —
    /// after a few straight failures we tear it down so the next poll
    /// re-establishes end to end (fresh grant, fresh relay if needed).
    private var peerFailStreak = 0
    /// Hysteresis between failed polls and "the link is down".
    private var health = LinkHealthMonitor()
    /// Measured RTT / throughput / progress for this host (fed by every
    /// control request over its tunnel).
    var linkStats: LinkStats { LinkStats.shared(for: host.id) }
    /// When the last fast poll started, to space polls by the link's RTT.
    private var lastPollStart = Date.distantPast
    private var lastLinkLog = Date.distantPast
    /// Bumped every apply; the window observes it to refresh the stage.
    private(set) var revision = 0
    /// The newest snapshot applied (server run + generation). The push
    /// stream and a poll race; an older snapshot applied after a newer one
    /// flicked a just-made change (a rename) back for a moment.
    private var appliedEpoch: String?
    private var appliedGeneration = -1

    /// The remote's workspace subnet (CIDR, e.g. "192.168.64.0/24"), read from
    /// `/state`. Needed by the browser pane's PAC and the fleet router to decide
    /// which destinations to tunnel.
    private(set) var vmnetSubnet: String?
#if os(macOS)
    /// Auto-started SOCKS5 forwarder into the remote subnet; its port feeds the
    /// browser pane's PAC and `curl --socks5`. Nil until `start()`.
    private(set) var socks: RemoteSocksForwarder?
    /// Optional system-wide utun tunnel (any local process → remote subnet at
    /// its literal address). Off by default — the browser pane works via SOCKS
    /// without it. Enabled per host with the toolbar's network toggle (or the
    /// `BROMURE_FATCLIENT_UTUN` env for tests); needs the privileged helper,
    /// whose install/approval is guided by `startTunnelIfNeeded`.
    private var tunnel: FatClientTunnel?
    /// UI-facing tunnel state: "off" / "waiting-approval" / "active" / "failed".
    private(set) var tunnelState = "off"
    private var approvalPollTimer: Timer?
    /// Keyed on the peer's device id when there is one: a peer host is
    /// minted afresh (new `id`) on every connect, so an id-keyed opt-in was
    /// forgotten each time and the VPN offer came back after every reconnect.
    private var tunnelDefaultsKey: String {
        "fatclient.tunnel.\(host.peerDeviceID.map { "peer-\($0)" } ?? host.id.uuidString)"
    }
    /// Persisted per-host opt-in for the system-wide tunnel.
    var tunnelEnabled: Bool {
        UserDefaults.standard.bool(forKey: tunnelDefaultsKey)
            || ProcessInfo.processInfo.environment["BROMURE_FATCLIENT_UTUN"] != nil
    }
#endif

    /// Live mirrors' hosts by id. PEER hosts exist only in this process (never
    /// hosts.json), so the terminal-attach command builder needs this to hand
    /// the `__attach-window` subprocess the peer identity + live endpoint.
    static private(set) var liveHosts: [UUID: RemoteHost] = [:]

    init(host: RemoteHost) {
        self.host = host
#if os(macOS)
        cloud = host.cloud.map(CloudMirror.init)
#endif
        Self.liveHosts[host.id] = host
        let base = RemoteTransport.dir
            .appendingPathComponent("hosts", isDirectory: true)
            .appendingPathComponent(host.id.uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        dataDir = base
        gridStore = GridLayoutStore(saveURL: base.appendingPathComponent("grid-layout.json"))
        automationStore = ScheduledAutomationStore(fileURL: base.appendingPathComponent("automations.json"))
        #if os(macOS)
        findingStore = FindingStore(fileURL: base.appendingPathComponent("findings.json"), persists: false)
        #endif
        taskStore = CodingTaskStore(fileURL: base.appendingPathComponent("tasks.json"))
    }

    /// Mirror of the remote coding-task board (read model; edits ride the
    /// tunnel and the mirror confirms on poll).
    let taskStore: CodingTaskStore

    /// Per-host client-side data dir (mirror JSONs, fetched-transcript cache).
    let dataDir: URL

    // MARK: Polling

    /// Stopped (the host left, its window closed): what still holds this
    /// controller -- an inbox -- reads nothing more through it.
    private(set) var isStopped = false

    func start() {
        isStopped = false
        // Idempotent: a re-`start()` (e.g. iOS re-appear when popping back from
        // a pushed child) must not stack a second timer. The poll now runs for
        // the whole time a host is open, straight through child navigation.
        guard pollTimerBox.timer == nil else { return }
#if os(macOS)
        startCloud()
#endif
        pollOnce()
        let t = Timer(timeInterval: 0.75, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pollOnce(force: false) }
        }
        RunLoop.main.add(t, forMode: .common)
        pollTimerBox.timer = t
        // A network change (WiFi switch, VPN up/down) kills the P2P/SSH path this
        // poll rides. The broker already dropped the stale path — re-poll at once
        // so the mirror re-establishes in seconds instead of after several failed
        // polls. Harmless for a direct host (just an extra poll).
        if pathObserver == nil {
            pathObserver = NotificationCenter.default.addObserver(
                forName: .bromureP2PPathChanged, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.pollOnce(force: true) }
            }
        }
#if os(macOS)
        // Stand up the subnet tunnel entry point (SOCKS) so the browser pane and
        // `curl --socks5` can reach the remote guests as soon as the host is up.
        if socks == nil {
            socks = RemoteSocksForwarder(host: host)
            if let p = socks?.port {
                FatClientLog.log("socks: 127.0.0.1:\(p) → \(host.connectLabel) (remote subnet)")
            }
        }
#endif
    }

#if os(macOS)
    /// What the store says about this server's VMs follows what the server
    /// reports, for as long as this controller is the one listening.
    func noteUnresponsive(_ now: Set<Profile.ID>) {
        for id in unresponsiveIDs.subtracting(now) { GuestLivenessStore.shared.clear(id) }
        for id in now.subtracting(unresponsiveIDs) {
            GuestLivenessStore.shared.mark(id, unresponsive: true) { [weak self] in
                guard let self else { return }
                let name = self.profile(for: id)?.name ?? "workspace"
                if ACAppDelegate.confirmReboot(name, force: true) { self.hardRebootWorkspace(id) }
            }
        }
        unresponsiveIDs = now
    }
#endif

    func stop() {
        isStopped = true
        Self.liveHosts[host.id] = nil
#if os(macOS)
        defer { stopCloud() }
        // Nobody will report these again, and a reopened window is a new
        // controller that doesn't know it has them to clear.
        noteUnresponsive([])
        delegationRelay?.stop()
        delegationRelay = nil
#endif
        stateStream?.stop()
        stateStream = nil
        hasLivePush = false
        pollTimerBox.timer?.invalidate()
        pollTimerBox.timer = nil
#if os(macOS)
        approvalPollTimer?.invalidate()
        approvalPollTimer = nil
        socks?.stop()
        socks = nil
        tunnel?.stop()
        tunnel = nil
#endif
        if let o = pathObserver {
            NotificationCenter.default.removeObserver(o)
            pathObserver = nil
        }
        // Close the pooled SSH connections for this host FIRST, so the server
        // sees a clean SSH close and reaps the forwarded control-socket fds now.
        // Closing only the P2P shim (below) left them pooled+alive → a full
        // ctrl+term pair leaked per connect→back cycle. No-op on macOS (system
        // ssh, no NIOSSH pool).
        SSHDialer.shared.closeHost(host.id)
        // Tear down the P2P path (loopback shim, any port map) if this host is
        // reached peer-to-peer. A no-op for a direct host.
        if let pid = host.peerDeviceID {
            P2PBroker.shared.closePeer(pid)
        }
    }

    /// Refresh immediately instead of waiting up to a poll interval — used when
    /// the app returns to the foreground so the mirror catches up at once.
    func foregroundKick() { pollOnce(force: true) }

    // MARK: - Push subscription

    /// Rebuild the poll timer at a new interval (fast poll ↔ slow heartbeat).
    private func setPollInterval(_ seconds: TimeInterval) {
        pollTimerBox.timer?.invalidate()
        let t = Timer(timeInterval: seconds, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pollOnce(force: false) }
        }
        RunLoop.main.add(t, forMode: .common)
        pollTimerBox.timer = t
    }

    /// Called on main by StateStream when the push channel connects/drops. While
    /// connected, the mirror updates on push, so the poll drops to a 5s heartbeat;
    /// on a drop, resume fast polling and re-poll now until we re-subscribe.
    func setPushActive(_ active: Bool) {
        guard pollTimerBox.timer != nil else { return }   // only after start()
        FatClientLog.log("push: \(active ? "connected — poll → 5s heartbeat" : "dropped — poll → 0.75s")")
        hasLivePush = active
        setPollInterval(active ? 5.0 : 0.75)
        if !active { pollOnce() }
    }

    /// Called on main by StateStream for each pushed snapshot — treated like a
    /// successful poll (mark connected, then apply through the same path so the
    /// degenerate guard etc. still apply).
    func applyPushedSnapshot(_ snapshot: [String: Any]) {
        if !connected { FatClientLog.log("push: first snapshot") }
        noteLinkSuccess()
        apply(snapshot)
    }

    // MARK: - Link health

    /// What the measured path is, for the readout.
    private var linkPathLabel: String {
        if let c = host.cloud { return c.serverLabel }
        guard let pid = host.peerDeviceID else { return "direct SSH" }
        switch P2PBroker.shared.cachedEndpoint(forPeer: pid)?.path {
        case .lan?: return "P2P LAN"
        case .direct?: return "P2P direct"
        case .relay?: return "P2P relay (bromure.io)"
        case nil: return "P2P (establishing)"
        }
    }

    /// One-line readout of the link (see `linkReadout`).
    func describeLink() -> String {
        LinkStats.describe(linkStats.snapshot(), path: linkPathLabel)
    }

    /// The debug/automation view of the link.
    func linkDebugState() -> [String: Any] {
        let s = linkStats.snapshot()
        var d: [String: Any] = [
            "connected": connected, "slow": linkSlow,
            "consecutiveFailures": health.consecutiveFailures,
            "readout": describeLink(), "path": linkPathLabel,
            "recvIdleTimeoutSec": s.recvIdleTimeout,
            "pollGapSec": LinkTimeouts.pollGap(srtt: s.srtt),
            "samples": s.samples,
        ]
        if let v = s.srtt { d["srttMs"] = Int(v * 1000) }
        d["rttvarMs"] = Int(s.rttvar * 1000)
        if let v = s.minRTT { d["minRttMs"] = Int(v * 1000) }
        if let v = s.lastRTT { d["lastRttMs"] = Int(v * 1000) }
        if let v = s.bytesPerSecond { d["bytesPerSecond"] = Int(v) }
        if let at = health.lastSuccessAt { d["sinceLastSuccessSec"] = Date().timeIntervalSince(at) }
        let sim = LinkSimulation.current
        if sim.isActive { d["simulated"] = sim.label }
        return d
    }

    private func noteLinkSuccess() {
        health.recordSuccess(at: Date())
        lastError = nil
        linkVerdict = nil
        peerFailStreak = 0
        refreshLinkHealth()
    }

    /// Re-derive `connected` / `linkSlow` from the monitor. Called on every
    /// poll outcome and every poll-timer tick (so a link goes down while a
    /// slow poll is still hanging, not only when it finally fails).
    private func refreshLinkHealth() {
        let now = Date()
        let snap = linkStats.snapshot()
        // An auth or host-key verdict is an answer, not a slow link.
        let verdictDown = linkVerdict == .authFailed || linkVerdict == .hostKeyChanged
        let state = verdictDown ? .down
            : health.state(at: now, lastProgressAt: snap.lastProgressAt, srtt: snap.srtt)
        let up = state == .live || state == .slow
        let slow = state == .slow
        if up != connected {
            FatClientLog.log("link: \(up ? "UP" : "DOWN") (\(health.consecutiveFailures) failed poll(s)) — "
                + LinkStats.describe(snap, path: linkPathLabel))
            connected = up
            // A server back from a restart may be a newer build.
            if up { serverLacksTypeRoute = false; serverLacksTranscriptSync = false }
        }
        if slow != linkSlow {
            FatClientLog.log("link: \(slow ? "slow" : "normal") — " + LinkStats.describe(snap, path: linkPathLabel))
            linkSlow = slow
        }
        let readout = LinkStats.describe(snap, path: linkPathLabel)
        if readout != linkReadout { linkReadout = readout }
        // A periodic line in the fat-client log, so a user's report carries
        // the path's actual numbers.
        if now.timeIntervalSince(lastLinkLog) > 60, snap.samples > 0 {
            lastLinkLog = now
            FatClientLog.log("link: \(readout)")
        }
    }

    /// Upgrade from polling to push once a snapshot advertises `supportsPush`.
    private func startPushSubscription() {
        guard stateStream == nil else { return }
        let s = StateStream(host: host)
        s.controller = self
        stateStream = s
        s.start()
        FatClientLog.log("push: subscribing (server advertised supportsPush)")
    }

    func pollOnce(force: Bool = true) {
#if os(macOS)
        if cloudHoldsPoll(force: force) { return }
#endif
        // Every tick re-evaluates the link, so a poll hanging on a dead link
        // still takes the mirror down once the hysteresis says so.
        if revision > 0 || health.consecutiveFailures > 0 { refreshLinkHealth() }
        if polling { return }   // don't stack requests if the link is slow
        // On a slow link, space polls by its RTT (a poll is ~3 round trips);
        // the timer ticks every 0.75 s. Explicit kicks (an action's refresh,
        // a network change, foregrounding) go at once.
        let gap = LinkTimeouts.pollGap(srtt: linkStats.snapshot().srtt)
        if !force, Date().timeIntervalSince(lastPollStart) < gap - 0.05 { return }
        lastPollStart = Date()
        polling = true
        let host = self.host
        let viewing = viewingHeader
        let presenceOnly = hasLivePush && !force
        pollQueue.async { [weak self] in
            let client = RemoteTransport.client(for: host)
            // Console-presence: report how recently THIS client's user was
            // active, so the server can route agent browser streams to the
            // console used last (see ConsolePresence); and which of its
            // workspaces are on screen here (its Memory saver keeps those up).
            var headers = [("X-Bromure-Console-Idle-Ms", String(ConsolePresence.shared.idleMillis()))]
            if let viewing { headers.append(("X-Bromure-Viewing", viewing)) }
            if presenceOnly { headers.append(("X-Bromure-Sync", "presence")) }
            let resp = try? client.request("GET", "/state", extraHeaders: headers)
            // No answer at all: what SSH said about the dial (auth rejected,
            // host key changed, or plain unreachable).
            let verdict = resp == nil ? SSHDialer.shared.lastDialVerdict(hostID: host.id) : nil
            DispatchQueue.main.async {
                guard let self else { return }
                self.polling = false
#if os(macOS)
                // The cloud server's own word (starting, full, a limit).
                if self.cloudPolled(ok: resp?.status == 200) { return }
#endif
                if let resp, resp.status == 200 {
                    if !self.connected { FatClientLog.log("poll: connected, status 200") }
                    self.noteLinkSuccess()
                    if !(presenceOnly && resp.json["presence"] as? Bool == true) { self.apply(resp.json) }
                } else {
                    self.health.recordFailure()
                    FatClientLog.log("poll: FAILED status=\(resp?.status ?? -1) "
                        + "(\(self.health.consecutiveFailures) in a row) — \(self.describeLink())")
                    self.lastError = "not reachable"
                    if self.linkVerdict != verdict { self.linkVerdict = verdict }
                    self.refreshLinkHealth()
                    if let pid = host.peerDeviceID {
                        self.peerFailStreak += 1
                        // Only a link the hysteresis calls DOWN gets its P2P
                        // path torn down: that teardown kills every terminal
                        // riding it, so a slow-but-alive relay must not get it.
                        if self.peerFailStreak >= 3, !self.connected {
                            if P2PBroker.shared.isEstablishing(pid) {
                                // A single-flight establish is still running
                                // (slow relay path). Don't reap the peer now —
                                // closePeer would drop the shim this establish
                                // is about to cache, tearing the path down as
                                // fast as it's built. Let it finish; a genuinely
                                // dead path clears `establishing` and the next
                                // streak reaps it.
                                FatClientLog.log("p2p: mirror unreachable but establish in flight — deferring teardown")
                            } else {
                                self.peerFailStreak = 0
                                FatClientLog.log("p2p: mirror unreachable — tearing down the peer path to re-establish")
                                // Everything closing the window drops (what
                                // reconnecting by hand did and this didn't):
                                // the pooled SSH connections over the old path
                                // too, half-open ones included — the next dial
                                // starts clean.
                                SSHDialer.shared.closeHost(host.id)
                                P2PBroker.shared.closePeer(pid)
                            }
                        }
                    }
                }
            }
        }
    }

    /// A pending prompt's answer, followed to the host's reply (`send`
    /// drops it). Hidden here meanwhile. The host took it, or says it's no
    /// longer pending (404: answered elsewhere, timed out): it stays hidden.
    /// Anything else -- no answer, an error -- shows it again at once, to
    /// answer again: hidden for good, the host would time out to its
    /// fallback with this mirror unable to answer (Finding CWE-252, "Failed
    /// consent POST permanently hides a pending prompt on the mirror").
    private func postPromptAnswer(_ id: String, choice: Int) {
        let host = self.host
        let path = "/prompts/\(ControlClient.encodeSegment(id))/answer"
        promptRetries.remove(id)
        let token = beginOutgoing()
        pollQueue.async { [weak self] in
            let status = (try? RemoteTransport.client(for: host).request("POST", path, body: ["choice": choice]))?.status
            FatClientLog.log("prompt answer \(id) status=\(status ?? -1)")
            DispatchQueue.main.async {
                guard let self else { return }
                self.endOutgoing(token)
                if !Self.promptAnswerSettled(status: status) {
                    if let u = UUID(uuidString: id) { self.answeredPromptIDs.remove(u) }
                    self.promptRetries.insert(id)
#if os(macOS)
                    self.promptedIDs.remove(id)
#endif
                    self.applyPendingPrompts(self.lastPendingPrompts)
                }
                self.pollOnce()
            }
        }
    }

    /// The host has a prompt's answer, or the prompt is no longer pending.
    nonisolated static func promptAnswerSettled(status: Int?) -> Bool {
        guard let status else { return false }
        return (200..<300).contains(status) || status == 404
    }

    nonisolated static func promptRetryNotice(_ hostName: String) -> String {
        String(format: NSLocalizedString("Your answer didn't reach %@. Choose again.", comment: "fat client prompt"), hostName)
    }

    /// Fire an arbitrary control-plane request off-main (ssh blocks), then poll.
    private func send(_ method: String, _ path: String, body: [String: Any]? = nil,
                      then refresh: Bool = true) {
        let host = self.host
#if os(macOS)
        wakeCloud()
#endif
        // On its way from now — queued behind a poll included — until the
        // host answers (or the request fails).
        let token = beginOutgoing()
        pollQueue.async { [weak self] in
            FatClientLog.log("send START \(method) \(path)")   // paired with DONE — a START with no DONE = a hung request blocking the serial pollQueue
            let client = RemoteTransport.client(for: host)
            let resp = try? client.request(method, path, body: body)
            FatClientLog.log("send DONE \(method) \(path) status=\(resp?.status ?? -1)")
            DispatchQueue.main.async {
                self?.endOutgoing(token)
                if refresh { self?.pollOnce() }
            }
        }
    }

    // MARK: Apply snapshot → models

    private func apply(_ snapshot: [String: Any]) {
        // Older than what's on screen (same server run): drop it. A server
        // without the stamp is applied as before.
        if let epoch = snapshot["epoch"] as? String, let gen = snapshot["generation"] as? Int {
            if epoch == appliedEpoch, gen < appliedGeneration { return }
            appliedEpoch = epoch
            appliedGeneration = gen
        }
        // Guard against a degenerate /state. A 200 poll whose body was truncated
        // or failed to parse arrives as an (almost) empty snapshot, and a server
        // whose list isn't wired yet sends an empty one. Applying it wipes
        // the ENTIRE mirror for one poll — every workspace row, tab and grid cell,
        // the board, the sessions stage, and a sign-in in progress (a missing
        // `pendingRegistration` reads as "the flow ended") — and because the
        // workspace screen unmounts its live terminals whenever `isRunning`
        // goes false, the screen flashes to a blank "Info" view until the next
        // good poll repaints it. So once anything was applied, a snapshot with
        // no `workspaces` array, or one whose host says it didn't list them,
        // keeps the last good state — even with no workspace left to keep,
        // since that is a steady state now. A listed, empty array is real: the
        // last workspace was deleted — skipping it froze the mirror on the
        // deleted row for good. (keys= reveals the cause.)
        let listedWorkspaces = snapshot["workspaces"] as? [[String: Any]]
        let degenerate = listedWorkspaces == nil || snapshot["workspacesListed"] as? Bool == false
        if degenerate, revision > 0 {
            FatClientLog.log("apply: skipped degenerate snapshot "
                + "(keys=[\(snapshot.keys.sorted().joined(separator: ","))]) — "
                + "kept \(profilesByID.count) workspaces")
            return
        }
        // First: the workspace/VM updates below already consult it.
        isAgentHost = snapshot["hostKind"] as? String == "agent-host"
        if listModel.switchboardAvailable == isAgentHost { listModel.switchboardAvailable = !isAgentHost }
#if os(macOS)
        updateDelegationRelay()
#endif
        let workspaces = listedWorkspaces ?? []
        let attached = Set(workspaces.compactMap { w -> UUID? in
            guard w["hostKind"] as? String == "agent-host" else { return nil }
            return (w["id"] as? String).flatMap(UUID.init(uuidString:))
        })
        if attached != agentHostWorkspaces { agentHostWorkspaces = attached }
        let offer = HostOffer(state: snapshot, machines: HostOffer.machines(workspaces))
        if offer != hostOffer { hostOffer = offer }
        browserMachines = Set(workspaces.compactMap { w -> UUID? in
            guard w["browserTools"] as? Bool == true else { return nil }
            return (w["id"] as? String).flatMap(UUID.init(uuidString:))
        }).intersection(attached)
        // Listed apart, and flagged unsandboxed (see NativeMachine).
        if listModel.machineIDs != attached { listModel.machineIDs = attached }
        // Native machines asking to join the server's fleet (the dialog),
        // and the blocked ones.
        let pendingMachines = FleetMachine.list(snapshot["pendingMachines"])
        if listModel.pendingMachines != pendingMachines { listModel.pendingMachines = pendingMachines }
        let blockedMachines = FleetMachine.list(snapshot["blockedMachines"])
        if listModel.blockedMachines != blockedMachines { listModel.blockedMachines = blockedMachines }
        let vms = (snapshot["vms"] as? [[String: Any]]) ?? []
        let grid = (snapshot["gridLayout"] as? [String: Any]) ?? ["cells": []]
        let autos = (snapshot["automations"] as? [String: Any]) ?? [:]

        if let cidr = snapshot["vmnetSubnet"] as? String, cidr != vmnetSubnet {
            vmnetSubnet = cidr
            FatClientLog.log("apply: remote vmnet subnet = \(cidr)")
#if os(macOS)
            // Optional system-wide tunnel: route the remote subnet literally to a
            // utun (needs the privileged helper; degrades to SOCKS if unavailable).
            startTunnelIfNeeded()
#endif
        }

        applyWorkspaces(workspaces, vms: vms)
        applyGrid(grid)
        applyAutomations(autos)
        applyTasks((snapshot["tasks"] as? [String: Any]) ?? [:])
        let attachments = snapshot["taskAttachments"] as? Bool == true
        if attachments != hostTakesAttachments { hostTakesAttachments = attachments }
        let budgets = snapshot["taskBudgets"] as? Bool == true
        if budgets != hostHasBudgets { hostHasBudgets = budgets }
        let teleports = snapshot["teleport"] as? Bool == true
        if teleports != hostTeleports { hostTeleports = teleports }
        let across = snapshot["teleportAcross"] as? Bool == true
        if across != hostTeleportsAcross { hostTeleportsAcross = across }
        // Only when present: a partial snapshot must not wipe the clusters.
        if let kube = snapshot["kubeClusters"] as? [String: Any] { applyKubeClusters(kube) }
        applySessions(snapshot["agentSessions"] as? [Any])
        applyRooms(snapshot["agentRooms"] as? [[String: Any]])
        applyInstructionPresets(snapshot["instructionPresets"] as? [[String: Any]])
        applyDelegations(snapshot["delegations"] as? [Any])
        lastPendingPrompts = (snapshot["pendingPrompts"] as? [[String: Any]]) ?? []
        applyPendingPrompts(lastPendingPrompts)
        applySubscriptions((snapshot["subscriptions"] as? [String: Any]) ?? [:])
        applyPendingRegistration(snapshot["pendingRegistration"] as? [String: Any])
        applyGuestLinks(snapshot["guestLinks"] as? [[String: Any]],
                        done: snapshot["guestLinksDone"] as? [String] ?? [])
        applyRegistrationSnapshot(pending: snapshot["pendingRegistration"] as? [String: Any],
                                  ended: snapshot["registrationEnded"] as? [String: Any],
                                  endedList: snapshot["registrationsEnded"] as? [[String: Any]])
#if os(macOS)
        applyLocalModels(snapshot["localModels"] as? [String: Any])
        // Mirror the host's security-engine decisions so the Security Timeline
        // window works on a fat client too — the engines (credential broker,
        // firewall, guardrails, MiTM) run on the remote host, so the local
        // store is otherwise empty. Only rebuild when the key is present: a
        // partial/truncated snapshot must not wipe the last good timeline.
        if let head = snapshot["securityTimelineHead"] as? [String: Any],
           let mark = SecurityTimeline.SyncMark(head) {
            // A host that syncs by deltas: its totals as it counts them, and
            // the rows this copy hasn't got (the mirrored rows are ignored).
            securityDeltaHost = true
            SecurityTimeline.shared.noteMachine(securityMirrorKey, host: host)
            if let totals = SecurityTimeline.Totals.byRange(wire: head["totals"] as? [String: Any]) {
                SecurityTimeline.shared.applyRemoteTotals(totals, host: securityMirrorKey)
            }
            if SecurityTimeline.shared.needsDelta(host: securityMirrorKey, head: mark),
               securityHistoryInFlight == 0,
               securityHistoryRetryAt.map({ Date() >= $0 }) ?? true {
                fetchSecurityDelta()
            }
        } else if let rows = snapshot["securityTimeline"] as? [[String: Any]] {
            // A host that synced by deltas and now only mirrors (an older
            // version on the same address): its totals and sync mark are
            // that run's, and the history the window asked for is owed
            // (Finding: "Older host fallback keeps stale delta totals and
            // disables history fetching").
            if securityDeltaHost {
                securityDeltaHost = false
                SecurityTimeline.shared.forgetDeltaSync(host: securityMirrorKey)
                securityHistoryOwed = securityHistoryRequested
            }
            // Who the bucket is: its label in the window.
            SecurityTimeline.shared.noteMachine(securityMirrorKey, host: host)
            let epoch = snapshot["securityTimelineEpoch"] as? String
            SecurityTimeline.shared.applyMirror(
                rows, host: securityMirrorKey,
                oldestRetained: (snapshot["securityTimelineOldest"] as? Double).map(Date.init(timeIntervalSince1970:)),
                oldestSeq: snapshot["securityTimelineOldestSeq"] as? Int, epoch: epoch)
            // The fetched history is from an earlier run of the host (it
            // restarted) or didn't say -- its rows' numbers can't be compared
            // -- or the last one asked for never landed: fetch it (again).
            if Self.shouldFetchHistory(
                requested: securityHistoryRequested || securityHistoryGeneration > 0,
                outstanding: securityHistoryOwed || securityHistoryGeneration > securityHistoryApplied,
                stale: SecurityTimeline.shared.historyIsStale(host: securityMirrorKey, epoch: epoch),
                inFlight: securityHistoryInFlight > 0, now: Date(), retryAt: securityHistoryRetryAt) {
                fetchSecurityHistory(hours: securityHistoryHours)
            }
        }
#endif
        revision &+= 1
        if revision == 1 {
            FatClientLog.log("apply: \(workspaces.count) workspaces, \(vms.count) running, "
                + "\(gridStore.cells.count) grid cells, \(automationStore.automations.count) automations")
        }
        // Upgrade to push once we learn the server supports it (idempotent).
        if snapshot["supportsPush"] as? Bool == true { startPushSubscription() }
        onSnapshotApplied?()
    }

    /// The workspace's browser settings from its `/state` row
    /// (`ACAppDelegate.browserRowFields`). An older host that doesn't send
    /// them: the defaults, as before.
    static func applyBrowserFields(from w: [String: Any], to p: inout Profile) {
        p.browserDisabled = w["browserDisabled"] as? Bool ?? false
        p.browserPersistent = w["browserPersistent"] as? Bool ?? false
        p.browserAllowUploads = w["browserAllowUploads"] as? Bool ?? true
        p.browserAllowDownloads = w["browserAllowDownloads"] as? Bool ?? true
        p.browserWebcam = w["browserWebcam"] as? Bool ?? false
        p.browserMicrophone = w["browserMicrophone"] as? Bool ?? false
    }

    private func applyWorkspaces(_ workspaces: [[String: Any]], vms: [[String: Any]]) {
        // ProfileRows (all workspaces) + minimal mirrored Profiles.
        var rows: [SessionListModel.ProfileRow] = []
        var newProfiles: [Profile.ID: Profile] = [:]
        var newCredentials: [Profile.ID: WorkspaceCredentials] = [:]
        var newSpecs: [Profile.ID: WorkspaceSpec] = [:]
        var unsandboxed = Set<Profile.ID>()
        for w in workspaces {
            guard let idStr = w["id"] as? String, let id = UUID(uuidString: idStr) else { continue }
            let name = w["name"] as? String ?? "?"
            let accentHex = w["accentHex"] as? String ?? "#888888"
            let state: SessionListModel.RunState
            switch w["state"] as? String {
            case "running":   state = .running
            case "booting":   state = .booting
            case "suspended": state = .suspended
            default:          state = .off
            }
            rows.append(SessionListModel.ProfileRow(
                id: id, name: name, accentHex: accentHex, state: state,
                compromised: (w["compromised"] as? Bool) ?? false,
                squelch: (w["squelch"] as? Bool) ?? false,
                squelchSummary: (w["squelchSummary"] as? [String: Any]).flatMap {
                    (try? JSONSerialization.data(withJSONObject: $0))
                        .flatMap { try? JSONDecoder().decode(SquelchSummary.self, from: $0) }
                },
                notes: w["comments"] as? String ?? ""))
            // Absent (an older host): unknown, so the shield stays.
            if (w["sandboxed"] as? Bool) == false { unsandboxed.insert(id) }

            var spec = WorkspaceSpec()
            spec.memoryGB = w["memoryGB"] as? Int ?? 4
            spec.cpus = w["cpuCount"] as? Int ?? 0
            spec.diskAllocatedBytes = Int64((w["diskAllocatedBytes"] as? Int) ?? 0)
            spec.diskCapacityBytes = Int64((w["diskCapacityBytes"] as? Int) ?? 0)
            spec.homeImageBytes = (w["homeImageBytes"] as? Int).map(Int64.init)
            newSpecs[id] = spec

            var p = Profile(
                id: id, name: name,
                tool: Profile.Tool(rawValue: w["tool"] as? String ?? "") ?? .claude,
                authMode: Profile.AuthMode(rawValue: w["authMode"] as? String ?? "") ?? .token)
            p.color = ProfileColor(rawValue: w["color"] as? String ?? "") ?? .gray
            p.squelch.enabled = (w["squelch"] as? Bool) ?? false
            p.comments = w["comments"] as? String ?? ""
            p.memoryGB = spec.memoryGB
            p.additionalTools = Self.additionalTools(from: w, primary: p.tool)
            // Terminal appearance overrides, mirrored so the client's ghostty
            // surfaces render the workspace's colors/fonts (absent = fall back
            // to this device's own terminal defaults, like resolveStyle does).
            p.customFontFamily = w["fontFamily"] as? String
            p.customFontSize = w["fontSize"] as? Int
            p.customBackgroundHex = w["backgroundHex"] as? String
            p.customForegroundHex = w["foregroundHex"] as? String
            Self.applyBrowserFields(from: w, to: &p)
            p.applyTaskFields(from: w)
            newProfiles[id] = p
            if let gh = w["hasGitHubToken"] as? Bool {
                newCredentials[id] = WorkspaceCredentials(
                    github: gh, linear: w["hasLinearToken"] as? Bool ?? false,
                    askBeforeUseLabels: w["askBeforeUseLabels"] as? [String] ?? [],
                    readyTools: Self.readyTools(from: w))
            }
        }
        // Restyle live terminal surfaces when a workspace's appearance changed
        // on the host (the local editor applies saves live; the mirror should
        // too). Fired only on actual change — snapshots arrive every ~0.5s.
        for (id, p) in newProfiles {
            guard let old = profilesByID[id] else { continue }
            if old.customFontFamily != p.customFontFamily
                || old.customFontSize != p.customFontSize
                || old.customBackgroundHex != p.customBackgroundHex
                || old.customForegroundHex != p.customForegroundHex {
                onAppearanceChanged?(p)
            }
        }
        // The browser turned off (or its boot settings changed) on the host:
        // told once the mirror holds the new values, so the window closes or
        // restarts this client's browser for it.
        let browserMoved = newProfiles.compactMap { id, p -> Profile.ID? in
            guard let old = profilesByID[id] else { return nil }
            return old.browserDisabled != p.browserDisabled || old.browserBootSettingsDiffer(from: p) ? id : nil
        }
        profilesByID = newProfiles
        for id in browserMoved { onBrowserSettingsChanged?(id) }
        if credentialsByID != newCredentials { credentialsByID = newCredentials }
        let storageMoved = Self.storageChanged(rows: (listModel.profileRows, rows), specs: (specs, newSpecs))
        specs = newSpecs
        if listModel.profileRows != rows { listModel.profileRows = rows }
        if listModel.unsandboxedProfileIDs != unsandboxed { listModel.unsandboxedProfileIDs = unsandboxed }
        for id in storageMoved {
            NotificationCenter.default.post(name: .bromureWorkspaceStorageChanged, object: id)
        }

        // Running entries: one VMEntry per running VM, carrying a live TabsModel.
        var entries: [SessionListModel.VMEntry] = []
        var liveIDs = Set<Profile.ID>()
#if os(macOS)
        var unresponsiveNow = Set<Profile.ID>()
#endif
        var rebootedIDs = Set<Profile.ID>()   // a new boot since last poll → the VM rebooted
        let offset = Self.wallClockOffset()
        let step = Self.clockStep(last: lastWallClockOffset, now: offset)
        lastWallClockOffset = offset
        if step != 0 {
            for (k, d) in bootTimes { bootTimes[k] = d.addingTimeInterval(step) }
        }
        for vm in vms {
            guard let idStr = vm["id"] as? String, let id = UUID(uuidString: idStr) else { continue }
            // Kubernetes node VMs aren't workspaces — the cluster dashboard
            // shows them; they must not mint machine rows or sessions here.
            if let k = vm["kubeClusterID"] as? String, !k.isEmpty { continue }
            liveIDs.insert(id)
            let model = tabsModels[id] ?? {
                let m = TabsModel(); tabsModels[id] = m; return m
            }()
            model.accentHex = vm["accentHex"] as? String
                ?? profilesByID[id]?.color.hexInUI ?? "#3B82F6"
            model.ipAddress = (vm["ip"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            model.vmCPU = vm["cpu"] as? Double ?? 0
            model.vmMemUsedKB = vm["memUsedKB"] as? Int ?? 0
            model.vmMemTotalKB = vm["memTotalKB"] as? Int ?? 0
            model.vmLoad = vm["load"] as? Double ?? 0
            model.vmDiskUsedKB = vm["diskUsedKB"] as? Int ?? 0
            model.vmDiskTotalKB = vm["diskTotalKB"] as? Int ?? 0
#if os(macOS)
            if vm["guestUnresponsive"] as? Bool == true { unresponsiveNow.insert(id) }
#endif
            let stamp = vm["bootedAt"] as? Double
            var stampMoved = false
            if let stamp {
                if let prev = bootStamps[id], Self.bootStampMoved(prev: prev, new: stamp) {
                    rebootedIDs.insert(id)
                    stampMoved = true
                } else if let prev = bootStamps[id], let last = lastUptimes[id],
                          let up = vm["uptimeSeconds"] as? Int,
                          Self.bootStampWentBack(prev: prev, new: stamp, lastUptime: last, uptime: up) {
                    // Before, `min` kept the previous boot's date for the
                    // whole new boot (dashboard uptime, the iPad transcript
                    // floor letting the last boot's questions through).
                    rebootedIDs.insert(id)
                    stampMoved = true
                }
                bootStamps[id] = stamp
            }
            if let up = vm["uptimeSeconds"] as? Int {
                lastUptimes[id] = up
                let derived = Date(timeIntervalSinceNow: TimeInterval(-up))
                if stamp != nil, let prev = bootTimes[id] {
                    // The host stamps its boot: the date here (dashboard
                    // uptime, the transcript floor) moves on a new boot only.
                    // Otherwise only ever earlier — the most on-time sample —
                    // never later: a late reply (its uptime short by the
                    // delay) or a Mac that slept (awake-only uptime) moved
                    // it forward, cutting the uptime and the transcript.
                    bootTimes[id] = Self.bootTime(prev: prev, derived: derived, stampMoved: stampMoved,
                                                  confirmed: bootConfirmed.contains(id))
                    if stampMoved {
                        bootConfirmed.remove(id)
                    } else if abs(prev.timeIntervalSince(derived)) <= Self.earlierSampleCap {
                        bootConfirmed.insert(id)
                    }
                } else if let prev = bootTimes[id] {
                    if Self.uptimeDidReset(prevBoot: prev, newBoot: derived) {
                        if stamp == nil { rebootedIDs.insert(id) }
                        bootTimes[id] = derived
                    } else if abs(prev.timeIntervalSince(derived)) >= 3 {
                        bootTimes[id] = derived   // minor drift correction
                    }
                    // else stable — keep prev (dashboard uptime doesn't wobble)
                } else {
                    bootTimes[id] = derived   // first sighting, never a reboot
                    bootConfirmed.remove(id)
                }
            }
            mounts[id] = vm["mounts"] as? [String] ?? []
            // Fusion state for the toolbar's ⚡ toggle. Skip the engaged bit
            // briefly after a local toggle so an in-flight (stale) poll can't
            // flap the button before the POST lands on the remote.
            let fusionConfigurable = vm["fusionConfigurable"] as? Bool ?? false
            if model.fusionConfigurable != fusionConfigurable {
                model.fusionConfigurable = fusionConfigurable
            }
            if Date().timeIntervalSince(fusionTouched[id] ?? .distantPast) > 3 {
                let engaged = vm["fusionEngaged"] as? Bool ?? false
                if model.fusionEngaged != engaged { model.fusionEngaged = engaged }
            }
            applyRemotePorts(model, vm)
            applyRemoteDocker(model, vm)
            var tabDicts = (vm["tabs"] as? [[String: Any]]) ?? []
            // Honor optimistic tab drops (a Close tap / ctrl-D): keep a dropped
            // window hidden until the server confirms it gone — so an in-flight
            // stale poll can't flash the chip back — and clear the pending mark
            // once it's confirmed absent (or a reboot legitimately rebuilt it).
            if let pending = pendingTabDrops[id], !pending.isEmpty {
                let present = Set(tabDicts.compactMap { $0["index"] as? Int })
                let stillPending = TabDrops.stillPending(pending, listed: present)
                pendingTabDrops[id] = stillPending.isEmpty ? nil : stillPending
                tabDicts = tabDicts.filter { stillPending[$0["index"] as? Int ?? -1] == nil }
            }
            applyRemoteTabs(model, tabDicts)
            // The server sends its guests' own rosters — live whenever there
            // is one. An empty roster means tmux isn't up yet (boot), not
            // "all windows closed" — only reconcile surfaces against a
            // populated list.
            if model.rosterLive != !tabDicts.isEmpty { model.rosterLive = !tabDicts.isEmpty }
            if !tabDicts.isEmpty { onTabsApplied?(id, Set(model.tabs.map(\.index))) }
            let name = vm["name"] as? String ?? profilesByID[id]?.name ?? "?"
            entries.append(SessionListModel.VMEntry(
                id: id, name: name,
                accentHex: model.accentHex, model: model))
        }
        tabsModels = tabsModels.filter { liveIDs.contains($0.key) }
#if os(macOS)
        noteUnresponsive(unresponsiveNow)
#endif
        // Keep bootTimes across a brief running-absence (a reboot drops the VM
        // from /state for a few polls), so the uptime-reset comparison still
        // fires when it returns — only forget it when the workspace itself is
        // gone. Filtering by liveIDs here would erase the pre-reboot boot time
        // and the return would look like a first sighting (missed reboot).
        bootTimes = bootTimes.filter { profilesByID[$0.key] != nil }
        bootStamps = bootStamps.filter { profilesByID[$0.key] != nil }
        mounts = mounts.filter { liveIDs.contains($0.key) }
        // A rebooted workspace's browser is bound to the old boot's network
        // (its IP inside the SOCKS-routed subnet); the window rebuilds it so the
        // pane isn't left with dead connections / tabs on the previous boot.
        for id in rebootedIDs { onWorkspaceRebooted?(id) }
        // Rebuild entries only when the id set changes (the shared TabsModels
        // update in place, so the sidebar tab rows still refresh live).
        if Set(listModel.entries.map(\.id)) != liveIDs {
            listModel.entries = entries
        }
    }

    /// Reconcile a remote roster (array of tab dicts) into a `TabsModel`.
    /// Mirrors `SessionPane.applyTabList` but operates on the model directly.
    private func applyRemoteTabs(_ model: TabsModel, _ tabs: [[String: Any]]) {
        model.applyRoster(tabs)
    }

    /// Mirror the guest's listening sockets into the shared `TabsModel` (feeds
    /// the VM dashboard's ports card, exactly like `applyListeningPorts`).
    private func applyRemotePorts(_ model: TabsModel, _ vm: [String: Any]) {
        let ports = ((vm["listeningPorts"] as? [[String: Any]]) ?? []).map {
            ListeningPort(proto: $0["proto"] as? String ?? "tcp",
                          addr: $0["addr"] as? String ?? "",
                          port: $0["port"] as? Int ?? 0,
                          process: $0["process"] as? String ?? "")
        }
        if model.vmListeningPorts != ports { model.vmListeningPorts = ports }
    }

    /// Mirror the guest's docker state (containers / images / volumes / binfmt)
    /// into the shared `TabsModel` — the remote Docker dashboard renders from
    /// these.
    private func applyRemoteDocker(_ model: TabsModel, _ vm: [String: Any]) {
        let containers = ((vm["dockerContainers"] as? [[String: Any]]) ?? []).map { d -> DockerContainer in
            var c = DockerContainer(
                id: d["id"] as? String ?? "",
                name: d["name"] as? String ?? "",
                image: d["image"] as? String ?? "",
                status: d["status"] as? String ?? "",
                state: d["state"] as? String ?? "",
                ports: d["ports"] as? String ?? "",
                runningFor: d["runningFor"] as? String ?? "",
                mounts: d["mounts"] as? String ?? "",
                cpuPerc: d["cpuPerc"] as? String ?? "",
                memUsage: d["memUsage"] as? String ?? "")
            c.arch = d["arch"] as? String ?? ""
            return c
        }
        if model.dockerContainers != containers { model.dockerContainers = containers }
        let images = ((vm["dockerImages"] as? [[String: Any]]) ?? []).map {
            DockerImage(id: $0["id"] as? String ?? "",
                        repository: $0["repository"] as? String ?? "<none>",
                        tag: $0["tag"] as? String ?? "<none>",
                        size: $0["size"] as? String ?? "",
                        created: $0["created"] as? String ?? "")
        }
        if model.dockerImages != images { model.dockerImages = images }
        let volumes = ((vm["dockerVolumes"] as? [[String: Any]]) ?? []).map {
            DockerVolume(name: $0["name"] as? String ?? "",
                         driver: $0["driver"] as? String ?? "",
                         mountpoint: $0["mountpoint"] as? String ?? "",
                         createdAt: $0["createdAt"] as? String ?? "",
                         size: $0["size"] as? String ?? "")
        }
        if model.dockerVolumes != volumes { model.dockerVolumes = volumes }
        if let arches = vm["dockerBinfmt"] as? [String], !arches.isEmpty {
            if !model.binfmtProbed { model.binfmtProbed = true }
            if model.binfmtArches != arches { model.binfmtArches = arches }
        }
    }

    /// Surface the remote's pending decision prompts (storage upgrade, drift
    /// reset, compromise wipe, …) as LOCAL alerts — the whole point of the
    /// prompt broker: the interface that initiated the action answers. The
    /// chosen button index rides back over the tunnel.
    /// A pending prompt as an inbox decision. Its deny is its safe choice
    /// (`fallback`); when and until when it asks come from newer hosts.
    nonisolated static func inboxConsent(_ p: [String: Any]) -> DecisionConsent? {
        guard let raw = p["id"] as? String, let id = UUID(uuidString: raw) else { return nil }
        let buttons = (p["buttons"] as? [String]) ?? ["OK"]
        let fallback = (p["fallback"] as? Int).flatMap { buttons.indices.contains($0) ? $0 : nil }
        let deadline = (p["deadline"] as? Double).flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
        let asked = (p["askedAt"] as? Double).flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
        return DecisionConsent(id: id, profileID: (p["profileID"] as? String).flatMap(UUID.init(uuidString:)),
                               title: p["title"] as? String ?? "", message: p["message"] as? String ?? "",
                               choices: buttons, denyIndex: fallback, deadline: deadline,
                               askedAt: asked ?? Date())
    }

    /// The pending prompts the inbox lists: everything pending but what was
    /// answered here, its first-seen time kept when the host sends none.
    private func inboxPromptsFrom(_ prompts: [[String: Any]]) -> [DecisionConsent] {
        let seen = Dictionary(inboxPrompts.map { ($0.id, $0.askedAt) }, uniquingKeysWith: { a, _ in a })
        answeredPromptIDs.formIntersection(prompts.compactMap { ($0["id"] as? String).flatMap(UUID.init(uuidString:)) })
        promptRetries.formIntersection(prompts.compactMap { $0["id"] as? String })
        return prompts.compactMap { p -> DecisionConsent? in
            guard var c = Self.inboxConsent(p), !answeredPromptIDs.contains(c.id) else { return nil }
            if promptRetries.contains(c.id.uuidString) { c.message = Self.promptRetryNotice(host.name) + "\n\n" + c.message }
            if p["askedAt"] == nil, let t = seen[c.id] { c.askedAt = t }
            return c
        }
    }

#if !os(macOS)
    private func applyPendingPrompts(_ prompts: [[String: Any]]) {
        let list = inboxPromptsFrom(prompts)
        if list != inboxPrompts { inboxPrompts = list }
        let parsed = prompts.compactMap { p -> DecisionPrompt? in
            // Answered here (its alert or the inbox): gone until the host
            // drops it, or the next poll showed it again.
            guard let id = p["id"] as? String,
                  !(UUID(uuidString: id).map { answeredPromptIDs.contains($0) } ?? false) else { return nil }
            let message = p["message"] as? String ?? ""
            return DecisionPrompt(
                id: id,
                title: p["title"] as? String ?? "Bromure — \(host.name)",
                message: promptRetries.contains(id) ? Self.promptRetryNotice(host.name) + "\n\n" + message : message,
                buttons: (p["buttons"] as? [String]) ?? ["OK"])
        }
        if decisionPrompts != parsed { decisionPrompts = parsed }
    }

    /// Send the chosen button index back over the tunnel and drop the prompt
    /// locally (the next poll confirms it's gone host-side).
    func answerPrompt(_ id: String, choice: Int) {
        if let u = UUID(uuidString: id) {
            answeredPromptIDs.insert(u)
            inboxPrompts.removeAll { $0.id == u }
        }
        decisionPrompts.removeAll { $0.id == id }
        postPromptAnswer(id, choice: choice)
    }

    /// Answer a pending prompt from the inbox: its alert goes with it.
    /// False when it's no longer pending here.
    func answerInboxPrompt(_ id: UUID, choice: Int) -> Bool {
        guard let p = inboxPrompts.first(where: { $0.id == id }), p.choices.indices.contains(choice) else { return false }
        answerPrompt(id.uuidString, choice: choice)
        return true
    }
#else
    /// Answer a pending prompt from the inbox: back over the tunnel, its
    /// sheet taken down. False when it's no longer pending here.
    func answerInboxPrompt(_ id: UUID, choice: Int) -> Bool {
        guard let p = inboxPrompts.first(where: { $0.id == id }), p.choices.indices.contains(choice) else { return false }
        let key = id.uuidString
        answeredPromptIDs.insert(id)
        inboxPrompts.removeAll { $0.id == id }
        // Shown already: never again from the same snapshot.
        promptedIDs.insert(key)
        if let open = openPrompts.removeValue(forKey: key) {
            open.window.endSheet(open.alert.window, returnCode: .abort)
        }
        postPromptAnswer(key, choice: choice)
        return true
    }

    private func applyPendingPrompts(_ prompts: [[String: Any]]) {
        inboxPrompts = inboxPromptsFrom(prompts)
        // Prune answered/expired ids so the set can't grow unbounded.
        let current = Set(prompts.compactMap { $0["id"] as? String })
        promptedIDs.formIntersection(current)
        // A prompt can be answered on another surface (another fat client, or
        // the host locally) while we're still showing it. When its id leaves
        // /state, take our sheet down so the user isn't left staring at a
        // stale one.
        for (id, open) in openPrompts where !current.contains(id) {
            openPrompts[id] = nil
            open.window.endSheet(open.alert.window, returnCode: .abort)
        }
        for p in prompts {
            guard let id = p["id"] as? String, !promptedIDs.contains(id) else { continue }
            // A sheet, never `runModal()`: this runs inside a main-queue block
            // (the /state stream's delivery), and a modal loop entered there
            // holds every other main-queue job — the stream, the control
            // socket, the UI's own updates — until the user clicks. No window
            // to hang it on yet: leave it for the next snapshot.
            guard let window = promptWindow() else { continue }
            promptedIDs.insert(id)
            let alert = NSAlert()
            alert.messageText = p["title"] as? String ?? "Bromure — \(host.name)"
            let message = p["message"] as? String ?? ""
            alert.informativeText = promptRetries.contains(id) ? Self.promptRetryNotice(host.name) + "\n\n" + message : message
            let buttons = (p["buttons"] as? [String]) ?? ["OK"]
            for b in buttons { alert.addButton(withTitle: b) }
            // Destructive-looking prompts shouldn't confirm on a stray Return.
            if buttons.first?.lowercased().contains("wipe") == true {
                alert.buttons.first?.keyEquivalent = ""
            }
            NSApp.activate(ignoringOtherApps: true)
            openPrompts[id] = (alert, window)
            // A window already showing a sheet queues this one behind it.
            alert.beginSheetModal(for: window) { [weak self] resp in
                guard let self else { return }
                self.openPrompts[id] = nil
                // Aborted because the prompt was answered on another surface:
                // it's already gone from /state, nothing to send back.
                guard resp != .abort else { return }
                // Answered here: out of the inbox now, not at the next snapshot.
                if let u = UUID(uuidString: id) {
                    self.answeredPromptIDs.insert(u)
                    self.inboxPrompts.removeAll { $0.id == u }
                }
                let choice = resp.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
                self.postPromptAnswer(id, choice: max(0, min(choice, buttons.count - 1)))
            }
        }
    }

    /// The window a remote prompt hangs from: this host's mirror window,
    /// else whatever window the user is looking at.
    private func promptWindow() -> NSWindow? {
        let visible = NSApp.windows.filter { $0.isVisible && !$0.isSheet }
        return visible.first { ($0 as? RemoteHostWindow)?.controller === self }
            ?? NSApp.keyWindow.flatMap { $0.isSheet ? $0.sheetParent : $0 }
            ?? NSApp.mainWindow
            ?? visible.first
    }

    /// Show an alert as a sheet on the mirror window. Callers here run inside
    /// main-queue blocks (the /state stream, the browser relay), where a
    /// `runModal()` would hold the stream and the control socket until the
    /// user clicks. No window at all: the modal is the only way left.
    func presentSheet(_ alert: NSAlert,
                      then done: ((NSApplication.ModalResponse) -> Void)? = nil) {
        guard let window = promptWindow() else {
            done?(alert.runModal()); return
        }
        alert.beginSheetModal(for: window) { done?($0) }
    }
#endif

    private func applyGrid(_ grid: [String: Any]) {
        // Skip briefly after a local grid edit so an in-flight (stale) poll
        // can't flap the layout back before our POST lands on the remote
        // (same pattern as fusionTouched).
        guard Date().timeIntervalSince(gridTouched) > 3 else { return }
        let cells = (grid["cells"] as? [[String: Any]]) ?? []
        let parsed: [GridCell] = cells.compactMap { c in
            guard let pidStr = c["profileID"] as? String, let pid = UUID(uuidString: pidStr),
                  let idx = c["windowIndex"] as? Int else { return nil }
            return GridCell(profileID: pid, windowIndex: idx, label: c["label"] as? String ?? "")
        }
        if gridStore.cells != parsed { gridStore.replaceAll(parsed) }
        gridStore.focusedCellID = grid["focusedCellID"] as? String
        gridStore.zoomedCellID = grid["zoomedCellID"] as? String
        // The server owns the flag; a reorder it sent must not read as our
        // own rearrangement (replaceAll would stand auto-fill down).
        if let auto = grid["autoFill"] as? Bool { gridStore.setAutoFill(auto) }
    }

    /// The automations section as last applied: the same again changes
    /// nothing, so it isn't decoded (each item re-encoded first) and pushed
    /// to the stores -- with every snapshot, several a second.
    private var lastAutomations: NSDictionary?

    private func applyAutomations(_ autos: [String: Any]) {
        let raw = autos as NSDictionary
        if let last = lastAutomations, last.isEqual(to: autos) { return }
        lastAutomations = raw
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        func decode<T: Decodable>(_ arr: [[String: Any]], _ type: T.Type) -> [T] {
            arr.compactMap { dict in
                guard let data = try? JSONSerialization.data(withJSONObject: dict) else { return nil }
                return try? dec.decode(T.self, from: data)
            }
        }
        let automations = decode((autos["automations"] as? [[String: Any]]) ?? [], ScheduledAutomation.self)
        let runs = decode((autos["runs"] as? [[String: Any]]) ?? [], AutomationRunRecord.self)
        let iso = ISO8601DateFormatter()
        let nextFires = ((autos["nextFires"] as? [String: String]) ?? [:])
            .compactMapValues { iso.date(from: $0) }
        automationStore.mirror(automations: automations, runs: runs, nextFires: nextFires,
                               timeZone: (autos["timeZone"] as? String).flatMap(TimeZone.init(identifier:)))
        #if os(macOS)
        // Absent on a server without repository watches: leave the mirror empty.
        if autos["watches"] != nil || autos["findings"] != nil {
            findingStore.mirror(
                watches: decode((autos["watches"] as? [[String: Any]]) ?? [], WatchedRepo.self),
                findings: decode((autos["findings"] as? [[String: Any]]) ?? [], RepoFinding.self))
        }
        #endif
    }

    private func applyKubeClusters(_ payload: [String: Any]) {
        let decoded = KubeClusterStore.decodeSnapshot(payload)
        kubeStore.mirror(clusters: decoded.clusters, status: decoded.status, registries: decoded.registries)
    }

    private let taskDecoder = SnapshotDecodeMemo<CodingTask>()
    private func applyTasks(_ payload: [String: Any]) {
        taskStore.mirror(tasks: taskDecoder.decode((payload["tasks"] as? [Any]) ?? []))
    }

    // MARK: Sessions (the sessions-first home, mirrored)

    /// The server's agent sessions, as it stores them. Buckets (Needs you /
    /// Working / Ready / Asleep / Ended) are computed here against the
    /// mirrored machines and tabs, exactly as the local sidebar does.
    let sessionStore = AgentSessionStore(mirror: true)
    /// The server sends sessions (a build with the sessions-first home); an
    /// older server doesn't, and the window keeps the classic layout.
    private(set) var supportsSessions = false

    /// The server is a Bromure Agent Host (agents in tmux on a plain Mac, no
    /// VMs): no browser pane to relay, no Switchboard, no machine controls.
    private(set) var isAgentHost = false
    /// Workspaces of the server that are attached plain Macs (a Bromure Agent
    /// Host attached to it): no VM, so no browser pane to relay.
    private(set) var agentHostWorkspaces: Set<UUID> = []
    /// Those whose Sidecar lets a window take its agents' browser calls.
    private(set) var browserMachines: Set<UUID> = []
#if os(macOS)
    /// Answers the agent host's agents' delegation MCP with this Mac's
    /// engine (DelegationRelayClient). Set by the app delegate.
    var makeDelegationServer: (@MainActor () -> DelegationMCPServer?)?
    private var delegationRelay: DelegationRelayClient?

    private func updateDelegationRelay() {
        if isAgentHost, connected, delegationRelay == nil, let make = makeDelegationServer {
            let host = self.host
            let relay = DelegationRelayClient(dial: { RemoteTransport.delegationMCPDial(host: host) },
                                              label: host.name, makeServer: make)
            delegationRelay = relay
            relay.start()
        }
    }
#endif

    private let sessionDecoder = SnapshotDecodeMemo<AgentSession>()
    private func applySessions(_ list: [Any]?) {
        guard let list else { supportsSessions = false; return }
        supportsSessions = true
        var mirrored = sessionDecoder.decode(list)
        // A rename just sent: keep showing it until the server says so too
        // (a few seconds at most) instead of the old title for a round trip.
        for (id, pending) in pendingTitles {
            guard let i = mirrored.firstIndex(where: { $0.id == id }) else { continue }
            if mirrored[i].title == pending.title || Date().timeIntervalSince(pending.at) > 5 {
                pendingTitles[id] = nil
            } else {
                mirrored[i].title = pending.title
                mirrored[i].userTitled = true
            }
        }
        // A read just sent: no unread mark flashing back for a round trip.
        for (id, pending) in pendingReads {
            guard let i = mirrored.firstIndex(where: { $0.id == id }) else { pendingReads[id] = nil; continue }
            if (mirrored[i].readReplies ?? 0) >= pending.seen || Date().timeIntervalSince(pending.at) > 10 {
                pendingReads[id] = nil
            } else {
                mirrored[i].readReplies = pending.seen
            }
        }
        sessionStore.applyMirror(mirrored)
        // A reply on a session on screen: read as it arrives.
        for id in watching() { markRead(id) }
    }

    /// Reads sent to the server and not yet in a snapshot: the reply count.
    private var pendingReads: [UUID: (seen: Int, at: Date)] = [:]

    /// The sessions the user is looking at now (the window is key, the app
    /// active; on iOS the screen marks its own).
    var watching: () -> [UUID] = { [] }

    /// Memory saver on the server: the workspaces this client has on screen,
    /// sent with every `/state` poll (`X-Bromure-Viewing`) so the server
    /// keeps exactly those up. The Mac window reports its own
    /// (`workspacesOnScreen`); views elsewhere register what they show
    /// (`ShowsWorkspaces`).
    @ObservationIgnored var viewingWorkspaces: () -> [Profile.ID] = { [] }
    @ObservationIgnored private var shownWorkspaces: [Profile.ID: Int] = [:]
    func beginShowing(_ id: Profile.ID) { shownWorkspaces[id, default: 0] += 1 }
    func endShowing(_ id: Profile.ID) {
        let n = (shownWorkspaces[id] ?? 1) - 1
        shownWorkspaces[id] = n > 0 ? n : nil
    }
    /// The header's value; nil when nothing of this server's is on screen.
    var viewingHeader: String? {
        let ids = Set(viewingWorkspaces()).union(shownWorkspaces.keys)
        return ids.isEmpty ? nil : ids.map(\.uuidString).sorted().joined(separator: ",")
    }

    /// The user saw a session's replies: the mark goes at once, here and —
    /// through the server — on every other client.
    func markRead(_ id: UUID) {
        guard let s = sessionStore.session(id), s.isUnread, let n = s.replies else { return }
        pendingReads[id] = (n, Date())
        var list = sessionStore.sessions
        if let i = list.firstIndex(where: { $0.id == id }) {
            list[i].readReplies = n
            sessionStore.applyMirror(list)
        }
        sessionCommand(id, "read", body: ["seen": n])
    }

    /// Renames sent to the server and not yet in a snapshot.
    private var pendingTitles: [UUID: (title: String, at: Date)] = [:]

    /// Rename a session: shown at once, then confirmed by the server.
    func renameSession(_ id: UUID, _ title: String) {
        let t = title.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return }
        pendingTitles[id] = (t, Date())
        var list = sessionStore.sessions
        if let i = list.firstIndex(where: { $0.id == id }) {
            list[i].title = t
            list[i].userTitled = true
            sessionStore.applyMirror(list)
        }
        sessionCommand(id, "rename", body: ["title": t])
    }

    /// The server's rooms of sessions. An older server sends none: no Rooms
    /// UI, and the sessions' own `roomID`s are then simply unused.
    let roomStore = AgentRoomStore(mirror: true)
    private(set) var supportsRooms = false

    /// The server's session-instructions presets. nil until a server that
    /// applies them answers (an older one: no instructions chip).
    @ObservationIgnored private(set) lazy var instructionStore = InstructionPresetStore { [weak self] list in
        self?.send("POST", "/instruction-presets", body: ["presets": InstructionPresetStore.wire(list)])
    }
    private(set) var supportsInstructions = false

    private func applyInstructionPresets(_ list: [[String: Any]]?) {
        guard let list else { supportsInstructions = false; return }
        supportsInstructions = true
        instructionStore.applyMirror(InstructionPresetStore.fromWire(list))
    }

    private func applyRooms(_ list: [[String: Any]]?) {
        guard let list else { supportsRooms = false; return }
        supportsRooms = true
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        roomStore.applyMirror(list.compactMap { dict -> AgentRoom? in
            guard let data = try? JSONSerialization.data(withJSONObject: dict) else { return nil }
            return try? dec.decode(AgentRoom.self, from: data)
        })
    }

    /// POST /agent-rooms/{action} or /agent-rooms/{id}/{action} (create,
    /// move, group; rename, color, layout, delete, switchboard). The
    /// server's answer (an `id` for create / group / switchboard), nil on
    /// failure. The mirror catches up with an immediate poll.
    @discardableResult
    func roomCommand(_ id: UUID?, _ action: String, body: [String: Any] = [:]) async -> [String: Any]? {
        let host = self.host
        let path = "/agent-rooms/" + (id.map { ControlClient.encodeSegment($0.uuidString) + "/" } ?? "") + action
        let resp = try? await Task.detached(priority: .userInitiated) {
            try RemoteTransport.client(for: host).request("POST", path, body: body)
        }.value
        pollOnce()
        guard let resp, resp.status == 200 else { return nil }
        return resp.json
    }

    /// Only when present: an older server sends none, and the mirror keeps
    /// what it has rather than reading that as "none".
    private let delegationDecoder = SnapshotDecodeMemo<Delegation>()
    private func applyDelegations(_ list: [Any]?) {
        guard let list else { return }
        let items = delegationDecoder.decode(list)
        let before = delegationStore.delegations
        delegationStore.applyMirror(items)
        if before != delegationStore.delegations { onDelegationsMirrored?(self) }
    }

    /// The delegations mirror just changed — the local delegation engine
    /// looks for what the remote holds for sessions of this Mac.
    var onDelegationsMirrored: ((RemoteHostController) -> Void)?

    /// The user's answer about a native machine and the server's fleet:
    /// POST /machines/approve {id, allow} or /machines/forget {id}.
    func fleetAction(_ id: UUID, _ action: FleetAction) {
        switch action {
        case .allow: send("POST", "/machines/approve", body: ["id": id.uuidString, "allow": true])
        case .block: send("POST", "/machines/approve", body: ["id": id.uuidString, "allow": false])
        case .unblock: send("POST", "/machines/forget", body: ["id": id.uuidString])
        }
    }

    /// How long a Start waits for the server's answer. An attached machine's
    /// start runs up to 60 s on the server, and a repeated Send waits there
    /// for the first one (`SessionStartCoalescer.pendingWait`, 75 s) before
    /// running its own: with the 12 s default the client gave up while the
    /// session was still being made, and the user's next click raced it.
    nonisolated static let sessionStartTimeout = 150

    /// Why the last Start made no session — the server's own words (a
    /// Sidecar's "Claude Code isn't installed on this Mac", say), or that it
    /// didn't answer; nil after one that worked. The new-session screen
    /// says it: a refused Start used to look like a dead button.
    private(set) var lastStartError: String?

    /// The words for a Start that made no session.
    nonisolated static func startFailure(status: Int?, json: [String: Any]) -> String {
        if let why = json["error"] as? String, !why.isEmpty { return why }
        guard let status else {
            return NSLocalizedString("The server didn't answer. Check the connection and try again.",
                                     comment: "session start failure")
        }
        return String(format: NSLocalizedString("The server answered HTTP %d.", comment: "session start failure"), status)
    }

    /// The start's files are over what the server reads in one request.
    nonisolated static var startTooLarge: String {
        NSLocalizedString("The files are too large to send with the start: the server takes 16 MB at most. Attach fewer or smaller files.", comment: "session start failure")
    }

    /// POST /sessions/start — the new session's id once the server has it;
    /// nil with `lastStartError` saying why.
    func startSession(profileID: Profile.ID, tool: Profile.Tool, cwd: String,
                      cloneURL: String?, message: String?,
                      attachments: [DroppedFile] = [], room: UUID? = nil,
                      instructions: String? = nil) async -> UUID? {
        let host = self.host
        var message = message, attachments = attachments
        do {
            if let copied = try await copiedAhead(attachments, message: message, into: profileID) {
                message = ([message ?? ""] + copied).filter { !$0.isEmpty }.joined(separator: " ")
                attachments = []
            }
        } catch {
            lastStartError = error.localizedDescription
            return nil
        }
        var body: [String: Any] = ["profile": profileID.uuidString, "tool": tool.rawValue, "cwd": cwd]
        if let instructions, !instructions.isEmpty { body["instructions"] = instructions }
        if let room { body["room"] = room.uuidString }
        if let cloneURL, !cloneURL.isEmpty { body["cloneURL"] = cloneURL }
        if let message, !message.isEmpty { body["message"] = message }
        // Dropped files travel with the request; the server stages them in
        // the machine once it's up, exactly like a local drop.
        // A folder is packed here and unpacked on the server.
        // Budgeted before each is encoded: over the host's request cap the
        // start would be refused anyway (cut body), so it fails here, without
        // holding the base64 of a huge drop first. The cap itself, not a
        // margin under it: the request as sent is checked below.
        var wire: [[String: Any]] = []
        var budget = ResumeDelivery.encodedBudget(message: message)
        for a in attachments {
            do {
                let w = try await DroppedFile.wireChecked([a], maxEncoded: budget)
                budget -= w.reduce(0) { $0 + (($1["data"] as? String)?.utf8.count ?? 0) }
                wire += w
            } catch DroppedFile.WireError.tooLarge {
                // Refused here, before the server: the alert says why (it
                // showed nothing, or the last attempt's server error).
                lastStartError = Self.startTooLarge
                return nil
            } catch {}   // a folder that won't pack: skipped
        }
        if !wire.isEmpty { body["attachments"] = wire }
        guard ResumeDelivery.fitsHost(body) else { lastStartError = Self.startTooLarge; return nil }
        // Starting a session here IS using this console: stamp the start with
        // the presence header (any route parses it) so the server routes the
        // new agent's browser to this client from its very first MCP
        // connection, not only after the next (up to 5 s) heartbeat poll.
        ConsolePresence.shared.noteMirror()
        let idle = String(ConsolePresence.shared.idleMillis())
        let token = beginOutgoing()
        defer { endOutgoing(token) }
        let resp = try? await Task.detached(priority: .userInitiated) {
            try RemoteTransport.client(for: host).request(
                "POST", "/agent-sessions/start", body: body,
                recvTimeoutSeconds: Self.sessionStartTimeout,
                extraHeaders: [("X-Bromure-Console-Idle-Ms", idle)])
        }.value
        pollOnce()
        guard let resp, resp.status == 200, let id = (resp.json["id"] as? String).flatMap(UUID.init(uuidString:)) else {
            lastStartError = Self.startFailure(status: resp?.status, json: resp?.json ?? [:])
            return nil
        }
        lastStartError = nil
        return id
    }

    /// POST /sessions/{id}/{resume|close|rename|forget|archive|unarchive|delete}.
    func sessionCommand(_ id: UUID, _ action: String, body: [String: Any]? = nil) {
        send("POST", "/agent-sessions/\(ControlClient.encodeSegment(id.uuidString))/\(action)", body: body)
    }

    /// Files too big to travel in a start's or a resume's own request (the
    /// server takes 16 MB), copied into the machine before it: their guest
    /// paths, for the message. nil: they fit. A workspace that's
    /// off is started for it.
    private func copiedAhead(_ files: [DroppedFile], message: String?, into id: Profile.ID) async throws -> [String]? {
        guard FolderUpload.goAhead(files, message: message) else { return nil }
        let token = beginOutgoing()
        defer { endOutgoing(token) }
        do {
            return try await FolderUpload.landAhead(files) {
                try await self.guestFileOp(id, op: $0, timeout: FolderUpload.seconds(for: $0))
            }
        } catch GuestExecError.commandFailed(_, let said) where said.hasPrefix("VM not running") {
            // Off, on a server that doesn't start it for a copy (an older
            // one): a folder may still fit the request, packed (which says
            // so when it doesn't).
            guard FolderUpload.goAhead(files.filter { $0.folder == nil }, message: message) else { return nil }
            throw BigFilesNeedMachine()
        }
    }
    struct BigFilesNeedMachine: LocalizedError {
        var errorDescription: String? {
            NSLocalizedString("These files are too big to send while the workspace is off. Start the workspace, then try again.",
                              comment: "session start failure")
        }
    }

    /// POST /agent-sessions/{id}/resume with the composer's files, followed
    /// to the host's answer: a sleeping session's composer here takes files
    /// (pasted, dropped, or brought from its live chat when it paused), and
    /// the text-only `sessionCommand` resume dropped them without a word.
    func resumeSession(_ id: UUID, message: String, files: [DroppedFile]) async -> ResumeDelivery {
        var message = message, files = files
        if let profileID = sessionStore.session(id)?.profileID {
            do {
                if let copied = try await copiedAhead(files, message: message, into: profileID) {
                    message = ([message] + copied).filter { !$0.isEmpty }.joined(separator: " ")
                    files = []
                }
            } catch { return .failed }
        }
        guard let body = await ResumeDelivery.body(message: message, files: files) else { return .failed }
        let host = self.host
        let path = "/agent-sessions/\(ControlClient.encodeSegment(id.uuidString))/resume"
        let token = beginOutgoing()
        defer { endOutgoing(token); pollOnce() }
        let reply = try? await Task.detached(priority: .userInitiated) { () -> SendReply in
            let r = try RemoteTransport.client(for: host).request(
                "POST", path, body: body.json, recvTimeoutSeconds: Self.sessionStartTimeout)
            return SendReply(status: r.status, json: r.json)
        }.value
        return ResumeDelivery.from(status: reply?.status, json: reply?.json ?? [:], files: body.files)
    }

    /// Where a message sent to a session ended up.
    enum SessionSendResult: Equatable {
        /// In: typed, queued for a busy prompt, resumed (an older host's
        /// plain "ok" too, which only answered once it had sent it).
        case delivered(String)
        /// It didn't go in, and why: the message is still the user's.
        case failed(String)
        /// The host couldn't say (unreachable, still going, forgot it): not
        /// delivered as far as anyone knows, and maybe not failed either.
        case unknown(String)
    }

    /// POST /agent-sessions/{id}/send, followed to its outcome. Not
    /// `sessionCommand`, which drops the reply: a send the host answers
    /// "pending" (a slow inbox write) can still fail, and a composer that
    /// took the 200 for delivered had cleared its draft for a message that
    /// never went in (Finding: "Pending session sends are discarded before
    /// their final outcome is checked").
    func sendToSession(_ id: UUID, text: String) async -> SessionSendResult {
        let host = self.host
        let token = beginOutgoing()
        defer { endOutgoing(token); pollOnce() }
        let base = "/agent-sessions/\(ControlClient.encodeSegment(id.uuidString))/"
        return await Self.followSessionSend(text: text, request: { action, body, within in
            // No longer than the time left: the client's receive timeout is
            // per read (and adapts to the link), and the dial comes on top.
            // Past it the request runs on, unwaited.
            let reply = await Self.racing(within) { () -> SendReply? in
                let r = try? RemoteTransport.client(for: host).request(
                    "POST", base + action, body: body,
                    recvTimeoutSeconds: max(1, min(12, Int(within.rounded(.up)))))
                return r.map { SendReply(status: $0.status, json: $0.json) }
            }
            return reply.map { ($0.status, $0.json) }
        }, wait: { seconds in
            try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
        }, now: { ProcessInfo.processInfo.systemUptime })
    }

    /// A reply crossing from the request's task (its JSON is plain values).
    private struct SendReply: @unchecked Sendable { let status: Int; let json: [String: Any] }

    /// `work`'s result if it ends within `seconds`, else nil -- the work runs
    /// on, its result dropped. A race: a task group would wait for it.
    nonisolated static func racing<T: Sendable>(_ seconds: TimeInterval,
                                                _ work: @escaping @Sendable () async -> T?) async -> T? {
        guard seconds > 0 else { return nil }
        return await withCheckedContinuation { (cont: CheckedContinuation<T?, Never>) in
            let once = SendRaceOnce()
            Task.detached(priority: .userInitiated) {
                let v = await work()
                if once.take() { cont.resume(returning: v) }
            }
            Task.detached {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                if once.take() { cont.resume(returning: nil) }
            }
        }
    }

    /// `send`, then -- answered "pending" -- `send-status` every `interval`
    /// until it says how it ended, or `deadline` passes. Pending is never
    /// taken for delivered.
    ///
    /// The deadline is wall-clock, on `now` (monotonic), from the first
    /// status check: each wait and each request gets only the time left
    /// (`request`'s third argument). It used to count only the waits, so a
    /// host that took the send and then let every status check run out its
    /// 12 s kept the composer "sending" for some 14 minutes (Finding
    /// CWE-400, "Session send follow-up can block the composer far past its
    /// 120-second deadline").
    nonisolated static func followSessionSend(
        text: String,
        request: (_ action: String, _ body: [String: Any], _ within: TimeInterval) async -> (status: Int, json: [String: Any])?,
        wait: (TimeInterval) async -> Void,
        now: () -> TimeInterval,
        deadline: TimeInterval = 120, interval: TimeInterval = 2, sendBudget: TimeInterval = 30
    ) async -> SessionSendResult {
        guard let first = await request("send", ["text": text], sendBudget) else {
            return .unknown(NSLocalizedString("Couldn't reach the host: the message may not have been sent.", comment: "session send"))
        }
        if let ended = sendOutcome(first, statusCheck: false) { return ended }
        guard let op = first.json["op"] as? String else {
            return .unknown(NSLocalizedString("The host didn't say whether the message went in.", comment: "session send"))
        }
        let end = now() + deadline
        while true {
            let left = end - now()
            guard left > interval else { break }   // no time for a wait and a check
            await wait(interval)
            // Unanswered (or not in time): a blip on the link -- ask again.
            guard let r = await request("send-status", ["op": op], end - now()) else { continue }
            if let ended = sendOutcome(r, statusCheck: true) { return ended }
        }
        return .unknown(NSLocalizedString("The message is still being delivered: check the session before sending it again.", comment: "session send"))
    }

    /// A send's (or `send-status`'s) reply as an outcome; nil while pending.
    nonisolated static func sendOutcome(_ r: (status: Int, json: [String: Any]), statusCheck: Bool) -> SessionSendResult? {
        if let why = r.json["error"] as? String {
            // The host forgot it (restarted, or 200 sends since): no word either way.
            if statusCheck, why == "unknown send" {
                return .unknown(NSLocalizedString("The host lost track of the message: check the session before sending it again.", comment: "session send"))
            }
            return .failed(why)
        }
        switch r.json["delivery"] as? String {
        case "pending"?: return nil
        case let d? where ["typed", "queued", "resumed"].contains(d): return .delivered(d)
        case nil where r.status == 200 && r.json["ok"] as? Bool == true: return .delivered("sent")
        default:
            return r.status == 200 || r.status == 202
                ? .unknown(NSLocalizedString("The host didn't say whether the message went in.", comment: "session send"))
                : .failed(String(format: NSLocalizedString("The host answered %d.", comment: "session send"), r.status))
        }
    }

    /// A session action whose reply matters (a machine's sign-in state).
    func sessionRequest(_ id: UUID, _ action: String, body: [String: Any]? = nil) async -> (status: Int, json: [String: Any])? {
        let host = self.host
        let path = "/agent-sessions/\(ControlClient.encodeSegment(id.uuidString))/\(action)"
        let resp = try? await Task.detached(priority: .userInitiated) {
            try RemoteTransport.client(for: host).request("POST", path, body: body ?? [:])
        }.value
        return resp.map { ($0.status, $0.json) }
    }

    /// POST /agent-sessions/{id}/teleport (Teleport.swift). A block of a
    /// repository goes over the bulk lane, with the time it takes.
    func teleport(_ id: UUID, _ body: [String: Any]) async -> [String: Any]? {
        guard ["block", "put"].contains(body["op"] as? String) else {
            return await sessionRequest(id, "teleport", body: body)?.json
        }
        let host = self.host
        let path = "/agent-sessions/\(ControlClient.encodeSegment(id.uuidString))/teleport"
        return try? await Task.detached(priority: .userInitiated) {
            try RemoteTransport.bulkClient(for: host).request("POST", path, body: body, recvTimeoutSeconds: 90)
        }.value.json
    }

    /// Whether `s` can be teleported from here. A plain machine's needs a
    /// host that takes one.
    func teleports(_ s: AgentSession) -> Bool {
        hostTeleports && !s.isArchived && !s.isSwitchboard
            && (hostTeleportsAcross || hostOffer.machines[s.profileID] == nil)
    }

    /// POST /agent-sessions/{id}/worktree — a new session in a git worktree
    /// off that session's folder. The new session's id, or nil.
    func startWorktreeSession(from id: UUID, name: String, tool: Profile.Tool,
                              message: String?, initGit: Bool = false, base: String? = nil) async -> UUID? {
        let host = self.host
        var body: [String: Any] = ["name": name, "tool": tool.rawValue, "initGit": initGit]
        if let base { body["base"] = base }
        if let message, !message.isEmpty { body["message"] = message }
        let path = "/agent-sessions/\(ControlClient.encodeSegment(id.uuidString))/worktree"
        let resp = try? await Task.detached(priority: .userInitiated) {
            try RemoteTransport.client(for: host).request("POST", path, body: body)
        }.value
        pollOnce()
        guard let resp, resp.status == 200, let idStr = resp.json["id"] as? String else { return nil }
        return UUID(uuidString: idStr)
    }

    /// POST /agent-sessions/worktree-open — a left-behind branch picked up
    /// in a new session on the server. Its id, or nil.
    func openWorktreeSession(profileID: UUID, entry e: WorktreeEntry, tool: Profile.Tool) async -> UUID? {
        let host = self.host
        let body: [String: Any] = ["profile": profileID.uuidString, "dir": e.dir, "branch": e.branch,
                                   "parent": e.parent, "root": e.root, "display": e.display, "tool": tool.rawValue]
        let resp = try? await Task.detached(priority: .userInitiated) {
            try RemoteTransport.client(for: host).request("POST", "/agent-sessions/worktree-open", body: body)
        }.value
        pollOnce()
        guard let resp, resp.status == 200, let idStr = resp.json["id"] as? String else { return nil }
        return UUID(uuidString: idStr)
    }

    /// POST /agent-sessions/worktree-discard — checkout + branch (+ session).
    func discardWorktree(profileID: UUID, entry e: WorktreeEntry, session: UUID?) {
        var body: [String: Any] = ["profile": profileID.uuidString, "root": e.root, "branch": e.branch]
        if let session { body["session"] = session.uuidString }
        send("POST", "/agent-sessions/worktree-discard", body: body)
    }

    /// Any control call, its reply (the delegation engine's hostControl).
    func controlRequest(_ method: String, _ path: String, _ body: [String: Any]?) async -> (status: Int, json: [String: Any])? {
        let host = self.host
        let resp = try? await Task.detached(priority: .userInitiated) {
            try RemoteTransport.client(for: host).request(method, path, body: body, recvTimeoutSeconds: 60)
        }.value
        pollOnce()
        return resp.map { ($0.status, $0.json) }
    }

    /// POST /agent-sessions/git-state — what the session's folder is,
    /// git-wise. nil when the machine can't be asked.
    func sessionGitState(_ id: UUID) async -> GitFolderState? {
        let host = self.host
        let resp = try? await Task.detached(priority: .userInitiated) {
            try RemoteTransport.client(for: host).request("POST", "/agent-sessions/git-state",
                                                          body: ["id": id.uuidString])
        }.value
        guard let resp, resp.status == 200 else { return nil }
        return GitFolderState(json: resp.json)
    }

    /// POST /agent-sessions/switchboard — the server's Switchboard, started or
    /// woken as need be. nil when the server can't (no workspace) or
    /// predates the verb.
    func openSwitchboard() async -> UUID? {
        let host = self.host
        let resp = try? await Task.detached(priority: .userInitiated) {
            try RemoteTransport.client(for: host).request("POST", "/agent-sessions/switchboard", body: [:])
        }.value
        pollOnce()
        guard let resp, resp.status == 200, let idStr = resp.json["id"] as? String else { return nil }
        return UUID(uuidString: idStr)
    }

    /// POST /agent-sessions/folders — the subfolders of a folder on a
    /// workspace, for the new-session browser. nil when the machine can't
    /// be read right now, or the server predates the verb.
    func listSessionFolders(profileID: Profile.ID, path: String) async -> [String]? {
        let host = self.host
        let body: [String: Any] = ["profile": profileID.uuidString, "path": path]
        let resp = try? await Task.detached(priority: .userInitiated) {
            try RemoteTransport.client(for: host).request("POST", "/agent-sessions/folders", body: body)
        }.value
        guard let resp, resp.status == 200 else { return nil }
        return resp.json["folders"] as? [String]
    }

    /// GET /sessions/{id}/transcript — the server's copy (live when it can).
    func fetchSessionTranscript(_ id: UUID) async -> Data? {
        switch await syncTranscript(id, page: nil) {
        case .copy(let c): return c.data
        case .none: return nil
        case .unsupported: break
        }
        let host = self.host
        let path = "/agent-sessions/\(ControlClient.encodeSegment(id.uuidString))/transcript"
        // The server may read the live file in a guest that is still waking
        // (its own exec bound is 20 s) and ships the whole conversation:
        // well past the 12 s default a control call gets.
        // Decoded there too: tens of MB of base64 in a bridged string (read
        // a character at a time) held the main thread for seconds.
        let decoded = await Task.detached(priority: .userInitiated) { () -> Data? in
            guard let resp = try? RemoteTransport.bulkClient(for: host).request("GET", path, recvTimeoutSeconds: 60),
                  resp.status == 200,
                  let b64 = resp.json["transcript"] as? String, !b64.isEmpty else { return nil }
            return Data(base64Encoded: b64)
        }.value
        guard let data = decoded else { return nil }
        rememberTranscript(id, data)
        return data
    }

    /// GET /sessions/{id}/transcript-tail — the last page of the server's
    /// copy (whole lines), shown while `fetchSessionTranscript` downloads
    /// the whole conversation: tens of MB over a slow link, and nothing on
    /// screen until then. nil from a server without the route.
    /// Kept only when it is the whole conversation (then no full read is
    /// needed): a copy is the whole conversation.
    func fetchSessionTranscriptTail(_ id: UUID, background: Bool = false) async -> (data: Data, whole: Bool)? {
        switch await syncTranscript(id, page: SessionTranscriptCache.tailBytes, background: background) {
        case .copy(let c): return (c.data, c.isWhole)
        case .none: return nil
        case .unsupported: break
        }
        let host = self.host
        let path = "/agent-sessions/\(ControlClient.encodeSegment(id.uuidString))/transcript-tail"
        let r = await Task.detached(priority: .userInitiated) { () -> (data: Data, whole: Bool)? in
            guard let resp = try? RemoteTransport.bulkClient(for: host).request("GET", path, recvTimeoutSeconds: 60),
                  resp.status == 200,
                  let b64 = resp.json["transcript"] as? String, !b64.isEmpty,
                  let data = Data(base64Encoded: b64) else { return nil }
            let size = (resp.json["size"] as? NSNumber)?.intValue ?? Int.max
            return (data, data.count >= size)
        }.value
        // All of it: kept, as `fetchSessionTranscript` would have.
        if let r, r.whole { rememberTranscript(id, r.data) }
        return r
    }

    /// The conversations downloaded from the server: what a resuming
    /// session's launch page and a just-bound chat show before their own read
    /// comes back over the tunnel, and what the next read adds to.
    @ObservationIgnored private var transcriptCopies = TranscriptCopies()
    /// The whole conversation, when it's held.
    func cachedTranscript(_ id: UUID) -> Data? { transcriptCopies[id].flatMap { $0.isWhole ? $0.data : nil } }
    private func rememberTranscript(_ id: UUID, _ data: Data) {
        transcriptCopies.put(id, TranscriptSync.Copy(start: 0, data: data))
    }

    private enum SyncedTranscript { case copy(TranscriptSync.Copy), none, unsupported }
    /// The server has no transcript-sync route (an older one): learned from
    /// its answer, forgotten on reconnect.
    @ObservationIgnored var serverLacksTranscriptSync = false
    @ObservationIgnored private var transcriptSyncs: [UUID: Task<Void, Never>] = [:]

    /// The conversation brought up to date: only what this client hasn't got
    /// is sent. `page`: its last part will do when none of it is held.
    private func syncTranscript(_ id: UUID, page: Int?, background: Bool = false) async -> SyncedTranscript {
        guard !serverLacksTranscriptSync else { return .unsupported }
        if background { guard (try? await bulkPriority.waitForQuiet()) != nil else { return .none } }
        // One read of a conversation at a time: the next starts from it.
        while let running = transcriptSyncs[id] { await running.value }
        let (done, finish) = AsyncStream<Void>.makeStream()
        transcriptSyncs[id] = Task { for await _ in done {} }
        defer { transcriptSyncs[id] = nil; finish.finish() }
        let host = self.host
        let path = "/agent-sessions/\(ControlClient.encodeSegment(id.uuidString))/transcript-sync"
        var have = transcriptCopies[id]
        // The whole one is asked for: a held last page doesn't help.
        if page == nil, have?.isWhole == false { have = nil }
        let held = have
        enum Answer: Sendable { case copy(TranscriptSync.Copy), none, unsupported }
        let r = await Task.detached(priority: background ? .utility : .userInitiated) { () -> Answer in
            guard let resp = try? RemoteTransport.bulkClient(for: host)
                .request("POST", path, body: TranscriptSync.request(have: held, page: page, background: background),
                         recvTimeoutSeconds: 60) else { return .none }
            guard resp.json["transcriptSync"] as? Bool == true else {
                return resp.status == 0 || resp.status >= 500 ? .none : .unsupported
            }
            guard resp.status == 200, let c = TranscriptSync.apply(resp.json, to: held, inflate: {
                try? ($0 as NSData).decompressed(using: .zlib) as Data
            }) else { return .none }
            return .copy(c)
        }.value
        switch r {
        case .copy(let c):
            guard !c.data.isEmpty else { return .none }
            transcriptCopies.put(id, c)
            return .copy(c)
        case .none: return .none
        case .unsupported:
            serverLacksTranscriptSync = true
            return .unsupported
        }
    }

    // MARK: Actions (client → remote), routed over the tunnel

    /// This client's public key, to authorize on the remote's `authorized_keys`.
    var clientPublicKey: String? { RemoteTransport.clientPublicKey() }
    /// True once a snapshot has been applied at least once (distinguishes the
    /// first "Connecting…" from a genuine "no workspaces on the remote").
    var hasSnapshot: Bool { revision > 0 }

    func profile(for id: Profile.ID) -> Profile? { profilesByID[id] }

    /// The document the settings window saves to the host: what the user
    /// changed, nothing else.
    ///
    /// - A field changed is sent.
    /// - A field cleared (the window opened with it, the edit no longer has
    ///   it: the Profile encoder leaves a default out, `agentReach` nil is
    ///   "Every workspace", `browserPersistent` only says true) is sent as an
    ///   explicit null, which the host takes as "clear", as the CLI's
    ///   `workspaces edit` does (`ProfileDocument.editedDocument`).
    /// - A field as it opened stays out, and the host keeps what it has now,
    ///   which may be newer: another window or the CLI may have changed it
    ///   since. Sending the whole window back undid those, a restriction of
    ///   the workspace's reach included (CWE-367).
    ///
    /// Without the baseline: reach is never widened (no null for it), and an
    /// empty kube list is sent explicitly, as before (the host treats an
    /// explicit array as the whole set). Notes and the Squelch switch follow
    /// `dropUnedited`.
    static func settingsDocument(edited: Profile, opened: Profile?) -> [String: Any]? {
        guard var doc = ACAppDelegate.codableToDict(edited) else { return nil }
        if let opened, let was = ACAppDelegate.codableToDict(opened) {
            // `ProfileDocument.editedDocument`, which the iOS app doesn't build.
            for key in was.keys where doc[key] == nil { doc[key] = NSNull() }
            for key in Array(doc.keys) {
                guard let now = doc[key], !(now is NSNull), let old = was[key] else { continue }
                if (old as AnyObject).isEqual(now) { doc.removeValue(forKey: key) }
            }
            // The last kube context removed: an explicit empty list (a null
            // would leave the host's contexts as they are).
            if edited.kubeconfigs.isEmpty, !opened.kubeconfigs.isEmpty { doc["kubeconfigs"] = [[String: Any]]() }
            dropUnedited(&doc, edited: edited, opened: opened)
        } else if edited.kubeconfigs.isEmpty {
            doc["kubeconfigs"] = [[String: Any]]()
        }
        return doc
    }

    /// A settings document without what the editor left as it opened it and
    /// the app saves meanwhile (the dashboard's notes, the sidebar's Squelch
    /// switch): the host's merge keeps a key left out (Finding CWE-362,
    /// "Saving workspace settings overwrites notes edited on the VM
    /// dashboard"). An edited Squelch policy goes whole: its encoder omits
    /// the default one, which would read as "unchanged".
    static func dropUnedited(_ doc: inout [String: Any], edited: Profile, opened: Profile) {
        if edited.comments == opened.comments { doc.removeValue(forKey: "comments") }
        if edited.squelch == opened.squelch {
            doc.removeValue(forKey: "squelch")
        } else if let sq = ACAppDelegate.codableToDict(edited.squelch) {
            doc["squelch"] = sq
        }
    }

    /// The host deleted this workspace (DELETE /profiles answered 200): its
    /// row goes now, not at the next snapshot.
    func workspaceDeleted(_ id: Profile.ID) {
        profilesByID[id] = nil
        specs[id] = nil
        credentialsByID[id] = nil
        listModel.profileRows.removeAll { $0.id == id }
    }

    /// Which credentials a workspace holds on the host (the mirrored profile
    /// carries none). nil: an older host that doesn't say.
    struct WorkspaceCredentials: Equatable {
        var github: Bool
        var linear: Bool
        var askBeforeUseLabels: [String]
        /// The agents the host can run there — its Models settings and
        /// sign-ins included. nil: an older host; the profile's own list.
        var readyTools: [Profile.ToolSpec]? = nil
    }
    private(set) var credentialsByID: [Profile.ID: WorkspaceCredentials] = [:]
    /// The firewall editor's live commits, sent in the order made.
    private let firewallQueue = DispatchQueue(label: "io.bromure.fatclient.firewall")
    func credentials(for id: Profile.ID) -> WorkspaceCredentials? { credentialsByID[id] }
    /// Mirrored profiles in source-list order (the automation editor's
    /// workspace picker + default owner rely on a stable order).
    /// The host can check finished tasks (an older one has no such thing).
    var sizesTasks: Bool { profilesByID.values.contains { $0.taskModels != nil } }

    func setTaskBudget(_ id: UUID, _ dollars: Double?, _ size: TaskSize?) {
        var body: [String: Any] = [:]
        if let dollars { body["dollars"] = dollars }
        if let size { body["size"] = size.rawValue }
        taskCommand(id, "budget", body: body)
    }

    func setTaskSize(_ id: UUID, _ size: TaskSize?, model: String? = nil, sendBack: Bool) {
        var body: [String: Any] = ["sendBack": sendBack]
        if let model { body["model"] = model }
        if let size { body["size"] = size.rawValue }
        taskCommand(id, "size", body: body)
    }

    var checksTasks: Bool { profilesByID.values.contains { $0.taskCheck != nil } }
    var profiles: [Profile] { listModel.profileRows.compactMap { profilesByID[$0.id] } }
    func tabsModel(for id: Profile.ID) -> TabsModel? { tabsModels[id] }
    func runState(for id: Profile.ID) -> SessionListModel.RunState {
        listModel.profileRows.first { $0.id == id }?.state ?? .off
    }

    private func seg(_ id: Profile.ID) -> String { ControlClient.encodeSegment(id.uuidString) }

    /// Gone from the mirror (deleted here or on the host) once a snapshot
    /// is in: its stage, pop-out and settings must go, and nothing may act
    /// on it — a missing row otherwise reads as `.off`, with a Start button.
    func isGone(_ id: Profile.ID) -> Bool { hasSnapshot && profilesByID[id] == nil }

    /// Nothing for a workspace the mirror no longer has: an older host
    /// minted a NEW workspace for an unknown id (named with it) and booted it.
    @discardableResult
    func startWorkspace(_ id: Profile.ID) -> Bool {
        guard profilesByID[id] != nil else { return false }
        send("POST", "/vms", body: ["profile": id.uuidString, "detach": true])
        return true
    }
    func shutdownWorkspace(_ id: Profile.ID) {
        send("DELETE", "/vms/\(seg(id))", body: ["action": "shutdown"])
    }
    func suspendWorkspace(_ id: Profile.ID) {
        send("DELETE", "/vms/\(seg(id))", body: ["action": "suspend"])
    }
    func restartWorkspace(_ id: Profile.ID) {
        send("POST", "/vms/\(seg(id))/reboot", body: ["mode": "soft"])
    }
    func hardRebootWorkspace(_ id: Profile.ID) {
        send("POST", "/vms/\(seg(id))/reboot", body: ["mode": "hard"])
    }
    func selectTab(_ id: Profile.ID, index: Int) {
        // Optimistic local echo; the roster confirms.
        if let m = tabsModels[id], let pos = m.tabs.firstIndex(where: { $0.index == index }) {
            m.activeIndex = pos
        }
        send("POST", "/sessions/\(seg(id))/tab", body: ["action": "select", "index": index])
    }
    func newTab(_ id: Profile.ID) {
        // No optimistic echo here: predicting the new window index and mounting a
        // surface for it made the terminal attach BEFORE the guest created the
        // tmux window ("can't find window N" for ~10s until it caught up). The
        // push model reflects the real new tab in ≤0.5s (or ~1 poll without push),
        // by which point the window exists, so the attach is clean.
        send("POST", "/sessions/\(seg(id))/tab", body: ["action": "new"])
    }
    func closeTab(_ id: Profile.ID, index: Int) {
        dropTabLocally(id, index: index)   // optimistic: chip goes now, not next poll
        send("POST", "/sessions/\(seg(id))/tab", body: ["action": "close", "index": index])
    }

    /// Drop a tab from the mirror immediately — a Close tap, or a terminal whose
    /// guest shell exited cleanly (ctrl-D). The window index is remembered in
    /// `pendingTabDrops` and filtered from incoming snapshots (see
    /// `applyWorkspaces`) until the server confirms it gone, so an in-flight
    /// stale poll can't flash the chip back. Kicks an immediate poll to confirm.
    func dropTabLocally(_ id: Profile.ID, index: Int) {
        pendingTabDrops[id, default: [:]][index] = Date()
        if let m = tabsModels[id], let pos = m.tabs.firstIndex(where: { $0.index == index }) {
            m.tabs.remove(at: pos)
            if m.activeIndex >= m.tabs.count { m.activeIndex = max(0, m.tabs.count - 1) }
        }
        foregroundKick()
    }
    /// A guest worktree command on the server (the Machines list's tab menu:
    /// create, merge, pr, resolve…) — same args as the host's own dialogs.
    func worktreeCommand(_ id: Profile.ID, _ action: String, args: [String]) {
        send("POST", "/sessions/\(seg(id))/worktree", body: ["action": action, "args": args])
    }

    /// Worktree actions fully derivable from the mirrored tab (remove /
    /// attach-terminal); the window's own dialogs drive the others through
    /// `worktreeCommand`.
    func worktree(_ id: Profile.ID, index: Int, action: TabAction) {
        guard let m = tabsModels[id], let tab = m.tabs.first(where: { $0.index == index }) else { return }
        let root = tab.rootRepo ?? tab.repoRoot ?? ""
        let branch = tab.worktreeBranch ?? ""
        let a: String
        switch action {
        case .removeWorktree: a = "remove"
        case .attachTerminal: a = "terminal"
        default: return
        }
        guard !root.isEmpty, !branch.isEmpty else { return }
        send("POST", "/sessions/\(seg(id))/worktree", body: ["action": a, "args": [root, branch]])
    }

    // Grid edits (last-writer-wins whole-layout replacement).
    func pushGridLayout() {
        gridTouched = Date()
        let cells: [[String: Any]] = gridStore.cells.map {
            ["profileID": $0.profileID.uuidString, "windowIndex": $0.windowIndex, "label": $0.label]
        }
        var body: [String: Any] = ["cells": cells, "autoFill": gridStore.autoFill]
        if let f = gridStore.focusedCellID { body["focusedCellID"] = f }
        if let z = gridStore.zoomedCellID { body["zoomedCellID"] = z }
        send("POST", "/grid-layout", body: body, then: false)
    }

#if os(macOS)
    // MARK: System-wide tunnel (one-click, no sudo)

    /// Toggle the per-host tunnel opt-in. Enabling runs the whole guided flow
    /// (register the SMAppService daemon → walk the user through macOS's one
    /// approval toggle → start automatically); disabling stops the tunnel and
    /// unregisters the root daemon once no host wants the feature.
    func setTunnelEnabled(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: tunnelDefaultsKey)
        if on {
            startTunnelIfNeeded(interactive: true)
        } else {
            approvalPollTimer?.invalidate(); approvalPollTimer = nil
            tunnel?.stop(); tunnel = nil
            tunnelState = "off"
            let anyEnabled = UserDefaults.standard.dictionaryRepresentation().contains {
                $0.key.hasPrefix("fatclient.tunnel.") && ($0.value as? Bool) == true
            }
            if !anyEnabled { FatClientTunnelInstaller.unregister() }
        }
    }

    /// Start the tunnel when opted in, guiding through daemon install/approval
    /// as needed. Interactive = user-initiated (may present an alert); the
    /// non-interactive path (poll/apply) stays silent.
    func startTunnelIfNeeded(interactive: Bool = false) {
        guard tunnelEnabled, tunnel == nil else { return }
        guard let cidr = vmnetSubnet else {
            // The remote reports its subnet only once a workspace VM has
            // booted its vmnet interface — until then there is nothing to
            // route. The opt-in stays set and apply() retries on every
            // /state, so the tunnel connects by itself the moment a subnet
            // appears. Say so instead of silently doing nothing (this exact
            // path used to be an invisible dead click).
            tunnelState = "waiting-subnet"
            FatClientLog.log("tunnel: enabled, but the remote reports no vmnet subnet yet — waiting for /state")
            if interactive { presentNoSubnetYet() }
            return
        }
        switch FatClientTunnelInstaller.state {
        case .enabled:
            startTunnel(cidr: cidr, interactive: interactive)
        case .notRegistered, .requiresApproval:
            switch FatClientTunnelInstaller.ensureRegistered() {   // register is idempotent
            case .enabled:
                startTunnel(cidr: cidr, interactive: interactive)
            case .requiresApproval:
                guideThroughApproval(interactive: interactive, cidr: cidr)
            case .failed(let why):
                // register() threw — no Login Items entry exists, so don't
                // send the user there to approve nothing. Click retries.
                tunnelState = "failed"
                if interactive { presentRegistrationFailure(why) }
            }
        }
    }

    private func presentNoSubnetYet() {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = NSLocalizedString("Waiting for the remote's network info", comment: "")
        alert.informativeText = NSLocalizedString(
            "The remote hasn't reported its workspace subnet yet — it does so once a workspace VM is running. The tunnel connects automatically as soon as the subnet arrives; start (or resume) a workspace on the remote to trigger it.",
            comment: "")
        presentSheet(alert)
    }

    private func presentRegistrationFailure(_ why: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = NSLocalizedString("Couldn't install the network helper", comment: "")
        alert.informativeText = String(format: NSLocalizedString(
            "macOS refused to register Bromure's privileged network helper:\n\n%@\n\nA privileged helper can only be installed and approved from an administrator account. Bromure keeps working over its built-in per-app tunnel — this helper is only needed to reach the remote's VMs from other apps.",
            comment: ""), why)
        presentSheet(alert)
    }

    private func guideThroughApproval(interactive: Bool, cidr: String) {
        if FatClientTunnelInstaller.state == .enabled {
            startTunnel(cidr: cidr, interactive: interactive)
            return
        }
        tunnelState = "waiting-approval"
        guard interactive else { watchForApproval(); return }
        let alert = NSAlert()
        alert.messageText = NSLocalizedString("Allow Bromure's network helper", comment: "")
        alert.informativeText = NSLocalizedString(
            "Direct network access to the remote's VMs uses a privileged helper.\n\nmacOS asks you to approve it once: System Settings → General → Login Items, then allow “Bromure Agentic Coding” (macOS asks for an administrator's credentials). The tunnel connects automatically as soon as it's approved — nothing else to do.",
            comment: "")
        alert.addButton(withTitle: NSLocalizedString("Open Login Items", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        presentSheet(alert) { [weak self] resp in
            guard let self else { return }
            if resp == .alertFirstButtonReturn {
                FatClientTunnelInstaller.openApprovalSettings()
                self.watchForApproval()
            } else {
                UserDefaults.standard.set(false, forKey: self.tunnelDefaultsKey)
                self.tunnelState = "off"
            }
        }
    }

    /// Watch for the helper's approval and connect the moment it lands.
    private func watchForApproval() {
        approvalPollTimer?.invalidate()
        let deadline = Date().addingTimeInterval(300)   // stop watching after 5 min; retried on next connect/toggle
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] timer in
            Task { @MainActor in
                guard let self else { timer.invalidate(); return }
                if FatClientTunnelInstaller.state == .enabled {
                    timer.invalidate(); self.approvalPollTimer = nil
                    // The user just walked the approval flow — a failure at
                    // this point deserves an alert, not a silent grey icon.
                    if let cidr = self.vmnetSubnet { self.startTunnel(cidr: cidr, interactive: true) }
                } else if Date() > deadline {
                    timer.invalidate(); self.approvalPollTimer = nil
                    self.tunnelState = "off"
                }
            }
        }
        RunLoop.main.add(t, forMode: .common)
        approvalPollTimer = t
    }

    private func startTunnel(cidr: String, interactive: Bool = false) {
        let t = FatClientTunnel(host: host, localCIDR: cidr)
        if let why = t.start() {
            tunnelState = "failed"
            // Always in Console (not just the env-gated FatClientLog) — a
            // shipped build's tunnel failure must leave a findable trace.
            NSLog("[bromure-ac] tunnel start failed: %@", why)
            if interactive { presentTunnelStartFailure(why) }
        } else {
            tunnel = t
            tunnelState = "active"
            FatClientLog.log("tunnel: active for \(cidr)")
        }
    }

    private func presentTunnelStartFailure(_ why: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = NSLocalizedString("Couldn't start the network tunnel", comment: "")
        alert.informativeText = String(format: NSLocalizedString(
            "%@\n\nBromure keeps working over its built-in per-app tunnel — this helper only adds direct access to the remote's VMs from other local apps.",
            comment: "tunnel start failure alert body; %@ is the reason"), why)
        presentSheet(alert)
    }

#endif

    /// Fusion toggle for the toolbar's ⚡ — rides the same control verb the
    /// CLI's `vm fusion` uses. The mirrored `fusionEngaged` confirms on poll.
    func setFusion(_ id: Profile.ID, engaged: Bool) {
        fusionTouched[id] = Date()
        send("POST", "/vms/\(seg(id))/fusion", body: ["engaged": engaged])
    }

    /// Full profile document for the settings editor (secrets blanked
    /// server-side; blank fields keep their stored value on save).
    // MARK: Trace inspection (fat-client Trace Inspector, over the tunnel)
#if os(macOS)

    /// Pull the remote's full MITM trace records, optionally scoped to one
    /// workspace. Decoded from `/trace/records`'s JSON straight into the same
    /// `TraceRecord` the local inspector binds to. Best-effort: returns [] on any
    /// transport/HTTP error so the inspector just shows an empty list.
    func fetchTraceRecords(profileID: Profile.ID?) async -> [TraceRecord] {
        let host = self.host
        var path = "/trace/records"
        if let profileID { path += "?profile=\(seg(profileID))" }
        let resp = try? await Task.detached(priority: .userInitiated) {
            try RemoteTransport.bulkClient(for: host).request("GET", path)
        }.value
        guard let resp, resp.status == 200,
              let raw = resp.json["records"] as? [[String: Any]] else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return raw.compactMap { dict in
            guard let data = try? JSONSerialization.data(withJSONObject: dict) else { return nil }
            return try? decoder.decode(TraceRecord.self, from: data)
        }
    }

    /// Fetch and base64-decode one record's captured body. The remote does the
    /// AES-GCM decryption (it holds the key); we just move plaintext over the
    /// already-encrypted tunnel. nil = not captured / decryption failed remotely.
    func fetchTraceBody(id: UUID, kind: TraceStore.BodyKind) async -> Data? {
        let host = self.host
        let path = "/trace/body?id=\(id.uuidString)&kind=\(kind.rawValue)"
        // Decoded off the main thread (see fetchSessionTranscript).
        return await Task.detached(priority: .userInitiated) { () -> Data? in
            guard let resp = try? RemoteTransport.bulkClient(for: host).request("GET", path),
                  resp.status == 200,
                  let b64 = resp.json["body"] as? String, !b64.isEmpty else { return nil }
            return Data(base64Encoded: b64)
        }.value
    }
#endif

    /// The keys panel (SessionKeysView), over GET and POST /profiles/{id}/keys.
    @ObservationIgnored private(set) lazy var keys = SessionKeysModel { [weak self] id, body in
        guard let self else { return nil }
        let host = self.host, path = "/profiles/\(self.seg(id))/keys"
        let resp = try? await Task.detached(priority: .userInitiated) {
            try RemoteTransport.client(for: host).request(body == nil ? "GET" : "POST", path, body: body)
        }.value
        return resp.map { ($0.status, $0.json) }
    }

    func fetchProfileDoc(_ id: Profile.ID) async throws -> [String: Any] {
        let host = self.host
        let path = "/profiles/\(seg(id))?full=1"
        let resp = try await Task.detached(priority: .userInitiated) {
            try RemoteTransport.client(for: host).request("GET", path)
        }.value
        guard resp.status == 200 else {
            throw GuestExecError.commandFailed(
                exitCode: 1, stderr: (resp.json["error"] as? String) ?? "profile fetch failed")
        }
        return resp.json
    }

    /// The workspace's storage layers as the server measures them, for the
    /// Resources pane. nil from a server that predates the route.
    func fetchStorageContext(_ id: Profile.ID) async -> ProfileStorageContext? {
        let host = self.host
        let path = "/profiles/\(seg(id))?storage=1"
        guard let resp = try? await Task.detached(priority: .userInitiated, operation: {
            try RemoteTransport.client(for: host).request("GET", path)
        }).value, !Task.isCancelled,   // superseded while the request ran: its answer is stale
              resp.status == 200, let j = resp.json["baseBytes"] as? Int64 ?? (resp.json["baseBytes"] as? Int).map(Int64.init)
        else { return nil }
        func bytes(_ k: String) -> Int64 {
            (resp.json[k] as? Int64) ?? (resp.json[k] as? Int).map(Int64.init) ?? 0
        }
        let iso = ISO8601DateFormatter()
        let homeIsImage = resp.json["homeIsImage"] as? Bool ?? false
        let hasHome = resp.json["hasHome"] as? Bool ?? false
        // The view only needs to know which layers exist; these paths are
        // never read on this Mac (`remoteSizes` stands in for the probes).
        let here = URL(fileURLWithPath: "/dev/null")
        var c = ProfileStorageContext.empty(baseImageURL: here)
        c.baseImageVersion = resp.json["baseVersion"] as? String
        c.baseImageBuildDate = (resp.json["baseBuildDate"] as? String).flatMap(iso.date(from:))
        c.profileDiskURL = (resp.json["hasDisk"] as? Bool ?? false) ? here : nil
        c.profileHomeImageURL = hasHome && homeIsImage ? here : nil
        c.profileHomeURL = hasHome && !homeIsImage ? here : nil
        c.isRunning = resp.json["isRunning"] as? Bool ?? false
        c.remoteSizes = StorageSizes(
            base: j, disk: bytes("diskBytes"), home: bytes("homeBytes"),
            homeMTime: (resp.json["homeModified"] as? String).flatMap(iso.date(from:)),
            homeCapacity: bytes("homeCapacity"))
        c.defaultHomeGB = resp.json["defaultHomeGB"] as? Int
        c.remeasure = { [weak self] in await self?.fetchStorageContext(id) }
        return c
    }

    /// Put a workspace's firewall rules in force on the host now (saved and
    /// applied live) — what its editor does as the rules are edited. An
    /// older host has no route: the rules then apply on Save, as before.
    func commitFirewall(_ id: Profile.ID, rules: String) {
        let host = self.host
        let path = "/profiles/\(seg(id))/firewall"
        firewallQueue.async {
            _ = try? RemoteTransport.client(for: host).request("POST", path, body: ["rules": rules])
        }
    }

    /// Squelch on or off for one of the host's workspaces.
    func setSquelch(_ id: Profile.ID, _ on: Bool) {
        let host = self.host
        let path = "/profiles/\(seg(id))/squelch"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            _ = try? RemoteTransport.client(for: host).request("POST", path, body: ["enabled": on])
            DispatchQueue.main.async { [weak self] in self?.pollOnce() }
        }
    }

    /// Every live firewall commit sent so far has reached the host — what a
    /// settings save waits for, so its document lands after them.
    func firewallCommitsSent() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            firewallQueue.async { done.resume() }
        }
    }

    /// One notes save in flight per workspace, in the order they were made.
    /// Each PUT dialed its own connection and the host applies whichever
    /// reaches its main queue first: a second blur's save (its base the
    /// first's draft, not stored yet) could land first, be refused as
    /// superseded, and the first then wrote the older draft over it. In
    /// order, the second's base is what the first left stored -- or it lost
    /// to notes saved meanwhile, as it should.
    private let notesSaves = InOrder<Profile.ID, VMDashboardView.NotesSave>()

    func saveNotesInOrder(_ id: Profile.ID, _ text: String, ifStill base: String?) async -> VMDashboardView.NotesSave {
        await notesSaves.run(id) { await Self.saveNotes(self, id, text, ifStill: base) }
    }

    /// The dashboard's notes save on the host (`ACAppDelegate.setNotes`'s
    /// remote twin): the host applies an implicit save only while its notes
    /// are still `base`, and says when they weren't.
    static func saveNotes(_ c: RemoteHostController, _ id: Profile.ID, _ text: String,
                          ifStill base: String?) async -> VMDashboardView.NotesSave {
        var doc: [String: Any] = ["comments": text]
        if let base { doc["_commentsIfStill"] = base }
        guard let r = try? await c.putProfileDoc(id, doc) else { return .failed }
        return notesOutcome(status: r.status, json: r.json)
    }

    /// What the host's answer to a notes save means. Superseded (even when
    /// the rest of the save then failed): the notes that won are in the
    /// answer, and the card shows them.
    nonisolated static func notesOutcome(status: Int, json: [String: Any]) -> VMDashboardView.NotesSave {
        if (json["commentsSuperseded"] as? Bool) == true { return .superseded(json["comments"] as? String) }
        return status == 200 && (json["ok"] as? Bool) == true ? .saved : .failed
    }

    /// PUT a workspace document; the host's answer whatever it says.
    func putProfileDoc(_ id: Profile.ID, _ doc: [String: Any]) async throws -> (status: Int, json: [String: Any]) {
        let host = self.host
        let path = "/profiles/\(seg(id))"
        let resp = try await Task.detached(priority: .userInitiated) {
            try RemoteTransport.client(for: host).request("PUT", path, body: doc)
        }.value
        DispatchQueue.main.async { [weak self] in self?.pollOnce() }
        return (resp.status, resp.json)
    }

    /// Secret-preserving whole-document save (the counterpart of
    /// `fetchProfileDoc`). Returns the response body (e.g. `sshPublicKey`
    /// when the doc asked for a generated key).
    @discardableResult
    func saveProfileDoc(_ id: Profile.ID, _ doc: [String: Any]) async throws -> [String: Any] {
        let host = self.host
        let path = "/profiles/\(seg(id))"
        let resp = try await Task.detached(priority: .userInitiated) {
            try RemoteTransport.client(for: host).request("PUT", path, body: doc)
        }.value
        guard resp.status == 200, (resp.json["ok"] as? Bool) == true else {
            throw GuestExecError.commandFailed(
                exitCode: 1, stderr: (resp.json["error"] as? String) ?? "save failed (HTTP \(resp.status))")
        }
        DispatchQueue.main.async { [weak self] in self?.pollOnce(); self?.keys.changed(id) }
        return resp.json
    }

    /// The size a new home gets on the remote Mac (its free space and
    /// setting) — what its new-workspace editor shows. nil when it can't
    /// say (an older host): the editor then measures this Mac, as before.
    func fetchNewHomeDefaultGB() async -> Int? {
        let host = self.host
        guard let resp = try? await Task.detached(priority: .userInitiated, operation: {
            try RemoteTransport.client(for: host).request("GET", "/storage/defaults")
        }).value, resp.status == 200 else { return nil }
        return resp.json["homeImageGB"] as? Int
    }

    /// The remote's preferences template (its Bromure → Preferences… defaults),
    /// secrets blanked — the template counterpart of `fetchProfileDoc`.
    func fetchPreferencesDoc() async throws -> [String: Any] {
        let host = self.host
        let resp = try await Task.detached(priority: .userInitiated) {
            try RemoteTransport.client(for: host).request("GET", "/preferences")
        }.value
        guard resp.status == 200 else {
            throw GuestExecError.commandFailed(
                exitCode: 1, stderr: (resp.json["error"] as? String) ?? "preferences fetch failed")
        }
        return resp.json
    }

    /// Secret-preserving whole-document save of the remote's preferences
    /// template (the counterpart of `fetchPreferencesDoc`).
    @discardableResult
    func savePreferencesDoc(_ doc: [String: Any]) async throws -> [String: Any] {
        let host = self.host
        let resp = try await Task.detached(priority: .userInitiated) {
            try RemoteTransport.client(for: host).request("PUT", "/preferences", body: doc)
        }.value
        guard resp.status == 200, (resp.json["ok"] as? Bool) == true else {
            throw GuestExecError.commandFailed(
                exitCode: 1, stderr: (resp.json["error"] as? String) ?? "save failed (HTTP \(resp.status))")
        }
        return resp.json
    }

    /// The remote's global model settings (Preferences → Models), API keys
    /// redacted — what its workspace editors inherit from.
    func fetchModelSettings() async throws -> ModelSettings {
        let host = self.host
        let resp = try await Task.detached(priority: .userInitiated) {
            try RemoteTransport.client(for: host).request("GET", "/models/settings")
        }.value
        guard resp.status == 200 else {
            throw GuestExecError.commandFailed(
                exitCode: 1, stderr: (resp.json["error"] as? String) ?? "model settings fetch failed")
        }
        let data = try JSONSerialization.data(withJSONObject: resp.json)
        return try JSONDecoder().decode(ModelSettings.self, from: data)
    }

    /// Replace the remote's global model settings (redacted keys keep the
    /// stored ones server-side).
    func saveModelSettings(_ settings: ModelSettings) async throws {
        let host = self.host
        let data = try JSONEncoder().encode(settings)
        guard let doc = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        let resp = try await Task.detached(priority: .userInitiated) {
            try RemoteTransport.client(for: host).request("PUT", "/models/settings", body: doc)
        }.value
        guard resp.status == 200, (resp.json["ok"] as? Bool) == true else {
            throw GuestExecError.commandFailed(
                exitCode: 1, stderr: (resp.json["error"] as? String) ?? "save failed (HTTP \(resp.status))")
        }
        DispatchQueue.main.async { [weak self] in self?.pollOnce() }
    }

    /// True when a save changed a field that's baked into the VM at boot (so
    /// only a fresh launch applies it). Mirrors the local window's
    /// `restartRequiringChanges` — the live-refreshable fields (env, guardrails,
    /// credentials, trace level, terminal appearance) are intentionally omitted.
    /// Shared so the macOS remote window and the iOS editor sheet prompt the
    /// same way.
    static func restartRequiringChanges(from old: Profile, to new: Profile) -> Bool {
        old.memoryGB != new.memoryGB
            || old.homeImageGB != new.homeImageGB
            || old.networkMode != new.networkMode
            || old.bridgedInterfaceID != new.bridgedInterfaceID
            || old.folderShareSignature != new.folderShareSignature
            || old.tool != new.tool
            || old.authMode != new.authMode
            || old.additionalTools != new.additionalTools
            || old.sshPublicKey != new.sshPublicKey
            || old.importedSSHKeys != new.importedSSHKeys
            || old.kubeconfigs != new.kubeconfigs
            || old.awsCredentials != new.awsCredentials
    }

    /// What the server says about the shared folders a save accepted ("… is
    /// read-only on this server"), or nil. It says so at every save; the
    /// person hears it when the folders changed (`opened` nil: a new one).
    nonisolated static func folderNotice(_ resp: [String: Any], opened: [String]?, saved: [String]) -> String? {
        guard saved != opened ?? [], let notices = resp["notices"] as? [String], !notices.isEmpty else { return nil }
        return notices.joined(separator: "\n\n")
    }

    /// Create a brand-new workspace on the remote from an editor document
    /// (`POST /profiles` → 201). Returns the response body (`id`, `shortId`,
    /// and `sshPublicKey` when the doc asked for a generated key).
    @discardableResult
    func createProfileDoc(_ doc: [String: Any]) async throws -> [String: Any] {
        let host = self.host
        let resp = try await Task.detached(priority: .userInitiated) {
            try RemoteTransport.client(for: host).request("POST", "/profiles", body: doc)
        }.value
        guard resp.status == 201, (resp.json["ok"] as? Bool) == true else {
            throw GuestExecError.commandFailed(
                exitCode: 1, stderr: (resp.json["error"] as? String) ?? "create failed (HTTP \(resp.status))")
        }
        DispatchQueue.main.async { [weak self] in self?.pollOnce() }
        return resp.json
    }

    // Docker dashboard actions — validated + executed on the remote host via
    // the same outbox verbs the local dashboard sends.
    func dockerAction(_ id: Profile.ID, _ body: [String: Any]) {
        send("POST", "/vms/\(seg(id))/docker", body: body)
    }
    func setDockerWatch(_ id: Profile.ID, on: Bool) {
        send("POST", "/vms/\(seg(id))/docker", body: ["action": "watch", "on": on], then: false)
    }

    // Kubernetes clusters — verbs run on the host; the mirror confirms on poll.
    func kubeAction(_ id: UUID, _ action: String, body: [String: Any]? = nil) {
        send("POST", "/k8s/\(ControlClient.encodeSegment(id.uuidString))/\(action)", body: body)
    }
    func setKubeWatch(_ id: UUID, on: Bool) {
        send("POST", "/k8s/\(ControlClient.encodeSegment(id.uuidString))/watch", body: ["on": on], then: false)
    }
    func createKubeCluster(name: String, spec: KubeClusterSpec, access: KubeWorkspaceAccess, autoStart: Bool,
                           synologyPassword: String? = nil) {
        var doc: [String: Any] = ["action": "create", "name": name, "autoStart": autoStart]
        if let d = ACAppDelegate.codableToDict(spec) { doc["spec"] = d }
        if let d = ACAppDelegate.codableToDict(access) { doc["access"] = d }
        if let pw = synologyPassword, !pw.isEmpty { doc["synologyPassword"] = pw }
        send("POST", "/k8s", body: doc)
    }
    // Container registries.
    func registryAction(_ id: UUID, _ action: String, body: [String: Any]? = nil) {
        send("POST", "/registries/\(ControlClient.encodeSegment(id.uuidString))/\(action)", body: body)
    }
    func setRegistryWatch(_ id: UUID, on: Bool) {
        send("POST", "/registries/\(ControlClient.encodeSegment(id.uuidString))/watch", body: ["on": on], then: false)
    }
    func createRegistry(name: String, memoryGB: Int, diskGB: Int, access: KubeWorkspaceAccess, autoStart: Bool) {
        var doc: [String: Any] = ["action": "create", "name": name, "memoryGB": memoryGB, "diskGB": diskGB, "autoStart": autoStart]
        if let d = ACAppDelegate.codableToDict(access) { doc["access"] = d }
        send("POST", "/registries", body: doc)
    }
    func setRegistryAccess(_ id: UUID, _ access: KubeWorkspaceAccess) {
        var doc: [String: Any] = [:]
        if let d = ACAppDelegate.codableToDict(access) { doc["access"] = d }
        registryAction(id, "access", body: doc)
    }
    func setKubeAccess(_ id: UUID, _ access: KubeWorkspaceAccess) {
        var doc: [String: Any] = [:]
        if let d = ACAppDelegate.codableToDict(access) { doc["access"] = d }
        kubeAction(id, "access", body: doc)
    }
    /// The cluster's kubeconfig text from the host (nil = not provisioned /
    /// transport failure).
    func fetchKubeconfig(_ id: UUID) async -> String? {
        let host = self.host
        let path = "/k8s/\(ControlClient.encodeSegment(id.uuidString))/kubeconfig"
        let resp = try? await Task.detached(priority: .userInitiated) {
            try RemoteTransport.client(for: host).request("POST", path, body: [:])
        }.value
        guard let resp, resp.status == 200 else { return nil }
        return resp.json["kubeconfig"] as? String
    }

    /// GET /vms/{id}/checkpoints — the workspace's home rollback points on
    /// the server, newest first (the disk's own are left out).
    func listHomeCheckpoints(_ id: Profile.ID) async -> [HomeCheckpoint] {
        let host = self.host
        let path = "/vms/\(ControlClient.encodeSegment(id.uuidString))/checkpoints"
        let resp = try? await Task.detached(priority: .userInitiated) {
            try RemoteTransport.client(for: host).request("GET", path)
        }.value
        guard let resp, resp.status == 200,
              let list = resp.json["checkpoints"] as? [[String: Any]] else { return [] }
        return list.compactMap { d -> HomeCheckpoint? in
            guard (d["target"] as? String) == "home", let cpID = d["id"] as? String else { return nil }
            let at = (d["createdAt"] as? Double) ?? (d["createdAt"] as? Int).map(Double.init) ?? 0
            let bytes = (d["allocatedBytes"] as? Int64) ?? Int64((d["allocatedBytes"] as? Int) ?? 0)
            return HomeCheckpoint(id: cpID, createdAt: Date(timeIntervalSince1970: at), allocatedBytes: bytes)
        }.sorted { $0.createdAt > $1.createdAt }
    }

    /// POST /vms/{id}/revert {checkpoint, target: home} — the server rolls
    /// the home back (checkpointing the current one first). nil when done.
    func rewindHome(_ id: Profile.ID, to checkpoint: String) async -> String? {
        let host = self.host
        let path = "/vms/\(ControlClient.encodeSegment(id.uuidString))/revert"
        let resp = try? await Task.detached(priority: .userInitiated) {
            try RemoteTransport.client(for: host).request(
                "POST", path, body: ["checkpoint": checkpoint, "target": "home"])
        }.value
        guard let resp else { return NSLocalizedString("The server didn't answer.", comment: "rewind home") }
        if resp.status == 200 { pollOnce(); return nil }
        return (resp.json["error"] as? String) ?? "HTTP \(resp.status)"
    }

    /// Run a shell command in the remote workspace's guest, over the tunnel —
    /// satisfies `GuestExecProvider` for the remote file-explorer pane.
    /// The mirror already knows an off or suspended workspace has no guest to
    /// talk to: fail right away with the state, rather than round-tripping to
    /// the host and sitting on its shell-connection wait. Unknown rows (the
    /// roster not mirrored yet) fall through and let the host decide.
    private func checkGuestReachable(_ id: Profile.ID) throws {
        switch listModel.profileRows.first(where: { $0.id == id })?.state {
        case .off:       throw GuestExecError.vmOff
        case .suspended: throw GuestExecError.vmSuspended
        case .booting, .running, nil: break
        }
    }

    /// The server lacks POST /vms/{id}/type (an older build): learned from
    /// its first answer, forgotten on reconnect (it may be updated).
    var serverLacksTypeRoute = false

    /// A chat message typed by the server itself (`/vms/{id}/type`): the
    /// guard's round trips stay on the server's side of the WAN.
    func typeIntoPane(_ id: Profile.ID, target: PaneTarget, text: String) async -> RemoteTypeResult {
        guard !serverLacksTypeRoute, (try? checkGuestReachable(id)) != nil,
              let data = try? JSONEncoder().encode(target),
              let targetJSON = try? JSONSerialization.jsonObject(with: data) else { return .unsupported }
        let host = self.host
        let path = "/vms/\(seg(id))/type"
        let token = beginOutgoing()
        defer { endOutgoing(token) }
        let started = Date()
        let result = await Task.detached(priority: .userInitiated) { () -> Result<ControlClient.Response, Error> in
            // Staging, typing and confirming can take ~20 s on the server.
            do {
                return .success(try RemoteTransport.bulkClient(for: host)
                    .request("POST", path, body: ["target": targetJSON, "text": text], recvTimeoutSeconds: 75))
            } catch { return .failure(error) }
        }.value
        guard case .success(let resp) = result else {
            if case .failure(let e) = result {
                SendLog.write("POST \(path) failed after \(String(format: "%.1f", Date().timeIntervalSince(started)))s: "
                                + SendLog.clip(SendLog.errorText(e)))
            }
            return .output(nil)
        }
        if resp.json["unreachable"] as? Bool == true {
            SendLog.write("POST \(path): the server couldn't type it (its own log says why) after "
                            + String(format: "%.1f", Date().timeIntervalSince(started)) + "s")
        }
        guard resp.json["typeRoute"] as? Bool == true else {
            serverLacksTypeRoute = true
            FatClientLog.log("type: server has no /type route (HTTP \(resp.status)) — typing step by step")
            return .unsupported
        }
        if resp.status == 501 { serverLacksTypeRoute = true; return .unsupported }
        return .output(resp.json["output"] as? String)
    }

    func guestExec(_ id: Profile.ID, command: String, timeout: Int) async throws -> String {
        try checkGuestReachable(id)
        let priority = GuestPriority.current.rawValue
        let host = self.host
        let path = "/vms/\(seg(id))/exec"
        // The read budget must cover the command's own (the client's 12s
        // default lost any exec slower than that — a first transcript load
        // over a WAN, say).
        let resp = try await Task.detached(priority: .userInitiated) {
            try RemoteTransport.bulkClient(for: host)
                .request("POST", path, body: ["command": command, "timeout": timeout, "priority": priority],
                         recvTimeoutSeconds: timeout + 15 + Int(GuestPriority.wait))
        }.value
        guard resp.status == 200 else {
            throw GuestExecError.commandFailed(
                exitCode: 1, stderr: (resp.json["error"] as? String) ?? "exec failed")
        }
        let exitCode = resp.json["exitCode"] as? Int ?? 1
        guard exitCode == 0 else {
            throw GuestExecError.commandFailed(
                exitCode: exitCode, stderr: resp.json["stderr"] as? String ?? "")
        }
        return resp.json["stdout"] as? String ?? ""
    }

    /// Run one native file op in the remote guest — the remote file browser's
    /// data plane (upload/download/list/delete as base64 JSON over the tunnel).
    func guestFileOp(_ id: Profile.ID, op: [String: Any], timeout: Int = 30) async throws -> [String: Any] {
        // Off or suspended, the server reads its files from its disk (OfflineFiles).
        // A copy's first request starts it.
        do { try checkGuestReachable(id) } catch let e as GuestExecError
            where e.isDown && (op["wake"] as? Bool == true || GuestExecError.answeredOff(op, suspended: e.isSuspended)) {}
        let host = self.host
        let path = "/vms/\(seg(id))/file"
        #if os(macOS)
        if op["op"] as? String == "read", (op["offset"] as? NSNumber)?.int64Value ?? 0 > 0 { cloud?.downloaded = Date() }
        #endif
        let resp = try await Task.detached(priority: .userInitiated) {
            // Uploads on a connection of their own: the chat's and the
            // panes' requests would queue behind their megabytes.
            // Its megabytes of JSON gone with it: a big file is thousands.
            try autoreleasepool {
                try RemoteTransport.bulkClient(for: host, lane: op["op"] as? String == "write" ? RemoteTransport.uploadLane
                                                                                              : RemoteTransport.bulkLane)
                    .request("POST", path, body: ["op": op, "timeout": timeout],
                             recvTimeoutSeconds: timeout + 5)
            }
        }.value
        if let err = resp.json["error"] as? String {
            throw GuestExecError.commandFailed(exitCode: 1, stderr: err)
        }
        guard resp.status == 200 else {
            throw GuestExecError.connectionFailed
        }
        return resp.json
    }

    // Automation edits.
    func runAutomation(_ id: UUID) { send("POST", "/automations/\(ControlClient.encodeSegment(id.uuidString))/run") }
    func toggleAutomation(_ id: UUID) { send("POST", "/automations/\(ControlClient.encodeSegment(id.uuidString))/toggle") }
    func deleteAutomation(_ id: UUID) { send("DELETE", "/automations/\(ControlClient.encodeSegment(id.uuidString))") }
    /// Dismiss a failed/blocked run from the board's Needs Attention column
    /// (the acknowledged state lives on the host; the mirror confirms on poll).
    func acknowledgeRun(_ id: UUID) {
        send("POST", "/automation-runs/\(ControlClient.encodeSegment(id.uuidString))/acknowledge")
    }
    /// "Run anyway" on a run the host's injection screen blocked.
    func runAnywayRun(_ id: UUID) {
        send("POST", "/automation-runs/\(ControlClient.encodeSegment(id.uuidString))/run-anyway")
    }

    // Coding-board verbs, over the tunnel; the mirror confirms on poll.
    /// A server's reply to POST /tasks/{id}/answer: taken (`ok`), refused
    /// (`ok: false`, `error`), or none — the link failed: not known to be
    /// taken, so the text stays; sending it again can't post it twice (the
    /// board refuses an answer while one is on its way, and once it went,
    /// the question is gone). A server from before the reply waited answers
    /// `{ok: true, …}` at once — as it always did. Only that boolean is a
    /// yes: a 200 whose body never arrived or was cut off comes back as `[:]`
    /// (ControlClient's "200 but empty JSON"), and the verdict it carried —
    /// maybe a refusal — is unknown, so the draft stays (Finding CWE-754,
    /// "Fat-client answer treats an empty 200 as accepted and drops the draft").
    nonisolated static func answerAccepted(_ reply: [String: Any]?) -> Bool {
        reply?["ok"] as? Bool == true
    }

    /// Most bytes of files a task answer carries to the server: the server
    /// reads a request body up to 16 MB, and base64 grows them by a third.
    static let answerAttachmentLimit = 11 * 1024 * 1024

    /// An answer's files as the server reads them (`DroppedFile(wire:)`, a
    /// folder packed, as a remote new session's); nil when one can't be read
    /// or they add up to more than `answerAttachmentLimit`.
    static func answerAttachmentWire(_ files: [DroppedFile]) async -> [[String: Any]]? {
        var wire: [[String: Any]] = []
        var total = 0
        for f in files {
            var item = f
            #if os(macOS)
            if let folder = f.folder {
                // Its archive's size checked before it's read in.
                guard let data = try? await FolderUpload.packed(folder, maxBytes: answerAttachmentLimit - total)
                else { return nil }
                item = DroppedFile(name: f.name, data: data, isImage: false, packedFolder: true)
            }
            #endif
            if f.file != nil {
                guard let read = f.inlined(upTo: answerAttachmentLimit - total) else { return nil }
                item = read
            }
            total += item.data.count
            guard total <= answerAttachmentLimit else { return nil }
            wire.append(item.wireDictionary)
        }
        return wire
    }

    func taskCommand(_ id: UUID, _ action: String, body: [String: Any]? = nil) {
        send("POST", "/tasks/\(ControlClient.encodeSegment(id.uuidString))/\(action)", body: body)
    }
    /// A coding-board verb that needs the HOST'S reply (the plan-stream
    /// relay: event pages, structured answers). nil = transport failure.
    func taskCommandReply(_ id: UUID, _ action: String,
                          body: [String: Any], recvTimeoutSeconds: Int = 12) async -> [String: Any]? {
        let host = self.host
        let path = "/tasks/\(ControlClient.encodeSegment(id.uuidString))/\(action)"
        let resp = try? await Task.detached(priority: .userInitiated) {
            try RemoteTransport.client(for: host).request("POST", path, body: body,
                                                          recvTimeoutSeconds: recvTimeoutSeconds)
        }.value
        guard let resp, resp.status == 200 else { return nil }
        return resp.json
    }
    func deleteTask(_ id: UUID) {
        send("DELETE", "/tasks/\(ControlClient.encodeSegment(id.uuidString))")
    }

    /// The automation / watch editors' token-backed lists, fetched by the
    /// host with the workspace's own credentials (they aren't mirrored).
    /// A refusal throws: a GitHub 401 as GitHubPoller/401 (the editors'
    /// "token rejected"), anything else (an older host without the route
    /// too) as an error the editor shows above its free-text field.
    /// A workspace's other agents from the host's list (tool + auth mode;
    /// no keys) — an older host sends none: the primary only, as before.
    nonisolated static func additionalTools(from w: [String: Any], primary: Profile.Tool) -> [Profile.ToolSpec] {
        ((w["additionalTools"] as? [[String: Any]]) ?? []).compactMap { t in
            guard let tool = (t["tool"] as? String).flatMap(Profile.Tool.init(rawValue:)), tool != primary
            else { return nil }
            return Profile.ToolSpec(tool: tool,
                                    authMode: (t["authMode"] as? String).flatMap(Profile.AuthMode.init(rawValue:)) ?? .token)
        }
    }

    /// The agents the host says a workspace can run — nil from an older
    /// host, which doesn't send them.
    nonisolated static func readyTools(from w: [String: Any]) -> [Profile.ToolSpec]? {
        (w["readyTools"] as? [[String: Any]])?.compactMap { t in
            guard let tool = (t["tool"] as? String).flatMap(Profile.Tool.init(rawValue:)) else { return nil }
            return Profile.ToolSpec(tool: tool,
                                    authMode: (t["authMode"] as? String).flatMap(Profile.AuthMode.init(rawValue:)) ?? .token)
        }
    }

    /// The agents a mirrored workspace's pickers offer: what the host says
    /// it can run. An older host doesn't say, and the mirror can't see its
    /// Models settings or sign-ins: every agent, as the watch editor offers
    /// them — the host decides (its own list alone was the bug).
    func readyToolSpecs(for p: Profile) -> [Profile.ToolSpec] {
        Self.offeredTools(p, hostSays: credentials(for: p.id)?.readyTools)
            .filter { hostOffer.has($0.tool, on: p.id) }
    }

    nonisolated static func offeredTools(_ p: Profile, hostSays: [Profile.ToolSpec]?) -> [Profile.ToolSpec] {
        if let hostSays { return hostSays }
        let own = p.allToolSpecs
        return own + Profile.Tool.allCases.filter { t in !own.contains { $0.tool == t } }
            .map { Profile.ToolSpec(tool: $0, authMode: .token) }
    }

    var automationSources: AutomationSources {
        let host = self.host
        return AutomationSources { body in
            let resp = try await Task.detached(priority: .userInitiated) {
                // The host is silent until GitHub / Linear answer (it waits
                // up to 60 s): the default 12 s of quiet gave up first.
                try RemoteTransport.client(for: host).request("POST", "/automation-sources", body: body,
                                                              recvTimeoutSeconds: 75)
            }.value
            if resp.status == 200, resp.json["error"] == nil { return resp.json }
            let code = resp.json["code"] as? Int ?? 0
            let msg = resp.json["error"] as? String
                ?? String(format: NSLocalizedString("The host couldn't list them (HTTP %d).", comment: "automation editor"), resp.status)
            throw NSError(domain: code != 0 ? "GitHubPoller" : "AutomationSources", code: code,
                          userInfo: [NSLocalizedDescriptionKey: msg])
        }
    }
    /// The task as it's saved on the host: no planner is said, not left out
    /// (a client from before planners leaves it out, and it's kept).
    static func taskDoc(_ task: CodingTask) -> [String: Any]? {
        var doc = ACAppDelegate.codableToDict(task)
        if task.lead == nil { doc?["lead"] = NSNull() }
        return doc
    }
    func upsertTask(_ task: CodingTask) {
        guard let doc = Self.taskDoc(task) else { return }
        send("POST", "/tasks", body: doc)
    }

    /// Raw bytes per attachment request: base64 of a chunk stays well under
    /// the host's 16 MB request body (a bigger file goes up in pieces).
    nonisolated static let attachmentChunk = 6 * 1024 * 1024

    /// A task's save with attachment changes, request by request over
    /// `client`: the task (unassigned while files are to go up), the
    /// removals, the files in pieces, then -- only then -- its assignment.
    /// nil when it all went, else why.
    nonisolated static func sendTask(_ task: CodingTask, doc: [String: Any], adding files: [DroppedFile],
                                     removing: [UUID], client: ControlClient) -> String? {
        func failure(_ r: (status: Int, json: [String: Any])) -> String {
            (r.json["error"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? String(format: NSLocalizedString("The host refused it (HTTP %d).", comment: "fat client: landing failed"), r.status)
        }
        // An assigned backlog task is handed out by the host's dispatcher
        // (every few seconds): saved assigned before its files were up,
        // it could start without them -- and a started task takes no
        // more. Assigned only once they're all there.
        // Removals too: started before they're done, the run keeps the
        // files the user took off (a started task refuses the remove).
        let uploads = files.contains { $0.folder == nil && !$0.packedFolder }
        let assignLater = (uploads || !removing.isEmpty) && doc["assignment"] != nil
        var first = doc
        if assignLater { first.removeValue(forKey: "assignment") }
        do {
            let saved = try client.request("POST", "/tasks", body: first)
            guard saved.status == 200 else { return failure((saved.status, saved.json)) }
            let base = "/tasks/\(ControlClient.encodeSegment(task.id.uuidString))/attachments"
            for aid in removing {
                // POST …/remove, never DELETE: a host from before
                // attachments reads any DELETE under /tasks/{id} as
                // "delete the task" -- removing one file took the whole
                // task. That host answers this form "unknown action".
                let r = try client.request("POST", base + "/" + ControlClient.encodeSegment(aid.uuidString) + "/remove")
                guard r.status == 200 else { return failure((r.status, r.json)) }
            }
            for f in files where f.folder == nil && !f.packedFolder {
                guard f.data.count <= TaskAttachment.maxBytes else {
                    return TaskAttachmentError.tooLarge.message
                }
                var attachmentID: String?
                // A file cut off midway is dropped on the host, never
                // left half there: its size goes with the first piece,
                // so it's only attached once it's all in (an older host
                // ignores it), and a failure gives the rest up.
                func giveUp(_ why: String) -> String {
                    if let attachmentID {
                        _ = try? client.request("POST", base + "/" + ControlClient.encodeSegment(attachmentID) + "/remove")
                    }
                    return why
                }
                for piece in Self.attachmentChunks(f.data.count) {
                    var body: [String: Any] = ["data": f.data.subdata(in: piece).base64EncodedString()]
                    if let attachmentID {
                        body["append"] = attachmentID
                    } else {
                        body["name"] = f.name
                        body["isImage"] = f.isImage
                        body["size"] = f.data.count
                    }
                    let r: ControlClient.Response
                    do {
                        r = try client.request("POST", base, body: body, recvTimeoutSeconds: 120)
                    } catch {
                        return giveUp(error.localizedDescription)
                    }
                    guard r.status == 200 else { return giveUp(failure((r.status, r.json))) }
                    attachmentID = attachmentID
                        ?? ((r.json["attachment"] as? [String: Any])?["id"] as? String)
                    guard attachmentID != nil else { return giveUp(failure((r.status, r.json))) }
                }
            }
            // Only the assignment, onto the task as it is now -- never
            // the whole document again: edited, started or deleted by
            // someone else while the files went up, the task kept its
            // state (the save before the uploads is the editor's).
            // Finding CWE-362, "Final assignment POST can resurrect a
            // deleted task or revert concurrent edits": a task deleted
            // meanwhile answers "unknown task", one started "isn't
            // waiting".
            if assignLater, let a = task.assignment {
                let assigned = try client.request(
                    "POST", "/tasks/\(ControlClient.encodeSegment(task.id.uuidString))/assign",
                    body: Self.assignBody(a))
                guard assigned.status == 200 else { return failure((assigned.status, assigned.json)) }
            }
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// POST /tasks/{id}/assign's body for `a`.
    nonisolated static func assignBody(_ a: TaskAssignment) -> [String: Any] {
        ["kind": a.kind.rawValue, "id": a.id.uuidString, "label": a.label]
    }

    /// The pieces a file goes up in (`attachmentChunk` each; one, empty,
    /// for an empty file).
    nonisolated static func attachmentChunks(_ count: Int, chunk: Int = attachmentChunk) -> [Range<Int>] {
        guard count > 0 else { return [0..<0] }
        return stride(from: 0, to: count, by: chunk).map { $0..<min($0 + chunk, count) }
    }

    /// Save a task with its attachment changes: the task first (the host must
    /// know it before its files), then the files taken off, then the new
    /// ones — each in pieces (`POST /tasks/<id>/attachments`, then
    /// `{append}`). nil when everything went; else why not (what went
    /// before stays).
    func saveTask(_ task: CodingTask, adding files: [DroppedFile], removing: [UUID]) async -> String? {
        guard let doc = Self.taskDoc(task) else {
            return NSLocalizedString("The task couldn't be saved.", comment: "task attachments: fat client")
        }
        let host = self.host
        let token = beginOutgoing()
        defer { endOutgoing(token); pollOnce() }
        return await Task.detached(priority: .userInitiated) { () -> String? in
            Self.sendTask(task, doc: doc, adding: files, removing: removing,
                          client: RemoteTransport.bulkClient(for: host))
        }.value
    }

    /// Fetch a run's archived transcript from the host, over the tunnel.
    /// nil = none captured (or transport failure) — the run window shows the
    /// outcome view instead.
    func fetchRunTranscript(_ id: UUID) async -> Data? {
        let host = self.host
        let path = "/automation-runs/\(ControlClient.encodeSegment(id.uuidString))/transcript"
        // Decoded off the main thread (see fetchSessionTranscript).
        return await Task.detached(priority: .userInitiated) { () -> Data? in
            guard let resp = try? RemoteTransport.bulkClient(for: host).request("GET", path),
                  resp.status == 200,
                  let b64 = resp.json["transcript"] as? String, !b64.isEmpty else { return nil }
            return Data(base64Encoded: b64)
        }.value
    }

    /// Fetch a coding task's transcript from the host, over the tunnel. The
    /// host resolves it (live vsock when the workspace runs, ext4 home-image
    /// read when it's off); nil = none captured or a transport failure.
    func fetchTaskTranscript(_ id: UUID) async -> Data? {
        let host = self.host
        let path = "/tasks/\(ControlClient.encodeSegment(id.uuidString))/transcript"
        // Decoded off the main thread (see fetchSessionTranscript).
        return await Task.detached(priority: .userInitiated) { () -> Data? in
            let resp: (status: Int, json: [String: Any])
            do {
                let r = try RemoteTransport.bulkClient(for: host).request("GET", path)
                resp = (r.status, r.json)
            } catch {
                FatClientLog.log("task transcript \(id.uuidString.prefix(8)): request failed — \(error)")
                return nil
            }
            let b64 = resp.json["transcript"] as? String ?? ""
            // utf16: a bridged string's length without walking it.
            FatClientLog.log("task transcript \(id.uuidString.prefix(8)): status=\(resp.status) "
                + "b64=\(b64.utf16.count) error=\(resp.json["error"] as? String ?? "-")")
            guard resp.status == 200, !b64.isEmpty else { return nil }
            return Data(base64Encoded: b64)
        }.value
    }

    func upsertAutomation(_ automation: ScheduledAutomation) {
        guard let doc = ACAppDelegate.codableToDict(automation) else { return }
        send("POST", "/automations", body: doc)
    }

    #if os(macOS)
    // Repository watches + findings, over the tunnel; the mirror confirms on
    // poll.
    func saveWatch(_ w: WatchedRepo, scanNow: Bool) {
        guard var doc = ACAppDelegate.codableToDict(w) else { return }
        doc["scanNow"] = scanNow
        send("POST", "/watches", body: doc)
    }
    func watchCommand(_ id: UUID, _ action: String) {
        send(action.isEmpty ? "DELETE" : "POST",
             "/watches/\(ControlClient.encodeSegment(id.uuidString))" + (action.isEmpty ? "" : "/" + action))
    }
    /// One request, answered on the main actor: (status, json); status nil
    /// when the server couldn't be reached. Refreshes the mirror after.
    ///
    /// `retryUnanswered`, for a request that's safe to send twice: one that
    /// got no answer at all is sent once more. A pooled connection that died
    /// while idle (the Mac slept, the network changed) is only found out by
    /// the request that rides it, which fails at once; the pool then dials a
    /// fresh one, so a resend gets through.
    func request(_ method: String, _ path: String, body: [String: Any]? = nil,
                 retryUnanswered: Bool = false,
                 completion: @escaping @MainActor (Int?, [String: Any]) -> Void) {
        let host = self.host
        pollQueue.async { [weak self] in
            let resp = Self.sendResendingUnanswered(retryUnanswered, label: "\(method) \(path)") {
                try? RemoteTransport.client(for: host).request(method, path, body: body)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { completion(resp?.status, resp?.json ?? [:]) }
                self?.pollOnce()
            }
        }
    }

    /// How long a `retryUnanswered` request waits before its resend: the
    /// pool sees the dead connection close first.
    nonisolated static let unansweredRetryDelay: TimeInterval = 0.5

    /// `send`, and once more if it got no answer (nil) and `resend` says
    /// it's safe to send twice (tested).
    nonisolated static func sendResendingUnanswered<T>(_ resend: Bool, label: String,
                                                       delay: TimeInterval = unansweredRetryDelay,
                                                       _ send: () -> T?) -> T? {
        if let answer = send() { return answer }
        guard resend else { return nil }
        FatClientLog.log("request \(label): no answer, sending it once more")
        Thread.sleep(forTimeInterval: delay)
        return send()
    }

    func findingCommand(_ id: UUID, _ action: String, body: [String: Any]? = nil) {
        send(action.isEmpty ? "DELETE" : "POST",
             "/findings/\(ControlClient.encodeSegment(id.uuidString))" + (action.isEmpty ? "" : "/" + action),
             body: body)
    }
    #endif
}

#if os(macOS)
// MARK: - Connection status overlay

/// Under the mirror's stage: the window's themed canvas — never a black
/// stage — and, until the host's first snapshot lands, a "Connecting…"
/// cue. Anything mounted on the stage covers it.
struct RemoteStagePlaceholderView: View {
    @Bindable var controller: RemoteHostController

    var body: some View {
        ZStack {
            Color(nsColor: .acCanvas)
            if !controller.hasSnapshot {
                VStack(spacing: 10) {
                    ProgressView().controlSize(.regular)
                    Text(NSLocalizedString("Connecting…", comment: "fat client stage"))
                        .font(.headline)
                        .foregroundStyle(.secondary)
                    Text(NSLocalizedString("Waiting for the host's first update.", comment: "fat client stage"))
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .ignoresSafeArea()
    }
}

/// Shown over the stage while the mirror isn't connected, so an empty sidebar
/// reads as "not connected yet" (and how to fix it) instead of "no workspaces".
/// The fat client authenticates by SSH public key only — no password prompt —
/// so the common first-run failure is simply that this Mac's key hasn't been
/// authorized on the remote.
struct RemoteConnectionStatusView: View {
    @Bindable var controller: RemoteHostController
    /// Leaves for the connect window (a cloud environment's screens).
    var onLeave: () -> Void = {}

    /// Peer hosts get their directory name, not the cryptic "user@peer:<hex>".
    private var hostLabel: String {
        controller.host.displayLabel
    }

    var body: some View {
        VStack(spacing: 16) {
            switch controller.linkPresentation {
            case .cloud(let screen):
                CloudStatusView(controller: controller, screen: screen, onLeave: onLeave)
            case .live, .reconnecting:
                // Reconnecting draws over the last content instead
                // (RemoteReconnectingView); this screen stays hidden.
                EmptyView()
            case .firstConnect:
                ProgressView().controlSize(.large)
                Text(controller.lastError == nil
                     ? "Connecting to \(hostLabel)…"
                     : "Can't reach \(hostLabel)")
                    .font(.headline)
                if controller.lastError != nil {
                    if controller.host.isCloud {
                        Text(NSLocalizedString("It keeps trying on its own.", comment: "cloud"))
                            .foregroundStyle(.secondary)
                        Button("Back to Servers", action: onLeave)
                    } else if controller.host.isPeer {
                        // A peer's key was authorized at connect time; a drop
                        // here is transport. The controller is already tearing
                        // the dead path down and re-establishing it.
                        Text("The peer-to-peer path dropped. Reconnecting through bromure.io…")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: 460)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        keyAuthorizationHint
                    }
                }
            case .needsKey:
                Image(systemName: "key.slash")
                    .font(.system(size: 30)).foregroundStyle(.secondary)
                Text(String(format: NSLocalizedString("“%@” didn't accept this Mac's key", comment: "fat client link"),
                            hostLabel))
                    .font(.headline)
                keyAuthorizationHint
            case .hostKeyChanged:
                Image(systemName: "exclamationmark.shield")
                    .font(.system(size: 30)).foregroundStyle(.orange)
                Text(String(format: NSLocalizedString("“%@” presented a different host key", comment: "fat client link"),
                            hostLabel))
                    .font(.headline)
                Text(NSLocalizedString("Its identity no longer matches the one this Mac trusted. If the remote Mac was reinstalled, connect to it again from Connect to Remote Bromure… to review the new key; otherwise someone may be intercepting the connection.", comment: "fat client link"))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: 460)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.platformWindowBackground)
    }

    private var keyAuthorizationHint: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("This Mac authenticates to the remote Bromure by SSH key. If the remote has remote access enabled, authorize this Mac's key on it:")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Text(authorizeCommand)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(3)
                    .truncationMode(.middle)
                    .padding(8)
                    .background(Color(nsColor: .textBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(authorizeCommand, forType: .string)
                }
            }
            Text("Enable remote access on the remote with: bromure-ac remote enable")
                .font(.caption).foregroundStyle(.tertiary)
        }
        .frame(maxWidth: 460)
        .padding(.top, 4)
    }

    private var authorizeCommand: String {
        "bromure-ac remote key add '\(controller.clientPublicKey ?? "<generating key…>")'"
    }
}

/// Over the last mirrored content while an established link is down for a
/// transport reason: the sidebar and the stage stay readable (dimmed a touch)
/// and a small banner says it's coming back. The mirror redials on its own;
/// nothing here needs the user. NON-BLOCKING: the window keeps taking clicks
/// and keys (its hosting view passes every event through), so a link that
/// recovers in a few seconds never made the user click back into their work.
/// When the link is merely slow (high latency, or polls struggling without
/// the link having gone quiet), it shows only a calm "Slow connection" pill
/// with the measured numbers — no dim.
struct RemoteReconnectingView: View {
    @Bindable var controller: RemoteHostController

    /// A cloud environment that starts or sleeps behind what is shown, or a
    /// server starting for something asked of it. No date: asleep.
    private var cloudBanner: (starting: (date: Date?, note: String)?, Bool)? {
        let before = NSLocalizedString("What you see is from before; it picks up again on its own.", comment: "cloud")
        switch controller.linkPresentation {
        case .cloud(.asleep): return (nil, true)
        case .cloud(.answer(.starting(let d))): return ((d, before), true)
        case .live:
            if case .starting(let d)? = controller.cloud?.link.notice { return ((d, ""), true) }
            return nil
        default: return nil
        }
    }

    private var hostLabel: String {
        controller.host.displayLabel
    }

    var body: some View {
        ZStack(alignment: .top) {
            if let c = cloudBanner {
                HStack(spacing: 10) {
                    if let ready = c.starting {
                        ProgressView().controlSize(.small)
                        CloudStatusView.StartingText(ready: ready.date, alignment: .leading, note: ready.note)
                    } else {
                        Image(systemName: "moon.zzz").foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(NSLocalizedString("Asleep", comment: "cloud")).font(.system(size: 13, weight: .semibold))
                            Text(NSLocalizedString("What you see is from before. It wakes when you use it.", comment: "cloud"))
                                .font(.system(size: 11)).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(maxWidth: 420)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08)))
                .shadow(color: .black.opacity(0.12), radius: 10, y: 3)
                .padding(.top, 18)
            }
            if controller.linkPresentation == .reconnecting {
                Color.platformWindowBackground.opacity(0.25)
                    .allowsHitTesting(false)
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(format: NSLocalizedString("Reconnecting to %@…", comment: "fat client link"),
                                    hostLabel))
                            .font(.system(size: 13, weight: .semibold))
                        Text(NSLocalizedString("The connection dropped. What you see is from just before; it picks up again on its own.", comment: "fat client link"))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if !controller.linkReadout.isEmpty {
                            Text(controller.linkReadout)
                                .font(.system(size: 10).monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(maxWidth: 420)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08)))
                .shadow(color: .black.opacity(0.12), radius: 10, y: 3)
                .padding(.top, 18)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .allowsHitTesting(false)
    }
}

/// An overlay hosting view that never takes an event: everything under it
/// (the mirrored sidebar, terminals, composers) keeps working.
final class PassthroughHostingView<Content: View>: NSHostingView<Content> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

// MARK: - Remote window toolbar (per-selected-VM controls + IP)

/// The remote window's trailing toolbar cluster — the fat-client counterpart
/// of `UnifiedToolbarBar`, same buttons in the same order (Fusion, files,
/// reboot, settings, pop-out, browser + file-pane toggles) so a mirrored VM
/// looks and drives exactly like a local one, plus the remote-only network
/// tunnel toggle. The Docker dashboard opens from the sidebar, like local.
/// Feeds a beautified view from a mirrored REMOTE workspace: runs the same
/// transcript-tail + type commands the local provider does, but over the SSH
/// tunnel via `RemoteHostController.guestExec`. The active tab is read from the
/// mirrored roster each call, so a remote tab switch is followed automatically.
@MainActor
final class RemoteTranscriptProvider: BeautifiedTranscriptProvider {
    var modHostID: UUID { controller.host.id }
    let accent: Color
    private let controller: RemoteHostController
    private let workspaceID: Profile.ID
    /// The tmux window this chat is FOR. The mirrored roster's active tab
    /// is what the guest reports, a poll behind and shared with whoever
    /// else drives the machine — reading it made two sessions on one
    /// machine show the same transcript. nil: follow the active tab (a
    /// plain workspace mount, no session on stage).
    private let windowIndex: Int?
    /// The session in that window when the chat was made: window indices
    /// are reused — a session closed, the next one's tab took its number.
    private let sessionID: UUID?

    init(controller: RemoteHostController, workspaceID: Profile.ID, windowIndex: Int? = nil,
         sessionID: UUID? = nil, accent: Color, background: Bool = false) {
        self.controller = controller
        self.background = background
        self.workspaceID = workspaceID
        self.windowIndex = windowIndex
        self.sessionID = sessionID
        self.accent = accent
    }

    /// Over the tunnel every byte counts: reuse what was downloaded, and take
    /// a smaller first window (scrolling up loads the rest).
    /// Per session, not only per window: keyed by the window alone, a new
    /// session in a reused window opened on the previous one's downloaded
    /// conversation — a Codex for its first half-minute, until it writes
    /// a rollout of its own.
    var historyCacheKey: String? {
        windowIndex.map { "\(controller.host.id.uuidString):\(workspaceID.uuidString):\($0)"
            + (sessionID.map { ":\($0.uuidString)" } ?? "") }
    }
    var historyBytesHint: Int? { 1_500_000 }
    /// The last page first: even 1.5 MB is many seconds over a slow link.
    var firstReadBytesHint: Int? { BeautifiedSessionModel.firstPageBytes }

    /// The bound window while the roster still lists it (gone = nothing to
    /// read, not somebody else's tab), else the workspace's active tab.
    func activeTabIndex() -> Int? {
        guard let tabs = controller.tabsModel(for: workspaceID) else { return nil }
        if let w = windowIndex {
            return tabs.tabs.contains { $0.index == w } ? w : nil
        }
        return tabs.activeTab?.index
    }

    private var boundTab: TabsModel.Tab? {
        guard let tabs = controller.tabsModel(for: workspaceID) else { return nil }
        if let w = windowIndex { return tabs.tabs.first { $0.index == w } }
        return tabs.activeTab
    }

    /// Read for a chat nobody is looking at (a preload, a chat kept warm off
    /// stage): it waits while the chat on screen reads (`BulkLanePriority`).
    private(set) var background: Bool

    func noteBackground(_ on: Bool) { background = on }

    func execGuest(_ command: String, timeout: Int) async -> String? {
        let controller = controller, workspaceID = workspaceID
        if background {
            // Cancelled meanwhile (the chat reopened or gone): no read. The
            // transport runs detached, so a request sent now would cross the
            // lane whatever became of its reader.
            guard (try? await controller.bulkPriority.waitForQuiet()) != nil else { return nil }
            // Brought on stage while it waited: the user's read now.
            if background {
                return try? await GuestPriority.$current.withValue(.background) {
                    try await controller.guestExec(workspaceID, command: command, timeout: timeout)
                }
            }
        }
        return await controller.bulkPriority.foreground {
            try? await controller.guestExec(workspaceID, command: command, timeout: timeout)
        }
    }

    func execGuestResult(_ command: String, timeout: Int) async -> Result<String, Error> {
        // Off screen: as `execGuest` (waits for a quiet lane), without the why.
        if background {
            if let out = await execGuest(command, timeout: timeout) { return .success(out) }
            return .failure(NoAnswer())
        }
        let controller = controller, workspaceID = workspaceID
        return await controller.bulkPriority.foreground { () async -> Result<String, Error> in
            do { return .success(try await controller.guestExec(workspaceID, command: command, timeout: timeout)) }
            catch { return .failure(error) }
        }
    }

    func typeRemotely(_ target: PaneTarget, _ text: String) async -> RemoteTypeResult {
        await controller.typeIntoPane(workspaceID, target: target, text: text)
    }

    func guestFileOp(_ op: [String: Any]) async -> [String: Any]? { try? await fileOp(op) }
    func fileOp(_ op: [String: Any]) async throws -> [String: Any] {
        let controller = controller, workspaceID = workspaceID
        // A long copy isn't what background reads step aside for: they'd
        // wait for all of it.
        if op["op"] as? String == "write" {
            return try await controller.guestFileOp(workspaceID, op: op, timeout: FolderUpload.seconds(for: op))
        }
        return try await controller.bulkPriority.foreground { () async -> Result<[String: Any], Error> in
            do { return .success(try await controller.guestFileOp(workspaceID, op: op, timeout: FolderUpload.seconds(for: op))) }
            catch { return .failure(error) }
        }.get()
    }

    /// Working — unless the server says the session is asking the user
    /// something (its card is up there): the mirror read "Scheming…" under
    /// a hook status that never left "working" while the server said
    /// "Needs you".
    func isWorking() -> Bool {
        guard let tab = boundTab, tab.agentStatus == .working else { return false }
        return controller.sessionStore.session(profileID: workspaceID, windowIndex: tab.index)?
            .awaitingAnswer != true
    }

    /// The server workspace's shared folders by their guest mounts, so the
    /// mirror shows `~/cc-demo/NOTES.md` where the server's own chat does —
    /// not `/mnt/bromure-share-1/NOTES.md`. Read from the mirrored profile.
    var guestPathNames: [String: String] {
        guard let p = controller.profile(for: workspaceID) else { return [:] }
        return GuestSharePaths.names(mountNames: SessionDisk.sharedFolders(p.folderPaths).map(\.mountName))
    }

    func isWorking(window w: Int) -> Bool? {
        guard let tab = controller.tabsModel(for: workspaceID)?.tabs.first(where: { $0.index == w })
        else { return nil }
        return tab.agentStatus == .working
    }

    /// The session's window on the server, by the id its probe stamped and
    /// the markers the tab carries — never just the index.
    func paneTarget(window w: Int) -> PaneTarget {
        let tab = controller.tabsModel(for: workspaceID)?.tabs.first { $0.index == w }
        let s = controller.sessionStore.session(profileID: workspaceID, windowIndex: w)
        return .chat(window: w, windowID: s?.windowID, display: s?.launchDisplay ?? tab?.display,
                     worktree: tab?.worktreeBranch,
                     alsoDisplay: controller.listModel.machineIDs.contains(workspaceID) ? s?.title : nil)
    }

    /// The Kimi session the server pinned for the session in this tab: its
    /// own journal, never the folder's newest (two Kimi tabs in one folder).
    func transcriptPin(window w: Int) -> TranscriptPin {
        let s = controller.sessionStore.session(profileID: workspaceID, windowIndex: w)
        return controller.sessionStore.chatTranscriptPin(for: s, profileID: workspaceID)
    }
}

struct RemoteToolbarBar: View {
    @Bindable var model: SessionListModel
    let controller: RemoteHostController
    let onReboot: (Profile.ID) -> Void
    let onTrace: (Profile.ID) -> Void
    let onSettings: (Profile.ID) -> Void
    let onDetach: (Profile.ID) -> Void
    let onToggleFusion: (Profile.ID, Bool) -> Void
    let onToggleBrowser: () -> Void
    let onToggleFilePane: () -> Void
    let onToggleTunnel: () -> Void
    let onToggleBeautified: (Profile.ID) -> Void
    let onKeySettings: (Profile.ID) -> Void
    /// Sessions-first (a server with the home): the Linux pill — a session's
    /// terminal tab, and from that tab the session again.
    var onToggleLinux: () -> Void = {}
    /// The machine's dashboard (the machine menu's "Machine Details").
    var onDetails: ((Profile.ID) -> Void)? = nil
    /// The Sandbox drawer (the shield): the host's blocks and proposals.
    var onTogglePolicyDrawer: () -> Void = {}
    /// The session hosted by a machine's tmux window, if any (profile, window
    /// index): decides whether a terminal on stage offers the way back.
    var sessionForTab: (Profile.ID, Int) -> UUID? = { _, _ in nil }

    /// The machine the bar acts on: with a session on stage, that
    /// session's own machine (the gear then edits it, asleep or not) —
    /// not whichever machine was selected last.
    private var entry: SessionListModel.VMEntry? {
        let id = (model.sessionsFirst && model.selectedSessionID != nil)
            ? (model.selectedSessionProfileID ?? model.selectedID) : model.selectedID
        return model.entries.first { $0.id == id }
    }
    /// A session is on stage: the machine-level controls belong to the
    /// machine's own tabs.
    private var sessionOnStage: Bool {
        model.sessionsFirst && (model.selectedSessionID != nil || model.newSessionSelected)
    }
    private var showMachineControls: Bool { !sessionOnStage }
    /// A session whose machine isn't running: its name still leads to the settings.
    private var restingMachine: SessionListModel.ProfileRow? {
        guard entry == nil, model.sessionsFirst, model.selectedRoomID == nil, !model.stageHasNoMachine,
              model.selectedSessionID != nil, let pid = model.selectedSessionProfileID else { return nil }
        return model.profileRows.first { $0.id == pid }
    }
    /// The terminal on stage hosts a session: offer the way back to it.
    private var terminalHostsSession: Bool {
        guard model.sessionsFirst, !sessionOnStage, let entry, let tab = entry.model.activeTab else { return false }
        return sessionForTab(entry.id, tab.index) != nil
    }

    private var tunnelHelp: String {
        switch controller.tunnelState {
        case "active":           NSLocalizedString("Direct network access to the remote's VMs is ON — click to turn off", comment: "network-tunnel toolbar toggle tooltip when active")
        case "waiting-approval": NSLocalizedString("Waiting for approval in System Settings › Login Items…", comment: "network-tunnel toolbar toggle tooltip while awaiting approval")
        case "waiting-subnet":   NSLocalizedString("Waiting for the remote to report its workspace subnet (start a workspace) — click to cancel", comment: "network-tunnel toolbar toggle tooltip while no subnet is known yet")
        case "failed":           NSLocalizedString("Network tunnel failed — click to retry", comment: "network-tunnel toolbar toggle tooltip after failure")
        default:                 NSLocalizedString("Enable direct network access to the remote's VMs (192.168.x.x from any local app)", comment: "network-tunnel toolbar toggle tooltip when off")
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            Spacer(minLength: 0)
            HeaderIcon(system: controller.tunnelState.hasPrefix("waiting")
                           ? "network.badge.shield.half.filled"
                           : (controller.tunnelState == "active"
                              ? "point.3.filled.connected.trianglepath.dotted"
                              : "point.3.connected.trianglepath.dotted"),
                       help: tunnelHelp,
                       active: controller.tunnelState == "active") { onToggleTunnel() }
            if let row = restingMachine {
                MachineMenu(name: row.name, accentHex: row.accentHex,
                            onSettings: { onSettings(row.id) },
                            onReboot: {}, onTrace: {}, onDetach: {},
                            onDetails: onDetails.map { f in { f(row.id) } },
                            running: false)
                keysPill(row.id)
            }
            // A room spans machines: nothing machine-specific in its bar.
            if model.selectedRoomID != nil, entry != nil, !model.stageHasNoMachine {
                HeaderIcon(system: "globe", help: "Show or hide the agentic browser (⌃⌘B)",
                           active: model.browserPaneOpen) { onToggleBrowser() }
                HeaderIcon(system: "sidebar.right", help: "Show or hide the Files pane (⌃⌘E)",
                           active: model.filePaneOpen) { onToggleFilePane() }
            }
            if model.selectedRoomID == nil, let entry, !model.stageHasNoMachine,
               !(model.sessionsFirst && model.newSessionSelected) {
                if showMachineControls {
                    FusionToggle(model: entry.model) { on in onToggleFusion(entry.id, on) }
                    // Sessions-first has no terminal/chat flip: a session is a
                    // chat (Linux for its terminal), a machine's tab a terminal.
                    if !model.sessionsFirst {
                        HeaderIcon(system: "doc.richtext",
                                   help: "Switch between the terminal and the beautified transcript view",
                                   active: model.beautifiedActive) { onToggleBeautified(entry.id) }
                    }
                }
                if model.sessionsFirst, model.selectedSessionID != nil {
                    LinuxPill(back: false, chat: model.sessionTerminalShown, action: onToggleLinux)
                } else if terminalHostsSession {
                    LinuxPill(back: true, action: onToggleLinux)
                }
                // Everything about the machine, in one labeled menu named for
                // it (which machine a session runs on is right there too).
                MachineMenu(name: entry.name, accentHex: entry.accentHex,
                            onSettings: { onSettings(entry.id) },
                            onReboot: { onReboot(entry.id) },
                            onTrace: { onTrace(entry.id) },
                            onDetach: { onDetach(entry.id) },
                            onDetails: onDetails.map { f in { f(entry.id) } },
                            ip: entry.model.ipAddress)
                keysPill(entry.id)
                PolicyDrawerButton(list: model, profileID: entry.id, machine: controller.securityMirrorKey) {
                    onTogglePolicyDrawer()
                }
                HeaderIcon(system: "globe", help: "Show or hide the agentic browser (⌃⌘B)",
                           active: model.browserPaneOpen) { onToggleBrowser() }
                HeaderIcon(system: "sidebar.right", help: "Show or hide the Files pane (⌃⌘E)",
                           active: model.filePaneOpen) { onToggleFilePane() }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
    }

    @ViewBuilder private func keysPill(_ id: Profile.ID) -> some View {
        if !model.machineIDs.contains(id) {
            SessionKeysPill(model: controller.keys, id: id, onSettings: onKeySettings, onRestart: onReboot)
        }
    }
}

@MainActor
final class RemoteToolbarDelegate: NSObject, NSToolbarDelegate {
    static let itemID = NSToolbarItem.Identifier("io.bromure.ac.remote.controls")
    /// The "Sending…" cue, left of the controls: in the toolbar only while
    /// something is on its way, so the controls keep the trailing edge and
    /// no empty bubble shows beside them.
    static let sendingID = NSToolbarItem.Identifier("io.bromure.ac.remote.sending")
    private let rootView: AnyView
    private let sendingView: AnyView?
    init(rootView: AnyView, sendingView: AnyView? = nil) {
        self.rootView = rootView
        self.sendingView = sendingView
    }

    func toolbarDefaultItemIdentifiers(_ t: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, Self.itemID]
    }
    func toolbarAllowedItemIdentifiers(_ t: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, Self.sendingID, Self.itemID]
    }
    func toolbar(_ t: NSToolbar,
                 itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        if id == Self.sendingID, let sendingView {
            let item = NSToolbarItem(itemIdentifier: id)
            let host = NSHostingView(rootView: sendingView)
            host.translatesAutoresizingMaskIntoConstraints = false
            host.heightAnchor.constraint(equalToConstant: 28).isActive = true
            item.view = host
            return item
        }
        guard id == Self.itemID else { return nil }
        let item = NSToolbarItem(itemIdentifier: id)
        let host = NSHostingView(rootView: rootView)
        host.translatesAutoresizingMaskIntoConstraints = false
        let container = NSView()
        container.addSubview(host)
        NSLayoutConstraint.activate([
            container.heightAnchor.constraint(equalToConstant: 28),
            container.widthAnchor.constraint(greaterThanOrEqualToConstant: 260),
            host.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            host.topAnchor.constraint(equalTo: container.topAnchor),
            host.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        item.view = container
        item.visibilityPriority = .high
        return item
    }
}

// MARK: - Fat-client mirror window

/// A room stage over a remote server's mirror: its rooms and sessions,
/// chats built like the window's own (RemoteTranscriptProvider over the
/// tunnel), room verbs sent to the server.
@MainActor
final class RemoteRoomBackend: RoomStageBackend {
    private weak var window: RemoteHostWindow?
    private let fallback = AgentRoomStore(mirror: true)
    init(_ window: RemoteHostWindow) { self.window = window }

    var roomStore: AgentRoomStore { window?.controller.roomStore ?? fallback }
    var roomSessions: [AgentSession] { window?.controller.sessionStore.sessions ?? [] }

    func chatKey(for s: AgentSession) -> String? {
        guard let c = window?.controller, let w = s.windowIndex, !s.hasEnded,
              SessionHome.liveTabPosition(for: s, in: c.listModel) != nil,
              SessionHome.bucket(for: s, in: c.listModel) != .ended else { return nil }
        switch c.runState(for: s.profileID) {
        case .running, .booting: return "\(s.profileID.uuidString)#\(w)"
        default: return nil
        }
    }

    func makeChat(for s: AgentSession) -> BeautifiedSessionModel? {
        guard let w = s.windowIndex else { return nil }
        // The session's own agent, not the workspace's default.
        window?.hintSessionTool(s.tool, profileID: s.profileID, window: w)
        return window?.makeRemoteChatModel(id: s.profileID, window: w, session: s.id)
    }

    func startSwitchboard(_ room: AgentRoom) {
        guard let c = window?.controller else { return }
        Task { @MainActor in await c.roomCommand(room.id, "switchboard") }
    }

    func wake(_ s: AgentSession, with text: String) {
        window?.controller.sessionCommand(s.id, "resume", body: ["message": text])
    }

    func restingTranscript(for s: AgentSession, ended: Bool) async -> Data? {
        // A fresh read from the server (its cached copy merged with the live
        // file); the copy this client already downloaded when that fails.
        guard let c = window?.controller else { return nil }
        if let fresh = await c.fetchSessionTranscript(s.id) { return fresh }
        return c.cachedTranscript(s.id)
    }

    func peerMentions(for s: AgentSession) -> [PeerMention] {
        guard let c = window?.controller else { return [] }
        return PeerMention.candidates(c.sessionStore.sessions, excluding: s.id,
                                      workspace: { c.profile(for: $0)?.name ?? "" })
    }

    func assignNickname(_ id: UUID, _ nick: String) {
        window?.controller.sessionCommand(id, "nickname", body: ["nickname": nick])
    }

    func checkNickname(_ id: UUID, _ nick: String) -> AgentSessionStore.NicknameVerdict {
        window?.controller.sessionStore.checkNickname(id, nick) ?? .ok
    }

    func setNickname(_ id: UUID, _ nick: String, reclaim: Bool) -> String? {
        window?.controller.sessionCommand(id, "nickname", body: ["nickname": nick, "reclaim": reclaim])
        return nil
    }

    func setLayout(_ room: UUID, _ layout: String) {
        guard let c = window?.controller else { return }
        // At once on the mirror (the next poll confirms), and on the server.
        c.roomStore.setLayout(room, layout)
        Task { @MainActor in await c.roomCommand(room, "layout", body: ["layout": layout]) }
    }
}

/// The fat-client window for one remote host. Reuses the EXACT same
/// `SessionSidebar` and `GridStageView` the local window uses, driven by a
/// `RemoteHostController`, so a remote bromure-ac renders 1:1. The stage shows
/// the mirrored grid, or a selected workspace's terminal — both attaching over
/// the SSH tunnel via `__attach-window --remote`.
@MainActor
final class RemoteHostWindow: NSWindow {
    /// Views painted the canvas colour, repainted when the appearance
    /// changes (a CGColor resolved once stays light in a dark window).
    private var canvasViews: [WeakView] = []
    private var appearanceObservation: NSKeyValueObservation?
    private struct WeakView { weak var view: NSView? }

    private func paintCanvas(_ v: NSView) {
        canvasViews.append(WeakView(view: v))
        effectiveAppearance.performAsCurrentDrawingAppearance {
            v.layer?.backgroundColor = NSColor.acCanvas.cgColor
        }
        guard appearanceObservation == nil else { return }
        appearanceObservation = observe(\.effectiveAppearance) { [weak self] _, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.effectiveAppearance.performAsCurrentDrawingAppearance {
                    for w in self.canvasViews { w.view?.layer?.backgroundColor = NSColor.acCanvas.cgColor }
                }
            }
        }
    }

    let controller: RemoteHostController

    private let stage = NSView()
    /// Under the stage: what shows while nothing occupies it (see
    /// RemoteStagePlaceholderView).
    private lazy var stagePlaceholder = NSHostingView(
        rootView: RemoteStagePlaceholderView(controller: controller))
    private var sidebarHost: NSHostingView<SessionSidebar>!
    private var statusHost: NSHostingView<RemoteConnectionStatusView>!
    /// The "Reconnecting…" layer over sidebar + stage (see RemoteReconnectingView).
    private var reconnectHost: PassthroughHostingView<RemoteReconnectingView>!
    private var gridView: GridStageView?
    private var termControllers: [Profile.ID: TerminalSessionController] = [:]
    private var mountedTermView: TerminalSurfaceView?
    private var shownWorkspace: Profile.ID?
    private var shownWindowIndex: Int?
    /// Beautified transcript view (the desktop-app look), optionally mounted in
    /// place of the terminal for the shown workspace. Same feature as the local
    /// window; fed over the tunnel via `RemoteTranscriptProvider`.
    private var viewMode: SessionViewMode =
        UserDefaults.standard.bool(forKey: "ui.beautifiedTranscript") ? .beautified : .terminal
    private var mountedBeautifiedHost: NSHostingView<BeautifiedSessionView>?
    private var beautifiedModel: BeautifiedSessionModel?
    private var beautifiedWorkspace: Profile.ID?
    /// The tmux window index the mounted beautified host is showing. The model
    /// re-targets the workspace's active tab, so a switch to a *different* tab
    /// rebuilds the host — reusing it would show the previous tab's transcript
    /// until the next poll (the stale/blank flash a toggle worked around).
    private var beautifiedTabIndex: Int?
    /// The session the mounted chat is for (`beautifiedTabIndex` alone is
    /// reused by the next session to open in that window).
    private var beautifiedSessionID: UUID?
    /// Boot "dive screen" overlaid on the stage while the shown workspace's VM
    /// boots and its tmux roster hasn't landed yet — the same cue the native
    /// window shows, so a reboot/base-image reset over the fat client reads as
    /// "working", not a stall. Removed the instant the roster arrives.
    private let bootCueModel = BootOverlayModel()
    private var bootCueHost: NSHostingView<BootAnimationView>?
    private var bootCueWorkspace: Profile.ID?

    // Window chrome (fat-client counterparts of the local window's
    // decorations): toolbar (IP pill + controls), VM dashboard for
    // off/suspended workspaces, docker dashboard, file-explorer pane, and
    // per-VM file-browser (transfer) windows.
    private var toolbarDelegate: RemoteToolbarDelegate?
    private var dashboardHost: NSHostingView<VMDashboardView>?
    private var shownDashboard: (id: Profile.ID, state: SessionListModel.RunState)?
    private var dockerHost: NSHostingView<DockerDashboardView>?
    private var dockerShownFor: Profile.ID?
    private var kubeHost: NSHostingView<KubeDashboardView>?
    private var kubeShownFor: UUID?
    private var kubeSheetWindow: NSWindow?
    private var registryHost: NSHostingView<KubeRegistryDashboardView>?
    private var registryShownFor: UUID?
    private let fileExplorerModel = FileExplorerModel()
    private var filePaneHost: NSHostingView<FileExplorerPane>!
    private var filePaneWidthConstraint: NSLayoutConstraint!
    private var filePaneResizeHandle: SidebarResizeHandle?
    private var filePaneOpen = false
    /// Preferred (expanded) file-pane width — restored on open, persisted at
    /// drag-end. Mirrors the local window's resizable file pane.
    private var expandedFilePaneWidth: CGFloat = 340
    private static let filePaneMinWidth: CGFloat = 200
    private static let filePaneMaxWidth: CGFloat = 1000
    private static let filePaneWidthKey = "ac.remote.filePaneWidth"

    // Sessions-first home (mirrored from a server that has it): the header
    // strip above the stage, the session surfaces on the stage, and what
    // the mirror needs to show a session's tab as its chat.
    private let sessionHeaderSlot = NSView()
    private var sessionHeaderHost: NSHostingView<SessionHeaderView>?
    private var sessionHeaderHeight: NSLayoutConstraint!
    private var sessionOverlayHost: NSView?
    private(set) var selectedSessionID: UUID?
    /// The room on stage (its grid of the server's sessions).
    private var roomController: RoomStageController?
    private var sessionPresentationKey: String?
    /// A session just started here: select it as soon as the mirror has it.
    private var pendingSelectSessionID: UUID?
    private var didShowSessionsHome = false
    /// "profile:window" of tabs that are sessions — beautified even when the
    /// roster label reads "bash" (agents under an interpreter).
    private var sessionAgentWindows: Set<String> = []
    private var sessionToolHints: [String: String] = [:]
    /// A room cell's chat: name it after the session's agent.
    func hintSessionTool(_ tool: Profile.Tool, profileID: Profile.ID, window w: Int) {
        sessionToolHints["\(profileID.uuidString):\(w)"] = tool.rawValue
    }
    /// A session's opening message, echoed into its chat the moment it
    /// mounts (once per session) — no blank wait for the first transcript.
    private var sessionSeeds: [String: String] = [:]
    private var seededSessions: Set<UUID> = []
    /// The (session, batch of changes) the Files pane last popped up for —
    /// see `revealChangedFiles`.
    private var revealedChangesKey: String?
    /// While a session is on stage: chat, or its terminal if the user chose
    /// that (`SessionTerminalPreference`); a machine's tab: the terminal —
    /// never the app-wide default.
    private var sessionViewMode: SessionViewMode?
    private static let sessionHeaderHeightValue: CGFloat = 66

    // Resizable sidebar (fat-client counterpart of the local window's
    // drag-to-resize divider). Width is user-adjustable and persisted.
    private var sidebarWidthConstraint: NSLayoutConstraint!
    private var sidebarResizeHandle: SidebarResizeHandle?
    private static let sidebarMinWidth: CGFloat = 160
    private static let sidebarMaxWidth: CGFloat = 520
    private static let sidebarDefaultWidth: CGFloat = 264
    private static let sidebarWidthKey = "ac.remote.sidebarWidth"
    private static let sidebarCollapsedKey = "ac.remote.sidebarCollapsed"
    // Collapse-to-rail (mirrors the local window): dragging the handle below
    // `sidebarMinWidth` snaps to a hierarchy-less icon rail; dragging back past
    // the minimum expands to `expandedSidebarWidth`.
    private var sidebarCollapsed = false
    private var expandedSidebarWidth: CGFloat = 240
    private static let sidebarRailWidth: CGFloat = 44
    /// Per-workspace settings editors (the pill's gearshape) — same
    /// `ProfileEditorView` as local, saving over the tunnel — and each one's
    /// firewall edits, in force on the host as made: kept by a save, put
    /// back by any other close, which also forgets the window.
    private var settingsSessions: [Profile.ID: SettingsWindowSession] = [:]
    /// The full profile the settings editor opened with, so a save can diff it
    /// and prompt to restart when a VM-baked field (network, memory, mounts, …)
    /// changed — the remote applies those only on a fresh launch.
    private var settingsOriginals: [Profile.ID: Profile] = [:]
    /// The pane last asked for per workspace while its editor loads: of two
    /// opens in flight, the one that finishes last builds the editor, and it
    /// must be on the later click's pane, not its own.
    private var settingsRequestedPane: [Profile.ID: EditorCategory] = [:]
    /// Editor loads under way per workspace: a failed one leaves the pane to
    /// one still loading, which builds the editor on it.
    private var settingsLoads: [Profile.ID: Int] = [:]
    /// A settings save still resolving, by workspace (its window may be
    /// closed already): a reopen waits for it, so the new editor reads what
    /// the save left in force and the old save can't touch the new window.
    private var settingsSaves: [Profile.ID: Task<[String: Any], Error>] = [:]
    /// The Trace Inspector (MITM proxy logs) — the same `TraceInspectorView` the
    /// local window opens, backed by a `RemoteTraceStore` that fetches the
    /// remote's records + decrypted bodies over the tunnel. One per host window.
    private var traceInspectorWindow: NSWindow?
    private var remoteTraceStore: RemoteTraceStore?
    /// The "+" new-workspace editor — creates on the remote (`POST /profiles`).
    private var newWorkspaceWindow: NSWindow?
    /// The automation editor window — creates/edits on the remote
    /// (`POST /automations`).
    private var automationWindow: NSWindow?
    /// Popped-out workspace windows (the pill's pop-out) — an extra live view
    /// of the mirrored terminal; each owns its own attach controller.
    private var popOutWindows: [Profile.ID: NSWindow] = [:]
    private var popOutControllers: [Profile.ID: TerminalSessionController] = [:]
    /// The registration-login terminal window (the remote throwaway VM), and
    /// its attach controller. Only one registration runs at a time.
    private var registrationTerminalWindow: NSWindow?
    private var registrationTerminalController: TerminalSessionController?
    /// The flow, not the user, is closing the sign-in window (the run
    /// ended): no cancel to send.
    private var registrationTerminalClosedByFlow = false

    // Browser pane (fat-client): a local Chromium VM per remote workspace whose
    // page traffic is tunneled to the remote subnet via the SOCKS forwarder.
    private var browserPaneHost: NSView!
    private var browserWidthConstraint: NSLayoutConstraint!
    private var browserResizeHandle: SidebarResizeHandle?
    /// Last user-chosen browser-pane width, restored the next time it opens.
    private var expandedBrowserWidth: CGFloat = 0
    private var browserControllers: [Profile.ID: WorkspaceBrowserController] = [:]
    private var browserModels: [Profile.ID: BrowserPaneModel] = [:]
    /// Relays the remote agent's browser MCP to the local pane's browser.
    private var browserRelays: [Profile.ID: any BrowserRelay] = [:]
    private var browserOpen: Set<Profile.ID> = []
    /// Sessions whose browser pane is open, with their machine: a session on
    /// stage has its own open/closed state (see the local window).
    private var browserOpenSessions: [UUID: Profile.ID] = [:]
    private var shownBrowser: Profile.ID?
    /// Test hook: auto-open the browser pane once a workspace is selected.
    private let autoBrowser = ProcessInfo.processInfo.environment["BROMURE_FATCLIENT_BROWSER"] != nil
    /// True while a `/debug/fatclient` action is being serviced synchronously on
    /// the main thread. Suppresses interactive modals (e.g. the VPN offer) that
    /// would otherwise block the debug HTTP handler — which runs `debugPerform`
    /// under `DispatchQueue.main.sync` — with nobody to dismiss them on CI.
    private var debugDriving = false
    private var lastRevision = -1
    private var refreshTimer: Timer?
    /// Test hook: name of a workspace to auto-select once it's running (mounts
    /// its remote terminal in the stage without needing a curated grid).
    private let autoSelectName = ProcessInfo.processInfo.environment["BROMURE_FATCLIENT_SELECT"]
    private var didAutoSelect = false
    /// Test hook: comma-separated pill actions ("settings", "popout", "files")
    /// fired 2s after the auto-selected workspace mounts — drives the toolbar
    /// headlessly for E2E.
    private let autoActions = ProcessInfo.processInfo.environment["BROMURE_FATCLIENT_ACTION"]

    /// A slow link is said in the title bar ("Slow connection · request RTT
    /// …") — an overlay pill sat on the session header. Re-armed on every
    /// change of the controller's link state.
    /// "Sending…" left of the toolbar's controls while something the user
    /// sent is still on its way past a beat. A trailing title-bar accessory
    /// held its width even when empty and pushed the controls off the edge.
    private func observeSending() {
        withObservationTracking {
            updateSendingItem()
        } onChange: { [weak self] in
            DispatchQueue.main.async { self?.observeSending() }
        }
    }

    private func updateSendingItem() {
        guard let tb = toolbar else { return }
        let oldest = controller.outgoing.values.min()
        let show = OutgoingIndicator.shows(oldest: oldest)
        let at = tb.items.firstIndex { $0.itemIdentifier == RemoteToolbarDelegate.sendingID }
        if show, at == nil {
            let controls = tb.items.firstIndex { $0.itemIdentifier == RemoteToolbarDelegate.itemID }
            tb.insertItem(withItemIdentifier: RemoteToolbarDelegate.sendingID, at: controls ?? tb.items.count)
        } else if !show, let at {
            tb.removeItem(at: at)
        }
        // Not yet a beat old: look again when it is (the send may end first).
        if let oldest, !show {
            let wait = OutgoingIndicator.delay - Date().timeIntervalSince(oldest)
            DispatchQueue.main.asyncAfter(deadline: .now() + max(wait, 0.01)) { [weak self] in
                self?.updateSendingItem()
            }
        }
    }

    private func observeLinkSubtitle() {
        withObservationTracking {
            let slow = controller.linkSlow && controller.linkPresentation != .reconnecting
            let readout = controller.linkReadout
            subtitle = slow
                ? NSLocalizedString("Slow connection", comment: "fat client link")
                    + (readout.isEmpty ? "" : " · " + readout)
                : ""
        } onChange: { [weak self] in
            DispatchQueue.main.async { self?.observeLinkSubtitle() }
        }
    }

    init(controller: RemoteHostController) {
        self.controller = controller
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 820),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered, defer: false)
        title = "Remote — \(controller.host.name)"
        isReleasedWhenClosed = false
        observeLinkSubtitle()
        buildLayout()
        buildToolbar()
        observeSending()
        showGrid()
        controller.watching = { [weak self] in self?.sessionsOnScreen ?? [] }
        controller.viewingWorkspaces = { [weak self] in self?.workspacesOnScreen ?? [] }
        controller.onSnapshotApplied = { [weak self] in
            self?.preloadNextChat()
            guard let self else { return }
            self.syncSessionsHome()
            self.refreshDashboardProfile()
            // Re-attempt the browser-MCP relay dial for the selected
            // workspace and any with an open/remembered browser: the
            // dial is guarded on a live VM, so a workspace selected
            // while OFF never got its relay when it later booted.
            // One whose VM is off goes, and is dialed anew once it runs: a
            // server that doesn't end the channel with the VM left a dead one
            // here for good, and one that does was asked
            // again ever more slowly, each time counting as use of it.
            if self.controller.connected {
                for id in Self.relaysOver(self.browserRelays.keys, state: self.controller.runState) {
                    self.browserRelays.removeValue(forKey: id)?.stop()
                }
            }
            if let sel = self.controller.listModel.selectedID { self.ensureBrowserRelay(sel) }
            for id in self.browserOpen { self.ensureBrowserRelay(id) }
        }
        controller.onTabsApplied = { [weak self] id, live in
            self?.reconcileSurfaces(for: id, liveWindows: live)
            // The roster landed → the VM is up; drop the boot dive screen for
            // the workspace on the stage.
            if let self, self.bootCueWorkspace == id, !live.isEmpty { self.hideBootCue() }
            // A live roster means the workspace's agent is up. Make sure the
            // browser-MCP relay is dialed NOW (idempotent), not only when the
            // user opens the pane — otherwise an agent's first `browser_*` tool
            // call has no relay to ride, so the server serves it against its own
            // (headless) browser and the tool hangs. With the relay up, the
            // request routes here and boots the local browser on demand.
            self?.ensureBrowserRelay(id)
        }
        controller.onWorkspaceRebooted = { [weak self] id in
            guard let self else { return }
            self.rebootBrowser(for: id)
            self.ensureBrowserRelay(id)
            // If the user is looking at this workspace's terminal, the VM just
            // went down and is booting again (e.g. a base-image reset/upgrade
            // they just approved) — re-show the boot dive screen so the reboot
            // reads as progress, not a frozen pane. Cleared when the fresh
            // roster lands (onTabsApplied).
            // Not over a live roster: that VM is up (its terminal is right
            // there), whatever the reboot guess said.
            if self.shownWorkspace == id, self.controller.tabsModel(for: id)?.rosterLive != true {
                self.showBootCue(for: id)
            }
        }
        controller.onBrowserSettingsChanged = { [weak self] id in
            self?.browserSettingsChanged(for: id)
        }
        controller.onAppearanceChanged = { [weak self] profile in
            self?.termControllers[profile.id]?.applyProfile(profile)
            self?.gridView?.applyAppearance(profile)
        }
        controller.onRegistrationTerminal = { [weak self] sid, provider in
            self?.showRegistrationTerminal(sessionID: sid, provider: provider)
        }
        controller.onRegistrationTerminalClosed = { [weak self] in
            self?.closeRegistrationTerminal()
        }
        controller.cloud?.windows = { [weak self] in self.map { [$0] + Array($0.popOutWindows.values) } ?? [] }
        controller.start()
        let t = Timer(timeInterval: 0.3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshStageIfNeeded() }
        }
        RunLoop.main.add(t, forMode: .common)
        refreshTimer = t
        // Holding ⌘ shows each session's ⌘1–9 number in the sidebar.
        flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            guard let self else { return event }
            let held = event.window === self
                && event.modifierFlags.intersection([.command, .shift, .option, .control]) == [.command]
            if held != self.controller.listModel.commandHeld { self.controller.listModel.commandHeld = held }
            return event
        }
        // A chat's "Changed N files" line: review that turn's files, if this
        // is the window in front.
        NotificationCenter.default.addObserver(forName: .bromureShowChanges, object: nil, queue: .main) { [weak self] note in
            let files = note.object as? [String]
            let from = note.userInfo?["session"] as? UUID
            let since = note.userInfo?["since"] as? Date
            MainActor.assumeIsolated {
                guard let self, self.isKeyWindow else { return }
                if let id = from ?? self.selectedSessionID, let s = self.controller.sessionStore.session(id),
                   SessionHome.hasFolder(s) {
                    self.sessionReviews.open(sessionID: id, files: files, since: since)
                } else {
                    self.setFilePaneOpen(true)
                }
            }
        }
    }

    override func close() {
        refreshTimer?.invalidate(); refreshTimer = nil
        clearDockerDashboard()
        clearKubeDashboard()
        clearRegistryDashboard()
        for s in Array(settingsSessions.values) { s.close() }
        settingsSessions.removeAll()
        traceInspectorWindow?.close()   // willClose → reapTraceInspector stops polling
        traceInspectorWindow = nil
        remoteTraceStore?.stop()
        remoteTraceStore = nil
        for id in Array(popOutWindows.keys) {
            popOutWindows[id]?.close()   // willClose → reapPopOut retires the controller
        }
        controller.stop()
        inbox.stop()
        for (_, m) in warmChats { m.stop() }
        warmChats.removeAll()
        warmChatOrder.removeAll()
        gridView?.retireAll()
        for (_, c) in termControllers { c.retireAll() }
        termControllers.removeAll()
        for (_, r) in browserRelays { r.stop() }
        browserRelays.removeAll()
        // Closing the mirror window discards its local browser VM(s): stop()
        // detaches the VM teardown (fine mid-session; quit awaits instead via
        // teardownBrowserVMsAwaiting before it gets here).
        for (_, c) in browserControllers { c.stop() }
        browserControllers.removeAll()
        super.close()
    }

    /// True while any of this mirror's workspaces owns a booted (or booting)
    /// local browser VM. Quit consults it alongside the local window's: the
    /// mirror's browser is a VZ VM in THIS process, so leaving it out took
    /// quit down the wrong path (QH-1).
    var hasRunningBrowserVMs: Bool {
        browserControllers.values.contains { $0.hasLiveVM }
    }

    /// Awaited teardown of every mirror browser VM, for the quit path. The
    /// caller bounds it (QuitDeadline) — a wedged `vm.stop` must not hold quit.
    func teardownBrowserVMsAwaiting() async {
        for (_, r) in browserRelays { r.stop() }
        browserRelays.removeAll()
        let controllers = Array(browserControllers.values)
        browserControllers.removeAll()
        browserOpen.removeAll()
        browserOpenSessions.removeAll()
        shownBrowser = nil
        guard !controllers.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            for c in controllers {
                group.addTask { @MainActor in await c.stopAndWait() }
            }
        }
    }

    /// ⌃⌘B toggles the browser pane, ⌃⌘E the file-explorer pane — mirroring
    /// the local window's shortcuts.
    /// Plain-⌘ workspace chords — the rich-client twin of the local window's
    /// `handleACShortcut` (UnifiedSessionWindow). ⌘T opens a new shell, ⌘W
    /// closes the shown window, ⌘1–9 switch the shown workspace's windows in
    /// sidebar order. Without this the chords fell through to the terminal and
    /// did nothing (the guest ignores them). Requires EXACTLY ⌘ so ⇧⌘T / ⌃⌘B
    /// stay with the handlers below.
    private func handleACShortcut(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        // ⌥⌘↑ / ⌥⌘↓: the previous / next session, as in the local window.
        if sessionsFirst, mods == [.command, .option], event.keyCode == 126 || event.keyCode == 125 {
            let ordered = SessionHome.sidebarOrder(controller.sessionStore.sessions,
                                                   rooms: controller.roomStore.rooms, in: controller.listModel)
            guard !ordered.isEmpty else { return false }
            let delta = event.keyCode == 125 ? 1 : -1
            let i = selectedSessionID.flatMap { id in ordered.firstIndex { $0.id == id } }
            let next = i.map { ($0 + delta + ordered.count) % ordered.count } ?? (delta > 0 ? 0 : ordered.count - 1)
            selectSession(ordered[next].id)
            return true
        }
        guard mods == [.command] else { return false }
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
        // ⌘⏎: pick the paused / finished session on stage back up.
        if chars == "\r", let id = selectedSessionID, let s = controller.sessionStore.session(id) {
            let bucket = SessionHome.bucket(for: s, in: controller.listModel)
            if bucket == .asleep || bucket == .ended {
                controller.sessionCommand(id, "resume")
                return true
            }
        }
        let fire = !event.isARepeat   // don't spawn/close on autorepeat
        // Sessions-first chords, as in the local window: ⌘N a new session;
        // ⌘1–9 the sidebar's sessions and ⌘W the session on stage (asked
        // first) while the chat is up — on a machine's terminal the tab
        // chords apply.
        if sessionsFirst {
            if chars == "n" {
                if fire { showNewSession() }
                return true
            }
            if selectedSessionID != nil || controller.listModel.newSessionSelected {
                if let n = Int(chars), (1...9).contains(n) {
                    let ordered = SessionHome.sidebarOrder(controller.sessionStore.sessions,
                                                           rooms: controller.roomStore.rooms, in: controller.listModel)
                    if fire, ordered.indices.contains(n - 1) { selectSession(ordered[n - 1].id) }
                    return true
                }
                if chars == "w" {
                    if fire, let id = selectedSessionID { confirmEndSession(id) }
                    return true
                }
            }
        }
        // The workspace the user is looking at — a selected session's own,
        // else a mounted terminal, else the dashboard, else the sidebar
        // selection (see `stageScope`).
        guard let id = workspaceInView else { return false }
        switch chars {
        case "t":
            if fire { newTab(in: id) }
            return true
        case "w":
            if fire, shownWorkspace == id, let idx = shownWindowIndex { controller.closeTab(id, index: idx) }
            return true
        default:
            guard let n = Int(chars), (1...9).contains(n),
                  let m = controller.tabsModel(for: id) else { return false }
            // ⌘1–9 follow the sidebar's row numbers (tree order, container tabs
            // excluded) — same ordering the local window uses.
            let ordered = worktreeDisplayOrdered(m.tabs).filter { $0.tab.containerID == nil }
            guard ordered.indices.contains(n - 1) else { return false }
            if fire {
                let tab = ordered[n - 1].tab
                controller.selectTab(id, index: tab.index)
                showWorkspace(id, window: tab.index)
            }
            return true
        }
    }

    /// After ⌘T creates a shell on the server, mount + focus the new window as
    /// soon as it surfaces in a /state poll (the create is async and the new
    /// window index isn't known until the roster refreshes). `notIn` is the set
    /// of window indices that existed before, so we pick the one that appeared.
    ///
    /// Only onto the stage it was asked from: the user who went elsewhere
    /// meanwhile (another machine's resting session, a dashboard, a room)
    /// kept that -- mounting the late tab over it left the other session
    /// selected beside this machine's terminal, and ⌘T, the Trace
    /// Inspector and the tab actions then meant the session's machine
    /// (Finding CWE-362, "Delayed remote tab opening can route the next New
    /// Tab to a different machine"). Shown, the new terminal takes the
    /// stage from any session there: it isn't that session's tab.
    private func showNewestTab(_ id: Profile.ID, notIn existing: Set<Int>) {
        let askedFrom = stageSnapshot
        Task { @MainActor in
            for _ in 0..<50 {   // ~5s; the roster polls ~every 0.75s
                guard Self.stillOnStage(askedFrom, now: stageSnapshot) else { return }
                if let fresh = controller.tabsModel(for: id)?.tabs
                    .map(\.index).filter({ !existing.contains($0) }).max() {
                    clearSessionStage()
                    showWorkspace(id, window: fresh)
                    return
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
    }

    /// What the user has on stage, as far as a late presentation cares.
    struct StageSnapshot: Equatable {
        var session: UUID?
        var room: UUID?
        var newSession: Bool
        var shown: Profile.ID?
        var dashboard: Profile.ID?
        /// The inbox went up since: a late tab doesn't take its place.
        var inbox = false
    }

    private var stageSnapshot: StageSnapshot {
        StageSnapshot(session: selectedSessionID, room: controller.listModel.selectedRoomID,
                      newSession: controller.listModel.newSessionSelected,
                      shown: shownWorkspace, dashboard: shownDashboard?.id,
                      inbox: controller.listModel.inboxSelected)
    }

    /// A late presentation still belongs: nothing was navigated to since.
    static func stillOnStage(_ asked: StageSnapshot, now: StageSnapshot) -> Bool { asked == now }

    override func sendEvent(_ event: NSEvent) {
        // Intercept the plain-⌘ chords before the keystroke reaches the guest
        // terminal (the earliest hook, like the local window's sendEvent).
        if event.type == .keyDown, handleACShortcut(event) { return }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
        // ⇧⌘I opens the Trace Inspector, scoped to the workspace in view (else all)
        // — the local window's shortcut, applied to the remote's traces.
        if mods == [.command, .shift], event.charactersIgnoringModifiers?.lowercased() == "i" {
            openTraceInspectorFromMenu()
            return true
        }
        if mods == [.command, .control] {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "b": toggleBrowser(for: nil); return true
            case "e": toggleFilePane(); return true
            case "k": toggleKeysPanel(nil); return true
            default: break
            }
        }
        // Plain-⌘ workspace chords (also handled in sendEvent; kept here for the
        // menu-key-equivalent dispatch path, mirroring the local window).
        if handleACShortcut(event) { return true }
        return super.performKeyEquivalent(with: event)
    }

    private func buildLayout() {
        guard let content = contentView else { return }
        let sidebar = makeSidebar()
        sidebarHost = NSHostingView(rootView: sidebar)
        // Native machines asking to join the server's fleet.
        fleetPrompter = FleetAdmissionPrompter(
            model: controller.listModel,
            hostName: { [weak self] in self.map { $0.controller.host.name.isEmpty ? $0.controller.host.address : $0.controller.host.name } },
            window: { [weak self] in self },
            act: { [weak self] id, action in self?.controller.fleetAction(id, action) })
        sidebarHost.translatesAutoresizingMaskIntoConstraints = false
        // Never let SwiftUI size the window: a long sidebar (or a chat) laid
        // out at full screen made its fitting height the window's minimum,
        // so after leaving full screen it could no longer shrink.
        sidebarHost.sizingOptions = []
        stage.translatesAutoresizingMaskIntoConstraints = false
        stage.wantsLayer = true
        // Clear: the placeholder underneath paints the themed canvas (and
        // "Connecting…" before the first snapshot). A black stage flashed
        // before every first render — a hosting view (the task board, the
        // sessions home) is transparent until SwiftUI has laid it out.
        stage.layer?.backgroundColor = NSColor.clear.cgColor
        stagePlaceholder.translatesAutoresizingMaskIntoConstraints = false
        stagePlaceholder.sizingOptions = []
        content.addSubview(sidebarHost)
        content.addSubview(stagePlaceholder)
        // The session header rides above the stage (height 0 until a
        // session is on stage), spanning the stage's width.
        sessionHeaderSlot.translatesAutoresizingMaskIntoConstraints = false
        sessionHeaderSlot.wantsLayer = true
        paintCanvas(sessionHeaderSlot)
        sessionHeaderSlot.isHidden = true
        content.addSubview(sessionHeaderSlot)
        content.addSubview(stage)
        // File-explorer pane sits between the stage and the browser pane;
        // width toggles 0 ↔ N (⌃⌘E / the toolbar's sidebar.right button).
        fileExplorerModel.execProvider = { [weak self] id, command, timeout in
            guard let self else { throw GuestExecError.vmNotRunning }
            return try await self.controller.guestExec(id, command: command, timeout: timeout)
        }
        fileExplorerModel.typeProvider = { [weak self] id, target, text in
            await self?.controller.typeIntoPane(id, target: target, text: text) ?? .unsupported
        }
        // Drag-out / drop-in over the tunnel's file channel, like the
        // remote file browser window.
        fileExplorerModel.fileOpProvider = { [weak self] id, op in
            guard let self else { throw GuestExecError.vmNotRunning }
            return try await self.controller.guestFileOp(id, op: op, timeout: FolderUpload.seconds(for: op))
        }
        let filePane = FileExplorerPane(
            model: fileExplorerModel, listModel: controller.listModel,
            onAutoSetOpen: { [weak self] open in
                // Sessions-first: the pane opens and closes by hand only.
                guard let self, !self.controller.listModel.sessionsFirst else { return }
                self.setFilePaneOpen(open)
            })
        let fpHost = NSHostingView(rootView: filePane)
        fpHost.translatesAutoresizingMaskIntoConstraints = false
        fpHost.clipsToBounds = true   // squish cleanly during open/close
        // Our width constraint is the ONLY size authority (an NSHostingView
        // otherwise adds a required min-width that beats the width-0 close).
        fpHost.sizingOptions = []
        filePaneHost = fpHost
        content.addSubview(fpHost)
        filePaneWidthConstraint = fpHost.widthAnchor.constraint(equalToConstant: 0)
        // High, not required: the chat's floor (StageSplit.chatFloor on the
        // stage) outranks both side panes, as in the local window.
        filePaneWidthConstraint.priority = .defaultHigh
        // The Grid takes the whole stage: the file pane folds while it's up
        // and comes back as it was (its open state is left alone).
        controller.listModel.onGridSelectedChange = { [weak self] grid in
            guard let self else { return }
            let open = self.filePaneOpen && !grid
            self.filePaneResizeHandle?.isHidden = !open
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                ctx.allowsImplicitAnimation = true
                self.filePaneWidthConstraint.animator().constant = open ? self.expandedFilePaneWidth : 0
                self.contentView?.layoutSubtreeIfNeeded()
            }
        }
        // Restore the persisted expanded width (used when the pane opens).
        let fpStored = UserDefaults.standard.double(forKey: Self.filePaneWidthKey)
        if fpStored >= Self.filePaneMinWidth { expandedFilePaneWidth = fpStored }
        // 8pt drag strip over the file pane's leading edge (browser↔file, or
        // terminal↔file when the browser is closed). Hidden while the pane is
        // closed. Mirrors the local window's filePaneResizeHandle.
        let fileHandle = SidebarResizeHandle()
        fileHandle.translatesAutoresizingMaskIntoConstraints = false
        fileHandle.isHidden = true
        content.addSubview(fileHandle)
        filePaneResizeHandle = fileHandle
        fileHandle.onResize = { [weak self] x in
            guard let self, self.filePaneOpen, let content = self.contentView else { return }
            let width = content.bounds.width - x
            if width < Self.filePaneMinWidth {
                self.setFilePaneOpen(false)
            } else {
                self.filePaneWidthConstraint.constant = min(Self.filePaneMaxWidth, width)
            }
        }
        fileHandle.onResizeEnd = { [weak self] in
            guard let self, self.filePaneOpen else { return }
            let w = self.filePaneWidthConstraint.constant
            guard w >= Self.filePaneMinWidth else { return }
            self.expandedFilePaneWidth = w
            UserDefaults.standard.set(w, forKey: Self.filePaneWidthKey)
        }
        // Pane order (left→right, matching the local window): terminal | web
        // browser | file explorer. The browser is the middle split; both right
        // panes animate width 0 ↔ N and the terminal stage fills the rest.
        let browser = NSView()
        browser.translatesAutoresizingMaskIntoConstraints = false
        browser.wantsLayer = true
        browser.layer?.backgroundColor = NSColor.black.cgColor
        browser.clipsToBounds = true   // squish cleanly during open/close
        content.addSubview(browser)
        browserPaneHost = browser
        browserWidthConstraint = browser.widthAnchor.constraint(equalToConstant: 0)
        browserWidthConstraint.priority = .defaultHigh
        // 8pt drag strip over the browser pane's leading edge (terminal↔browser
        // boundary), like the local window's browserPaneResizeHandle.
        let browserHandle = SidebarResizeHandle()
        browserHandle.translatesAutoresizingMaskIntoConstraints = false
        browserHandle.isHidden = true
        content.addSubview(browserHandle)
        browserResizeHandle = browserHandle
        browserHandle.onResize = { [weak self] x in
            guard let self, self.browserWidthConstraint.constant > 0,
                  let content = self.contentView else { return }
            // Browser's right edge is the file pane's left edge, so subtract the
            // file pane width (0 when closed) from the content right edge, then
            // the handle's x, to get the proposed browser width.
            let fileW = self.filePaneOpen ? self.filePaneWidthConstraint.constant : 0
            let width = content.bounds.width - fileW - x
            if width < Self.browserPaneCloseWidth {
                if let id = self.shownBrowser { self.setBrowserOpen(id, false) }
            } else {
                self.setBrowserWidth(self.clampBrowserWidth(width))
            }
        }
        browserHandle.onResizeEnd = { [weak self] in
            guard let self, self.browserWidthConstraint.constant >= Self.browserPaneMinWidth
            else { return }
            self.expandedBrowserWidth = self.browserWidthConstraint.constant
        }
        // 8pt drag strip over the sidebar's trailing edge (sidebar↔terminal
        // boundary), like the local window's sidebar resizeHandle. Dragging
        // under the minimum snaps to the icon rail (the drag handle IS the
        // collapse control), exactly like the local window.
        let sidebarHandle = SidebarResizeHandle()
        sidebarHandle.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(sidebarHandle)
        sidebarResizeHandle = sidebarHandle
        sidebarHandle.onResize = { [weak self] x in
            guard let self else { return }
            if x < Self.sidebarMinWidth {
                self.setSidebarCollapsed(true, animated: true)
            } else {
                self.setSidebarCollapsed(false, animated: false)
                self.sidebarWidthConstraint.constant = min(Self.sidebarMaxWidth, x)
            }
        }
        sidebarHandle.onResizeEnd = { [weak self] in
            // Persist only the expanded width — never the transient widths on
            // the way to a collapse.
            guard let self, !self.sidebarCollapsed else { return }
            self.expandedSidebarWidth = self.sidebarWidthConstraint.constant
            UserDefaults.standard.set(
                self.sidebarWidthConstraint.constant, forKey: Self.sidebarWidthKey)
        }
        // Connection-status overlay covers the stage until we're connected.
        statusHost = NSHostingView(rootView: RemoteConnectionStatusView(controller: controller) { [weak self] in
            // The connect window first: the last window closed may quit.
            (NSApp.delegate as? ACAppDelegate)?.promptConnectRemoteHost()
            self?.close()
        })
        statusHost.translatesAutoresizingMaskIntoConstraints = false
        // The overlay is fully pinned to the stage — its SwiftUI content must
        // never impose intrinsic/min-size constraints, or a long status message
        // (the authorize-key panel) inflates the whole window.
        statusHost.sizingOptions = []
        content.addSubview(statusHost)
        // The sidebar's trailing hairline, as in the local window (over the
        // stage's first column, so no other constraint moves).
        let sidebarDivider = NSBox()
        sidebarDivider.boxType = .separator
        sidebarDivider.translatesAutoresizingMaskIntoConstraints = false
        // A separator's intrinsic height is 1pt at hugging 750, above the
        // window's hold-size priority: pinned top to bottom, it pulled the
        // window down to nothing the moment nothing else propped it up.
        sidebarDivider.setContentHuggingPriority(.defaultLow, for: .vertical)
        sidebarDivider.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        content.addSubview(sidebarDivider)
        // Keep the drag strips topmost so an open pane host never intercepts the
        // half of a handle that overlaps it (re-adding moves them to the front).
        for h in [sidebarHandle, fileHandle, browserHandle] { content.addSubview(h) }
        let storedSidebar = UserDefaults.standard.double(forKey: Self.sidebarWidthKey)
        let sidebarInitial = storedSidebar >= Self.sidebarMinWidth
            ? min(storedSidebar, Self.sidebarMaxWidth) : Self.sidebarDefaultWidth
        expandedSidebarWidth = sidebarInitial
        sidebarWidthConstraint = sidebarHost.widthAnchor.constraint(equalToConstant: sidebarInitial)
        // As the user left it.
        controller.listModel.restoreMachineFolds()
        setSidebarCollapsed(UserDefaults.standard.bool(forKey: Self.sidebarCollapsedKey), animated: false)
        sessionHeaderHeight = sessionHeaderSlot.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            sidebarHost.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            sidebarHost.topAnchor.constraint(equalTo: content.topAnchor),
            sidebarHost.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            sidebarWidthConstraint,
            // Grab strip centered on the sidebar/terminal boundary, full height.
            sidebarHandle.centerXAnchor.constraint(equalTo: sidebarHost.trailingAnchor),
            sidebarHandle.topAnchor.constraint(equalTo: content.topAnchor),
            sidebarHandle.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            sidebarHandle.widthAnchor.constraint(equalToConstant: 8),
            sidebarDivider.leadingAnchor.constraint(equalTo: sidebarHost.trailingAnchor),
            sidebarDivider.widthAnchor.constraint(equalToConstant: 1),
            sidebarDivider.topAnchor.constraint(equalTo: content.topAnchor),
            sidebarDivider.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            // Grab strip centered on the file pane's leading edge, full height.
            fileHandle.centerXAnchor.constraint(equalTo: fpHost.leadingAnchor),
            fileHandle.topAnchor.constraint(equalTo: content.topAnchor),
            fileHandle.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            fileHandle.widthAnchor.constraint(equalToConstant: 8),
            sessionHeaderSlot.leadingAnchor.constraint(equalTo: sidebarHost.trailingAnchor),
            sessionHeaderSlot.trailingAnchor.constraint(equalTo: browser.leadingAnchor),
            sessionHeaderSlot.topAnchor.constraint(equalTo: content.topAnchor),
            sessionHeaderHeight,
            stage.leadingAnchor.constraint(equalTo: sidebarHost.trailingAnchor),
            stage.trailingAnchor.constraint(equalTo: browser.leadingAnchor),
            stage.topAnchor.constraint(equalTo: sessionHeaderSlot.bottomAnchor),
            stage.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            // The chat (or room) keeps its floor; the browser then overscans.
            StageSplit.chatFloor(stage),
            browser.trailingAnchor.constraint(equalTo: fpHost.leadingAnchor),
            browser.topAnchor.constraint(equalTo: content.topAnchor),
            browser.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            browserWidthConstraint,
            browserHandle.centerXAnchor.constraint(equalTo: browser.leadingAnchor),
            browserHandle.topAnchor.constraint(equalTo: content.topAnchor),
            browserHandle.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            browserHandle.widthAnchor.constraint(equalToConstant: 8),
            fpHost.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            fpHost.topAnchor.constraint(equalTo: content.topAnchor),
            fpHost.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            filePaneWidthConstraint,
            stagePlaceholder.leadingAnchor.constraint(equalTo: stage.leadingAnchor),
            stagePlaceholder.trailingAnchor.constraint(equalTo: stage.trailingAnchor),
            stagePlaceholder.topAnchor.constraint(equalTo: stage.topAnchor),
            stagePlaceholder.bottomAnchor.constraint(equalTo: stage.bottomAnchor),
            statusHost.leadingAnchor.constraint(equalTo: stage.leadingAnchor),
            statusHost.trailingAnchor.constraint(equalTo: stage.trailingAnchor),
            statusHost.topAnchor.constraint(equalTo: stage.topAnchor),
            statusHost.bottomAnchor.constraint(equalTo: stage.bottomAnchor),
        ])
        // Last, so it sits over everything: the whole window's content (the
        // sidebar too) while an established link reconnects.
        reconnectHost = PassthroughHostingView(rootView: RemoteReconnectingView(controller: controller))
        reconnectHost.translatesAutoresizingMaskIntoConstraints = false
        reconnectHost.sizingOptions = []
        reconnectHost.isHidden = true
        content.addSubview(reconnectHost)
        NSLayoutConstraint.activate([
            reconnectHost.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            reconnectHost.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            reconnectHost.topAnchor.constraint(equalTo: content.topAnchor),
            reconnectHost.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
    }

    // Browser-pane width bounds (mirror the local window).
    /// Chromium's minimum window width (B18); dragging under the close
    /// width closes the pane, between the two it holds at the floor.
    private static let browserPaneMinWidth: CGFloat = StageSplit.browserMinWidth
    private static let browserPaneCloseWidth: CGFloat = 380

    /// What chat + browser + files share: the window minus the sidebar.
    private var stageSplitArea: CGFloat {
        (contentView?.bounds.width ?? 0) - sidebarWidthConstraint.constant
    }

    /// Clamp a proposed browser width so the chat keeps its floor and the
    /// pane never exceeds the space left of the (possibly open) file pane —
    /// the local window's rule (StageSplit).
    private func clampBrowserWidth(_ desired: CGFloat, fileWidth: CGFloat? = nil) -> CGFloat {
        guard contentView != nil else { return desired }
        let fileW = fileWidth ?? (filePaneOpen ? filePaneWidthConstraint.constant : 0)
        return StageSplit.clampBrowser(desired, area: stageSplitArea, fileWidth: fileW)
    }

    /// Set the browser-pane width and keep the drag handle shown only while the
    /// pane is open (width > 0).
    private func setBrowserWidth(_ w: CGFloat) {
        browserWidthConstraint.constant = w
        browserResizeHandle?.isHidden = w <= 0
    }

    /// The titlebar toolbar: IP pill + per-selected-VM controls, mirroring the
    /// local window's `UnifiedToolbarBar` (missing decorations issue).
    private func buildToolbar() {
        let bar = RemoteToolbarBar(
            model: controller.listModel,
            controller: controller,
            onReboot: { [weak self] id in self?.confirmReboot(id) },
            onTrace: { [weak self] id in self?.openTraceInspector(for: id) },
            onSettings: { [weak self] id in self?.openWorkspaceSettings(id) },
            onDetach: { [weak self] id in self?.popOutWorkspace(id) },
            onToggleFusion: { [weak self] id, on in self?.controller.setFusion(id, engaged: on) },
            onToggleBrowser: { [weak self] in self?.toggleBrowser(for: nil) },
            onToggleFilePane: { [weak self] in self?.toggleFilePane() },
            onToggleTunnel: { [weak self] in
                guard let c = self?.controller else { return }
                c.setTunnelEnabled(c.tunnelState == "off" || c.tunnelState == "failed")
            },
            onToggleBeautified: { [weak self] id in self?.toggleBeautified(id) },
            onKeySettings: { [weak self] id in self?.openWorkspaceSettings(id, category: .credentials) },
            onToggleLinux: { [weak self] in self?.toggleLinux() },
            onDetails: { [weak self] id in self?.showMachineDashboard(id) },
            onTogglePolicyDrawer: { [weak self] in self?.togglePolicyDrawer() },
            sessionForTab: { [weak self] id, window in
                self?.controller.sessionStore.session(profileID: id, windowIndex: window)?.id
            })
        let delegate = RemoteToolbarDelegate(
            rootView: AnyView(bar),
            sendingView: AnyView(OutgoingIndicator(controller: controller)))
        toolbarDelegate = delegate
        let tb = NSToolbar(identifier: "io.bromure.ac.remote")
        tb.delegate = delegate
        tb.displayMode = .iconOnly
        tb.showsBaselineSeparator = false
        tb.allowsUserCustomization = false
        toolbarStyle = .unified
        toolbar = tb
    }

    // MARK: Sandbox drawer

    /// The host's Sandbox drawer: blocks, file denials, the advisor's
    /// proposals -- decided on the host, as in its own window.
    private var policyDrawerHost: NSView?
    private var policyDrawerTrailing: NSLayoutConstraint?
    private lazy var policyBackend = RemotePolicyDrawerBackend(controller: controller)

    /// ⌃⌘K / the toolbar's keys pill.
    @objc func toggleKeysPanel(_ sender: Any?) {
        let list = controller.listModel
        guard list.selectedRoomID == nil, !(list.sessionsFirst && list.newSessionSelected) else { return }
        controller.keys.toggle(list.stageProfileID)
    }

    func togglePolicyDrawer() {
        let list = controller.listModel
        guard list.policyDrawerOpen || list.hasSandboxDrawer(list.stageProfileID) else { return }
        setPolicyDrawerOpen(!list.policyDrawerOpen)
    }

    func setPolicyDrawerOpen(_ open: Bool) {
        let host = ensurePolicyDrawer()
        controller.listModel.policyDrawerOpen = open
        if open { host.isHidden = false }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            ctx.allowsImplicitAnimation = true
            policyDrawerTrailing?.animator().constant = open ? -10 : 400
            host.animator().alphaValue = open ? 1 : 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.controller.listModel.policyDrawerOpen else { return }
                self.policyDrawerHost?.isHidden = true
            }
        })
    }

    /// E2E: the drawer as the user would see it. The shield shows for the
    /// stage's workspace; the drawer is on screen when its host is in the
    /// window, unhidden, opaque, inside the stage, and topmost there.
    static func policyDrawerReport(_ list: SessionListModel, host: NSView?, stage: NSView) -> [String: Any] {
        let inStage = host?.superview === stage
        let onScreen = inStage && host?.window != nil && host?.isHidden == false && (host?.alphaValue ?? 0) > 0.5
            && stage.bounds.intersects(host?.frame ?? .zero)
        return ["ok": true, "open": list.policyDrawerOpen,
                "shield": list.hasSandboxDrawer(list.stageProfileID),
                "stageProfile": list.stageProfileID?.uuidString ?? "",
                "built": host != nil, "inStage": inStage, "onScreen": onScreen,
                "topmost": stage.subviews.last === host && host != nil]
    }

    /// A stage occupant goes under the drawer, which stays on top.
    static func addBelow(_ drawer: NSView?, _ view: NSView, on stage: NSView) {
        if let drawer, drawer.superview === stage {
            stage.addSubview(view, positioned: .below, relativeTo: drawer)
        } else {
            stage.addSubview(view)
        }
    }

    /// Built on first open, on top of the stage.
    private func ensurePolicyDrawer() -> NSView {
        if let h = policyDrawerHost { return h }
        let drawer = PolicyDrawer(
            list: controller.listModel,
            onClose: { [weak self] in self?.setPolicyDrawerOpen(false) },
            onOpenSettings: { [weak self] id in
                self?.openWorkspaceSettings(id, category: .firewall)
            },
            backend: policyBackend)
        let host = NSHostingView(rootView: drawer)
        host.translatesAutoresizingMaskIntoConstraints = false
        host.sizingOptions = []
        host.wantsLayer = true
        host.alphaValue = 0
        host.isHidden = true
        stage.addSubview(host, positioned: .above, relativeTo: nil)
        let trailing = host.trailingAnchor.constraint(equalTo: stage.trailingAnchor, constant: 400)
        NSLayoutConstraint.activate([
            host.topAnchor.constraint(equalTo: stage.topAnchor, constant: 10),
            host.bottomAnchor.constraint(equalTo: stage.bottomAnchor, constant: -10),
            host.widthAnchor.constraint(equalToConstant: 368),
            trailing,
        ])
        stage.layoutSubtreeIfNeeded()
        policyDrawerHost = host
        policyDrawerTrailing = trailing
        return host
    }

    // MARK: File-explorer pane + file-browser windows

    func toggleFilePane() { setFilePaneOpen(!filePaneOpen) }

    private func setFilePaneOpen(_ open: Bool) {
        guard open != filePaneOpen else { return }
        filePaneOpen = open
        controller.listModel.filePaneOpen = open
        filePaneResizeHandle?.isHidden = !open
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            ctx.allowsImplicitAnimation = true
            filePaneWidthConstraint.animator().constant = open ? expandedFilePaneWidth : 0
            contentView?.layoutSubtreeIfNeeded()
        }
    }

    /// Finder-like browser over the remote VM's filesystem. Every location is
    /// guest-backed (the workspace's shared folders are host dirs on the
    /// REMOTE Mac), so browsing and drag-in/drag-out transfer ride the
    /// `/vms/{id}/file` op channel over the tunnel.
    /// The same Reboot as on the server's own window: clean, or forced with ⌥
    /// held (the decision belongs to the interacting client); the verb rides
    /// the tunnel.
    private func confirmReboot(_ id: Profile.ID) {
        let name = controller.profile(for: id)?.name ?? "workspace"
        let force = NSEvent.modifierFlags.contains(.option)
        guard ACAppDelegate.confirmReboot(name, force: force) else { return }
        if force { controller.hardRebootWorkspace(id) } else { controller.restartWorkspace(id) }
    }

    // MARK: Workspace settings (the pill's gearshape, mirroring local)

    /// The same `ProfileEditorView` the local window opens, backed by the
    /// remote document round-trip: GET `/profiles/{id}?full=1` (secrets
    /// blanked) → edit → secret-preserving PUT. Host-side-only affordances
    /// (SSH-key import, subscription registration) stay hidden — their
    /// callbacks are nil, exactly like a freshly-created local profile.
    /// This host's workspace editor on one pane (the Security Overview's
    /// protection cells).
    /// The pane goes with the request, through the fetch, into the editor
    /// it makes: a shared slot was overwritten by the next cell clicked (or
    /// cleared by a local editor) while this one loaded, and the editor
    /// opened on General (Finding: "Remote protection cells lose their
    /// requested pane while the editor loads"). An editor already open is
    /// brought forward and switched, as this Mac's is.
    /// This server, for a session of another one's.
    var teleportServer: TeleportServer {
        let c = controller
        return TeleportServer(id: c.host.id, name: c.host.name, request: { await c.teleport($0, $1) },
                              open: { [weak self] in self?.showTeleported($0) },
                              settings: { [weak self] in self?.openTeleportSettings($0, $1) })
    }

    private func showTeleported(_ new: UUID) {
        makeKeyAndOrderFront(nil)
        if controller.sessionStore.session(new) != nil { selectSession(new) }
        else { pendingSelectSessionID = new; controller.pollOnce() }
    }

    private func openTeleportSettings(_ id: UUID, _ fix: TeleportFix) {
        openWorkspaceSettings(id, category: fix == .models ? .localModels : .credentials)
    }

    func openWorkspaceSettings(_ id: Profile.ID, category: EditorCategory) {
        openWorkspaceSettings(id, initialCategory: category)
    }

    /// Whether a failed editor load drops the pane asked for: only when it
    /// was the last load under way for the workspace (itself included).
    nonisolated static func dropsRequestedPane(loadsUnderWay: Int) -> Bool { loadsUnderWay <= 1 }

    /// Bring an open editor forward, switched to `category` when one's asked.
    private func showOpenSettings(_ win: NSWindow, _ id: Profile.ID, _ category: EditorCategory?) {
        win.makeKeyAndOrderFront(nil)
        guard let category else { return }
        NotificationCenter.default.post(
            name: .bromureACSelectEditorCategory,
            object: "workspace:\(id.uuidString.lowercased()):\(category.rawValue.lowercased())")
    }

    private func openWorkspaceSettings(_ id: Profile.ID, initialCategory: EditorCategory? = nil) {
        if let win = settingsSessions[id]?.window { showOpenSettings(win, id, initialCategory); return }
        if let initialCategory { settingsRequestedPane[id] = initialCategory }
        settingsLoads[id, default: 0] += 1
        let c = controller
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                let left = (self.settingsLoads[id] ?? 1) - 1
                self.settingsLoads[id] = left > 0 ? left : nil
            }
            if let pending = self.settingsSaves[id] { _ = await pending.result }
            // A close's revert (or a failed save's) only queues its POST:
            // the fetch below reads the host once it has landed.
            await c.firewallCommitsSent()
            let profile: Profile
            var credentialRefs: [CredentialRef]? = nil
            let remoteGlobalModels: ModelSettings
            let storage = await c.fetchStorageContext(id)
            do {
                let doc = try await c.fetchProfileDoc(id)
                // The remote's global Models settings — the base this
                // workspace's Models pane inherits from / overrides.
                remoteGlobalModels = try await c.fetchModelSettings()
                let data = try JSONSerialization.data(withJSONObject: doc)
                let dec = JSONDecoder()
                dec.dateDecodingStrategy = .iso8601
                profile = try dec.decode(Profile.self, from: data)
                // The remote profile's secrets are blanked, so `configuredCredentials()`
                // would hide every secret-bearing credential — use the server-computed
                // list to populate the Guardrails pane instead.
                credentialRefs = (doc["configuredCredentialRefs"] as? [String])?
                    .compactMap { CredentialRef(wireID: $0) }
            } catch {
                // Not left for a later open -- unless another load is still
                // under way: the latest click's pane is that one's to open on
                // (Finding: "Failed settings load clears another in-flight
                // request's pane").
                if Self.dropsRequestedPane(loadsUnderWay: self.settingsLoads[id] ?? 1) {
                    self.settingsRequestedPane[id] = nil
                }
                Self.presentRemoteError(
                    NSLocalizedString("Couldn't load the workspace settings", comment: ""), error)
                return
            }
            // Another request made the editor meanwhile, on the latest pane
            // asked for by then -- this one's included (it was asked before):
            // just bring it forward. A click after it was made switched it.
            if let win = self.settingsSessions[id]?.window { win.makeKeyAndOrderFront(nil); return }
            // The latest pane asked for while it loaded (a later click's, when
            // there was one).
            let pane = self.settingsRequestedPane.removeValue(forKey: id) ?? initialCategory
            self.settingsOriginals[id] = profile   // baseline for the restart diff
            let live = FirewallLiveEdit(profileID: id, opening: profile.egressRules,
                                        commit: { [c] text in c.commitFirewall(id, rules: text); return true },
                                        observeChanges: false)
            let win = NSWindow(
                contentRect: NSRect(origin: .zero, size: ProfileEditorView.idealWindowSize),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered, defer: false)
            win.contentMinSize = ProfileEditorView.minWindowSize
            let hostName = c.host.name
            win.title = "\(profile.name) — \(hostName)"
            win.center()
            win.isReleasedWhenClosed = false
            // Route the Local Models pane to the REMOTE server: the engine and
            // its downloads live there, so the RAM-fit gate must use the
            // server's memory and downloads must run server-side (not fill this
            // Mac's disk). Reads observe the mirrored controller live.
            let modelBackend = remoteModelBackend()
            win.contentView = NSHostingView(rootView: ProfileEditorView(
                profile: profile,
                isNew: false,
                terminalDefaults: TerminalAppDefaults.load(),
                storageContext: storage,
                remoteCredentialRefs: credentialRefs,
                siblingWorkspaces: controller.profiles.filter { $0.id != profile.id }
                    .map { WorkspaceRef(id: $0.id, name: $0.name) },
                // Subscription registration works remotely: the throwaway VM
                // and credential store stay on the remote, while the sign-in
                // page opens in THIS Mac's browser and the OAuth callback
                // tunnels back (see RegistrationCallbackTunnel).
                onSave: { [weak self] edited, generateSSH in
                    self?.saveWorkspaceSettings(id, edited, generateSSH: generateSSH)
                },
                onCancel: { [weak self] in self?.closeSettingsWindow(id) },
                onFirewallEdited: { live.edited($0) },
                onTitleChange: { [weak win] title in win?.title = "\(title) — \(hostName)" },
                claudeAccountSavedAt: { [weak self] in self?.controller.subscriptionStatus["claude"]?.registeredAt },
                claudeReauthRequiredAt: { [weak self] in self?.controller.subscriptionStatus["claude"]?.reauthRequiredAt },
                codexReauthRequiredAt: { [weak self] in self?.controller.subscriptionStatus["codex"]?.reauthRequiredAt },
                grokReauthRequiredAt: { [weak self] in self?.controller.subscriptionStatus["grok"]?.reauthRequiredAt },
                kimiReauthRequiredAt: { [weak self] in self?.controller.subscriptionStatus["kimi"]?.reauthRequiredAt },
                onRegisterClaude: { [weak self] in self?.beginRemoteRegistration(.claude, id) },
                onForgetClaude: { [weak self] in self?.controller.forgetRemoteSubscription(provider: "claude", profileID: id) },
                codexAccountSavedAt: { [weak self] in self?.controller.subscriptionStatus["codex"]?.registeredAt },
                onRegisterCodex: { [weak self] in self?.beginRemoteRegistration(.codex, id) },
                onForgetCodex: { [weak self] in self?.controller.forgetRemoteSubscription(provider: "codex", profileID: id) },
                grokAccountSavedAt: { [weak self] in self?.controller.subscriptionStatus["grok"]?.registeredAt },
                onRegisterGrok: { [weak self] in self?.beginRemoteRegistration(.grok, id) },
                onForgetGrok: { [weak self] in self?.controller.forgetRemoteSubscription(provider: "grok", profileID: id) },
                kimiAccountSavedAt: { [weak self] in self?.controller.subscriptionStatus["kimi"]?.registeredAt },
                onRegisterKimi: { [weak self] in self?.beginRemoteRegistration(.kimi, id) },
                onForgetKimi: { [weak self] in self?.controller.forgetRemoteSubscription(provider: "kimi", profileID: id) },
                nousAccountSavedAt: { [weak self] in self?.controller.subscriptionStatus["hermes"]?.registeredAt },
                nousReauthRequiredAt: { [weak self] in self?.controller.subscriptionStatus["hermes"]?.reauthRequiredAt },
                onRegisterNous: { [weak self] in self?.beginRemoteRegistration(.nous, id) },
                onForgetNous: { [weak self] in self?.controller.forgetRemoteSubscription(provider: "hermes", profileID: id) },
                localModelsRemoteAny: modelBackend,
                modelsPane: .workspace(global: remoteGlobalModels),
                initialCategory: pane)
                .withHostFolders(.remote(c.host))
                .withHostOffer(c.hostOffer.at(id))
                .withSubscriptionHealth({ [weak c] provider in provider.subscriptionKey.flatMap { c?.subscriptionStatus[$0]?.loginHealth } }))
            win.makeKeyAndOrderFront(nil)
            // Closed any way but a save: the firewall edits go back, and the
            // window is forgotten — reopening reads the rules in force.
            self.settingsSessions[id] = SettingsWindowSession(window: win, live: live) { [weak self] gone in
                guard let self, self.settingsSessions[id] === gone else { return }
                self.settingsSessions[id] = nil
                self.settingsOriginals[id] = nil
            }
        }
    }

    /// Confirm on this Mac, then ask the remote to start the flow. The remote
    /// skips its own explainer for a client-initiated run, so this alert is the
    /// only one the user sees. `profileID == nil` registers into the remote's
    /// SHARED store (its Preferences defaults) rather than one workspace's.
    func beginRemoteRegistration(_ provider: SubscriptionProvider, _ profileID: Profile.ID?) {
        let a = NSAlert()
        a.messageText = String(format: NSLocalizedString("Register with %@ on %@?", comment: ""),
                               provider.displayName, controller.host.name)
        a.informativeText = String(format: NSLocalizedString(
            "%@ opens a temporary, isolated VM on the remote Mac with no access to its workspaces "
            + "or saved secrets. The sign-in page opens in YOUR browser here; the credentials are "
            + "captured and stored on the remote, then the VM is deleted.",
            comment: ""), provider.displayName)
        a.addButton(withTitle: NSLocalizedString("Continue", comment: ""))
        a.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        guard a.runModal() == .alertFirstButtonReturn else { return }
        // The page takes a while (the remote boots a sign-in machine and
        // the agent's login starts in it -- ~30 s for Hermes): say so on the
        // window the click came from, until the page opens or the run ends,
        // rather than nothing at all.
        let progress = RemoteSignInProgress.show(
            provider: provider.displayName, host: controller.host.name,
            on: NSApp.keyWindow ?? self)
        controller.onRegistrationPageOpened = { progress.close() }
        // A run that ends without its credential says why here: the host's
        // own notice lands on a Mac nobody may be sitting at.
        controller.beginRemoteRegistration(provider: provider.rawValue, profileID: profileID) { [weak self] ok, message in
            progress.close()
            guard !ok, let self else { return }
            let failed = NSAlert()
            failed.alertStyle = .warning
            failed.messageText = String(format: NSLocalizedString("Register with %@", comment: ""), provider.displayName)
            // A host older than the reasons sends none: still say it failed.
            failed.informativeText = message ?? NSLocalizedString(
                "The sign-in didn't complete. You can try again.", comment: "sign-in")
            failed.beginSheetModal(for: self)
        }
    }

    private func saveWorkspaceSettings(_ id: Profile.ID, _ edited: Profile, generateSSH: Bool) {
        let original = settingsOriginals[id]
        guard var doc = RemoteHostController.settingsDocument(edited: edited, opened: original) else { return }
        if generateSSH { doc["generateSSH"] = true }
        let c = controller
        // The firewall's live commits and this document are one ordered
        // stream: nothing more goes live, the ones sent land first, then the
        // document — the editor as it was at the click, every field alike —
        // and a close meanwhile only reverts if the save fails.
        // This window's session, not whichever is open when the save lands.
        let session = settingsSessions[id]
        let live = session?.live
        // One save at a time: a second document could land before the first.
        guard live?.isSaving != true, settingsSaves[id] == nil else { return }
        live?.beginSave()
        let save = Task { @MainActor () throws -> [String: Any] in
            do {
                await c.firewallCommitsSent()
                let resp = try await c.saveProfileDoc(id, doc)
                live?.keep()
                session?.close()
                return resp
            } catch {
                live?.saveFailed()
                throw error
            }
        }
        settingsSaves[id] = save
        Task { @MainActor [weak self] in
            defer { if self?.settingsSaves[id] == save { self?.settingsSaves[id] = nil } }
            do {
                let resp = try await save.value
                if generateSSH, let pub = resp["sshPublicKey"] as? String, !pub.isEmpty {
                    let a = NSAlert()
                    a.messageText = NSLocalizedString("New SSH key generated", comment: "")
                    a.informativeText = String(format: NSLocalizedString(
                        "Add this public key to your Git host:\n\n%@", comment: ""), pub)
                    a.runModal()
                }
                Self.presentFolderNotice(RemoteHostController.folderNotice(
                    resp, opened: original?.folderPaths, saved: edited.folderPaths))
                // Some settings are baked into the VM at boot — a running
                // workspace won't reflect them until it restarts. Offer that
                // now, mirroring the local editor's restart prompt. Only when
                // the workspace is actually up (off/suspended pick it up on
                // next cold boot).
                if let self, let original,
                   RemoteHostController.restartRequiringChanges(from: original, to: edited),
                   c.runState(for: id) == .running || c.runState(for: id) == .booting {
                    self.promptRestartToApply(id)
                }
            } catch {
                Self.presentRemoteError(
                    NSLocalizedString("Couldn't save the workspace", comment: ""), error)
            }
        }
    }

    /// A shared folder the server can only read, said once it's saved.
    private static func presentFolderNotice(_ notice: String?) {
        guard let notice else { return }
        let a = NSAlert()
        a.messageText = NSLocalizedString("Saved, with a read-only folder", comment: "after saving a workspace: the server can't write to a shared folder")
        a.informativeText = notice
        a.runModal()
    }

    private func promptRestartToApply(_ id: Profile.ID) {
        let name = controller.profile(for: id)?.name ?? "this workspace"
        let alert = NSAlert()
        alert.messageText = String(
            format: NSLocalizedString("Restart “%@” to apply these changes?", comment: ""), name)
        alert.informativeText = NSLocalizedString(
            "Some settings you changed (like networking, memory, or shared folders) are baked into the VM at boot, so the running workspace won't pick them up until it restarts.",
            comment: "")
        alert.alertStyle = .informational
        alert.addButton(withTitle: NSLocalizedString("Restart Now", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Later", comment: ""))
        if alert.runModal() == .alertFirstButtonReturn {
            controller.restartWorkspace(id)   // graceful shutdown + fresh launch
        }
    }

    private func closeSettingsWindow(_ id: Profile.ID) {
        settingsSessions[id]?.close()
        settingsSessions[id] = nil
        settingsOriginals[id] = nil
    }

    // MARK: New workspace (the "+" button) — created on the remote

    /// Open the same `ProfileEditorView` the local window uses for a new
    /// profile, backed by a blank draft. On save the document is POSTed to the
    /// remote (`POST /profiles`), so the workspace is actually created on the
    /// server. Host-side-only affordances stay hidden (their callbacks are nil),
    /// exactly like `openWorkspaceSettings`.
    /// New workspace. Option-click runs the credential wizard first, exactly
    /// like the local window — but note WHOSE files it reads: the scan looks at
    /// THIS Mac (where the user and their dotfiles are), while the workspace is
    /// created on the remote. That is the useful direction, and it is why the
    /// wizard is worth having here at all.
    // MARK: Menu bar, with this window in front
    //
    // The app's menu bar acts on the machine whose window has the focus
    // (ACAppDelegate.keyRemoteWindow): with this one in front, its host.

    /// Workspaces → New Workspace…: created on this host, as the sidebar's "+".
    func newWorkspaceFromMenu(withWizard: Bool) { createWorkspace(withWizard: withWizard) }

    /// The workspace in view: what ⇧⌘I scopes the Trace Inspector to, and
    /// what New Tab and the tab actions act on (see `stageScope`).
    var workspaceInView: Profile.ID? { stageScope.workspace }

    private var stageScope: (workspace: Profile.ID?, tabsOnStage: Bool) {
        Self.stageScope(sessionSelected: selectedSessionID != nil,
                        sessionProfile: controller.listModel.selectedSessionProfileID,
                        shown: shownWorkspace, dashboard: shownDashboard?.id,
                        selected: controller.listModel.selectedID)
    }

    /// The workspace the stage is about, and whether its tabs are on stage.
    /// A session selected means its own machine: a resting or launching
    /// one shows an overlay -- no terminal, no dashboard -- and the list's
    /// `selectedID` still names the machine of the session shown before
    /// (only a live session updates it), so New Tab opened a shell there
    /// and the worktree actions offered that machine's tab while another
    /// session was on screen. Its tabs are on stage only once it is live.
    static func stageScope(sessionSelected: Bool, sessionProfile: Profile.ID?, shown: Profile.ID?,
                           dashboard: Profile.ID?, selected: Profile.ID?)
        -> (workspace: Profile.ID?, tabsOnStage: Bool) {
        guard sessionSelected else { return (shown ?? dashboard ?? selected, true) }
        return (sessionProfile, sessionProfile != nil && shown == sessionProfile)
    }

    /// Window → Trace Inspector…: this host's traces, scoped to the
    /// workspace in view (else all), as ⇧⌘I does here.
    func openTraceInspectorFromMenu() { openTraceInspector(for: workspaceInView) }

    /// The workspace on stage, the one Workspaces → Delete Workspace means —
    /// shown, not merely selected in the list.
    var workspaceOnStage: Profile.ID? { shownWorkspace ?? shownDashboard?.id }

    /// Workspaces → Delete Workspace: the one on stage here, with this
    /// window's confirmation.
    func deleteWorkspaceOnStageFromMenu() {
        if let id = workspaceOnStage { confirmDeleteWorkspace(id) }
    }

    /// Workspaces → New Tab: a terminal in the workspace in view, as ⌘T.
    func newTabFromMenu() {
        if let id = workspaceInView { newTab(in: id) }
    }

    /// Remember which windows existed, create the shell on the server, then
    /// bring the new one to the front once the roster reflects it — so the
    /// new terminal becomes the active window like local mode instead of
    /// being created in the background.
    private func newTab(in id: Profile.ID) {
        let existing = Set(controller.tabsModel(for: id)?.tabs.map(\.index) ?? [])
        controller.newTab(id)
        showNewestTab(id, notIn: existing)
    }

    /// The tab a Workspaces-menu tab action means: the one on stage -- a
    /// mounted terminal, or the window a mounted chat is for -- else, with
    /// nothing on stage, the active tab of the workspace in view.
    var tabInView: (id: Profile.ID, tab: TabsModel.Tab)? {
        let scope = stageScope
        guard let id = scope.workspace, scope.tabsOnStage, let m = controller.tabsModel(for: id) else { return nil }
        let displayed: (Profile.ID, Int)? =
            mountedBeautifiedHost != nil ? beautifiedWorkspace.flatMap { w in beautifiedTabIndex.map { (w, $0) } }
            : shownWorkspace.flatMap { w in shownWindowIndex.map { (w, $0) } }
        return Self.tabInView(id, displayed: displayed, tabs: m.tabs, active: m.activeTab).map { (id, $0) }
    }

    /// `tabInView`'s choice. A chat on stage clears `shownWindowIndex`, and
    /// the roster's active tab can move under it (a selection on the server,
    /// a poll) -- Attach Terminal then ran in, and Merge/Discard asked about,
    /// a tab other than the chat in view. The tab on stage is resolved by
    /// its own index; gone from the roster means no tab (the items disable),
    /// never the active one.
    static func tabInView(_ id: Profile.ID, displayed: (Profile.ID, Int)?,
                          tabs: [TabsModel.Tab], active: TabsModel.Tab?) -> TabsModel.Tab? {
        guard let (w, i) = displayed, w == id else { return active }
        return tabs.first { $0.index == i }
    }

    /// Workspaces → New Worktree / Merge / Discard / Terminal, on the tab in
    /// view here, with this window's own confirmations.
    func tabActionFromMenu(_ action: TabAction) {
        if let t = tabInView { tabAction(t.id, index: t.tab.index, action: action) }
    }

    private func createWorkspace(withWizard: Bool = false) {
        if withWizard { presentRemoteCredentialWizard(); return }
        presentNewWorkspaceEditor(draft: freshWorkspaceDraft())
    }

    /// A blank draft with a free numbered name, so the editor can be saved
    /// immediately.
    private func freshWorkspaceDraft() -> Profile {
        let taken = Set(controller.profiles.map { $0.name })
        var n = controller.profiles.count + 1
        var name = "Workspace \(n)"
        while taken.contains(name) { n += 1; name = "Workspace \(n)" }
        return Profile(name: name, tool: .claude, authMode: .subscription)
    }

    /// The credential wizard, entering at its scan offer. On finish the chosen
    /// findings are folded into a draft and handed to the ordinary new-workspace
    /// editor, so the save path (POST /profiles to the remote) is unchanged.
    private func presentRemoteCredentialWizard() {
        if let win = newWorkspaceWindow { win.makeKeyAndOrderFront(nil); return }
        let model = OnboardingWizardModel(needsImage: false, purpose: .newWorkspace)
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0,
                                width: OnboardingWizardView.contentSize.width,
                                height: OnboardingWizardView.contentSize.height),
            styleMask: [.titled, .closable],
            backing: .buffered, defer: false)
        win.title = String(
            format: NSLocalizedString("New workspace — %@", comment: "remote new workspace title"),
            controller.host.name)
        win.center()
        win.isReleasedWhenClosed = false
        win.contentView = NSHostingView(rootView: OnboardingWizardView(
            model: model,
            installProgress: InitProgressModel(),   // unused: needsImage is false
            onStartInstall: {},
            onCancelInstall: { [weak self] in self?.closeNewWorkspaceWindow() },
            onFinish: { [weak self] findings in
                self?.finishRemoteCredentialWizard(findings)
            },
            onDone: { [weak self] in self?.closeNewWorkspaceWindow() }))
        win.makeKeyAndOrderFront(nil)
        newWorkspaceWindow = win
    }

    private func finishRemoteCredentialWizard(_ findings: [ConfigScan.Finding]) {
        var draft = freshWorkspaceDraft()
        let summary = ConfigScan.apply(findings, to: &draft)
        closeNewWorkspaceWindow()

        // Two kinds can't cross the tunnel: an SSH key has to be copied into
        // the profile directory (which lives on the remote), and a subscription
        // login belongs in the remote's credential stores. Neither has a
        // control-plane route yet, so say so rather than silently dropping them.
        let skipped = summary.deferredSSHKeys.count + summary.subscriptions.count
        if skipped > 0 {
            let a = NSAlert()
            a.messageText = NSLocalizedString("Some items can't be imported remotely",
                                              comment: "")
            a.informativeText = String(format: NSLocalizedString(
                "%d SSH key(s) and %d agent login(s) were skipped: those are stored on the machine running the workspace, and there's no remote import for them yet. Everything else was carried over.",
                comment: ""), summary.deferredSSHKeys.count, summary.subscriptions.count)
            a.addButton(withTitle: NSLocalizedString("OK", comment: ""))
            a.runModal()
        }
        presentNewWorkspaceEditor(draft: draft)
    }

    /// The Local Models pane's remote routing: the engine and its downloads
    /// live on the SERVER, so the RAM-fit gate uses the server's memory and
    /// installed/download state mirrors /state.localModels. Shared by the
    /// edit and New Workspace editors — the latter shipping without it was
    /// why a fresh workspace judged XL models against the CLIENT's RAM.
    private func remoteModelBackend() -> RemoteModelBackend { controller.modelBackend() }

    private func presentNewWorkspaceEditor(draft: Profile) {
        if let win = newWorkspaceWindow { win.makeKeyAndOrderFront(nil); return }
        // The remote's global Models settings first: the new workspace's
        // Models pane inherits from THEM, not this Mac's store.
        let c = controller
        Task { @MainActor [weak self] in
            let global = (try? await c.fetchModelSettings()) ?? ModelSettings()
            // Its home is sized on the remote Mac: show that Mac's default.
            let homeGB = await c.fetchNewHomeDefaultGB()
            self?.presentNewWorkspaceEditor(draft: draft, remoteGlobalModels: global, newHomeDefaultGB: homeGB)
        }
    }

    private func presentNewWorkspaceEditor(draft: Profile, remoteGlobalModels: ModelSettings,
                                           newHomeDefaultGB: Int?) {
        if let win = newWorkspaceWindow { win.makeKeyAndOrderFront(nil); return }
        let win = NSWindow(
            contentRect: NSRect(origin: .zero, size: ProfileEditorView.idealWindowSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        win.contentMinSize = ProfileEditorView.minWindowSize
        // Remote editors keep the "— host" suffix: with several mirrors open,
        // which machine the workspace lands on is the thing you can't guess.
        let hostName = controller.host.name
        let c = controller
        win.title = "\(draft.name) — \(hostName)"
        win.center()
        win.isReleasedWhenClosed = false
        win.contentView = NSHostingView(rootView: ProfileEditorView(
            profile: draft,
            isNew: true,
            terminalDefaults: TerminalAppDefaults.load(),
            storageContext: nil,
            siblingWorkspaces: controller.profiles.map { WorkspaceRef(id: $0.id, name: $0.name) },
            onSave: { [weak self] edited, generateSSH in
                self?.createWorkspaceFromEditor(edited, generateSSH: generateSSH)
            },
            onCancel: { [weak self] in self?.closeNewWorkspaceWindow() },
            onTitleChange: { [weak win] title in win?.title = "\(title) — \(hostName)" },
            // Sign-ins from a workspace not created yet: the host gives the
            // new workspace its own id (never the draft's), so a login scoped
            // to the draft would be stranded. They go to the remote's shared
            // account -- what its new workspace uses -- as from the remote's
            // Preferences.
            claudeAccountSavedAt: { [weak c] in c?.subscriptionStatus["claude"]?.registeredAt },
            claudeReauthRequiredAt: { [weak c] in c?.subscriptionStatus["claude"]?.reauthRequiredAt },
            codexReauthRequiredAt: { [weak c] in c?.subscriptionStatus["codex"]?.reauthRequiredAt },
            grokReauthRequiredAt: { [weak c] in c?.subscriptionStatus["grok"]?.reauthRequiredAt },
            kimiReauthRequiredAt: { [weak c] in c?.subscriptionStatus["kimi"]?.reauthRequiredAt },
            onRegisterClaude: { [weak self] in self?.beginRemoteRegistration(.claude, nil) },
            onForgetClaude: { [weak c] in c?.forgetRemoteSubscription(provider: "claude", profileID: nil) },
            codexAccountSavedAt: { [weak c] in c?.subscriptionStatus["codex"]?.registeredAt },
            onRegisterCodex: { [weak self] in self?.beginRemoteRegistration(.codex, nil) },
            onForgetCodex: { [weak c] in c?.forgetRemoteSubscription(provider: "codex", profileID: nil) },
            grokAccountSavedAt: { [weak c] in c?.subscriptionStatus["grok"]?.registeredAt },
            onRegisterGrok: { [weak self] in self?.beginRemoteRegistration(.grok, nil) },
            onForgetGrok: { [weak c] in c?.forgetRemoteSubscription(provider: "grok", profileID: nil) },
            kimiAccountSavedAt: { [weak c] in c?.subscriptionStatus["kimi"]?.registeredAt },
            onRegisterKimi: { [weak self] in self?.beginRemoteRegistration(.kimi, nil) },
            onForgetKimi: { [weak c] in c?.forgetRemoteSubscription(provider: "kimi", profileID: nil) },
            nousAccountSavedAt: { [weak c] in c?.subscriptionStatus["hermes"]?.registeredAt },
            nousReauthRequiredAt: { [weak c] in c?.subscriptionStatus["hermes"]?.reauthRequiredAt },
            onRegisterNous: { [weak self] in self?.beginRemoteRegistration(.nous, nil) },
            onForgetNous: { [weak c] in c?.forgetRemoteSubscription(provider: "hermes", profileID: nil) },
            localModelsRemoteAny: remoteModelBackend(),
            modelsPane: .workspace(global: remoteGlobalModels),
            newHomeDefaultGB: newHomeDefaultGB)
                .withHostFolders(.remote(c.host))
                .withHostOffer(c.hostOffer)
                .withSubscriptionHealth({ [weak controller] provider in provider.subscriptionKey.flatMap { controller?.subscriptionStatus[$0]?.loginHealth } }))
        win.makeKeyAndOrderFront(nil)
        newWorkspaceWindow = win
    }

    private func createWorkspaceFromEditor(_ edited: Profile, generateSSH: Bool) {
        guard var doc = ACAppDelegate.codableToDict(edited) else { return }
        if generateSSH { doc["generateSSH"] = true }
        let c = controller
        Task { @MainActor [weak self] in
            do {
                let resp = try await c.createProfileDoc(doc)
                self?.closeNewWorkspaceWindow()
                // The machine the new-session screen selects on its rebuild.
                if let id = resp["id"] as? String, UUID(uuidString: id) != nil {
                    UserDefaults.standard.set(id, forKey: NewSessionView.lastProfileKey)
                }
                if generateSSH, let pub = resp["sshPublicKey"] as? String, !pub.isEmpty {
                    let a = NSAlert()
                    a.messageText = NSLocalizedString("New SSH key generated", comment: "")
                    a.informativeText = String(format: NSLocalizedString(
                        "Add this public key to your Git host:\n\n%@", comment: ""), pub)
                    a.runModal()
                }
                Self.presentFolderNotice(RemoteHostController.folderNotice(resp, opened: nil, saved: edited.folderPaths))
            } catch {
                Self.presentRemoteError(
                    NSLocalizedString("Couldn't create the workspace", comment: ""), error)
            }
        }
    }

    private func closeNewWorkspaceWindow() {
        newWorkspaceWindow?.close()
        newWorkspaceWindow = nil
    }

    // MARK: Automation editor — created/edited on the remote

    /// The same `AutomationEditorView` the local window shows, in a window (the
    /// fat client keeps editors in windows, like workspace settings). Saves ride
    /// the tunnel: `onSave`/`onRunNow` upsert via `POST /automations`, delete via
    /// `DELETE /automations/{id}`. `nil` id opens a fresh draft (the "+" button).
    private func showAutomationEditor(_ id: UUID?, prefill: AutomationPrefill? = nil,
                                      trigger: ScheduledAutomation.TriggerKind? = nil) {
        controller.listModel.automationSelectedID = id
        if let win = automationWindow {
            // Rebuild for the newly-requested automation.
            win.contentView = NSHostingView(rootView: makeAutomationEditor(id, prefill: prefill, trigger: trigger))
            win.makeKeyAndOrderFront(nil)
            return
        }
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 820, height: 820),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered, defer: false)
        win.title = id == nil
            ? NSLocalizedString("New automation", comment: "remote automation title")
            : NSLocalizedString("Edit automation", comment: "remote automation title")
        win.center()
        win.isReleasedWhenClosed = false
        win.contentView = NSHostingView(rootView: makeAutomationEditor(id, prefill: prefill, trigger: trigger))
        win.makeKeyAndOrderFront(nil)
        automationWindow = win
    }

    private func makeAutomationEditor(_ id: UUID?, prefill: AutomationPrefill? = nil,
                                      trigger: ScheduledAutomation.TriggerKind? = nil) -> AutomationEditorView {
        AutomationEditorView(
            store: controller.automationStore,
            profiles: controller.profiles,
            credentials: { [controller] id in
                controller.credentials(for: id).map { ($0.github, $0.linear) }
            },
            sidecarIDs: controller.listModel.machineIDs,
            toolSpecs: { [controller] p in controller.readyToolSpecs(for: p) },
            sources: controller.automationSources,
            listFolders: { [controller] pid, path in await controller.listSessionFolders(profileID: pid, path: path) },
            editing: id,
            prefill: prefill,
            initialTrigger: trigger,
            onSave: { [weak self] auto in
                self?.controller.upsertAutomation(auto)
                self?.closeAutomationWindow()
            },
            onRunNow: { [weak self] auto in
                self?.controller.upsertAutomation(auto)
                self?.controller.runAutomation(auto.id)
                self?.closeAutomationWindow()
            },
            onDelete: { [weak self] aid in
                self?.confirmDeleteAutomation(aid)
            },
            onEditWorkspace: { [weak self] pid in
                self?.openWorkspaceSettings(pid)
            })
    }

    private func confirmDeleteAutomation(_ id: UUID) {
        let name = controller.automationStore.automation(id)?.name ?? "this automation"
        let alert = NSAlert()
        alert.messageText = String(
            format: NSLocalizedString("Delete “%@”?", comment: "delete automation"), name)
        alert.informativeText = NSLocalizedString(
            "This removes the automation on the remote. It can't be undone.", comment: "")
        alert.alertStyle = .warning
        alert.addButton(withTitle: NSLocalizedString("Delete", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        controller.deleteAutomation(id)
        closeAutomationWindow()
    }

    private func closeAutomationWindow() {
        automationWindow?.close()
        automationWindow = nil
        controller.listModel.automationSelectedID = nil
    }

    // MARK: Automation kanban board (mirrors the local stage surface)

    private var kanbanHost: NSHostingView<AutomationHubView>?
    let automationHub = AutomationHubModel()

    /// Run-detail windows for the mirrored board: the live terminal is a
    /// remote attach over SSH; transcripts are fetched from the host once
    /// and cached per run.
    private lazy var runWindowManager = AutomationRunWindowManager(
        context: AutomationRunWindowManager.Context(
            store: { [weak self] in self?.controller.automationStore },
            profile: { [weak self] id in self?.controller.profile(for: id) },
            tabsModel: { [weak self] id in self?.controller.tabsModel(for: id) },
            accentHex: { [weak self] id in
                self?.controller.profile(for: id)?.color.hexInUI ?? "#888888"
            },
            remoteHost: controller.host.id,
            transcriptURL: { [weak self] runID in
                await self?.cachedRunTranscript(runID)
            }))

    /// Local cache for a fetched transcript. Transcripts are immutable once
    /// archived on the host, so cache-forever is correct.
    private func cachedRunTranscript(_ runID: UUID) async -> URL? {
        let dir = controller.dataDir
            .appendingPathComponent("run-transcripts", isDirectory: true)
        let url = dir.appendingPathComponent("\(runID.uuidString).jsonl")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        guard let data = await controller.fetchRunTranscript(runID) else { return nil }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        do { try data.write(to: url, options: .atomic) } catch { return nil }
        return url
    }

    func showAutomationBoard() {
        clearSessionStage()
        controller.listModel.gridSelected = false
        controller.listModel.selectedID = nil
        controller.listModel.automationBoardSelected = true
        gridView?.removeFromSuperview()
        unmountTerminal()
        clearTaskBoard()
        clearInbox()
        clearVMDashboard()
        clearDockerDashboard()
        clearKubeDashboard()
        clearRegistryDashboard()
        hideShownBrowser()
        // The boards are workspace-independent, but the file column sits
        // OUTSIDE the stage in this window — it would linger next to the board
        // showing some workspace's files. Collapse it (toolbar re-opens it).
        setFilePaneOpen(false)
        if kanbanHost == nil {
            let c = controller
            let view = AutomationHubView(
                automationStore: c.automationStore,
                findingStore: c.findingStore,
                taskStore: c.taskStore,
                model: c.listModel,
                hub: automationHub,
                workspaces: {
                    c.profiles.map { p in
                        // The mirror can't see the host's Models settings or
                        // shared sign-ins: offer every agent without the
                        // "not set up" warning — the host decides.
                        let tools = c.hostOffer.tools(on: p.id)
                        return WatchWorkspaceChoice(
                            id: p.id, name: p.name, tools: tools,
                            defaultTool: WatchWorkspaceChoice.defaultTool(primary: p.tool, ready: tools),
                            hasGitHubToken: c.credentials(for: p.id)?.github ?? p.hasGitHubCredential,
                            askBeforeUseLabels: c.credentials(for: p.id)?.askBeforeUseLabels
                                ?? p.askBeforeUseCredentialLabels,
                            offered: tools)
                    }
                },
                // The host enforces it; the mirror can't see the host's models.
                promptGuardInstalled: { true },
                actions: AutomationHubView.Actions(
                    board: AutomationKanbanView.Actions(
                        selectAutomation: { [weak self] id in self?.showAutomationEditor(id) },
                        newAutomation: { [weak self] in self?.showAutomationEditor(nil) },
                        runNow: { c.runAutomation($0) },
                        toggle: { c.toggleAutomation($0) },
                        delete: { [weak self] id in self?.confirmDeleteAutomation(id) },
                        openRun: { [weak self] run in self?.runWindowManager.open(run: run) },
                        acknowledge: { c.acknowledgeRun($0) },
                        runAnyway: { c.runAnywayRun($0) }),
                    newAutomation: { [weak self] kind in self?.showAutomationEditor(nil, trigger: kind) },
                    saveWatch: { c.saveWatch($0, scanNow: $1) },
                    deleteWatch: { c.watchCommand($0, "") },
                    toggleWatch: { c.watchCommand($0, "toggle") },
                    scanNow: { c.watchCommand($0, "scan") },
                    scanBaseline: { c.watchCommand($0, "baseline") },
                    fix: { id, confirmed, done in
                        // Wait for the host: it refuses a flag this mirror
                        // hasn't shown yet, and the hub then asks.
                        // Safe to resend: a fix already started stays the one.
                        c.request("POST", "/findings/\(ControlClient.encodeSegment(id.uuidString))/fix",
                                  body: confirmed ? ["confirmed": true] : [:],
                                  retryUnanswered: true) { status, json in
                            done(.fromServer(status: status, json: json))
                        }
                    },
                    routeToSwitchboard: { id, room, confirmed, done in
                        var body: [String: Any] = room.map { ["room": $0.uuidString] } ?? [:]
                        if confirmed { body["confirmed"] = true }
                        c.request("POST", "/findings/\(ControlClient.encodeSegment(id.uuidString))/switchboard",
                                  body: body) { status, json in
                            done(.fromServer(status: status, json: json))
                        }
                    },
                    askSession: { id, sid, confirmed, done in
                        // Wait for the server's answer: an older server
                        // doesn't know the route. The user stays in the
                        // code review, as on the local window: the
                        // finding's row says it's in progress and opens
                        // the task.
                        // Safe to resend: the key makes a resend get the
                        // task the first send queued, even one done since.
                        c.request("POST", "/findings/\(ControlClient.encodeSegment(id.uuidString))/session",
                                  body: ["session": sid.uuidString, "confirmed": confirmed,
                                         "handOver": UUID().uuidString],
                                  retryUnanswered: true) { status, json in
                            done(HandOverReply.fromServer(status: status, json: json, olderServer: NSLocalizedString(
                                "the server runs an older Bromure — update it to hand findings to a session",
                                comment: "finding → session failure")))
                        }
                    },
                    sessionChoices: {
                        PeerMention.candidates(c.sessionStore.sessions.filter { !$0.isSwitchboard },
                                               excluding: nil, workspace: { c.profile(for: $0)?.name ?? "" })
                    },
                    openTask: { [weak self] id in self?.taskReviewWindows.open(taskID: id) },
                    setStatus: { id, status, note in
                        var body: [String: Any] = ["status": status.rawValue]
                        if let note { body["note"] = note }
                        c.findingCommand(id, "status", body: body)
                    },
                    markDuplicate: { id, of in
                        c.findingCommand(id, "duplicate", body: ["of": of.uuidString])
                    },
                    deleteFinding: { c.findingCommand($0, "") },
                    // Listed by the host, with the workspace's token.
                    fetchRepos: { [controller = c] pid in try await controller.automationSources.repos(pid) }))
            let host = NonMovableHostingView(rootView: view)
            host.sizingOptions = []   // never let board sizing resize the mirror window
            host.translatesAutoresizingMaskIntoConstraints = false
            kanbanHost = host
        }
        mount(kanbanHost!)
    }

    private func clearAutomationBoard() {
        guard controller.listModel.automationBoardSelected else { return }
        controller.listModel.automationBoardSelected = false
        kanbanHost?.removeFromSuperview()
    }

    // MARK: Coding-task board (mirrors the local stage surface)

    private var taskBoardHost: NSHostingView<CodingKanbanView>?

    // MARK: - Decisions inbox (the server's, read and answered from here)

    let inbox = DecisionInboxModel(host: nil)
    private var inboxSource: RemoteInboxHost?
    private var inboxHost: NSHostingView<DecisionInboxView>?

    /// The inbox's model reads this mirror (started once; its timer keeps
    /// the sidebar's counts fresh while another surface is up).
    func startInbox() {
        guard inboxSource == nil else { return }
        let source = RemoteInboxHost(controller: controller,
                                     openChat: { [weak self] in self?.selectSession($0) },
                                     openTask: { [weak self] _ in self?.showTaskBoard() })
        inboxSource = source
        inbox.host = source
        inbox.start()
    }

    /// The inbox on the stage — the home of a mirror that has sessions.
    func showInbox(tab: DecisionInboxModel.Tab? = nil) {
        startInbox()
        if let tab { inbox.tab = tab; inbox.openID = nil }
        clearSessionStage()
        clearTaskBoard()
        controller.listModel.gridSelected = false
        controller.listModel.selectedID = nil
        gridView?.removeFromSuperview()
        unmountTerminal()
        clearAutomationBoard()
        clearVMDashboard()
        clearDockerDashboard()
        clearKubeDashboard()
        clearRegistryDashboard()
        hideShownBrowser()
        setFilePaneOpen(false)
        if inboxHost == nil {
            let host = NSHostingView(rootView: DecisionInboxView(model: inbox))
            host.sizingOptions = []
            host.translatesAutoresizingMaskIntoConstraints = false
            inboxHost = host
        }
        controller.listModel.inboxSelected = true
        mount(inboxHost!)
        inbox.refresh()
        makeFirstResponder(inboxHost)
    }

    private func clearInbox() {
        guard controller.listModel.inboxSelected else { return }
        controller.listModel.inboxSelected = false
        inboxHost?.removeFromSuperview()
    }

    /// Review windows for the mirrored board: the diff is read from the
    /// remote guest over the tunnel; comments and stage moves POST to the
    /// host and the mirror confirms on poll.
    private lazy var taskReviewWindows = TaskReviewWindowManager(
        context: TaskReviewWindowManager.Context(
            store: { [weak self] in self?.controller.taskStore },
            fetchReview: { [weak self] task, base in
                guard let self, let wt = task.worktreeDir, !wt.isEmpty,
                      let parent = task.parentBranch, !parent.isEmpty else { return nil }
                let cmd = TaskReviewData.sessionCommand(dir: wt, base: base)
                guard let out = try? await self.controller.guestExec(
                    task.profileID, command: cmd, timeout: 30) else { return nil }
                return TaskReviewData.parse(out)
            },
            fetchSummary: { [weak self] task, target in
                guard let self, let branch = task.branch,
                      let root = task.rootRepo ?? task.worktreeDir else { return nil }
                let cmd = TaskReviewSummary.command(root: root, worktreeDir: task.worktreeDir,
                                                    branch: branch, target: target)
                guard let out = try? await self.controller.guestExec(
                    task.profileID, command: cmd, timeout: 20) else { return nil }
                return TaskReviewSummary.parse(out)
            },
            fetchFinalReport: { [weak self] task in
                guard let self, let data = await self.controller.fetchTaskTranscript(task.id) else { return nil }
                return TaskReviewSummary.finalReport(fromTranscript: String(decoding: data, as: UTF8.self),
                                                     agent: task.tool.rawValue)
            },
            openTerminal: { [weak self] task in self?.jumpToTask(task) },
            openTranscript: { [weak self] task in self?.taskTranscriptWindows.open(taskID: task.id) },
            accentHex: { [weak self] id in
                self?.controller.profile(for: id)?.color.hexInUI ?? "#888888"
            },
            workspaceName: { [weak self] id in
                self?.controller.profile(for: id)?.name ?? ""
            },
            finishPreference: { [weak self] task in
                TaskFinish.resolve(task: task.finish,
                                   workspace: self?.controller.profile(for: task.profileID)?.taskFinish,
                                   app: .merge)
            },
            sendBack: { [weak self] id in self?.controller.taskCommand(id, "send-back") },
            land: { [weak self] id, mode, target, keep, push in
                var body: [String: Any] = ["mode": mode.rawValue, "keepBranch": keep, "push": push]
                if let target { body["target"] = target }
                self?.sendLanding(id, "land", body: body)
            },
            retryLanding: { [weak self] id in self?.sendLanding(id, "retry-landing") },
            cancelLanding: { [weak self] id in self?.controller.taskCommand(id, "cancel-landing") },
            markDone: { [weak self] id in self?.controller.taskCommand(id, "mark-done") },
            markMerged: { [weak self] id in self?.controller.taskCommand(id, "mark-merged") },
            discard: { [weak self] id in self?.controller.taskCommand(id, "close-no-merge") },
            fetchBranches: { [weak self] task in
                guard let self, let root = task.rootRepo, !root.isEmpty else { return [] }
                let cmd = "git -C '" + root.replacingOccurrences(of: "'", with: "'\\''")
                    + "' for-each-ref refs/heads --format='%(refname:short)' 2>/dev/null | head -50"
                guard let out = try? await self.controller.guestExec(
                    task.profileID, command: cmd, timeout: 15) else { return [] }
                return out.split(whereSeparator: \.isNewline).map(String.init)
                    .filter { !$0.isEmpty && !$0.hasPrefix("wt/") }
            },
            addComment: { [weak self] id, text, file, line in
                var body: [String: Any] = ["text": text]
                if let file { body["file"] = file }
                if let line { body["line"] = line }
                self?.controller.taskCommand(id, "comment", body: body)
            },
            removeComment: { [weak self] id, cid in
                self?.controller.taskCommand(id, "comment-remove", body: ["comment": cid.uuidString])
            },
            setViewed: { [weak self] id, path, fp in
                var body: [String: Any] = ["path": path]
                if let fp { body["fingerprint"] = fp }
                self?.controller.taskCommand(id, "viewed", body: body)
            },
            relocate: { [weak self] task in
                // The host looks (one exec per candidate session); the
                // mirror shows what it found.
                guard let self, await self.controller.taskCommandReply(task.id, "locate", body: [:]) != nil
                else { return false }
                // The mirror shows the host looking (`isLocating`) at once.
                self.controller.foregroundKick()
                // Until the host's look ends (it tries one session after
                // another): as long as the mirror shows it looking, within
                // `locateWindow`; 20 s for a host that never shows it (older).
                // Review closed (the task cancelled) ends it at once.
                let controller = self.controller
                return await CodingTask.awaitLocate(task: { controller.taskStore.task(task.id) },
                                                    kick: { controller.foregroundKick() })
            }))

    /// Native planning-conversation windows for the mirrored board — the
    /// transcript is tailed from the remote guest over the tunnel and the
    /// input box types into the remote session, so the fat client gets the
    /// same "whole UI" plan experience as the host.
    /// The Quick Task panel (⇧⌥Space) planned a task on this host: start
    /// the planning interview there and open its window here, as the board does.
    func planQuickTask(_ id: UUID) {
        controller.taskCommand(id, "plan")
        planSessionWindows.open(taskID: id)
    }

    private lazy var planSessionWindows = PlanSessionWindowManager(
        context: PlanSessionWindowManager.Context(
            store: { [weak self] in self?.controller.taskStore },
            fetchTranscript: { [weak self] task in
                guard let self, let since = task.validationRequestedAt,
                      let cmd = CodingTaskEngine.planTranscriptCommand(
                          guestCwd: ScheduledAutomationEngine.guestPath(task.repoPath),
                          since: Int(since.timeIntervalSince1970))
                else { return nil }
                return try? await self.controller.guestExec(
                    task.profileID, command: cmd, timeout: 15)
            },
            send: { [weak self] profileID, branch, text in
                guard let self,
                      let index = await self.remoteTabIndex(profileID: profileID,
                                                            branch: branch)
                else { return false }
                // Only into a RUNNING agent: a tab whose agent exited is a
                // bare shell, which would run the text as commands. Asked of
                // the pane's process tree (AgentPaneProbe).
                let probe = (try? await self.controller.guestExec(
                    profileID, command: AgentPaneProbe.command(window: index), timeout: 8)) ?? ""
                guard case .running? = AgentPaneProbe.parse(probe) else { return false }
                // By the task's branch, re-checked in the guest at send time:
                // the index above may be another tab's by then.
                // Typed by the server itself when it can (one request, and
                // its attached Sidecars type natively), else step by step.
                let target = PaneTarget.task(branch: branch)
                let typed: String?
                if case .output(let o) = await self.controller.typeIntoPane(profileID, target: target, text: text) {
                    typed = o
                } else {
                    typed = await PaneTypeGuard.runType(target: target, text: text, exec: {
                        try? await self.controller.guestExec(profileID, command: $0, timeout: PaneTypeGuard.execTimeout)
                    })
                }
                guard let out = typed else { return false }
                // Held (a dialog is up) or failed: not typed.
                return PaneTypeGuard.typed(in: out)
            },
            sendKeys: { [weak self] profileID, branch, keys in
                guard let self, !keys.isEmpty,
                      let index = await self.remoteTabIndex(profileID: profileID,
                                                            branch: branch)
                else { return false }
                // Same guard as the host engine: keys sent before the
                // picker is ON SCREEN land in the chat input and interrupt
                // the tool call ("user declined"). Wait for it.
                let probe = CodingTaskEngine.pickerVisibleCommand(tabIndex: index)
                var visible = false
                for _ in 0..<15 {
                    if (try? await self.controller.guestExec(
                        profileID, command: probe, timeout: 8)) != nil {
                        visible = true
                        break
                    }
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                }
                guard visible else { return false }
                return (try? await self.controller.guestExec(
                    profileID,
                    command: PaneTypeGuard.answerKeysCommand(
                        target: .task(branch: branch), keys: keys),
                    timeout: 60)) != nil
            },
            openTerminal: { [weak self] task in self?.jumpToTask(task) },
            accentHex: { [weak self] id in
                self?.controller.profile(for: id)?.color.hexInUI ?? "#888888"
            },
            workspaceName: { [weak self] id in
                self?.controller.profile(for: id)?.name ?? ""
            },
            liveBranch: { [weak self] task in
                guard let self, let slug = task.branchSlug else { return nil }
                if let b = self.controller.tabsModel(for: task.profileID)?.tabs.first(where: {
                    AutomationBoard.branchMatches($0.worktreeBranch, slug: slug)
                })?.worktreeBranch { return b }
                // Detached on the server: the mirror may not carry a tab
                // roster — ask the remote guest's tmux directly.
                guard slug.allSatisfy({ $0.isLowercase || $0.isNumber || $0 == "-" })
                else { return nil }
                let cmd = "tmux list-windows -t bromure -F '#{@worktree}' 2>/dev/null"
                guard let out = try? await self.controller.guestExec(
                    task.profileID, command: cmd, timeout: 8) else { return nil }
                return out.split(whereSeparator: \.isNewline).map(String.init)
                    .first { AutomationBoard.branchMatches($0, slug: slug) }
            },
            liveItems: { [weak self] task in
                // Streamed sessions relay through the host: page new items
                // by cursor each poll tick; an empty non-live reply means no
                // stream — fall back to the transcript mirror.
                guard let self else { return nil }
                var cache = self.planStreamItems[task.id] ?? (session: "", items: [])
                guard let resp = await self.controller.taskCommandReply(
                    task.id, "plan-events", body: ["since": cache.items.count])
                else { return cache.items.isEmpty ? nil : cache.items }
                let live = resp["live"] as? Bool ?? false
                let token = resp["session"] as? String ?? ""
                var new = ((resp["items"] as? [[String: Any]]) ?? [])
                    .compactMap(TranscriptItemWire.decode)
                let base = resp["since"] as? Int ?? cache.items.count
                if (!token.isEmpty && token != cache.session && !cache.session.isEmpty)
                    || base < cache.items.count {
                    // Different session (Plan retry reused the branch) — the
                    // cache belongs to the dead one. Never splice: drop it
                    // and refetch this session from the top.
                    cache = (session: token, items: [])
                    if let full = await self.controller.taskCommandReply(
                        task.id, "plan-events", body: ["since": 0]) {
                        new = ((full["items"] as? [[String: Any]]) ?? [])
                            .compactMap(TranscriptItemWire.decode)
                    } else {
                        new = []
                    }
                    cache.items = new
                } else if !new.isEmpty {
                    cache.items += new
                }
                cache.session = token
                self.planStreamItems[task.id] = cache
                return (cache.items.isEmpty && !live) ? nil : cache.items
            },
            sendAnswers: { [weak self] task, answers in
                guard let self else { return false }
                let payload = answers.map { a -> [String: Any] in
                    var d: [String: Any] = ["question": a.question,
                                            "labels": a.labels]
                    if let o = a.other { d["other"] = o }
                    return d
                }
                // Past the host writer's 30 s stall limit: the host answers
                // once the driver took the answer (or couldn't), and a reply
                // cut short here would type it again by keystrokes.
                let resp = await self.controller.taskCommandReply(
                    task.id, "plan-cmd",
                    body: ["type": "answer", "answers": payload], recvTimeoutSeconds: 45)
                return resp?["ok"] as? Bool ?? false
            },
            sendUser: { [weak self] task, text in
                guard let self else { return nil }
                let resp = await self.controller.taskCommandReply(
                    task.id, "plan-cmd", body: ["type": "user", "text": text], recvTimeoutSeconds: 45)
                // ok:false / error / old host → nil → the tmux typing path.
                guard resp?["ok"] as? Bool == true else { return nil }
                return true
            },
            onReap: { [weak self] taskID in
                self?.planStreamItems[taskID] = nil
            }))

    /// Fat-client cache of streamed plan items, per task — grown by the
    /// `plan-events` cursor pages the context's liveItems closure fetches.
    /// The session token detects a Plan retry that reused the branch, so
    /// the cache resets instead of splicing two sessions' transcripts.
    private var planStreamItems: [UUID: (session: String, items: [TranscriptItem])] = [:]

    /// tmux window index for a branch: mirrored roster first, remote
    /// guest tmux when the session runs detached on the server.
    private func remoteTabIndex(profileID: Profile.ID, branch: String) async -> Int? {
        if let i = controller.tabsModel(for: profileID)?.tabs
            .first(where: { $0.worktreeBranch == branch })?.index {
            return i
        }
        guard CodingTaskEngine.isSafeBranch(branch) else { return nil }
        let cmd = "tmux list-windows -t bromure -F '#{window_index} #{@worktree}' "
            + "2>/dev/null | awk -v b='\(branch)' '$2==b {print $1; exit}'"
        guard let out = try? await controller.guestExec(
            profileID, command: cmd, timeout: 8) else { return nil }
        return Int(out.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Finished-task transcript windows for the mirrored board — read from
    /// the remote workspace's home over the tunnel.
    private lazy var taskTranscriptWindows = TaskTranscriptWindowManager(
        context: TaskTranscriptWindowManager.Context(
            store: { [weak self] in self?.controller.taskStore },
            fetch: { [weak self] task in
                // The HOST resolves the transcript (vsock when the
                // workspace runs, ext4 home-image read when it's off) —
                // the mirror just asks over the tunnel.
                guard let self else { return nil }
                let host = self.controller.host
                let path = "/tasks/\(ControlClient.encodeSegment(task.id.uuidString))/transcript"
                // Decoded off the main thread (see fetchSessionTranscript).
                return await Task.detached(priority: .userInitiated) { () -> String? in
                    guard let resp = try? RemoteTransport.bulkClient(for: host).request("GET", path),
                          resp.status == 200,
                          let b64 = resp.json["transcript"] as? String,
                          let data = Data(base64Encoded: b64) else { return nil }
                    return String(decoding: data, as: UTF8.self)
                }.value
            },
            workspaceName: { [weak self] id in
                self?.controller.profile(for: id)?.name ?? ""
            },
            accentHex: { [weak self] id in
                self?.controller.profile(for: id)?.color.hexInUI ?? "#888888"
            }))

    private func jumpToTask(_ task: CodingTask) {
        guard let slug = task.branchSlug,
              let tab = controller.tabsModel(for: task.profileID)?.tabs.first(where: {
                  AutomationBoard.branchMatches($0.worktreeBranch, slug: slug)
              }) else { return }
        // Its agent's session, as the local window opens it: the chat, where
        // a question it asks is answered in line. The workspace's page was
        // a VM dashboard, with no way to answer.
        if let s = controller.sessionStore.session(profileID: task.profileID, windowIndex: tab.index) {
            selectSession(s.id)
        } else {
            showWorkspace(task.profileID, window: tab.index)
        }
        makeKeyAndOrderFront(nil)
    }

    /// A Merge (or Merge & Push, a batch, a Retry) the user is waiting on.
    /// It went out once and was forgotten: a pooled connection that died
    /// while idle failed it at once, and a refusal came back to no one —
    /// the click did nothing. Now a request that got no answer is sent once
    /// more (safe: the host starts one landing at a time and ignores the
    /// same Merge while it runs), and one that still didn't go, or that the
    /// host refused, says so.
    private func sendLanding(_ id: UUID, _ action: String, body: [String: Any]? = nil) {
        let token = controller.beginOutgoing()
        controller.request("POST", "/tasks/\(ControlClient.encodeSegment(id.uuidString))/\(action)",
                           body: body, retryUnanswered: true) { [weak self] status, json in
            guard let self else { return }
            self.controller.endOutgoing(token)
            guard let why = Self.landingFailure(status: status, json: json) else { return }
            FatClientLog.log("landing \(action) \(id.uuidString): \(why)")
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = status == nil
                ? NSLocalizedString("The merge may not have started", comment: "fat client: landing failed")
                : NSLocalizedString("The merge didn't start", comment: "fat client: landing failed")
            alert.informativeText = why
            alert.addButton(withTitle: NSLocalizedString("OK", comment: ""))
            self.controller.presentSheet(alert)
        }
    }

    /// What to tell the user about a landing request's answer; nil when it
    /// went (an older host answers `{"ok": true}` whatever happened).
    nonisolated static func landingFailure(status: Int?, json: [String: Any]) -> String? {
        guard let status else {
            return NSLocalizedString("The host didn't answer, even when asked twice. Look at the task's card: if it is still in Review and not landing, check the connection and merge it again.",
                                     comment: "fat client: landing failed")
        }
        if (200..<300).contains(status), json["ok"] as? Bool != false { return nil }
        return (json["error"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? String(format: NSLocalizedString("The host refused it (HTTP %d).", comment: "fat client: landing failed"), status)
    }

    /// The session (or room) a handed-off task was given to, as the local
    /// window shows it. Not wired before: Open Session did nothing.
    private func openAssignee(_ task: CodingTask) {
        guard let a = task.assignment else { return }
        switch a.kind {
        case .session: selectSession(a.id)
        case .room: showRoom(a.id)
        case .worktree: jumpToTask(task)
        case .switchboard:
            if let sb = controller.sessionStore.sessions.first(where: { $0.isSwitchboard && !$0.isDeleted }) {
                selectSession(sb.id)
            }
        }
        makeKeyAndOrderFront(nil)
    }

    func showTaskBoard() {
        clearInbox()
        clearSessionStage()
        controller.listModel.gridSelected = false
        controller.listModel.selectedID = nil
        controller.listModel.taskBoardSelected = true
        gridView?.removeFromSuperview()
        unmountTerminal()
        clearAutomationBoard()
        clearVMDashboard()
        clearDockerDashboard()
        clearKubeDashboard()
        clearRegistryDashboard()
        hideShownBrowser()
        // Same as showAutomationBoard: the file column lives outside the
        // stage here, so it would linger next to the board. Collapse it.
        setFilePaneOpen(false)
        if taskBoardHost == nil {
            let c = controller
            let view = CodingKanbanView(
                store: c.taskStore,
                model: c.listModel,
                profilesProvider: { c.profiles },
                toolSpecs: { c.readyToolSpecs(for: $0) },
                actions: CodingKanbanView.Actions(
                    start: { c.taskCommand($0, "start") },
                    plan: { [weak self] id in
                        c.taskCommand(id, "plan")
                        // The interview runs in the native plan window,
                        // mirrored over the tunnel.
                        self?.planSessionWindows.open(taskID: id)
                    },
                    openReview: { [weak self] id in self?.taskReviewWindows.open(taskID: id) },
                    jumpToRun: { [weak self] task in self?.jumpToTask(task) },
                    moveToTesting: { c.taskCommand($0, "to-testing") },
                    backToInProgress: { c.taskCommand($0, "to-in-progress") },
                    merge: { [weak self] id in self?.taskReviewWindows.open(taskID: id, confirm: .merge) },
                    mergeBatch: { [weak self] ids, push in
                        guard let first = ids.first else { return }
                        self?.sendLanding(first, "merge-batch",
                                          body: ["with": ids.dropFirst().map(\.uuidString), "push": push])
                    },
                    closeNoMerge: { c.taskCommand($0, "close-no-merge") },
                    markDone: { c.taskCommand($0, "mark-done") },
                    stop: { c.taskCommand($0, "stop") },
                    startOver: { c.taskCommand($0, "start-over") },
                    reorder: { c.taskCommand($0, "rank", body: ["rank": $1]) },
                    delete: { c.deleteTask($0) },
                    save: { c.upsertTask($0) },
                    takesAttachments: { c.hostTakesAttachments },
                    saveWithAttachments: { task, add, remove, done in
                        // The task, then its files, in pieces, over the tunnel.
                        Task { @MainActor in done(await c.saveTask(task, adding: add, removing: remove)) }
                    },
                    validate: { task in
                        c.upsertTask(task)
                        c.taskCommand(task.id, "validate")
                    },
                    openPlanSession: { [weak self] id in
                        self?.planSessionWindows.open(taskID: id)
                    },
                    destroy: { c.taskCommand($0, "destroy") },
                    resume: { c.taskCommand($0, "resume") },
                    openTranscript: { [weak self] id in
                        self?.taskTranscriptWindows.open(taskID: id)
                    },
                    assignees: {
                        TaskAssigneeChoices(
                            sessions: c.sessionStore.sessions
                                .filter { !$0.isDeleted && !$0.isArchived && !$0.isSwitchboard }
                                .map { .init(id: $0.id, label: $0.nickname.map { "@" + $0 } ?? $0.title,
                                             workspace: c.profile(for: $0.profileID)?.name ?? "", busy: false,
                                             profileID: $0.profileID) },
                            rooms: c.roomStore.rooms.filter { $0.archivedAt == nil }
                                .map { .init(id: $0.id, name: $0.name) })
                    },
                    assign: { id, a in
                        if let a {
                            c.taskCommand(id, "assign", body: RemoteHostController.assignBody(a))
                        } else {
                            c.taskCommand(id, "assign", body: ["kind": "none"])
                        }
                    },
                    answer: { id, ask, text, files in
                        // The server's word on it: refused (the agent asked
                        // again), or not answered — the sheet keeps the text.
                        // The server replies once the answer went (its scan
                        // included): wait for it.
                        var body: [String: Any] = ["text": text]
                        if let ask { body["ask"] = ask.uuidString }
                        // Dropped files go with it, as a remote new session's do;
                        // the server lands them in the asker's inbox.
                        if !files.isEmpty {
                            guard let wire = await RemoteHostController.answerAttachmentWire(files) else { return false }
                            body["attachments"] = wire
                        }
                        let r = await c.taskCommandReply(id, "answer", body: body, recvTimeoutSeconds: 180)
                        return RemoteHostController.answerAccepted(r)
                    },
                    answerAttachmentLimit: RemoteHostController.answerAttachmentLimit,
                    recall: { c.taskCommand($0, "recall", body: $1.map { ["run": $0] }) },
                    openAssignee: { [weak self] task in self?.openAssignee(task) },
                    retryLanding: { [weak self] id in self?.sendLanding(id, "retry-landing") },
                    check: { c.taskCommand($0, "check", body: ["run": $1]) },
                    setBudget: { c.setTaskBudget($0, $1, $2) },
                    setSize: { c.setTaskSize($0, $1, model: $2, sendBack: $3) },
                    offersSizes: { c.sizesTasks },
                    offersBudgets: { c.hostHasBudgets },
                    offersChecks: { c.checksTasks }),
                sessionStore: c.sessionStore)
            let host = NonMovableHostingView(rootView: view)
            host.sizingOptions = []
            host.translatesAutoresizingMaskIntoConstraints = false
            taskBoardHost = host
        }
        mount(taskBoardHost!)
    }

    private func clearTaskBoard() {
        guard controller.listModel.taskBoardSelected else { return }
        controller.listModel.taskBoardSelected = false
        taskBoardHost?.removeFromSuperview()
    }

    // MARK: - Sessions-first home (mirrored from the server)

    private var sessionsFirst: Bool { controller.listModel.sessionsFirst }

    /// On every snapshot: turn the home on once the server reports sessions
    /// (off again if it stops), pick up a session started from here, and
    /// re-plan the stage for whatever changed.
    private func syncSessionsHome() {
        let supported = controller.supportsSessions
        if controller.listModel.sessionsFirst != supported {
            controller.listModel.sessionsFirst = supported
            if !supported { clearSessionStage() }
        }
        guard supported else { return }
        if !didShowSessionsHome {
            didShowSessionsHome = true
            selectInitialSession()
            return
        }
        if let pending = pendingSelectSessionID, controller.sessionStore.session(pending) != nil {
            pendingSelectSessionID = nil
            selectSession(pending)
            return
        }
        // The new-session screen holds the workspaces by value: rebuild it
        // when they changed under it (the first one just saved on the server).
        if controller.listModel.newSessionSelected, newSessionWorkspacesKey != workspacesKey() {
            showNewSession()
            return
        }
        sessionStageDidChange()
    }

    /// Delete a session on the server — after a word when its agent is
    /// running; at once otherwise. The stage moves on when it was on show.
    /// The toast that offers Undo after a quick action.
    private lazy var toasts = UndoToastHost(window: self)
    private var flagsMonitor: Any?

    /// "Delete workspace" on the server's machine — the local window's
    /// question, then DELETE /profiles/<id>. A running workspace is refused
    /// there (shut it down first); the server's reason is shown.
    private func confirmDeleteWorkspace(_ id: UUID) {
        guard let p = controller.profile(for: id) else { return }
        let alert = NSAlert()
        alert.messageText = String(format: NSLocalizedString("Delete workspace “%@”?", comment: "delete workspace"), p.name)
        alert.informativeText = NSLocalizedString(
            "Removes its disk, settings, and SSH key. The mounted host folder is untouched.",
            comment: "delete workspace")
        alert.addButton(withTitle: NSLocalizedString("Delete", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        alert.buttons.first?.hasDestructiveAction = true
        let go: (NSApplication.ModalResponse) -> Void = { [weak self] r in
            guard r == .alertFirstButtonReturn, let self else { return }
            self.controller.request("DELETE", "/profiles/\(ControlClient.encodeSegment(id.uuidString))") { [weak self] status, json in
                guard status != 200 else { self?.controller.workspaceDeleted(id); return }
                let why = (json["error"] as? String) ?? NSLocalizedString(
                    "The server didn't answer.", comment: "delete workspace failure")
                let fail = NSAlert()
                fail.messageText = String(format: NSLocalizedString("Couldn't delete “%@”", comment: "delete workspace failure"), p.name)
                fail.informativeText = why
                guard let self else { return }
                fail.beginSheetModal(for: self)
            }
        }
        alert.beginSheetModal(for: self, completionHandler: go)
    }

    /// "Wipe and Restore…" / "Clear Compromised Mark…" on a remote workspace
    /// marked compromised: asked here, done by the server.
    private func confirmCompromiseRemedy(_ id: UUID, _ remedy: CompromiseRemedy) {
        guard let p = controller.profile(for: id) else { return }
        let (title, message, button) = ACAppDelegate.compromiseActionParts(remedy, name: p.name)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        alert.buttons.first?.hasDestructiveAction = true
        alert.buttons.first?.keyEquivalent = ""   // an explicit click, never Return
        let go: (NSApplication.ModalResponse) -> Void = { [weak self] r in
            guard r == .alertFirstButtonReturn, let self else { return }
            self.controller.request("POST", "/profiles/\(ControlClient.encodeSegment(id.uuidString))/compromised",
                                    body: ["action": remedy.rawValue]) { [weak self] status, json in
                guard status != 200, let self else { return }
                let fail = NSAlert()
                fail.messageText = String(format: remedy == .wipe
                    ? NSLocalizedString("Couldn't wipe “%@”", comment: "compromised workspace")
                    : NSLocalizedString("Couldn't clear the mark on “%@”", comment: "compromised workspace"), p.name)
                fail.informativeText = (json["error"] as? String) ?? NSLocalizedString(
                    "The server didn't answer.", comment: "delete workspace failure")
                fail.beginSheetModal(for: self)
            }
        }
        alert.beginSheetModal(for: self, completionHandler: go)
    }

    private func confirmDeleteSession(_ id: UUID) {
        guard let s = controller.sessionStore.session(id) else { return }
        if SessionHome.branchNeedsWord(s) { askBranchFate(s, deleting: true); return }
        let perform = { [weak self] in
            guard let self else { return }
            self.controller.sessionCommand(id, "delete")
            if self.selectedSessionID == id { self.clearSessionStage(); self.showNewSession() }
        }
        guard SessionHome.isAgentLive(s, in: controller.listModel) else { perform(); return }
        let alert = NSAlert()
        alert.messageText = String(format: NSLocalizedString("Delete “%@”?", comment: "delete session"), s.title)
        alert.informativeText = NSLocalizedString("The agent stops and the session leaves the list. Its folder stays on the machine.", comment: "delete session")
        alert.addButton(withTitle: NSLocalizedString("Delete", comment: "delete session"))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        alert.beginSheetModal(for: self) { resp in
            guard resp == .alertFirstButtonReturn else { return }
            perform()
        }
    }

    /// Archiving or deleting a branch session with unmerged work (on the
    /// server): keep the branch or discard it.
    private func askBranchFate(_ s: AgentSession, deleting: Bool) {
        let id = s.id
        BranchAlerts.askFate(s, deleting: deleting, on: self) { [weak self] discard in
            guard let self else { return }
            if discard {
                self.controller.sessionCommand(id, "branch-discard")
            } else {
                self.controller.sessionCommand(id, "branch-keep")
                self.controller.sessionCommand(id, deleting ? "delete" : "archive")
            }
            if (deleting || discard), self.selectedSessionID == id { self.clearSessionStage(); self.showNewSession() }
        }
    }

    // MARK: Machine-tab worktree actions (the Machines list's tab menu)

    /// The same actions the host's tab menu offers, as sheets on this window;
    /// the guest work goes through the server's /sessions/{id}/worktree.
    private func tabAction(_ id: Profile.ID, index: Int, action: TabAction) {
        guard let m = controller.tabsModel(for: id), let tab = m.tabs.first(where: { $0.index == index }) else { return }
        let tool = controller.profile(for: id)?.tool.rawValue ?? "claude"
        switch action {
        case .removeWorktree, .attachTerminal:
            if action == .removeWorktree {
                guard let branch = tab.worktreeBranch else { return }
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = String(format: NSLocalizedString("Discard worktree “%@”?", comment: ""), tab.shownLabel)
                alert.informativeText = String(format: NSLocalizedString(
                    "Removes the checkout and deletes branch “%@”. Any commits on this branch that haven't been merged will be lost.",
                    comment: ""), branch)
                alert.addButton(withTitle: NSLocalizedString("Discard", comment: ""))
                alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
                alert.buttons.first?.hasDestructiveAction = true
                alert.beginSheetModal(for: self) { [weak self] resp in
                    guard resp == .alertFirstButtonReturn, let self else { return }
                    self.controller.worktree(id, index: index, action: .removeWorktree)
                    self.controller.closeTab(id, index: index)
                }
            } else {
                controller.worktree(id, index: index, action: action)
            }
        case .newWorktree:
            // A tab that is a session's: the session's own New Branch sheet.
            if let s = controller.sessionStore.sessions.first(where: {
                $0.profileID == id && $0.windowIndex == index && !$0.isDeleted && !$0.hasEnded }) {
                selectSession(s.id)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                    self?.controller.listModel.newBranchRequest = s.id
                }
                return
            }
            guard let cwd = tab.cwd, !cwd.isEmpty else { return }
            let alert = NSAlert()
            alert.messageText = NSLocalizedString("New worktree", comment: "")
            alert.informativeText = NSLocalizedString(
                "Creates a git worktree branched from this tab's current commit and opens a nested agent in it.", comment: "")
            alert.addButton(withTitle: NSLocalizedString("Create", comment: ""))
            alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
            let box = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 96))
            let name = NSTextField(frame: NSRect(x: 0, y: 68, width: 320, height: 24))
            name.placeholderString = NSLocalizedString("Task name (e.g. Website refactoring)", comment: "")
            let tools = NSPopUpButton(frame: NSRect(x: 0, y: 36, width: 320, height: 24))
            let names = controller.hostOffer.tools(on: id).map(\.rawValue)
            tools.addItems(withTitles: names)
            tools.selectItem(withTitle: names.contains(tool) ? tool : "claude")
            let prompt = NSTextField(frame: NSRect(x: 0, y: 4, width: 320, height: 24))
            prompt.placeholderString = NSLocalizedString("Initial prompt (optional)", comment: "")
            [name, tools, prompt].forEach(box.addSubview)
            alert.accessoryView = box
            alert.window.initialFirstResponder = name
            alert.beginSheetModal(for: self) { [weak self] resp in
                let n = name.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                guard resp == .alertFirstButtonReturn, !n.isEmpty, let self else { return }
                let t = tools.titleOfSelectedItem ?? tool
                let p = prompt.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                self.controller.worktreeCommand(id, "create", args: [cwd, AgentSession.worktreeSlug(n), "\(n) (\(t))", t, p])
            }
        case .merge:
            guard let branch = tab.worktreeBranch, let root = tab.rootRepo else { return }
            // Destinations: the parent chain through the worktree tabs, then
            // the repository's own branch.
            var chain: [(branch: String, label: String)] = []
            var pb = tab.parentBranch
            var guardCount = 0
            while let b = pb, !b.isEmpty, guardCount < 8 {
                if let parent = m.tabs.first(where: { $0.worktreeBranch == b }) {
                    chain.append((b, parent.shownLabel)); pb = parent.parentBranch
                } else {
                    chain.append((b, String(format: NSLocalizedString("%@ (repo root)", comment: ""), b))); break
                }
                guardCount += 1
            }
            guard !chain.isEmpty else { return }
            let alert = NSAlert()
            alert.messageText = String(format: NSLocalizedString("Merge “%@”", comment: ""), tab.shownLabel)
            alert.informativeText = NSLocalizedString(
                "Runs the merge in a new tab in the destination's checkout. Uncommitted work on the branch is committed first by the coding agent, so nothing is left behind; conflicts start the agent right there to resolve them. The worktree isn't discarded — use “Discard worktree” once you're happy.",
                comment: "")
            alert.addButton(withTitle: NSLocalizedString("Merge", comment: ""))
            alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
            let canPR = controller.profile(for: id)?.hasGitHubCredential ?? false
            if canPR { alert.addButton(withTitle: NSLocalizedString("Create Pull Request", comment: "")) }
            let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 320, height: 25))
            for (i, d) in chain.enumerated() {
                popup.addItem(withTitle: i == 0 ? d.label
                    : String(format: NSLocalizedString("%@  ⚠︎ skips intermediates", comment: ""), d.label))
            }
            alert.accessoryView = popup
            alert.beginSheetModal(for: self) { [weak self] resp in
                guard let self else { return }
                let target = chain[popup.indexOfSelectedItem].branch
                let args = [branch, target, root, tab.shownLabel, tool]
                switch resp {
                case .alertFirstButtonReturn: self.controller.worktreeCommand(id, "merge", args: args)
                case .alertThirdButtonReturn where canPR: self.controller.worktreeCommand(id, "pr", args: args)
                default: break
                }
            }
        case .resolveConflicts:
            guard let dir = tab.cwd else { return }
            controller.worktreeCommand(id, "resolve", args: [dir, tool])
        case .createAutomation:
            showAutomationEditor(nil, prefill: AutomationPrefill(profileID: id, repoPath: tab.cwd ?? "~"))
        }
    }

    /// See UnifiedSessionWindow.newSessionWorkspacesKey.
    private var newSessionWorkspacesKey = ""
    private func workspacesKey() -> String {
        controller.profiles.map { "\($0.id.uuidString)|\($0.name)|\($0.allToolSpecs.map(\.tool.rawValue).joined(separator: ","))" }
            .joined(separator: ";")
    }

    private static let remoteSelectedSessionKey = "sessions.remote.selected"

    private func selectInitialSession() {
        let remembered = UserDefaults.standard.string(forKey: Self.remoteSelectedSessionKey)
            .flatMap(UUID.init(uuidString:))
        // Home is the decisions inbox, as on the server's own window — once
        // there's a workspace to have agents in.
        if !controller.profiles.isEmpty {
            showInbox()
        } else if let s = SessionHome.initialSession(in: controller.sessionStore, model: controller.listModel,
                                                     remembered: remembered) {
            selectSession(s.id)
        } else {
            showNewSession()
        }
    }

    /// The session actions, for windows of their own (the review).
    var stageActions: SessionStageActions { sessionStageActions }

    /// A remote machine's branches: listed over the tunnel; opening and
    /// discarding go to the server.
    private var fleetPrompter: FleetAdmissionPrompter?

    private lazy var branchesWindows = BranchesWindowManager(
        context: BranchesWindowManager.Context(
            machineName: { [weak self] id in self?.controller.profile(for: id)?.name ?? "" },
            list: { [weak self] id in
                guard let self, let out = try? await self.controller.guestExec(id, command: WorktreeEntry.guestCommand, timeout: 30)
                else { return nil }
                return WorktreeEntry.parse(out)
            },
            sessions: { [weak self] in self?.controller.sessionStore.sessions ?? [] },
            openSession: { [weak self] pid, e, tool in
                guard let self else { return }
                let c = self.controller
                Task { @MainActor [weak self] in
                    guard let self, let id = await c.openWorktreeSession(profileID: pid, entry: e, tool: tool) else { return }
                    if c.sessionStore.session(id) != nil { self.selectSession(id) }
                    else { self.pendingSelectSessionID = id }
                }
            },
            selectSession: { [weak self] id in
                self?.selectSession(id)
                self?.makeKeyAndOrderFront(nil)
            },
            review: { [weak self] id in self?.sessionReviews.open(sessionID: id) },
            discard: { [weak self] pid, e, s in
                self?.controller.discardWorktree(profileID: pid, entry: e, session: s?.id)
            },
            defaultTool: { [weak self] id in self?.controller.profile(for: id)?.tool ?? .claude }))

    /// Review windows over the mirror: the diff is read from the remote
    /// machine over the tunnel; comments and viewed marks live on the
    /// server's session record (the mirror shows them on the next poll).
    private lazy var sessionReviews = SessionReviewWindowManager(
        context: SessionReviewWindowManager.Context(
            session: { [weak self] id in self?.controller.sessionStore.session(id) },
            fetch: { [weak self] id, base, focus in
                guard let self, let s = self.controller.sessionStore.session(id) else { return nil }
                let cmd = TaskReviewData.sessionCommand(dir: SessionHome.guestPath(s.cwd), base: base,
                                                        focusFiles: focus)
                guard let out = try? await self.controller.guestExec(s.profileID, command: cmd, timeout: 30)
                else { return nil }
                return TaskReviewData.parse(out)
            },
            addComment: { [weak self] id, text, file, line in
                var body: [String: Any] = ["op": "add", "text": text]
                if let file { body["file"] = file }
                if let line { body["line"] = line }
                self?.controller.sessionCommand(id, "review", body: body)
            },
            removeComment: { [weak self] id, cid in
                self?.controller.sessionCommand(id, "review", body: ["op": "remove", "comment": cid.uuidString])
            },
            setViewed: { [weak self] id, path, fp in
                var body: [String: Any] = ["op": "viewed", "path": path]
                if let fp { body["fingerprint"] = fp }
                self?.controller.sessionCommand(id, "review", body: body)
            },
            send: { [weak self] id in self?.controller.sessionCommand(id, "review", body: ["op": "send"]) },
            actions: { [weak self] in self?.sessionStageActions ?? SessionStageActions() },
            accentHex: { [weak self] id in self?.controller.profile(for: id)?.color.hexInUI ?? "#888888" },
            workspaceName: { [weak self] id in self?.controller.profile(for: id)?.name ?? "" }))

    private var sessionStageActions: SessionStageActions {
        var a = baseSessionStageActions
        // A board task's session: its brief, and the server's Restart Session.
        a.boardTask = { [weak self] id in
            guard let c = self?.controller,
                  let t = c.taskStore.tasks.first(where: { $0.sessionID == id && $0.stage != .done })
            else { return nil }
            let tid = t.id
            return BoardTaskLink(title: t.title, brief: t.details,
                                 restart: t.stage == .inProgress ? { [weak c] in c?.taskCommand(tid, "resume") } : nil,
                                 lastError: t.lastError)
        }
        return a
    }

    private var baseSessionStageActions: SessionStageActions {
        SessionStageActions(
            resume: { [weak self] id in self?.controller.sessionCommand(id, "resume") },
            close: { [weak self] id in self?.controller.sessionCommand(id, "close") },
            rename: { [weak self] id, title in
                self?.controller.renameSession(id, title)
            },
            setNickname: { [weak self] id, nick, reclaim in
                // Checked against the mirror first (`checkNickname`); the
                // server checks again.
                self?.controller.sessionCommand(id, "nickname", body: ["nickname": nick, "reclaim": reclaim])
                return nil
            },
            checkNickname: { [weak self] id, nick in
                self?.controller.sessionStore.checkNickname(id, nick) ?? .ok
            },
            resumeWith: { [weak self] id, text in
                self?.controller.sessionCommand(id, "resume", body: ["message": text])
            },
            // Files on the composer (pasted, dropped, or brought from the
            // live chat when the session paused) go with the resume.
            resumeWithFiles: { [weak self] id, text, files in
                await self?.controller.resumeSession(id, message: text, files: files) ?? .failed
            },
            forget: { [weak self] id in
                guard let self else { return }
                self.controller.sessionCommand(id, "forget")
                if self.selectedSessionID == id { self.clearSessionStage(); self.showNewSession() }
            },
            archive: { [weak self] id in
                guard let self else { return }
                if let s = self.controller.sessionStore.session(id), SessionHome.branchNeedsWord(s) {
                    self.askBranchFate(s, deleting: false)
                    return
                }
                let title = self.controller.sessionStore.session(id)?.title ?? ""
                self.controller.sessionCommand(id, "archive")
                self.toasts.show(String(format: NSLocalizedString("Archived %@", comment: "undo toast"),
                                        UndoToastHost.quoted(title))) { [weak self] in
                    self?.controller.sessionCommand(id, "unarchive")
                }
            },
            unarchive: { [weak self] id in self?.controller.sessionCommand(id, "unarchive") },
            delete: { [weak self] id in self?.confirmDeleteSession(id) },
            teleport: { [weak self] id in
                guard let c = self?.controller, let s = c.sessionStore.session(id), c.teleports(s) else { return nil }
                return { [weak self] in
                    TeleportWindow.show(s, others: { (NSApp.delegate as? ACAppDelegate)?.teleportServers(besides: c.host.id) ?? [] },
                                        request: { await c.teleport(id, $0) },
                                        open: { [weak self] in self?.showTeleported($0) },
                                        settings: { [weak self] in self?.openTeleportSettings($0, $1) })
                }
            },
            newWorktree: { [weak self] id, req in
                guard let self else { return }
                let c = self.controller
                Task { @MainActor in
                    guard let newID = await c.startWorktreeSession(from: id, name: req.name, tool: req.tool,
                                                                   message: req.message, initGit: req.initGit,
                                                                   base: req.base) else { return }
                    // The mirror gets it with the next poll; select it then.
                    if c.sessionStore.session(newID) != nil { self.selectSession(newID) }
                    else { self.pendingSelectSessionID = newID }
                }
            },
            gitState: { [weak self] id in await self?.controller.sessionGitState(id) },
            hostOffer: { [weak self] in self?.controller.hostOffer ?? .everything },
            mergeBranch: { [weak self] id, into, squash, removeAfter in
                var body: [String: Any] = ["squash": squash, "removeAfter": removeAfter]
                if let into { body["into"] = into }
                self?.controller.sessionCommand(id, "branch-merge", body: body)
            },
            branchPullRequest: { [weak self] id in self?.controller.sessionCommand(id, "branch-pr") },
            discardBranch: { [weak self] id in
                guard let self, let s = self.controller.sessionStore.session(id) else { return }
                BranchAlerts.confirmDiscard(s, on: self) { [weak self] in
                    guard let self else { return }
                    self.controller.sessionCommand(id, "branch-discard")
                    if self.selectedSessionID == id { self.clearSessionStage(); self.showNewSession() }
                }
            },
            showBranches: { [weak self] pid in self?.branchesWindows.open(profileID: pid) },
            declineMerge: { [weak self] id in self?.controller.sessionCommand(id, "branch-decline") },
            reviewBranch: { [weak self] id in self?.sessionReviews.open(sessionID: id) },
            represent: { [weak self] id in
                guard let self, self.selectedSessionID == id else { return }
                self.sessionStageDidChange()
            },
            showMachine: { [weak self] pid in self?.showMachineDashboard(pid) },
            openSwitchboard: { [weak self] in
                guard let self else { return }
                let c = self.controller
                if let existing = SwitchboardGate.switchboard(in: c.sessionStore.sessions),
                   !existing.hasEnded, existing.windowIndex != nil {
                    self.selectSession(existing.id)
                    return
                }
                Task { @MainActor in
                    guard let id = await c.openSwitchboard() else { return }
                    if c.sessionStore.session(id) != nil { self.selectSession(id) }
                    else { self.pendingSelectSessionID = id }
                }
            },
            editMachine: { [weak self] pid in self?.openWorkspaceSettings(pid) },
            setSquelch: { [weak self] pid, on in self?.controller.setSquelch(pid, on) },
            openLinux: { [weak self] sid in self?.showLinux(for: sid) },
            openRoom: { [weak self] id in self?.showRoom(id) },
            newRoom: { [weak self] name, sid in
                self?.roomCommandThenShow(nil, "create",
                                          ["name": name, "sessions": sid.map { [$0.uuidString] } ?? []])
            },
            moveToRoom: { [weak self] sid, rid in
                guard let c = self?.controller else { return }
                var body: [String: Any] = ["session": sid.uuidString]
                if let rid { body["room"] = rid.uuidString }
                Task { @MainActor in await c.roomCommand(nil, "move", body: body) }
            },
            renameRoom: { [weak self] id, name in
                guard let c = self?.controller else { return }
                Task { @MainActor in await c.roomCommand(id, "rename", body: ["name": name]) }
            },
            setRoomColor: { [weak self] id, hex in
                guard let c = self?.controller else { return }
                Task { @MainActor in await c.roomCommand(id, "color", body: ["hex": hex]) }
            },
            deleteRoom: { [weak self] id in self?.confirmDeleteRoom(id) },
            archiveRoom: { [weak self] id in
                guard let c = self?.controller else { return }
                Task { @MainActor in await c.roomCommand(id, "archive") }
            },
            unarchiveRoom: { [weak self] id in
                guard let c = self?.controller else { return }
                Task { @MainActor in await c.roomCommand(id, "unarchive") }
            },
            ungroupRoom: { [weak self] id in
                guard let self else { return }
                let c = self.controller
                if c.listModel.selectedRoomID == id { self.clearRoom(); self.selectInitialSession() }
                Task { @MainActor in await c.roomCommand(id, "ungroup") }
            },
            newSessionInRoom: { [weak self] id in self?.showNewSession(room: id) },
            groupSessions: { [weak self] dragged, onto in
                self?.roomCommandThenShow(nil, "group",
                                          ["dragged": dragged.uuidString, "onto": onto.uuidString])
            })
    }

    /// The new-session screen as the stage.
    func showNewSession(room: UUID? = nil) {
        guard sessionsFirst else { return }
        newSessionWorkspacesKey = workspacesKey()
        clearRoom()
        gridView?.removeFromSuperview()
        unmountTerminal()
        clearAutomationBoard()
        clearTaskBoard()
        clearInbox()
        clearVMDashboard()
        clearDockerDashboard()
        clearKubeDashboard()
        clearRegistryDashboard()
        let model = controller.listModel
        model.gridSelected = false
        selectedSessionID = nil
        model.selectedSessionID = nil
        model.selectedSessionProfileID = nil
        model.selectedSessionCwd = nil
        model.newSessionSelected = true
        sessionPresentationKey = nil
        setSessionHeader(visible: false)
        hideShownBrowser()   // no machine here: no browser (and no globe)
        let c = controller
        let running = Set(model.profileRows.filter { $0.state == .running || $0.state == .booting }.map(\.id))
        let view = NewSessionView(
            profiles: c.profiles,
            runningIDs: running,
            recentFolders: { pid in
                var seen: [String] = []
                for s in c.sessionStore.sessions where s.profileID == pid && s.cwd != "~" {
                    let p = prettyGuestPath(s.cwd)
                    if !seen.contains(p) { seen.append(p) }
                    if seen.count >= 6 { break }
                }
                return seen
            },
            onStart: { [weak self] req in
                Task { @MainActor in
                    let id = await c.startSession(profileID: req.profileID, tool: req.tool, cwd: req.cwd,
                                                  cloneURL: req.cloneURL, message: req.openingMessage,
                                                  attachments: req.attachments, room: room,
                                                  instructions: req.instructions)
                    guard let self else { return }
                    guard let id else {
                        // Refused (a Sidecar without the agent, a folder that
                        // isn't there) or unanswered: say why, on this window.
                        let alert = NSAlert()
                        alert.alertStyle = .warning
                        alert.messageText = NSLocalizedString("Couldn't start the session", comment: "session start failure")
                        alert.informativeText = c.lastStartError ?? ""
                        alert.beginSheetModal(for: self, completionHandler: nil)
                        return
                    }
                    // Started from a room: back to its grid, where it launches.
                    if let room, c.roomStore.room(room) != nil { self.showRoom(room); return }
                    // The mirror gets it with the next poll; select it then.
                    if c.sessionStore.session(id) != nil { self.selectSession(id) }
                    else { self.pendingSelectSessionID = id }
                }
            },
            onCancel: { [weak self] in
                guard let self,
                      let s = SessionHome.initialSession(in: c.sessionStore, model: c.listModel, remembered: nil)
                else { return }
                self.selectSession(s.id)
            },
            onNewMachine: { [weak self] in self?.createWorkspace(withWizard: false) },
            listFolders: { pid, path in await c.listSessionFolders(profileID: pid, path: path) },
            // What the host can start (its readyTools): an agent it can't --
            // Hermes with no model -- is greyed out here too.
            readyTools: { [weak c] p in Set((c?.readyToolSpecs(for: p) ?? p.allToolSpecs).map(\.tool)) },
            peerMentions: { [weak c] _ in
                guard let c else { return [] }
                return PeerMention.candidates(c.sessionStore.sessions, excluding: nil,
                                              workspace: { c.profile(for: $0)?.name ?? "" })
            },
            assignNickname: { [weak c] sid, nick in c?.sessionCommand(sid, "nickname", body: ["nickname": nick]) },
            recentStarts: NewSessionView.RecentStart.from(c.sessionStore.sessions, profiles: c.profiles),
            instructionStore: c.supportsInstructions ? c.instructionStore : nil,
            hostOffer: c.hostOffer)
        showSessionOverlay(view)
    }

    /// Select a session: its chat (terminal in Linux mode) while the agent
    /// runs, the launch surface while it starts, else its asleep/ended page.
    func startSysopsSession(_ workspace: UUID) async throws {
        guard let id = await controller.startSession(profileID: workspace, tool: .claude, cwd: "",
            cloneURL: nil, message: nil, instructions: SysopsLink.instructions) else {
            throw SysopsLink.Failure(controller.lastStartError ?? "Couldn’t start Claude on the server.")
        }
        controller.renameSession(id, "Sysops")
        if controller.sessionStore.session(id) != nil { selectSession(id) }
        else { pendingSelectSessionID = id }
        makeKeyAndOrderFront(nil)
    }

    func selectSession(_ id: UUID) {
        guard let s = controller.sessionStore.session(id) else { return }
        let model = controller.listModel
        if selectedSessionID == id, !model.newSessionSelected {
            presentSession(s)
            controller.markRead(id)
            return
        }
        gridView?.removeFromSuperview()
        clearAutomationBoard()
        clearTaskBoard()
        clearInbox()
        clearVMDashboard()
        clearDockerDashboard()
        clearKubeDashboard()
        clearRegistryDashboard()
        clearRoom()
        model.gridSelected = false
        model.newSessionSelected = false
        selectedSessionID = id
        model.selectedSessionID = id
        model.selectedSessionProfileID = s.profileID
        model.selectedSessionCwd = s.cwd
        UserDefaults.standard.set(id.uuidString, forKey: Self.remoteSelectedSessionKey)
        sessionPresentationKey = nil
        presentSession(s)
        controller.markRead(id)
    }

    /// The sessions on this window's stage while the user can see them (the
    /// window key, the app active): one, or a room's page. Their replies are
    /// read as they come.
    var sessionsOnScreen: [UUID] {
        let model = controller.listModel
        guard NSApp.isActive, isKeyWindow, isVisible, !isMiniaturized, !model.newSessionSelected else { return [] }
        if let rc = roomController { return rc.onScreenIDs }
        return model.selectedSessionID.map { [$0] } ?? []
    }

    /// Memory saver on the server: the workspaces this window shows — its
    /// stage (a session, a room's, a machine, the grid) and its popped-out
    /// terminals — open: not minimized, the app not hidden (behind other
    /// windows still counts, as the server counts its own).
    var workspacesOnScreen: [Profile.ID] {
        guard !NSApp.isHidden else { return [] }
        var ids = Set(popOutWindows.filter { $0.value.isVisible && !$0.value.isMiniaturized }.map(\.key))
        guard isVisible, !isMiniaturized else { return Array(ids) }
        let model = controller.listModel
        let sessions = controller.sessionStore
        if model.gridSelected {
            // The workspaces in its cells — a running one left out of the
            // layout isn't seen, and may sleep.
            ids.formUnion(controller.gridStore.profileIDs)
        } else if let rc = roomController {
            ids.formUnion(rc.onScreenIDs.compactMap { sessions.session($0)?.profileID })
        } else if let sid = selectedSessionID, let s = sessions.session(sid) {
            ids.insert(s.profileID)
        } else if let w = shownWorkspace ?? model.selectedID {
            // A machine: its terminal, or its dashboard (Info, VM, Docker…),
            // which leaves no terminal mounted — `selectedID`, as the local
            // window's `stageProfileID`. The boards clear it.
            ids.insert(w)
        }
        return Array(ids)
    }

    /// Back to this window (or to the app): what's on its stage is seen.
    override func becomeKey() {
        super.becomeKey()
        for id in sessionsOnScreen { controller.markRead(id) }
    }

    private func sessionStageDidChange() {
        guard sessionsFirst, let id = selectedSessionID else { return }
        guard let s = controller.sessionStore.session(id) else {
            // Missing from one snapshot (a machine poll that failed, a
            // session restarting) isn't gone: only a few in a row clear the
            // stage — otherwise the chat vanished under the user.
            missingSessionSnapshots += 1
            if missingSessionSnapshots >= Self.missingSnapshotsToClear { clearSessionStage() }
            return
        }
        missingSessionSnapshots = 0
        presentSession(s)
    }

    /// Consecutive snapshots the session on stage has been missing from.
    private var missingSessionSnapshots = 0
    private static let missingSnapshotsToClear = 3

    private func presentSession(_ s: AgentSession) {
        let model = controller.listModel
        let live = SessionHome.liveTabPosition(for: s, in: model)
        let bucket = SessionHome.bucket(for: s, in: model)
        let running: Bool
        switch controller.runState(for: s.profileID) {
        case .running, .booting: running = true
        default: running = false
        }
        let liveChat = live != nil && running && bucket != .ended
        let liveTerminal = SessionTerminalPreference.showsTerminal(
            prefers: SessionTerminalPreference.enabled, tabLive: live != nil && running && s.windowIndex != nil,
            launching: s.isLaunching)
        model.sessionTerminalShown = liveTerminal
        revealChangedFiles(for: s, live: live != nil && running)
        let key: String
        if liveChat || liveTerminal, let w = s.windowIndex {
            key = SessionTerminalPreference.liveKey(terminal: liveTerminal, profileID: s.profileID, tab: w)
        } else if s.isLaunching {
            key = "launch"
        } else {
            key = "rest:\(bucket.rawValue):\(s.lastError ?? "")"
        }
        // The merge-request banner comes and goes without a new presentation.
        if !sessionHeaderSlot.isHidden {
            sessionHeaderHeight.constant = SessionHome.headerHeight(s, base: Self.sessionHeaderHeightValue)
        }
        guard key != sessionPresentationKey else { return }
        sessionPresentationKey = key
        setSessionHeader(visible: true)
        if liveChat || liveTerminal, let w = s.windowIndex {
            sessionOverlayHost?.removeFromSuperview()
            sessionOverlayHost = nil
            let k = "\(s.profileID.uuidString):\(w)"
            sessionAgentWindows.insert(k)
            sessionToolHints[k] = s.tool.rawValue
            if !seededSessions.contains(s.id), let msg = s.openingMessage, !msg.isEmpty,
               Date().timeIntervalSince(s.createdAt) < 600 {
                seededSessions.insert(s.id)
                sessionSeeds[k] = msg
            }
            sessionViewMode = liveTerminal ? .terminal : .beautified
            model.selectedID = s.profileID
            controller.selectTab(s.profileID, index: w)
            showWorkspace(s.profileID, window: w)
            model.beautifiedActive = sessionViewMode == .beautified
            // Another session on the same machine doesn't remount it: apply
            // this session's own browser state here too.
            followBrowserPane(for: s.profileID)
            return
        }
        unmountTerminal()
        hideShownBrowser()   // asleep or launching: no browser, no globe
        let accent = Color(hex: controller.profile(for: s.profileID)?.color.hexInUI ?? "#3B82F6")
        let c = controller
        if s.isLaunching {
            showSessionOverlay(SessionLaunchView(
                store: c.sessionStore, model: model, sessionID: s.id, accent: accent,
                actions: sessionStageActions,
                cachedTranscript: { [weak c] s in c?.cachedTranscript(s.id) }))
        } else {
            showSessionOverlay(SessionRestView(
                store: c.sessionStore, model: model, sessionID: s.id, accent: accent,
                actions: sessionStageActions,
                fetchTranscript: { s in
                    await c.fetchSessionTranscript(s.id).map { String(decoding: $0, as: UTF8.self) }
                },
                cachedTranscript: { [weak c] s in c?.cachedTranscript(s.id) },
                fetchWhenAsleep: true,
                fetchTranscriptTail: { s in
                    await c.fetchSessionTranscriptTail(s.id).map { (String(decoding: $0.data, as: UTF8.self), $0.whole) }
                }))
        }
    }

    /// The Files pane pops up on its own the first time changes show up in
    /// the folder of the session on stage (the server's probe: a file
    /// written since it began, uncommitted work git reports) while its tab
    /// is there to browse from. Once per batch of changes: closed by hand,
    /// it stays closed until the folder reads clean and gets dirty again.
    private func revealChangedFiles(for s: AgentSession, live: Bool) {
        guard sessionsFirst, live, let at = s.changesSeenAt else { return }
        let key = "\(s.id.uuidString)|\(Int(at.timeIntervalSince1970))"
        guard key != revealedChangesKey else { return }
        revealedChangesKey = key
        if !filePaneOpen { setFilePaneOpen(true) }
    }

    private func showSessionOverlay<V: View>(_ view: V) {
        sessionOverlayHost?.removeFromSuperview()
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        host.translatesAutoresizingMaskIntoConstraints = false
        sessionOverlayHost = host
        mount(host)
        makeFirstResponder(host)
    }

    private func setSessionHeader(visible: Bool) {
        if visible, sessionHeaderHost == nil {
            let host = NSHostingView(rootView: SessionHeaderView(
                store: controller.sessionStore, model: controller.listModel, actions: sessionStageActions))
            host.sizingOptions = []
            host.translatesAutoresizingMaskIntoConstraints = false
            sessionHeaderSlot.addSubview(host)
            NSLayoutConstraint.activate([
                host.topAnchor.constraint(equalTo: sessionHeaderSlot.topAnchor),
                host.bottomAnchor.constraint(equalTo: sessionHeaderSlot.bottomAnchor),
                host.leadingAnchor.constraint(equalTo: sessionHeaderSlot.leadingAnchor),
                host.trailingAnchor.constraint(equalTo: sessionHeaderSlot.trailingAnchor),
            ])
            sessionHeaderHost = host
        }
        sessionHeaderSlot.isHidden = !visible
        sessionHeaderHeight.constant = visible
            ? SessionHome.headerHeight(selectedSessionID.flatMap { controller.sessionStore.session($0) },
                                       base: Self.sessionHeaderHeightValue)
            : 0
    }

    /// Leave the session surfaces — a machine row, a board or a dashboard
    /// took the stage.
    private func clearSessionStage() {
        clearRoom()
        let model = controller.listModel
        model.sessionTerminalShown = false
        guard selectedSessionID != nil || model.newSessionSelected || sessionOverlayHost != nil else { return }
        selectedSessionID = nil
        model.selectedSessionID = nil
        model.selectedSessionProfileID = nil
        model.selectedSessionCwd = nil
        model.newSessionSelected = false
        sessionPresentationKey = nil
        sessionViewMode = nil
        sessionOverlayHost?.removeFromSuperview()
        sessionOverlayHost = nil
        setSessionHeader(visible: false)
    }

    // MARK: Command palette (⌘K)

    private let palette = CommandPaletteHost()

    /// ⌘K over the mirror: the server's sessions, rooms and machines.
    func showCommandPalette() {
        let c = controller
        let model = c.listModel
        var items: [PaletteItem] = [
            PaletteItem(section: .actions, title: NSLocalizedString("New Session", comment: "room stage"),
                        icon: "plus", keywords: "start agent", shortcut: "⌘N") { [weak self] in self?.showNewSession() },
            PaletteItem(section: .actions, title: NSLocalizedString("New Room…", comment: "session menu"),
                        icon: "square.grid.2x2", tint: .indigo, keywords: "group") { [weak self] in self?.promptNewRoom() },
            PaletteItem(section: .actions, title: NSLocalizedString("Coding Tasks", comment: "command palette"),
                        icon: "checklist", tint: .blue, keywords: "board kanban") { [weak self] in self?.showTaskBoard() },
            PaletteItem(section: .actions, title: NSLocalizedString("Automations", comment: "command palette"),
                        icon: "bolt.badge.clock.fill", tint: .orange, keywords: "board schedule") { [weak self] in self?.showAutomationBoard() },
        ]
        if c.connected, !c.isAgentHost {
            items.append(PaletteItem(section: .actions, title: NSLocalizedString("Update Agents…", comment: ""),
                                     subtitle: c.host.name, icon: "arrow.down.circle", tint: .blue,
                                     keywords: "upgrade reinstall restart claude codex models version") { [weak self] in
                (NSApp.delegate as? ACAppDelegate)?.updateAgents(on: self)
            })
        }
        // The session on stage: branch it, or merge its branch.
        if let sid = selectedSessionID, let cur = c.sessionStore.session(sid), !cur.isArchived {
            let actions = sessionStageActions
            if SessionHome.hasFolder(cur) {
                items.append(PaletteItem(section: .actions, title: NSLocalizedString("New Branch…", comment: "session menu"),
                                         subtitle: cur.title, icon: "arrow.triangle.branch", tint: .purple,
                                         keywords: "worktree git fork try") { [weak self] in
                    self?.controller.listModel.newBranchRequest = sid
                })
            }
            if SessionHome.hasFolder(cur) {
                items.append(PaletteItem(section: .actions, title: NSLocalizedString("Review Changes", comment: "branch menu"),
                                         subtitle: cur.title, icon: "doc.text.magnifyingglass", tint: .purple,
                                         keywords: "diff review comments git") { actions.reviewBranch(sid) })
            }
            if SessionHome.isBranch(cur), cur.branchMerge == nil || cur.branchMerge?.phase == .failed {
                items.append(PaletteItem(section: .actions,
                                         title: String(format: NSLocalizedString("Merge into %@", comment: "branch menu"),
                                                       cur.branchParent ?? NSLocalizedString("parent", comment: "branch menu")),
                                         subtitle: cur.title, icon: "arrow.triangle.merge", tint: .purple,
                                         keywords: "worktree git branch") { actions.mergeBranch(sid, nil, false, true) })
            }
        }
        let sessions = c.sessionStore.sessions.filter { !$0.isDeleted && !$0.isSwitchboard }
        for s in SessionHome.orderedAll(sessions, in: model) + SessionHome.archived(sessions) {
            let bucket = SessionHome.shownBucket(for: s, in: model)
            let ws = model.profileRows.first { $0.id == s.profileID }?.name ?? ""
            items.append(PaletteItem(section: .sessions,
                                     title: SessionHome.distinctTitle(s, among: sessions, in: model),
                                     subtitle: [ws, s.isArchived ? NSLocalizedString("Archived", comment: "sidebar section") : bucket.title]
                                        .filter { !$0.isEmpty }.joined(separator: " · "),
                                     icon: "text.bubble.fill", tint: bucket.tint,
                                     keywords: (s.nickname.map { "@" + $0 } ?? "") + " " + s.cwd) { [weak self] in
                self?.selectSession(s.id)
            })
        }
        for r in c.roomStore.rooms {
            items.append(PaletteItem(section: .rooms, title: r.name,
                                     subtitle: RoomTally.summary(r, c.sessionStore.sessions, in: model),
                                     icon: "square.grid.2x2.fill", tint: Color(hex: r.colorHex), keywords: "room") { [weak self] in
                self?.showRoom(r.id)
            })
        }
        for p in c.profiles {
            items.append(PaletteItem(section: .machines,
                                     title: String(format: NSLocalizedString("Branches on %@", comment: "branches window title"), p.name),
                                     icon: "arrow.triangle.branch", tint: .purple, keywords: "worktrees git stale") { [weak self] in
                self?.branchesWindows.open(profileID: p.id)
            })
            items.append(PaletteItem(section: .machines, title: p.name,
                                     subtitle: NSLocalizedString("Machine Details", comment: "session menu"),
                                     icon: "cpu", tint: Color(hex: p.color.hexInUI), keywords: "machine workspace vm") { [weak self] in
                self?.showMachineDashboard(p.id)
            })
            items.append(PaletteItem(section: .machines,
                                     title: String(format: NSLocalizedString("“%@” Settings…", comment: "session menu: machine settings"), p.name),
                                     icon: "gearshape.fill", tint: Color(hex: p.color.hexInUI), keywords: "settings configure edit") { [weak self] in
                self?.openWorkspaceSettings(p.id)
            })
        }
        palette.toggle(in: self, items: items)
    }

    // MARK: Rooms (the server's)

    /// A room on stage: the server's sessions in it as a grid of live chats,
    /// its Switchboard docked under them — the local window's RoomStageView
    /// over this mirror.
    func showRoom(_ id: UUID) {
        guard sessionsFirst, controller.roomStore.room(id) != nil else { return }
        gridView?.removeFromSuperview()
        unmountTerminal()
        clearAutomationBoard()
        clearTaskBoard()
        clearInbox()
        clearVMDashboard()
        clearDockerDashboard()
        clearKubeDashboard()
        clearRegistryDashboard()
        clearSessionStage()   // also drops a previous room
        // A workspace's browser doesn't follow into a room: it stays open on
        // its own state (resumable) and comes back with that workspace. In
        // the room the globe shows the focused cell's machine's browser.
        hideShownBrowser()
        let model = controller.listModel
        model.gridSelected = false
        model.selectedRoomID = id
        let c = controller
        let rc = RoomStageController(roomID: id, backend: RemoteRoomBackend(self), listModel: model)
        rc.onNewSession = { [weak self] in self?.showNewSession(room: id) }
        rc.onOpenSession = { [weak self] sid in self?.selectSession(sid) }
        rc.onRemoveFromRoom = { [weak self] sid in
            Task { @MainActor in await c.roomCommand(nil, "move", body: ["session": sid.uuidString]) }
            let name = c.roomStore.room(id)?.name ?? ""
            self?.toasts.show(String(format: NSLocalizedString("Removed from %@", comment: "undo toast"),
                                     UndoToastHost.quoted(name))) {
                Task { @MainActor in
                    await c.roomCommand(nil, "move", body: ["session": sid.uuidString, "room": id.uuidString])
                }
            }
        }
        rc.onResume = { sid in c.sessionCommand(sid, "resume") }
        rc.onRename = { name in Task { @MainActor in await c.roomCommand(id, "rename", body: ["name": name]) } }
        rc.onUnarchive = { Task { @MainActor in await c.roomCommand(id, "unarchive") } }
        rc.onResumeAll = { ids in for sid in ids { c.sessionCommand(sid, "resume") } }
        rc.onEndAll = { ids in for sid in ids { c.sessionCommand(sid, "close") } }
        roomController = rc
        // As the host's showRoom: wired before the view goes in, marked at
        // once, and called once after the room opens (CWE-670, "Opening a
        // room in the focused window never marks the chats on screen").
        rc.onShownChanged = { [weak self, weak rc] in
            guard let ids = rc?.onScreenIDs, !ids.isEmpty else { return }
            DispatchQueue.main.async {
                guard let self, self.isKeyWindow, NSApp.isActive else { return }
                for sid in ids { c.markRead(sid) }
            }
        }
        setSessionHeader(visible: false)
        showSessionOverlay(RoomStageView(controller: rc))
        rc.onShownChanged?()
    }

    /// Leave the room stage (its chat models stop polling).
    private func clearRoom() {
        let model = controller.listModel
        guard roomController != nil || model.selectedRoomID != nil else { return }
        roomController?.stop()
        roomController = nil
        model.selectedRoomID = nil
        model.roomFocusProfileID = nil
        model.roomFocusCwd = nil
        if selectedSessionID == nil, !model.newSessionSelected {
            sessionOverlayHost?.removeFromSuperview()
            sessionOverlayHost = nil
        }
    }

    /// Delete a room after a word: its sessions stay, its Switchboard is
    /// archived (on the server).
    private func confirmDeleteRoom(_ id: UUID) {
        guard let room = controller.roomStore.room(id) else { return }
        let alert = NSAlert()
        alert.messageText = String(format: NSLocalizedString("Delete “%@” and every session in it?", comment: "delete room"), room.name)
        alert.informativeText = NSLocalizedString("Their agents stop and the sessions leave the list. Their folders stay on the machines. To keep the sessions, ungroup the room instead.", comment: "delete room")
        alert.addButton(withTitle: NSLocalizedString("Delete Room", comment: "delete room"))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        let c = controller
        alert.beginSheetModal(for: self) { [weak self] resp in
            guard resp == .alertFirstButtonReturn, let self else { return }
            if c.listModel.selectedRoomID == id { self.clearRoom(); self.selectInitialSession() }
            Task { @MainActor in await c.roomCommand(id, "delete") }
        }
    }

    /// Menu › New Room… with this window focused: name it, then the new
    /// room (made on the server) takes the stage.
    func promptNewRoom() {
        guard sessionsFirst else { return }
        let alert = NSAlert()
        alert.messageText = NSLocalizedString("New Room", comment: "room sheet")
        alert.informativeText = NSLocalizedString("A room groups sessions that work on the same thing. Its own Switchboard keeps track of them — and only them.", comment: "room sheet")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.placeholderString = NSLocalizedString("e.g. Payments v2", comment: "room sheet")
        alert.accessoryView = field
        alert.addButton(withTitle: NSLocalizedString("Create", comment: "room sheet"))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: self) { [weak self] resp in
            let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard resp == .alertFirstButtonReturn, !name.isEmpty else { return }
            self?.roomCommandThenShow(nil, "create", ["name": name])
        }
    }

    /// ⌃⌘R with this window focused: the server's next room.
    func showNextRoom() {
        let rooms = controller.roomStore.activeRooms
        guard !rooms.isEmpty else { promptNewRoom(); return }
        let at = controller.listModel.selectedRoomID.flatMap { id in rooms.firstIndex { $0.id == id } }
        showRoom(rooms[at.map { ($0 + 1) % rooms.count } ?? 0].id)
    }

    /// Run a room verb, then put the room it names on stage (create, group).
    private func roomCommandThenShow(_ id: UUID?, _ action: String, _ body: [String: Any]) {
        let c = controller
        Task { @MainActor [weak self] in
            guard let r = await c.roomCommand(id, action, body: body),
                  let rid = (r["id"] as? String).flatMap(UUID.init(uuidString:)) else { return }
            if c.roomStore.room(rid) != nil, c.listModel.selectedRoomID != rid { self?.showRoom(rid) }
        }
    }

    /// Toolbar / ⌥⌘U, as in the local window: flip the session on stage
    /// between its chat and its terminal, in place, and keep that choice. With
    /// no tab to show, the machine's dashboard. From a machine's tab that
    /// hosts a session, that session.
    func toggleLinux() {
        if let id = selectedSessionID {
            let model = controller.listModel
            if model.sessionTerminalShown {
                SessionTerminalPreference.enabled = false
                selectSession(id)
            } else if let s = controller.sessionStore.session(id), !s.isLaunching, s.windowIndex != nil,
                      SessionHome.liveTabPosition(for: s, in: model) != nil, isRunning(s.profileID) {
                SessionTerminalPreference.enabled = true
                selectSession(id)
            } else {
                showLinux(for: id)
            }
        } else if let id = sessionOnShownTab {
            selectSession(id)
        }
    }

    private func isRunning(_ id: Profile.ID) -> Bool {
        switch controller.runState(for: id) {
        case .running, .booting: return true
        default: return false
        }
    }

    /// The session hosted by the terminal tab on stage, if any.
    private var sessionOnShownTab: UUID? {
        guard sessionsFirst, selectedSessionID == nil, !controller.listModel.newSessionSelected,
              let pid = shownWorkspace, let w = shownWindowIndex else { return nil }
        return controller.sessionStore.session(profileID: pid, windowIndex: w)?.id
    }

    /// The Linux machine behind a session: its terminal tab (unfolding the
    /// Machines list, where the tab lights up), or the machine's dashboard
    /// when the tab is gone.
    private func showLinux(for id: UUID) {
        guard let s = controller.sessionStore.session(id) else { return }
        controller.listModel.machinesExpanded = true
        if let w = s.windowIndex, SessionHome.liveTab(for: s, in: controller.listModel) != nil {
            clearSessionStage()
            controller.selectTab(s.profileID, index: w)
            sessionViewMode = .terminal
            showWorkspace(s.profileID, window: w)
        } else if controller.profile(for: s.profileID) != nil {
            showMachineDashboard(s.profileID)
        }
    }

    /// The machine's dashboard as the stage, leaving the session surfaces.
    private func showMachineDashboard(_ pid: Profile.ID) {
        clearSessionStage()
        controller.listModel.selectedID = pid
        unmountTerminal()
        showVMDashboard(pid)
    }

    private func confirmEndSession(_ id: UUID) {
        guard let s = controller.sessionStore.session(id), s.windowIndex != nil, !s.hasEnded else { return }
        let alert = NSAlert()
        alert.messageText = String(format: NSLocalizedString("End “%@”?", comment: "end session"), s.title)
        alert.informativeText = NSLocalizedString("The agent stops. The conversation stays in its folder and can be resumed later.", comment: "end session")
        alert.addButton(withTitle: NSLocalizedString("End Session", comment: "end session"))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        alert.beginSheetModal(for: self) { [weak self] resp in
            guard resp == .alertFirstButtonReturn else { return }
            self?.controller.sessionCommand(id, "close")
        }
    }

    // MARK: E2E debug control surface (POST /debug/fatclient; debug-gated)

    private static let debugReadBackActions: Set<String> = [
        "get-mirror-state", "window-info", "focused", "trace-records", "shot", "fc-drop-images",
        "request-report", "settings-window", "inbox-result",
    ]

    /// Drive rich-client features headlessly for the E2E harness. Control-plane
    /// mutations tunnel to the server (asserted by polling the SERVER); UI-only
    /// actions return the client-side state the server's `/state` can't report
    /// (selection, terminal focus, pane widths, browser open/collapse).
    func debugPerform(_ action: String, _ p: [String: Any]) -> [String: Any] {
        debugDriving = true
        defer { debugDriving = false }
        // A debug verb driving the mirror stands in for the user at it: count
        // it as mirror-console use (reported to the server on the next poll),
        // so console arbitration — e.g. where the agent's browser opens —
        // behaves as if the user had clicked here. Read-backs don't count.
        if !Self.debugReadBackActions.contains(action) { ConsolePresence.shared.noteMirror() }
        func resolveID() -> Profile.ID? {
            guard let key = p["workspace"] as? String else { return nil }
            if let u = UUID(uuidString: key) { return u }
            return controller.listModel.profileRows.first {
                $0.name.caseInsensitiveCompare(key) == .orderedSame
            }?.id
        }
        let focused = { (self.firstResponder === self.mountedTermView) && self.mountedTermView != nil }
        switch action {
        case "window-fullscreen":
            NSApp.activate(ignoringOtherApps: true)
            makeKeyAndOrderFront(nil)
            DispatchQueue.main.async { self.toggleFullScreen(nil) }
            return ["ok": true, "behavior": collectionBehavior.rawValue]
        case "window-zoom":
            zoom(nil)
            return ["frame": [frame.width, frame.height].map { $0.rounded() }]
        case "window-info":
            // What pins the window's size: its limits, what layout needs, and
            // every required constraint holding a width or height.
            func size(_ s: NSSize) -> [CGFloat] { [s.width.rounded(), s.height.rounded()] }
            var pinning: [String] = []
            for axis in [NSLayoutConstraint.Orientation.horizontal, .vertical] {
                for c in contentView?.constraintsAffectingLayout(for: axis) ?? [] where c.priority.rawValue > 500 {
                    pinning.append("\(axis == .horizontal ? "H" : "V") p\(Int(c.priority.rawValue)) \(c)")
                }
                // Hugging above the window's hold-size priority (500) pulls the
                // window down to its content.
                func walk(_ v: NSView, _ depth: Int) {
                    let hug = v.contentHuggingPriority(for: axis).rawValue
                    if hug > 500, v.intrinsicContentSize != NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric) {
                        pinning.append("\(axis == .horizontal ? "H" : "V") hug\(Int(hug)) \(type(of: v)) intrinsic=\(v.intrinsicContentSize)")
                    }
                    if depth < 3 { v.subviews.forEach { walk($0, depth + 1) } }
                }
                if let cv = contentView { walk(cv, 0) }
            }
            return ["frame": [frame.origin.x, frame.origin.y, frame.width, frame.height].map { $0.rounded() },
                    "minSize": size(minSize), "contentMinSize": size(contentMinSize),
                    "fitting": size(contentView?.fittingSize ?? .zero),
                    "fullScreen": styleMask.contains(.fullScreen),
                    "sidebar": sidebarWidthConstraint.constant, "browser": browserWidthConstraint.constant,
                    "filePane": filePaneWidthConstraint.constant,
                    "constraints": pinning,
                    // Which piece needs that much: each pane's own fitting size.
                    "subviews": (contentView?.subviews ?? []).map { v -> String in
                        let f = v.fittingSize
                        return "\(type(of: v)) fit=\(Int(f.width))x\(Int(f.height)) frame=\(Int(v.frame.width))x\(Int(v.frame.height)) hidden=\(v.isHidden)"
                    } + stage.subviews.map { v -> String in
                        let f = v.fittingSize
                        return "  stage/\(type(of: v)) fit=\(Int(f.width))x\(Int(f.height)) frame=\(Int(v.frame.width))x\(Int(v.frame.height))"
                    }]
        case "window-resize":
            // Ask for a size; the answer is what the window actually took.
            let w = p["width"] as? Double ?? 900, h = p["height"] as? Double ?? 600
            setFrame(NSRect(x: frame.origin.x, y: frame.origin.y, width: w, height: h), display: true)
            return ["frame": [frame.width, frame.height].map { $0.rounded() }]
        // Sessions-first home over the mirror: list (with the buckets this
        // client computes), select one, the new-session screen, Linux mode.
        // Each takes an optional "shot" (offscreen PNG of the window).
        case "start-session":
            // Start a session THROUGH the mirror (the client→server verb), the
            // way the New session screen does; selected once the mirror has it.
            guard let pid = resolveID(), let toolRaw = p["tool"] as? String,
                  let tool = Profile.Tool(rawValue: toolRaw) else { return ["error": "workspace and tool required"] }
            let c = controller
            let cwd = p["cwd"] as? String ?? "~"
            let message = p["message"] as? String
            Task { @MainActor [weak self] in
                guard let id = await c.startSession(profileID: pid, tool: tool, cwd: cwd, cloneURL: nil, message: message),
                      let self else { return }
                if c.sessionStore.session(id) != nil { self.selectSession(id) } else { self.pendingSelectSessionID = id }
            }
            return ["ok": true]
        case "fc-room":
            // {room?, layout?, zoom?, shot?}: the mirrored rooms; shows one.
            if let r = (p["room"] as? String).flatMap(UUID.init(uuidString:)) { showRoom(r) }
            if let l = (p["layout"] as? String).flatMap(RoomLayout.init) { roomController?.setLayout(l) }
            if let z = p["zoom"] as? String { roomController?.zoomedID = UUID(uuidString: z) }
            if let shot = p["shot"] as? String {
                contentView?.layoutSubtreeIfNeeded()
                writeSnapshot(to: shot)
            }
            return [
                "ok": true,
                "supportsRooms": controller.supportsRooms,
                "rooms": controller.roomStore.rooms.map { ["id": $0.id.uuidString, "name": $0.name,
                                                           "layout": $0.layout ?? ""] },
                "selectedRoom": controller.listModel.selectedRoomID?.uuidString ?? "",
                "members": roomController?.members.count ?? 0,
                "models": roomController?.models.count ?? 0,
            ]
        case "fc-drop":
            // {path}: attach a host file to the chat composer, as a drop would.
            // It reads any file on this Mac and uploads it: debug builds only
            // (a fat client's control bridge reaches this socket as "local").
            guard ProcessInfo.processInfo.environment["BROMURE_DEBUG_CLAUDE"] != nil else {
                return ["error": "fc-drop needs BROMURE_DEBUG_CLAUDE"]
            }
            guard let m = beautifiedModel else { return ["error": "no chat on stage"] }
            guard let path = p["path"] as? String,
                  let data = try? Data(contentsOf: URL(fileURLWithPath: (path as NSString).expandingTildeInPath))
            else { return ["error": "unreadable path"] }
            let ext = (path as NSString).pathExtension
            let isImage = ["png", "jpg", "jpeg", "gif", "webp", "heic", "tiff", "bmp"].contains(ext.lowercased())
            m.drop([DroppedFile(name: (path as NSString).lastPathComponent, data: data, isImage: isImage)])
            return ["ok": true, "pending": m.pendingAttachments.count, "image": isImage]
        case "fc-send":
            // The composer's Return: `text` first, when given.
            guard let m = beautifiedModel else { return ["error": "no chat on stage"] }
            if let t = p["text"] as? String { m.composerText = t }
            m.send()
            return ["ok": true]
        case "fc-drop-images":
            // The drop pictures the chat holds, by the path its turns name.
            guard let m = beautifiedModel else { return ["error": "no chat on stage"] }
            return ["ok": true, "images": m.imagesByPath.mapValues { $0.count }]
        case "stage-action":
            // {id, do: archive|unarchive|close|resume|delete}: the session
            // menu's own action (End & Archive is `archive` on a live one).
            guard let s = p["id"] as? String, let id = UUID(uuidString: s),
                  controller.sessionStore.session(id) != nil else { return ["error": "unknown session"] }
            let a = sessionStageActions
            switch p["do"] as? String {
            case "archive": a.archive(id)
            case "unarchive": a.unarchive(id)
            case "close": a.close(id)
            case "resume": a.resume(id)
            case "delete": a.delete(id)
            default: return ["error": "do must be archive, unarchive, close, resume or delete"]
            }
            return ["ok": true]
        case "sessions", "select-session", "open-session", "new-session", "linux":
            switch action {
            case "select-session", "open-session":   // open-session: never routed to the local window
                guard let s = p["id"] as? String, let id = UUID(uuidString: s),
                      controller.sessionStore.session(id) != nil else { return ["error": "unknown session"] }
                selectSession(id)
            case "new-session": showNewSession()
            case "linux": toggleLinux()
            default: break
            }
            if let shot = p["shot"] as? String {
                contentView?.layoutSubtreeIfNeeded()
                writeSnapshot(to: shot)
            }
            let model = controller.listModel
            return [
                "ok": true,
                "sessionsFirst": model.sessionsFirst,
                "supportsSessions": controller.supportsSessions,
                "selectedSession": selectedSessionID?.uuidString ?? "",
                "newSessionSelected": model.newSessionSelected,
                "terminalSession": sessionOnShownTab?.uuidString ?? "",
                "shownWorkspace": shownWorkspace?.uuidString ?? "",
                "shownWindowIndex": shownWindowIndex ?? -1,
                "beautified": mountedBeautifiedHost != nil,
                "chat": beautifiedModel.map { m -> [String: Any] in
                    var st = m.debugHistoryState()
                    st["prompts"] = BeautifiedSessionModel.userPrompts(in: m.items)
                    st["working"] = m.working
                    return st
                } ?? [:],
                "filePaneOpen": filePaneOpen,
                "sessions": controller.sessionStore.sessions.map {
                    ["id": $0.id.uuidString, "title": $0.title, "tool": $0.tool.rawValue,
                     "windowIndex": $0.windowIndex ?? -1, "archived": $0.isArchived,
                     "deleted": $0.isDeleted, "changes": $0.changesSeenAt != nil,
                     "bucket": SessionHome.bucket(for: $0, in: model).title] as [String: Any]
                },
            ]
        case "request-report":
            // What the remote control requests cost, per route (RequestLedger);
            // {"reset": true} starts a fresh window.
            let r = RequestLedger.shared.report()
            if (p["reset"] as? Bool) == true { RequestLedger.shared.reset() }
            return r
        case "get-mirror-state":
            return [
                "connected": controller.connected,
                "link": controller.linkDebugState(),
                "revision": controller.revision,
                "vmnetSubnet": controller.vmnetSubnet ?? "",
                // The native-machine view: which workspaces read as native
                // (hostKind agent-host), and whether that section is unfolded.
                "nativeMachines": controller.listModel.profileRows
                    .filter { controller.listModel.machineIDs.contains($0.id) }.map(\.name),
                "nativeExpanded": controller.listModel.nativeExpanded,
                "workspaces": controller.listModel.profileRows.map {
                    ["id": $0.id.uuidString, "name": $0.name, "state": "\($0.state)"] as [String: Any]
                },
                "automations": controller.automationStore.automations.map {
                    ["id": $0.id.uuidString, "name": $0.name] as [String: Any]
                },
                "shownWorkspace": shownWorkspace?.uuidString ?? "",
                "bootCue": bootCueWorkspace?.uuidString ?? "",
                "selectedID": controller.listModel.selectedID?.uuidString ?? "",
                "browserOpen": Array(browserOpen).map { $0.uuidString },
                "shownBrowser": shownBrowser?.uuidString ?? "",
                "browserWidth": Double(browserWidthConstraint.constant),
                "filePaneWidth": Double(filePaneWidthConstraint.constant),
                "sidebarWidth": Double(sidebarWidthConstraint.constant),
                "terminalFocused": focused(),
            ]
        case "policy-drawer":
            // {op: toggle|state}: the shield's click, and what's on screen.
            if (p["op"] as? String) == "toggle" { togglePolicyDrawer() }
            contentView?.layoutSubtreeIfNeeded()
            return Self.policyDrawerReport(controller.listModel, host: policyDrawerHost, stage: stage)
        case "select":
            guard let id = resolveID() else { return ["error": "workspace not found"] }
            selectWorkspaceName(id)
            return ["ok": true, "selectedID": controller.listModel.selectedID?.uuidString ?? "",
                    "dashboardShown": shownDashboard?.id == id]
        case "shot":
            // Just render the window as it is to "shot" (a PNG path).
            guard let shot = p["shot"] as? String else { return ["error": "shot path required"] }
            contentView?.layoutSubtreeIfNeeded()
            writeSnapshot(to: shot)
            return ["ok": true, "connected": controller.connected, "frame": ["w": Double(frame.width), "h": Double(frame.height)]]
        case "sidebar-scroll":
            // {to: top|bottom, shot?}: scroll the sidebar (what's below the
            // session list — machines — in a headless shot).
            func scrollViews(_ v: NSView) -> [NSScrollView] {
                (v as? NSScrollView).map { [$0] } ?? v.subviews.flatMap(scrollViews)
            }
            guard let host = sidebarHost, let sv = scrollViews(host).max(by: {
                ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }),
                  let doc = sv.documentView else { return ["error": "no sidebar scroll view"] }
            let bottom = (p["to"] as? String) != "top"
            let y = doc.isFlipped ? (bottom ? max(0, doc.frame.height - sv.contentView.bounds.height) : 0)
                                  : (bottom ? 0 : max(0, doc.frame.height - sv.contentView.bounds.height))
            sv.contentView.scroll(to: NSPoint(x: 0, y: y))
            sv.reflectScrolledClipView(sv.contentView)
            if let shot = p["shot"] as? String {
                contentView?.layoutSubtreeIfNeeded()
                writeSnapshot(to: shot)
            }
            return ["ok": true, "docHeight": Double(doc.frame.height), "y": Double(y)]
        case "sidebar":
            // {collapsed: Bool} — the icon rail, or the full sidebar back.
            setSidebarCollapsed(p["collapsed"] as? Bool ?? !sidebarCollapsed, animated: false)
            if let shot = p["shot"] as? String {
                contentView?.layoutSubtreeIfNeeded()
                writeSnapshot(to: shot)
            }
            return ["ok": true, "collapsed": sidebarCollapsed]
        case "grid", "file-pane":
            // The Grid on stage / the Files pane open or shut ({open}); both
            // report the pane's actual width.
            if action == "grid" { showGrid() }
            if action == "file-pane" { setFilePaneOpen(p["open"] as? Bool ?? !filePaneOpen) }
            if let shot = p["shot"] as? String {
                contentView?.layoutSubtreeIfNeeded()
                writeSnapshot(to: shot)
            }
            return ["ok": true, "grid": controller.listModel.gridSelected, "filePaneOpen": filePaneOpen,
                    "filePaneWidth": Double(filePaneWidthConstraint.constant)]
        case "remote-room":
            // Show a server room ({room: id or name}, optional) and report each
            // live chat's history: what it holds vs. what it renders.
            if let key = p["room"] as? String, let r = controller.roomStore.rooms.first(where: {
                $0.id.uuidString.caseInsensitiveCompare(key) == .orderedSame
                    || $0.name.caseInsensitiveCompare(key) == .orderedSame }) {
                showRoom(r.id)
            }
            guard let rc = roomController else {
                return ["error": "no room on stage",
                        "rooms": controller.roomStore.rooms.map { $0.name }]
            }
            if let text = p["composer"] as? String { rc.targetModel?.composerText = text }
            if let l = (p["layout"] as? String).flatMap(RoomLayout.init) { rc.setLayout(l) }
            if let n = p["page"] as? Int { rc.show(page: n) }
            if let shot = p["shot"] as? String {
                contentView?.layoutSubtreeIfNeeded()
                writeSnapshot(to: shot)
            }
            // {fx, fy}: what AppKit hit-tests at that fraction of the window
            // (top-left origin) — who gets the wheel there.
            var hits: [String] = []
            if let fx = p["fx"] as? Double, let fy = p["fy"] as? Double, let cv = contentView {
                let pt = NSPoint(x: cv.bounds.width * fx, y: cv.bounds.height * (1 - fy))
                var v = cv.superview?.hitTest(cv.convert(pt, to: cv.superview)) ?? cv.hitTest(pt)
                while let cur = v {
                    let sv = (cur as? NSScrollView).map { " offset=\($0.contentView.bounds.origin.y) doc=\($0.documentView?.frame.height ?? -1)" } ?? ""
                    hits.append(String(describing: type(of: cur)) + sv)
                    v = cur.superview
                }
            }
            return ["ok": true, "members": rc.members.count, "hits": hits,
                    "layout": rc.layout.string, "page": rc.page, "pages": rc.pages.count,
                    "composerText": rc.targetModel?.composerText ?? "",
                    "switchboard": rc.switchboard?.id.uuidString ?? "",
                    "resting": rc.restingDebugState,
                    "models": rc.models.map { id, m -> [String: Any] in
                        var st = m.debugHistoryState()
                        st["session"] = id.uuidString
                        st["renderLimit"] = m.renderLimit
                        st["loading"] = m.loading
                        st["mentions"] = (m.peerMentions?() ?? []).map { "@\($0.nick)" + ($0.assigned ? "" : "*") }
                        return st
                    }]
        case "inbox", "inbox-act", "inbox-result":
            // E2E 35 (fat client): the server's decisions in this mirror's
            // inbox, answered from here (see DecisionInboxModel.debug).
            if action == "inbox", p["show"] as? Bool == true { showInbox() } else { startInbox() }
            var out = inbox.debug(action, p)
            if action == "inbox" { out["shown"] = controller.listModel.inboxSelected }
            return out
        case "coding-board":
            // Show the mirrored coding board and report its column counts.
            // Optional "shot" writes an offscreen PNG of the window.
            showTaskBoard()
            let tasks = controller.taskStore.tasks
            if let shot = p["shot"] as? String {
                contentView?.layoutSubtreeIfNeeded()
                writeSnapshot(to: shot)
            }
            return ["ok": true,
                    "boardShown": controller.listModel.taskBoardSelected,
                    // What the Backlog column shows (a planned brief is
                    // superseded by its phases).
                    "backlog": controller.taskStore.backlogTasks().count,
                    "planning": tasks.filter { $0.stage == .planning }.count,
                    "inProgress": tasks.filter { $0.stage == .inProgress }.count,
                    "testing": tasks.filter { $0.stage == .testing }.count,
                    "done": tasks.filter { $0.stage == .done }.count]
        case "new-workspace-wizard":
            // Exercises the option-click path without a modifier-held click
            // (synthetic events need accessibility permission).
            createWorkspace(withWizard: true)
            return ["ok": true]

        case "new-workspace":
            // The sidebar's plain "+": open the new-workspace editor window.
            createWorkspace()
            return ["ok": true, "editorOpen": newWorkspaceWindow != nil]

        case "save-new-workspace":
            // Drive the editor's Save closure exactly (POST /profiles + the
            // error alert), without a synthetic click. Optional "name"
            // overrides the draft name (e.g. a duplicate, to force the
            // server's 400 path).
            var draft = freshWorkspaceDraft()
            if let name = p["name"] as? String, !name.isEmpty { draft.name = name }
            createWorkspaceFromEditor(draft, generateSSH: p["generateSSH"] as? Bool ?? false)
            return ["ok": true]

        case "automation-board":
            // Show the mirrored kanban board and report its column counts —
            // the FC-board E2E assertion surface. Optional "shot" writes an
            // offscreen PNG of the window.
            showAutomationBoard()
            let store = controller.automationStore
            let cols = AutomationBoard.classify(runs: store.runs) { run in
                guard let slug = run.branchSlug,
                      let pid = run.runProfileID
                          ?? store.automation(run.automationID)?.profileID,
                      let tabs = controller.tabsModel(for: pid)?.tabs else { return false }
                return tabs.contains {
                    AutomationBoard.branchMatches($0.worktreeBranch, slug: slug)
                }
            }
            if let shot = p["shot"] as? String {
                contentView?.layoutSubtreeIfNeeded()
                writeSnapshot(to: shot)
            }
            return ["ok": true,
                    "boardShown": controller.listModel.automationBoardSelected,
                    "automations": store.automations.count,
                    "inProgress": cols.inProgress.count,
                    "needsAttention": cols.needsAttention.count,
                    "done": cols.done.count,
                    "nextFiresMirrored": store.automations
                        .filter { store.nextFire(for: $0.id) != nil }.count]
        case "mount-terminal":
            guard let id = resolveID() else { return ["error": "workspace not found"] }
            showWorkspace(id, window: p["window"] as? Int ?? 0)
            return ["ok": true, "shownWorkspace": shownWorkspace?.uuidString ?? "",
                    "shownWindowIndex": shownWindowIndex ?? -1]
        case "focused":   // read-back after the async focus settles
            return ["terminalFocused": focused()]
        case "start", "stop", "suspend", "reboot":
            guard let id = resolveID() else { return ["error": "workspace not found"] }
            switch action {
            case "start":
                // Refused (nothing sent) until the workspace's profile has
                // come over the tunnel — say so, so a caller can retry.
                guard controller.startWorkspace(id) else {
                    return ["error": "workspace not mirrored yet", "retry": true]
                }
            case "stop":    controller.shutdownWorkspace(id)
            case "suspend": controller.suspendWorkspace(id)
            default:
                if (p["mode"] as? String) == "hard" { controller.hardRebootWorkspace(id) }
                else { controller.restartWorkspace(id) }
            }
            return ["ok": true]
        case "create-workspace":
            guard let doc = p["doc"] as? [String: Any] else { return ["error": "doc required"] }
            let c = controller
            Task { @MainActor in _ = try? await c.createProfileDoc(doc) }
            return ["ok": true]
        case "open-settings":
            // E2E hook: open the remote workspace's settings editor (fetches
            // the profile + the remote's global models over the tunnel).
            guard let id = resolveID() else { return ["error": "workspace required"] }
            openWorkspaceSettings(id)
            return ["ok": true]
        case "settings-window":
            // E2E read-back: the open workspace-settings editors (the mirror's
            // counterpart of the local app's `get editor window id`).
            let open = settingsSessions.filter { $0.value.window.isVisible }
            let first = open.min { $0.value.window.windowNumber < $1.value.window.windowNumber }
            return ["ok": true, "open": !open.isEmpty,
                    "windowId": first?.value.window.windowNumber ?? 0,
                    "workspace": first?.key.uuidString ?? "",
                    "workspaces": open.keys.map(\.uuidString)]
        case "close-settings":
            // E2E hook: close the workspace-settings editors (one, or all).
            let target = resolveID()
            for (id, s) in settingsSessions where target == nil || id == target { s.close() }
            return ["ok": true]
        case "shot-settings":
            // E2E hook: render that editor window to a PNG (`path`).
            guard let id = resolveID(), let win = settingsSessions[id]?.window else {
                return ["error": "settings window not open"]
            }
            let path = (p["path"] as? String) ?? "/tmp/bromure-remote-settings.png"
            guard let app = NSApp.delegate as? ACAppDelegate else { return ["error": "no app"] }
            return app.debugRenderWindow(win, to: path)
        case "edit-workspace":
            guard let id = resolveID(), let doc = p["doc"] as? [String: Any] else {
                return ["error": "workspace + doc required"]
            }
            let c = controller
            Task { @MainActor in _ = try? await c.saveProfileDoc(id, doc) }
            return ["ok": true]
        case "new-automation":
            guard let adoc = p["automation"] as? [String: Any],
                  let data = try? JSONSerialization.data(withJSONObject: adoc) else {
                return ["error": "automation doc required"]
            }
            let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
            guard let auto = try? dec.decode(ScheduledAutomation.self, from: data) else {
                return ["error": "invalid automation doc"]
            }
            controller.upsertAutomation(auto)
            return ["ok": true, "id": auto.id.uuidString]
        case "delete-automation":
            guard let key = p["id"] as? String, let aid = UUID(uuidString: key) else {
                return ["error": "automation id required"]
            }
            controller.deleteAutomation(aid)
            return ["ok": true]
        case "show-changes":
            // A chat's "Changed N files" chip, as a click from `session` would.
            let sid = (p["session"] as? String).flatMap(UUID.init(uuidString:))
            makeKeyAndOrderFront(nil)
            NotificationCenter.default.post(name: .bromureShowChanges, object: p["files"] as? [String],
                                            userInfo: sid.map { ["session": $0] })
            return ["ok": true, "reviewOpen": sid.map { sessionReviews.window(for: $0) != nil } ?? false,
                    "filePaneOpen": filePaneOpen]
        case "globe":
            // The toolbar globe / ⌃⌘B, exactly as a click (what's on stage decides).
            toggleBrowser(for: nil)
            return ["ok": true, "paneOpen": controller.listModel.browserPaneOpen,
                    "shownBrowser": shownBrowser?.uuidString ?? "",
                    "browserWidth": Double(browserWidthConstraint.constant)]
        case "browser-navigate":
            // Load `url` in the workspace's browser pane (must be open).
            guard let id = resolveID(), let c = browserControllers[id],
                  let url = p["url"] as? String else { return ["error": "browser not open"] }
            c.navigate(url)
            return ["ok": true]
        case "toggle-browser":
            guard let id = resolveID() else { return ["error": "workspace not found"] }
            let open = p["open"] as? Bool ?? !browserOpen.contains(id)
            setBrowserOpen(id, open)
            return ["ok": true, "browserOpen": browserOpen.contains(id),
                    "shownBrowser": shownBrowser?.uuidString ?? "",
                    "browserWidth": Double(browserWidthConstraint.constant)]
        case "open-trace":
            // `workspace` optional → scope the filter (nil = all workspaces).
            openTraceInspector(for: resolveID())
            return ["ok": true, "traceWindowOpen": traceInspectorWindow != nil]
        case "trace-records":
            // Read-back after the store's poll lands — record count + hosts so a
            // test can assert the remote's traces mirrored across the tunnel.
            let recs = remoteTraceStore?.recent ?? []
            return ["ok": true,
                    "count": recs.count,
                    "hosts": Array(Set(recs.map(\.host))).sorted(),
                    "traceWindowOpen": traceInspectorWindow != nil]
        default:
            return ["error": "unknown action: \(action)"]
        }
    }

    private static func presentRemoteError(_ title: String, _ error: Error) {
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = title
        if case GuestExecError.commandFailed(_, let stderr) = error {
            a.informativeText = stderr
        } else {
            a.informativeText = error.localizedDescription
        }
        a.runModal()
    }

    // MARK: Pop-out workspace window (the pill's pop-out, mirroring local)

    /// An extra window onto the mirrored workspace's terminal — the remote
    /// analog of the local pill's pop-out. The mirror window keeps its 1:1
    /// sidebar; the pop-out is just another live attach, torn down when its
    /// window closes or the workspace stops running.
    private func popOutWorkspace(_ id: Profile.ID) {
        if let win = popOutWindows[id] { win.makeKeyAndOrderFront(nil); return }
        guard let profile = controller.profile(for: id) else { return }
        switch controller.runState(for: id) {
        case .running, .booting: break
        case .off, .suspended: return   // pill only shows for running VMs
        }
        let ctl = TerminalSessionController(profile: profile, remoteHost: controller.host.id)
        let idx = controller.tabsModel(for: id)?.activeTab?.index ?? 0
        guard let view = ctl.view(forWindow: idx) else { return }
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 940, height: 640),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered, defer: false)
        win.title = "\(profile.name) — \(controller.host.name)"
        win.center()
        win.isReleasedWhenClosed = false
        let content = NSView()
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor.black.cgColor
        view.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            view.topAnchor.constraint(equalTo: content.topAnchor),
            view.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        win.contentView = content
        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: win, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.reapPopOut(id) }
        }
        win.makeKeyAndOrderFront(nil)
        popOutWindows[id] = win
        popOutControllers[id] = ctl
    }

    /// Tear down a pop-out's attach controller once its window is gone.
    private func reapPopOut(_ id: Profile.ID) {
        popOutWindows[id] = nil
        popOutControllers[id]?.retireAll()
        popOutControllers[id] = nil
    }

    // MARK: Registration-login terminal (remote throwaway VM)

    /// Show a terminal attached to the remote subscription-registration
    /// throwaway VM so the user can watch and complete a provider login. Like
    /// `popOutWorkspace`, but the scratch VM isn't in the mirrored workspace
    /// list — so build a synthetic `Profile` carrying its session id (the
    /// terminal controller only needs `id.uuidString` as the vmID) and skip the
    /// run-state guard. Attach connects immediately: the scratch VM is already
    /// a running session in `/vms` with a live shell bridge.
    private func showRegistrationTerminal(sessionID: UUID, provider: String) {
        if let win = registrationTerminalWindow { win.makeKeyAndOrderFront(nil); return }
        var scratch = Profile(name: provider.isEmpty ? "Sign in" : "Sign in to \(provider)",
                              tool: .codex, authMode: .subscription)
        scratch.id = sessionID
        let ctl = TerminalSessionController(profile: scratch, remoteHost: controller.host.id)
        guard let view = ctl.view(forWindow: 0) else { return }
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 940, height: 640),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered, defer: false)
        win.title = "\(scratch.name) — \(controller.host.name)"
        win.center()
        win.isReleasedWhenClosed = false
        let content = NSView()
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor.black.cgColor
        view.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            view.topAnchor.constraint(equalTo: content.topAnchor),
            view.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        win.contentView = content
        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: win, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.reapRegistrationTerminal() }
        }
        win.makeKeyAndOrderFront(nil)
        FatClientLog.log("remote registration: showing login VM terminal (\(sessionID))")
        registrationTerminalWindow = win
        registrationTerminalController = ctl
    }

    /// Flow ended → close the window (triggers `reapRegistrationTerminal`).
    private func closeRegistrationTerminal() {
        registrationTerminalClosedByFlow = true
        registrationTerminalWindow?.close()
    }

    /// Window gone (user closed it, or the flow closed it) → clean up. The
    /// user closing it gives the sign-in up, as closing a sign-in window
    /// does on the host itself.
    private func reapRegistrationTerminal() {
        if !registrationTerminalClosedByFlow { controller.cancelOwnRegistration() }
        registrationTerminalClosedByFlow = false
        registrationTerminalController?.retireAll()
        registrationTerminalController = nil
        registrationTerminalWindow = nil
    }

    // MARK: Trace Inspector (MITM proxy logs, fetched over the tunnel)

    /// Open (or refocus) the Trace Inspector for this host. Pass a workspace id to
    /// pre-scope the filter to it (the toolbar button does), nil for all
    /// workspaces (the ⇧⌘I shortcut). Mirrors `ACAppDelegate.openTraceInspector`,
    /// but the store polls the remote instead of reading local disk.
    func openTraceInspector(for id: Profile.ID?) {
        let store = remoteTraceStore ?? RemoteTraceStore(controller: controller)
        remoteTraceStore = store
        store.start()
        let view = TraceInspectorView(store: store, profiles: controller.profiles,
                                      initialProfileFilter: id)
        if let win = traceInspectorWindow {
            // Re-host so the filter lands on the workspace the user clicked from.
            win.contentView = NSHostingView(rootView: view)
            win.makeKeyAndOrderFront(nil)
            return
        }
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 600),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered, defer: false)
        win.title = "\(NSLocalizedString("Trace Inspector", comment: "")) — \(controller.host.name)"
        win.center()
        win.contentView = NSHostingView(rootView: view)
        win.isReleasedWhenClosed = false
        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: win, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.reapTraceInspector() }
        }
        win.makeKeyAndOrderFront(nil)
        traceInspectorWindow = win
    }

    /// Stop polling the remote once the inspector window is gone.
    private func reapTraceInspector() {
        remoteTraceStore?.stop()
        remoteTraceStore = nil
        traceInspectorWindow = nil
    }

    // MARK: Browser pane

    private func browserModel(for id: Profile.ID) -> BrowserPaneModel {
        if let m = browserModels[id] { return m }
        let m = BrowserPaneModel()
        m.onRestart = { [weak self] in self?.rebootBrowser(for: id) }
        browserModels[id] = m
        return m
    }

    /// Lazily create the workspace's browser controller in remote-proxy mode.
    /// Nil until the remote subnet + SOCKS port are both known (first `/state`).
    private func browserController(for id: Profile.ID) -> WorkspaceBrowserController? {
        // Turned off in the workspace's settings: no browser here either
        // (the server refuses the agents' browser tools on its side).
        guard !browserDisabled(id) else { return nil }
        if let c = browserControllers[id] { return c }
        // A machine with no VM: its localhost, not a subnet.
        var remote: WorkspaceBrowserController.RemoteProxy?
        var loopback: MachineLoopbackProxy?
        if controller.browserMachines.contains(id) {
            let host = controller.host
            loopback = MachineLoopbackProxy(tunnel: { port in
                MachineStream.open({ RemoteTransport.controlDial(host: host, lane: RemoteTransport.forwardLane) },
                                   "/vms/\(id.uuidString)/tunnel", ["port": port])
            })
        } else {
            guard let subnet = controller.vmnetSubnet, let port = controller.socks?.port else { return nil }
            remote = .init(subnetCIDR: subnet, socksPort: port)
        }
        let profile = controller.profile(for: id)
        let c = WorkspaceBrowserController(
            model: browserModel(for: id), workspaceID: id,
            persistent: profile?.browserPersistent ?? false,
            permissions: .init(
                allowUploads: profile?.browserAllowUploads ?? true,
                allowDownloads: profile?.browserAllowDownloads ?? true,
                webcam: profile?.browserWebcam ?? false,
                microphone: profile?.browserMicrophone ?? false),
            remoteProxy: remote, loopback: loopback, fatClient: true)
        browserControllers[id] = c
        return c
    }

    /// Toggle the browser pane for the shown workspace (⌃⌘B), or open it for a
    /// specific workspace. Needs the tunnel up (subnet + SOCKS), so it no-ops
    /// until the first `/state` arrives.
    func toggleBrowser(for id: Profile.ID?) {
        // A room spans machines: its globe is the focused cell's machine's
        // browser — never whichever workspace was selected before the room.
        if id == nil, let pid = browserWorkspaceForRoom {
            if shownBrowser == pid, browserWidthConstraint.constant > 0 { setBrowserOpen(pid, false) }
            else { setBrowserOpen(pid, true) }
            return
        }
        if id == nil, controller.listModel.selectedRoomID != nil { return }
        // A session on stage: its own browser state — only a live one has one.
        if id == nil, selectedSessionID != nil || controller.listModel.newSessionSelected {
            guard let s = liveSessionOnStage else { return }
            if browserOpenSessions[s.id] != nil {
                browserOpenSessions[s.id] = nil
                if browserOpenSessions.values.contains(s.profileID) { hideShownBrowser() }
                else { setBrowserOpen(s.profileID, false) }
            } else {
                browserOpenSessions[s.id] = s.profileID
                setBrowserOpen(s.profileID, true)
            }
            return
        }
        // Fall back to the selected workspace, not just the mounted terminal:
        // a name-row click shows the dashboard (no terminal mounted, so
        // `shownWorkspace` is nil), but the globe must still target that
        // workspace's browser.
        guard let id = id ?? shownWorkspace ?? controller.listModel.selectedID else { return }
        if browserOpen.contains(id) { setBrowserOpen(id, false) }
        else { setBrowserOpen(id, true) }
    }

    /// Whether closing `closing`'s browser collapses the shared pane: only
    /// when it is the one shown, or none is (another workspace's browser on
    /// screen stays).
    nonisolated static func closeCollapsesPane(closing: Profile.ID, shown: Profile.ID?) -> Bool {
        shown == nil || shown == closing
    }

    private func browserDisabled(_ id: Profile.ID) -> Bool {
        controller.profile(for: id)?.browserDisabled == true
    }

    private func setBrowserOpen(_ id: Profile.ID, _ open: Bool) {
        if open {
            if browserDisabled(id) {
                FatClientLog.log("browser: turned off for workspace \(id.uuidString.prefix(8))"); return
            }
            if shownBrowser == id, browserWidthConstraint.constant > 0 { return }   // already shown
            guard let ctl = browserController(for: id) else {
                FatClientLog.log("browser: tunnel not ready (no subnet/socks yet)"); return
            }
            browserOpen.insert(id)
            shownBrowser = id
            let host = NSHostingView(rootView: BrowserPaneView(model: browserModel(for: id)))
            host.translatesAutoresizingMaskIntoConstraints = false
            // The width constraint is the ONLY size authority — otherwise the
            // SwiftUI content adds a required min-width that beats the width-0
            // "closed" constant, so the globe's second click only shrinks the
            // pane to that minimum instead of collapsing it.
            host.sizingOptions = []
            for sub in browserPaneHost.subviews { sub.removeFromSuperview() }
            browserPaneHost.addSubview(host)
            NSLayoutConstraint.activate([
                host.leadingAnchor.constraint(equalTo: browserPaneHost.leadingAnchor),
                host.trailingAnchor.constraint(equalTo: browserPaneHost.trailingAnchor),
                host.topAnchor.constraint(equalTo: browserPaneHost.topAnchor),
                host.bottomAnchor.constraint(equalTo: browserPaneHost.bottomAnchor),
            ])
            let initial = expandedBrowserWidth >= Self.browserPaneMinWidth
                ? expandedBrowserWidth : max(480, frame.width * 0.42)
            // Browser + Files can't both fit beside the chat's floor: fold the
            // Files pane in the same move (B15/B19, as in the local window).
            let foldFiles = filePaneOpen
                && StageSplit.foldsFiles(area: stageSplitArea, fileWidth: filePaneWidthConstraint.constant)
            if foldFiles { setFilePaneOpen(false) }
            setBrowserWidth(clampBrowserWidth(initial, fileWidth: foldFiles ? 0 : nil))
            ctl.setVisible(true)
            controller.listModel.browserPaneOpen = true
            // Relay the remote agent's browser MCP to this local browser.
            ensureBrowserRelay(id)
            // First browser opened this session: offer the VPN to the remote
            // host so its VMs are reachable system-wide, not just from the pane.
            // (A machine with no VM has nothing on that network.)
            if !controller.browserMachines.contains(id) { offerBrowserVPNIfNeeded() }
        } else {
            // Closing a browser that is only remembered open (another
            // workspace's browser is on screen) forgets it and stops its
            // VM, but must leave the shared pane — and the browser in it —
            // alone. Finding: "Disabling a hidden workspace browser closes
            // another workspace's visible pane".
            let collapsePane = Self.closeCollapsesPane(closing: id, shown: shownBrowser)
            browserOpen.remove(id)
            browserOpenSessions = browserOpenSessions.filter { $0.value != id }
            if shownBrowser == id { shownBrowser = nil; controller.listModel.browserPaneOpen = false }
            // Pane CLOSED (not just switched away) → arm the idle teardown, so a
            // hidden browser VM is suspended after 10s and torn down after
            // ~5min, exactly like the native window. (Workspace-switch hides go
            // through hideShownBrowser with teardownWhenHidden:false, which
            // keeps the VM resumable.) Without this the fat client's browser
            // lived forever once opened.
            browserControllers[id]?.setVisible(false, teardownWhenHidden: true)
            guard collapsePane else {
                controller.listModel.browserOpenWorkspaces = browserOpen
                return
            }
            // Detach the browser content so nothing inside it can resist the
            // width-0 close (a residual SwiftUI/framebuffer minimum was leaving
            // the pane "smaller but not gone"), then animate the collapse with a
            // forced layout pass — same shape as the file pane, which collapses
            // cleanly. Re-opening rebuilds the host.
            for sub in browserPaneHost.subviews { sub.removeFromSuperview() }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                ctx.allowsImplicitAnimation = true
                setBrowserWidth(0)
                contentView?.layoutSubtreeIfNeeded()
            }
        }
        // Keep the toolbar globe's per-workspace tint in sync (the button reads
        // browserOpenWorkspaces.contains(selectedID); see SessionListModel).
        controller.listModel.browserOpenWorkspaces = browserOpen
    }

    /// The workspace VM rebooted (uptime reset in /state), so its network is
    /// fresh — rebuild the attached browser. Mirrors the native window's
    /// `rebootBrowser`. A browser the user is looking at is torn down and
    /// re-shown immediately; a hidden one is just discarded and recreates fresh
    /// the next time it's shown. No-op if this workspace never opened a browser.
    private func rebootBrowser(for id: Profile.ID) {
        // Its channel belonged to the VM that went.
        browserRelays.removeValue(forKey: id)?.stop()
        guard browserControllers[id] != nil else { return }
        let wasShown = shownBrowser == id && controller.listModel.selectedID == id
        browserControllers[id]?.stop()
        browserControllers[id] = nil
        FatClientLog.log("browser: workspace \(id.uuidString.prefix(8)) rebooted — rebuilding pane")
        if wasShown {
            shownBrowser = nil            // clear setBrowserOpen's already-shown guard
            setBrowserOpen(id, true)      // recreate controller + relay, re-show
        }
    }

    /// The host changed the workspace's browser settings. Turned off: the
    /// pane closes and this client's browser VM and relay go now -- not at
    /// the next open (finding "Remote browser ignores the workspace's Browser
    /// off setting", CWE-863). Otherwise (turned back on, or a boot setting
    /// changed): an open browser restarts with the new settings.
    private func browserSettingsChanged(for id: Profile.ID) {
        guard browserDisabled(id) else { rebootBrowser(for: id); return }
        if browserOpen.contains(id) || shownBrowser == id { setBrowserOpen(id, false) }
        browserOpenSessions = browserOpenSessions.filter { $0.value != id }
        browserControllers[id]?.stop()
        browserControllers[id] = nil
        browserRelays[id]?.stop()
        browserRelays[id] = nil
        controller.listModel.browserOpenWorkspaces = browserOpen
        FatClientLog.log("browser: turned off on the host for \(id.uuidString.prefix(8)) -- closed")
    }

    /// The relays whose VM no longer runs.
    nonisolated static func relaysOver(_ relays: some Sequence<Profile.ID>,
                                       state: (Profile.ID) -> SessionListModel.RunState) -> [Profile.ID] {
        relays.filter { [.off, .suspended].contains(state($0)) }
    }

    /// Start the browser-MCP relay for a workspace so the remote agent's
    /// `browser_*` tools (Claude opening a page) are redirected to THIS rich
    /// client's pane instead of opening on the remote's own app. Dialing the
    /// `browser-mcp <vm>` channel is what takes the guest's browser stream over
    /// from the remote, so it must be up BEFORE the agent uses the browser —
    /// not only after the user clicks the globe. Idempotent; guarded on a live
    /// VM so we don't spin re-dialing an off workspace.
    private func ensureBrowserRelay(_ id: Profile.ID) {
        guard browserRelays[id] == nil, !browserDisabled(id) else { return }
        let machine = controller.browserMachines.contains(id)
        guard machine || (!controller.isAgentHost && !controller.agentHostWorkspaces.contains(id)) else { return }
        let state = controller.runState(for: id)
        guard state == .running || state == .booting else { return }
        if machine {
            let host = controller.host
            let server = BrowserMCPServer(browser: { [weak self] in self?.browserControllers[id] },
                                          ensureBrowser: { [weak self] in self?.showBrowserForAgent(id) })
            let relay = BrowserCallRelay(machine: id, mirror: true,
                                         dial: { RemoteTransport.controlDial(host: host) },
                                         answer: { await server.handle(line: $0) })
            browserRelays[id] = relay
            relay.start()
            return
        }
        let relay = BrowserMCPRelayClient(
            host: controller.host, vm: id.uuidString,
            browser: { [weak self] in self?.browserControllers[id] },
            disabled: { [weak self] in self?.browserDisabled(id) ?? true },
            ensureBrowser: { [weak self] in
                // The remote agent needs a browser that isn't up yet — boot it
                // here, surfacing the pane the way the local window does.
                self?.showBrowserForAgent(id)
            })
        browserRelays[id] = relay
        relay.start()
    }

    /// An agent tool call needs this workspace's browser and it isn't ready —
    /// the local window's `ensureBrowserForMCP` rule, mirrored: when the agent
    /// STARTS a browser for the workspace on stage, reveal the pane (they asked
    /// the agent to browse — show it); a background workspace boots hidden, and
    /// a browser whose pane the user closed stays closed (it just resumes).
    /// With a room on stage: the machine of its focused cell, the only
    /// browser the room may show beside it.
    private var browserWorkspaceForRoom: Profile.ID? {
        controller.listModel.selectedRoomID != nil ? controller.listModel.roomFocusProfileID : nil
    }

    private func showBrowserForAgent(_ id: Profile.ID) {
        let onStage = controller.listModel.selectedRoomID != nil
            ? browserWorkspaceForRoom == id
            : (liveSessionOnStage?.profileID ?? controller.listModel.selectedID) == id
        let starting = browserControllers[id].map { $0.state == .idle } ?? true
        let paneShown = shownBrowser == id && browserWidthConstraint.constant > 0
        FatClientLog.log("browser: agent wants \(id.uuidString.prefix(8)) onStage=\(onStage) starting=\(starting) shown=\(paneShown)")
        browserRouteLog("mirror ensure \(id.uuidString.prefix(8)) onStage=\(onStage) starting=\(starting) shown=\(paneShown)")
        if onStage, starting, !paneShown {
            if let s = liveSessionOnStage, s.profileID == id { browserOpenSessions[s.id] = id }
            setBrowserOpen(id, true)   // opens the pane AND boots (setVisible(true))
            // …when it does: a pane that stays shut left the tool call
            // waiting on a browser nobody started (the server's twin,
            // UnifiedSessionWindow.ensureBrowserForMCP). Still idle: boot it.
            if let c = browserController(for: id), c.state == .idle { c.ensureRunning() }
            return
        }
        browserController(for: id)?.ensureRunning()
    }

    /// Whether we've already offered the VPN this session (asked once, then the
    /// toolbar tunnel toggle is the way to change it).
    private var didOfferBrowserVPN = false

    /// The first time a browser is enabled in this remote window, offer to turn
    /// on the VPN — the system-wide utun tunnel to the remote host. Without it
    /// the browser still reaches the remote's workspaces over Bromure's built-in
    /// per-app tunnel; with it, this Mac routes to the remote's VMs system-wide
    /// so other apps can reach them by address too. No-op if the tunnel is
    /// already on, if we've asked before, or in headless auto-open (E2E) mode.
    private func offerBrowserVPNIfNeeded() {
        // Never raise the blocking VPN modal while servicing a headless debug
        // action — a nested `runModal()` would wedge the main-thread
        // `/debug/fatclient` handler (no one is there to dismiss it on CI).
        guard !didOfferBrowserVPN, !controller.tunnelEnabled, !autoBrowser, !debugDriving else { return }
        didOfferBrowserVPN = true
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = String(
            format: NSLocalizedString("Turn on the VPN to “%@”?", comment: ""),
            controller.host.name)
        alert.informativeText = NSLocalizedString(
            "The browser can already reach this remote's workspaces over Bromure's built-in per-app tunnel. Turning on the VPN routes this Mac to the remote's VMs system-wide, so your other apps and terminals can reach them by address too. macOS asks you to approve a network helper once.",
            comment: "")
        alert.addButton(withTitle: NSLocalizedString("Turn On VPN", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Not Now", comment: ""))
        controller.presentSheet(alert) { [weak self] resp in
            if resp == .alertFirstButtonReturn { self?.controller.setTunnelEnabled(true) }
        }
    }

    /// Hide the browser pane without forgetting the workspace's open state
    /// (used when switching to the Grid or another workspace) — the browser VM
    /// stays resumable so returning re-shows it instantly.
    private func hideShownBrowser() {
        guard let prev = shownBrowser else { return }
        browserControllers[prev]?.setVisible(false, teardownWhenHidden: false)
        shownBrowser = nil
        setBrowserWidth(0)
        controller.listModel.browserPaneOpen = false
    }

    /// The session on stage when it's live — the only kind that can show a
    /// browser (an asleep one has no globe to close it with).
    private var liveSessionOnStage: AgentSession? {
        let model = controller.listModel
        guard let sid = selectedSessionID, !model.newSessionSelected,
              let s = controller.sessionStore.session(sid),
              SessionHome.liveTabPosition(for: s, in: model) != nil else { return nil }
        switch controller.runState(for: s.profileID) {
        case .running, .booting: return s
        default: return nil
        }
    }

    /// Collapse the sidebar to the hierarchy-less icon rail, or expand it back
    /// — the fat-client counterpart of the local window's `setSidebarCollapsed`.
    /// `controller.listModel.sidebarCollapsed` drives the shared `SessionSidebar`
    /// to swap to the rail; the width constraint animates to match.
    private func setSidebarCollapsed(_ collapsed: Bool, animated: Bool) {
        guard collapsed != sidebarCollapsed else { return }
        sidebarCollapsed = collapsed
        UserDefaults.standard.set(collapsed, forKey: Self.sidebarCollapsedKey)
        controller.listModel.sidebarCollapsed = collapsed
        let target = collapsed ? Self.sidebarRailWidth : expandedSidebarWidth
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                ctx.allowsImplicitAnimation = true
                sidebarWidthConstraint.animator().constant = target
                contentView?.layoutSubtreeIfNeeded()
            }
        } else {
            sidebarWidthConstraint.constant = target
        }
    }

    private func makeSidebar() -> SessionSidebar {
        let c = controller
        return SessionSidebar(
            model: c.listModel,
            gridStore: c.gridStore,
            onSelectGrid: { [weak self] in self?.showGrid() },
            onRemoveGridCell: { [weak self] id in
                self?.controller.gridStore.remove(id: id); self?.controller.pushGridLayout()
            },
            onFocusGridCell: { [weak self] id in
                self?.showGrid(); self?.controller.gridStore.focusedCellID = id; self?.controller.pushGridLayout()
            },
            onDropGridPayload: { [weak self] payload in
                guard let self, let d = GridDragPayload.decode(payload) else { return false }
                _ = self.controller.gridStore.add(profileID: d.profileID, windowIndex: d.windowIndex, label: d.label)
                self.controller.pushGridLayout()
                return true
            },
            onGridEdited: { [weak self] in self?.controller.pushGridLayout() },
            onAddAllToGrid: { _ in },
            onSelect: { [weak self] id in self?.selectWorkspaceName(id) },
            // The sidebar emits model POSITIONS (row order); the remote API and
            // the surface cache want tmux WINDOW INDICES — map first, exactly
            // like the local window does in `SessionPane`. Passing the position
            // straight through mis-selects (and worse, mis-closes) tabs as soon
            // as window indices have gaps.
            onSelectTab: { [weak self] id, pos in
                guard let self, let index = self.windowIndex(for: id, position: pos) else { return }
                self.clearSessionStage()
                self.controller.selectTab(id, index: index)
                // A tab from the Machines list is a terminal, full stop.
                self.sessionViewMode = .terminal
                self.showWorkspace(id, window: index)
            },
            onNewTab: { [weak self] id in self?.controller.newTab(id) },
            onCloseTab: { [weak self] id, pos in
                guard let self, let index = self.windowIndex(for: id, position: pos) else { return }
                self.controller.closeTab(id, index: index)
            },
            onTabAction: { [weak self] id, pos, action in
                guard let self, let index = self.windowIndex(for: id, position: pos) else { return }
                self.tabAction(id, index: index, action: action)
            },
            onSelectDocker: { [weak self] id in self?.showDockerDashboard(id) },
            onOpenContainer: { [weak self] id, cid in self?.showDockerDashboard(id, container: cid) },
            onDetachVM: { _ in },
            onCloseVM: { _ in },
            onStart: { [weak self] id in self?.controller.startWorkspace(id) },
            onShutdown: { [weak self] id in self?.controller.shutdownWorkspace(id) },
            onSuspend: { [weak self] id in self?.controller.suspendWorkspace(id) },
            onRestart: { [weak self] id in self?.confirmReboot(id) },
            onEdit: { [weak self] id in self?.openWorkspaceSettings(id) },
            // No route for these on the server: not offered, rather than a
            // menu item that does nothing.
            onDuplicate: nil,
            onReset: nil,
            onDelete: { [weak self] id in self?.confirmDeleteWorkspace(id) },
            onCompromise: { [weak self] id, remedy in self?.confirmCompromiseRemedy(id, remedy) },
            // Option-click runs the credential wizard first, same gesture as
            // the local window's "+".
            onNewProfile: { [weak self] in
                self?.createWorkspace(withWizard: NSEvent.modifierFlags.contains(.option))
            },
            automationStore: c.automationStore,
            findingStore: c.findingStore,
            onNewAutomation: { [weak self] in self?.showAutomationEditor(nil) },
            onShowAutomationBoard: { [weak self] in self?.showAutomationBoard() },
            taskStore: c.taskStore,
            onShowTaskBoard: { [weak self] in self?.showTaskBoard() },
            onNewTask: { [weak self] in
                guard let self else { return }
                self.showTaskBoard()
                self.controller.listModel.newTaskRequested = true
            },
            sessionStore: c.sessionStore,
            roomStore: c.roomStore,
            inbox: inbox,
            onShowInbox: { [weak self] tab in self?.showInbox(tab: tab) },
            onNewSession: { [weak self] in self?.showNewSession() },
            onSelectSession: { [weak self] id in self?.selectSession(id) },
            sessionActions: sessionStageActions,
            kubeStore: c.kubeStore,
            onSelectKube: { [weak self] id in self?.showKubeDashboard(id) },
            onNewKube: { [weak self] in self?.showNewKubeCluster() },
            onKubeAction: { [weak self] id, action in self?.performKubeAction(id, action) },
            onSelectRegistry: { [weak self] id in self?.showRegistryDashboard(id) },
            onNewRegistry: { [weak self] in self?.showNewRegistry() },
            onRegistryAction: { [weak self] id, action in self?.performRegistryAction(id, action) },
            onRewindHome: { [weak self] id in self?.showRewindHome(id) },
            onFleet: { [weak self] id, action in self?.fleetAction(id, action) },
            footer: c.cloud.map { AnyView(CloudHoursFooter(cloud: $0)) })
    }

    /// Remove (block) asks first when the machine is in the fleet.
    private func fleetAction(_ id: UUID, _ action: FleetAction) {
        let c = controller
        if action == .block, let name = c.listModel.profileRows.first(where: { $0.id == id })?.name {
            FleetAdmissionPrompter.confirmRemove(name, on: self) { c.fleetAction(id, .block) }
        } else {
            c.fleetAction(id, action)
        }
    }

    // MARK: Stage

    private func showGrid() {
        clearSessionStage()
        controller.listModel.gridSelected = true
        controller.listModel.selectedID = nil
        unmountTerminal()
        clearAutomationBoard()
        clearTaskBoard()
        clearInbox()
        clearVMDashboard()
        clearDockerDashboard()
        clearKubeDashboard()
        clearRegistryDashboard()
        // The Grid has no browser pane — collapse any shown browser (it stays
        // resumable, so returning to the workspace re-shows it).
        hideShownBrowser()
        if gridView == nil {
            let ds = GridStageView.DataSource(
                profile: { [weak self] pid in self?.controller.profile(for: pid) },
                tabsModel: { [weak self] pid in self?.controller.tabsModel(for: pid) },
                runState: { [weak self] pid in self?.controller.runState(for: pid) ?? .off },
                onStart: { [weak self] pid in self?.controller.startWorkspace(pid) },
                onJump: { [weak self] pid, idx in self?.showWorkspace(pid, window: idx) },
                remoteHost: controller.host.id,
                // Stage-side grid edits (✕, drop-add, swap, zoom) must reach
                // the remote, or the next /state poll reverts them.
                onEdited: { [weak self] in self?.controller.pushGridLayout() },
                sessionTitle: { [weak self] pid, w in
                    self?.controller.sessionStore.session(profileID: pid, windowIndex: w)
                        .flatMap(AgentSession.liveTitle)
                })
            let v = GridStageView(store: controller.gridStore, dataSource: ds)
            v.translatesAutoresizingMaskIntoConstraints = false
            gridView = v
        }
        mount(gridView!)
    }

    /// Name-row click: show the workspace's dashboard (mirrors the local
    /// window's `selectWorkspaceName`), even when the VM is running. Individual
    /// tabs still open their terminal via `onSelectTab` → `showWorkspace(_:window:)`.
    private func selectWorkspaceName(_ id: Profile.ID) {
        clearSessionStage()
        controller.listModel.gridSelected = false
        controller.listModel.selectedID = id
        gridView?.removeFromSuperview()
        clearAutomationBoard()
        clearTaskBoard()
        clearInbox()
        clearDockerDashboard()
        clearKubeDashboard()
        clearRegistryDashboard()
        unmountTerminal()
        showVMDashboard(id)
        followBrowserPane(for: id)
    }

    private func showWorkspace(_ id: Profile.ID, window: Int? = nil) {
        controller.listModel.gridSelected = false
        controller.listModel.selectedID = id
        // Detach the grid so its surfaces don't fight for the stage.
        gridView?.removeFromSuperview()
        clearAutomationBoard()
        clearTaskBoard()
        clearInbox()
        clearDockerDashboard()
        clearKubeDashboard()
        clearRegistryDashboard()
        // Same gate as the local window's `selectRow`: an off/suspended VM has
        // no terminal to attach — mounting one anyway left the login greeting
        // ("Last login: …") on screen while the attach pump polled a VM that
        // doesn't exist. Show the VM dashboard instead, exactly like local.
        switch controller.runState(for: id) {
        case .running, .booting:
            clearVMDashboard()
            let idx = window ?? controller.tabsModel(for: id)?.activeTab?.index ?? 0
            mountTerminal(for: id, window: idx)
        case .off, .suspended:
            unmountTerminal()
            showVMDashboard(id)
        }
        controller.listModel.beautifiedActive = viewMode == .beautified
        followBrowserPane(for: id)
    }

    /// The browser pane shows one workspace's browser at a time: show the
    /// selected one's if it's open, else collapse (keeping the other's VM
    /// resumable). Shared by name-row and tab/terminal selection.
    private func followBrowserPane(for id: Profile.ID) {
        // Start the browser-MCP relay for the selected workspace so a browser
        // Claude opens lands in this pane, even if the user never clicked the
        // globe first (otherwise the remote services it on its own app).
        ensureBrowserRelay(id)
        if selectedSessionID != nil {
            // A session's own state, not the machine's.
            if let s = liveSessionOnStage, s.profileID == id, browserOpenSessions[s.id] != nil {
                setBrowserOpen(id, true)
            } else {
                hideShownBrowser()
            }
            if autoBrowser { setBrowserOpen(id, true) }
            return
        }
        if browserOpen.contains(id) {
            setBrowserOpen(id, true)
        } else if let prev = shownBrowser, prev != id {
            hideShownBrowser()
        }
        if autoBrowser { setBrowserOpen(id, true) }
    }

    // MARK: VM dashboard (off/suspended workspaces, mirrors the local stage)

    private func showVMDashboard(_ id: Profile.ID) {
        guard let profile = controller.profile(for: id) else { return }
        let state = controller.runState(for: id)
        if shownDashboard?.id == id, shownDashboard?.state == state,
           dashboardHost?.superview === stage { return }
        let spec = controller.specs[id] ?? .init()
        let c = controller
        let view = VMDashboardView(
            model: c.tabsModel(for: id),
            profile: profile,
            accentHex: profile.color.hexInUI,
            state: state,
            vCPUs: spec.cpus,
            diskAllocatedBytes: spec.diskAllocatedBytes,
            diskCapacityBytes: spec.diskCapacityBytes,
            startedAt: c.bootTimes[id],
            onNewTerminal: { c.newTab(id) },
            onSuspend:     { c.suspendWorkspace(id) },
            onReboot:      { [weak self] in self?.confirmReboot(id) },
            onShutdown:    { c.shutdownWorkspace(id) },
            onResume:      { c.startWorkspace(id) },
            // A partial document: the host overlays the one field it names.
            onSaveNotes:   { text, base in await c.saveNotesInOrder(id, text, ifStill: base) })
        let host = NSHostingView(rootView: view)
        host.translatesAutoresizingMaskIntoConstraints = false
        host.sizingOptions = []   // never let SwiftUI size the window
        dashboardHost = host
        shownDashboard = (id, state)
        mount(host)
    }

    /// A snapshot changed the shown workspace's profile (notes saved in its
    /// settings, a rename): the dashboard shows the new copy without being
    /// rebuilt, so its vitals history keeps.
    private func refreshDashboardProfile() {
        guard let id = shownDashboard?.id, let host = dashboardHost,
              let profile = controller.profile(for: id) else { return }
        var view = host.rootView
        guard view.profile != profile else { return }
        view.profile = profile
        view.accentHex = profile.color.hexInUI
        host.rootView = view
    }

    /// A deleted workspace leaves the stage, the selection, its pop-out and
    /// its settings window — at once after our delete (no new revision), or
    /// at the snapshot that drops it.
    private func leaveGoneWorkspaces() {
        // Its browser first, while the stage/selection still name it: the
        // pane closes (the globe and ⌘⌃B had no id left to close it with),
        // its local browser VM stops, and the browser-MCP relay that dialed
        // the deleted id forever ends. Its terminal surfaces are retired.
        let release = Self.goneIDs(in: browserOpen.union(shownBrowser.map { [$0] } ?? [])
            .union(browserControllers.keys).union(browserRelays.keys).union(termControllers.keys)
            .union(browserModels.keys), isGone: controller.isGone)
        for id in release {
            if shownBrowser == id {
                setBrowserOpen(id, false)
            } else if browserOpen.contains(id) {
                // Only remembered open (another workspace's browser is on
                // screen): forgotten, never collapsing the pane that shows.
                browserOpen.remove(id)
                browserOpenSessions = browserOpenSessions.filter { $0.value != id }
                controller.listModel.browserOpenWorkspaces = browserOpen
            }
            browserControllers.removeValue(forKey: id)?.stop()
            browserRelays.removeValue(forKey: id)?.stop()
            browserModels[id] = nil
            if shownWorkspace != id { termControllers.removeValue(forKey: id)?.retireAll() }
        }
        if let id = shownDashboard?.id, controller.isGone(id) { clearVMDashboard() }
        if let id = shownWorkspace, controller.isGone(id) {
            unmountTerminal()
            termControllers.removeValue(forKey: id)?.retireAll()
        }
        if let id = controller.listModel.selectedID, controller.isGone(id) {
            controller.listModel.selectedID = nil
        }
        for id in Array(popOutWindows.keys) where controller.isGone(id) { popOutWindows[id]?.close() }
        for id in Array(settingsSessions.keys) where controller.isGone(id) { closeSettingsWindow(id) }
    }

    /// The ids among `ids` whose workspace is gone from the mirror.
    nonisolated static func goneIDs(in ids: Set<Profile.ID>, isGone: (Profile.ID) -> Bool) -> [Profile.ID] {
        ids.filter(isGone).sorted { $0.uuidString < $1.uuidString }
    }

    private func clearVMDashboard() {
        dashboardHost?.removeFromSuperview()
        dashboardHost = nil
        shownDashboard = nil
    }

    // MARK: Docker dashboard (mirrors the local overlay)

    /// Docker dashboard for a running remote workspace. Data comes from the
    /// mirrored `TabsModel` (containers/images/volumes ride `/state`); actions
    /// ride `POST /vms/{id}/docker`. Opening turns on the guest's gated stats
    /// polling for the duration, like the local dashboard.
    func showDockerDashboard(_ id: Profile.ID, container: String? = nil) {
        guard let model = controller.tabsModel(for: id) else { return }   // needs a running VM
        controller.listModel.gridSelected = false
        controller.listModel.selectedID = id
        gridView?.removeFromSuperview()
        unmountTerminal()
        clearAutomationBoard()
        clearTaskBoard()
        clearInbox()
        clearVMDashboard()
        clearKubeDashboard()
        clearRegistryDashboard()
        if let prev = dockerShownFor, prev != id {
            controller.setDockerWatch(prev, on: false)
        }
        controller.listModel.dockerSelectedID = id
        let c = controller
        let view = DockerDashboardView(
            model: model,
            accentHex: c.profile(for: id)?.color.hexInUI ?? "#3B82F6",
            onRun: { spec in
                c.dockerAction(id, [
                    "action": "run", "image": spec.image, "name": spec.name,
                    "ports": spec.ports, "env": spec.env, "volumes": spec.volumes,
                    "inheritEnv": spec.inheritEnv, "inheritProxy": spec.inheritProxy,
                    "interactive": spec.interactive,
                ])
            },
            onStart:  { cid in c.dockerAction(id, ["action": "start", "container": cid]) },
            onStop:   { cid in c.dockerAction(id, ["action": "stop", "container": cid]) },
            onRemove: { cid in c.dockerAction(id, ["action": "remove", "container": cid]) },
            onAttach: { cid, shell in c.dockerAction(id, ["action": "attach", "container": cid, "shell": shell]) },
            onLogs:   { cid in c.dockerAction(id, ["action": "logs", "container": cid]) },
            onVolumeCreate: { name in c.dockerAction(id, ["action": "volume-create", "volume": name]) },
            onVolumeRemove: { name in c.dockerAction(id, ["action": "volume-remove", "volume": name]) },
            onInstallBinfmt:   { c.dockerAction(id, ["action": "binfmt"]) },
            onUninstallBinfmt: { c.dockerAction(id, ["action": "binfmt-off"]) },
            initialContainerID: container)
        let host = NSHostingView(rootView: view)
        host.translatesAutoresizingMaskIntoConstraints = false
        host.sizingOptions = []   // never let SwiftUI size the window
        dockerHost = host
        dockerShownFor = id
        mount(host)
        controller.setDockerWatch(id, on: true)
    }

    // MARK: Kubernetes dashboard (mirrors the local overlay)

    /// A cluster's dashboard from the mirrored store; verbs ride
    /// `POST /k8s/{id}/…`. Opening switches the host's probe to the fast
    /// cadence for the duration, like the local window.
    func showKubeDashboard(_ id: UUID) {
        guard controller.kubeStore.cluster(id) != nil else { return }
        controller.listModel.gridSelected = false
        gridView?.removeFromSuperview()
        unmountTerminal()
        clearAutomationBoard()
        clearTaskBoard()
        clearInbox()
        clearVMDashboard()
        clearDockerDashboard()
        clearKubeDashboard()
        clearRegistryDashboard()
        clearSessionStage()
        if let prev = kubeShownFor, prev != id { controller.setKubeWatch(prev, on: false) }
        controller.listModel.kubeSelectedID = id
        let c = controller
        let actions = KubeDashboardActions(
            start:   { c.kubeAction(id, "start") },
            stop:    { c.kubeAction(id, "stop") },
            restart: { c.kubeAction(id, "restart") },
            delete:  { [weak self] in self?.clearKubeDashboard(); c.kubeAction(id, "delete") },
            setAccess: { c.setKubeAccess(id, $0) },
            setAutoStart: { c.kubeAction(id, "autostart", body: ["on": $0]) },
            copyKubeconfig: {
                Task { @MainActor in
                    if let y = await c.fetchKubeconfig(id) { platformCopyToPasteboard(y) }
                }
            })
        let view = KubeDashboardView(
            store: c.kubeStore, clusterID: id,
            workspaces: c.listModel.profileRows.map { KubeWorkspaceRef(id: $0.id, name: $0.name) },
            actions: actions)
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        host.translatesAutoresizingMaskIntoConstraints = false
        kubeHost = host
        kubeShownFor = id
        mount(host)
        controller.setKubeWatch(id, on: true)
    }

    private func clearKubeDashboard() {
        guard let id = kubeShownFor else { return }
        controller.setKubeWatch(id, on: false)
        kubeShownFor = nil
        controller.listModel.kubeSelectedID = nil
        kubeHost?.removeFromSuperview()
        kubeHost = nil
    }

    /// The creation sheet — the host provisions; the mirror shows the new
    /// cluster on the next poll.
    func showNewKubeCluster() {
        guard kubeSheetWindow == nil else { return }
        let c = controller
        let sheet = NewKubeClusterSheet(
            workspaces: c.listModel.profileRows.map { KubeWorkspaceRef(id: $0.id, name: $0.name) },
            existingNames: c.kubeStore.clusters.map(\.name),
            hostMemoryGB: 0,
            onCreate: { [weak self] name, spec, access, autoStart, synologyPassword in
                self?.dismissKubeSheet()
                c.createKubeCluster(name: name, spec: spec, access: access, autoStart: autoStart,
                                    synologyPassword: synologyPassword)
                c.listModel.machinesExpanded = true
            },
            onCancel: { [weak self] in self?.dismissKubeSheet() })
        let hc = NSHostingController(rootView: sheet)
        let win = NSWindow(contentViewController: hc)
        win.styleMask = [.titled]
        win.isReleasedWhenClosed = false
        kubeSheetWindow = win
        beginSheet(win)
    }

    private func dismissKubeSheet() {
        guard let win = kubeSheetWindow else { return }
        endSheet(win)
        win.orderOut(nil)
        kubeSheetWindow = nil
    }

    // MARK: Rewind home (over the server's checkpoint API)

    private var rewindSheetWindow: NSWindow?

    func showRewindHome(_ id: Profile.ID) {
        guard rewindSheetWindow == nil, let profile = controller.profile(for: id) else { return }
        let c = controller
        let sheet = HomeRewindSheet(
            name: profile.name,
            isRunning: {
                switch c.runState(for: id) {
                case .running, .booting: return true
                default: return false
                }
            },
            list: { await c.listHomeCheckpoints(id) },
            rewind: { cp in await c.rewindHome(id, to: cp) },
            shutdown: { c.shutdownWorkspace(id) },
            onClose: { [weak self] in self?.dismissRewindSheet() })
        let hc = NSHostingController(rootView: sheet)
        let win = NSWindow(contentViewController: hc)
        win.styleMask = [.titled]
        win.isReleasedWhenClosed = false
        rewindSheetWindow = win
        beginSheet(win)
    }

    private func dismissRewindSheet() {
        guard let win = rewindSheetWindow else { return }
        endSheet(win)
        win.orderOut(nil)
        rewindSheetWindow = nil
    }

    // MARK: Container registry dashboard (mirrors the local overlay)

    func showRegistryDashboard(_ id: UUID) {
        guard controller.kubeStore.registry(id) != nil else { return }
        controller.listModel.gridSelected = false
        gridView?.removeFromSuperview()
        unmountTerminal()
        clearAutomationBoard()
        clearTaskBoard()
        clearInbox()
        clearVMDashboard()
        clearDockerDashboard()
        clearKubeDashboard()
        clearRegistryDashboard()
        clearSessionStage()
        if let prev = registryShownFor, prev != id { controller.setRegistryWatch(prev, on: false) }
        controller.listModel.registrySelectedID = id
        let c = controller
        let actions = KubeRegistryActions(
            start:   { c.registryAction(id, "start") },
            stop:    { c.registryAction(id, "stop") },
            restart: { c.registryAction(id, "restart") },
            delete:  { [weak self] in self?.clearRegistryDashboard(); c.registryAction(id, "delete") },
            setAccess: { c.setRegistryAccess(id, $0) },
            setAutoStart: { c.registryAction(id, "autostart", body: ["on": $0]) })
        let view = KubeRegistryDashboardView(
            store: c.kubeStore, registryID: id,
            workspaces: c.listModel.profileRows.map { KubeWorkspaceRef(id: $0.id, name: $0.name) },
            actions: actions)
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        host.translatesAutoresizingMaskIntoConstraints = false
        registryHost = host
        registryShownFor = id
        mount(host)
        controller.setRegistryWatch(id, on: true)
    }

    private func clearRegistryDashboard() {
        guard let id = registryShownFor else { return }
        controller.setRegistryWatch(id, on: false)
        registryShownFor = nil
        controller.listModel.registrySelectedID = nil
        registryHost?.removeFromSuperview()
        registryHost = nil
    }

    func showNewRegistry() {
        guard kubeSheetWindow == nil else { return }
        let c = controller
        let sheet = NewRegistrySheet(
            workspaces: c.listModel.profileRows.map { KubeWorkspaceRef(id: $0.id, name: $0.name) },
            existingNames: c.kubeStore.registries.map(\.name),
            onCreate: { [weak self] name, memoryGB, diskGB, access, autoStart in
                self?.dismissKubeSheet()
                c.createRegistry(name: name, memoryGB: memoryGB, diskGB: diskGB, access: access, autoStart: autoStart)
                c.listModel.machinesExpanded = true
            },
            onCancel: { [weak self] in self?.dismissKubeSheet() })
        let hc = NSHostingController(rootView: sheet)
        let win = NSWindow(contentViewController: hc)
        win.styleMask = [.titled]
        win.isReleasedWhenClosed = false
        kubeSheetWindow = win
        beginSheet(win)
    }

    private func performRegistryAction(_ id: UUID, _ action: KubeRowAction) {
        switch action {
        case .start:   controller.registryAction(id, "start")
        case .stop:    controller.registryAction(id, "stop")
        case .restart: controller.registryAction(id, "restart")
        case .access:  showRegistryDashboard(id)
        case .delete:
            guard let r = controller.kubeStore.registry(id) else { return }
            let alert = NSAlert()
            alert.messageText = String(format: NSLocalizedString("Delete registry “%@”?", comment: "registry"), r.name)
            alert.informativeText = NSLocalizedString("Stops the registry VM and deletes every image it holds. Workspaces and clusters stop trusting its address. This can't be undone.", comment: "registry")
            alert.alertStyle = .warning
            alert.addButton(withTitle: NSLocalizedString("Delete", comment: ""))
            alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
            alert.beginSheetModal(for: self) { [weak self] resp in
                guard resp == .alertFirstButtonReturn, let self else { return }
                if self.registryShownFor == id { self.clearRegistryDashboard() }
                self.controller.registryAction(id, "delete")
            }
        }
    }

    private func performKubeAction(_ id: UUID, _ action: KubeRowAction) {
        switch action {
        case .start:   controller.kubeAction(id, "start")
        case .stop:    controller.kubeAction(id, "stop")
        case .restart: controller.kubeAction(id, "restart")
        case .access:  showKubeDashboard(id)
        case .delete:
            guard let cl = controller.kubeStore.cluster(id) else { return }
            let alert = NSAlert()
            alert.messageText = String(format: NSLocalizedString("Delete cluster “%@”?", comment: "k8s"), cl.name)
            alert.informativeText = NSLocalizedString("Stops every node and deletes their disks, including all Longhorn volumes. Workspaces lose the cluster from their kubeconfig. This can't be undone.", comment: "k8s")
            alert.alertStyle = .warning
            alert.addButton(withTitle: NSLocalizedString("Delete", comment: ""))
            alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
            alert.beginSheetModal(for: self) { [weak self] resp in
                guard resp == .alertFirstButtonReturn, let self else { return }
                if self.kubeShownFor == id { self.clearKubeDashboard() }
                self.controller.kubeAction(id, "delete")
            }
        }
    }

    private func clearDockerDashboard() {
        guard let id = dockerShownFor else { return }
        controller.setDockerWatch(id, on: false)
        dockerShownFor = nil
        controller.listModel.dockerSelectedID = nil
        dockerHost?.removeFromSuperview()
        dockerHost = nil
    }

    /// Sidebar tab callbacks emit model *positions* (row order); the remote
    /// API and the surface cache speak tmux *window indices*, which diverge
    /// once windows have been closed (gaps). Map exactly like the local
    /// window's `SessionPane.switchTo` does.
    private func windowIndex(for id: Profile.ID, position: Int) -> Int? {
        guard let tabs = controller.tabsModel(for: id)?.tabs,
              tabs.indices.contains(position) else { return nil }
        return tabs[position].index
    }

    /// Roster reconciliation — the fat-client twin of `SessionPane.applyTabList`'s
    /// retire pass. Drop cached surfaces whose tmux window is gone: a killed
    /// window's grouped view session drifts to a neighboring window, and the
    /// stale surface — still cached under the dead index — would show that
    /// wrong terminal forever once the index gets reused (e.g. after nightly
    /// automations close their tabs).
    private func reconcileSurfaces(for id: Profile.ID, liveWindows: Set<Int>) {
        termControllers[id]?.retire(windowsNotIn: liveWindows)
        popOutControllers[id]?.retire(windowsNotIn: liveWindows)
        // The stage was showing a now-dead window → fall back to the
        // workspace's active tab instead of leaving an empty stage.
        if shownWorkspace == id, let idx = shownWindowIndex, !liveWindows.contains(idx) {
            mountedTermView = nil          // retire already tore the view down
            shownWindowIndex = nil
            // A session's terminal: its own next surface, not the machine's
            // active tab — another session's shell, typeable, under this
            // session's header.
            if let sid = selectedSessionID, let s = controller.sessionStore.session(sid) {
                sessionPresentationKey = nil
                presentSession(s)
            } else {
                showWorkspace(id)
            }
        }
        // Same fallback for a pop-out window the retire left empty.
        if let win = popOutWindows[id], let content = win.contentView,
           content.subviews.isEmpty,
           let active = controller.tabsModel(for: id)?.activeTab?.index,
           let view = popOutControllers[id]?.view(forWindow: active) {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                view.topAnchor.constraint(equalTo: content.topAnchor),
                view.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            ])
        }
    }

    private func mountTerminal(for id: Profile.ID, window idx: Int) {
        // Beautified mode replaces the terminal with a live transcript view for
        // this workspace — but only for a tab actually running a coding agent. A
        // plain shell (or any non-agent) tab has no transcript, so it stays the
        // raw terminal even while the mode is on (the active tab's tmux label is
        // the same signal the sidebar badges agents with).
        let activeIsAgent = controller.tabsModel(for: id)?.activeTab
            .map { BromureIcons.agentKind(forLabel: $0.shownLabel) != nil } ?? false
            || sessionAgentWindows.contains("\(id.uuidString):\(idx)")
        // A session on stage is its chat, full stop — whatever the tab's
        // foreground program says yet (a new session runs a plain shell for
        // its first seconds, which used to leave the raw terminal up).
        if sessionViewMode == .beautified { mountBeautified(for: id, window: idx); return }
        // A tab picked from the Machines list is its terminal, whatever the
        // app-wide default says.
        if sessionViewMode != .terminal, viewMode == .beautified && activeIsAgent {
            mountBeautified(for: id, window: idx); return
        }
        guard let profile = controller.profile(for: id) else {
            unmountTerminal(); return
        }
        // Never attach a surface to a window the roster doesn't list: the
        // guest's `select-window` would fail and the grouped view session
        // would stay on an arbitrary window — cached under this index,
        // permanently wrong. (An empty roster means the VM is still booting;
        // window 0 is about to exist, so let that through.) A stale reference
        // — e.g. a grid cell for a since-closed window — falls back to the
        // workspace's active tab.
        if let tabs = controller.tabsModel(for: id)?.tabs, !tabs.isEmpty,
           !tabs.contains(where: { $0.index == idx }) {
            if let fallback = controller.tabsModel(for: id)?.activeTab?.index,
               fallback != idx {
                mountTerminal(for: id, window: fallback)
            }
            return
        }
        // Same workspace + window already mounted → just re-grab keyboard focus
        // (a re-click on the tab should let you type without clicking the pane).
        if shownWorkspace == id, shownWindowIndex == idx, let live = mountedTermView, live.window != nil {
            focusTerminalSoon(live)
            return
        }
        unmountTerminal()
        let ctl = termControllers[id] ?? {
            let c = TerminalSessionController(profile: profile, remoteHost: controller.host.id)
            termControllers[id] = c
            return c
        }()
        guard let view = ctl.view(forWindow: idx) else { return }
        view.translatesAutoresizingMaskIntoConstraints = false
        mount(view)
        mountedTermView = view
        shownWorkspace = id
        shownWindowIndex = idx
        // No tmux roster yet → the VM is still booting (a fresh boot or a
        // post-reset/upgrade reboot): overlay the boot dive screen so the user
        // sees progress instead of a blank pane. It clears when the roster
        // lands (onTabsApplied → hideBootCue).
        if controller.tabsModel(for: id)?.tabs.isEmpty ?? true {
            showBootCue(for: id)
        } else {
            hideBootCue()
        }
        // Selecting a terminal tab should focus it immediately — otherwise you
        // have to click into the pane before you can type.
        focusTerminalSoon(view)
    }

    /// Overlay the boot dive screen on the stage, above the (attaching)
    /// terminal surface. Idempotent per workspace.
    private func showBootCue(for id: Profile.ID) {
        // Already up for this workspace AND still attached to the stage (a
        // `mount(_:)` for the grid/dashboard would have detached it).
        if bootCueWorkspace == id, bootCueHost?.superview === stage { return }
        bootCueWorkspace = id
        let profile = controller.profile(for: id)
        bootCueModel.workspaceName = profile?.name ?? "Workspace"
        bootCueModel.accentHex = profile?.color.hexInUI ?? "#38f9d7"
        bootCueModel.failed = false
        bootCueModel.statusText = nil
        bootCueModel.progress = nil
        let host = bootCueHost ?? NSHostingView(rootView: BootAnimationView(
            model: bootCueModel, onReset: {}, onKeepWaiting: {}))
        bootCueHost = host
        host.translatesAutoresizingMaskIntoConstraints = false
        host.sizingOptions = []   // never let SwiftUI size the window
        // Added directly (not via `mount`, which clears siblings) so it sits
        // ON TOP of the mounted terminal; the next `mount(_:)` removes it.
        if host.superview !== stage {
            host.removeFromSuperview()
            Self.addBelow(policyDrawerHost, host, on: stage)   // topmost but for the drawer
            NSLayoutConstraint.activate([
                host.leadingAnchor.constraint(equalTo: stage.leadingAnchor),
                host.trailingAnchor.constraint(equalTo: stage.trailingAnchor),
                host.topAnchor.constraint(equalTo: stage.topAnchor),
                host.bottomAnchor.constraint(equalTo: stage.bottomAnchor),
            ])
        }
    }

    private func hideBootCue() {
        bootCueHost?.removeFromSuperview()
        bootCueHost = nil
        bootCueWorkspace = nil
    }

    /// Make the terminal surface first responder AFTER the current event (the
    /// SwiftUI sidebar click) finishes — a synchronous `makeFirstResponder`
    /// here loses to the sidebar's hosting view re-grabbing focus as the click
    /// completes, which is why a same-tick focus didn't stick in the rich client.
    private func focusTerminalSoon(_ view: TerminalSurfaceView) {
        DispatchQueue.main.async { [weak self, weak view] in
            guard let self, let view, view.window === self else { return }
            self.makeFirstResponder(view)
        }
    }

    private func unmountTerminal() {
        hideBootCue()
        mountedTermView?.removeFromSuperview()
        mountedTermView = nil
        shownWorkspace = nil
        shownWindowIndex = nil
        unmountBeautified()
    }

    /// Mount (or keep) the beautified transcript view for `id`, over the tunnel.
    /// Idempotent while the same workspace + tab stays shown (the live poll keeps
    /// it current); a different workspace or tab rebuilds it so the transcript
    /// matches what's on screen.
    /// `idx` is the window the chat is for — the session's own tab, never the
    /// roster's active one: that is the guest's word, a poll behind and shared
    /// with whoever else drives the machine, and reading it showed two
    /// sessions on one machine the same transcript.
    private func mountBeautified(for id: Profile.ID, window idx: Int) {
        let tabIndex: Int? = idx
        let sid = controller.sessionStore.session(profileID: id, windowIndex: idx)?.id
        // Keep the live host only for the same workspace, tab AND session; a
        // different one rebuilds so the transcript matches the tab on screen
        // instead of lagging a poll behind — or, in a window a closed
        // session left, showing that session's conversation.
        if beautifiedWorkspace == id, beautifiedTabIndex == tabIndex, beautifiedSessionID == sid,
           mountedBeautifiedHost != nil {
            shownWorkspace = id; return
        }
        unmountBeautified()
        mountedTermView?.removeFromSuperview(); mountedTermView = nil
        // A chat shown lately is still warm (kept streaming off stage):
        // reuse it — switching back is a render, not a download.
        let key = Self.warmChatKey(id, idx, sid)
        let m: BeautifiedSessionModel
        if let warm = warmChats.removeValue(forKey: key) {
            warmChatOrder.removeAll { $0 == key }
            m = warm
            m.setBackground(false)
        } else {
            m = makeRemoteChatModel(id: id, window: idx, session: sid)
            m.start()
        }
        beautifiedModel = m
        beautifiedWorkspace = id
        beautifiedTabIndex = tabIndex
        beautifiedSessionID = sid
        let host = NSHostingView(rootView: BeautifiedSessionView(model: m))
        // A long conversation's fitting height (thousands of points) must
        // never become the window's minimum.
        host.sizingOptions = []
        host.translatesAutoresizingMaskIntoConstraints = false
        mountedBeautifiedHost = host
        mount(host)
        shownWorkspace = id
        shownWindowIndex = nil
    }

    /// A chat model for one tmux window of a remote workspace, wired like
    /// the stage's own (delegations, mentions, slash commands, sign-in, the
    /// inline terminal) — not started. The stage mounts one; a room's grid
    /// builds one per session.
    func makeRemoteChatModel(id: Profile.ID, window idx: Int, session: UUID? = nil) -> BeautifiedSessionModel {
        let tabIndex: Int? = idx
        let accent = controller.profile(for: id).map { Color(hex: $0.color.hexInUI) } ?? .accentColor
        let sid = session ?? controller.sessionStore.session(profileID: id, windowIndex: idx)?.id
        let provider = RemoteTranscriptProvider(controller: controller, workspaceID: id,
                                                windowIndex: idx, sessionID: sid, accent: accent)
        let m = BeautifiedSessionModel(provider: provider)
        // Per session too: the next session in a reused window must not
        // open on the previous one's unsent draft.
        m.draftKey = "\(controller.host.id.uuidString):\(id.uuidString):\(idx)" + (sid.map { ":\($0.uuidString)" } ?? "")
        m.cachedTranscript = { [weak controller] sid in controller?.cachedTranscript(sid) }
        // Delegations this session is part of (read-only here: answering
        // for the agent is done on the server's own window), and the jump
        // to the other end's session.
        m.delegationStore = controller.delegationStore
        m.sessionStore = controller.sessionStore
        if let w = tabIndex {
            m.currentSession = { [weak controller] in
                controller?.sessionStore.session(profileID: id, windowIndex: w)
            }
        }
        m.openSession = { [weak self] sid in self?.selectSession(sid) }
        // A board task's session: its brief, and the server's Restart Session.
        m.boardTask = { [weak controller] in
            guard let c = controller, let w = tabIndex else { return nil }
            let sid = c.sessionStore.session(profileID: id, windowIndex: w)?.id
            let branch = c.listModel.entries.first { $0.id == id }?.model.tabs
                .first { $0.index == w }?.worktreeBranch
            let tasks = c.taskStore.tasks.filter { $0.profileID == id && $0.stage != .done }
            guard let t = tasks.first(where: { sid != nil && $0.sessionID == sid })
                    ?? branch.flatMap({ b in tasks.first { t in
                        b.hasPrefix("wt/") && (t.branch == b
                            || t.branchSlug.map { AutomationBoard.branchMatches(b, slug: $0) } == true) } })
            else { return nil }
            let tid = t.id
            return BoardTaskLink(title: t.title, brief: t.details,
                                 restart: t.stage == .inProgress ? { [weak c] in c?.taskCommand(tid, "resume") } : nil,
                                 lastError: t.lastError)
        }
        m.workspaceName = { [weak controller] pid in controller?.profile(for: pid)?.name ?? "" }
        m.peerMentions = { [weak controller] in
            guard let c = controller else { return [] }
            let me = tabIndex.flatMap { c.sessionStore.session(profileID: id, windowIndex: $0) }?.id
            return PeerMention.candidates(c.sessionStore.sessions, excluding: me,
                                          workspace: { c.profile(for: $0)?.name ?? "" })
        }
        m.assignNickname = { [weak controller] sid, nick in
            controller?.sessionCommand(sid, "nickname", body: ["nickname": nick])
        }
        // The "/" palette and the composer's name: the tab's agent, else the
        // workspace's main one (the label reads "bash" for agents under an
        // interpreter).
        let tab = controller.listModel.entries.first { $0.id == id }?.model.tabs
            .first { $0.index == tabIndex }
        if let w = tabIndex, let seed = sessionSeeds.removeValue(forKey: "\(id.uuidString):\(w)") {
            m.seedOpening(seed)
        }
        m.loadSlashCommands(
            agent: sessionToolHints["\(id.uuidString):\(tabIndex ?? -1)"]
                ?? tab.flatMap { BromureIcons.agentKind(forLabel: $0.shownLabel) }
                ?? controller.profile(for: id)?.tool.rawValue,
            cwd: tab?.cwd)
        // Sign-in runs on the server (a throwaway machine there does the
        // OAuth); this client opens the page and tunnels the callback — the
        // path the editor's Register button already uses — and the server
        // restarts the session's agent on the stand-in key.
        if let w = tabIndex, controller.isAgentHost || controller.agentHostWorkspaces.contains(id) {
            // A native machine (Bromure Sidecar): the agent's own
            // device-code login runs there; the card shows link and code.
            let call: MachineSignIn.Call = { [weak self] action, body in
                guard let self, let s = self.controller.sessionStore.session(profileID: id, windowIndex: w)
                else { return nil }
                return await self.controller.sessionRequest(s.id, action, body: body)
            }
            m.hostSignInMachine = controller.profile(for: id)?.name ?? controller.host.name
            m.hostSignIn = { _, events in MachineSignIn.run(call, events: events) }
            m.submitHostSignInCode = { code in Task { _ = await call("signin-code", ["code": code]) } }
            m.cancelHostSignIn = { Task { _ = await call("signin-cancel", nil) } }
            m.relaunchAfterSignIn = { Task { _ = await call("restart", nil) } }
        } else if let w = tabIndex {
            m.hostSignIn = { [weak self] _, events in
                guard let self,
                      let s = self.controller.sessionStore.session(profileID: id, windowIndex: w)
                else {
                    events(.finished(success: false, message: NSLocalizedString(
                        "This tab isn't a session — sign in from the machine's settings instead.", comment: "sign-in")))
                    return
                }
                events(.status(NSLocalizedString("Sign-in started — your browser will open shortly…", comment: "sign-in")))
                // The card hears the end: a refused start in the reply, a
                // later one (refused page, timeout, success) through /state.
                Task { @MainActor [weak self] in
                    let r = await self?.controller.sessionRequest(s.id, "signin")
                    guard let self else { return }
                    if let run = r?.json["registration"] as? String {
                        self.controller.awaitRegistration(run) { ok, message in
                            events(.finished(success: ok, message: message))
                        }
                    } else if r.map({ $0.status >= 400 }) ?? true {
                        events(.finished(success: false, message: r?.json["error"] as? String))
                    }
                }
            }
        }
        // An interactive slash command shows the tab's real terminal inline —
        // the same SSH-attached surface the terminal view mounts.
        if let profile = controller.profile(for: id), let w = tabIndex {
            m.inlineTerminal = { [weak self] in
                guard let self else { return nil }
                let ctl = self.termControllers[id] ?? {
                    let c = TerminalSessionController(profile: profile, remoteHost: self.controller.host.id)
                    self.termControllers[id] = c
                    return c
                }()
                return ctl.view(forWindow: w)
            }
            m.inlineTerminalSession = { [weak self] in
                self?.termControllers[id]?.tmuxSessionName(forWindow: w)
            }
            // /term: a scratch shell in the session's folder on the remote
            // machine, over the same SSH attach path.
            let scratchKey = "\(id.uuidString.prefix(8))w\(w)"
            m.scratchSessionName = TerminalSessionController.scratchSession(scratchKey)
            m.scratchTerminal = { [weak self, weak m] in
                guard let self else { return nil }
                let ctl = self.termControllers[id] ?? {
                    let c = TerminalSessionController(profile: profile, remoteHost: self.controller.host.id)
                    self.termControllers[id] = c
                    return c
                }()
                let cwd = self.controller.sessionStore.session(profileID: id, windowIndex: w)?.cwd ?? "~"
                return ctl.scratchView(key: scratchKey, cwd: cwd) { [weak m] in m?.scratchTerminalEnded() }
            }
        }
        return m
    }

    // MARK: Preloading conversations

    private var preloading = false
    private var preloaded: [UUID: ChatPreload.Done] = [:]

    /// A snapshot came in: fetch the next conversation that's worth having ready,
    /// one at a time. Quiet on a slow link, where it would compete with what the
    /// user is doing.
    private func preloadNextChat() {
        guard !preloading, controller.connected, !controller.linkSlow else { return }
        // The chat on screen first: no preload while it reads or catches up,
        // nor on a link too thin for one not to be in its way.
        guard !controller.bulkPriority.foregroundBusy,
              beautifiedModel.map({ !$0.loading && !$0.catchingUp }) ?? true,
              BulkLanePriority.preloadAffordable(bytesPerSecond: controller.linkStats.snapshot().bytesPerSecond)
        else { return }
        let warm = Set(warmChats.values.compactMap { $0.currentSession?()?.id })
        let running = Set(controller.listModel.profileRows.filter { $0.state == .running }.map(\.id))
        let list = controller.sessionStore.sessions.filter { running.contains($0.profileID) }
        guard let s = ChatPreload.next(list, done: preloaded, skipping: warm.union(selectedSessionID.map { [$0] } ?? []),
                                       activity: SessionHome.lastActivity(_:)),
              let w = s.windowIndex else { return }
        preloading = true
        let provider = RemoteTranscriptProvider(controller: controller, workspaceID: s.profileID, windowIndex: w,
                                                sessionID: s.id, accent: .accentColor, background: true)
        let activity = SessionHome.lastActivity(s)
        Task { [weak self] in
            await BeautifiedSessionModel.preloadHistory(provider: provider, agent: s.tool.rawValue, profileID: s.profileID)
            guard let self else { return }
            // Tried is done, whatever came of it: a machine that can't be read
            // isn't asked again until the session does something.
            self.preloaded[s.id] = ChatPreload.Done(activity: activity, at: Date())
            self.preloading = false
        }
    }

    /// Chats recently on stage, kept streaming in the background (see
    /// `BeautifiedSessionModel.setBackground`), most recent last.
    private var warmChats: [String: BeautifiedSessionModel] = [:]
    private var warmChatOrder: [String] = []
    private static let warmChatLimit = 4
    /// A warm chat is a session's, in a window: the window alone was the
    /// previous session's chat for the next one to open there.
    static func warmChatKey(_ workspace: Profile.ID, _ window: Int, _ session: UUID?) -> String {
        "\(workspace.uuidString):\(window)" + (session.map { ":\($0.uuidString)" } ?? "")
    }

    private func unmountBeautified() {
        if let m = beautifiedModel, let id = beautifiedWorkspace, let idx = beautifiedTabIndex {
            let key = Self.warmChatKey(id, idx, beautifiedSessionID)
            m.setBackground(true)
            warmChats[key] = m
            warmChatOrder.removeAll { $0 == key }
            warmChatOrder.append(key)
            while warmChatOrder.count > Self.warmChatLimit {
                warmChats.removeValue(forKey: warmChatOrder.removeFirst())?.stop()
            }
        } else {
            beautifiedModel?.stop()
        }
        beautifiedModel = nil
        beautifiedWorkspace = nil
        beautifiedTabIndex = nil
        beautifiedSessionID = nil
        mountedBeautifiedHost?.removeFromSuperview()
        mountedBeautifiedHost = nil
    }

    /// Toolbar toggle: flip the shown workspace between the terminal mirror and
    /// the beautified transcript view. Live; the choice is remembered app-
    /// globally as the default for subsequent workspaces (same key as local).
    func toggleBeautified(_ id: Profile.ID) {
        viewMode = viewMode == .beautified ? .terminal : .beautified
        // Asked for by hand: a tab held to its terminal follows the toggle.
        if sessionViewMode == .terminal { sessionViewMode = nil }
        UserDefaults.standard.set(viewMode == .beautified, forKey: "ui.beautifiedTranscript")
        controller.listModel.beautifiedActive = viewMode == .beautified
        showWorkspace(id)
    }

    private func mount(_ view: NSView) {
        if view !== inboxHost { clearInbox() }
        Self.mount(view, on: stage, keeping: policyDrawerHost)
    }

    /// Make `view` the stage's one occupant. Every other subview goes but the
    /// Sandbox drawer, which floats over every occupant: removed with them,
    /// the shield toggled a view no longer in the window.
    static func mount(_ view: NSView, on stage: NSView, keeping drawer: NSView?) {
        for sub in stage.subviews where sub !== view && sub !== drawer { sub.removeFromSuperview() }
        if view.superview !== stage {
            view.removeFromSuperview()
            addBelow(drawer, view, on: stage)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: stage.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: stage.trailingAnchor),
                view.topAnchor.constraint(equalTo: stage.topAnchor),
                view.bottomAnchor.constraint(equalTo: stage.bottomAnchor),
            ])
        }
    }

    /// A cloud environment that starts or sleeps, with what it last showed
    /// still there: a banner over it, not a screen in its place.
    private var cloudOverContent: Bool {
        guard controller.hasSnapshot, case .cloud(let s) = controller.linkPresentation else { return false }
        if case .answer(let a) = s { return a.isStarting }
        return s == .asleep
    }

    /// What the cloud server refused (a VM past the limit), said once.
    private func presentCloudNotice() {
        guard let n = controller.cloud?.link.notice, !n.isStarting, attachedSheet == nil else { return }
        controller.clearCloudNotice()
        let a = NSAlert()
        a.messageText = n.text.title
        a.informativeText = n.text.detail
        a.addButton(withTitle: NSLocalizedString("OK", comment: "button"))
        if n.manageURL != nil { a.addButton(withTitle: NSLocalizedString("Manage Plan…", comment: "cloud")) }
        a.beginSheetModal(for: self) { r in
            if r == .alertSecondButtonReturn, let u = n.manageURL { NSWorkspace.shared.open(u) }
        }
    }

    /// When the selected workspace's active tab changes on the remote, follow it.
    private func refreshStageIfNeeded() {
        // Toggle the "not connected" overlay on/off (independent of revision so
        // it clears as soon as the first poll succeeds and re-shows on drop).
        // A link that was up and dropped for a transport reason keeps the last
        // content on screen under a "Reconnecting…" banner; the first-time /
        // key-authorization screen is for a first connect or a key rejection.
        // Room focus moved to another machine: its browser isn't this one.
        if controller.listModel.selectedRoomID != nil, let shown = shownBrowser,
           shown != browserWorkspaceForRoom {
            hideShownBrowser()
        }
        let presentation = controller.linkPresentation
        let reconnecting = presentation == .reconnecting
        let contentShown = presentation == .live || reconnecting || cloudOverContent
        statusHost?.isHidden = contentShown
        for v in stage.subviews where v !== policyDrawerHost { v.isHidden = !contentShown }
        // The drawer: shown only while open (and the content is).
        policyDrawerHost?.isHidden = !(contentShown && controller.listModel.policyDrawerOpen)
        // The banner (down) or the slow-link pill. Non-blocking either way:
        // focus stays where the user left it — a terminal has its own
        // reconnect, and a blip shouldn't cost them a click back in.
        let showOverlay = reconnecting || (presentation == .live && controller.linkSlow) || cloudOverContent
            || (presentation == .live && controller.cloud?.link.notice?.isStarting == true)
        presentCloudNotice()
        if reconnectHost.isHidden == showOverlay {
            reconnectHost.isHidden = !showOverlay
        }
        leaveGoneWorkspaces()
        guard controller.revision != lastRevision else { return }
        lastRevision = controller.revision
        // Test hook: auto-select a named workspace once it's running.
        if !didAutoSelect, let name = autoSelectName,
           let row = controller.listModel.profileRows.first(where: { $0.name == name && $0.state == .running }) {
            didAutoSelect = true
            FatClientLog.log("auto-selecting running workspace \(name)")
            showWorkspace(row.id)
            if let actions = autoActions {
                let id = row.id
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                    guard let self else { return }
                    for action in actions.split(separator: ",") {
                        FatClientLog.log("auto-action: \(action)")
                        switch action {
                        case "settings": self.openWorkspaceSettings(id)
                        case "popout":   self.popOutWorkspace(id)
                        case "files":    self.setFilePaneOpen(true)
                        default: break
                        }
                    }
                }
            }
        }
        // A machine on stage follows its active tab (the mirror is 1:1). A
        // session's chat or a room is pinned to its own windows: following
        // the machine's active tab there swapped the chat under the user's
        // typing whenever anything else moved that tab, and — with the stage
        // just cleared — mounted the raw terminal of whatever was active.
        if selectedSessionID == nil, roomController == nil,
           let id = shownWorkspace, shownWindowIndex == nil {
            let idx = controller.tabsModel(for: id)?.activeTab?.index ?? 0
            mountTerminal(for: id, window: idx)
        }
        // Follow run-state transitions on the shown stage: an off VM's
        // dashboard becomes a terminal when it comes up (e.g. after Start),
        // and a stopped VM's terminal becomes the dashboard.
        if let d = shownDashboard, controller.runState(for: d.id) != d.state {
            showWorkspace(d.id)
        } else if let id = shownWorkspace {
            switch controller.runState(for: id) {
            case .off, .suspended: showWorkspace(id)
            default: break
            }
        }
        // Pop-outs have no dashboard fallback — close them when their
        // workspace stops (their attach pump would idle on a dead VM).
        for id in Array(popOutWindows.keys) {
            switch controller.runState(for: id) {
            case .off, .suspended: popOutWindows[id]?.close()
            default: break
            }
        }
        // Debug: dump the rendered window to a PNG (works offscreen, so the
        // two-instance test can verify 1:1 even when the display is asleep).
        if let path = ProcessInfo.processInfo.environment["BROMURE_FATCLIENT_SHOT"] {
            writeSnapshot(to: path)
        }
    }

    /// Render the window's content view (sidebar + stage) to a PNG offscreen.
    func writeSnapshot(to path: String) {
        guard let content = contentView else { return }
        content.layoutSubtreeIfNeeded()
        let bounds = content.bounds
        guard bounds.width > 1, bounds.height > 1,
              let rep = content.bitmapImageRepForCachingDisplay(in: bounds) else { return }
        content.cacheDisplay(in: bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else { return }
        try? data.write(to: URL(fileURLWithPath: path))
    }
}
#endif

// MARK: - Push subscription stream

/// Subscribes to the server's push channel (GET /state/subscribe) and hands each
/// framed snapshot to its controller, so the mirror updates on change instead of
/// polling. Wire frame matches the server: [len:u32be][flag:u8][payload], flag
/// 1 = zlib-compressed, len covers flag+payload. Runs a reconnect loop with
/// backoff; if the server has no push endpoint (openStream fails / non-200) it
/// just retries slowly while the controller keeps fast-polling as the fallback.
final class StateStream: @unchecked Sendable {
    private let host: RemoteHost
    weak var controller: RemoteHostController?
    private let lock = NSLock()
    private var stopped = false
    private var running = false
    private var currentFD: Int32 = -1

    init(host: RemoteHost) { self.host = host }

    func start() {
        lock.lock()
        if running || stopped { lock.unlock(); return }
        running = true
        lock.unlock()
        let host = self.host
        let t = Thread { [weak self] in self?.loop(host: host) }
        t.stackSize = 1 << 20
        t.start()
    }

    func stop() {
        lock.lock(); stopped = true; let fd = currentFD; currentFD = -1; lock.unlock()
        if fd >= 0 { Darwin.shutdown(fd, SHUT_RDWR); Darwin.close(fd) }   // wake a blocked read
    }

    private var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

    private func loop(host: RemoteHost) {
        var backoff: TimeInterval = 1
        while !isStopped {
            // Pool per connection attempt: this raw Thread has no runloop, so
            // nothing else ever drains autoreleased temporaries (openStream's
            // JSON encode, error paths) — without this they pin for the
            // thread's lifetime.
            let connected = autoreleasepool { runOnce(host: host) }
            if isStopped { break }
            backoff = connected ? 1 : min(backoff * 2, 30)
            Thread.sleep(forTimeInterval: backoff)
        }
        deliverActive(false)
        lock.lock(); running = false; lock.unlock()
    }

    /// One subscribe session. Returns true once it connected (streamed the
    /// header), false if the open failed (an older server with no push endpoint).
    private func runOnce(host: RemoteHost) -> Bool {
        // A long-lived read stream, like a terminal: interactive lane so it rides
        // a stream-appropriate connection (dedicated on macOS; the term lane on
        // iOS) instead of the short-request control path.
        let client = RemoteTransport.client(for: host, interactive: true)
        let fd: Int32
        // Sections that changed, merged here; a server that doesn't know the
        // header sends the whole state, which reads the same.
        do { fd = try client.openStream("GET", "/state/subscribe", body: [:], headers: ["X-Bromure-State-Delta": "1", "X-Bromure-Sync": "2"]) }
        catch { return false }
        lock.lock(); currentFD = fd; lock.unlock()
        // The server re-pushes at least every 15 s even when nothing changed,
        // so a push stream silent for 45 s is a dead path (a half-open
        // connection would otherwise hold this read forever while the mirror
        // sits on its slow 5 s heartbeat poll). Drop it and resubscribe.
        var idle = timeval(tv_sec: 45, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &idle, socklen_t(MemoryLayout<timeval>.size))
        // Close via currentFD so stop() and this defer never double-close (stop()
        // clears it after closing; then this defer sees -1 and skips).
        defer {
            lock.lock(); let f = currentFD; currentFD = -1; lock.unlock()
            if f >= 0 { Darwin.shutdown(f, SHUT_RDWR); Darwin.close(f) }
        }
        // A successful HTTP handshake alone does not guarantee a usable
        // mirror. Keep the poll fallback until the first valid snapshot.
        var active = false
        defer { if active { deliverActive(false) } }

        var buf = [UInt8](); buf.reserveCapacity(1 << 17)
        var rbuf = [UInt8](repeating: 0, count: 1 << 16)
        // The state as of the last frame: deltas apply to it, in order.
        var state: [String: Any]?
        while !isStopped {
            let n = rbuf.withUnsafeMutableBufferPointer { Darwin.read(fd, $0.baseAddress!, $0.count) }
            if n <= 0 { break }
            buf.append(contentsOf: rbuf[0..<n])
            // Pool per read batch: decompressed(using:) and JSONSerialization
            // autorelease every frame's body + parsed graph, and this raw
            // Thread never drains its implicit pool — a busy mirror (every
            // terminal refresh pushes a frame) pinned tens of GB over hours.
            var bogus = false
            autoreleasepool {
                // A whole frame replaces what came before it, so only the last
                // whole one and the deltas after it are read; each delta merges
                // into the state, in order.
                let frames = SnapshotFrames.takeAll(from: &buf)
                bogus = frames.bogus
                var changed = false
                for frame in SnapshotFrames.fromLastWhole(frames.frames) {
                    var data = frame.payload
                    if frame.compressed {
                        guard let inflated = try? (data as NSData).decompressed(using: .zlib) else { bogus = true; break }
                        data = inflated as Data
                    }
                    guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { bogus = true; break }
                    if frame.delta {
                        // A delta with nothing to apply to: the stream is out of step.
                        guard let base = state else { bogus = true; break }
                        if obj["v"] != nil {
                            guard let updated = StatePatch.apply(obj, to: base) else { bogus = true; break }
                            state = updated
                        } else {
                            guard obj["set"] is [String: Any], obj["unset"] is [String] else { bogus = true; break }
                            state = SnapshotFrames.merge(base, delta: obj)
                        }
                    } else {
                        state = obj
                    }
                    changed = true
                }
                if !bogus, changed, let state {
                    if !active { active = true; deliverActive(true) }
                    deliverSnapshot(state)
                }
            }
            if bogus { return true }
        }
        return true
    }

    /// Newest wins: a main thread behind on snapshots catches up to the latest
    /// instead of applying every state it missed, which kept it behind for good.
    private var pendingSnapshot: [String: Any]?
    private func deliverSnapshot(_ snap: [String: Any]) {
        lock.lock()
        let scheduled = pendingSnapshot != nil
        pendingSnapshot = snap
        lock.unlock()
        guard !scheduled else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let latest = self.pendingSnapshot
            self.pendingSnapshot = nil
            self.lock.unlock()
            guard let latest else { return }
            MainActor.assumeIsolated { self.controller?.applyPushedSnapshot(latest) }
        }
    }
    private func deliverActive(_ active: Bool) {
        DispatchQueue.main.async { [weak self] in
            // Stopped by the controller: no drop to make up for.
            guard let self, active || !self.isStopped else { return }
            MainActor.assumeIsolated { self.controller?.setPushActive(active) }
        }
    }
}

// MARK: - OAuth callback tunnel (remote subscription registration)

/// Listens on `127.0.0.1:<port>` HERE and splices each connection to the same
/// loopback port inside the remote's throwaway registration VM, over the fat
/// client's existing `forward <ip> <port>` SSH verb.
///
/// Why the same port on both ends: the provider redirects the browser to the
/// `redirect_uri` the guest CLI advertised (`http://localhost:<port>/…`), so
/// the local listener has to answer on exactly that port for the callback to
/// land at all.
final class RegistrationCallbackTunnel: @unchecked Sendable {
    let vmIP: String
    let port: Int
    private let host: RemoteHost
    private var listenFD: Int32 = -1
    private let stopped = NSLock()
    private var isStopped = false

    init(host: RemoteHost, vmIP: String, port: Int) {
        self.host = host
        self.vmIP = vmIP
        self.port = port
    }

    func start() {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")   // never off-box
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 4) == 0 else {
            FatClientLog.log("registration-callback: bind/listen 127.0.0.1:\(port) failed errno=\(errno)")
            Darwin.close(fd)
            return
        }
        listenFD = fd
        FatClientLog.log("registration-callback: listening on 127.0.0.1:\(port)")
        Thread.detachNewThread { [weak self] in self?.acceptLoop(fd) }
    }

    private func acceptLoop(_ fd: Int32) {
        while true {
            let client = accept(fd, nil, nil)
            if client < 0 { return }                 // listener closed by stop()
            stopped.lock(); let done = isStopped; stopped.unlock()
            if done { Darwin.close(client); return }
            // One SSH channel per browser connection, like forwardDial's other
            // users. The guest side is the loopback relay, which splices to
            // 127.0.0.1:<port> inside the VM.
            guard let remote = RemoteTransport.forwardDial(host: host, ip: vmIP, port: port) else {
                FatClientLog.log("registration-callback: forwardDial to \(vmIP):\(port) failed")
                Darwin.close(client)
                continue
            }
            Thread.detachNewThread { FatForward.splice(client, remote) }
        }
    }

    func stop() {
        stopped.lock(); isStopped = true; stopped.unlock()
        if listenFD >= 0 {
            Darwin.close(listenFD)   // breaks accept()
            listenFD = -1
            FatClientLog.log("registration-callback: stopped")
        }
    }
}

// MARK: - Peers on the remote host, for the local delegation engine

/// The mirrored remote host as a place agents here can reach: its sessions
/// are peers, the record of a request lives there, and this client acts
/// on the parent's side through the same tunnel the mirror uses.
extension RemoteHostController: RemoteDelegationLink {
    var hostName: String { host.name }
    /// The host's bucket in the Security window (its events' `machine`) and
    /// its filter's key: its id, never a display string -- a name made
    /// unique among the saved hosts could still equal another host's (or a
    /// peer's, which isn't saved), and one host's rows overwrote the other's
    /// (Finding: "Security timeline host keys can still collide across
    /// distinct hosts"). What the window shows is
    /// `SecurityTimeline.machineLabel(_:)`.
    var securityMirrorKey: String { host.id.uuidString }

#if os(macOS)
    /// The host's security timeline for the last `hours` (0 = all it holds),
    /// replacing its bucket: the snapshot's mirror is only its most recent
    /// rows, so counts made from it fell short of the server's own. A host
    /// without the route (older) keeps the mirror.
    func fetchSecurityHistory(hours: Int) {
        // Asked for: fetched if the host falls back to mirroring.
        securityHistoryRequested = true
        // A delta host's rows are all here already (it sends what it holds).
        guard !securityDeltaHost else {
            securityHistoryHours = max(0, hours)
            return
        }
        securityHistoryOwed = false
        let host = self.host
        let key = securityMirrorKey
        // Each fetch stamped with its range (see `acceptsHistory`).
        securityHistoryGeneration &+= 1
        let generation = securityHistoryGeneration
        let range = max(0, hours)
        securityHistoryHours = range
        securityHistoryInFlight += 1
        // Not the poll queue: a slow fetch must not hold the state polls.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let resp = try? RemoteTransport.client(for: host).request(
                "GET", "/security-timeline?hours=\(range)", recvTimeoutSeconds: 30)
            let rows = resp.flatMap { $0.status == 200 ? $0.json["rows"] as? [[String: Any]] : nil }
            let epoch = resp?.json["epoch"] as? String
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.securityHistoryInFlight = max(0, self.securityHistoryInFlight - 1)
                    guard let rows else {
                        // Failed: a later snapshot tries again, backing off.
                        self.securityHistoryFailures += 1
                        self.securityHistoryRetryAt = Date().addingTimeInterval(
                            Self.historyRetryDelay(failures: self.securityHistoryFailures))
                        return
                    }
                    self.securityHistoryFailures = 0
                    self.securityHistoryRetryAt = nil
                    // The host went to deltas meanwhile: they replace it.
                    guard !self.securityDeltaHost else { return }
                    guard Self.acceptsHistory(generation: generation, hours: range,
                                              requestedHours: self.securityHistoryHours,
                                              applied: self.securityHistoryApplied) else { return }
                    self.securityHistoryApplied = generation
                    SecurityTimeline.shared.noteMachine(key, host: host)   // named before the first snapshot too
                    // From the run it came from: if the host restarted since,
                    // the next snapshot finds it stale and fetches again.
                    SecurityTimeline.shared.applyHistory(rows, host: key, epoch: epoch)
                }
            }
        }
    }

    /// Fetch the host's timeline rows this copy hasn't got (all it holds at
    /// first, or after the host restarted). One at a time; a failed one is
    /// tried again by a later snapshot, backing off.
    func fetchSecurityDelta() {
        let host = self.host
        let key = securityMirrorKey
        let q = SecurityTimeline.shared.deltaQuery(host: key)
        var path = "/security-timeline?after=\(q.after.map(String.init) ?? "")"
        if let epoch = q.epoch?.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) { path += "&epoch=\(epoch)" }
        securityHistoryInFlight += 1
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let resp = try? RemoteTransport.client(for: host).request("GET", path, recvTimeoutSeconds: 30)
            let body = resp.flatMap { $0.status == 200 && $0.json["rows"] != nil ? $0.json : nil }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.securityHistoryInFlight = max(0, self.securityHistoryInFlight - 1)
                    guard let body else {
                        self.securityHistoryFailures += 1
                        self.securityHistoryRetryAt = Date().addingTimeInterval(
                            Self.historyRetryDelay(failures: self.securityHistoryFailures))
                        return
                    }
                    self.securityHistoryFailures = 0
                    self.securityHistoryRetryAt = nil
                    // The host went back to mirroring meanwhile.
                    guard self.securityDeltaHost else { return }
                    SecurityTimeline.shared.applyDelta(body, host: key, base: q.base)
                }
            }
        }
    }

    /// Whether a snapshot fetches the host's history: the window asked for it
    /// once, and what's held is from another run of the host, or the last
    /// request never landed -- unless one is under way, or a failed one's
    /// back-off hasn't passed.
    nonisolated static func shouldFetchHistory(requested: Bool, outstanding: Bool, stale: Bool, inFlight: Bool,
                                               now: Date, retryAt: Date?) -> Bool {
        guard requested, !inFlight else { return false }
        if let retryAt, now < retryAt { return false }
        return stale || outstanding
    }

    /// After `failures` failed fetches in a row: 10 s, doubling, at most 2 min.
    nonisolated static func historyRetryDelay(failures: Int) -> TimeInterval {
        min(120, 10 * pow(2, Double(max(0, failures - 1))))
    }
    /// Whether a history reply lands: it covers the range asked for last (a
    /// slower 24 h reply after the window went to 7 days would cut the
    /// history back), and it's newer than the reply applied last (an older
    /// one never replaces fresher rows). Not "only the newest request's":
    /// a repeat for the same range that failed discarded the earlier one's
    /// good reply, leaving only the live mirror (Finding: "Failed repeat
    /// history fetch discards an earlier successful reply").
    nonisolated static func acceptsHistory(generation: Int, hours: Int, requestedHours: Int, applied: Int) -> Bool {
        guard generation > applied else { return false }
        if hours == 0 { return true }                      // all it holds covers any range
        return requestedHours != 0 && hours >= requestedHours
    }
#endif
    var remoteSessions: AgentSessionStore { sessionStore }
    var remoteDelegations: DelegationStore { delegationStore }
    func remoteWorkspaceName(_ id: UUID) -> String { profile(for: id)?.name ?? "" }

    private func delegationCall(_ method: String, _ path: String, body: [String: Any]? = nil,
                                timeout: Int = 90) async throws -> [String: Any] {
        let host = self.host
        let resp = try await Task.detached(priority: .userInitiated) {
            try RemoteTransport.bulkClient(for: host).request(method, path, body: body, recvTimeoutSeconds: timeout)
        }.value
        if let err = resp.json["error"] as? String { throw RemoteLinkError(err) }
        guard resp.status == 200 else { throw RemoteLinkError("HTTP \(resp.status) from \(host.name)") }
        return resp.json
    }

    func remoteRequest(parentSessionID: UUID, parentLabel: String, parentHost: String,
                       to: String, text: String) async throws -> UUID {
        let r = try await delegationCall("POST", "/delegations/request", body: [
            "to": to, "text": text, "parent_session": parentSessionID.uuidString,
            "parent_label": parentLabel, "parent_host": parentHost,
        ])
        guard let s = r["id"] as? String, let id = UUID(uuidString: s) else { throw RemoteLinkError("no request id") }
        return id
    }

    func remoteUpload(delegation: UUID, name: String, data: Data, append: Bool, extract: Bool) async throws {
        _ = try await delegationCall("POST", "/delegations/\(ControlClient.encodeSegment(delegation.uuidString))/files", body: [
            "name": name, "data": data.base64EncodedString(), "append": append, "extract": extract,
        ], timeout: 180)
    }

    @discardableResult
    func remoteCommand(delegation: UUID, action: String, body: [String: Any]) async throws -> [String: Any] {
        let r = try await delegationCall("POST", "/delegations/\(ControlClient.encodeSegment(delegation.uuidString))/\(action)",
                                         body: body, timeout: 180)
        pollOnce()
        return r
    }

    func remoteDownload(delegation: UUID, path: String, offset: Int64, length: Int) async throws
        -> (data: Data, size: Int64, eof: Bool) {
        let q = "path=\(ControlClient.encodeSegment(path))&offset=\(offset)&length=\(length)"
        let r = try await delegationCall("GET", "/delegations/\(ControlClient.encodeSegment(delegation.uuidString))/file?\(q)", timeout: 180)
        guard let b64 = r["data"] as? String, let data = Data(base64Encoded: b64) else { throw RemoteLinkError("no data") }
        let size = (r["size"] as? Int64) ?? Int64((r["size"] as? Int) ?? 0)
        return (data, size, (r["eof"] as? Bool) ?? data.isEmpty)
    }
}

#if os(macOS)
/// The title bar's "Sending…" cue: an upload arrow that pulses while what
/// the user sent (an action, a prompt, a new session) is still on its way —
/// shown only past a beat, so a quick link never flickers it.
struct OutgoingIndicator: View {
    let controller: RemoteHostController
    @State private var shown = false

    static let delay: TimeInterval = 0.4

    /// Whether the cue shows: something still on its way for a beat.
    static func shows(oldest: Date?, now: Date = Date()) -> Bool {
        guard let oldest else { return false }
        return now.timeIntervalSince(oldest) >= delay
    }

    var body: some View {
        let count = controller.outgoing.count
        HStack(spacing: 4) {
            if shown, count > 0 {
                Image(systemName: "arrow.up.circle")
                    .symbolEffect(.pulse, options: .repeating)
                    .foregroundStyle(.secondary)
                Text(count > 1
                     ? String(format: NSLocalizedString("Sending %d…", comment: "fat client title bar: requests on their way"), count)
                     : NSLocalizedString("Sending…", comment: "fat client title bar: a request on its way"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .padding(.horizontal, 8)
        .frame(maxHeight: .infinity)
        .transition(.opacity)
        .animation(.easeInOut(duration: 0.2), value: shown && count > 0)
        .help(NSLocalizedString("Still sending to the host — the link is slow", comment: "fat client title bar"))
        .task(id: controller.outgoing.values.min()) {
            // Only once the oldest still-pending send has waited a beat.
            guard let oldest = controller.outgoing.values.min() else { shown = false; return }
            let wait = Self.delay - Date().timeIntervalSince(oldest)
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
            if !Task.isCancelled { shown = Self.shows(oldest: controller.outgoing.values.min()) }
        }
    }
}
#endif

/// Runs the operations given for one key one after the other, in the order
/// they were asked for; different keys don't wait on each other.
@MainActor
final class InOrder<Key: Hashable, Value> {
    private var tails: [Key: Task<Value, Never>] = [:]

    func run(_ key: Key, _ operation: @escaping @MainActor () async -> Value) async -> Value {
        let previous = tails[key]
        let task = Task { @MainActor in
            _ = await previous?.value
            return await operation()
        }
        tails[key] = task
        let value = await task.value
        if tails[key] == task { tails[key] = nil }
        return value
    }

    var idle: Bool { tails.isEmpty }
}


/// Decoding the same records out of every snapshot is most of what applying one
/// costs on the main thread: a record whose raw form hasn't changed since the
/// last snapshot keeps its decoded value. What's applied is exactly what a fresh
/// decode would give.
///
/// Even comparing the raw forms added up: with a couple of thousand archived
/// sessions it was over half of what a change on a busy host cost. A record a
/// delta didn't touch is the very same object as in the last snapshot
/// (`StatePatch.apply`), which is told at a glance; only the others are compared.
final class SnapshotDecodeMemo<T: Decodable> {
    /// A class: the lists of thousands are rebuilt at every change, and the
    /// values are big structs to copy.
    private final class Known {
        let raw: NSDictionary
        let value: T
        init(raw: NSDictionary, value: T) { self.raw = raw; self.value = value }
    }
    private var known: [Known] = []
    /// Where a record is in `known`: by the object itself (which `known`
    /// keeps alive, so its address is nobody else's), and by its id.
    private var byObject: [ObjectIdentifier: Int] = [:]
    private var byID: [String: Int] = [:]
    /// Records compared in full, not told by identity (tests).
    private(set) var compared = 0
    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    func decode(_ list: [Any]) -> [T] {
        var next: [Known] = []
        next.reserveCapacity(list.count)
        var objects: [ObjectIdentifier: Int] = [:]
        objects.reserveCapacity(list.count)
        var ids: [String: Int] = [:]
        ids.reserveCapacity(list.count)
        // The usual case: the same records in the same places.
        for (i, item) in list.enumerated() {
            guard let raw = item as AnyObject as? NSDictionary else { continue }
            let object = ObjectIdentifier(raw)
            let id = raw["id"] as? String
            var hit: Known?
            if i < known.count, known[i].raw === raw {
                hit = known[i]
            } else if let k = byObject[object] {
                hit = known[k]
            } else if let id, let k = byID[id] {
                compared += 1
                if known[k].raw.isEqual(raw) { hit = Known(raw: raw, value: known[k].value) }
            }
            if hit == nil {
                guard let data = try? JSONSerialization.data(withJSONObject: raw),
                      let value = try? decoder.decode(T.self, from: data) else { continue }
                hit = Known(raw: raw, value: value)
            }
            guard let kept = hit else { continue }
            objects[object] = next.count
            if let id { ids[id] = next.count }
            next.append(kept)
        }
        known = next
        byObject = objects
        byID = ids
        return next.map(\.value)
    }
}


/// Which conversation to have ready next, before the user asks for it.
enum ChatPreload {
    struct Done: Equatable { var activity: Date; var at: Date }
    /// The sessions a user is likely to switch to: the most recently active.
    static let candidates = 8
    /// However busy a session is, it's fetched at most this often: a working
    /// agent would otherwise be read back to back, for a chat nobody has open.
    static let minimumInterval: TimeInterval = 20

    @MainActor
    static func next(_ sessions: [AgentSession], done: [UUID: Done], skipping: Set<UUID>,
                     activity: (AgentSession) -> Date, now: Date = Date()) -> AgentSession? {
        let live = sessions.filter { $0.windowIndex != nil && !$0.hasEnded && !$0.isDeleted && !$0.isArchived }
            .sorted { activity($0) > activity($1) }
            .prefix(candidates)
        return live.first { s in
            guard !skipping.contains(s.id) else { return false }
            guard let d = done[s.id] else { return true }
            return activity(s) > d.activity && now.timeIntervalSince(d.at) >= minimumInterval
        }
    }
}


/// Tabs closed here that the server hasn't confirmed gone yet.
enum TabDrops {
    /// How long a closed tab's index stays hidden while the server still lists it.
    /// Long enough for a stale snapshot to pass. It can't be until the server
    /// confirms: tmux reuses the lowest free index, so a new tab can take the
    /// number before any snapshot without it is applied (only the newest of a
    /// batch is), and it would stay hidden for as long as it exists.
    static let patience: TimeInterval = 8

    /// What of `pending` to keep hiding, given the indices the server lists.
    static func stillPending(_ pending: [Int: Date], listed: Set<Int>, now: Date = Date()) -> [Int: Date] {
        pending.filter { index, at in listed.contains(index) && now.timeIntervalSince(at) < patience }
    }
}

/// Memory saver on the server: a view showing these workspaces says so to
/// its controller while it is on screen and the app in front — sent on the
/// controller's next `/state` poll (`RemoteHostController.viewingHeader`).
struct ShowsWorkspaces: ViewModifier {
    let controller: RemoteHostController
    let ids: Set<Profile.ID>
    @Environment(\.scenePhase) private var scenePhase
    @State private var held: Set<Profile.ID> = []

    func body(content: Content) -> some View {
        content
            .onAppear { hold(scenePhase == .active ? ids : []) }
            .onChange(of: ids) { _, new in hold(scenePhase == .active ? new : []) }
            .onChange(of: scenePhase) { _, phase in hold(phase == .active ? ids : []) }
            .onDisappear { hold([]) }
    }

    private func hold(_ new: Set<Profile.ID>) {
        for id in new.subtracting(held) { controller.beginShowing(id) }
        for id in held.subtracting(new) { controller.endShowing(id) }
        held = new
    }
}

extension View {
    func showsWorkspaces(_ ids: Set<Profile.ID>, on controller: RemoteHostController) -> some View {
        modifier(ShowsWorkspaces(controller: controller, ids: ids))
    }
}
