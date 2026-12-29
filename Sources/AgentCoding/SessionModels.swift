import Foundation
import Observation

// MARK: - Session models (platform-independent)
//
// The observable models behind the session UI — tab rosters, docker state,
// vitals, and the sidebar list — moved out of SessionWindow.swift /
// UnifiedSessionWindow.swift (which are AppKit window code) so the iOS client
// can compile them. Pure Foundation + Observation; the fat-client mirror
// (RemoteHostController.applyWorkspaces) reconciles /state into these on both
// platforms.

// MARK: - Docker

/// One running container reported by the guest's `docker ps` loop, mirrored into
/// `TabsModel.dockerContainers` and rendered as a sub-tree under the workspace's
/// tabs in the source-list.
public struct DockerContainer: Identifiable, Equatable {
    public let id: String       // full container id — used for `docker exec`
    public var name: String
    public var image: String
    public var status: String   // e.g. "Up 3 minutes" / "Exited (0) 2m ago"
    public var state: String    // "running", "exited", "paused", "created", …
    public var ports: String
    public var runningFor: String   // "2 hours ago" / "5 minutes ago"
    /// docker ps's Mounts column (comma-separated volume names + bind source
    /// paths, un-truncated). Matches named volumes to their using containers.
    public var mounts: String
    /// Filled from `docker stats` (gated, dashboard-only); "" when unknown.
    public var cpuPerc: String
    public var memUsage: String
    /// Image architecture, dashboard-only (e.g. "amd64", "arm64", "arm/v7").
    public var arch: String = ""
    public var shortID: String { String(id.prefix(12)) }
    public var isRunning: Bool { state == "running" }
    /// CPU as a number (docker reports "12.34%"); nil while unknown.
    public var cpuValue: Double? { Double(cpuPerc.replacingOccurrences(of: "%", with: "")) }
    /// The Mounts column as individual entries.
    public var mountList: [String] {
        mounts.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    public init(id: String, name: String, image: String, status: String,
                state: String, ports: String, runningFor: String = "",
                mounts: String = "", cpuPerc: String = "", memUsage: String = "") {
        self.id = id
        self.name = name
        self.image = image
        self.status = status
        self.state = state
        self.ports = ports
        self.runningFor = runningFor
        self.mounts = mounts
        self.cpuPerc = cpuPerc
        self.memUsage = memUsage
    }
}

/// Progress of an in-flight detached `docker run` (image pull → start), shown
/// as a banner in the dashboard so a pull doesn't look like a hang.
public struct DockerRunStatus: Equatable {
    public var state: String     // "pulling" | "starting"
    public var image: String
    public var done: Int
    public var total: Int
    public init(state: String, image: String, done: Int, total: Int) {
        self.state = state; self.image = image; self.done = done; self.total = total
    }
    /// 0…1 when layer counts are known, else nil (indeterminate).
    public var fraction: Double? {
        total > 0 ? min(1, Double(done) / Double(total)) : nil
    }
}

/// One local docker image, from `docker images` — feeds the dashboard's Images
/// view and the new-container picker.
public struct DockerImage: Identifiable, Equatable {
    public let id: String           // image id (sha)
    public var repository: String   // "nginx" / "<none>"
    public var tag: String          // "latest" / "<none>"
    public var size: String         // "142MB"
    public var created: String      // "2 days ago"
    /// "repo:tag" — the ref you'd `docker run`; falls back to the id when untagged.
    public var ref: String {
        repository != "<none>" && tag != "<none>" ? "\(repository):\(tag)" : String(id.prefix(12))
    }

    public init(id: String, repository: String, tag: String, size: String, created: String) {
        self.id = id
        self.repository = repository
        self.tag = tag
        self.size = size
        self.created = created
    }
}

/// One named docker volume, from `docker volume inspect` (gated, dashboard-only)
/// — feeds the dashboard's Volumes view.
public struct DockerVolume: Identifiable, Equatable {
    public var id: String { name }
    public let name: String
    public var driver: String       // "local"
    public var mountpoint: String   // /var/lib/docker/volumes/<name>/_data
    public var createdAt: String    // ISO8601 from inspect; "" on old docker
    /// Human size from the slower `docker system df -v` probe; "" until known.
    public var size: String

    public init(name: String, driver: String, mountpoint: String,
                createdAt: String = "", size: String = "") {
        self.name = name
        self.driver = driver
        self.mountpoint = mountpoint
        self.createdAt = createdAt
        self.size = size
    }
}

/// One listening socket in the guest, from its ports loop (`sudo ss -tulnpH` →
/// ports.txt). Feeds the workspace dashboard's Listening Ports table, the
/// `/vms` record, and the CLI's `vm <id> -L`.
public struct ListeningPort: Equatable, Sendable {
    public let proto: String   // "tcp" / "udp"
    public let addr: String    // "0.0.0.0", "127.0.0.1", "[::]", "[::1]", …
    public let port: Int
    /// Owning process name(s) from ss's users:(…) column ("sshd", "nginx");
    /// empty when the snapshot ran without -p.
    public let process: String

    public init(proto: String, addr: String, port: Int, process: String = "") {
        self.proto = proto
        self.addr = addr
        self.port = port
        self.process = process
    }

    /// Bound to a loopback address — reachable only from inside the VM, so the
    /// dashboard hides it (the user asked for externally-visible ports).
    public var isLoopback: Bool {
        addr.hasPrefix("127.") || addr == "[::1]" || addr == "::1"
    }
}

// MARK: - Tabs model

/// Observable model backing a TabbedSessionWindow. Each tab represents a
/// Coarse coding-agent status, shown as a small dot next to the agent's icon:
/// working (orange, gently pulsing), done (green), needs the user (red).
enum AgentStatus: String, Sendable {
    case working, done, needsInput

    /// Parse a guest-hook signal ("working"/"done"/"idle"/"needsInput"/
    /// "needs-input"; a hand-in is a `done`, see `handsIn`). Only its first line: the reporter adds the hook's
    /// session id on a second one (`AgentStatusReport`).
    init?(signal: String) {
        switch Self.firstLine(signal) {
        case "working": self = .working
        // `handin`: what a reporter staged before hand-ins existed writes
        // for one (a workspace that has run since launch); see `handsIn`.
        case "done", "idle", "handin": self = .done
        case "needsinput", "needs-input", "needs_input": self = .needsInput
        default: return nil
        }
    }

    /// Whether the signal says the agent's turn ended (`done`: Stop), not just
    /// that it sits at its prompt. `idle` -- an interrupt (Codex/Kimi Esc,
    /// Grok's StopCancelled), Codex's SessionEnd, an idle_prompt notification
    /// -- shows the tab as done but finishes no automation run or coding task:
    /// the work stopped unfinished and can be resumed (Finding CWE-670,
    /// "Interrupting Codex now completes and tears down an unfinished
    /// automation").
    static func endsTurn(signal: String) -> Bool {
        firstLine(signal) != "idle"
    }

    /// The window a hook's report file names: `agent-status-<win>.txt`, the
    /// tab's replaceable status, or `agent-status-<win>-handin-<nonce>.txt`,
    /// a hand-in in a file of its own that no later report can replace
    /// (Finding CWE-362). Nil for anything else.
    static func reportWindow(fileName name: String) -> Int? {
        guard name.hasPrefix("agent-status-"), name.hasSuffix(".txt") else { return nil }
        let stem = name.dropFirst("agent-status-".count).dropLast(".txt".count)
        if let w = Int(stem), w >= 0 { return w }
        guard let r = stem.range(of: "-handin-"), let w = Int(stem[..<r.lowerBound]), w >= 0,
              !stem[r.upperBound...].isEmpty,
              stem[r.upperBound...].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else { return nil }
        return w
    }

    /// Whether the report is a task agent's deliberate hand-in
    /// (`agent-status.sh handin`): a `done` carrying a `handin` line. A plain
    /// `done` is only a turn's end -- a provider crash ends one too -- and
    /// hands no task in (`CodingTask.explicitHandIn`). No hook sends it.
    /// A reporter staged before this (a workspace up since before the app
    /// was updated) writes the word as its first line instead.
    static func handsIn(signal: String) -> Bool {
        if firstLine(signal) == "handin" { return true }
        guard firstLine(signal) == "done" else { return false }
        return signal.split(whereSeparator: \.isNewline).dropFirst()
            .contains { $0.trimmingCharacters(in: .whitespaces) == "handin" }
    }

    /// The branch the hook read from the reporting pane itself when the
    /// turn ended (its `worktree wt/<slug>` line), if any.
    static func reportedWorktree(signal: String) -> String? {
        for line in signal.split(whereSeparator: \.isNewline).dropFirst() {
            let l = line.trimmingCharacters(in: .whitespaces)
            guard l.hasPrefix("worktree ") else { continue }
            let b = l.dropFirst("worktree ".count).trimmingCharacters(in: .whitespaces)
            guard b.count > 3, b.count <= 200, b.hasPrefix("wt/"),
                  b.range(of: #"^[A-Za-z0-9._/@+-]+$"#, options: .regularExpression) != nil else { return nil }
            return b
        }
        return nil
    }

    private static func firstLine(_ signal: String) -> String {
        (signal.split(whereSeparator: \.isNewline).first.map(String.init) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

/// separate kitty process inside the SAME VM — switching tabs just
/// raises that tab's kitty window via the outbox-driven guest agent.
@MainActor
@Observable
final class TabsModel {
    @MainActor
    @Observable
    final class Tab: Identifiable {
        let id: UUID
        // @Observable makes per-property changes drive SwiftUI redraws,
        // so updating `label` from the title-poll path live-refreshes
        // the pill without us having to replace the array slot.
        var label: String
        /// The real tmux window index — used for select/close (windows can have
        /// gaps after closes, so position ≠ index).
        var index: Int
        /// Set when this tab is a `docker exec` attach window (tmux @container
        /// option); such tabs are nested under their container in the source-list
        /// instead of shown as a top-level tab.
        var containerID: String?
        /// The tab's working directory — used to gate the "New worktree" menu
        /// (only shown when the cwd is inside a git repo, resolved lazily).
        var cwd: String?
        /// This tab's worktree branch (`wt/<slug>`), if it's a worktree window.
        var worktreeBranch: String?
        /// The branch this worktree was cut from — its immediate merge parent.
        var parentBranch: String?
        /// The main worktree's path — where merges/removes run for this tree.
        var rootRepo: String?
        /// Pretty label shown instead of `label` for worktree tabs.
        var display: String?
        /// The cwd's git toplevel if it's a repo (gates "New worktree" and
        /// roots the file-explorer pane); empty for non-repo cwds. For a
        /// worktree tab this is the worktree checkout dir.
        var repoRoot: String?
        /// This tab's coding-agent status — per agent, per tab. Driven by the
        /// MITM proxy (working, non-Claude) and Claude's per-window hooks
        /// (working / done / needsInput). Drives the status dot on the icon.
        var agentStatus: AgentStatus = .done {
            didSet { if agentStatus == .needsInput, oldValue != .needsInput { needsInputSince = Date() } }
        }
        /// When it last began waiting on the user (nil: since before this
        /// tab was seen): an answer given after it answered that wait
        /// (`AnswerHolds`).
        var needsInputSince: Date?
        /// The tmux window id ("@12"), from the guest's own roster; nil on a
        /// mirrored one or from an older guest. Never reused while tmux lives,
        /// unlike `index`: it tells a launch's new tab apart (`AgentSessionStore`).
        var windowID: String?
        init(label: String, index: Int = 0, containerID: String? = nil,
             cwd: String? = nil, worktreeBranch: String? = nil,
             parentBranch: String? = nil, rootRepo: String? = nil,
             display: String? = nil, repoRoot: String? = nil,
             windowID: String? = nil, id: UUID = UUID()) {
            self.label = label
            self.index = index
            self.containerID = containerID
            self.cwd = cwd
            self.worktreeBranch = worktreeBranch
            self.parentBranch = parentBranch
            self.rootRepo = rootRepo
            self.display = display
            self.repoRoot = repoRoot
            self.windowID = windowID
            self.id = id
        }

        var isWorktree: Bool { !(worktreeBranch?.isEmpty ?? true) }
        var isGitRepo: Bool { !(repoRoot?.isEmpty ?? true) }
        /// What the tab strip should show.
        var shownLabel: String {
            if let d = display, !d.isEmpty { return d }
            return label
        }
    }

    var tabs: [Tab] = []
    var activeIndex: Int = 0
    /// `tabs` is the guest's live roster. False for the placeholder pill a
    /// fresh boot shows and for the pills rebuilt from a suspend snapshot
    /// (labels only — every one at index 0): nothing to bind sessions to,
    /// or to judge them by, until tmux has reported.
    var rosterLive = false

    /// All docker containers in this VM (running + stopped), refreshed ~every 2s
    /// from the guest. Drives the source-list Docker sub-tree and the dashboard.
    var dockerContainers: [DockerContainer] = []
    /// Local docker images — only refreshed while a dashboard is open (gated).
    var dockerImages: [DockerImage] = []
    /// Named docker volumes — only refreshed while a dashboard is open (gated).
    var dockerVolumes: [DockerVolume] = []
    /// Most recent docker action failure (run/start/stop/remove), shown as a
    /// banner in the dashboard until dismissed.
    var dockerError: String?
    /// In-flight detached `docker run` progress (pull/start), nil when idle.
    var dockerRunStatus: DockerRunStatus?
    /// qemu arch suffixes currently emulated (binfmt_misc), dashboard-only.
    var binfmtArches: [String] = []
    /// True once we've received a binfmt probe (distinguishes "none" from
    /// "not yet known" so the UI doesn't flash the install button).
    var binfmtProbed = false
    var accentHex: String = "#3B82F6"
    /// Most recent VM IP reported by the guest's xinitrc loop. Surfaced
    /// in the toolbar; click to copy.
    var ipAddress: String?

    /// VM vitals for the workspace dashboard, refreshed ~every 1.5s from the
    /// guest's vmstat loop: aggregate CPU%, memory used/total (KB), 1-min load.
    var vmCPU: Double = 0
    var vmMemUsedKB: Int = 0
    var vmMemTotalKB: Int = 0
    var vmLoad: Double = 0
    /// Guest root-FS usage from df (KB) — the filesystem's own truth,
    /// preferred over the host-side CoW clone allocation (which overstates:
    /// blocks the guest freed stay materialized in the clone). 0 = not
    /// reported yet (booting, or an older guest agent).
    var vmDiskUsedKB: Int = 0
    var vmDiskTotalKB: Int = 0
    /// Listening sockets from the guest's ports loop (~every 3s). The dashboard
    /// renders the non-loopback subset.
    var vmListeningPorts: [ListeningPort] = []
    /// Drives the red toolbar indicator. True when the Mac is enrolled
    /// with bromure.io AND this session's profile is NOT in private
    /// mode — i.e. session metadata is being shipped upstream.
    /// ACAppDelegate.refreshStreamingState() pushes updates here.
    var streamingActive: Bool = false

    /// True when ≥2 providers have a usable credential — gates whether the
    /// title-bar lightning toggle can be engaged (it's always shown).
    var fusionConfigurable: Bool = false
    /// Runtime on/off for Fusion this session. Only meaningful when
    /// `fusionConfigurable`. Flipped by the lightning toggle; mirrored into
    /// the MITM engine so the proxy hot path sees the change.
    var fusionEngaged: Bool = false

    /// Local-inference engine status for this session's title-bar badge.
    /// nil = no local model (cloud session), so the badge is hidden.
    var engineStatus: EngineStatus?
    enum EngineStatus: Equatable {
        case starting(String)   // provisioning / loading the model
        case ready(String)      // serving (model label)
        case failed(String)
    }

    var activeTab: Tab? {
        tabs.indices.contains(activeIndex) ? tabs[activeIndex] : nil
    }
}

// MARK: - Sidebar list model

/// Drives the unpeel-style source-list. One `VMEntry` per running VM hosted in
/// the unified window; each entry carries the pane's live `TabsModel` so the
/// nested tab rows update in place.
@MainActor
@Observable
final class SessionListModel {
    @MainActor
    @Observable
    final class VMEntry: Identifiable {
        let id: Profile.ID
        var name: String
        var accentHex: String
        /// The pane's tab model — shared by reference, so tab labels / active
        /// index / thinking state refresh the sidebar rows live.
        let model: TabsModel
        init(id: Profile.ID, name: String, accentHex: String, model: TabsModel) {
            self.id = id
            self.name = name
            self.accentHex = accentHex
            self.model = model
        }
    }

    /// Per-profile run state shown in the source list.
    enum RunState { case off, booting, running, suspended }

    /// The machine can run a Switchboard (not a Bromure Agent Host).
    var switchboardAvailable = true

    /// Rows/entries that are attached plain Macs (Bromure Agent Host,
    /// MachineLinks.swift), not this app's VMs: listed like one, but never
    /// reconciled or probed as a local workspace.
    var machineIDs: Set<UUID> = []
    /// The sidebar's Native Machines section is unfolded.
    var nativeExpanded = true
    /// Native machines asking to join this host's fleet (the user decides),
    /// and the ones the user blocked.
    var pendingMachines: [FleetMachine] = []
    var blockedMachines: [FleetMachine] = []
    /// "This Mac" (LocalMachine.swift): the attached machine that is the
    /// Mac this app runs on — its row gets the setup and on/off controls.
    var thisMacID: UUID?
    /// While This Mac is on but not attached yet (starting, or served by a
    /// standalone Sidecar, or broken): what its placeholder row says. nil
    /// when it's off or attached.
    var thisMacPlaceholder: String?
    /// The agents installed on This Mac (tool ids), once known: its row
    /// offers setup while there are none.
    var thisMacAgents: [String]?
    /// The entries backed by this app's own VMs.
    var localEntries: [VMEntry] { machineIDs.isEmpty ? entries : entries.filter { !machineIDs.contains($0.id) } }

    /// One row per profile — running or not. Rebuilt wholesale by the
    /// delegate's `refreshSidebar()`; a running row pairs (by id) with a
    /// `VMEntry` that carries the live tab model for its nested tab rows.
    struct ProfileRow: Identifiable, Equatable {
        let id: Profile.ID
        var name: String
        var accentHex: String
        var state: RunState
        var compromised: Bool
        /// Squelch is on for it, and what it saved so far (nil: nothing yet,
        /// or a machine Squelch doesn't reach).
        var squelch = false
        var squelchSummary: SquelchSummary? = nil
        /// The workspace's notes (markdown source), for the row's tooltip.
        var notes = ""

        /// The notes' opening, for a tooltip: the first five lines, at most
        /// 300 characters, an ellipsis when there is more. Empty when none.
        var notesExcerpt: String {
            let trimmed = notes.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return "" }
            let lines = trimmed.split(separator: "\n", omittingEmptySubsequences: false)
            var excerpt = lines.prefix(5).joined(separator: "\n")
            var cut = lines.count > 5
            if excerpt.count > 300 {
                excerpt = String(excerpt.prefix(300))
                cut = true
            }
            excerpt = excerpt.trimmingCharacters(in: .whitespacesAndNewlines)
            return cut ? excerpt + "…" : excerpt
        }
    }

    /// Running, attached panes — carry live tab models.
    var entries: [VMEntry] = []
    /// Running workspaces with no window here (a server's headless VMs),
    /// from their live roster: the sessions in them bind and read as live
    /// like anyone's, but they have no sidebar tabs or pane to select.
    var headlessEntries: [VMEntry] = []

    /// A workspace's tabs for session bookkeeping — windowed or headless.
    func sessionEntry(_ id: Profile.ID) -> VMEntry? {
        entries.first { $0.id == id } ?? headlessEntries.first { $0.id == id }
    }
    /// Every profile, in display order — the source list's top level.
    var profileRows: [ProfileRow] = []
    var selectedID: Profile.ID?
    /// Set when a VM's Docker dashboard is the active stage surface — highlights
    /// that VM's Docker node in the source list.
    var dockerSelectedID: Profile.ID?
    /// True when the Grid is the active stage surface.
    /// What's on stage belongs to no machine (the inbox, the task board,
    /// automations): the toolbar names none, nor its keys. The last one
    /// picked stays selected underneath.
    var stageHasNoMachine: Bool { inboxSelected || taskBoardSelected || automationBoardSelected }

    var gridSelected = false {
        didSet { if gridSelected != oldValue { onGridSelectedChange?(gridSelected) } }
    }
    /// The Grid came or went — the window collapses its side panes for it.
    @ObservationIgnored var onGridSelectedChange: ((Bool) -> Void)?
    /// Set when an automation's editor is the active stage surface —
    /// highlights its row in the Automations section.
    var automationSelectedID: UUID?
    /// True when the automation kanban board is the active stage surface.
    var automationBoardSelected = false
    /// True when the coding-task kanban board is the active stage surface.
    var taskBoardSelected = false
    /// The decisions inbox is the stage surface (the main window's home).
    var inboxSelected = false
    /// The sidebar's Tasks "+" was clicked: the board opens a blank task's
    /// editor and clears this.
    var newTaskRequested = false
    /// True when the sidebar is collapsed to the icon rail.
    var sidebarCollapsed = false
    /// True when the right-hand file-explorer pane is open. Drives the
    /// toolbar button tint and the pane's own context/polling.
    var filePaneOpen = false
    /// True while the Sandbox drawer (blocked connections, proposals) is open.
    var policyDrawerOpen = false
    /// Workspaces known to run with nothing restricting their traffic (no
    /// OpenShell policy, no organization boundary, no Bromure Firewall rule
    /// that restricts): no shield, no drawer. Unknown (a fat client's older
    /// host) isn't in it.
    var unsandboxedProfileIDs: Set<Profile.ID> = []
    /// The Sandbox drawer can show this workspace.
    func hasSandboxDrawer(_ id: Profile.ID?) -> Bool {
        guard let id else { return false }
        return !unsandboxedProfileIDs.contains(id)
    }
    /// When each workspace's drawer was last looked at: the toolbar badge
    /// counts blocks since.
    var policyDrawerSeen: [UUID: Date] = [:]
    /// The workspace the stage shows: with a session on stage, that
    /// session's machine — not whichever machine was selected last.
    var stageProfileID: UUID? {
        (sessionsFirst && selectedSessionID != nil) ? (selectedSessionProfileID ?? selectedID) : selectedID
    }
    /// True when the agentic browser pane is open. Drives the toolbar tint.
    /// (Local window; set from the selected pane's browser state.)
    var browserPaneOpen = false
    /// Fat client: the workspaces whose agentic browser is open. The remote
    /// toolbar's globe tints from `contains(selectedID)`, so — because both this
    /// set and `selectedID` are observed — it stays correct per-workspace as the
    /// selection changes, without the local window's single-Bool bookkeeping.
    /// Mirrors `RemoteHostWindow.browserOpen`.
    var browserOpenWorkspaces: Set<Profile.ID> = []
    /// True when the SELECTED pane is showing the beautified transcript view
    /// (desktop-app look) instead of the raw terminal. Per-pane state mirrored
    /// here so the toolbar toggle can tint; updated on selection + flip.
    var beautifiedActive = false
    /// The session on stage is showing its terminal, not its chat (see
    /// `SessionTerminalPreference`): the toolbar pill offers the chat back.
    var sessionTerminalShown = false

    // MARK: Sessions-first

    /// The sidebar leads with agent sessions (grouped by what they need from
    /// the user) and folds the machines away; off = the classic workspace
    /// source list.
    var sessionsFirst = false
    /// The session on stage (its live chat, the launch surface, or the
    /// ended/asleep page).
    var selectedSessionID: UUID?
    /// The selected session's machine and folder — what the Files pane
    /// follows (the session's, even when its tab is gone or asleep).
    var selectedSessionProfileID: Profile.ID?
    var selectedSessionCwd: String?
    /// The new-session screen is the stage surface.
    var newSessionSelected = false
    /// "Machines" disclosure in the session sidebar.
    var machinesExpanded = false

    /// The Machines sections as the user left them, for a window that opens.
    /// Only the user's own clicks are kept: "Show the Linux machine" and the
    /// like unfold the list for now.
    func restoreMachineFolds(_ defaults: UserDefaults = .standard) {
        machinesExpanded = defaults.object(forKey: "sidebar.machinesExpanded") as? Bool ?? machinesExpanded
        nativeExpanded = defaults.object(forKey: "sidebar.nativeExpanded") as? Bool ?? nativeExpanded
    }
    func toggleMachines(_ defaults: UserDefaults = .standard) {
        machinesExpanded.toggle()
        defaults.set(machinesExpanded, forKey: "sidebar.machinesExpanded")
    }
    func toggleNativeMachines(_ defaults: UserDefaults = .standard) {
        nativeExpanded.toggle()
        defaults.set(nativeExpanded, forKey: "sidebar.nativeExpanded")
    }
    /// The Kubernetes cluster whose dashboard is the active stage surface.
    var kubeSelectedID: UUID?
    /// The container registry whose dashboard is the active stage surface.
    var registrySelectedID: UUID?
    /// The room on stage (its grid of sessions + its Switchboard), and the
    /// focused cell's machine and folder — what the Files pane follows then.
    var selectedRoomID: UUID?
    var roomFocusProfileID: Profile.ID?
    var roomFocusCwd: String?
    /// ⌘ is held down in the window: the sidebar shows each session's
    /// ⌘1–9 number.
    var commandHeld = false
    /// ⌘K asked for the "New Branch" sheet of this session; its header
    /// opens it and clears this.
    var newBranchRequest: UUID?
    /// The sidebar's search text.
    var sidebarFilter = ""
}

/// Right-click actions on a tab row. Handled by the window, which reads the
/// tab's worktree metadata and dispatches to the delegate (dialogs + guest
/// commands).
enum TabAction {
    case newWorktree        // any tab whose cwd is a git repo
    case merge              // a worktree tab → merge into an ancestor
    case attachTerminal     // a worktree tab → open a plain terminal in its checkout
    case removeWorktree     // a worktree tab → discard (remove + delete branch)
    case resolveConflicts   // a "Merge → …" tab → spawn the agent to resolve
    case createAutomation   // any tab → automation editor seeded with its cwd
}

/// Nesting depth of a tab in the worktree tree: 0 for ordinary tabs, N for a
/// worktree whose parent chain (by `parentBranch` → an ancestor's
/// `worktreeBranch`) is N deep. An attached terminal — a plain tab tagged with
/// `parentBranch` but no `worktreeBranch` — nests one step under its worktree
/// the same way. Drives the source-list indentation so worktrees-off-worktrees
/// read as nested. Capped so a deep tree can't march off the sidebar.
@MainActor
func worktreeDepth(of tab: TabsModel.Tab, in tabs: [TabsModel.Tab]) -> Int {
    guard tab.isWorktree || !(tab.parentBranch?.isEmpty ?? true) else { return 0 }
    var depth = 1
    var parentBranch = tab.parentBranch
    var guardCount = 0
    while let pb = parentBranch, !pb.isEmpty, guardCount < 8 {
        guard let parent = tabs.first(where: { $0.worktreeBranch == pb }) else { break }
        depth += 1
        parentBranch = parent.parentBranch
        guardCount += 1
    }
    return min(depth, 6)
}

extension ProfileColor {
    /// Hex form for use in the AppKit/SwiftUI mix.
    var hexInUI: String {
        switch self {
        case .blue:   "#3B82F6"
        case .red:    "#EF4444"
        case .green:  "#22C55E"
        case .orange: "#F97316"
        case .purple: "#A855F7"
        case .pink:   "#EC4899"
        case .teal:   "#14B8A6"
        case .gray:   "#6B7280"
        }
    }
}

// MARK: - Home rollback points

/// One rollback point of a workspace's home image, as the Rewind sheet
/// lists it: the boot it was taken at, and the space its copy takes up.
/// Shared with the fat client, which reads them off the server.
struct HomeCheckpoint: Identifiable, Equatable, Sendable {
    let id: String
    let createdAt: Date
    let allocatedBytes: Int64
}

// MARK: - Mirrored rosters

extension TabsModel {
    /// Take a tmux roster as a server reports it in /state (`vms[].tabs`:
    /// index, title, cwd, agentStatus, worktree fields, active) — the fat
    /// client's mirror and bromure-ac's attached machines (MachineLinks.swift).
    func applyRoster(_ roster: [[String: Any]]) {
        if tabs.count > roster.count {
            tabs.removeLast(tabs.count - roster.count)
        }
        while tabs.count < roster.count {
            tabs.append(TabsModel.Tab(label: "", index: 0))
        }
        var activePos = activeIndex
        for (i, t) in roster.enumerated() {
            let tab = tabs[i]
            let idx = t["index"] as? Int ?? i
            let title = t["title"] as? String ?? "shell"
            if tab.index != idx { tab.index = idx }
            if tab.label != title { tab.label = title }
            // `title` is already display-or-label; mirror it into `display` so
            // `shownLabel`, worktree ordering and the Merge-tab check all work.
            let display: String? = title
            if tab.display != display { tab.display = display }
            let wb = t["worktreeBranch"] as? String
            if tab.worktreeBranch != wb { tab.worktreeBranch = wb }
            let pb = t["parentBranch"] as? String
            if tab.parentBranch != pb { tab.parentBranch = pb }
            let rr = t["rootRepo"] as? String
            if tab.rootRepo != rr { tab.rootRepo = rr }
            let repoRoot = t["repoRoot"] as? String
            if tab.repoRoot != repoRoot { tab.repoRoot = repoRoot }
            let cwd = t["cwd"] as? String
            if tab.cwd != cwd { tab.cwd = cwd }
            let containerID = t["containerID"] as? String
            if tab.containerID != containerID { tab.containerID = containerID }
            if let s = t["agentStatus"] as? String, let st = AgentStatus(rawValue: s) {
                if tab.agentStatus != st { tab.agentStatus = st }
            } else if tab.agentStatus != .done {
                tab.agentStatus = .done
            }
            if (t["active"] as? Bool) == true { activePos = i }
        }
        if activePos >= tabs.count { activePos = max(0, tabs.count - 1) }
        if activeIndex != activePos { activeIndex = activePos }
    }
}

/// A native machine as the fleet's admission lists name it.
struct FleetMachine: Identifiable, Equatable, Sendable {
    let id: UUID
    var name: String

    /// `pendingMachines` / `blockedMachines` of /state.
    static func list(_ any: Any?) -> [FleetMachine] {
        ((any as? [[String: Any]]) ?? []).compactMap { d in
            guard let id = (d["id"] as? String).flatMap(UUID.init(uuidString:)) else { return nil }
            return FleetMachine(id: id, name: d["name"] as? String ?? "Mac")
        }
    }
}

/// What the user can do about a native machine and a host's fleet.
enum FleetAction: Sendable {
    /// Let a waiting (or blocked) machine in.
    case allow
    /// Refuse it, now and from now on (drops it if it's in).
    case block
    /// Forget a blocked machine's answer: it asks again when it next dials.
    case unblock
}

/// Sessions-first: whether a session opens as its chat or its terminal. The
/// toolbar's Linux pill flips it, and it holds for every session from then on.
/// Separate from `ui.beautifiedTranscript`, the default for a machine's own
/// tabs: that one reads false for anyone who never set it, and a session is
/// a chat until the user asks otherwise.
enum SessionTerminalPreference {
    static let key = "ui.sessionTerminalView"

    static var enabled: Bool {
        get { UserDefaults.standard.bool(forKey: key) }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    /// The stage shows the terminal only when it's preferred and there is one
    /// to show. A launch keeps its page, however its tab is doing. An agent
    /// that exited still has its tab, which is what the user asked to see.
    static func showsTerminal(prefers: Bool, tabLive: Bool, launching: Bool) -> Bool {
        prefers && tabLive && !launching
    }

    /// What a live session's stage is planned from. The surface is part of it:
    /// with the same key, a flip re-plans nothing and the pill does nothing.
    static func liveKey(terminal: Bool, profileID: UUID, tab: Int) -> String {
        "\(terminal ? "terminal" : "live"):\(profileID.uuidString):\(tab)"
    }
}
