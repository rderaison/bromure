import Foundation
import SandboxEngine

/// HTTP server exposing a JSON API for orchestrating Bromure Agentic Coding
/// from outside the process. Intended use cases:
///   - Tests/ac-e2e.mjs (the main client today)
///   - `bromure-ac mcp` (the MCP subcommand wraps this same surface)
///
/// Endpoints (v1):
///   GET    /health                — `{ "status": "ok", "service": "bromure-ac-automation" }`
///   GET    /profiles              — `{ "profiles": [{ id, name, color, tool, authMode }, …] }`
///   GET    /sessions              — `{ "sessions": [{ profileId, profileName, windowId, visible }, …] }`
///   POST   /sessions              — body: `{ "profile": "<name-or-uuid>" }`; returns the
///                                   `AutomationSessionInfo` for the new session
///   GET    /sessions/{id}         — single-session info (id is the profile UUID)
///   DELETE /sessions/{id}         — close any open session for that profile
///   GET    /app/state             — full app-state snapshot
///   POST   /sessions/{id}/exec    — run a shell command inside the guest
///   GET    /vms                   — list running VMs
///   POST   /vms                   — create + boot a VM (profile ref or inline spec)
///   DELETE /vms/{id}              — stop a VM (body: `{ "action": "shutdown"|"suspend" }`)
///   POST   /vms/{id}/attach       — open a window onto a running VM
///   POST   /vms/{id}/exec         — run a shell command inside the guest
///
/// The TCP listener binds 127.0.0.1 and gates exec / app-state / vm endpoints
/// behind BROMURE_DEBUG_CLAUDE. The owner-only Unix control socket
/// (`control.sock`, mode 0600) used by the `bromure-ac` CLI is trusted: the
/// socket file's permissions are the access gate, so no env var is required.
final class ACAutomationServer {
    private var serverSocket: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    /// Accepts run here, NOT on `.main`: every stateful route body blocks on
    /// `DispatchQueue.main.sync`, so keeping the accept loop on main let a burst
    /// of in-flight requests starve new accepts (connections queued in the
    /// backlog while main churned). A dedicated queue accepts promptly and each
    /// request still fans out to a global-queue worker.
    private let acceptQueue = DispatchQueue(label: "io.bromure.ac.accept")
    // Push subscribers and /state share ONE snapshot build. Each build hops to
    // the main thread (onListWorkspaces/VMs/… via main.sync); N subscribers each
    // rebuilding every 0.5s saturates main — and leaked subscriptions (a client
    // that reconnects without tearing down its old streams) pile up and starve
    // poll/exec entirely. A sub-cadence TTL bounds the build rate no matter how
    // many subscribers wake. Guarded by snapshotLock.
    private let snapshotLock = NSLock()
    private var snapshotCache: [String: Any]?
    private var snapshotCacheAt = Date.distantPast
    /// The mutation generation the cached snapshot was captured at.
    private var snapshotCacheGeneration = -1

    // Read-after-write for /state: a mutating request (anything but GET/HEAD)
    // bumps this as it starts and again just before its response goes out, so
    // a snapshot captured before the change can't be served after it — even
    // within the TTL, and even when the write came through the OTHER server
    // (the TCP API and the control socket each have their own cache but one
    // app behind them). A client that acts then polls at once (the fat client
    // does) otherwise got the pre-change state for up to the TTL.
    private static let mutationLock = NSLock()
    nonisolated(unsafe) private static var mutationGeneration = 0
    /// This app run, for `generation` ordering across restarts.
    static let epoch = UUID().uuidString
    static func noteMutation() {
        mutationLock.lock(); mutationGeneration &+= 1; mutationLock.unlock()
    }
    static var currentMutationGeneration: Int {
        mutationLock.lock(); defer { mutationLock.unlock() }
        return mutationGeneration
    }
    /// Guest commands and guest file ops (`…/exec`, `…/file`) are POSTs that
    /// change nothing /state reports — and the chat view polls them about
    /// once a second, which would otherwise defeat the snapshot cache.
    static func isMutating(_ method: String, path: String) -> Bool {
        guard method != "GET", method != "HEAD" else { return false }
        let bare = path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? path
        return !(bare.hasSuffix("/exec") || bare.hasSuffix("/file") || bare.hasSuffix("/type"))
    }

    /// `/vms/{id}/type` → the id (percent-decoded), else nil.
    static func typeRouteID(_ path: String) -> String? {
        let bare = path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? path
        guard bare.hasPrefix("/vms/"), bare.hasSuffix("/type") else { return nil }
        let id = String(bare.dropFirst("/vms/".count).dropLast("/type".count))
        guard !id.isEmpty, !id.contains("/") else { return nil }
        return id.removingPercentEncoding ?? id
    }
    let port: UInt16
    let bindAddress: String
    /// When non-nil, bind an AF_UNIX socket at this path instead of TCP — the
    /// owner-only local control socket used by the `bromure-ac` CLI.
    let unixSocketPath: String?
    /// True for the Unix control socket: `exec` / `/app/state` / `/vms` routes
    /// are allowed without `BROMURE_DEBUG_CLAUDE`, because reaching a 0600
    /// socket already proves local ownership.
    let isTrustedLocal: Bool

    let debugEnabled: Bool

    /// Callbacks plumbed by the app delegate.
    var onListProfiles: (() -> [ACAutomationProfileInfo])?
    var onListSessions: (() -> [ACAutomationSessionInfo])?
    var onCreateSession: ((_ profileNameOrID: String) async -> ACAutomationSessionInfo?)?
    var onDestroySession: ((_ profileNameOrID: String) async -> Bool)?
    /// Git-worktree action for a session (SSH/CLI parity with the GUI's
    /// right-click menu): `action` ∈ create/merge/remove/resolve/terminal,
    /// `args` are the raw (un-encoded) fields the delegate base64-encodes into
    /// the guest command. Returns true if the command was queued.
    var onWorktreeCommand: ((_ profileNameOrID: String, _ action: String, _ args: [String]) -> Bool)?
    /// Tab command for a running session — SSH/CLI parity with the GUI. `action`
    /// ∈ new/select/close; `index` is the tmux window index (for select/close).
    /// Returns true if the command was queued.
    var onTabCommand: ((_ profileNameOrID: String, _ action: String, _ index: Int) -> Bool)?
    var onGetAppState: (() -> [String: Any])?
    /// Debug: render a window (`which` = "unified" | "picker" | "editor") to a
    /// PNG at the given path and return a dump of its subview frames. The app
    /// draws itself, so this needs no Screen Recording permission.
    var onUIShot: ((_ path: String, _ which: String) -> [String: Any])?
    /// Debug: drive the settings editor for the screenshot tool — `action` is
    /// "ensure-profile" | "open" | "category" | "close". Lets the doc-screenshot
    /// script navigate over the control socket instead of AppleScript.
    var onEditorDebug: ((_ params: [String: Any]) -> [String: Any])?
    /// E2E hook: drive a rich-client (fat-client) mirror window — see
    /// `RemoteHostWindow.debugPerform`. Resolves the target host + workspace and
    /// forwards the action.
    var onFatClientDebug: ((_ params: [String: Any]) -> [String: Any])?
    /// Fat-client board: dismiss a failed/blocked run from Needs Attention.
    var onAcknowledgeRun: ((_ runID: UUID) -> Bool)?
    /// Fat-client board: "Run anyway" on a run the injection screen blocked.
    var onRunAnywayRun: ((_ runID: UUID) -> Bool)?
    /// Coding board: list tasks / upsert a task doc.
    var onListTasks: (() -> [String: Any])?
    var onUpsertTask: ((_ doc: [String: Any]) -> Bool)?
    /// Coding board verbs: start / send-back / merge / to-testing / comment /
    /// delete on one task. Returns a JSON-able result ("error" key on failure).
    var onTaskCommand: ((_ id: UUID, _ action: String, _ body: [String: Any]) -> [String: Any])?
    /// `POST /tasks/{id}/answer`, answered once the board has actually
    /// handed the answer to the agent (`{ok}`), or refused it (`{ok: false,
    /// error}`) — not before, so the client keeps a refused answer's text.
    /// Main-actor: the handler reads and writes the (main-actor) task store.
    var onTaskAnswer: (@MainActor (_ id: UUID, _ body: [String: Any]) async -> [String: Any])?

    /// The answer route's reply, on the connection's thread: the handler's
    /// verdict, once it has one (on the main actor). No deadline: a reply
    /// cut short while the delivery goes on (its prompt-injection scan, the
    /// post) told the client "refused" for an answer that then went.
    nonisolated static func awaitTaskAnswer(_ answer: @escaping @MainActor (UUID, [String: Any]) async -> [String: Any],
                                            id: UUID, body: [String: Any]) -> [String: Any] {
        final class Box: @unchecked Sendable { var r: [String: Any] = [:] }
        let box = Box()
        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) let body = body
        Task { @MainActor in
            box.r = await answer(id, body)
            sem.signal()
        }
        sem.wait()
        return box.r
    }
    /// A finished task's raw session transcript (vsock or ext4) — nil when
    /// none exists.
    var onTaskTranscript: ((_ id: UUID) async -> String?)?
    /// Sessions-first home over the wire (fat client): the session records
    /// with their live verdicts, the verbs that drive one, and its transcript.
    var onListAgentSessions: (() -> [[String: Any]])?
    /// Delegations between sessions, mirrored next to them.
    var onListDelegations: (() -> [[String: Any]])?
    /// One delegation, whole (/state carries finished ones summarized).
    var onGetDelegation: ((UUID) -> [String: Any]?)?
    /// Rooms of sessions, for the fat client's mirror.
    var onListAgentRooms: (() -> [[String: Any]])?
    /// Session instructions presets: listed in /state, replaced whole by
    /// POST /instruction-presets {presets: [...]}.
    var onListInstructionPresets: (() -> [[String: Any]])?
    var onSetInstructionPresets: (([[String: Any]]) -> Void)?
    /// POST /agent-rooms/{action} (id nil) or /agent-rooms/{id}/{action}.
    var onAgentRoomCommand: ((_ id: UUID?, _ action: String, _ body: [String: Any]) -> [String: Any])?
    var onAgentSessionCommand: ((_ id: UUID?, _ action: String, _ body: [String: Any]) -> [String: Any])?
    /// POST /agent-sessions/{id}/send, answered once the message was typed,
    /// queued for a busy prompt, or refused.
    var onAgentSessionSend: ((_ sessionID: UUID, _ body: [String: Any]) async -> [String: Any])?
    var onAgentSessionTranscript: ((_ id: UUID) async -> Data?)?
    /// GET /agent-sessions/{id}/pending → what the session waits on.
    var onAgentSessionPending: ((_ id: UUID) async -> [String: Any]?)?
    /// POST /connector — the Signal / WhatsApp connector (see BromureAC).
    var onConnectorCommand: ((_ doc: [String: Any]) -> [String: Any])?
    /// Delegations across hosts — a fat client's own session asking one of
    /// ours: open the request, feed it files, act on the parent's side
    /// (send / answer / steer / close / cancel / read / noticed), and fetch
    /// what the peer attached.
    var onDelegationRequest: (@MainActor (_ body: [String: Any]) async -> [String: Any])?
    var onDelegationCommand: (@MainActor (_ id: UUID, _ action: String, _ body: [String: Any]) async -> [String: Any])?
    var onDelegationFile: (@MainActor (_ id: UUID, _ path: String, _ offset: Int64, _ length: Int) async -> [String: Any])?
    /// The subfolders of a folder on a workspace (by id or name), for the
    /// new-session folder browser over the fat client. nil: unreadable now.
    var onAgentSessionFolders: ((_ profile: String, _ path: String) async -> [String]?)?
    /// Is a session's folder a git repository (and on which branch)? nil:
    /// the machine can't be asked.
    var onAgentSessionGitState: (@MainActor (_ id: UUID) async -> GitFolderState?)?
    /// Returns a vsock connection wrapping a ShellBridge-dequeued one, or nil
    /// if no shell-agent connection is available for that session.
    var onGetShellConnection: ((_ profileID: String) -> ACShellProxyConnection?)?
    /// A chat message typed into a pane, guarded and confirmed here, next to
    /// the agent (`PaneTypeGuard.runType`): the guard's output, nil when the
    /// machine couldn't be asked. One request for a remote client instead of
    /// one per typing step.
    var onTypeIntoPane: ((_ profileID: String, _ target: PaneTarget, _ text: String) async -> String?)?
    /// Resolve an id-or-name to the canonical profile UUID string, so interactive
    /// attach state is keyed the same way the consent broker queries it (by UUID).
    var onResolveProfileID: ((_ idOrName: String) -> String?)?
    /// Run state ("off" / "suspended" / "booting" / "running") of a workspace
    /// by id-or-name, running or not; nil for an unknown one. Lets `/exec`
    /// refuse an off or suspended VM immediately instead of waiting 10s.
    var onVMRunState: ((_ idOrName: String) -> String?)?

    // docker-style VM control plane (CLI). Each returns plain dicts/bools so
    // the server stays free of app types.
    var onListVMs: (() -> [[String: Any]])?
    var onStopVM: ((_ idOrName: String, _ action: String) async -> (found: Bool, refusal: String?))?
    var onAttachVM: ((_ idOrName: String) async -> Bool)?
    /// Create (boot) a VM from a profile ref or inline spec + mounts. Returns
    /// the new VM's info dict, or nil on failure.
    var onCreateVM: ((_ spec: [String: Any]) async -> [String: Any]?)?
    /// Disk + home rollback points (CLI `vm checkpoints` / `vm revert`). List
    /// returns newest-first dicts tagged `target: disk|home`; revert takes the
    /// same target and returns a result dict (with an `error` key on failure,
    /// e.g. the VM is still running).
    var onListCheckpoints: ((_ idOrName: String) -> [[String: Any]])?
    var onRevertCheckpoint: ((_ idOrName: String, _ checkpoint: String,
                              _ target: String) async -> [String: Any])?

    // Profile management (CLI `profiles …`).
    var onDescribeProfile: ((_ idOrName: String) -> [String: Any]?)?
    /// `/profiles/{id}/proposals[/{proposal}/approve|reject]`: the OpenShell
    /// policy advisor's pending proposals. Called on the server thread.
    var onProfileProposals: ((_ idOrName: String, _ method: String, _ sub: [String],
                              _ body: [String: Any]) -> (status: Int, body: [String: Any]))?
    /// `POST /profiles/{id}/openshell-allow {host, port, exe?}` and
    /// `POST /profiles/{id}/sandbox-path {path, readWrite}`: the Sandbox
    /// drawer's one-click decisions, from a fat client.
    var onProfileSandboxDecision: ((_ idOrName: String, _ method: String, _ sub: [String],
                                    _ body: [String: Any]) -> (status: Int, body: [String: Any]))?
    /// `/profiles/{id}/policy/revisions[/{n}]`: the workspace's saved policy
    /// versions. Called on the server thread.
    var onProfilePolicyRevisions: ((_ idOrName: String, _ method: String, _ sub: [String],
                                    _ body: [String: Any]) -> (status: Int, body: [String: Any]))?
    /// A workspace's storage layers, for a fat client's Resources pane:
    /// where they live here (sized off the main thread by the route).
    var onDescribeStorage: ((_ idOrName: String) -> ProfileStorageContext?)?
    var onDeleteProfile: ((_ idOrName: String) -> [String: Any])?
    /// POST /profiles/{id}/compromised {"action": "wipe" | "clear"}.
    var onCompromise: ((_ idOrName: String, _ action: String) -> [String: Any])?
    /// Full-fidelity Profile JSON (secrets blanked) for the `workspaces edit`
    /// round-trip + the TUI raw-JSON hatch. nil when the workspace is unknown.
    var onExportProfile: ((_ idOrName: String) -> [String: Any]?)?
    /// Create a workspace from a JSON document. Returns `{ok, id, …}` or
    /// `{ok:false, error}`.
    var onCreateProfile: ((_ doc: [String: Any]) -> [String: Any])?
    /// Update a workspace (full-document, secret-preserving). Returns
    /// `{ok, …}` or `{ok:false, error}`.
    var onUpdateProfile: ((_ idOrName: String, _ doc: [String: Any]) -> [String: Any])?
    /// POST /profiles/{id}/firewall {rules}: a fat client's firewall editor
    /// puts its rules in force as they're edited (saved and applied live).
    /// nil: not found or the rules don't parse.
    var onCommitFirewall: ((_ id: String, _ rules: String) -> FirewallCommitResult?)?
    /// POST /profiles/{id}/firewall-edit {op, …}: ONE edit, applied on the
    /// main thread to the rules in force then (a fat client's drawer). nil:
    /// no such workspace; else whether the rules changed.
    var onFirewallEdit: ((_ id: String, _ edit: FirewallRuleActions.Edit) -> FirewallCommitResult?)?
    /// POST /profiles/{id}/squelch {enabled}: Squelch on or off for a
    /// workspace (saved, applies to its next model request). false: no such
    /// workspace.
    var onSetSquelch: ((_ id: String, _ enabled: Bool) -> Bool)?
    /// GET /squelch: every workspace's savings (`SquelchSummary` by id).
    var onSquelchStats: (() -> [String: Any])?
    /// Reboot a running workspace in place (`soft` | `hard`). Async — a fresh
    /// VM has to boot before it returns.
    var onRebootVM: ((_ idOrName: String, _ mode: String) async -> [String: Any])?
    /// The preferences template (Bromure → Preferences…) in the same redacted
    /// full-document shape as `onExportProfile`, so a fat client can edit THIS
    /// host's defaults with the same editor it uses for a workspace.
    var onExportTemplate: (() -> [String: Any]?)?
    /// Replace the preferences template (full-document, secret-preserving —
    /// blank secrets keep their stored value). Returns `{ok}` or `{ok:false, error}`.
    var onUpdateTemplate: ((_ doc: [String: Any]) -> [String: Any])?
    /// The global model settings (Preferences → Models) with API keys redacted
    /// to `ModelSettings.redactedSecret`, for the fat client's editors.
    var onExportModelSettings: (() -> [String: Any]?)?
    /// Replace the global model settings from a redacted document (a blank or
    /// redacted key keeps the stored one). Returns `{ok}` or `{ok:false, error}`.
    var onUpdateModelSettings: ((_ doc: [String: Any]) -> [String: Any])?
    /// "Test Connection" for a custom inference server (vLLM, Ollama, …),
    /// run FROM THIS HOST — the machine whose launches will reach it, with its
    /// source address and network. A blank/redacted key uses the key stored
    /// for that same server. `{ok, models}` or `{ok:false, error}`.
    var onProbeEngine: ((_ base: String, _ apiKey: String?, _ scope: EngineProbeScope) async -> [String: Any])?

    // MITM trace inspection (CLI `trace …`) + fusion toggle (`vm fusion`).
    var onListTrace: ((_ profileKey: String?) -> [[String: Any]])?
    var onClearTrace: (() -> Int)?
    /// Full `TraceRecord`s (not the preview-only summary `onListTrace` gives the
    /// CLI) — backs the fat-client Trace Inspector, which needs swaps, bodyStored,
    /// timestamps, etc. to render the same detail pane a local window does.
    var onListTraceRecords: ((_ profileKey: String?) -> [TraceRecord])?
    /// Decrypt and return one record's request/response body. The bytes are
    /// AES-GCM-sealed with *this* host's SecretsVault key, so only the remote can
    /// read them — it decrypts and ships plaintext over the (encrypted) tunnel.
    var onLoadTraceBody: ((_ id: UUID, _ kind: TraceStore.BodyKind) -> Data?)?
    var onSetFusion: ((_ idOrName: String, _ engaged: Bool) -> [String: Any])?
    // Local-inference routing (vLLM.md): `vm routing`, `model use`.
    var onSetRouting: ((_ idOrName: String, _ mode: String) -> [String: Any])?
    var onSetModel: ((_ idOrName: String, _ modelID: String) -> [String: Any])?

    // Remote access (optional SSH front door) — CLI `remote …` + Preferences.
    var onRemoteStatus: (() -> [String: Any])?
    var onRemoteApply: ((_ spec: [String: Any]) -> [String: Any])?
    var onRemoteAddKey: ((_ publicKey: String) -> [String: Any])?
    var onRemoteRemoveKey: ((_ selector: String) -> [String: Any])?

    // Fat-client mirror (a remote bromure-ac reflecting this one 1:1).
    /// All workspaces (running or not) as sidebar rows.
    var onListWorkspaces: (() -> [[String: Any]])?
    /// Recent Security Timeline rows for the fat-client mirror (the security
    /// engines run host-side, so the client can't build this itself).
    var onSecurityTimeline: (() -> [[String: Any]])?
    /// The oldest timeline row this host still holds (epoch seconds), nil with none.
    var onSecurityTimelineOldest: (() -> Double?)?
    /// The first row the timeline holds, by its number, and the run those
    /// numbers belong to: what a fat client prunes its fetched rows by.
    var onSecurityTimelineRetention: (() -> (oldestSeq: Int?, epoch: String))?
    /// A JSON value for an optional number: the number, or null (never a
    /// boxed Optional, which JSONSerialization refuses).
    nonisolated static func jsonNumberOrNull(_ v: Double?) -> Any { v.map { $0 as Any } ?? NSNull() }
    /// A fat client's Security window: the host's timeline rows for the
    /// last N hours (0 = all it holds), as many as its own window counts.
    var onSecurityHistory: ((Int) -> [[String: Any]])?
    /// The timeline's head for `/state` (run, last and first row, the host's
    /// totals by range): a fat client fetches the rows it hasn't got.
    var onSecurityTimelineHead: (() -> [String: Any])?
    /// The rows after a number of a run (nil: all it holds), for
    /// `/security-timeline?after=`.
    var onSecurityDelta: ((Int?, String?) -> [String: Any])?
    /// Local-model management for the fat client: the SERVER's unified memory
    /// (for the RAM-fit gate), which models are installed there, and any
    /// in-flight download state — the engine + downloads run host-side, so the
    /// client must gate/download against the server, not itself.
    var onLocalModels: (() -> [String: Any])?
    /// Drive a server-side model action (download/cancel/discard/remove) for a
    /// HF repo. `totalBytes` is used by `download` only.
    var onModelAction: ((_ action: String, _ repo: String, _ totalBytes: Int64) -> [String: Any])?
    /// The persisted grid (StageLayout): cells + focus/zoom.
    var onGetGridLayout: (() -> [String: Any])?
    /// Apply a whole grid layout (last-writer-wins).
    var onSetGridLayout: ((_ doc: [String: Any]) -> Bool)?
    /// Scheduled automations + run history.
    var onListAutomations: (() -> [String: Any])?
    /// Upsert / delete / run-now / toggle a scheduled automation.
    var onUpsertAutomation: ((_ doc: [String: Any]) -> Bool)?
    /// A fat client's automation / watch editor: the lists a workspace's
    /// GitHub token or Linear key can see (`AutomationSources`), fetched
    /// here — the credentials never leave this host.
    var onAutomationSources: ((_ body: [String: Any]) async -> [String: Any])?
    var onDeleteAutomation: ((_ id: String) -> Bool)?
    var onRunAutomation: ((_ id: String) -> Bool)?
    var onToggleAutomation: ((_ id: String) -> Bool)?
    /// Repository watches + findings: `/watches…` and `/findings…` (path
    /// without the leading slash). Returns the body; "error" = failure.
    var onWatchesCommand: ((_ method: String, _ path: String, _ body: [String: Any]) async -> [String: Any])?
    /// One native file op ({"file": {...}}) in the VM's guest — the remote
    /// file browser's data plane (upload/download/list/delete as base64 JSON).
    var onGuestFileOp: ((_ idOrName: String, _ op: [String: Any], _ timeout: Int) async -> [String: Any])?
    /// A docker dashboard action (start/stop/remove/logs/attach/run/binfmt/
    /// watch) for the VM — validated host-side, then sent over the same
    /// outbox verb protocol the local GUI uses.
    var onDockerCommand: ((_ idOrName: String, _ doc: [String: Any]) -> [String: Any])?
    /// Kubernetes clusters: records + live status (rides /state), and the
    /// verbs — `id == nil` + action "create" makes one; otherwise
    /// start/stop/restart/delete/access/autostart/watch/kubeconfig.
    var onListKubeClusters: (() -> [String: Any])?
    var onKubeCommand: ((_ id: String?, _ doc: [String: Any]) -> [String: Any])?
    /// Container registries: `id == nil` + "create", else start/stop/restart/
    /// delete/access/autostart/watch.
    var onRegistryCommand: ((_ id: String?, _ doc: [String: Any]) -> [String: Any])?
    /// Decision prompts pending for a remote client (fat client), + answer.
    var onListPendingPrompts: (() -> [[String: Any]])?
    /// In-flight remote subscription registration (provider, sign-in URL, and
    /// the throwaway VM's IP + loopback callback port), or nil. The fat client
    /// opens the URL in ITS browser and tunnels the callback back.
    var onPendingRegistration: (() -> [String: Any]?)?
    /// The last client-initiated registration's outcome, kept a while after
    /// it ended (`RemoteRegistrationBroker.endedDict`).
    var onEndedRegistration: (() -> [String: Any]?)?
    var onEndedRegistrations: (() -> [[String: Any]])?
    /// Start a subscription registration on this host for a remote client.
    /// (provider, optional profile id) -> ok.
    /// Nil when the run is under way, else why it was refused.
    var onBeginRegistration: ((_ provider: String, _ profileID: String?) -> String?)?
    /// Log a subscription out on this host for a remote client: the
    /// workspace's own sign-in if it has one, else the shared one.
    /// (provider, optional profile id) -> ok.
    var onForgetSubscription: ((_ provider: String, _ profileID: String?) -> Bool)?
    /// End the in-flight remote sign-in `registration` (its run id), as a
    /// cancel: true when it was that run and it ended.
    var onCancelRegistration: ((_ registration: String) -> Bool)?
    /// Per-tool subscription status for the editor: registered-at + whether
    /// the provider rejected the credential (sign-in expired).
    var onSubscriptionStatus: ((_ profileID: String?) -> [String: Any])?
    var onAnswerPrompt: ((_ id: String, _ choice: Int) -> Bool)?

    init(port: UInt16 = 9223, bindAddress: String = "127.0.0.1") {
        // 9223 (one off from the browser's 9222) so both apps can run side
        // by side during development without conflicting.
        self.port = port
        self.bindAddress = bindAddress
        self.unixSocketPath = nil
        self.isTrustedLocal = false
        self.debugEnabled = ProcessInfo.processInfo.environment["BROMURE_DEBUG_CLAUDE"] != nil
    }

    /// Owner-only Unix-domain control socket for the local CLI. Always trusted
    /// — the 0600 socket file is the access gate.
    init(unixSocketPath: String) {
        self.port = 0
        self.bindAddress = ""
        self.unixSocketPath = unixSocketPath
        self.isTrustedLocal = true
        self.debugEnabled = ProcessInfo.processInfo.environment["BROMURE_DEBUG_CLAUDE"] != nil
    }

    func start() {
        if let path = unixSocketPath { startUnix(path: path) } else { startTCP() }
    }

    private func startTCP() {
        let sock = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else {
            print("[ACAutomation] ERROR: failed to create socket")
            return
        }

        var yes: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(sock, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr(bindAddress)

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(sock, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if bindResult != 0 {
            print("[ACAutomation] ERROR: bind failed on \(bindAddress):\(port): \(String(cString: strerror(errno)))")
            Darwin.close(sock)
            return
        }

        Darwin.listen(sock, 32)
        beginAccepting(on: sock)
        print("[ACAutomation] listening on \(bindAddress):\(port)\(debugEnabled ? " (debug endpoints enabled)" : "")")
    }

    private func startUnix(path: String) {
        unlink(path)   // clear any stale socket from a previous run
        let sock = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard sock >= 0 else {
            print("[ACAutomation] ERROR: failed to create unix socket")
            return
        }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        let cap = MemoryLayout.size(ofValue: addr.sun_path)   // 104 on Darwin
        guard pathBytes.count < cap else {
            print("[ACAutomation] ERROR: control socket path too long (\(pathBytes.count) ≥ \(cap))")
            Darwin.close(sock)
            return
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: UInt8.self, capacity: cap) { dst in
                for (i, b) in pathBytes.enumerated() { dst[i] = b }
                dst[pathBytes.count] = 0
            }
        }
        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(sock, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if bindResult != 0 {
            print("[ACAutomation] ERROR: unix bind failed on \(path): \(String(cString: strerror(errno)))")
            Darwin.close(sock)
            return
        }
        chmod(path, 0o600)   // owner-only: the file mode is the access gate
        Darwin.listen(sock, 32)
        beginAccepting(on: sock)
        print("[ACAutomation] control socket listening on \(path)")
    }

    private func beginAccepting(on sock: Int32) {
        self.serverSocket = sock
        FDGuard.adopt(sock, "automation.listen")
        let unixPath = unixSocketPath
        let source = DispatchSource.makeReadSource(fileDescriptor: sock, queue: acceptQueue)
        source.setEventHandler { [weak self] in self?.acceptConnection() }
        source.setCancelHandler { [weak self] in
            // Sole close of the listen fd. stop() must NOT close it too: the
            // cancel handler is dispatched asynchronously, so a synchronous
            // close in stop() races this one (double close of a recycled fd).
            FDGuard.close(sock, "automation.listen")
            if self?.serverSocket == sock { self?.serverSocket = -1 }
            if let unixPath { unlink(unixPath) }
        }
        source.resume()
        self.acceptSource = source
    }

    func stop() {
        acceptSource?.cancel()   // the cancel handler closes the listen fd
        // Wait out the cancel handler so the fd is deterministically closed
        // before we return (a stop→start restart must not overlap the old
        // listener under SO_REUSEPORT). Safe: stop() is never called from
        // acceptQueue itself (it runs on the main actor).
        acceptQueue.sync {}
        acceptSource = nil
        serverSocket = -1
        print("[ACAutomation] stopped")
    }

    // MARK: - Connection

    private func acceptConnection() {
        // Address-family-agnostic accept (works for both TCP and the Unix
        // control socket); we don't use the peer address.
        let clientFD = Darwin.accept(serverSocket, nil, nil)
        guard clientFD >= 0 else { return }

        // Graceful close (SO_LINGER OFF). The previous SO_LINGER(on, 2s) RST the
        // socket 2s after close(), discarding anything the peer hadn't read — so
        // a large response (the fat-client /state is 100+ KB) that took >2s to
        // drain over the phone's P2P/SSH path arrived TRUNCATED, which the client
        // parsed as an empty snapshot (keys=[]) and skipped, making the mirror
        // feel stuck on a timer. A graceful close lets the kernel deliver the
        // whole body then FIN, no matter how slow the link.
        var linger = Darwin.linger(l_onoff: 0, l_linger: 0)
        setsockopt(clientFD, SOL_SOCKET, SO_LINGER, &linger, socklen_t(MemoryLayout<Darwin.linger>.size))

        // A silent client gets a timeout, not a thread for good. Long for the
        // first byte: a fat client opens a control channel ahead of need (its
        // spare, replaced after `SSHConnection.spareMaxAge`) and its
        // request comes when it's used.
        Self.setReceiveTimeout(clientFD, Self.firstByteTimeout)
        // A thread of its own, not the global queue: a request may block for
        // long (a /state subscription for as long as its client stays, a call
        // waiting on a machine's link, an exec), and the global queue's ~64
        // threads ran out — then every connection accepted after waited
        // unserved, holding its socket after its client gave up ("->(none)"
        // unix sockets piling up on a server).
        let t = Thread { [weak self] in
            guard let self else { Darwin.close(clientFD); return }
            self.handleRequest(fd: clientFD)
        }
        t.name = "ac-control-request"
        t.qualityOfService = .userInitiated
        t.start()
    }

    /// Longest wait for a connection's first byte.
    static let firstByteTimeout: TimeInterval = 900
    /// Then, for each next bytes of its head or body.
    static let requestReadTimeout: TimeInterval = 60

    /// SO_RCVTIMEO on `fd`; 0 = block for as long as it takes.
    static func setReceiveTimeout(_ fd: Int32, _ seconds: TimeInterval) {
        var tv = timeval(tv_sec: Int(seconds), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    private func handleRequest(fd: Int32) {
        // Read the whole request off the socket. Bytes arrive in multiple reads
        // — especially over the ssh tunnel, where the first read may hold only
        // part of the header block — so accumulate until the header terminator
        // (\r\n\r\n), then read exactly Content-Length body bytes. The previous
        // code assumed the first 64 KB read held the whole header block AND kept
        // its body loop bounded by that first buffer; when the tunnel split the
        // stream the body arrived truncated, its JSON failed to parse, and a
        // POST /vms/{id}/file upload reached the guest as an empty op → the
        // guest agent's "path must be absolute".
        var data = [UInt8]()
        var chunk = [UInt8](repeating: 0, count: 65536)

        // Index just past the first "\r\n\r\n", or nil if not yet seen.
        func headerEndIndex() -> Int? {
            guard data.count >= 4 else { return nil }
            var i = 0
            while i <= data.count - 4 {
                if data[i] == 13, data[i + 1] == 10, data[i + 2] == 13, data[i + 3] == 10 {
                    return i + 4
                }
                i += 1
            }
            return nil
        }

        var bodyStart: Int? = nil
        while bodyStart == nil {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n <= 0 { Darwin.close(fd); return }
            if data.isEmpty { Self.setReceiveTimeout(fd, Self.requestReadTimeout) }
            data.append(contentsOf: chunk[0..<n])
            bodyStart = headerEndIndex()
            // A header block this large is bogus — bail rather than grow forever.
            if bodyStart == nil, data.count > (1 << 20) { Darwin.close(fd); return }
        }
        let start = bodyStart!

        var headerBlock = String(decoding: data[0..<start], as: UTF8.self)
        // The SSH front door's mark on a test-login connection (see
        // RemoteTestLogin.bridgeMarker): the line before the request line.
        var testLoginUser: String?
        if headerBlock.hasPrefix(RemoteTestLogin.bridgeMarker), let eol = headerBlock.range(of: "\r\n") {
            testLoginUser = String(headerBlock[headerBlock.index(headerBlock.startIndex,
                offsetBy: RemoteTestLogin.bridgeMarker.count)..<eol.lowerBound])
            headerBlock = String(headerBlock[eol.upperBound...])
        }
        var contentLength = 0
        if let clRange = headerBlock.lowercased().range(of: "content-length:") {
            contentLength = Int(headerBlock.lowercased()[clRange.upperBound...]
                .drop(while: { $0 == " " }).prefix(while: { $0.isNumber })) ?? 0
        }
        // Memory guard against a bogus Content-Length; 16 MB clears a 6 MB raw
        // upload chunk (8 MB base64 + JSON) from POST /vms/{id}/file.
        contentLength = min(max(0, contentLength), 16 * 1024 * 1024)

        while data.count - start < contentLength {
            let want = min(chunk.count, contentLength - (data.count - start))
            let n = Darwin.read(fd, &chunk, want)
            if n <= 0 { break }   // peer closed / error mid-body
            data.append(contentsOf: chunk[0..<n])
        }

        let requestLine = headerBlock.components(separatedBy: "\r\n").first ?? ""
        let parts = requestLine.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2 else {
            sendResponse(fd: fd, status: 400, body: ["error": "Bad request"])
            return
        }
        let method = String(parts[0])
        let path = String(parts[1])
        // The client advertises zlib support via this request header; an older
        // client omits it, so we only ever compress when it's present.
        let acceptGzip = headerBlock.range(of: "x-bromure-gzip: 1", options: .caseInsensitive) != nil

        // Console-presence: a fat client stamps every /state poll with its
        // user's idle time; the browser-MCP bridge routes agent browser
        // streams to whichever console was used last. Only on the owner-only
        // socket (the one `/state` answers on): from the loopback TCP listener
        // any process could claim a fat client, and consent prompts would go
        // to it instead of the local panel.
        if isTrustedLocal, let r = headerBlock.lowercased().range(of: "x-bromure-console-idle-ms:") {
            let ms = Int(headerBlock.lowercased()[r.upperBound...]
                .drop(while: { $0 == " " }).prefix(while: { $0.isNumber })) ?? Int.max / 2
            ConsolePresence.shared.noteRemote(idleMs: ms)
            // Only the fat client stamps its polls: it is connected, and can
            // show consent prompts (see `RemoteConsent.route`).
            if path == "/state" { PendingPromptBroker.recordFatClientContact() }
        }

        var bodyJSON: [String: Any] = [:]
        let bodyBytes = data.count > start ? Array(data[start...]) : []
        if !bodyBytes.isEmpty,
           let json = try? JSONSerialization.jsonObject(with: Data(bodyBytes)) as? [String: Any] {
            bodyJSON = json
        }
        // Truncation/parse-failure breadcrumb: a body shorter than declared, or
        // a non-empty body that didn't parse, is the "path must be absolute"
        // upload failure. Debug-gated so it can't spam a normal run.
        if debugEnabled, contentLength > 0 {
            if bodyBytes.count < contentLength {
                NSLog("[ac-http] %@ %@ TRUNCATED body: read %d of Content-Length %d",
                      method, path, bodyBytes.count, contentLength)
            } else if bodyJSON.isEmpty {
                NSLog("[ac-http] %@ %@ body parse FAILED (%d bytes, CL %d)",
                      method, path, bodyBytes.count, contentLength)
            }
        }

        // Read in: what follows (a subscription, a terminal, a machine link
        // waiting for its verb) reads as long as its stream lives.
        Self.setReceiveTimeout(fd, 0)
        // A client that merges sections gets only those that changed; an
        // older one (no header) the whole state each time, as before. Only a
        // flag here: the route's owner-only guard decides who gets a feed.
        let stateDelta = headerBlock.range(of: "x-bromure-state-delta: 1", options: .caseInsensitive) != nil
        route(fd: fd, method: method, path: path, bodyJSON: bodyJSON, acceptGzip: acceptGzip, stateDelta: stateDelta,
              testLoginUser: testLoginUser)
    }

    // MARK: - Routing

    private func route(fd: Int32, method: String, path: String, bodyJSON: [String: Any], acceptGzip: Bool,
                       stateDelta: Bool = false, testLoginUser: String? = nil) {
        // Local shadow so every `sendResponse` in this switch honors the client's
        // gzip capability without threading a flag through ~50 call sites. The
        // real 4-arg method is reached via `self.sendResponse`.
        let mutating = Self.isMutating(method, path: path)
        if mutating { Self.noteMutation() }
        func sendResponse(fd: Int32, status: Int, body: [String: Any]) {
            // The change is applied by now: invalidate before the client can
            // read the response and poll.
            if mutating { Self.noteMutation() }
            self.sendResponse(fd: fd, status: status, body: body, gzip: acceptGzip)
        }
        // An attached machine (Bromure Agent Host) parks its links here, and
        // requests aimed at it go down one (MachineLinks.swift).
        if isTrustedLocal {
            if method == "POST", path == "/machines/link" {
                guard let idStr = bodyJSON["id"] as? String, let id = UUID(uuidString: idStr) else {
                    sendResponse(fd: fd, status: 400, body: ["error": "id required"]); return
                }
                let name = (bodyJSON["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Mac"
                let owner = bodyJSON["owner"] as? String
                // A machine may not take the id of a workspace or VM here:
                // their traffic would be routed to it.
                let reserved: Set<UUID> = DispatchQueue.main.sync {
                    let lists = (self.onListWorkspaces?() ?? []) + (self.onListVMs?() ?? [])
                    return Set(lists.compactMap { ($0["id"] as? String).flatMap(UUID.init(uuidString:)) })
                }
                let verdict = MachineLinkHub.shared.admit(id: id, owner: owner, reserved: reserved)
                if case .refused(let why) = verdict {
                    sendResponse(fd: fd, status: 403, body: ["error": why])
                    return
                }
                // The 200 first: once parked, a verb may follow at any moment.
                // A machine the user hasn't let in yet hears that it waits.
                let fleet = verdict == .pending ? "X-Bromure-Fleet: pending\r\n" : ""
                let head = Array("HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\n\(fleet)\r\n".utf8)
                guard Darwin.write(fd, head, head.count) == head.count,
                      MachineLinkHub.shared.park(fd: fd, id: id, name: String(name.prefix(80)), owner: owner,
                                                 reserved: reserved)
                else { Darwin.close(fd); return }
                return
            }
            if method == "POST", path == "/machines/approve" {
                // The user's answer to a machine asking to join (or a
                // listed / blocked one): {id, allow}.
                guard let id = (bodyJSON["id"] as? String).flatMap(UUID.init(uuidString:)),
                      let allow = bodyJSON["allow"] as? Bool else {
                    sendResponse(fd: fd, status: 400, body: ["error": "id and allow required"]); return
                }
                guard MachineLinkHub.shared.decide(id: id, allow: allow) else {
                    sendResponse(fd: fd, status: 404, body: ["error": "No such machine"]); return
                }
                sendResponse(fd: fd, status: 200, body: ["ok": true]); return
            }
            if method == "POST", path == "/machines/forget" {
                // Unblock: the machine asks again next time it dials.
                guard let id = (bodyJSON["id"] as? String).flatMap(UUID.init(uuidString:)) else {
                    sendResponse(fd: fd, status: 400, body: ["error": "id required"]); return
                }
                MachineLinkHub.shared.forget(id: id)
                sendResponse(fd: fd, status: 200, body: ["ok": true]); return
            }
            if method == "POST", path == "/machines/detach" {
                if let id = (bodyJSON["id"] as? String).flatMap(UUID.init(uuidString:)),
                   !MachineLinkHub.shared.detach(id: id, owner: bodyJSON["owner"] as? String) {
                    sendResponse(fd: fd, status: 403, body: ["error": "That machine is attached by another device"])
                    return
                }
                sendResponse(fd: fd, status: 200, body: ["ok": true]); return
            }
            // Typed here even for an attached machine's pane: the guard's
            // round trips then run on this host's link to it, not the
            // remote client's.
            if method == "POST", let id = Self.typeRouteID(path) {
                handleType(fd: fd, profileID: id, bodyJSON: bodyJSON, gzip: acceptGzip)
                return
            }
            if let machine = MachineLinkHub.shared.target(method: method, path: path, body: bodyJSON) {
                MachineLinkHub.shared.proxy(clientFD: fd, machine: machine, method: method, path: path,
                                            body: bodyJSON, gzip: acceptGzip)
                return
            }
        }
        switch (method, path) {
        case ("GET", "/health"):
            sendResponse(fd: fd, status: 200, body: [
                "status": "ok",
                "service": "bromure-ac-automation",
                "debugEnabled": debugEnabled,
            ])

        case ("GET", "/profiles"):
            let profiles = DispatchQueue.main.sync { self.onListProfiles?() ?? [] }
            sendResponse(fd: fd, status: 200, body: ["profiles": profiles.map { $0.toDict() }])

        case ("POST", "/profiles"):
            // Create a workspace from a JSON document (headless counterpart of
            // the SwiftUI editor). Owner-only, like every other mutation.
            guard debugEnabled || isTrustedLocal else {
                sendResponse(fd: fd, status: 403, body: ["error": "Control endpoints require the local control socket"])
                return
            }
            let result = DispatchQueue.main.sync { self.onCreateProfile?(bodyJSON) }
                ?? ["ok": false, "error": "unavailable"]
            let ok = (result["ok"] as? Bool) ?? false
            sendResponse(fd: fd, status: ok ? 201 : 400, body: result)

        // The preferences template: GET = full Profile JSON (secrets blanked),
        // PUT = secret-preserving replace. This is what the fat client's
        // Preferences window edits when it targets a remote host.
        case ("GET", "/preferences"):
            guard debugEnabled || isTrustedLocal else {
                sendResponse(fd: fd, status: 403, body: ["error": "Control endpoints require the local control socket"])
                return
            }
            if let d = DispatchQueue.main.sync(execute: { self.onExportTemplate?() }) {
                sendResponse(fd: fd, status: 200, body: d)
            } else {
                sendResponse(fd: fd, status: 503, body: ["error": "unavailable"])
            }

        // Sizes a workspace made here gets when it has none of its own — what
        // a fat client's new-workspace editor shows (this Mac's free space and
        // `vm.homeImageGB`, not the client's).
        case ("GET", "/storage/defaults"):
            guard debugEnabled || isTrustedLocal else {
                sendResponse(fd: fd, status: 403, body: ["error": "Control endpoints require the local control socket"])
                return
            }
            sendResponse(fd: fd, status: 200, body: ["homeImageGB": SessionDisk.newHomeDefaultGB()])

        case ("PUT", "/preferences"), ("PATCH", "/preferences"):
            guard debugEnabled || isTrustedLocal else {
                sendResponse(fd: fd, status: 403, body: ["error": "Control endpoints require the local control socket"])
                return
            }
            let result = DispatchQueue.main.sync(execute: { self.onUpdateTemplate?(bodyJSON) })
                ?? ["ok": false, "error": "unavailable"]
            let ok = (result["ok"] as? Bool) ?? false
            sendResponse(fd: fd, status: ok ? 200 : 400, body: result)

        // The global model settings (Preferences → Models), keys redacted:
        // what a fat client's workspace editor inherits from and what its
        // remote Preferences window edits.
        case ("GET", "/models/settings"):
            guard debugEnabled || isTrustedLocal else {
                sendResponse(fd: fd, status: 403, body: ["error": "Control endpoints require the local control socket"])
                return
            }
            if let d = DispatchQueue.main.sync(execute: { self.onExportModelSettings?() }) {
                sendResponse(fd: fd, status: 200, body: d)
            } else {
                sendResponse(fd: fd, status: 503, body: ["error": "unavailable"])
            }

        case ("PUT", "/models/settings"), ("PATCH", "/models/settings"):
            guard debugEnabled || isTrustedLocal else {
                sendResponse(fd: fd, status: 403, body: ["error": "Control endpoints require the local control socket"])
                return
            }
            let result = DispatchQueue.main.sync(execute: { self.onUpdateModelSettings?(bodyJSON) })
                ?? ["ok": false, "error": "unavailable"]
            let ok = (result["ok"] as? Bool) ?? false
            sendResponse(fd: fd, status: ok ? 200 : 400, body: result)

        case ("GET", "/sessions"):
            let sessions = DispatchQueue.main.sync { self.onListSessions?() ?? [] }
            sendResponse(fd: fd, status: 200, body: ["sessions": sessions.map { $0.toDict() }])

        case ("POST", "/sessions"):
            guard let profile = (bodyJSON["profile"] as? String) ?? (bodyJSON["profileId"] as? String),
                  !profile.isEmpty else {
                sendResponse(fd: fd, status: 400, body: ["error": "Missing 'profile' field"])
                return
            }
            let semaphore = DispatchSemaphore(value: 0)
            var result: ACAutomationSessionInfo?
            DispatchQueue.main.async {
                Task { @MainActor in
                    result = await self.onCreateSession?(profile)
                    semaphore.signal()
                }
            }
            semaphore.wait()
            if let info = result {
                sendResponse(fd: fd, status: 201, body: info.toDict())
            } else {
                sendResponse(fd: fd, status: 500, body: ["error": "Failed to create session"])
            }

        case ("GET", "/app/state"):
            guard debugEnabled || isTrustedLocal else {
                sendResponse(fd: fd, status: 403, body: ["error": "Debug endpoints require BROMURE_DEBUG_CLAUDE"])
                return
            }
            var state = DispatchQueue.main.sync { self.onGetAppState?() ?? [:] }
            state["debugEnabled"] = true
            sendResponse(fd: fd, status: 200, body: state)

        // Fat-client mirror endpoints. Trusted (control socket) only — they
        // carry no secrets but they are the fat client's whole state feed.
        // One-shot combined snapshot (the poll workhorse): workspaces + running
        // VMs + grid layout + automations in a single round trip.
        // Push channel: hold the connection open and stream framed, gzipped
        // snapshots whenever the state changes (see handleStateSubscribe). A
        // client that sees `supportsPush` in /state uses this and drops its poll
        // to a slow heartbeat; older clients keep polling /state.
        case ("GET", "/state/subscribe"):
            guard isTrustedLocal else { sendResponse(fd: fd, status: 403, body: ["error": "Local only"]); return }
            handleStateSubscribe(fd: fd, delta: stateDelta)

        case ("GET", "/squelch"):
            guard isTrustedLocal else { sendResponse(fd: fd, status: 403, body: ["error": "Local only"]); return }
            sendResponse(fd: fd, status: 200, body: DispatchQueue.main.sync { self.onSquelchStats?() } ?? ["workspaces": [:]])
            return
        case ("GET", "/state"):
            guard isTrustedLocal else { sendResponse(fd: fd, status: 403, body: ["error": "Local only"]); return }
            sendResponse(fd: fd, status: 200, body: buildStateSnapshot())

        // The fat client's Security window counts what this host's does:
        // the live mirror in /state carries only the most recent rows.
        case ("GET", let p) where p == "/security-timeline" || p.hasPrefix("/security-timeline?"):
            guard isTrustedLocal else { sendResponse(fd: fd, status: 403, body: ["error": "Local only"]); return }
            var hours = 24
            var after: Int?
            var afterEpoch: String?
            var wantsDelta = false
            if let q = p.split(separator: "?", maxSplits: 1).dropFirst().first {
                for kv in q.split(separator: "&") {
                    let pair = kv.split(separator: "=", maxSplits: 1)
                    if pair.count == 2, pair[0] == "hours", let h = Int(pair[1]), h >= 0 { hours = h }
                    // `after` (empty: none yet) asks for a delta; `epoch` is the run it's from.
                    if pair.first == "after" { wantsDelta = true; after = pair.count == 2 ? Int(pair[1]) : nil }
                    if pair.count == 2, pair[0] == "epoch" { afterEpoch = String(pair[1]).removingPercentEncoding }
                }
            }
            if wantsDelta, let body = DispatchQueue.main.sync(execute: { self.onSecurityDelta?(after, afterEpoch) }) {
                sendResponse(fd: fd, status: 200, body: body)
                return
            }
            let (rows, epoch) = DispatchQueue.main.sync {
                (self.onSecurityHistory?(hours) ?? [], self.onSecurityTimelineRetention?().epoch)
            }
            var body: [String: Any] = ["rows": rows]
            if let epoch { body["epoch"] = epoch }   // which run the rows' numbers are from
            sendResponse(fd: fd, status: 200, body: body)

        // Fat-client local-model management: download/cancel/discard/remove a
        // model ON THE SERVER (that's where the engine + downloads live). The
        // fat client's Local Models pane calls these instead of downloading
        // to the client. Result state comes back via /state's `localModels`.
        // Fat-client "Test Connection" for a custom inference server: the
        // probe runs here, so the client never contacts that server itself.
        // A failed probe is still a 200 (the answer is the error).
        case ("POST", "/models/probe-server"):
            guard isTrustedLocal else { sendResponse(fd: fd, status: 403, body: ["error": "Local only"]); return }
            guard let base = bodyJSON["baseURL"] as? String, !base.isEmpty else {
                sendResponse(fd: fd, status: 400, body: ["error": "Missing 'baseURL'"]); return
            }
            let key = bodyJSON["apiKey"] as? String
            let scope = EngineProbeScope(wire: bodyJSON)
            let semaphore = DispatchSemaphore(value: 0)
            var result: [String: Any] = ["ok": false, "error": "unavailable"]
            DispatchQueue.main.async {
                Task { @MainActor in
                    result = await self.onProbeEngine?(base, key, scope) ?? ["ok": false, "error": "unavailable"]
                    semaphore.signal()
                }
            }
            semaphore.wait()
            sendResponse(fd: fd, status: 200, body: result)

        case ("POST", let p) where p.hasPrefix("/models/"):
            guard isTrustedLocal else { sendResponse(fd: fd, status: 403, body: ["error": "Local only"]); return }
            let action = String(p.dropFirst("/models/".count))
            guard ["download", "cancel", "discard", "remove"].contains(action),
                  let repo = bodyJSON["repo"] as? String, !repo.isEmpty else {
                sendResponse(fd: fd, status: 400, body: ["error": "bad action or repo"]); return
            }
            let total = (bodyJSON["totalBytes"] as? NSNumber)?.int64Value
                ?? Int64((bodyJSON["totalBytes"] as? Int) ?? 0)
            let result = DispatchQueue.main.sync {
                self.onModelAction?(action, repo, total) ?? ["ok": false, "error": "unavailable"]
            }
            let ok = (result["ok"] as? Bool) ?? false
            sendResponse(fd: fd, status: ok ? 200 : 400, body: result)

        // Start a subscription registration on this host for the calling
        // client. The throwaway VM + credential store stay here; the sign-in
        // URL comes back through /state's pendingRegistration so the client
        // opens it in its own browser.
        case ("POST", "/subscriptions/register"):
            guard isTrustedLocal else { sendResponse(fd: fd, status: 403, body: ["error": "Local only"]); return }
            let provider = (bodyJSON["provider"] as? String) ?? ""
            let profileID = bodyJSON["profileId"] as? String
            guard !provider.isEmpty else {
                sendResponse(fd: fd, status: 400, body: ["error": "Missing 'provider'"]); return
            }
            // The run's id: the client finds how it ended under it in
            // /state's `registrationEnded`.
            // A refusal says why (no proxy, one already in flight): the
            // client shows it rather than a retry that can't succeed.
            let (refused, run) = DispatchQueue.main.sync {
                MainActor.assumeIsolated {
                    // Spelled out: `?.` would flatten "no handler" into "started".
                    let refused: String?
                    if let begin = self.onBeginRegistration { refused = begin(provider, profileID) }
                    else { refused = "registration unavailable" }
                    return (refused, refused == nil ? RemoteRegistrationBroker.shared.pending?.id.uuidString : nil)
                }
            }
            let ok = refused == nil
            var reply: [String: Any] = ["ok": ok, "error": refused ?? ""]
            if let run { reply["registration"] = run }
            sendResponse(fd: fd, status: ok ? 202 : 409, body: reply)

        // A fat client gave up its sign-in (closed the sign-in machine's
        // window): end that run now, rather than leave it holding the one
        // sign-in slot until its credential wait runs out.
        case ("POST", "/subscriptions/cancel"):
            guard isTrustedLocal else { sendResponse(fd: fd, status: 403, body: ["error": "Local only"]); return }
            let run = (bodyJSON["registration"] as? String) ?? ""
            guard !run.isEmpty else {
                sendResponse(fd: fd, status: 400, body: ["error": "Missing 'registration'"]); return
            }
            let ok = DispatchQueue.main.sync {
                MainActor.assumeIsolated { self.onCancelRegistration?(run) ?? false }
            }
            sendResponse(fd: fd, status: ok ? 200 : 404, body: ["ok": ok])

        case ("POST", "/subscriptions/forget"):
            guard isTrustedLocal else { sendResponse(fd: fd, status: 403, body: ["error": "Local only"]); return }
            let provider = (bodyJSON["provider"] as? String) ?? ""
            let profileID = bodyJSON["profileId"] as? String
            let ok = DispatchQueue.main.sync {
                self.onForgetSubscription?(provider, profileID) ?? false
            }
            sendResponse(fd: fd, status: ok ? 200 : 400, body: ["ok": ok])

        case ("GET", "/workspaces"):
            guard isTrustedLocal else { sendResponse(fd: fd, status: 403, body: ["error": "Local only"]); return }
            let ws = DispatchQueue.main.sync { self.onListWorkspaces?() ?? [] }
            sendResponse(fd: fd, status: 200, body: ["workspaces": ws])

        case ("GET", "/grid-layout"):
            guard isTrustedLocal else { sendResponse(fd: fd, status: 403, body: ["error": "Local only"]); return }
            let layout = DispatchQueue.main.sync { self.onGetGridLayout?() ?? ["cells": []] }
            sendResponse(fd: fd, status: 200, body: layout)

        case ("POST", "/grid-layout"):
            guard isTrustedLocal else { sendResponse(fd: fd, status: 403, body: ["error": "Local only"]); return }
            let ok = DispatchQueue.main.sync { self.onSetGridLayout?(bodyJSON) ?? false }
            sendResponse(fd: fd, status: ok ? 200 : 400, body: ["ok": ok])

        case ("GET", "/automations"):
            guard debugEnabled || isTrustedLocal else { sendResponse(fd: fd, status: 403, body: ["error": "Local only"]); return }
            let list = DispatchQueue.main.sync { self.onListAutomations?() ?? ["automations": [], "runs": []] }
            sendResponse(fd: fd, status: 200, body: list)

        case ("POST", "/automation-sources"):
            guard debugEnabled || isTrustedLocal else { sendResponse(fd: fd, status: 403, body: ["error": "Local only"]); return }
            // A GitHub / Linear round trip, bridged onto this request's thread.
            let sem = DispatchSemaphore(value: 0)
            var reply: [String: Any] = ["error": "timed out"]
            Task { @MainActor [weak self] in
                if let r = await self?.onAutomationSources?(bodyJSON) { reply = r }
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 60)
            sendResponse(fd: fd, status: reply["error"] == nil ? 200 : 400, body: reply)

        case ("POST", "/automations"):
            guard debugEnabled || isTrustedLocal else { sendResponse(fd: fd, status: 403, body: ["error": "Local only"]); return }
            let ok = DispatchQueue.main.sync { self.onUpsertAutomation?(bodyJSON) ?? false }
            sendResponse(fd: fd, status: ok ? 200 : 400, body: ["ok": ok])

        // Answer a pending decision prompt (fat client). The id names the
        // prompt (from /state's pendingPrompts); the body carries the chosen
        // button index.
        case ("POST", let p) where p.hasPrefix("/prompts/") && p.hasSuffix("/answer"):
            guard isTrustedLocal else { sendResponse(fd: fd, status: 403, body: ["error": "Local only"]); return }
            let id = String(p.dropFirst("/prompts/".count).dropLast("/answer".count))
            let choice = (bodyJSON["choice"] as? Int) ?? -1
            let ok = DispatchQueue.main.sync { self.onAnswerPrompt?(id, choice) ?? false }
            sendResponse(fd: fd, status: ok ? 200 : 404, body: ["ok": ok])

        case (_, let p) where p == "/debug/ui-shot" || p.hasPrefix("/debug/ui-shot?"):
            guard debugEnabled || isTrustedLocal else {
                sendResponse(fd: fd, status: 403, body: ["error": "Local only"])
                return
            }
            var pathParam = "/tmp/bromure-ui-shot.png"
            var whichParam = "unified"
            if let q = p.split(separator: "?", maxSplits: 1).dropFirst().first {
                for pair in q.split(separator: "&") {
                    let kv = pair.split(separator: "=", maxSplits: 1)
                    guard kv.count == 2 else { continue }
                    let v = kv[1].removingPercentEncoding ?? String(kv[1])
                    if kv.first == "path" { pathParam = v }
                    if kv.first == "which" { whichParam = v }
                }
            }
            let dump = DispatchQueue.main.sync { self.onUIShot?(pathParam, whichParam) ?? ["error": "no handler"] }
            sendResponse(fd: fd, status: 200, body: dump)

        case ("POST", "/debug/editor"):
            guard debugEnabled || isTrustedLocal else {
                sendResponse(fd: fd, status: 403, body: ["error": "Local only"])
                return
            }
            let r = DispatchQueue.main.sync { self.onEditorDebug?(bodyJSON) ?? ["error": "no handler"] }
            sendResponse(fd: fd, status: r["error"] == nil ? 200 : 400, body: r)

        case ("POST", "/debug/fatclient"):
            guard debugEnabled || isTrustedLocal else {
                sendResponse(fd: fd, status: 403, body: ["error": "Local only"])
                return
            }
            let r = DispatchQueue.main.sync { self.onFatClientDebug?(bodyJSON) ?? ["error": "no handler"] }
            sendResponse(fd: fd, status: r["error"] == nil ? 200 : 400, body: r)

        // Run the prompt-injection detectors on supplied text and return a
        // verdict — a test/introspection hook so the e2e suite can exercise
        // the real detection code (heuristic scanner + ONNX models) with
        // known good/bad data, without booting a VM. Gated behind the debug
        // flag like the other introspection endpoints.
        case ("POST", "/detect/prompt-injection"):
            guard debugEnabled else {
                sendResponse(fd: fd, status: 403, body: ["error": "Debug endpoints require BROMURE_DEBUG_CLAUDE"])
                return
            }
            let text = (bodyJSON["text"] as? String) ?? ""
            let kind = (bodyJSON["kind"] as? String) ?? "rules"
            sendResponse(fd: fd, status: 200, body: Self.runDetection(text: text, kind: kind))

        // docker-style VM control plane.
        case ("GET", "/vms"):
            let vms = DispatchQueue.main.sync { self.onListVMs?() ?? [] }
            sendResponse(fd: fd, status: 200, body: ["vms": vms + MachineLinkHub.shared.stateAdditions().vms])

        case ("POST", "/vms"):
            guard debugEnabled || isTrustedLocal else {
                sendResponse(fd: fd, status: 403, body: ["error": "Control endpoints require the local control socket"])
                return
            }
            let semaphore = DispatchSemaphore(value: 0)
            var result: [String: Any]?
            DispatchQueue.main.async {
                Task { @MainActor in
                    result = await self.onCreateVM?(bodyJSON)
                    semaphore.signal()
                }
            }
            semaphore.wait()
            if let info = result {
                // A handler that returns an `error` key is a clean refusal
                // (e.g. the workspace's local model is still downloading).
                if let err = info["error"] as? String {
                    sendResponse(fd: fd, status: info["notFound"] as? Bool == true ? 404 : 409, body: ["error": err])
                } else {
                    sendResponse(fd: fd, status: 201, body: info)
                }
            } else {
                sendResponse(fd: fd, status: 500, body: ["error": "Failed to create VM"])
            }

        // Remote access control plane (CLI `remote …`). Owner-only socket.
        case ("GET", "/remote"):
            guard isTrustedLocal else {
                sendResponse(fd: fd, status: 403, body: ["error": "Control endpoints require the local control socket"])
                return
            }
            let s = DispatchQueue.main.sync { self.onRemoteStatus?() ?? [:] }
            sendResponse(fd: fd, status: 200, body: s)

        case ("POST", "/remote"):
            guard isTrustedLocal else {
                sendResponse(fd: fd, status: 403, body: ["error": "Control endpoints require the local control socket"])
                return
            }
            let r = DispatchQueue.main.sync { self.onRemoteApply?(bodyJSON) ?? ["error": "unavailable"] }
            sendResponse(fd: fd, status: r["error"] == nil ? 200 : 400, body: r)

        // The AppleScript verbs (BromureAC.sdef) over the control socket:
        // {command: "get profile json", direct: "<name|id>", args: {key,
        // toValue, color}} → {result: "<what AppleScript would return>"}.
        // How the fat-client E2E suite drives a REMOTE app's scripting
        // surface through the SSH tunnel. Debug runs only.
        case ("POST", "/scripting"):
            guard isTrustedLocal, debugEnabled else {
                sendResponse(fd: fd, status: 403, body: ["error": "Scripting needs BROMURE_DEBUG_CLAUDE and the local control socket"])
                return
            }
            guard let command = bodyJSON["command"] as? String, !command.isEmpty else {
                sendResponse(fd: fd, status: 400, body: ["error": "command required"])
                return
            }
            let direct = bodyJSON["direct"]
            let args = bodyJSON["args"] as? [String: Any]
            let result = DispatchQueue.main.sync {
                ScriptCall(directParameter: direct, evaluatedArguments: args).run(command)
            }
            sendResponse(fd: fd, status: 200, body: ["result": result.map { "\($0)" } ?? ""])

        // Fat-client E2E: mint (POST) or end (DELETE) an app-generated SSH
        // login (RemoteTestLogin). Only when the app runs with
        // BROMURE_DEBUG_CLAUDE, and only over the owner's control socket —
        // the password is in the reply.
        case ("POST", "/remote/test-login"), ("DELETE", "/remote/test-login"):
            guard isTrustedLocal, debugEnabled else {
                sendResponse(fd: fd, status: 403, body: ["error": "Test logins need BROMURE_DEBUG_CLAUDE and the local control socket"])
                return
            }
            if method == "DELETE" {
                RemoteTestLogin.shared.clear()
                sendResponse(fd: fd, status: 200, body: ["ok": true])
                return
            }
            let c = RemoteTestLogin.shared.mint()
            var body = DispatchQueue.main.sync { self.onRemoteStatus?() ?? [:] }
            body["user"] = c.user
            body["password"] = c.password
            body.removeValue(forKey: "connect")
            sendResponse(fd: fd, status: 200, body: body)

        case ("POST", "/remote/keys"):
            guard isTrustedLocal else {
                sendResponse(fd: fd, status: 403, body: ["error": "Control endpoints require the local control socket"])
                return
            }
            let key = (bodyJSON["key"] as? String) ?? ""
            // Over the E2E test login, the key is the test login's: in
            // memory, under its name only, gone with it (RemoteTestLogin).
            if let testLoginUser {
                guard let fp = RemoteTestLogin.shared.addKey(key, user: testLoginUser) else {
                    sendResponse(fd: fd, status: 400, body: ["error": "Not a key for the current test login"])
                    return
                }
                sendResponse(fd: fd, status: 200, body: ["ok": true, "fingerprint": fp, "testLogin": true])
                return
            }
            let r = DispatchQueue.main.sync { self.onRemoteAddKey?(key) ?? ["error": "unavailable"] }
            sendResponse(fd: fd, status: r["error"] == nil ? 200 : 400, body: r)

        case (let m, let p) where m == "DELETE" && p.hasPrefix("/remote/keys/"):
            guard isTrustedLocal else {
                sendResponse(fd: fd, status: 403, body: ["error": "Control endpoints require the local control socket"])
                return
            }
            let sel = String(p.dropFirst("/remote/keys/".count)).removingPercentEncoding
                ?? String(p.dropFirst("/remote/keys/".count))
            let r = DispatchQueue.main.sync { self.onRemoteRemoveKey?(sel) ?? ["error": "unavailable"] }
            sendResponse(fd: fd, status: r["error"] == nil ? 200 : 400, body: r)

        // Coding board: GET /tasks lists, POST /tasks upserts a task doc,
        // POST /tasks/{id}/{start|send-back|merge|to-testing|comment} and
        // DELETE /tasks/{id} drive one task. CLI/E2E/fat-client surface.
        case ("GET", "/tasks"):
            guard debugEnabled || isTrustedLocal else { sendResponse(fd: fd, status: 403, body: ["error": "Local only"]); return }
            let list = DispatchQueue.main.sync { self.onListTasks?() ?? ["tasks": []] }
            sendResponse(fd: fd, status: 200, body: list)

        case ("POST", "/tasks"):
            guard debugEnabled || isTrustedLocal else { sendResponse(fd: fd, status: 403, body: ["error": "Local only"]); return }
            let ok = DispatchQueue.main.sync { self.onUpsertTask?(bodyJSON) ?? false }
            sendResponse(fd: fd, status: ok ? 200 : 400, body: ["ok": ok])

        case ("GET", let p) where p.hasPrefix("/tasks/") && p.hasSuffix("/transcript"):
            guard debugEnabled || isTrustedLocal else {
                sendResponse(fd: fd, status: 403, body: ["error": "Local only"]); return
            }
            let idStr = String(p.dropFirst("/tasks/".count).dropLast("/transcript".count))
                .removingPercentEncoding ?? ""
            guard let taskID = UUID(uuidString: idStr) else {
                sendResponse(fd: fd, status: 400, body: ["error": "Bad task id"]); return
            }
            // Async fetch (vsock or ext4) bridged onto this socket thread.
            let sem = DispatchSemaphore(value: 0)
            var b64: String?
            Task { @MainActor [weak self] in
                if let raw = await self?.onTaskTranscript?(taskID) {
                    b64 = Data(raw.utf8).base64EncodedString()
                }
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 90)
            if let b64 {
                sendResponse(fd: fd, status: 200, body: ["transcript": b64])
            } else {
                sendResponse(fd: fd, status: 404, body: ["error": "No transcript"])
            }

        case (let m, let p) where p.hasPrefix("/tasks/"):
            guard debugEnabled || isTrustedLocal else { sendResponse(fd: fd, status: 403, body: ["error": "Local only"]); return }
            let rest = String(p.dropFirst("/tasks/".count))
            let parts = rest.split(separator: "/", maxSplits: 1).map(String.init)
            guard let id = parts.first.flatMap({ $0.removingPercentEncoding })
                .flatMap(UUID.init(uuidString:)) else {
                sendResponse(fd: fd, status: 400, body: ["error": "Bad task id"]); return
            }
            let action = m == "DELETE" ? "delete" : (parts.count > 1 ? parts[1] : "")
            if action == "answer", let answer = onTaskAnswer {
                sendResponse(fd: fd, status: 200, body: Self.awaitTaskAnswer(answer, id: id, body: bodyJSON))
                return
            }
            let r = DispatchQueue.main.sync {
                self.onTaskCommand?(id, action, bodyJSON) ?? ["error": "no handler"]
            }
            sendResponse(fd: fd, status: r["error"] == nil ? 200 : 400, body: r)

        // Agent sessions (the sessions-first home, over the wire):
        // POST /sessions/start {profile, tool, cwd?, cloneURL?, message?}
        // POST /sessions/{id}/{resume|close|rename|forget} (resume: {message?},
        // rename: {title}) and GET /sessions/{id}/transcript (base64 JSONL —
        // the server's local copy, or the live file when the machine is up).
        case ("GET", let p) where p.hasPrefix("/agent-sessions/") && p.hasSuffix("/transcript"):
            guard debugEnabled || isTrustedLocal else {
                sendResponse(fd: fd, status: 403, body: ["error": "Local only"]); return
            }
            let idStr = String(p.dropFirst("/agent-sessions/".count).dropLast("/transcript".count))
                .removingPercentEncoding ?? ""
            guard let sid = UUID(uuidString: idStr) else {
                sendResponse(fd: fd, status: 400, body: ["error": "Bad session id"]); return
            }
            let sem = DispatchSemaphore(value: 0)
            var b64: String?
            Task { @MainActor [weak self] in
                if let data = await self?.onAgentSessionTranscript?(sid) { b64 = data.base64EncodedString() }
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 90)
            if let b64 {
                sendResponse(fd: fd, status: 200, body: ["transcript": b64])
            } else {
                sendResponse(fd: fd, status: 404, body: ["error": "No transcript"])
            }

        // Delegations across hosts. A fat client's own session asks one of
        // ours: POST /delegations/request {to, text, parent_session,
        // parent_label, parent_host} → {id}; then POST /delegations/{id}/
        // {files|send|answer|steer|close|cancel|read|noticed}, and
        // GET /delegations/{id}/file?path=&offset=&length= for what the
        // peer attached (a chunk: {data, size, eof}).
        case ("POST", "/delegations/request"):
            guard debugEnabled || isTrustedLocal else { sendResponse(fd: fd, status: 403, body: ["error": "Local only"]); return }
            let sem = DispatchSemaphore(value: 0)
            var r: [String: Any] = ["error": "no handler"]
            Task { @MainActor [weak self] in
                if let h = self?.onDelegationRequest { r = await h(bodyJSON) }
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 120)
            sendResponse(fd: fd, status: r["error"] == nil ? 200 : 400, body: r)

        case ("GET", let p) where p.hasPrefix("/delegations/") && p.contains("/file"):
            guard debugEnabled || isTrustedLocal else { sendResponse(fd: fd, status: 403, body: ["error": "Local only"]); return }
            let parts = p.split(separator: "?", maxSplits: 1).map(String.init)
            let idStr = String(parts[0].dropFirst("/delegations/".count)).split(separator: "/").first.map(String.init) ?? ""
            var query: [String: String] = [:]
            if parts.count > 1 {
                for kv in parts[1].split(separator: "&") {
                    let pair = kv.split(separator: "=", maxSplits: 1).map(String.init)
                    if pair.count == 2 { query[pair[0]] = pair[1].removingPercentEncoding ?? pair[1] }
                }
            }
            guard let did = UUID(uuidString: idStr), let filePath = query["path"], !filePath.isEmpty else {
                sendResponse(fd: fd, status: 400, body: ["error": "Bad delegation id or path"]); return
            }
            let offset = Int64(query["offset"] ?? "0") ?? 0
            let length = Int(query["length"] ?? "4194304") ?? 4_194_304
            let sem = DispatchSemaphore(value: 0)
            var r: [String: Any] = ["error": "no handler"]
            Task { @MainActor [weak self] in
                if let h = self?.onDelegationFile { r = await h(did, filePath, offset, length) }
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 120)
            sendResponse(fd: fd, status: r["error"] == nil ? 200 : 400, body: r)

        case ("GET", let p) where p.hasPrefix("/delegations/") && !p.dropFirst("/delegations/".count).contains("/"):
            // The whole record: /state carries a finished one summarized.
            guard debugEnabled || isTrustedLocal else { sendResponse(fd: fd, status: 403, body: ["error": "Local only"]); return }
            let idStr = String(p.dropFirst("/delegations/".count)).split(separator: "?").first.map(String.init) ?? ""
            guard let did = idStr.removingPercentEncoding.flatMap(UUID.init(uuidString:)) else {
                sendResponse(fd: fd, status: 400, body: ["error": "Bad delegation id"]); return
            }
            var d: [String: Any]?
            DispatchQueue.main.sync { d = self.onGetDelegation?(did) }
            if let d { sendResponse(fd: fd, status: 200, body: d) }
            else { sendResponse(fd: fd, status: 404, body: ["error": "No such delegation"]) }

        case ("POST", let p) where p.hasPrefix("/delegations/"):
            guard debugEnabled || isTrustedLocal else { sendResponse(fd: fd, status: 403, body: ["error": "Local only"]); return }
            let rest = String(p.dropFirst("/delegations/".count))
            let parts = rest.split(separator: "/", maxSplits: 1).map(String.init)
            guard let did = parts.first.flatMap({ $0.removingPercentEncoding }).flatMap(UUID.init(uuidString:)),
                  parts.count > 1 else {
                sendResponse(fd: fd, status: 400, body: ["error": "Bad delegation id or action"]); return
            }
            let sem = DispatchSemaphore(value: 0)
            var r: [String: Any] = ["error": "no handler"]
            Task { @MainActor [weak self] in
                if let h = self?.onDelegationCommand { r = await h(did, parts[1], bodyJSON) }
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 240)
            sendResponse(fd: fd, status: r["error"] == nil ? 200 : 400, body: r)

        case ("POST", "/agent-sessions/git-state"):
            // {id} → {repo, branch?}: is the session's folder a git
            // repository (the new-worktree sheet offers `git init` if not).
            // 404 when the machine can't be asked.
            guard debugEnabled || isTrustedLocal else { sendResponse(fd: fd, status: 403, body: ["error": "Local only"]); return }
            guard let sid = (bodyJSON["id"] as? String).flatMap(UUID.init(uuidString:)) else {
                sendResponse(fd: fd, status: 400, body: ["error": "id required"]); return
            }
            let sem = DispatchSemaphore(value: 0)
            var st: GitFolderState?
            Task { @MainActor [weak self] in
                st = await self?.onAgentSessionGitState?(sid)
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 30)
            if let st {
                sendResponse(fd: fd, status: 200, body: st.json)
            } else {
                sendResponse(fd: fd, status: 404, body: ["error": "The machine can't be asked right now"])
            }

        case ("POST", "/agent-sessions/folders"):
            // {profile, path} → {folders: [name…]}: what the new-session
            // browser walks; 404 when the machine can't be read right now.
            guard debugEnabled || isTrustedLocal else { sendResponse(fd: fd, status: 403, body: ["error": "Local only"]); return }
            guard let profileKey = bodyJSON["profile"] as? String, !profileKey.isEmpty else {
                sendResponse(fd: fd, status: 400, body: ["error": "profile required"]); return
            }
            let path = bodyJSON["path"] as? String ?? "~"
            let sem = DispatchSemaphore(value: 0)
            var folders: [String]?
            Task { @MainActor [weak self] in
                folders = await self?.onAgentSessionFolders?(profileKey, path)
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 30)
            if let folders {
                sendResponse(fd: fd, status: 200, body: ["folders": folders])
            } else {
                sendResponse(fd: fd, status: 404, body: ["error": "The machine's folders can't be read right now"])
            }

        case ("GET", let p) where p.hasPrefix("/agent-sessions/") && p.hasSuffix("/pending"):
            // What a session is waiting on: {question?, options?, screen}.
            guard debugEnabled || isTrustedLocal else { sendResponse(fd: fd, status: 403, body: ["error": "Local only"]); return }
            let idStr = String(p.dropFirst("/agent-sessions/".count).dropLast("/pending".count))
                .removingPercentEncoding ?? ""
            guard let sid = UUID(uuidString: idStr) else {
                sendResponse(fd: fd, status: 400, body: ["error": "Bad session id"]); return
            }
            let sem = DispatchSemaphore(value: 0)
            var r: [String: Any]?
            Task { @MainActor [weak self] in
                r = await self?.onAgentSessionPending?(sid)
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 60)
            if let r { sendResponse(fd: fd, status: 200, body: r) }
            else { sendResponse(fd: fd, status: 404, body: ["error": "Unknown session"]) }

        case ("POST", "/agent-sessions/worktree-open"), ("POST", "/agent-sessions/worktree-discard"):
            // A machine's Branches window over a fat client: pick a
            // left-behind branch up in a session, or throw it away.
            guard debugEnabled || isTrustedLocal else { sendResponse(fd: fd, status: 403, body: ["error": "Local only"]); return }
            let action = String(path.dropFirst("/agent-sessions/".count))
            let r = DispatchQueue.main.sync {
                self.onAgentSessionCommand?(nil, action, bodyJSON) ?? ["error": "no handler"]
            }
            sendResponse(fd: fd, status: r["error"] == nil ? 200 : 400, body: r)

        case ("POST", "/agent-sessions/switchboard"):
            guard debugEnabled || isTrustedLocal else { sendResponse(fd: fd, status: 403, body: ["error": "Local only"]); return }
            let r = DispatchQueue.main.sync {
                self.onAgentSessionCommand?(nil, "switchboard", bodyJSON) ?? ["error": "no handler"]
            }
            sendResponse(fd: fd, status: r["error"] == nil ? 200 : 400, body: r)

        case ("POST", "/instruction-presets"):
            guard debugEnabled || isTrustedLocal else { sendResponse(fd: fd, status: 403, body: ["error": "Local only"]); return }
            guard let list = bodyJSON["presets"] as? [[String: Any]] else {
                sendResponse(fd: fd, status: 400, body: ["error": "presets required"]); return
            }
            DispatchQueue.main.sync { self.onSetInstructionPresets?(list) }
            sendResponse(fd: fd, status: 200, body: ["ok": true])

        case ("POST", "/agent-sessions/start"):
            guard debugEnabled || isTrustedLocal else { sendResponse(fd: fd, status: 403, body: ["error": "Local only"]); return }
            let r = DispatchQueue.main.sync {
                self.onAgentSessionCommand?(nil, "start", bodyJSON) ?? ["error": "no handler"]
            }
            sendResponse(fd: fd, status: r["error"] == nil ? 200 : 400, body: r)

        // Rooms: POST /agent-rooms/{create|move|group} and
        // /agent-rooms/{id}/{rename|color|layout|delete|switchboard}.
        case ("POST", let p) where p.hasPrefix("/agent-rooms/"):
            guard debugEnabled || isTrustedLocal else { sendResponse(fd: fd, status: 403, body: ["error": "Local only"]); return }
            let parts = String(p.dropFirst("/agent-rooms/".count))
                .split(separator: "/", maxSplits: 1).map { String($0).removingPercentEncoding ?? String($0) }
            let id = parts.count > 1 ? UUID(uuidString: parts[0]) : nil
            guard let action = parts.last, parts.count == 1 || id != nil else {
                sendResponse(fd: fd, status: 400, body: ["error": "Bad room id or action"]); return
            }
            let r = DispatchQueue.main.sync {
                self.onAgentRoomCommand?(id, action, bodyJSON) ?? ["error": "no handler"]
            }
            sendResponse(fd: fd, status: r["error"] == nil ? 200 : 400, body: r)

        case ("POST", let p) where p.hasPrefix("/agent-sessions/"):
            guard debugEnabled || isTrustedLocal else { sendResponse(fd: fd, status: 403, body: ["error": "Local only"]); return }
            let rest = String(p.dropFirst("/agent-sessions/".count))
            let parts = rest.split(separator: "/", maxSplits: 1).map(String.init)
            guard let sid = parts.first.flatMap({ $0.removingPercentEncoding })
                .flatMap(UUID.init(uuidString:)), parts.count > 1 else {
                sendResponse(fd: fd, status: 400, body: ["error": "Bad session id or action"]); return
            }
            // "send" waits for the typing (whether it went in, was refused,
            // or waits for a busy prompt): async, the reply once it's known.
            if parts[1] == "send", let send = onAgentSessionSend {
                let semaphore = DispatchSemaphore(value: 0)
                var r: [String: Any] = ["error": "not handled"]
                DispatchQueue.main.async {
                    Task { @MainActor in
                        r = await send(sid, bodyJSON)
                        semaphore.signal()
                    }
                }
                semaphore.wait()
                sendResponse(fd: fd, status: SwitchboardEngine.httpStatus(r), body: r)
                return
            }
            let r = DispatchQueue.main.sync {
                self.onAgentSessionCommand?(sid, parts[1], bodyJSON) ?? ["error": "no handler"]
            }
            // (`send-status` for a send still pending: 202, as the send was.)
            sendResponse(fd: fd, status: SwitchboardEngine.httpStatus(r), body: r)

        // Fat-client automation RUN actions (id is a run id, not an
        // automation id): POST /automation-runs/{id}/acknowledge dismisses a
        // failed/blocked run from the board's Needs Attention column;
        // POST /automation-runs/{id}/run-anyway fires a blocked run's event
        // without the injection screen (the user's choice, on the board);
        // GET /automation-runs/{id}/transcript returns the archived Claude
        // transcript (base64) so a fat client can render the native view.
        case (let m, let p) where p.hasPrefix("/automation-runs/"):
            guard debugEnabled || isTrustedLocal else { sendResponse(fd: fd, status: 403, body: ["error": "Local only"]); return }
            let rest = String(p.dropFirst("/automation-runs/".count))
            let parts = rest.split(separator: "/", maxSplits: 1).map(String.init)
            let idStr = parts.first.flatMap { $0.removingPercentEncoding } ?? ""
            let action = parts.count > 1 ? parts[1] : ""
            guard let runID = UUID(uuidString: idStr) else {
                sendResponse(fd: fd, status: 400, body: ["error": "Bad run id"]); return
            }
            switch (m, action) {
            case ("POST", "acknowledge"):
                let ok = DispatchQueue.main.sync { self.onAcknowledgeRun?(runID) ?? false }
                sendResponse(fd: fd, status: ok ? 200 : 404, body: ["ok": ok])
            case ("POST", "run-anyway"):
                let ok = DispatchQueue.main.sync { self.onRunAnywayRun?(runID) ?? false }
                sendResponse(fd: fd, status: ok ? 200 : 404, body: ["ok": ok])
            case ("GET", "transcript"):
                guard let data = try? Data(
                    contentsOf: AutomationRunArchive.transcriptURL(for: runID)) else {
                    sendResponse(fd: fd, status: 404, body: ["error": "No transcript"]); return
                }
                sendResponse(fd: fd, status: 200,
                             body: ["transcript": data.base64EncodedString()])
            default:
                sendResponse(fd: fd, status: 404, body: ["error": "Not found", "path": path])
            }

        // Repository watches + findings (fat client, debug hooks).
        case (let m, let p) where p == "/watches" || p.hasPrefix("/watches/")
                || p.hasPrefix("/findings/"):
            guard debugEnabled || isTrustedLocal else { sendResponse(fd: fd, status: 403, body: ["error": "Local only"]); return }
            let sub = String(p.dropFirst())
            let semaphore = DispatchSemaphore(value: 0)
            var result: [String: Any] = ["error": "not handled"]
            DispatchQueue.main.async {
                Task { @MainActor in
                    result = await self.onWatchesCommand?(m, sub, bodyJSON) ?? ["error": "not handled"]
                    semaphore.signal()
                }
            }
            semaphore.wait()
            sendResponse(fd: fd, status: result["error"] == nil ? 200 : 400, body: result)

        // Fat-client automation edits: DELETE /automations/{id},
        // POST /automations/{id}/run, POST /automations/{id}/toggle.
        case (let m, let p) where p.hasPrefix("/automations/"):
            guard debugEnabled || isTrustedLocal else { sendResponse(fd: fd, status: 403, body: ["error": "Local only"]); return }
            let rest = String(p.dropFirst("/automations/".count))
            let parts = rest.split(separator: "/", maxSplits: 1).map(String.init)
            let id = parts.first.flatMap { $0.removingPercentEncoding } ?? ""
            let action = parts.count > 1 ? parts[1] : ""
            let ok: Bool
            switch (m, action) {
            case ("DELETE", ""):     ok = DispatchQueue.main.sync { self.onDeleteAutomation?(id) ?? false }
            case ("POST", "run"):    ok = DispatchQueue.main.sync { self.onRunAutomation?(id) ?? false }
            case ("POST", "toggle"): ok = DispatchQueue.main.sync { self.onToggleAutomation?(id) ?? false }
            default:
                sendResponse(fd: fd, status: 404, body: ["error": "Not found", "path": path]); return
            }
            sendResponse(fd: fd, status: ok ? 200 : 400, body: ["ok": ok])

        case ("GET", "/k8s"):
            guard debugEnabled || isTrustedLocal else { sendResponse(fd: fd, status: 403, body: ["error": "Local only"]); return }
            let list = DispatchQueue.main.sync { self.onListKubeClusters?() ?? ["clusters": [], "status": [:]] }
            sendResponse(fd: fd, status: 200, body: list)

        case ("POST", "/k8s"):
            guard debugEnabled || isTrustedLocal else { sendResponse(fd: fd, status: 403, body: ["error": "Local only"]); return }
            var doc = bodyJSON
            if doc["action"] == nil { doc["action"] = "create" }
            let result = DispatchQueue.main.sync { self.onKubeCommand?(nil, doc) } ?? ["ok": false, "error": "unavailable"]
            let ok = (result["ok"] as? Bool) ?? false
            sendResponse(fd: fd, status: ok ? 200 : 400, body: result)

        // POST /k8s/{id}/{action} (fat-client cluster verbs).
        case (let m, let p) where p.hasPrefix("/k8s/"):
            guard debugEnabled || isTrustedLocal else { sendResponse(fd: fd, status: 403, body: ["error": "Local only"]); return }
            let rest = String(p.dropFirst("/k8s/".count))
            let parts = rest.split(separator: "/", maxSplits: 1).map(String.init)
            let id = parts.first.flatMap { $0.removingPercentEncoding } ?? ""
            var doc = bodyJSON
            if parts.count > 1, !parts[1].isEmpty { doc["action"] = parts[1] }
            if m == "DELETE" { doc["action"] = "delete" }
            guard m == "POST" || m == "DELETE" else {
                sendResponse(fd: fd, status: 405, body: ["error": "Method not allowed"]); return
            }
            let result = DispatchQueue.main.sync { self.onKubeCommand?(id, doc) } ?? ["ok": false, "error": "unavailable"]
            let ok = (result["ok"] as? Bool) ?? false
            sendResponse(fd: fd, status: ok ? 200 : 400, body: result)

        case ("POST", "/connector"):
            guard isTrustedLocal else { sendResponse(fd: fd, status: 403, body: ["error": "Local only"]); return }
            let result = DispatchQueue.main.sync { self.onConnectorCommand?(bodyJSON) } ?? ["ok": false, "error": "unavailable"]
            sendResponse(fd: fd, status: (result["ok"] as? Bool) == true ? 200 : 400, body: result)

        case ("POST", "/registries"):
            guard debugEnabled || isTrustedLocal else { sendResponse(fd: fd, status: 403, body: ["error": "Local only"]); return }
            var doc = bodyJSON
            if doc["action"] == nil { doc["action"] = "create" }
            let result = DispatchQueue.main.sync { self.onRegistryCommand?(nil, doc) } ?? ["ok": false, "error": "unavailable"]
            sendResponse(fd: fd, status: (result["ok"] as? Bool) == true ? 200 : 400, body: result)

        case (let m, let p) where p.hasPrefix("/registries/"):
            guard debugEnabled || isTrustedLocal else { sendResponse(fd: fd, status: 403, body: ["error": "Local only"]); return }
            let rest = String(p.dropFirst("/registries/".count))
            let parts = rest.split(separator: "/", maxSplits: 1).map(String.init)
            let id = parts.first.flatMap { $0.removingPercentEncoding } ?? ""
            var doc = bodyJSON
            if parts.count > 1, !parts[1].isEmpty { doc["action"] = parts[1] }
            if m == "DELETE" { doc["action"] = "delete" }
            guard m == "POST" || m == "DELETE" else {
                sendResponse(fd: fd, status: 405, body: ["error": "Method not allowed"]); return
            }
            let result = DispatchQueue.main.sync { self.onRegistryCommand?(id, doc) } ?? ["ok": false, "error": "unavailable"]
            sendResponse(fd: fd, status: (result["ok"] as? Bool) == true ? 200 : 400, body: result)

        case (let m, let p) where p.hasPrefix("/vms/"):
            handleVMRoute(fd: fd, method: m, path: p, bodyJSON: bodyJSON)

        case (let m, let p) where p.hasPrefix("/profiles/"):
            handleProfileRoute(fd: fd, method: m, path: p, bodyJSON: bodyJSON)

        case (let m, let p) where p == "/trace" || p.hasPrefix("/trace?") || p.hasPrefix("/trace/"):
            handleTraceRoute(fd: fd, method: m, path: p)

        // /sessions/{id} and /sessions/{id}/exec
        case (let m, let p) where p.hasPrefix("/sessions/"):
            handleSessionRoute(fd: fd, method: m, path: p, bodyJSON: bodyJSON)

        default:
            sendResponse(fd: fd, status: 404, body: ["error": "Not found", "path": path])
        }
    }

    /// Run the real prompt-injection detectors on `text` and return a verdict.
    /// `kind == "source"` → PromptGuard (tool_result injection). Otherwise the
    /// rogue-instruction detectors: the deterministic `RulesFileScanner`
    /// heuristics (always available) plus the fine-tuned ModernBERT model when
    /// installed. `modelInstalled` lets the caller distinguish "model said no"
    /// from "model not downloaded".
    private static func runDetection(text: String, kind: String) -> [String: Any] {
        // Box so the semaphore-bridged Task can write the async result without
        // a concurrent-capture warning on a bare local var.
        final class Box: @unchecked Sendable { var hit = false }

        if kind == "source" {
            let installed = PromptInjectionModels.isInstalled(.promptGuard)
            let box = Box()
            let sem = DispatchSemaphore(value: 0)
            Task.detached {
                box.hit = await PromptInjectionClassifier.shared
                    .detect(spans: [(id: "test", content: text)]) != nil
                sem.signal()
            }
            sem.wait()
            return ["detector": "source", "flagged": box.hit, "modelInstalled": installed]
        }

        // rules: deterministic heuristics + ModernBERT (if installed).
        let findings = RulesFileScanner.scanHiddenUnicode(text)
            + RulesFileScanner.scanInstructionContent(text)
        let heuristicHigh = findings.contains { $0.severity == .high }
        let installed = PromptInjectionModels.isInstalled(.claudeMdGuard)
        let box = Box()
        if installed {
            let sem = DispatchSemaphore(value: 0)
            Task.detached {
                box.hit = await PromptInjectionClassifier.claudeMd
                    .detect(spans: [(id: "test", content: text)]) != nil
                sem.signal()
            }
            sem.wait()
        }
        return [
            "detector": "rules",
            "flagged": heuristicHigh || box.hit,
            "heuristicHigh": heuristicHigh,
            "signals": findings.map { $0.signal },
            "modelFlagged": box.hit,
            "modelInstalled": installed,
        ]
    }

    private func handleSessionRoute(fd: Int32, method: String, path: String, bodyJSON: [String: Any]) {
        let rest = String(path.dropFirst("/sessions/".count))
        if rest.hasSuffix("/worktree") {
            guard debugEnabled || isTrustedLocal else {
                sendResponse(fd: fd, status: 403, body: ["error": "Control endpoints require the local control socket"])
                return
            }
            guard method == "POST" else {
                sendResponse(fd: fd, status: 405, body: ["error": "Method not allowed"])
                return
            }
            let id = String(rest.dropLast("/worktree".count))
            let action = bodyJSON["action"] as? String ?? ""
            let args = (bodyJSON["args"] as? [Any])?.compactMap { $0 as? String } ?? []
            let ok = DispatchQueue.main.sync { self.onWorktreeCommand?(id, action, args) ?? false }
            sendResponse(fd: fd, status: ok ? 200 : 400,
                         body: ok ? ["ok": true] : ["ok": false, "error": "unknown session or bad action"])
            return
        }
        if rest.hasSuffix("/tab") {
            guard debugEnabled || isTrustedLocal else {
                sendResponse(fd: fd, status: 403, body: ["error": "Control endpoints require the local control socket"])
                return
            }
            guard method == "POST" else {
                sendResponse(fd: fd, status: 405, body: ["error": "Method not allowed"])
                return
            }
            let id = String(rest.dropLast("/tab".count))
            let action = bodyJSON["action"] as? String ?? "new"
            let index = (bodyJSON["index"] as? Int) ?? Int(bodyJSON["index"] as? String ?? "") ?? 0
            let ok = DispatchQueue.main.sync { self.onTabCommand?(id, action, index) ?? false }
            sendResponse(fd: fd, status: ok ? 200 : 400,
                         body: ok ? ["ok": true] : ["ok": false, "error": "unknown session or bad action"])
            return
        }
        if rest.hasSuffix("/exec") {
            guard debugEnabled || isTrustedLocal else {
                sendResponse(fd: fd, status: 403, body: ["error": "Debug endpoints require BROMURE_DEBUG_CLAUDE"])
                return
            }
            guard method == "POST" else {
                sendResponse(fd: fd, status: 405, body: ["error": "Method not allowed"])
                return
            }
            let id = String(rest.dropLast("/exec".count))
            handleExec(fd: fd, profileID: id, bodyJSON: bodyJSON)
            return
        }

        // /sessions/{id}
        let id = rest
        switch method {
        case "GET":
            let sessions = DispatchQueue.main.sync { self.onListSessions?() ?? [] }
            if let s = sessions.first(where: { $0.profileID == id || $0.profileName == id }) {
                sendResponse(fd: fd, status: 200, body: s.toDict())
            } else {
                sendResponse(fd: fd, status: 404, body: ["error": "Session not found"])
            }
        case "DELETE":
            let semaphore = DispatchSemaphore(value: 0)
            var ok = false
            DispatchQueue.main.async {
                Task { @MainActor in
                    ok = await self.onDestroySession?(id) ?? false
                    semaphore.signal()
                }
            }
            semaphore.wait()
            if ok {
                sendResponse(fd: fd, status: 200, body: ["status": "closed"])
            } else {
                sendResponse(fd: fd, status: 404, body: ["error": "Session not found"])
            }
        default:
            sendResponse(fd: fd, status: 405, body: ["error": "Method not allowed"])
        }
    }

    private func handleVMRoute(fd: Int32, method: String, path: String, bodyJSON: [String: Any]) {
        guard debugEnabled || isTrustedLocal else {
            sendResponse(fd: fd, status: 403, body: ["error": "Control endpoints require the local control socket"])
            return
        }
        // Strip any query string; params come from the JSON body.
        let noQuery = path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? path
        let rest = String(noQuery.dropFirst("/vms/".count))
        // The id/name is a single percent-encoded path segment (so names with
        // spaces survive the request line) — decode it before resolving.
        func decode(_ s: String) -> String { s.removingPercentEncoding ?? s }

        if rest.hasSuffix("/exec") {
            guard method == "POST" else {
                sendResponse(fd: fd, status: 405, body: ["error": "Method not allowed"]); return
            }
            handleExec(fd: fd, profileID: decode(String(rest.dropLast("/exec".count))), bodyJSON: bodyJSON)
            return
        }
        if rest.hasSuffix("/file") {
            guard method == "POST" else {
                sendResponse(fd: fd, status: 405, body: ["error": "Method not allowed"]); return
            }
            let id = decode(String(rest.dropLast("/file".count)))
            let op = (bodyJSON["op"] as? [String: Any]) ?? [:]
            let timeout = (bodyJSON["timeout"] as? Int) ?? 30
            if debugEnabled {
                // What actually reached the guest-op layer: an empty op / blank
                // path here (with the body log above quiet) means the op itself
                // was dropped, not the body truncated.
                let dataLen = (op["data"] as? String)?.count ?? 0
                NSLog("[ac-http] /file op=%@ path=%@ dataB64=%d",
                      (op["op"] as? String) ?? "<none>",
                      (op["path"] as? String) ?? "<none>", dataLen)
            }
            let semaphore = DispatchSemaphore(value: 0)
            var result: [String: Any] = ["error": "not handled"]
            DispatchQueue.main.async {
                Task { @MainActor in
                    result = await self.onGuestFileOp?(id, op, timeout) ?? ["error": "not handled"]
                    semaphore.signal()
                }
            }
            semaphore.wait()
            sendResponse(fd: fd, status: result["error"] == nil ? 200 : 409, body: result)
            return
        }
        if rest.hasSuffix("/docker") {
            guard method == "POST" else {
                sendResponse(fd: fd, status: 405, body: ["error": "Method not allowed"]); return
            }
            let id = decode(String(rest.dropLast("/docker".count)))
            let result = DispatchQueue.main.sync { self.onDockerCommand?(id, bodyJSON) }
                ?? ["ok": false, "error": "unavailable"]
            let ok = (result["ok"] as? Bool) ?? false
            sendResponse(fd: fd, status: ok ? 200 : 409, body: result)
            return
        }
        if rest.hasSuffix("/attach") {
            guard method == "POST" else {
                sendResponse(fd: fd, status: 405, body: ["error": "Method not allowed"]); return
            }
            let id = decode(String(rest.dropLast("/attach".count)))
            let semaphore = DispatchSemaphore(value: 0)
            var ok = false
            DispatchQueue.main.async {
                Task { @MainActor in ok = await self.onAttachVM?(id) ?? false; semaphore.signal() }
            }
            semaphore.wait()
            sendResponse(fd: fd, status: ok ? 200 : 404,
                         body: ok ? ["status": "attached"] : ["error": "VM not found"])
            return
        }
        if rest.hasSuffix("/checkpoints") {
            guard method == "GET" else {
                sendResponse(fd: fd, status: 405, body: ["error": "Method not allowed"]); return
            }
            let id = decode(String(rest.dropLast("/checkpoints".count)))
            let list = DispatchQueue.main.sync { self.onListCheckpoints?(id) ?? [] }
            sendResponse(fd: fd, status: 200, body: ["checkpoints": list])
            return
        }
        if rest.hasSuffix("/revert") {
            guard method == "POST" else {
                sendResponse(fd: fd, status: 405, body: ["error": "Method not allowed"]); return
            }
            let id = decode(String(rest.dropLast("/revert".count)))
            let cp = (bodyJSON["checkpoint"] as? String) ?? ""
            let target = (bodyJSON["target"] as? String) ?? "disk"
            let semaphore = DispatchSemaphore(value: 0)
            var result: [String: Any] = ["error": "not handled"]
            DispatchQueue.main.async {
                Task { @MainActor in
                    result = await self.onRevertCheckpoint?(id, cp, target) ?? ["error": "not handled"]
                    semaphore.signal()
                }
            }
            semaphore.wait()
            sendResponse(fd: fd, status: result["error"] == nil ? 200 : 400, body: result)
            return
        }
        if rest.hasSuffix("/reboot") {
            guard method == "POST" else {
                sendResponse(fd: fd, status: 405, body: ["error": "Method not allowed"]); return
            }
            let id = decode(String(rest.dropLast("/reboot".count)))
            let mode = (bodyJSON["mode"] as? String) ?? "soft"
            let semaphore = DispatchSemaphore(value: 0)
            var result: [String: Any] = ["ok": false, "error": "not handled"]
            DispatchQueue.main.async {
                Task { @MainActor in
                    result = await self.onRebootVM?(id, mode) ?? ["ok": false, "error": "not handled"]
                    semaphore.signal()
                }
            }
            semaphore.wait()
            let ok = (result["ok"] as? Bool) ?? false
            sendResponse(fd: fd, status: ok ? 200 : 409, body: result)
            return
        }
        if rest.hasSuffix("/fusion") {
            guard method == "POST" else {
                sendResponse(fd: fd, status: 405, body: ["error": "Method not allowed"]); return
            }
            let id = decode(String(rest.dropLast("/fusion".count)))
            let engaged = (bodyJSON["engaged"] as? Bool) ?? false
            let result = DispatchQueue.main.sync { self.onSetFusion?(id, engaged) }
                ?? ["ok": false, "error": "unavailable"]
            let ok = (result["ok"] as? Bool) ?? false
            sendResponse(fd: fd, status: ok ? 200 : 409, body: result)
            return
        }
        if rest.hasSuffix("/routing") {
            guard method == "POST" else {
                sendResponse(fd: fd, status: 405, body: ["error": "Method not allowed"]); return
            }
            let id = decode(String(rest.dropLast("/routing".count)))
            let mode = (bodyJSON["mode"] as? String) ?? "cloud"
            let result = DispatchQueue.main.sync { self.onSetRouting?(id, mode) }
                ?? ["ok": false, "error": "unavailable"]
            let ok = (result["ok"] as? Bool) ?? false
            sendResponse(fd: fd, status: ok ? 200 : 409, body: result)
            return
        }
        if rest.hasSuffix("/model") {
            guard method == "POST" else {
                sendResponse(fd: fd, status: 405, body: ["error": "Method not allowed"]); return
            }
            let id = decode(String(rest.dropLast("/model".count)))
            let modelID = (bodyJSON["modelID"] as? String) ?? ""
            let result = DispatchQueue.main.sync { self.onSetModel?(id, modelID) }
                ?? ["ok": false, "error": "unavailable"]
            let ok = (result["ok"] as? Bool) ?? false
            sendResponse(fd: fd, status: ok ? 200 : 409, body: result)
            return
        }
        // /vms/{id}
        let id = decode(rest)
        switch method {
        case "DELETE":
            let action = (bodyJSON["action"] as? String) ?? "shutdown"
            let semaphore = DispatchSemaphore(value: 0)
            var result: (found: Bool, refusal: String?) = (false, nil)
            DispatchQueue.main.async {
                Task { @MainActor in
                    result = await self.onStopVM?(id, action) ?? (false, nil)
                    semaphore.signal()
                }
            }
            semaphore.wait()
            if !result.found {
                sendResponse(fd: fd, status: 404, body: ["error": "VM not found"])
            } else if let refusal = result.refusal {
                // A suspend refused for lack of disk space: still running.
                sendResponse(fd: fd, status: 409, body: ["error": refusal])
            } else {
                sendResponse(fd: fd, status: 200, body: ["status": "stopped"])
            }
        case "GET":
            let vms = DispatchQueue.main.sync { self.onListVMs?() ?? [] }
            if let vm = vms.first(where: {
                ($0["id"] as? String) == id || ($0["shortId"] as? String) == id
                    || ($0["name"] as? String) == id
            }) {
                sendResponse(fd: fd, status: 200, body: vm)
            } else {
                sendResponse(fd: fd, status: 404, body: ["error": "VM not found"])
            }
        default:
            sendResponse(fd: fd, status: 405, body: ["error": "Method not allowed"])
        }
    }

    private func handleTraceRoute(fd: Int32, method: String, path: String) {
        guard debugEnabled || isTrustedLocal else {
            sendResponse(fd: fd, status: 403, body: ["error": "Control endpoints require the local control socket"])
            return
        }
        // Split "/path?a=b&c=d" into the bare path + a decoded query map.
        let bare: String
        var query: [String: String] = [:]
        if let qIdx = path.firstIndex(of: "?") {
            bare = String(path[..<qIdx])
            for pair in path[path.index(after: qIdx)...].split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1)
                if kv.count == 2 {
                    query[String(kv[0])] = String(kv[1]).removingPercentEncoding ?? String(kv[1])
                }
            }
        } else {
            bare = path
        }
        let profileKey = query["profile"]

        // Fat-client Trace Inspector back-channel: full records + decrypted bodies.
        switch bare {
        case "/trace/records":
            guard method == "GET" else {
                sendResponse(fd: fd, status: 405, body: ["error": "Method not allowed"]); return
            }
            let recs = DispatchQueue.main.sync { self.onListTraceRecords?(profileKey) ?? [] }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let dicts: [[String: Any]] = recs.compactMap { rec in
                guard let data = try? encoder.encode(rec),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                else { return nil }
                return obj
            }
            sendResponse(fd: fd, status: 200, body: ["records": dicts])
            return
        case "/trace/body":
            guard method == "GET" else {
                sendResponse(fd: fd, status: 405, body: ["error": "Method not allowed"]); return
            }
            guard let idStr = query["id"], let id = UUID(uuidString: idStr),
                  let kind = query["kind"].flatMap(TraceStore.BodyKind.init(rawValue:)) else {
                sendResponse(fd: fd, status: 400, body: ["error": "id and kind (request|response) required"]); return
            }
            let data = DispatchQueue.main.sync { self.onLoadTraceBody?(id, kind) }
            sendResponse(fd: fd, status: 200, body: ["body": data?.base64EncodedString() ?? ""])
            return
        default:
            break
        }

        switch method {
        case "GET":
            let recs = DispatchQueue.main.sync { self.onListTrace?(profileKey) ?? [] }
            sendResponse(fd: fd, status: 200, body: ["trace": recs])
        case "DELETE":
            let n = DispatchQueue.main.sync { self.onClearTrace?() ?? 0 }
            sendResponse(fd: fd, status: 200, body: ["cleared": n])
        default:
            sendResponse(fd: fd, status: 405, body: ["error": "Method not allowed"])
        }
    }

    private func handleProfileRoute(fd: Int32, method: String, path: String, bodyJSON: [String: Any]) {
        guard debugEnabled || isTrustedLocal else {
            sendResponse(fd: fd, status: 403, body: ["error": "Control endpoints require the local control socket"])
            return
        }
        let parts = path.split(separator: "?", maxSplits: 1).map(String.init)
        let noQuery = parts.first ?? path
        let query = parts.count > 1 ? parts[1] : ""
        let raw = String(noQuery.dropFirst("/profiles/".count))
        if method == "POST", raw.hasSuffix("/squelch") {
            let key = String(raw.dropLast("/squelch".count))
            guard let enabled = bodyJSON["enabled"] as? Bool else {
                sendResponse(fd: fd, status: 400, body: ["error": "enabled required"])
                return
            }
            let id = key.removingPercentEncoding ?? key
            if DispatchQueue.main.sync(execute: { self.onSetSquelch?(id, enabled) ?? false }) {
                sendResponse(fd: fd, status: 200, body: ["ok": true, "enabled": enabled])
            } else {
                sendResponse(fd: fd, status: 404, body: ["ok": false, "error": "unknown workspace"])
            }
            return
        }
        if method == "POST", raw.hasSuffix("/compromised") {
            let key = String(raw.dropLast("/compromised".count))
            let id = key.removingPercentEncoding ?? key
            let action = bodyJSON["action"] as? String ?? ""
            let result = DispatchQueue.main.sync(execute: { self.onCompromise?(id, action) })
                ?? ["ok": false, "error": "unavailable"]
            sendResponse(fd: fd, status: (result["ok"] as? Bool) == true ? 200 : 409, body: result)
            return
        }
        if method == "POST", raw.hasSuffix("/firewall-edit") {
            let key = String(raw.dropLast("/firewall-edit".count))
            guard let edit = FirewallRuleActions.Edit(wire: bodyJSON) else {
                sendResponse(fd: fd, status: 400, body: ["error": "a valid edit (op insert|disable|enable|remove) required"])
                return
            }
            let id = key.removingPercentEncoding ?? key
            switch DispatchQueue.main.sync(execute: { self.onFirewallEdit?(id, edit) }) {
            case .some(let result): sendFirewallResult(fd: fd, result)
            case .none: sendResponse(fd: fd, status: 404, body: ["ok": false, "error": "unknown workspace"])
            }
            return
        }
        if method == "POST", raw.hasSuffix("/firewall") {
            let key = String(raw.dropLast("/firewall".count))
            guard let rules = bodyJSON["rules"] as? String else {
                sendResponse(fd: fd, status: 400, body: ["error": "rules required"])
                return
            }
            let id = key.removingPercentEncoding ?? key
            switch DispatchQueue.main.sync(execute: { self.onCommitFirewall?(id, rules) }) {
            case .some(let result): sendFirewallResult(fd: fd, result)
            case .none: sendResponse(fd: fd, status: 400, body: ["ok": false, "error": "unknown workspace or invalid rules"])
            }
            return
        }
        // Sub-resources: /profiles/{id}/proposals…, /profiles/{id}/policy/revisions…
        let segments = raw.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        if segments.count >= 2 {
            let key = segments[0].removingPercentEncoding ?? segments[0]
            let sub = segments.dropFirst().map { $0.removingPercentEncoding ?? $0 }
            let handler: ((String, String, [String], [String: Any]) -> (status: Int, body: [String: Any]))?
            switch sub.first {
            case "proposals": handler = onProfileProposals
            case "policy": handler = onProfilePolicyRevisions
            case "openshell-allow", "sandbox-path": handler = onProfileSandboxDecision
            default: handler = nil
            }
            guard let handler else {
                sendResponse(fd: fd, status: 404, body: ["error": "Unknown profile resource"])
                return
            }
            let (status, body) = handler(key, method, Array(sub), bodyJSON)
            sendResponse(fd: fd, status: status, body: body)
            return
        }
        let id = raw.removingPercentEncoding ?? raw
        switch method {
        case "GET":
            // `?full=1` → the whole Profile Codable (secrets blanked) for the
            // `workspaces edit` / raw-JSON round-trip; otherwise the compact
            // describe summary.
            if query.contains("storage=1") {
                guard let c = DispatchQueue.main.sync(execute: { self.onDescribeStorage?(id) }) else {
                    sendResponse(fd: fd, status: 404, body: ["error": "Profile not found"])
                    return
                }
                let m = StorageSizes.measure(base: c.baseImageURL, disk: c.profileDiskURL,
                                             home: c.profileHomeURL, homeImage: c.profileHomeImageURL)
                var body: [String: Any] = [
                    "baseBytes": m.base, "diskBytes": m.disk, "homeBytes": m.home,
                    "homeCapacity": m.homeCapacity,
                    "hasDisk": c.profileDiskURL != nil,
                    "hasHome": c.profileHomeURL != nil || c.profileHomeImageURL != nil,
                    "homeIsImage": c.profileHomeImageURL != nil,
                    "isRunning": c.isRunning,
                    // What a home made here now gets (no image yet / erased):
                    // this Mac's free space and setting, not the client's.
                    "defaultHomeGB": SessionDisk.newHomeDefaultGB(),
                ]
                let iso = ISO8601DateFormatter()
                if let v = c.baseImageVersion { body["baseVersion"] = v }
                if let d = c.baseImageBuildDate { body["baseBuildDate"] = iso.string(from: d) }
                if let t = m.homeMTime { body["homeModified"] = iso.string(from: t) }
                sendResponse(fd: fd, status: 200, body: body)
            } else if query.contains("full=1") || query.contains("full=true") {
                if let d = DispatchQueue.main.sync(execute: { self.onExportProfile?(id) }) {
                    sendResponse(fd: fd, status: 200, body: d)
                } else {
                    sendResponse(fd: fd, status: 404, body: ["error": "Profile not found"])
                }
            } else if let d = DispatchQueue.main.sync(execute: { self.onDescribeProfile?(id) }) {
                sendResponse(fd: fd, status: 200, body: d)
            } else {
                sendResponse(fd: fd, status: 404, body: ["error": "Profile not found"])
            }
        case "PUT", "PATCH":
            // Full-document, secret-preserving update (the client sends a doc it
            // fetched via `?full=1`, edited).
            let result = DispatchQueue.main.sync(execute: { self.onUpdateProfile?(id, bodyJSON) })
                ?? ["ok": false, "error": "unavailable"]
            let ok = (result["ok"] as? Bool) ?? false
            // 404 for a missing workspace, 400 for a bad document, else 200.
            let status: Int = ok ? 200
                : ((result["error"] as? String)?.contains("not found") == true ? 404 : 400)
            sendResponse(fd: fd, status: status, body: result)
        case "DELETE":
            let result = DispatchQueue.main.sync(execute: { self.onDeleteProfile?(id) })
                ?? ["ok": false, "error": "unavailable"]
            let ok = (result["ok"] as? Bool) ?? false
            sendResponse(fd: fd, status: ok ? 200 : 409, body: result)
        default:
            sendResponse(fd: fd, status: 405, body: ["error": "Method not allowed"])
        }
    }

    /// POST /vms/{id}/type {target, text}: `onTypeIntoPane`. Every reply
    /// carries "typeRoute" so a client can tell this route from an older
    /// server's 404/405 and fall back to typing step by step.
    private func handleType(fd: Int32, profileID: String, bodyJSON: [String: Any], gzip: Bool) {
        guard let text = bodyJSON["text"] as? String,
              let raw = bodyJSON["target"],
              JSONSerialization.isValidJSONObject([raw]),
              let data = try? JSONSerialization.data(withJSONObject: raw, options: [.fragmentsAllowed]),
              let target = try? JSONDecoder().decode(PaneTarget.self, from: data) else {
            sendResponse(fd: fd, status: 400, body: ["typeRoute": true, "error": "target and text required"], gzip: gzip)
            return
        }
        guard let type = onTypeIntoPane else {
            sendResponse(fd: fd, status: 501, body: ["typeRoute": true, "error": "not available"], gzip: gzip)
            return
        }
        let done = DispatchSemaphore(value: 0)
        var out: String?
        Task {
            out = await type(profileID, target, text)
            done.signal()
        }
        done.wait()
        // `confirmed`: onTypeIntoPane already confirmed by the input box
        // (runType / typeOnMachine); a client mustn't check again.
        var body: [String: Any] = ["typeRoute": true, "confirmed": true]
        if let out { body["output"] = out } else { body["unreachable"] = true }
        sendResponse(fd: fd, status: 200, body: body, gzip: gzip)
    }

    private func handleExec(fd: Int32, profileID: String, bodyJSON: [String: Any]) {
        // Interactive (`exec -it`): hijack the client connection and stream a
        // pty session — no request/response framing at this layer.
        if bodyJSON["interactive"] as? Bool == true {
            handleInteractiveExec(clientFD: fd, profileID: profileID, bodyJSON: bodyJSON)
            return
        }
        let command = bodyJSON["command"] as? String ?? ""
        if command.isEmpty {
            sendResponse(fd: fd, status: 400, body: ["error": "Missing 'command' field"])
            return
        }
        // Verbatim argument vector from the CLI (kubectl-style); forwarded so
        // the guest can execute it without the quote-destroying join+re-parse.
        let argv = bodyJSON["argv"] as? [String]
        let timeout = bodyJSON["timeout"] as? Int ?? 30

        // An off or suspended workspace has no shell agent and won't grow one
        // by waiting: say so now. (The 10s wait below is for a VM that IS
        // coming up — a boot race — not for one that isn't running at all.)
        if let state = DispatchQueue.main.sync(execute: { self.onVMRunState?(profileID) }),
           state == "off" || state == "suspended" {
            sendResponse(fd: fd, status: 409, body: [
                "error": "VM '\(profileID)' is \(state)",
                "state": state,
            ])
            return
        }

        // Wait up to 10s for a shell connection (matches the browser's behavior).
        var shellConn: ACShellProxyConnection?
        for _ in 0..<100 {
            shellConn = DispatchQueue.main.sync { self.onGetShellConnection?(profileID) }
            if shellConn != nil { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        guard var conn = shellConn else {
            sendResponse(fd: fd, status: 502, body: [
                "error": "No shell connection for '\(profileID)' after 10s — the VM may not be running, the id/name didn't match, or its shell agent hasn't come up yet.",
            ])
            return
        }

        // A dequeued connection can be DEAD without the pool knowing — after an
        // in-place guest reboot the pool head still holds the previous boot's
        // sockets. A dead socket fails before the command ever runs (write
        // error / instant EOF), so it's safe to fall through to the next queued
        // connection; a mid-stream failure is NOT retried (the command may have
        // executed).
        for attempt in 0..<4 {
            switch Self.executeShellCommand(fd: conn.fd, command: command, argv: argv,
                                            timeout: timeout) {
            case .success(let result):
                sendResponse(fd: fd, status: 200, body: [
                    "stdout": result.stdout,
                    "stderr": result.stderr,
                    "exitCode": result.exitCode,
                ])
                _ = conn.conn  // keep alive until the response is sent
                return
            case .deadConnection:
                guard attempt < 3,
                      let next = DispatchQueue.main.sync(execute: { self.onGetShellConnection?(profileID) })
                else {
                    sendResponse(fd: fd, status: 502, body: [
                        "error": "Shell command execution failed (stale guest connection — retry in a moment)",
                    ])
                    return
                }
                conn = next
            case .protocolFailure:
                sendResponse(fd: fd, status: 502, body: ["error": "Shell command execution failed"])
                return
            }
        }
    }

    /// Run `command` in `profileID`'s VM via the shell agent; return stdout, or
    /// nil on failure. Blocking — call off the main thread (it hops to main only
    /// to dequeue a shell connection). Used by `RemoteConsent` to drive a tmux
    /// consent popup over SSH.
    public func vmExec(profileID: String, command: String, timeoutSeconds: Int) -> String? {
        var shellConn: ACShellProxyConnection?
        for _ in 0..<100 {
            shellConn = DispatchQueue.main.sync { self.onGetShellConnection?(profileID) }
            if shellConn != nil { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        guard var conn = shellConn else { return nil }
        // Same stale-pool retry as handleExec: a dead pooled socket (previous
        // guest boot) fails before the command runs, so the next one is safe.
        for attempt in 0..<4 {
            defer { _ = conn.conn }   // keep the connection alive until we're done
            switch Self.executeShellCommand(fd: conn.fd, command: command, timeout: timeoutSeconds) {
            case .success(let result): return result.stdout
            case .protocolFailure: return nil
            case .deadConnection:
                guard attempt < 3,
                      let next = DispatchQueue.main.sync(execute: { self.onGetShellConnection?(profileID) })
                else { return nil }
                conn = next
            }
        }
        return nil
    }

    // Active interactive (CLI/SSH) attaches → the gate the host uses to present a
    // consent prompt on the USER's side of the pump (never in the guest). SHARED
    // (static) across all AutomationServer instances (control-socket + TCP); one
    // gate per profile (the most recent attach wins).
    private static let attachLock = NSLock()
    nonisolated(unsafe) private static var consentGates: [String: PumpConsentGate] = [:]

    /// True while `profileID` has a live interactive (CLI/SSH) attach — i.e. a
    /// consent prompt can be shown on the user's terminal instead of an NSAlert.
    static func isInteractivelyAttached(_ profileID: String) -> Bool {
        attachLock.lock(); defer { attachLock.unlock() }
        return consentGates[profileID] != nil
    }

    /// Present a consent prompt on the attached user's terminal (host side of the
    /// pump) and return the chosen 0-based index — or nil (no live attach / the
    /// user dismissed / timed out), which every broker maps to deny.
    static func presentConsentViaPump(profileID: String, prompt: String,
                                      choices: [String], timeoutSeconds: TimeInterval,
                                      token: UUID = UUID()) -> Int? {
        attachLock.lock(); let gate = consentGates[profileID]; attachLock.unlock()
        return gate?.ask(id: token, prompt: prompt, choices: choices, timeout: timeoutSeconds)
    }

    /// Take back the terminal prompt asked with `token` (a Guardrails
    /// decision overtook it): its asker gets nil now, and the terminal stops
    /// showing it.
    static func withdrawConsentViaPump(token: UUID) {
        attachLock.lock(); let gates = Array(consentGates.values); attachLock.unlock()
        for g in gates { g.withdraw(token) }
    }

    private static func registerGate(_ gate: PumpConsentGate, for profileID: String) {
        attachLock.lock(); consentGates[profileID] = gate; attachLock.unlock()
    }
    private static func unregisterGate(_ gate: PumpConsentGate, for profileID: String) {
        attachLock.lock()
        if consentGates[profileID] === gate { consentGates[profileID] = nil }
        attachLock.unlock()
        // Detached while prompts were outstanding → wake the blocked brokers
        // now (deny) instead of letting them wait out the full timeout.
        gate.failAll()
    }

    /// Hand-off between brokers (any thread) and the pump that owns the user's
    /// terminal: each `ask` queues its prompt under its own id and blocks; the
    /// pump claims the oldest via `takePending`, renders it, and `deliver`s
    /// the chosen index to that id alone. One shared prompt/answer/semaphore
    /// let a second ask (another credential, or a fresh prompt after an
    /// overtaken one) overwrite the first, and a keystroke for one prompt
    /// complete another.
    final class PumpConsentGate {
        private final class Ask {
            let id: UUID
            let prompt: String
            let choices: [String]
            let timeout: TimeInterval
            let done = DispatchSemaphore(value: 0)
            var answer: Int?
            var taken = false
            var finished = false
            init(id: UUID, prompt: String, choices: [String], timeout: TimeInterval) {
                self.id = id; self.prompt = prompt; self.choices = choices; self.timeout = timeout
            }
        }
        private let lock = NSLock()
        private var asks: [Ask] = []   // oldest first

        func ask(id: UUID = UUID(), prompt: String, choices: [String], timeout: TimeInterval) -> Int? {
            let a = Ask(id: id, prompt: prompt, choices: choices, timeout: timeout)
            lock.lock(); asks.append(a); lock.unlock()
            // Wait a little past the in-terminal read so the pump delivers first.
            _ = a.done.wait(timeout: .now() + timeout + 10)
            lock.lock(); defer { lock.unlock() }
            asks.removeAll { $0 === a }
            return a.finished ? a.answer : nil
        }
        /// Pump side: claim the oldest prompt not yet shown (once).
        func takePending() -> (id: UUID, prompt: String, choices: [String], timeout: TimeInterval)? {
            lock.lock(); defer { lock.unlock() }
            guard let a = asks.first(where: { !$0.taken && !$0.finished }) else { return nil }
            a.taken = true
            return (a.id, a.prompt, a.choices, a.timeout)
        }
        /// Pump side: the chosen index (or nil) for prompt `id` — only that
        /// one; a prompt already withdrawn ignores it.
        func deliver(_ idx: Int?, to id: UUID) { finish(id, idx) }
        /// The asker no longer wants an answer: it gets nil now.
        func withdraw(_ id: UUID) { finish(id, nil) }
        /// Still waiting for its answer (the terminal keeps showing it).
        func isOpen(_ id: UUID) -> Bool {
            lock.lock(); defer { lock.unlock() }
            return asks.contains { $0.id == id && !$0.finished }
        }
        /// The attach ended: every waiting asker gets nil.
        func failAll() {
            lock.lock(); let open = asks.filter { !$0.finished }; lock.unlock()
            for a in open { finish(a.id, nil) }
        }
        private func finish(_ id: UUID, _ idx: Int?) {
            lock.lock()
            guard let a = asks.first(where: { $0.id == id && !$0.finished }) else { lock.unlock(); return }
            a.finished = true
            a.answer = idx
            lock.unlock()
            a.done.signal()
        }
    }

    /// Render a consent prompt on the user's terminal `clientFD` (host side; the
    /// guest never sees it) and read a single-digit choice. The interactive attach
    /// is a framed pty protocol ([type:u8][len:u32-BE][payload]; type 0=data,
    /// 1=resize, 2=exit, 3=stdin-EOF), so we MUST frame our output (type-0) and
    /// decode the client's framed keystrokes — raw bytes wouldn't render. Clears
    /// in place (no nested alt screen); the caller forces a `tmux refresh-client`
    /// repaint afterward. Returns the 0-based index, or nil (Enter/timeout/EOF →
    /// deny).
    private static func presentConsent(clientFD a: Int32, prompt: String,
                                       choices: [String], timeout: TimeInterval,
                                       stillAsked: () -> Bool = { true }) -> Int? {
        var s = "\u{1b}[2J\u{1b}[H"                                 // clear, home
        s += "\u{1b}[1;33m🔒 Bromure — approval required\u{1b}[0m\r\n\r\n"
        s += prompt.replacingOccurrences(of: "\n", with: "\r\n") + "\r\n\r\n"
        for (i, c) in choices.enumerated() { s += "  \u{1b}[1m\(i + 1)\u{1b}[0m) \(c)\r\n" }
        s += "\r\nChoice [1-\(choices.count)]  (Enter or timeout = deny): "
        writeFrame(a, 0, Array(s.utf8))

        let deadline = Date().addingTimeInterval(timeout)
        var inbuf = [UInt8](); inbuf.reserveCapacity(256)
        var buf = [UInt8](repeating: 0, count: 1024)
        var choice: Int? = nil
        readLoop: while true {
            let remMs = Int32(max(0, deadline.timeIntervalSinceNow * 1000))
            if remMs == 0 { break }
            if !stillAsked() { break }                              // withdrawn: not asked any more
            var fds = [pollfd(fd: a, events: Int16(POLLIN), revents: 0)]
            let n = poll(&fds, 1, min(remMs, 250))
            if n == 0 { continue }                                  // look at the deadline / withdrawal again
            if n < 0 { break }                                      // error → deny
            let r = Darwin.read(a, &buf, buf.count)
            if r <= 0 { break }                                     // client closed → deny
            inbuf.append(contentsOf: buf[0..<r])
            while inbuf.count >= 5 {
                let ftype = inbuf[0]
                let flen = (Int(inbuf[1]) << 24) | (Int(inbuf[2]) << 16)
                         | (Int(inbuf[3]) << 8) | Int(inbuf[4])
                if inbuf.count < 5 + flen { break }                 // partial frame; wait for more
                let payload = Array(inbuf[5 ..< 5 + flen])
                inbuf.removeFirst(5 + flen)
                if ftype == 3 { break readLoop }                    // stdin EOF → deny
                guard ftype == 0 else { continue }                  // ignore resize (1) etc.
                for ch in payload {
                    if ch == 0x0d || ch == 0x0a { break readLoop }  // Enter → deny
                    if ch >= 0x31, ch <= 0x39 {                     // '1'..'9'
                        let d = Int(ch - 0x30)
                        if d >= 1, d <= choices.count { choice = d - 1; break readLoop }
                    }
                }
            }
        }
        writeFrame(a, 0, Array("\u{1b}[2J\u{1b}[H".utf8))           // clear; caller repaints tmux next
        return choice
    }

    /// Write one pty-protocol frame ([type:u8][len:u32-BE][payload]) to `fd`.
    private static func writeFrame(_ fd: Int32, _ type: UInt8, _ payload: [UInt8]) {
        var out: [UInt8] = [type,
            UInt8((UInt32(payload.count) >> 24) & 0xff), UInt8((UInt32(payload.count) >> 16) & 0xff),
            UInt8((UInt32(payload.count) >> 8) & 0xff),  UInt8(UInt32(payload.count) & 0xff)]
        out.append(contentsOf: payload)
        _ = out.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, out.count) }
    }

    /// Interactive pty session: dequeue a guest shell connection, tell the
    /// guest to go interactive, then pump raw bytes between the CLI's socket and
    /// the guest vsock until either side closes. The pty framing is end-to-end
    /// (CLI <-> guest); this layer is a transparent byte pump.
    private func handleInteractiveExec(clientFD: Int32, profileID: String, bodyJSON: [String: Any]) {
        let command = bodyJSON["command"] as? String ?? ""
        let cols = bodyJSON["cols"] as? Int ?? 80
        let rows = bodyJSON["rows"] as? Int ?? 24

        var shellConn: ACShellProxyConnection?
        for _ in 0..<100 {
            shellConn = DispatchQueue.main.sync { self.onGetShellConnection?(profileID) }
            if shellConn != nil { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        guard let conn = shellConn else {
            sendResponse(fd: clientFD, status: 502, body: [
                "error": "No shell connection for '\(profileID)' after 10s — the VM may not be running or its shell agent hasn't come up yet.",
            ])
            return
        }
        let vsockFD = conn.fd

        // Tell the guest to start an interactive pty: [u32be len][JSON].
        // `view`/`window` (host terminal views) pass through verbatim — the
        // guest agent turns them into a grouped tmux-session attach.
        var req: [String: Any] = ["cmd": command, "interactive": true, "cols": cols, "rows": rows]
        if let view = bodyJSON["view"] as? String { req["view"] = view }
        if let window = bodyJSON["window"] as? Int { req["window"] = window }
        // Native surfaces attach with tmux's ignore-size client flag; the app
        // grants size authority to the actively-used surface afterwards (see
        // TerminalSessionController's size-authority pass).
        if bodyJSON["sizePassive"] as? Bool == true { req["sizePassive"] = true }
        guard let reqData = try? JSONSerialization.data(withJSONObject: req) else {
            sendResponse(fd: clientFD, status: 500, body: ["error": "Failed to encode request"])
            return
        }
        var lenBE = UInt32(reqData.count).bigEndian
        let framed = Data(bytes: &lenBE, count: 4) + reqData
        _ = framed.withUnsafeBytes { Darwin.write(vsockFD, $0.baseAddress, framed.count) }

        // Switch the client to raw streaming, then become a transparent pump.
        let header = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nConnection: close\r\n\r\n"
        let hbytes = Array(header.utf8)
        _ = hbytes.withUnsafeBytes { Darwin.write(clientFD, $0.baseAddress, hbytes.count) }

        // GUI-fronted attaches (the app's own native terminal, or a fat-client
        // mirror terminal) present MITM consent as a native NSAlert — locally, or
        // routed to the fat client — never in this terminal. They register NO
        // tmux consent gate, so `RemoteConsent.route` sees "not interactively
        // attached" and picks the NSAlert/fat-client path. A plain SSH/CLI attach
        // (no flag) registers a gate so a headless user can approve on their
        // terminal, where consent prompts go to a tmux popup instead of an
        // NSAlert nobody would see.
        let guiConsent = bodyJSON["guiConsent"] as? Bool ?? false
        let gateNote = guiConsent ? "no tmux gate (NSAlert/fat-client)" : "tmux consent gate"
        FileHandle.standardError.write(Data(
            "[consent] interactive attach pid=\(profileID.prefix(8)) guiConsent=\(guiConsent) → \(gateNote)\n".utf8))
        if guiConsent {
            Self.pump(clientFD, vsockFD)   // plain transparent pump, no consent gate
        } else {
            // Key by the canonical UUID (the CLI may pass a name/short id) so the
            // consent broker, which queries by UUID, actually matches.
            let attachKey = (DispatchQueue.main.sync { self.onResolveProfileID?(profileID) }) ?? profileID
            // Register a consent gate for the life of this attach: a gate firing
            // for this profile renders its prompt on THIS user's terminal
            // (clientFD), never in the guest, so a compromised guest can't forge
            // approval.
            let gate = PumpConsentGate()
            Self.registerGate(gate, for: attachKey)
            defer { Self.unregisterGate(gate, for: attachKey) }
            Self.pump(clientFD, vsockFD, gate: gate, afterConsent: { [weak self] in
                // Repaint the guest's tmux over where the prompt was — a tmux
                // command, not pane input, so we never inject keystrokes into
                // the agent.
                _ = self?.vmExec(profileID: attachKey,
                                 command: "tmux refresh-client 2>/dev/null || true", timeoutSeconds: 5)
            })
        }
        _ = conn.conn   // keep the vsock connection alive for the whole pump
        Darwin.close(clientFD)
    }

    /// Bidirectional raw byte pump between two fds until either closes.
    private static func pump(_ a: Int32, _ b: Int32, gate: PumpConsentGate? = nil,
                             afterConsent: (() -> Void)? = nil) {
        var buf = [UInt8](repeating: 0, count: 65536)
        let bad = Int16(POLLHUP | POLLERR | POLLNVAL)
        while true {
            // Host-side consent: if a gate fired for this session, render its
            // prompt on the user's side (a) and read the answer here — the guest
            // (b) never sees it, so a compromised guest can't forge consent.
            if let g = gate, let p = g.takePending() {
                g.deliver(presentConsent(clientFD: a, prompt: p.prompt, choices: p.choices, timeout: p.timeout,
                                         stillAsked: { g.isOpen(p.id) }), to: p.id)
                afterConsent?()   // repaint the guest's tmux over where the prompt was
            }
            var fds = [pollfd(fd: a, events: Int16(POLLIN), revents: 0),
                       pollfd(fd: b, events: Int16(POLLIN), revents: 0)]
            let n = poll(&fds, 2, gate == nil ? -1 : 200)
            if n < 0 { if errno == EINTR { continue }; break }
            if n == 0 { continue }
            if fds[0].revents & Int16(POLLIN) != 0 {
                let r = Darwin.read(a, &buf, buf.count)
                if r <= 0 { break }
                if !writeAll(b, buf, r) { break }
            }
            if fds[1].revents & Int16(POLLIN) != 0 {
                let r = Darwin.read(b, &buf, buf.count)
                if r <= 0 { break }
                if !writeAll(a, buf, r) { break }
            }
            if (fds[0].revents & bad) != 0 && (fds[0].revents & Int16(POLLIN)) == 0 { break }
            if (fds[1].revents & bad) != 0 && (fds[1].revents & Int16(POLLIN)) == 0 { break }
        }
    }

    private static func writeAll(_ fd: Int32, _ buf: [UInt8], _ count: Int) -> Bool {
        var off = 0
        while off < count {
            let w = buf.withUnsafeBytes { ptr -> Int in
                Darwin.write(fd, ptr.baseAddress!.advanced(by: off), count - off)
            }
            if w <= 0 { return false }
            off += w
        }
        return true
    }

    // MARK: - Shell-agent protocol

    /// Wire format: [u32be len][JSON {"cmd": "...", "timeout": N}] →
    ///              [u32be len][JSON {"stdout": "...", "stderr": "...", "exit_code": N}]
    /// How one exec attempt on a pooled connection ended. `deadConnection`
    /// means nothing was ever exchanged (write failed, or EOF before a single
    /// response byte) — the guest can't have run the command, so the caller may
    /// safely retry on another connection. `protocolFailure` is a mid-stream
    /// error — the command may have executed, so don't retry.
    enum ShellExecOutcome {
        case success(ACShellExecResult)
        case deadConnection
        case protocolFailure
    }

    /// Outcome of one framed JSON round-trip on a pooled shell-agent
    /// connection. Same retry semantics as ShellExecOutcome: `deadConnection`
    /// = nothing was exchanged, safe to retry on another connection.
    enum JSONExchangeOutcome {
        case success([String: Any])
        case deadConnection
        case protocolFailure
    }

    /// Internal (not private): the file-explorer pane's guest exec reuses this
    /// exact framed exchange via `ACAppDelegate.guestExec`.
    /// `argv`, when present, is the caller's verbatim argument vector — the
    /// guest agent executes it without a shell re-parse, so quoting survives
    /// (the joined `command` remains for shell semantics and legacy agents).
    static func executeShellCommand(fd: Int32, command: String, argv: [String]? = nil,
                                    timeout: Int) -> ShellExecOutcome {
        var request: [String: Any] = ["cmd": command, "timeout": timeout]
        if let argv { request["argv"] = argv }
        // The guest enforces `timeout`; the host gives up a little after it,
        // so a guest that took the request and never answers can't hold the
        // caller (and whatever it holds — a boot's keep-awake) forever.
        switch exchangeJSON(fd: fd, request: request, replyWithin: TimeInterval(max(timeout, 1)) + 30) {
        case .deadConnection: return .deadConnection
        case .protocolFailure: return .protocolFailure
        case .success(let obj):
            return .success(ACShellExecResult(
                stdout: obj["stdout"] as? String ?? "",
                stderr: obj["stderr"] as? String ?? "",
                exitCode: obj["exit_code"] as? Int ?? -1
            ))
        }
    }

    /// One length-prefixed JSON request/response on the shell channel.
    /// Factored out of `executeShellCommand` so the file-service ops
    /// (`{"file": {...}}`, the file browser's data plane) share the wire
    /// code without pretending to be shell commands.
    /// `replyWithin`: seconds (of awake time) the whole reply may take; past
    /// it the exchange is a protocol failure (it may have run — not retried).
    static func exchangeJSON(fd: Int32, request: [String: Any],
                             replyWithin: TimeInterval? = nil) -> JSONExchangeOutcome {
        guard let bodyData = try? JSONSerialization.data(withJSONObject: request) else {
            return .protocolFailure
        }
        var lenBE = UInt32(bodyData.count).bigEndian
        let lenData = Data(bytes: &lenBE, count: 4)
        let payload = lenData + bodyData

        let bytesWritten = payload.withUnsafeBytes { ptr -> Int in
            guard let base = ptr.baseAddress else { return 0 }
            return Darwin.write(fd, base, payload.count)
        }
        guard bytesWritten == payload.count else { return .deadConnection }

        let deadline = replyWithin.map { ProcessInfo.processInfo.systemUptime + $0 }
        /// Waits for data; false once the deadline passed with none.
        func readable() -> Bool {
            guard let deadline else { return true }
            while true {
                let left = deadline - ProcessInfo.processInfo.systemUptime
                guard left > 0 else { return false }
                var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let r = poll(&p, 1, Int32(min(left * 1000, 60_000).rounded(.up)))
                if r > 0 { return true }
                if r < 0, errno != EINTR { return true }   // let read() report it
            }
        }

        // Read length prefix. EOF before the FIRST byte = the peer was already
        // gone (stale pool entry from a previous guest boot) → retryable.
        var lenBuf = [UInt8](repeating: 0, count: 4)
        var got = 0
        while got < 4 {
            guard readable() else { return .protocolFailure }
            let n = lenBuf.withUnsafeMutableBufferPointer { ptr -> Int in
                Darwin.read(fd, ptr.baseAddress!.advanced(by: got), 4 - got)
            }
            if n <= 0 { return got == 0 ? .deadConnection : .protocolFailure }
            got += n
        }
        let respLen = (UInt32(lenBuf[0]) << 24) | (UInt32(lenBuf[1]) << 16) | (UInt32(lenBuf[2]) << 8) | UInt32(lenBuf[3])
        guard respLen < 50 * 1024 * 1024 else { return .protocolFailure }

        var bodyBuf = [UInt8](repeating: 0, count: Int(respLen))
        got = 0
        while got < Int(respLen) {
            guard readable() else { return .protocolFailure }
            let n = bodyBuf.withUnsafeMutableBufferPointer { ptr -> Int in
                Darwin.read(fd, ptr.baseAddress!.advanced(by: got), Int(respLen) - got)
            }
            if n <= 0 { return .protocolFailure }
            got += n
        }
        guard let obj = try? JSONSerialization.jsonObject(with: Data(bodyBuf)) as? [String: Any] else {
            return .protocolFailure
        }
        return .success(obj)
    }

    // MARK: - Fat-client state snapshot + push

    /// The combined fat-client snapshot — workspaces + running VMs + grid +
    /// automations + tasks + prompts. Shared by GET /state and the push loop.
    /// `supportsPush` tells a new client it can subscribe (see /state/subscribe)
    /// instead of polling; older clients ignore it and keep polling.
    private func buildStateSnapshot() -> [String: Any] { stampedStateSnapshot().snapshot }

    /// The snapshot, and when it was built: the same build, the same stamp.
    private func stampedStateSnapshot() -> (snapshot: [String: Any], at: Date) {
        // Serve a recent cached build to any concurrent caller. Holding the lock
        // across the main.sync serializes builds too: a burst of subscribers waits
        // on the lock and then reuses the one fresh result instead of each firing
        // its own main.sync. (No deadlock: buildStateSnapshot is only ever called
        // from global-queue handlers, never from main.) TTL < the 0.5s push wake
        // so a lone subscriber still refreshes every wake.
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        // Read BEFORE capturing: a bump that lands during the capture marks
        // this build stale (conservative), never a stale build fresh.
        let generation = Self.currentMutationGeneration
        if let cache = snapshotCache, snapshotCacheGeneration == generation,
           Date().timeIntervalSince(snapshotCacheAt) < 0.4 {
            return (cache, snapshotCacheAt)
        }
        var snapshot: [String: Any] = DispatchQueue.main.sync {
            var d: [String: Any] = [
                "version": FatClient.protocolVersion,
                "build": BuildInfo.dictionary,
                "supportsPush": true,
                "workspaces": self.onListWorkspaces?() ?? [],
                // Not yet wired: the empty list above isn't the host's — a
                // client keeps the rows it has (an empty listed one is real).
                "workspacesListed": self.onListWorkspaces != nil,
                "vms": self.onListVMs?() ?? [],
                "gridLayout": self.onGetGridLayout?() ?? ["cells": []],
                "automations": self.onListAutomations?() ?? ["automations": [], "runs": []],
                "tasks": self.onListTasks?() ?? ["tasks": []],
                "pendingPrompts": self.onListPendingPrompts?() ?? [],
                "subscriptions": self.onSubscriptionStatus?(nil) ?? [:],
                "securityTimeline": self.onSecurityTimeline?() ?? [],
                // The oldest row this host still holds: a fat client drops
                // fetched history older than that (the host pruned it).
                "securityTimelineOldest": Self.jsonNumberOrNull(self.onSecurityTimelineOldest?() ?? nil),
                // The same, in the host's own order (a clock set back makes
                // times go backwards): its first row's number, and whose.
                "securityTimelineOldestSeq": (self.onSecurityTimelineRetention?().oldestSeq).map { $0 as Any } ?? NSNull(),
                "securityTimelineEpoch": (self.onSecurityTimelineRetention?().epoch).map { $0 as Any } ?? NSNull(),
                // A newer client syncs by deltas from this and ignores the
                // rows above (kept for older clients for one release).
                "securityTimelineHead": self.onSecurityTimelineHead?() ?? NSNull(),
                "localModels": self.onLocalModels?() ?? [:],
                "kubeClusters": self.onListKubeClusters?() ?? ["clusters": [], "status": [:]],
            ]
            // Only present while a client-initiated registration is in flight.
            if let reg = self.onPendingRegistration?() { d["pendingRegistration"] = reg }
            if let ended = self.onEndedRegistration?() { d["registrationEnded"] = ended }
            if let ended = self.onEndedRegistrations?(), !ended.isEmpty { d["registrationsEnded"] = ended }
            // Only present on a server with the sessions-first home: an older
            // client ignores it, a newer client falls back to the classic
            // layout when it's missing.
            if let sessions = self.onListAgentSessions?() { d["agentSessions"] = sessions }
            if let delegations = self.onListDelegations?() { d["delegations"] = delegations }
            if let rooms = self.onListAgentRooms?() { d["agentRooms"] = rooms }
            if let presets = self.onListInstructionPresets?() { d["instructionPresets"] = presets }
            return d
        }
        // Machines asking to join (the fleet dialog) and the blocked ones.
        let admissions = MachineLinkHub.shared.admissionState()
        if !admissions.pending.isEmpty { snapshot["pendingMachines"] = admissions.pending }
        if !admissions.blocked.isEmpty { snapshot["blockedMachines"] = admissions.blocked }
        // Attached machines: one more workspace + VM each, and their sessions.
        let machines = MachineLinkHub.shared.stateAdditions()
        if !machines.workspaces.isEmpty {
            snapshot["workspaces"] = ((snapshot["workspaces"] as? [[String: Any]]) ?? []) + machines.workspaces
            snapshot["vms"] = ((snapshot["vms"] as? [[String: Any]]) ?? []) + machines.vms
            if let local = snapshot["agentSessions"] as? [[String: Any]] {
                snapshot["agentSessions"] = local + machines.sessions
            }
        }
        // The workspace VM subnet, so a fat client can route/tunnel to it. nil
        // until the first VM boots the vmnet interface.
        if let subnet = SandboxEngine.VMNetSwitch.shared.subnet {
            snapshot["vmnetSubnet"] = subnet.cidrString
            snapshot["vmnetGateway"] = subnet.startAddressString
        }
        // Ordering for clients: the push stream and a poll can deliver two
        // snapshots out of order, and applying the older one after a write
        // reverted it on screen (a rename flicked back to the old title).
        // The generation only grows within one app run; the epoch says
        // which run, so a restarted server isn't read as "older".
        snapshot["generation"] = generation
        snapshot["epoch"] = Self.epoch
        snapshotCache = snapshot
        snapshotCacheAt = Date()
        snapshotCacheGeneration = generation
        return (snapshot, snapshotCacheAt)
    }


    // MARK: The push feed: one producer, any number of subscribers

    /// One thread builds the state while anyone is subscribed; subscribers wait
    /// for what it changed. Each section of the state (the VMs, the
    /// delegations, the sessions…) is compared with the last build's, and a
    /// change is one delta frame of the sections that changed: a VM's CPU
    /// figure moving no longer resends every delegation and session. A client
    /// that asks for deltas (`x-bromure-state-delta: 1`) is sent those; it
    /// gets a whole frame to start from, as a keepalive, and whenever it fell
    /// behind the deltas kept. An older client gets the whole state on every
    /// change, as before. Whole frames are built only when one is sent.
    private let feedCondition = NSCondition()
    private var feedSeq = 0
    /// The latest build, the change it's at, and its whole frame once built.
    private var feedSnapshot: [String: Any]?
    private var feedSnapshotSeq = 0
    private var feedWhole: (seq: Int, frame: Data)?
    /// Each section's comparable value in the latest build.
    private var feedSections: [String: NSObject] = [:]
    /// When the cached whole frame was built: a keepalive older than this is
    /// rebuilt (a VM's uptime moves on in it).
    private var feedWholeAt = Date.distantPast
    /// The last deltas, by the change they make.
    private var feedDeltas: [(seq: Int, frame: Data)] = []
    private var feedSubscribers = 0
    private var feedRunning = false
    nonisolated static let feedDeltasKept = 16

    private func feedSubscribe() {
        feedCondition.lock()
        feedSubscribers += 1
        let start = !feedRunning
        feedRunning = true
        feedCondition.unlock()
        if start {
            let t = Thread { [weak self] in self?.feedLoop() }
            t.name = "ac-state-feed"
            t.start()
        }
    }

    private func feedUnsubscribe() {
        feedCondition.lock()
        feedSubscribers -= 1
        feedCondition.unlock()
    }

    private func feedLoop() {
        while true {
            feedCondition.lock()
            if feedSubscribers <= 0 {
                feedRunning = false
                feedSnapshot = nil
                feedWhole = nil
                feedSections = [:]
                feedDeltas = []
                feedCondition.unlock()
                return
            }
            let previous = feedSections
            feedCondition.unlock()
            autoreleasepool {
                let snapshot = buildStateSnapshot()
                let sections = Self.comparableSections(snapshot)
                let (set, unset) = Self.changedSections(from: previous, to: sections)
                feedCondition.lock()
                feedSnapshot = snapshot
                feedSections = sections
                if !set.isEmpty || !unset.isEmpty || feedSnapshotSeq == 0 {
                    feedSeq += 1
                    feedSnapshotSeq = feedSeq
                    feedWhole = nil
                    feedCondition.unlock()
                    let frame = Self.deltaFrame(snapshot: snapshot, set: set, unset: unset)
                    feedCondition.lock()
                    feedDeltas.append((feedSnapshotSeq, frame))
                    if feedDeltas.count > Self.feedDeltasKept { feedDeltas.removeFirst(feedDeltas.count - Self.feedDeltasKept) }
                    feedCondition.broadcast()
                }
                feedCondition.unlock()
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
    }

    /// Wait up to `timeout` for a change past `seq`; the change it's at now.
    private func waitForFeed(after seq: Int, timeout: TimeInterval) -> Int {
        feedCondition.lock()
        defer { feedCondition.unlock() }
        let deadline = Date().addingTimeInterval(timeout)
        while feedSeq <= seq {
            if !feedCondition.wait(until: deadline) { break }
        }
        return feedSeq
    }

    /// The deltas that take a client from `seq` to now, in order; nil when
    /// some are no longer kept (it needs a whole frame).
    private func feedDeltas(after seq: Int) -> [Data]? {
        feedCondition.lock()
        defer { feedCondition.unlock() }
        let wanted = feedDeltas.filter { $0.seq > seq }
        guard let first = wanted.first, first.seq == seq + 1, wanted.last?.seq == feedSeq else { return nil }
        return wanted.map(\.frame)
    }

    /// The whole frame of the latest build, and the change it's at.
    private func feedWholeFrame() -> (seq: Int, frame: Data)? {
        feedCondition.lock()
        // Built once per change and shared, and again for a keepalive only
        // when it's older than one (a VM's uptime moves on in it).
        if let w = feedWhole, w.seq == feedSnapshotSeq, Date().timeIntervalSince(feedWholeAt) < 10 {
            feedCondition.unlock(); return w
        }
        guard let snapshot = feedSnapshot else { feedCondition.unlock(); return nil }
        let seq = feedSnapshotSeq
        feedCondition.unlock()
        let frame = Self.wholeFrame(snapshot)
        feedCondition.lock()
        if feedSnapshotSeq == seq { feedWhole = (seq, frame); feedWholeAt = Date() }
        feedCondition.unlock()
        return (seq, frame)
    }

    /// Each top-level section as it's compared (`pushComparable`). Compared
    /// by value: serializing each one every half second to compare the bytes
    /// was a fifth of a core on a busy server.
    nonisolated static func comparableSections(_ snapshot: [String: Any]) -> [String: NSObject] {
        var out: [String: NSObject] = [:]
        for (key, value) in pushComparable(snapshot) { out[key] = value as AnyObject as? NSObject ?? NSNull() }
        return out
    }

    nonisolated static func changedSections(from old: [String: NSObject], to new: [String: NSObject]) -> (set: [String], unset: [String]) {
        let set = new.compactMap { k, v in old[k].map { $0.isEqual(v) } == true ? nil : k }.sorted()
        let unset = old.keys.filter { new[$0] == nil }.sorted()
        return (set, unset)
    }

    /// Frame: [len:u32be][flag:u8][payload], len covering flag and payload.
    /// Flag bit 0: zlib-compressed. Bit 1: a delta,
    /// `{"set": {section: value}, "unset": [section]}`, else the whole state.
    nonisolated static func frame(_ json: Data, delta: Bool) -> Data {
        var payload = json
        var flag: UInt8 = delta ? 2 : 0
        if let z = try? (json as NSData).compressed(using: .zlib) as Data, z.count < json.count {
            payload = z; flag |= 1
        }
        var lenBE = UInt32(payload.count + 1).bigEndian
        var out = Data(bytes: &lenBE, count: 4)
        out.append(flag)
        out.append(payload)
        return out
    }

    nonisolated static func wholeFrame(_ snapshot: [String: Any]) -> Data {
        frame((try? JSONSerialization.data(withJSONObject: snapshot, options: [.sortedKeys])) ?? Data(), delta: false)
    }

    /// What changed, with the stamps that move on every build (they're not
    /// compared, but a client orders snapshots by them).
    nonisolated static func deltaFrame(snapshot: [String: Any], set: [String], unset: [String]) -> Data {
        var values: [String: Any] = [:]
        for k in set { values[k] = snapshot[k] }
        for k in ["generation", "epoch"] { if let v = snapshot[k] { values[k] = v } }
        let delta: [String: Any] = ["set": values, "unset": unset]
        return frame((try? JSONSerialization.data(withJSONObject: delta, options: [.sortedKeys])) ?? Data(), delta: true)
    }

    /// Write a 200 header, then PUSH framed snapshots whenever the state changes.
    /// Frame: [len:u32be][flag:u8][payload] where flag 1 = zlib-compressed and
    /// len covers flag+payload. Wakes every 500ms (≈ the old poll cadence, so no
    /// extra server load), builds the snapshot, and only writes when it changed —
    /// so an idle workspace sends nothing — plus a ~15s keepalive re-push for
    /// liveness/self-heal. Runs on the caller's global-queue worker until the
    /// client disconnects. Idle clients that never subscribe still poll /state.
    private func handleStateSubscribe(fd: Int32, delta: Bool = false) {
        let header = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nConnection: close\r\n\r\n"
        guard Self.writeAllStreaming(fd, Data(header.utf8)) else { Darwin.close(fd); return }
        feedSubscribe()
        defer { feedUnsubscribe() }
        var seen = -1
        var lastSentAt = Date.distantPast
        func sendWhole() -> Bool {
            guard let w = feedWholeFrame() else { return true }
            guard Self.writeAllStreaming(fd, w.frame) else { return false }
            seen = w.seq
            lastSentAt = Date()
            return true
        }
        while true {
            // Exit as soon as the client hangs up, even while the snapshot is
            // unchanged — otherwise a dead subscription is only noticed on the
            // next write (up to 15s later, or never if the fd never becomes
            // writable-failed), and orphans pile up. A subscribe stream is a GET
            // the client never writes to, so any POLLIN is EOF/hangup.
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            if poll(&pfd, 1, 0) > 0,
               (pfd.revents & Int16(POLLIN | POLLHUP | POLLERR | POLLNVAL)) != 0 { break }
            // A held push stream is a connected fat client.
            PendingPromptBroker.recordFatClientContact()
            let now = waitForFeed(after: max(seen, 0), timeout: 0.5)
            var ok = true
            autoreleasepool {
                if seen < 0 || Date().timeIntervalSince(lastSentAt) > 15 {
                    // The start, and a keepalive (a VM's uptime moves on in it).
                    ok = sendWhole()
                } else if now > seen {
                    if delta, let frames = feedDeltas(after: seen) {
                        for f in frames where ok { ok = Self.writeAllStreaming(fd, f) }
                        if ok { seen = now; lastSentAt = Date() }
                    } else {
                        ok = sendWhole()
                    }
                }
            }
            if !ok { break }
        }
        Darwin.close(fd)
    }

    /// A snapshot as the push loop compares it: without the stamps that move
    /// with every request (`generation`) and the VMs' ever-ticking uptime
    /// (clients derive a boot time from it; a resend every 15 s keeps it).
    nonisolated static func pushComparable(_ snapshot: [String: Any]) -> [String: Any] {
        var d = snapshot
        d["generation"] = nil
        d["epoch"] = nil
        if let vms = d["vms"] as? [[String: Any]] {
            d["vms"] = vms.map { vm -> [String: Any] in
                var v = vm
                v["uptimeSeconds"] = nil
                return v
            }
        }
        return d
    }

    /// Write-all that reports success, so a streaming loop stops when the peer
    /// goes away. Blocks (bounded) on EAGAIN rather than dropping bytes.
    private static func writeAllStreaming(_ fd: Int32, _ data: Data) -> Bool {
        var ok = true
        data.withUnsafeBytes { (ptr: UnsafeRawBufferPointer) in
            guard var base = ptr.baseAddress else { return }
            var remaining = ptr.count
            while remaining > 0 {
                let n = Darwin.write(fd, base, remaining)
                if n > 0 { base += n; remaining -= n }
                else if n < 0 && errno == EINTR { continue }
                else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    // 30 s unwritable → peer gone. (A slow WAN client behind
                    // the SSH bridge's backpressure can hold a frame for
                    // seconds; a vanished one fails the write outright.)
                    if poll(&pfd, 1, 30_000) <= 0 { ok = false; return }
                } else { ok = false; return }   // hard error / peer hung up
            }
        }
        return ok
    }

    // MARK: - Response helpers

    private func sendResponse(fd: Int32, status: Int, body: [String: Any], gzip: Bool = false) {
        // Never ship a silent empty 200. A snapshot carrying a NaN/±Inf (VM
        // vitals during boot or a rapid mutation burst) or any non-JSON leaf made
        // `JSONSerialization.data` return nil, and `?? Data()` sent HTTP 200 with
        // ZERO bytes — which the fat client parsed as an empty state and applied,
        // wiping its whole mirror for that poll (the "content flashes to Info /
        // new tab lags" bug). Sanitize first (non-finite numbers → 0), and if it
        // STILL can't serialize, fail loudly with 500 so the client retries
        // rather than wiping.
        var payload: Any = body
        if !JSONSerialization.isValidJSONObject(body) {
            payload = Self.sanitizeJSON(body)
            NSLog("[ac-http] sanitized non-JSON response body (status %d)", status)
        }
        var bodyData = (try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])) ?? Data()
        var status = status
        if bodyData.isEmpty && !body.isEmpty {
            NSLog("[ac-http] response serialization FAILED after sanitize (was status %d)", status)
            status = 500
            bodyData = Data(#"{"error":"response serialization failed"}"#.utf8)
        }
        // Compress large bodies when the client advertised support (the
        // fat-client /state is 100+ KB and dominates poll bandwidth/latency).
        // Only worth it above ~1 KB; the client inflates on X-Bromure-Gzip.
        var gzipHeader = ""
        if gzip, bodyData.count > 1024,
           let compressed = try? (bodyData as NSData).compressed(using: .zlib) {
            bodyData = compressed as Data
            gzipHeader = "X-Bromure-Gzip: 1\r\n"
        }
        let statusText = httpStatusText(status)
        var response = "HTTP/1.1 \(status) \(statusText)\r\n"
        response += "Content-Type: application/json\r\n"
        response += gzipHeader
        response += "Content-Length: \(bodyData.count)\r\n"
        response += "Connection: close\r\n"
        response += "\r\n"
        let headerData = Data(response.utf8)
        // Write-ALL, not write-once: a single write() takes only what the
        // socket buffer holds, and closing right after silently truncated
        // every response larger than ~the buffer — the fat client's file
        // downloads (8 MB base64 chunks) arrived as invalid JSON while
        // small control calls sailed through.
        Self.writeAllData(fd, headerData + bodyData)
        Darwin.close(fd)
    }

    /// Loop a payload out over short writes; on EAGAIN wait for the fd to
    /// drain (poll, bounded) instead of dropping the remainder. Gives up
    /// after ~60s WITHOUT PROGRESS or on a hard error — the peer is gone
    /// either way. (Not 60 s total: the SSH bridge now applies backpressure,
    /// so a 30 MB transcript to a fat client on a slow WAN link drains at the
    /// link's pace and legitimately takes minutes.)
    private static func writeAllData(_ fd: Int32, _ data: Data) {
        var deadline = Date().addingTimeInterval(60)
        data.withUnsafeBytes { (ptr: UnsafeRawBufferPointer) in
            guard var base = ptr.baseAddress else { return }
            var remaining = ptr.count
            while remaining > 0, Date() < deadline {
                let n = Darwin.write(fd, base, remaining)
                if n > 0 {
                    base += n
                    remaining -= n
                    deadline = Date().addingTimeInterval(60)
                } else if n < 0 && errno == EINTR {
                    continue
                } else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    _ = poll(&pfd, 1, 1000)
                } else {
                    return   // peer hung up
                }
            }
        }
    }

    /// Coerce a value tree into something JSONSerialization accepts: non-finite
    /// Doubles/Floats (NaN, ±Inf — which make `data(withJSONObject:)` fail, so
    /// the response went out as a silent empty 200) become 0; dicts/arrays are
    /// walked recursively. Only invoked when `isValidJSONObject` already said the
    /// body is bad, so it's off the hot path.
    private static func sanitizeJSON(_ value: Any) -> Any {
        switch value {
        case let d as [String: Any]:
            return d.mapValues { sanitizeJSON($0) }
        case let a as [Any]:
            return a.map { sanitizeJSON($0) }
        case let d as Double:
            return d.isFinite ? d : 0
        case let f as Float:
            return f.isFinite ? f : 0
        case let n as NSNumber:
            // Bool/Int bridge here too; only non-finite floating values are bad.
            return n.doubleValue.isFinite ? n : 0
        default:
            return value
        }
    }

    private func httpStatusText(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 201: return "Created"
        case 202: return "Accepted"
        case 400: return "Bad Request"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 500: return "Internal Server Error"
        case 502: return "Bad Gateway"
        case 503: return "Service Unavailable"
        default:  return "OK"
        }
    }
}

// MARK: - DTOs

struct ACAutomationProfileInfo {
    let id: String
    let shortId: String
    let name: String
    let color: String
    let tool: String
    let authMode: String
    let mcpServerCount: Int
    /// Live lifecycle state: "off" | "suspended" | "booting" | "running".
    let state: String

    func toDict() -> [String: Any] {
        [
            "id": id,
            "shortId": shortId,
            "name": name,
            "color": color,
            "tool": tool,
            "authMode": authMode,
            "mcpServerCount": mcpServerCount,
            "state": state,
        ]
    }
}

struct ACAutomationSessionInfo {
    let profileID: String
    let profileName: String
    let windowID: Int
    let visible: Bool

    func toDict() -> [String: Any] {
        [
            "profileId": profileID,
            "profileName": profileName,
            "windowId": windowID,
            "visible": visible,
        ]
    }
}

struct ACShellProxyConnection {
    let fd: Int32
    /// Keep alive until response sent.
    let conn: Any
}

struct ACShellExecResult {
    let stdout: String
    let stderr: String
    let exitCode: Int
}

extension ACAutomationServer {
    /// A firewall change's answer: 200 when it holds (changed, or already
    /// so), 409 with why when it couldn't be made or saved -- an `ok: true`
    /// for a failed edit had a fat client's drawer show an Allow that
    /// installed nothing (Finding: "Remote firewall drawer reports failed
    /// edits as successful").
    static func firewallResponse(_ result: FirewallCommitResult) -> (status: Int, body: [String: Any]) {
        switch result {
        case .changed:          return (200, ["ok": true, "changed": true])
        case .unchanged:        return (200, ["ok": true, "changed": false])
        case .failed(let why):  return (409, ["ok": false, "error": why])
        }
    }

    func sendFirewallResult(fd: Int32, _ result: FirewallCommitResult) {
        let r = Self.firewallResponse(result)
        sendResponse(fd: fd, status: r.status, body: r.body)
    }
}
