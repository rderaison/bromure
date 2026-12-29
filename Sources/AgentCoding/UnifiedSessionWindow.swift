import AppKit
import SandboxEngine
import SwiftUI
@preconcurrency import Virtualization

/// NSHostingView that never lets a mouse-down move the host window, so a
/// drag inside SwiftUI content (row drag-and-drop, selection) isn't stolen by
/// the window's `isMovableByWindowBackground`.
final class NonMovableHostingView<Content: View>: NSHostingView<Content> {
    override var mouseDownCanMoveWindow: Bool { false }
}

/// Thin invisible strip over the sidebar divider that resizes the sidebar on
/// drag. Reports the proposed new width (mouse x in its superview's coords),
/// then fires `onResizeEnd` on mouse-up so the final width can be persisted
/// without writing every intermediate drag position.
final class SidebarResizeHandle: NSView {
    var onResize: ((CGFloat) -> Void)?
    var onResizeEnd: (() -> Void)?
    override var mouseDownCanMoveWindow: Bool { false }
    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .resizeLeftRight)
    }
    override func mouseDragged(with event: NSEvent) {
        guard let sv = superview else { return }
        onResize?(sv.convert(event.locationInWindow, from: nil).x)
    }
    override func mouseUp(with event: NSEvent) {
        onResizeEnd?()
    }
}

// SessionListModel, TabAction and worktreeDepth moved to SessionModels.swift
// (platform-independent) so the iOS fat client can compile them without this
// AppKit window file.

/// A tab paired with its position in `model.tabs` (the select/close APIs
/// speak model positions). `id` delegates to the tab so SwiftUI rows keep
/// their identity when only the display order changes.
struct DisplayOrderedTab: Identifiable {
    let idx: Int
    let tab: TabsModel.Tab
    var id: ObjectIdentifier { tab.id }
}

/// Tabs in sidebar display order: roster order for top-level tabs, with
/// every nested tab (a worktree, or a parentBranch-tagged terminal/merge/PR
/// tab) pulled directly under its parent. tmux appends new windows at the
/// end of the roster, which used to strand a fresh worktree's indented row
/// under whatever tab happened to be listed last instead of its parent.
@MainActor
func worktreeDisplayOrdered(_ tabs: [TabsModel.Tab]) -> [DisplayOrderedTab] {
    var children: [Int: [Int]] = [:]
    var roots: [Int] = []
    for (i, tab) in tabs.enumerated() {
        var parent: Int?
        // Worktree-off-worktree / attached terminal / merge / PR tab: the
        // parent is the tab checked out at our parentBranch.
        if let pb = tab.parentBranch, !pb.isEmpty {
            parent = tabs.firstIndex(where: { $0 !== tab && $0.worktreeBranch == pb })
        }
        // Depth-1 worktree (cut from a plain branch): the repo tab it was
        // created from — the one whose git toplevel is our main checkout.
        if parent == nil, tab.isWorktree,
           let root = tab.rootRepo, !root.isEmpty {
            parent = tabs.firstIndex(where: { $0.repoRoot == root })
        }
        if let p = parent, p != i {
            children[p, default: []].append(i)
        } else {
            roots.append(i)
        }
    }
    var out: [DisplayOrderedTab] = []
    var seen = Set<Int>()
    func emit(_ i: Int) {
        guard seen.insert(i).inserted else { return }   // cycle guard
        out.append(DisplayOrderedTab(idx: i, tab: tabs[i]))
        for c in children[i] ?? [] { emit(c) }
    }
    for r in roots { emit(r) }
    // Orphan cycles (shouldn't happen) keep roster order at the end.
    for i in tabs.indices where !seen.contains(i) { emit(i) }
    return out
}

/// Coarse per-tab activity derived from the foreground program tmux reports as
/// the window label — honest signal from data we already have, no guest change.
enum TabActivity {
    case agent      // a coding agent is in the foreground
    case shell      // an idle shell / other program

    private static let agentBinaries: Set<String> = [
        "claude", "codex", "grok", "kimi", "omp", "hermes", "muse", "kimi-code", "kimi-co",
        "aider", "goose", "amp", "opencode",
        "gemini", "cursor", "llm", "ollama", "node", "python", "python3",
    ]

    init(label: String) {
        let head = label.lowercased()
            .split(whereSeparator: { $0 == " " || $0 == "/" }).first.map(String.init) ?? ""
        self = Self.agentBinaries.contains(head) ? .agent : .shell
    }
}

extension NSWindow {
    /// Keep the titlebar opaque even when the window itself is non-opaque.
    ///
    /// Framebuffer transparency for translucent profiles needs `isOpaque = false`
    /// so the alpha composites against the desktop — but combined with a
    /// transparent titlebar (which we use for browser-style window dragging)
    /// that would make the titlebar see-through too. Injecting a solid backing as
    /// the rear-most subview of the titlebar container keeps the chrome solid
    /// while leaving only the framebuffer translucent. Idempotent.
    func installOpaqueTitlebarBacking() {
        guard let themeFrame = contentView?.superview,
              let titlebar = themeFrame.subviews.first(where: {
                  $0.className == "NSTitlebarContainerView"
              }) else { return }
        let id = NSUserInterfaceItemIdentifier("io.bromure.opaqueTitlebar")
        if titlebar.subviews.contains(where: { $0.identifier == id }) { return }
        let backing = WindowColorBackingView(frame: titlebar.bounds)
        backing.identifier = id
        backing.autoresizingMask = [.width, .height]
        backing.wantsLayer = true
        titlebar.addSubview(backing, positioned: .below, relativeTo: nil)
    }
}

/// A layer painted the titlebar color under the view's OWN effective
/// appearance, re-resolved whenever that changes — a color resolved once at
/// install time froze the titlebar to the appearance of that moment (white
/// in a dark window when the app's appearance differs from the system's, or
/// after a light↔dark switch).
private final class WindowColorBackingView: NSView {
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.backgroundColor = NSColor.acTitlebar.cgColor
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

// MARK: - Stage split (chat | browser | files)

/// The widths rules the chat stage and its right-hand panes share — the
/// local window and a fat-client mirror both lay out chat | browser | files
/// and must protect the chat the same way (B15/B19, WS-E). `area` is the
/// width the three share (the window minus the sidebar).
enum StageSplit {
    /// The chat's floor: below ~360 pt a prompt wraps to a word a line and
    /// the header can't fit, so the side panes give way instead.
    static let chatMinWidth: CGFloat = 360
    /// Chromium's minimum window width (B18). A window too narrow for chat +
    /// browser squeezes it further (the chat's floor wins) and the browser
    /// overscans its display to keep the page whole.
    static let browserMinWidth: CGFloat = BrowserDisplaySizing.minPaneWidth
    static let browserMaxWidth: CGFloat = 1400

    /// The widest the browser may be: never so wide the chat drops under its
    /// floor, nor past the hard max — never under the browser's own floor
    /// either (the 999 chat floor then squeezes it, see `chatFloor`).
    static func clampBrowser(_ desired: CGFloat, area: CGFloat, fileWidth: CGFloat) -> CGFloat {
        let available = area - fileWidth - chatMinWidth
        return max(browserMinWidth, min(desired, min(browserMaxWidth, available)))
    }

    /// Opening the browser where chat + browser + files can't all fit folds
    /// the Files pane in the same move.
    static func foldsFiles(area: CGFloat, fileWidth: CGFloat) -> Bool {
        area > 0 && fileWidth > 0 && area - fileWidth - chatMinWidth < browserMinWidth
    }

    /// The chat's floor as a constraint: beats the pane widths (which are
    /// high-but-not-required), yields last.
    @MainActor
    static func chatFloor(_ view: NSView) -> NSLayoutConstraint {
        let c = view.widthAnchor.constraint(greaterThanOrEqualToConstant: chatMinWidth)
        c.priority = .init(999)
        return c
    }
}

// MARK: - Unified window

/// The shared, unpeel-style window: a left source-list of every running VM with
/// its tabs nested underneath, and a single framebuffer stage on the right
/// showing the selected tab's VM. Hosts many `SessionPane`s at once and is the
/// default home for sessions (popped-out VMs leave it for a `TabbedSessionWindow`).
@MainActor
final class UnifiedSessionWindow: NSWindow, SessionPaneHost {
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
                    // A session's page paints the stage the canvas colour too
                    // (setSessionHeader) — only while one is shown, and opaque.
                    if self.sessionHeaderHost?.isHidden == false, self.isOpaque {
                        self.stage.layer?.backgroundColor = NSColor.acCanvas.cgColor
                    }
                }
            }
        }
    }

    weak var acDelegate: ACAppDelegate?
    let listModel = SessionListModel()

    private var hostedPanes: [SessionPane] = []
    private(set) var selectedID: Profile.ID?

    /// Where the selected pane's framebuffer container is mounted.
    private let paneSlot: NSView
    /// The right-hand container holding the framebuffer. Its backing flips to
    /// clear for translucent profiles so the framebuffer blends to the desktop.
    private let stage = NSView()
    /// Shown when the selected profile has no mounted framebuffer — a Start
    /// card for an off/suspended profile, or a generic empty state.
    private var emptyStateHost: NSHostingView<EmptyStageView>!
    private var sidebarHost: NonMovableHostingView<SessionSidebar>!
    /// The pane currently mounted in the stage, if any. Drives the empty state.
    private var mountedPane: SessionPane?

    /// Full-bleed overlay on top of the stage that shows the Docker dashboard
    /// for the selected VM. Hidden unless `dockerSelectedID` is set.
    private let dockerSlot = NSView()
    private var dockerHosting: NSHostingView<DockerDashboardView>?
    /// The VM whose Docker dashboard is currently shown (nil = none).
    private var dockerSelectedID: Profile.ID?
    /// Full-bleed overlay showing a Kubernetes cluster's dashboard.
    private let kubeSlot = NSView()
    private var kubeHosting: NSHostingView<KubeDashboardView>?
    private var kubeSelectedID: UUID?
    /// The "New Kubernetes cluster" / "New registry" sheet while it's up.
    private var kubeSheetWindow: NSWindow?
    /// Full-bleed overlay showing a container registry's dashboard.
    private let registrySlot = NSView()
    private var registryHosting: NSHostingView<KubeRegistryDashboardView>?
    private var registrySelectedID: UUID?
    /// Full-bleed overlay showing the VM dashboard (vitals + config) for the
    /// selected workspace. Hidden unless `vmDashboardSelectedID` is set.
    private let vmDashboardSlot = NSView()
    private var vmDashboardHosting: NSHostingView<VMDashboardView>?
    private var vmDashboardSelectedID: Profile.ID?
    /// Full-bleed overlay hosting the automation editor (sidebar
    /// "Automations" section). nil id + visible slot = composing a new one.
    private let automationSlot = NSView()
    private var automationHosting: NSHostingView<AutomationEditorView>?
    /// Automation kanban board overlay — same full-bleed slot pattern.
    private let kanbanSlot = NSView()
    private var kanbanHosting: NSHostingView<AutomationHubView>?
    /// The Automations hub's navigation (tab, selected finding, filters).
    let automationHub = AutomationHubModel()
    /// Coding-task kanban board overlay.
    private let taskBoardSlot = NSView()
    private var taskBoardHosting: NSHostingView<CodingKanbanView>?
    /// The decisions inbox: the home surface.
    private let inboxSlot = NSView()
    private var inboxHosting: NSHostingView<DecisionInboxView>?
    let inbox = DecisionInboxModel(host: nil)
    /// Sessions-first stage. `sessionSlot` is an overlay (below the header)
    /// for what a session shows when its chat isn't on screen (the launch
    /// surface, the ended/asleep page, the new-session screen);
    /// `sessionHeaderHost` is the strip above every session surface.
    private let sessionSlot = NSView()
    private var sessionHosting: NSView?
    private var sessionHeaderHost: NSHostingView<SessionHeaderView>!
    private var sessionHeaderHeight: NSLayoutConstraint?
    private(set) var selectedSessionID: UUID?
    /// What the stage currently shows for the selected session — re-presenting
    /// only when this changes keeps the surface's state alive.
    private var sessionPresentationKey: String?
    /// Manual screenshots: the fixture chat on stage (DemoMode).
    /// The chat on stage for a session on an attached machine, and the
    /// terminal controllers of those machines (MachineChat.swift).
    private var machineChat: BeautifiedSessionModel?
    private var machineTerms: [UUID: TerminalSessionController] = [:]
    private var demoChat: BeautifiedSessionModel?
    /// Set once the home selection ran, so reopening the window doesn't
    /// yank the user off a machine they picked on purpose.
    private(set) var didShowHome = false
    /// The (session, batch of changes) the Files pane last popped up for —
    /// see `revealChangedFiles`.
    private var revealedChangesKey: String?
    private var sessionReconcileTimer: Timer?
    private static let sessionHeaderHeightValue: CGFloat = 66
    private static let selectedSessionKey = "sessions.selected"
    private var automationEditorVisible = false
    /// The editor's draft differs from what's stored (reported by the view).
    /// Consulted by clearAutomationEditor so navigating away warns first.
    private var automationDraftDirty = false
    private var toolbarDelegate: UnifiedToolbarDelegate?

    /// The user-curated terminal grid (phase 2): membership persists here,
    /// surfaces live in `gridView` while the grid is showing.
    let gridStore = GridLayoutStore()
    private let gridSlot = NSView()
    private var gridView: GridStageView?

    /// Collapsible + resizable sidebar. ⌃⌘S toggles; the divider drag handle
    /// resizes, collapsing to the rail under `sidebarMinWidth` and expanding
    /// back past it. Grid mode especially wants the full window width.
    private var sidebarWidthConstraint: NSLayoutConstraint?
    private var sidebarDivider: NSBox?
    private(set) var sidebarCollapsed = false
    /// The preferred (expanded) width: what ⌃⌘S expand restores, and what is
    /// persisted to defaults. Set at init and at drag-end while expanded.
    private var expandedSidebarWidth: CGFloat = 220
    /// Below this, a drag collapses to the rail; above it, expands back.
    private static let sidebarMinWidth: CGFloat = 100
    private static let sidebarMaxWidth: CGFloat = 600
    private static let sidebarDefaultWidth: CGFloat = 264
    private static let sidebarRailWidth: CGFloat = 44
    private static let sidebarWidthKey = "ac.sidebarWidth"
    private static let sidebarCollapsedKey = "ac.sidebarCollapsed"

    /// Right-hand file explorer (⌃⌘E / toolbar button; drag its divider under
    /// the min width to close). Lives INSIDE the stage so the grid/docker/vm
    /// overlays cover it — it's a main-window-mode surface only. Data comes
    /// from the guest over the shell vsock (see FileExplorer.swift).
    let fileExplorerModel = FileExplorerModel()
    private var filePaneHost: NonMovableHostingView<FileExplorerPane>!
    /// The Sandbox drawer, floating over the stage's right edge.
    private var policyDrawerHost: NSView?
    private var policyDrawerTrailing: NSLayoutConstraint?
    private var filePaneWidthConstraint: NSLayoutConstraint?
    private var filePaneResizeHandle: SidebarResizeHandle?
    private(set) var filePaneOpen = false
    /// Preferred width — restored on open, persisted at drag-end.
    private var expandedFilePaneWidth: CGFloat = 260
    private static let filePaneMinWidth: CGFloat = 200
    private static let filePaneMaxWidth: CGFloat = 1000
    private static let filePaneDefaultWidth: CGFloat = 260
    private static let filePaneWidthKey = "ac.filePaneWidth"
    private static let filePaneOpenKey = "ac.filePaneOpen"

    /// Right-hand agentic browser pane (⌃⌘B). A split like the file explorer
    /// but wider (default ~half the stage — see browser.png), and the
    /// outermost right split (sits right of the file pane when both are open).
    /// Lives inside the stage so the grid/docker/vm overlays cover it.
    ///
    /// One ephemeral browser VM PER WORKSPACE: models + controllers are keyed
    /// by Profile.id and created lazily. The single pane host shows the
    /// selected workspace's browser (swapped on selection); the others keep
    /// running/suspended off-screen. An empty placeholder model backs the host
    /// until a workspace's browser is shown.
    private let browserPlaceholderModel = BrowserPaneModel()
    /// What the pane shows for a workspace whose browser is turned off.
    private let browserOffModel: BrowserPaneModel = {
        let m = BrowserPaneModel()
        m.placeholderStatus = NSLocalizedString("The web browser is turned off for this workspace.",
                                                comment: "browser pane, browser disabled in the workspace's settings")
        return m
    }()
    private var browserModels: [Profile.ID: BrowserPaneModel] = [:]
    private var browserControllers: [Profile.ID: WorkspaceBrowserController] = [:]
    /// Which workspace's browser the pane currently displays.
    private var shownBrowser: Profile.ID?
    private var browserPaneHost: NonMovableHostingView<BrowserPaneView>!
    private var browserPaneWidthConstraint: NSLayoutConstraint?
    private var browserPaneResizeHandle: SidebarResizeHandle?
    /// Workspaces whose browser pane the user has opened. The pane is one
    /// global split, but its open/closed state is remembered PER workspace:
    /// switching workspaces animates the pane to match the newly selected
    /// one, so a browser opened in A doesn't spawn one in B and isn't lost
    /// when you return to A. A workspace's browser lives (hidden →
    /// suspended) as long as its pane stays open; collapsing ITS pane is
    /// what arms teardown.
    private var browserPaneOpenWorkspaces: Set<Profile.ID> = []
    /// Sessions whose browser pane is open, with their machine. A session on
    /// stage has its own open/closed state (the browser VM is still the
    /// machine's): opened in one session, it doesn't follow you to the next
    /// session on that machine — the Switchboard, say.
    private var browserPaneOpenSessions: [UUID: Profile.ID] = [:]
    /// The session on stage, when it's live — the only kind that can show a
    /// browser (asleep, it has no toolbar globe to close one with).
    private var liveSessionOnStage: AgentSession? {
        guard let sid = selectedSessionID, !listModel.newSessionSelected,
              let s = acDelegate?.sessionRecord(sid) else { return nil }
        // Demo fixture (doc/video captures): its live sessions have no VM.
        if DemoMode.isLive(s.id) { return s }
        // An attached machine has no pane of its own: its link says it's up.
        guard pane(s.profileID) != nil || acDelegate?.attachedMachines[s.profileID]?.connected == true,
              SessionHome.liveTabPosition(for: s, in: listModel) != nil else { return nil }
        return s
    }
    /// Whether the pane is open for what's on stage: the live session's own
    /// state; nothing for an asleep session or the new-session screen; else
    /// the SELECTED workspace's.
    var browserPaneOpen: Bool {
        if listModel.gridSelected { return false }   // the Grid has the whole stage
        if selectedSessionID != nil || listModel.newSessionSelected {
            guard let s = liveSessionOnStage else { return false }
            return browserPaneOpenSessions[s.id] != nil
        }
        guard let id = selectedID else { return false }
        return browserPaneOpenWorkspaces.contains(id)
    }
    private var expandedBrowserPaneWidth: CGFloat = 640
    /// The pane's floor: Chromium's minimum window width (B18) — narrower,
    /// the page used to be clipped on the right. Only a window too narrow to
    /// hold chat + browser squeezes it further (the chat's floor wins); the
    /// browser then overscans its display to keep the page whole.
    static let browserPaneMinWidth: CGFloat = StageSplit.browserMinWidth
    /// Dragging the pane under this closes it; between this and the floor
    /// the drag just holds at the floor.
    private static let browserPaneCloseWidth: CGFloat = 380
    private static let browserPaneDefaultWidth: CGFloat = 640
    /// Floor the terminal/pane slot keeps when the browser pane is open —
    /// the clamp that stops the pane from growing the window off-screen.
    /// It is also the chat's floor: below ~360 pt a prompt wraps to a word
    /// a line and the header can't fit (B15), so the side panes give way
    /// (the Files pane doesn't pop open, the browser closes it) instead.
    static let terminalSlotMinWidth: CGFloat = StageSplit.chatMinWidth
    private static let browserPaneWidthKey = "ac.browserPaneWidth"

    init(acDelegate: ACAppDelegate) {
        self.acDelegate = acDelegate
        self.paneSlot = NSView()

        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 1320, height: 860),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        title = "Bromure"
        titleVisibility = .hidden
        listModel.sessionsFirst = UserDefaults.standard.bool(forKey: "ui.sessionsFirst")
        // Browser parity for window dragging: a transparent unified titlebar +
        // movable-by-background means clicks on the toolbar's empty areas (the
        // grey capsule, gaps) drag the window, while the pills/buttons still
        // receive their own clicks. The framebuffer and sidebar consume their
        // own events, so they never initiate a drag.
        titlebarAppearsTransparent = true
        toolbarStyle = .unified
        isMovableByWindowBackground = true
        animationBehavior = .none

        // ---- Sidebar (left) ----
        let sidebar = SessionSidebar(
            model: listModel,
            gridStore: gridStore,
            onSelectGrid: { [weak self] in self?.showGrid() },
            onRemoveGridCell: { [weak self] id in self?.gridStore.remove(id: id) },
            onFocusGridCell: { [weak self] id in
                self?.showGrid()
                self?.gridStore.focusedCellID = id
            },
            onDropGridPayload: { [weak self] payload in
                guard let self,
                      let decoded = GridDragPayload.decode(payload) else { return false }
                self.addToGrid(profileID: decoded.profileID,
                               windowIndex: decoded.windowIndex,
                               label: decoded.label)
                return true
            },
            onAddAllToGrid: { [weak self] id in self?.addAllWorktreesToGrid(profileID: id) },
            onSelect:    { [weak self] id in self?.selectWorkspaceName(id) },
            onSelectTab: { [weak self] id, idx in
                guard let self else { return }
                if let m = self.acDelegate?.attachedMachines[id] {
                    self.showMachineTab(m, position: idx)
                    return
                }
                // A tab from the Machines list is a plain terminal, even one
                // that hosts a session — the toolbar's Session pill leads back.
                self.clearSessionStage()
                self.selectTab(profileID: id, index: idx)
            },
            onNewTab:    { [weak self] id in self?.newTab(profileID: id) },
            onCloseTab:  { [weak self] id, idx in self?.closeTab(profileID: id, index: idx) },
            onTabAction: { [weak self] id, idx, action in self?.handleTabAction(profileID: id, index: idx, action: action) },
            onSelectDocker: { [weak self] id in self?.showDockerDashboard(id) },
            onOpenContainer: { [weak self] id, cid in self?.showDockerDashboard(id, container: cid) },
            onDetachVM:  { [weak self] id in self?.acDelegate?.popOutVM(id) },
            onCloseVM:   { [weak self] id in self?.acDelegate?.closeVMFromSidebar(id) },
            onStart:     { [weak self] id in self?.acDelegate?.startProfile(id) },
            onShutdown:  { [weak self] id in self?.acDelegate?.shutdownProfile(id) },
            onSuspend:   { [weak self] id in self?.acDelegate?.suspendProfile(id) },
            onRestart:   { [weak self] id in self?.acDelegate?.restartProfile(id) },
            onEdit:      { [weak self] id in self?.acDelegate?.sidebarEditProfile(id) },
            onDuplicate: { [weak self] id in self?.acDelegate?.sidebarDuplicateProfile(id) },
            onReset:     { [weak self] id in self?.acDelegate?.sidebarResetProfile(id) },
            onDelete:    { [weak self] id in self?.acDelegate?.sidebarDeleteProfile(id) },
            onCompromise: { [weak self] id, action in self?.acDelegate?.sidebarCompromise(id, action) },
            // Option-click runs the credential wizard first (same as the
            // Workspaces menu's alternate item), so the new workspace starts
            // pre-filled from this Mac's config files.
            onNewProfile: { [weak self] in
                self?.acDelegate?.beginNewWorkspace(
                    withWizard: NSEvent.modifierFlags.contains(.option))
            },
            automationStore: acDelegate.scheduledAutomationStore,
            findingStore: acDelegate.findingStore,
            onNewAutomation:    { [weak self] in self?.showAutomationEditor(nil) },
            onShowAutomationBoard: { [weak self] in self?.showAutomationBoard() },
            taskStore: acDelegate.codingTaskStore,
            onShowTaskBoard: { [weak self] in self?.showTaskBoard() },
            onNewTask: { [weak self] in
                guard let self else { return }
                self.showTaskBoard()
                self.listModel.newTaskRequested = true
            },
            sessionStore: acDelegate.homeSessionStore,
            roomStore: acDelegate.agentRoomStore,
            inbox: inbox,
            onShowInbox: { [weak self] tab in self?.showInbox(tab: tab) },
            onNewSession: { [weak self] in self?.showNewSession() },
            onSelectSession: { [weak self] id in self?.selectSession(id) },
            sessionActions: sessionStageActions,
            contentSearch: { TranscriptSearchIndex.shared.matches($0) },
            lastReply: { TranscriptSearchIndex.shared.lastReply($0) },
            kubeStore: acDelegate.kubeClusterStore,
            onSelectKube: { [weak self] id in self?.showKubeDashboard(id) },
            onNewKube: { [weak self] in self?.showNewKubeCluster() },
            onKubeAction: { [weak self] id, action in self?.performKubeAction(id, action) },
            onSelectRegistry: { [weak self] id in self?.showRegistryDashboard(id) },
            onNewRegistry: { [weak self] in self?.showNewRegistry() },
            onRegistryAction: { [weak self] id, action in self?.performRegistryAction(id, action) },
            onSelectConnector: { _ in ConnectorWindowController.show() },
            onConnectorAction: { id, action in ConnectorWindowController.perform(id, action) },
            onRewindHome: { [weak self] id in self?.showRewindHome(id) },
            onFleet: { [weak self] id, action in self?.acDelegate?.fleetAction(id, action, on: self) },
            onMachine: { [weak self] id, action in self?.nativeMachineAction(id, action) })
        // Native machines asking to join this Mac's fleet.
        fleetPrompter = FleetAdmissionPrompter(
            model: listModel, hostName: { nil }, window: { [weak self] in self },
            act: { [weak self] id, action in self?.acDelegate?.fleetAction(id, action, on: self) })
        // NonMovable so a drag inside the sidebar — notably dragging a tab
        // row onto the Grid — selects/drags the row instead of moving the
        // whole window (the window is isMovableByWindowBackground).
        let sidebarHost = NonMovableHostingView(rootView: sidebar)
        sidebarHost.translatesAutoresizingMaskIntoConstraints = false
        // Default sizing, unlike the fat client's sidebar: without it the
        // window collapsed to its header (118 pt) and couldn't be resized, even
        // past a contentMinSize. It costs nothing while rows animate: the
        // working dot's pulse is scale and opacity, which SwiftUI draws without
        // measuring, and the unread orb turns in Core Animation (0 measure
        // passes each; SidebarRedrawTests). What re-measured the sidebar on a
        // busy server was its rows being rebuilt on every roster pass, which
        // no longer happens. Anything that animates in the sidebar has to keep
        // it that way.
        self.sidebarHost = sidebarHost

        // Empty stage — shows the selected off/suspended profile's Start card.
        self.emptyStateHost = NSHostingView(rootView: EmptyStageView(
            model: listModel,
            onStart: { [weak self] id in self?.acDelegate?.startProfile(id) }))

        // ---- Stage (right): just the framebuffer slot. The per-VM controls
        // live in the window toolbar now, so the framebuffer fills full height.
        stage.translatesAutoresizingMaskIntoConstraints = false
        stage.wantsLayer = true
        stage.layer?.backgroundColor = NSColor.black.cgColor
        // B14: nothing on the stage ever draws over the sidebar (a header
        // wider than its slot was centred and spilled left across it).
        stage.clipsToBounds = true
        paneSlot.clipsToBounds = true
        paneSlot.translatesAutoresizingMaskIntoConstraints = false
        emptyStateHost.translatesAutoresizingMaskIntoConstraints = false
        // Pinned to the stage on all sides, hidden or not: never size the window.
        emptyStateHost.sizingOptions = []
        stage.addSubview(paneSlot)
        stage.addSubview(emptyStateHost)
        // Tasks-first: the header strip above a live session's pane. Height 0
        // and hidden until a task is on stage.
        let headerHost = NSHostingView(rootView: SessionHeaderView(
            store: acDelegate.homeSessionStore, model: listModel, actions: sessionStageActions))
        headerHost.translatesAutoresizingMaskIntoConstraints = false
        headerHost.sizingOptions = []
        // Opaque, window-colored: the stage behind it is black (terminal
        // backing), and any slack between the header's content and its slot
        // must read as window, never as a black bar.
        headerHost.wantsLayer = true
        headerHost.clipsToBounds = true
        paintCanvas(headerHost)
        headerHost.isHidden = true
        self.sessionHeaderHost = headerHost
        stage.addSubview(headerHost)
        let headerHeight = headerHost.heightAnchor.constraint(equalToConstant: 0)
        self.sessionHeaderHeight = headerHeight
        // File-explorer pane (right edge of the stage) + its drag handle.
        // Added BEFORE the docker/vm/grid overlays so those cover it — the
        // pane and its resize handle are main-window-mode surfaces only.
        let explorerPane = FileExplorerPane(
            model: fileExplorerModel, listModel: listModel,
            onAutoSetOpen: { [weak self] open in
                guard let self else { return }
                // Sessions-first: the Files pane opens and closes by hand
                // only (⌃⌘E, the toolbar, the Linux strip). Neither a repo
                // showing up nor a switch to a session outside one moves it.
                if self.listModel.sessionsFirst { return }
                self.setFilePaneOpen(open, animated: true)
            },
            onWorktreeAction: { [weak self] action in
                // Act on the selected workspace's active tab (by its array index
                // in the pane's tab roster — what handleTabAction expects).
                guard let self, let id = self.selectedID, let p = self.pane(id),
                      let active = p.model.activeTab,
                      let idx = p.model.tabs.firstIndex(where: { $0 === active })
                else { return }
                self.handleTabAction(profileID: id, index: idx, action: action)
            })
        let filePaneHost = NonMovableHostingView(rootView: explorerPane)
        filePaneHost.translatesAutoresizingMaskIntoConstraints = false
        filePaneHost.clipsToBounds = true   // squish cleanly during open/close
        // Our width constraint is the ONLY size authority. By default an
        // NSHostingView adds a REQUIRED min-width from its SwiftUI content,
        // which beats the width-0 "closed" constant and leaves a phantom
        // strip of window (desktop shows through on translucent profiles).
        filePaneHost.sizingOptions = []
        self.filePaneHost = filePaneHost
        stage.addSubview(filePaneHost)
        let filePaneHandle = SidebarResizeHandle()
        filePaneHandle.translatesAutoresizingMaskIntoConstraints = false
        self.filePaneResizeHandle = filePaneHandle
        stage.addSubview(filePaneHandle)
        // Browser pane (outermost right split) + its drag handle. Same
        // main-window-mode treatment as the file pane: added before the
        // docker/vm/grid overlays so those cover it.
        let browserPane = BrowserPaneView(model: browserPlaceholderModel)
        let browserPaneHost = NonMovableHostingView(rootView: browserPane)
        browserPaneHost.translatesAutoresizingMaskIntoConstraints = false
        browserPaneHost.clipsToBounds = true
        browserPaneHost.sizingOptions = []   // our width constraint is the sole authority
        browserPaneHost.isHidden = true
        self.browserPaneHost = browserPaneHost
        stage.addSubview(browserPaneHost)
        let browserPaneHandle = SidebarResizeHandle()
        browserPaneHandle.translatesAutoresizingMaskIntoConstraints = false
        browserPaneHandle.isHidden = true
        self.browserPaneResizeHandle = browserPaneHandle
        stage.addSubview(browserPaneHandle)
        // The browser pane closes via ⌃⌘B / the toolbar globe (the compact tab
        // bar has no close-pane control of its own).
        // Docker dashboard overlay — added last so it sits above the framebuffer
        // and empty-state. Opaque background so it fully covers the VM behind it.
        dockerSlot.translatesAutoresizingMaskIntoConstraints = false
        dockerSlot.wantsLayer = true
        paintCanvas(dockerSlot)
        dockerSlot.isHidden = true
        stage.addSubview(dockerSlot)
        // Kubernetes cluster dashboard overlay — same treatment.
        kubeSlot.translatesAutoresizingMaskIntoConstraints = false
        kubeSlot.wantsLayer = true
        paintCanvas(kubeSlot)
        kubeSlot.isHidden = true
        stage.addSubview(kubeSlot)
        registrySlot.translatesAutoresizingMaskIntoConstraints = false
        registrySlot.wantsLayer = true
        paintCanvas(registrySlot)
        registrySlot.isHidden = true
        stage.addSubview(registrySlot)
        // Automation editor overlay — same full-bleed pattern as Docker.
        automationSlot.translatesAutoresizingMaskIntoConstraints = false
        automationSlot.wantsLayer = true
        paintCanvas(automationSlot)
        automationSlot.isHidden = true
        stage.addSubview(automationSlot)
        // Automation kanban board overlay — same treatment.
        kanbanSlot.translatesAutoresizingMaskIntoConstraints = false
        kanbanSlot.wantsLayer = true
        paintCanvas(kanbanSlot)
        kanbanSlot.isHidden = true
        stage.addSubview(kanbanSlot)
        // Coding-task kanban board overlay — same treatment.
        taskBoardSlot.translatesAutoresizingMaskIntoConstraints = false
        taskBoardSlot.wantsLayer = true
        paintCanvas(taskBoardSlot)
        taskBoardSlot.isHidden = true
        stage.addSubview(taskBoardSlot)
        inboxSlot.translatesAutoresizingMaskIntoConstraints = false
        inboxSlot.wantsLayer = true
        paintCanvas(inboxSlot)
        inboxSlot.isHidden = true
        stage.addSubview(inboxSlot)
        // Tasks-first stage overlay (task detail / inline review / composer).
        sessionSlot.translatesAutoresizingMaskIntoConstraints = false
        sessionSlot.wantsLayer = true
        sessionSlot.clipsToBounds = true
        paintCanvas(sessionSlot)
        sessionSlot.isHidden = true
        stage.addSubview(sessionSlot)
        // VM dashboard overlay — same treatment as the Docker overlay.
        vmDashboardSlot.translatesAutoresizingMaskIntoConstraints = false
        vmDashboardSlot.wantsLayer = true
        paintCanvas(vmDashboardSlot)
        vmDashboardSlot.isHidden = true
        stage.addSubview(vmDashboardSlot)
        // Grid overlay — topmost stage surface.
        gridSlot.translatesAutoresizingMaskIntoConstraints = false
        gridSlot.wantsLayer = true
        gridSlot.layer?.backgroundColor = NSColor.black.cgColor
        gridSlot.isHidden = true
        stage.addSubview(gridSlot)
        NSLayoutConstraint.activate([
            gridSlot.topAnchor.constraint(equalTo: stage.topAnchor),
            gridSlot.leadingAnchor.constraint(equalTo: stage.leadingAnchor),
            gridSlot.trailingAnchor.constraint(equalTo: stage.trailingAnchor),
            gridSlot.bottomAnchor.constraint(equalTo: stage.bottomAnchor),
        ])
        NSLayoutConstraint.activate([
            vmDashboardSlot.topAnchor.constraint(equalTo: stage.topAnchor),
            vmDashboardSlot.leadingAnchor.constraint(equalTo: stage.leadingAnchor),
            vmDashboardSlot.trailingAnchor.constraint(equalTo: stage.trailingAnchor),
            vmDashboardSlot.bottomAnchor.constraint(equalTo: stage.bottomAnchor),
        ])
        // File-pane sizing: restore the persisted width; closed = 0pt + hidden.
        // High-but-not-required priority so the framebuffer's minimum width
        // wins over the pane on narrow windows.
        let fpStored = UserDefaults.standard.double(forKey: Self.filePaneWidthKey)
        expandedFilePaneWidth = fpStored >= Self.filePaneMinWidth
            ? fpStored : Self.filePaneDefaultWidth
        filePaneOpen = UserDefaults.standard.bool(forKey: Self.filePaneOpenKey)
        listModel.filePaneOpen = filePaneOpen
        filePaneHost.isHidden = !filePaneOpen
        filePaneHandle.isHidden = !filePaneOpen
        let filePaneWidth = filePaneHost.widthAnchor.constraint(
            equalToConstant: filePaneOpen ? expandedFilePaneWidth : 0)
        filePaneWidth.priority = .defaultHigh
        self.filePaneWidthConstraint = filePaneWidth
        // Same shape as the sidebar handle: proposed width from the mouse x,
        // measured from the RIGHT edge; under the minimum closes the pane.
        filePaneHandle.onResize = { [weak self] x in
            guard let self, self.filePaneOpen else { return }
            let width = self.stage.bounds.width - x
            if width < Self.filePaneMinWidth {
                self.setFilePaneOpen(false, animated: true)
            } else {
                self.filePaneWidthConstraint?.constant = min(Self.filePaneMaxWidth, width)
            }
        }
        filePaneHandle.onResizeEnd = { [weak self] in
            guard let self, self.filePaneOpen,
                  let w = self.filePaneWidthConstraint?.constant,
                  w >= Self.filePaneMinWidth else { return }
            self.expandedFilePaneWidth = w
            UserDefaults.standard.set(w, forKey: Self.filePaneWidthKey)
        }
        // Browser-pane sizing: closed = 0pt + hidden (opened on demand, not
        // persisted — the ephemeral browser doesn't survive a restart).
        let bpStored = UserDefaults.standard.double(forKey: Self.browserPaneWidthKey)
        expandedBrowserPaneWidth = bpStored >= Self.browserPaneMinWidth
            ? bpStored : Self.browserPaneDefaultWidth
        let browserPaneWidth = browserPaneHost.widthAnchor.constraint(equalToConstant: 0)
        browserPaneWidth.priority = .defaultHigh
        self.browserPaneWidthConstraint = browserPaneWidth
        browserPaneHandle.onResize = { [weak self] x in
            guard let self, self.browserPaneOpen else { return }
            // Middle pane: its right edge is the file pane's left edge, so
            // subtract the file pane's width (0 when closed) from the stage
            // right edge before measuring.
            let fileW = self.filePaneOpen ? (self.filePaneWidthConstraint?.constant ?? 0) : 0
            let width = self.stage.bounds.width - fileW - x
            if width < Self.browserPaneCloseWidth {
                self.setBrowserPaneOpen(false, animated: true)
            } else {
                self.browserPaneWidthConstraint?.constant = self.clampedBrowserPaneWidth(width)
            }
        }
        browserPaneHandle.onResizeEnd = { [weak self] in
            guard let self, self.browserPaneOpen,
                  let w = self.browserPaneWidthConstraint?.constant,
                  w >= Self.browserPaneMinWidth else { return }
            self.expandedBrowserPaneWidth = w
            UserDefaults.standard.set(w, forKey: Self.browserPaneWidthKey)
        }
        let paneSlotMin = StageSplit.chatFloor(paneSlot)   // beats the pane width, yields last
        NSLayoutConstraint.activate([
            // The task header sits above the pane, spanning the pane's width
            // (never the right-hand browser/file splits).
            headerHost.topAnchor.constraint(equalTo: stage.topAnchor),
            headerHost.leadingAnchor.constraint(equalTo: stage.leadingAnchor),
            headerHost.trailingAnchor.constraint(equalTo: paneSlot.trailingAnchor),
            headerHeight,
            paneSlot.topAnchor.constraint(equalTo: headerHost.bottomAnchor),
            paneSlot.leadingAnchor.constraint(equalTo: stage.leadingAnchor),
            paneSlot.trailingAnchor.constraint(equalTo: browserPaneHost.leadingAnchor),
            paneSlot.bottomAnchor.constraint(equalTo: stage.bottomAnchor),
            paneSlotMin,
            filePaneHost.topAnchor.constraint(equalTo: stage.topAnchor),
            filePaneHost.bottomAnchor.constraint(equalTo: stage.bottomAnchor),
            // Right-split chain: paneSlot | browserPane | filePane | stage edge
            // (terminal, browser, files). Both right panes collapse to width 0
            // when closed, so paneSlot fills whatever they leave.
            filePaneHost.trailingAnchor.constraint(equalTo: stage.trailingAnchor),
            filePaneWidth,
            // 8pt grab strip over the pane's leading edge, full height.
            filePaneHandle.centerXAnchor.constraint(equalTo: filePaneHost.leadingAnchor),
            filePaneHandle.topAnchor.constraint(equalTo: stage.topAnchor),
            filePaneHandle.bottomAnchor.constraint(equalTo: stage.bottomAnchor),
            filePaneHandle.widthAnchor.constraint(equalToConstant: 8),
            browserPaneHost.topAnchor.constraint(equalTo: stage.topAnchor),
            browserPaneHost.bottomAnchor.constraint(equalTo: stage.bottomAnchor),
            browserPaneHost.trailingAnchor.constraint(equalTo: filePaneHost.leadingAnchor),
            browserPaneWidth,
            browserPaneHandle.centerXAnchor.constraint(equalTo: browserPaneHost.leadingAnchor),
            browserPaneHandle.topAnchor.constraint(equalTo: stage.topAnchor),
            browserPaneHandle.bottomAnchor.constraint(equalTo: stage.bottomAnchor),
            browserPaneHandle.widthAnchor.constraint(equalToConstant: 8),
            emptyStateHost.topAnchor.constraint(equalTo: paneSlot.topAnchor),
            emptyStateHost.leadingAnchor.constraint(equalTo: paneSlot.leadingAnchor),
            emptyStateHost.trailingAnchor.constraint(equalTo: paneSlot.trailingAnchor),
            emptyStateHost.bottomAnchor.constraint(equalTo: paneSlot.bottomAnchor),
            dockerSlot.topAnchor.constraint(equalTo: stage.topAnchor),
            dockerSlot.leadingAnchor.constraint(equalTo: stage.leadingAnchor),
            dockerSlot.trailingAnchor.constraint(equalTo: stage.trailingAnchor),
            dockerSlot.bottomAnchor.constraint(equalTo: stage.bottomAnchor),
            kubeSlot.topAnchor.constraint(equalTo: stage.topAnchor),
            kubeSlot.leadingAnchor.constraint(equalTo: stage.leadingAnchor),
            kubeSlot.trailingAnchor.constraint(equalTo: stage.trailingAnchor),
            kubeSlot.bottomAnchor.constraint(equalTo: stage.bottomAnchor),
            registrySlot.topAnchor.constraint(equalTo: stage.topAnchor),
            registrySlot.leadingAnchor.constraint(equalTo: stage.leadingAnchor),
            registrySlot.trailingAnchor.constraint(equalTo: stage.trailingAnchor),
            registrySlot.bottomAnchor.constraint(equalTo: stage.bottomAnchor),
            automationSlot.topAnchor.constraint(equalTo: stage.topAnchor),
            automationSlot.leadingAnchor.constraint(equalTo: stage.leadingAnchor),
            automationSlot.trailingAnchor.constraint(equalTo: stage.trailingAnchor),
            automationSlot.bottomAnchor.constraint(equalTo: stage.bottomAnchor),
            kanbanSlot.topAnchor.constraint(equalTo: stage.topAnchor),
            kanbanSlot.leadingAnchor.constraint(equalTo: stage.leadingAnchor),
            kanbanSlot.trailingAnchor.constraint(equalTo: stage.trailingAnchor),
            kanbanSlot.bottomAnchor.constraint(equalTo: stage.bottomAnchor),
            taskBoardSlot.topAnchor.constraint(equalTo: stage.topAnchor),
            taskBoardSlot.leadingAnchor.constraint(equalTo: stage.leadingAnchor),
            taskBoardSlot.trailingAnchor.constraint(equalTo: stage.trailingAnchor),
            taskBoardSlot.bottomAnchor.constraint(equalTo: stage.bottomAnchor),
            inboxSlot.topAnchor.constraint(equalTo: stage.topAnchor),
            inboxSlot.leadingAnchor.constraint(equalTo: stage.leadingAnchor),
            inboxSlot.trailingAnchor.constraint(equalTo: stage.trailingAnchor),
            inboxSlot.bottomAnchor.constraint(equalTo: stage.bottomAnchor),
            // Below the task header, so the header (when shown) tops every
            // task surface — the live pane and the overlays alike.
            sessionSlot.topAnchor.constraint(equalTo: headerHost.bottomAnchor),
            sessionSlot.leadingAnchor.constraint(equalTo: stage.leadingAnchor),
            // Only as wide as the pane: the browser and Files splits to the
            // right stay beside every session surface, never under it.
            sessionSlot.trailingAnchor.constraint(equalTo: paneSlot.trailingAnchor),
            sessionSlot.bottomAnchor.constraint(equalTo: stage.bottomAnchor),
        ])

        // ---- Layout: resizable sidebar | divider | framebuffer stage ----
        // Plain Auto Layout (no NSSplitView) so the stage deterministically
        // fills everything to the right of the sidebar — Mail.app shape. Width
        // is user-resizable via a drag handle over the divider, persisted.
        let root = NSView()
        sidebarHost.translatesAutoresizingMaskIntoConstraints = false
        let divider = NSBox()
        divider.boxType = .separator
        // Opaque backing behind the hairline. `separatorColor` has alpha, and
        // on translucent-profile windows (isOpaque = false, clear background)
        // this 1pt column would otherwise composite straight onto the desktop
        // — a see-through slit between the sidebar and the terminal.
        divider.wantsLayer = true
        paintCanvas(divider)
        divider.translatesAutoresizingMaskIntoConstraints = false
        let resizeHandle = SidebarResizeHandle()
        resizeHandle.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(sidebarHost)
        root.addSubview(divider)
        root.addSubview(stage)
        root.addSubview(resizeHandle)   // above the divider so it gets the drag
        var stored = UserDefaults.standard.double(forKey: Self.sidebarWidthKey)
        // Once: rows now give the title the room, so a sidebar sized for
        // the old layout widens to the new default.
        if !UserDefaults.standard.bool(forKey: "ac.sidebarWidth.v2") {
            UserDefaults.standard.set(true, forKey: "ac.sidebarWidth.v2")
            if stored >= Self.sidebarMinWidth, stored < Self.sidebarDefaultWidth {
                stored = Self.sidebarDefaultWidth
                UserDefaults.standard.set(stored, forKey: Self.sidebarWidthKey)
            }
        }
        // Once: the Archived fold used to stay open after revealing one
        // selection; start closed again.
        if !UserDefaults.standard.bool(forKey: "sessions.archivedFold.v3") {
            UserDefaults.standard.set(true, forKey: "sessions.archivedFold.v3")
            UserDefaults.standard.set(false, forKey: "sessions.archivedExpanded")
        }
        let initialWidth = stored >= Self.sidebarMinWidth ? stored : Self.sidebarDefaultWidth
        expandedSidebarWidth = initialWidth
        let sidebarWidth = sidebarHost.widthAnchor.constraint(equalToConstant: initialWidth)
        self.sidebarWidthConstraint = sidebarWidth
        // As the user left it.
        listModel.restoreMachineFolds()
        setSidebarCollapsed(UserDefaults.standard.bool(forKey: Self.sidebarCollapsedKey), animated: false)
        self.sidebarDivider = divider
        sidebarHost.clipsToBounds = true   // squish cleanly during collapse
        // Dragging under the minimum snaps to the icon rail; dragging back
        // past it expands again — the drag handle IS the collapse control.
        resizeHandle.onResize = { [weak self] x in
            guard let self else { return }
            if x < Self.sidebarMinWidth {
                self.setSidebarCollapsed(true, animated: true)
            } else {
                self.setSidebarCollapsed(false, animated: false)
                self.sidebarWidthConstraint?.constant = min(Self.sidebarMaxWidth, x)
            }
        }
        // Persist the preferred width once, at drag end — never the transient
        // widths passed through on the way to a collapse.
        resizeHandle.onResizeEnd = { [weak self] in
            guard let self, !self.sidebarCollapsed,
                  let w = self.sidebarWidthConstraint?.constant else { return }
            self.expandedSidebarWidth = w
            UserDefaults.standard.set(w, forKey: Self.sidebarWidthKey)
        }
        NSLayoutConstraint.activate([
            sidebarHost.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sidebarHost.topAnchor.constraint(equalTo: root.topAnchor),
            sidebarHost.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            sidebarWidth,

            divider.leadingAnchor.constraint(equalTo: sidebarHost.trailingAnchor),
            divider.topAnchor.constraint(equalTo: root.topAnchor),
            divider.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            divider.widthAnchor.constraint(equalToConstant: 1),

            // 8pt grab strip centered on the divider, full height.
            resizeHandle.centerXAnchor.constraint(equalTo: divider.centerXAnchor),
            resizeHandle.topAnchor.constraint(equalTo: root.topAnchor),
            resizeHandle.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            resizeHandle.widthAnchor.constraint(equalToConstant: 8),

            stage.leadingAnchor.constraint(equalTo: divider.trailingAnchor),
            stage.topAnchor.constraint(equalTo: root.topAnchor),
            stage.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            stage.trailingAnchor.constraint(equalTo: root.trailingAnchor),
        ])
        contentView = root

        // ---- Window toolbar: per-selected-VM controls + IP ----
        let toolbarBar = UnifiedToolbarBar(
            model: listModel,
            onReboot:    { [weak self] id in self?.acDelegate?.restartProfile(id) },
            onTrace:     { [weak self] id in if let p = self?.pane(id) { self?.acDelegate?.openTraceInspector(for: p.profile) } },
            // Works for a machine that's off too (no pane): by profile id.
            onSettings:  { [weak self] id in self?.acDelegate?.sidebarEditProfile(id) },
            onDetach:    { [weak self] id in self?.acDelegate?.popOutVM(id) },
            onToggleFusion: { [weak self] id, on in if let p = self?.pane(id) { self?.acDelegate?.setFusionEngaged(on, for: p.profile) } },
            onToggleFilePane: { [weak self] in self?.toggleFilePane(nil) },
            onToggleBrowser: { [weak self] in self?.toggleBrowserPane(nil) },
            onTogglePolicyDrawer: { [weak self] in self?.togglePolicyDrawer(nil) },
            onToggleBeautified: { [weak self] id in self?.toggleBeautified(id) },
            keys: keys,
            onKeySettings: { [weak self] id in
                guard let d = self?.acDelegate, let p = d.profile(for: id) else { return }
                d.openEditorWindow(editing: p, category: .credentials)
            },
            onToggleLinux: { [weak self] in self?.toggleLinux() },
            onDetails: { [weak self] id in self?.showVMDashboard(id) },
            onDeleteCheckpoints: { [weak self] id in self?.acDelegate?.deleteAllCheckpoints(id, from: self) },
            sessionForTab: { [weak self] id, window in
                self?.acDelegate?.sessionRecord(profileID: id, windowIndex: window)?.id
            })
        let tbDelegate = UnifiedToolbarDelegate(rootView: toolbarBar)
        self.toolbarDelegate = tbDelegate
        let bar = NSToolbar(identifier: "io.bromure.ac.unified")
        bar.delegate = tbDelegate
        bar.displayMode = .iconOnly
        bar.showsBaselineSeparator = false
        bar.allowsUserCustomization = false
        toolbarStyle = .unified
        self.toolbar = bar

        // The file explorer's queries run in the selected VM's guest over the
        // shell vsock — never the virtio share (remote-access friendly).
        fileExplorerModel.execProvider = { [weak self] id, command, timeout in
            guard let delegate = self?.acDelegate else {
                throw GuestExecError.vmNotRunning
            }
            return try await delegate.guestExec(profileID: id, command: command,
                                                timeout: timeout)
        }
        fileExplorerModel.typeProvider = { [weak self] id, target, text in
            await self?.acDelegate?.typeOnMachine(profileID: id, target: target, text: text) ?? .unsupported
        }
        // Drag-out / drop-in go over the guest file service.
        fileExplorerModel.fileOpProvider = { [weak self] id, op in
            guard let delegate = self?.acDelegate else {
                throw GuestExecError.vmNotRunning
            }
            return try await delegate.guestFileOp(profileID: id, op: op, timeout: FolderUpload.seconds(for: op))
        }

        updateEmptyState()
        startSessionReconcile()
        TranscriptSearchIndex.shared.onUpdate = { [weak self] ids in
            // Sessions still called "<Agent> in <folder>" take the agent's
            // own title for the conversation, or its first request.
            guard let store = self?.acDelegate?.agentSessionStore else { return }
            let index = TranscriptSearchIndex.shared
            store.adoptTranscriptTitles(ids) { id in
                index.entries[id].map { ($0.agentTitle, $0.firstPrompt) }
            }
        }
        TranscriptSearchIndex.shared.start()
        // Holding ⌘ shows each session's ⌘1–9 number in the sidebar.
        flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            guard let self else { return event }
            let held = event.window === self
                && event.modifierFlags.intersection([.command, .shift, .option, .control]) == [.command]
            if held != self.listModel.commandHeld { self.listModel.commandHeld = held }
            return event
        }
        // A chat's "Changed N files" line: review that turn's files.
        NotificationCenter.default.addObserver(forName: .bromureShowChanges, object: nil, queue: .main) { [weak self] note in
            let files = note.object as? [String]
            let from = note.userInfo?["session"] as? UUID
            let since = note.userInfo?["since"] as? Date
            MainActor.assumeIsolated {
                guard let self, self.isKeyWindow else { return }
                if let id = from ?? self.selectedSessionID, let delegate = self.acDelegate,
                   let s = delegate.sessionRecord(id), SessionHome.hasFolder(s) {
                    delegate.sessionReviews.open(sessionID: id, files: files, since: since)
                } else {
                    self.setFilePaneOpen(true, animated: true)
                }
            }
        }
    }

    // MARK: File-explorer pane

    /// ⌃⌘E / the toolbar's sidebar.right button.
    @objc func toggleFilePane(_ sender: Any?) {
        setFilePaneOpen(!filePaneOpen, animated: true)
    }

    // MARK: Keys panel

    private(set) lazy var keys = SessionKeysModel { [weak self] id, body in
        self?.acDelegate?.sessionKeys(id.uuidString, body: body)
    }

    /// ⌃⌘K / the toolbar's keys pill.
    @objc func toggleKeysPanel(_ sender: Any?) {
        guard listModel.selectedRoomID == nil, !(listModel.sessionsFirst && listModel.newSessionSelected) else { return }
        keys.toggle(listModel.stageProfileID)
    }

    // MARK: Sandbox drawer

    /// ⌃⌘N / the toolbar's shield button.
    @objc func togglePolicyDrawer(_ sender: Any?) {
        // No sandbox on the stage's workspace: no drawer (⌃⌘N included).
        guard listModel.policyDrawerOpen || listModel.hasSandboxDrawer(listModel.stageProfileID) else { return }
        setPolicyDrawerOpen(!listModel.policyDrawerOpen)
    }

    /// E2E (`/debug/fatclient` action policy-drawer): {op: toggle|state}.
    func debugPolicyDrawer(_ p: [String: Any]) -> [String: Any] {
        if (p["op"] as? String) == "toggle" { togglePolicyDrawer(nil) }
        contentView?.layoutSubtreeIfNeeded()
        return RemoteHostWindow.policyDrawerReport(listModel, host: policyDrawerHost, stage: stage)
    }

    func setPolicyDrawerOpen(_ open: Bool) {
        let host = ensurePolicyDrawer()
        listModel.policyDrawerOpen = open
        if open { host.isHidden = false }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            ctx.allowsImplicitAnimation = true
            policyDrawerTrailing?.animator().constant = open ? -10 : 400
            host.animator().alphaValue = open ? 1 : 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.listModel.policyDrawerOpen else { return }
                self.policyDrawerHost?.isHidden = true
            }
        })
    }

    /// Built on first open, on top of everything on the stage.
    private func ensurePolicyDrawer() -> NSView {
        if let h = policyDrawerHost { return h }
        let drawer = PolicyDrawer(
            list: listModel,
            onClose: { [weak self] in self?.setPolicyDrawerOpen(false) },
            onOpenSettings: { [weak self] id in
                // One call: a new editor opens on the pane, an open one is
                // switched to it (the slot set here and never read, when the
                // editor was open, opened a later editor on Firewall).
                guard let d = self?.acDelegate, let p = d.profiles.first(where: { $0.id == id }) else { return }
                d.openEditorWindow(editing: p, category: .firewall)
            })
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

    /// Open/close the right file pane. Closed = width 0 and hidden (no rail);
    /// drag-to-close under the min width lands here too. Open state persists
    /// so the pane comes back after an app restart.
    func setFilePaneOpen(_ open: Bool, animated: Bool, width: CGFloat? = nil) {
        guard open != filePaneOpen else { return }
        filePaneOpen = open
        listModel.filePaneOpen = open
        UserDefaults.standard.set(open, forKey: Self.filePaneOpenKey)
        filePaneResizeHandle?.isHidden = !open
        if open { filePaneHost.isHidden = false }
        let target = open ? (width ?? expandedFilePaneWidth) : 0
        // @Sendable for runAnimationGroup's completion handler; it always fires
        // on the main thread, so the isolation assumption holds.
        let hideWhenClosed: @Sendable () -> Void = { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.filePaneOpen else { return }
                self.filePaneHost.isHidden = true
            }
        }
        if animated {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.18
                ctx.allowsImplicitAnimation = true
                filePaneWidthConstraint?.animator().constant = target
                contentView?.layoutSubtreeIfNeeded()
            }, completionHandler: hideWhenClosed)
        } else {
            filePaneWidthConstraint?.constant = target
            hideWhenClosed()
        }
    }

    // MARK: Browser pane

    /// ⌃⌘B / the toolbar globe. Opening it lazily brings up the workspace's
    /// ephemeral browser VM (phase 2 wires WorkspaceBrowserController here).
    @objc func toggleBrowserPane(_ sender: Any?) {
        setBrowserPaneOpen(!browserPaneOpen, animated: true)
    }

    // MARK: - Per-workspace browsers

    private func browserModel(for id: Profile.ID) -> BrowserPaneModel {
        if let m = browserModels[id] { return m }
        let m = BrowserPaneModel()
        m.onRestart = { [weak self] in self?.rebootBrowser(for: id) }
        browserModels[id] = m
        return m
    }

    /// The workspace's browser controller, created lazily. The MCP server and
    /// the pane both drive through this.
    func browserController(for id: Profile.ID) -> WorkspaceBrowserController {
        if let c = browserControllers[id] { return c }
        let profile = acDelegate?.profiles.first { $0.id == id }
        let c = WorkspaceBrowserController(
            model: browserModel(for: id), workspaceID: id,
            persistent: profile?.browserPersistent ?? false,
            permissions: .init(
                allowUploads: profile?.browserAllowUploads ?? true,
                allowDownloads: profile?.browserAllowDownloads ?? true,
                webcam: profile?.browserWebcam ?? false,
                microphone: profile?.browserMicrophone ?? false),
            loopback: acDelegate?.isAttachedMachine(id) != true ? nil : MachineLoopbackProxy(tunnel: { port in
                MachineStream.open({ MachineLinkHub.shared.open(id, verb: "control", timeout: 10) },
                                   "/vms/\(id.uuidString)/tunnel", ["port": port])
            }))
        browserControllers[id] = c
        return c
    }

    /// Existing controller for the MCP `browser` resolver (nil if never made).
    func existingBrowserController(for id: Profile.ID) -> WorkspaceBrowserController? {
        browserControllers[id]
    }

    /// Boot/resume a workspace's browser for an MCP tool call. When the
    /// agent STARTS a browser for the workspace the user is looking at,
    /// reveal the pane — they asked the agent to browse, so show them the
    /// browser (this also surfaces the first-run install consent card).
    /// Background workspaces boot hidden, and an already-running browser
    /// whose pane the user closed stays closed — later tool calls don't
    /// fight the user's choice.
    func ensureBrowserForMCP(_ id: Profile.ID) {
        guard !browserIsDisabled(id) else { return }
        let controller = browserController(for: id)
        browserRouteLog("server ensure \(id.uuidString.prefix(8)) onStage=\((liveSessionOnStage?.profileID ?? selectedID) == id) paneOpen=\(browserPaneOpen) state=\(controller.state)")
        if (liveSessionOnStage?.profileID ?? selectedID) == id, !browserPaneOpen, controller.state == .idle {
            // Opens the pane AND boots via showBrowser → setVisible(true).
            setBrowserPaneOpen(true, animated: true)
            // …when it does. The pane can stay shut (a selected session
            // that isn't on stage, its pane flag already set) or open only
            // once the window is drawn, and the tool call then waited out
            // its 90 s on a browser nobody started ("The browser didn't come
            // up in time", E2E 28.1 on the headless CI Mac). Still idle:
            // boot it here; the pane shows it whenever it opens.
            if controller.state == .idle { controller.ensureRunning() }
            return
        }
        controller.ensureRunning()
    }

    /// Point the pane at `id`'s browser and mark it visible; hide the
    /// previously-shown one so its collapse timers arm.
    private func showBrowser(for id: Profile.ID) {
        // Turned off in the workspace's settings: nothing boots, the pane
        // says so.
        if browserIsDisabled(id) {
            if let prev = shownBrowser {
                browserControllers[prev]?.setVisible(false, teardownWhenHidden: prev == id)
            }
            shownBrowser = nil
            browserPaneHost.rootView = BrowserPaneView(model: browserOffModel)
            return
        }
        if shownBrowser == id { browserController(for: id).setVisible(true); return }
        if let prev = shownBrowser, prev != id {
            // Hidden by a workspace switch, not a collapse: suspend-only —
            // it must stay resumable until the sidebar itself closes.
            browserControllers[prev]?.setVisible(false, teardownWhenHidden: false)
        }
        shownBrowser = id
        browserPaneHost.rootView = BrowserPaneView(model: browserModel(for: id))
        browserController(for: id).setVisible(true)
    }

    /// Called by `select(profileID:)` when the shown workspace changes:
    /// animate the pane to the newly selected workspace's remembered
    /// open/closed state, swapping (or hiding) the browser accordingly.
    func browserPaneDidChangeWorkspace() {
        applyBrowserPaneState(animated: true)
    }

    /// Stop and discard every workspace browser (window close / app quit).
    func teardownBrowserVM() {
        for (_, c) in browserControllers { c.stop() }
        browserControllers.removeAll()
        browserModels.removeAll()
        browserPaneOpenWorkspaces.removeAll()
        browserPaneOpenSessions.removeAll()
        shownBrowser = nil
    }

    /// True while any workspace still owns a booted browser VM.
    var hasRunningBrowserVMs: Bool {
        browserControllers.values.contains { $0.hasLiveVM }
    }

    /// Awaited teardown of every workspace browser, for the quit path.
    ///
    /// `teardownBrowserVM()` detaches each VM's teardown, which never completes
    /// once the process is exiting — leaving a live VZ VM behind. Quit awaits
    /// this so every browser VM is actually stopped before we terminate.
    func teardownBrowserVMsAwaiting() async {
        let controllers = Array(browserControllers.values)
        browserControllers.removeAll()
        browserModels.removeAll()
        browserPaneOpenWorkspaces.removeAll()
        browserPaneOpenSessions.removeAll()
        shownBrowser = nil
        guard !controllers.isEmpty else { return }
        // NOT bounded here: the caller (AppDelegate.teardownAllBrowserVMs)
        // wraps every window's teardown in one QuitDeadline. A task-group race
        // against a sleep can't bound this — the group awaits the stop child
        // regardless (QH-1).
        await withTaskGroup(of: Void.self) { group in
            for c in controllers {
                group.addTask { @MainActor in await c.stopAndWait() }
            }
        }
    }

    /// Recreate a workspace's browser so changed settings (the
    /// stay-signed-in persistence toggle) take effect now: tear down the
    /// current VM/controller and — when this workspace is front and
    /// center with the pane open — boot the replacement immediately. The
    /// new controller re-reads the saved profile at creation.
    func rebootBrowser(for id: Profile.ID) {
        guard browserControllers[id] != nil else { return }   // never opened
        let wasOpen = browserPaneOpenWorkspaces.contains(id)
        let openSessions = browserPaneOpenSessions.filter { $0.value == id }
        let wasShown = browserPaneOpen && shownBrowser == id
        teardownBrowser(for: id)
        // teardownBrowser clears the workspace's pane-open state; a reboot
        // is transient, so restore it (the browser lives as long as its
        // pane is open).
        if wasOpen { browserPaneOpenWorkspaces.insert(id) }
        browserPaneOpenSessions.merge(openSessions) { a, _ in a }
        if wasShown, (liveSessionOnStage?.profileID ?? selectedID) == id {
            showBrowser(for: id)
        }
    }

    /// The workspace's browser was turned off or on: a running one is torn
    /// down, and an open pane shows what's now in force (the "turned off"
    /// placeholder, or a fresh browser).
    func browserSettingChanged(for id: Profile.ID) {
        let wasOpen = browserPaneOpenWorkspaces.contains(id)
        let openSessions = browserPaneOpenSessions.filter { $0.value == id }
        let onStage = browserPaneOpen && (liveSessionOnStage?.profileID ?? selectedID) == id
        teardownBrowser(for: id)
        if wasOpen { browserPaneOpenWorkspaces.insert(id) }
        browserPaneOpenSessions.merge(openSessions) { a, _ in a }
        if onStage, !DemoMode.isOn { showBrowser(for: id) }
    }

    private func browserIsDisabled(_ id: Profile.ID) -> Bool {
        acDelegate?.profiles.first { $0.id == id }?.browserDisabled == true
    }

    /// Tear down one workspace's browser (its session ended).
    func teardownBrowser(for id: Profile.ID) {
        browserControllers[id]?.stop()
        browserControllers[id] = nil
        browserModels[id] = nil
        browserPaneOpenWorkspaces.remove(id)
        browserPaneOpenSessions = browserPaneOpenSessions.filter { $0.value != id }
        if shownBrowser == id {
            shownBrowser = nil
            browserPaneHost.rootView = BrowserPaneView(model: browserPlaceholderModel)
        }
    }

    func setBrowserPaneOpen(_ open: Bool, animated: Bool) {
        if selectedSessionID != nil || listModel.newSessionSelected {
            guard let s = liveSessionOnStage, open != (browserPaneOpenSessions[s.id] != nil) else { return }
            if open {
                browserPaneOpenSessions[s.id] = s.profileID
                browserPaneOpenWorkspaces.insert(s.profileID)
            } else {
                browserPaneOpenSessions[s.id] = nil
            }
            // Closing arms the machine's browser for teardown only when no
            // other session keeps it open.
            let stillOpen = browserPaneOpenSessions.values.contains(s.profileID)
            if !open, !stillOpen { browserPaneOpenWorkspaces.remove(s.profileID) }
            applyBrowserPaneState(animated: animated,
                                  collapsedWorkspace: open || stillOpen ? nil : s.profileID)
            return
        }
        guard let id = selectedID else { return }
        guard open != browserPaneOpenWorkspaces.contains(id) else { return }
        if open { browserPaneOpenWorkspaces.insert(id) }
        else { browserPaneOpenWorkspaces.remove(id) }
        // collapsedWorkspace = the workspace whose pane the user just
        // closed — only THAT browser is armed for teardown; every other
        // workspace's browser keeps living on its own pane state.
        applyBrowserPaneState(animated: animated, collapsedWorkspace: open ? nil : id)
    }

    /// The widest the browser pane may be right now: never so wide the
    /// terminal slot drops below its minimum, nor past the hard max. This
    /// is what stops opening OR dragging the pane from growing the window
    /// off-screen — the pane-width constraint outranks NSWindow's
    /// windowSizeStayPut, so an over-wide value pushes the window edge
    /// past the screen instead of squeezing the terminal.
    private func clampedBrowserPaneWidth(_ desired: CGFloat, fileWidth: CGFloat? = nil) -> CGFloat {
        let fileW = fileWidth ?? (filePaneOpen ? (filePaneWidthConstraint?.constant ?? 0) : 0)
        return StageSplit.clampBrowser(desired, area: stage.bounds.width, fileWidth: fileW)
    }

    /// Reconcile the pane UI + browser visibility to the SELECTED
    /// workspace's remembered open/closed state. Opening/collapsing the
    /// pane and switching workspaces both funnel here.
    private func applyBrowserPaneState(animated: Bool, collapsedWorkspace: Profile.ID? = nil) {
        let open = browserPaneOpen
        listModel.browserPaneOpen = open
        browserPaneResizeHandle?.isHidden = !open

        if open, let id = liveSessionOnStage?.profileID ?? selectedID {
            browserPaneHost.isHidden = false
            // Boots/resumes id and suspends (never tears down) the
            // previously shown one — it stays alive on its own pane state.
            // The demo fixture has no VM to boot a browser in.
            if !DemoMode.isOn { showBrowser(for: id) }
        } else if let prev = shownBrowser {
            // Pane collapsed for the selected workspace: hide the shown
            // browser. Arm teardown ONLY when the user explicitly closed
            // that workspace's pane; a plain switch-away is suspend-only.
            browserControllers[prev]?.setVisible(false,
                teardownWhenHidden: prev == collapsedWorkspace)
            shownBrowser = nil
        }

        // B15/B19: the browser and the Files pane together can't leave the
        // chat under its floor. Opening the browser where they wouldn't fit
        // folds the Files pane away in the SAME move — one animation to the
        // final widths, not a browser slide followed by a squeeze.
        var foldFiles = false
        let stageW = stage.bounds.width
        if open, filePaneOpen, stageW > 0, browserPaneWidthConstraint?.constant == 0 {
            foldFiles = StageSplit.foldsFiles(area: stageW, fileWidth: filePaneWidthConstraint?.constant ?? 0)
        }
        if foldFiles {
            filePaneOpen = false
            listModel.filePaneOpen = false
            UserDefaults.standard.set(false, forKey: Self.filePaneOpenKey)
            filePaneResizeHandle?.isHidden = true
        }
        let target = open ? clampedBrowserPaneWidth(expandedBrowserPaneWidth, fileWidth: foldFiles ? 0 : nil) : 0
        let hideWhenClosed: @Sendable () -> Void = { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if !self.browserPaneOpen { self.browserPaneHost.isHidden = true }
                if !self.filePaneOpen { self.filePaneHost.isHidden = true }
            }
        }
        if animated {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.18
                ctx.allowsImplicitAnimation = true
                if foldFiles { self.filePaneWidthConstraint?.animator().constant = 0 }
                self.browserPaneWidthConstraint?.animator().constant = target
                self.contentView?.layoutSubtreeIfNeeded()
            }, completionHandler: hideWhenClosed)
        } else {
            if foldFiles { filePaneWidthConstraint?.constant = 0 }
            browserPaneWidthConstraint?.constant = target
            hideWhenClosed()
        }
    }

    // MARK: Hosting

    func pane(_ id: Profile.ID) -> SessionPane? {
        hostedPanes.first { $0.profile.id == id }
    }

    /// Add a pane to the sidebar + select it. Idempotent on profile id.
    func addPane(_ pane: SessionPane, select selectIt: Bool = true) {
        if hostedPanes.contains(where: { $0.profile.id == pane.profile.id }) { return }
        pane.host = self
        hostedPanes.append(pane)
        // Every terminal created from now on joins the grid (until the user
        // rearranges it by hand — see GridLayoutStore.autoFill).
        let profileID = pane.profile.id
        pane.onNewTerminals = { [weak self] tabs in
            guard let self else { return }
            for tab in tabs {
                self.gridStore.autoAdd(profileID: profileID, windowIndex: tab.index, label: tab.shownLabel)
            }
        }
        pane.onSessionTerminalGone = { [weak self] in self?.sessionStageDidChange() }
        listModel.entries.append(SessionListModel.VMEntry(
            id: pane.profile.id,
            name: pane.profile.name,
            accentHex: pane.profile.color.hexInUI,
            model: pane.model))
        acDelegate?.registerPane(pane)
        acDelegate?.refreshSidebar()
        // Nothing picked yet: the first machine takes the stage — unless the
        // stage already shows something that isn't a machine (a session's
        // rest page, a room, a board…). A quiet add (a fat client's or an
        // agent's start) then mounted its raw terminal over the user's
        // session: `selectedID` is nil while an off machine's session rests.
        if selectIt || (selectedID == nil && !stageShowsNonMachineSurface) {
            select(profileID: pane.profile.id)
        }
        updateEmptyState()
    }

    /// The stage holds a session, the new-session screen, a room, a board, a
    /// dashboard, the grid or the automation editor — not a bare machine.
    var stageShowsNonMachineSurface: Bool {
        selectedSessionID != nil || listModel.newSessionSelected || listModel.selectedRoomID != nil
            || listModel.automationBoardSelected || listModel.taskBoardSelected || listModel.gridSelected
            || listModel.inboxSelected
            || vmDashboardSelectedID != nil || dockerSelectedID != nil
            || kubeSelectedID != nil || registrySelectedID != nil || automationEditorVisible
    }

    /// Remove a profile's pane from the sidebar + stage. Does NOT touch the VM.
    func removePane(_ id: Profile.ID) {
        guard let idx = hostedPanes.firstIndex(where: { $0.profile.id == id }) else { return }
        if dockerSelectedID == id { clearDockerDashboard() }
        if vmDashboardSelectedID == id { clearVMDashboard() }
        let pane = hostedPanes.remove(at: idx)
        if pane.containerView.superview === paneSlot { pane.containerView.removeFromSuperview() }
        if pane.host === self { pane.host = nil }
        listModel.entries.removeAll { $0.id == id }
        if selectedID == id {
            // Keep the just-removed profile selected (now showing its Start
            // card) rather than jumping to a neighbour — the row is still in
            // the list, just no longer running.
            mountSelected(nil)
        }
        acDelegate?.refreshSidebar()
        updateEmptyState()
    }

    var isHostingAnyPane: Bool { !hostedPanes.isEmpty }

    func hostsPane(for id: Profile.ID) -> Bool { pane(id) != nil }

    /// The machine the stage is about: a session's machine while a session
    /// is shown, the machine whose dashboard is up, else the selected
    /// machine. nil while the stage shows something that isn't one machine
    /// (a room, a board, the new-session screen, a cluster or registry, the
    /// automation editor) — `selectedID` may be a stale pick then.
    var machineOnStage: Profile.ID? {
        if let sid = selectedSessionID {
            return acDelegate?.sessionRecord(sid)?.profileID
        }
        if let id = vmDashboardSelectedID ?? dockerSelectedID { return id }
        if listModel.selectedRoomID != nil || listModel.newSessionSelected
            || listModel.automationBoardSelected || listModel.taskBoardSelected || listModel.inboxSelected
            || kubeSelectedID != nil || registrySelectedID != nil || automationEditorVisible {
            return nil
        }
        return selectedID
    }

    /// Select a VM: show its framebuffer in the stage and focus it.
    func select(profileID id: Profile.ID) {
        guard let pane = pane(id) else { return }
        // Mounting another machine's pane under a session's header left the
        // stage incoherent (header of the session, body of the other
        // machine's raw terminal): that session is no longer what's shown.
        if let sid = selectedSessionID, acDelegate?.sessionRecord(sid)?.profileID != id {
            clearSessionStage()
        }
        // No session on stage: this is the machine itself. A pane left "on
        // stage" by a move to another machine's session is a terminal again
        // (and, its session's window gone since, would otherwise stay blank).
        if selectedSessionID == nil { pane.sessionOnStage = false }
        selectedID = id
        listModel.selectedID = id
        mountSelected(pane)
        // If the browser pane is open, swap it to this workspace's browser.
        browserPaneDidChangeWorkspace()
    }

    // MARK: Sidebar collapse

    /// ⌃⌘S. Collapsed = a 44pt icon rail (one icon per terminal, separators
    /// between workspaces) so the stage — especially the grid — gets nearly
    /// the full width without losing navigation.
    @objc func toggleSidebar(_ sender: Any?) {
        setSidebarCollapsed(!sidebarCollapsed, animated: true)
    }

    /// Collapse/expand — animated from ⌃⌘S, immediate when the drag handle
    /// crosses the width threshold (the cursor is already mid-motion, so a
    /// snap tracks better than an animation). `expandedSidebarWidth` is NOT
    /// captured here: it's maintained at init and drag-end only, so a
    /// drag-to-collapse can't overwrite the preferred width with the ~100pt
    /// value it passed through on the way down.
    func setSidebarCollapsed(_ collapsed: Bool, animated: Bool) {
        guard collapsed != sidebarCollapsed else { return }
        sidebarCollapsed = collapsed
        UserDefaults.standard.set(collapsed, forKey: Self.sidebarCollapsedKey)
        listModel.sidebarCollapsed = collapsed   // SwiftUI swaps to the rail
        let target = collapsed ? Self.sidebarRailWidth : expandedSidebarWidth
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                ctx.allowsImplicitAnimation = true
                sidebarWidthConstraint?.animator().constant = target
                contentView?.layoutSubtreeIfNeeded()
            }
        } else {
            sidebarWidthConstraint?.constant = target
        }
    }

    // MARK: Grid overlay

    /// Show the terminal grid as the stage surface.
    func showGrid() {
        guard clearAutomationEditor() else { return }   // dirty draft kept
        clearAutomationBoard()
        clearTaskBoard()
        clearInbox()
        clearDockerDashboard()
        clearKubeDashboard()
        clearRegistryDashboard()
        clearVMDashboard()
        clearSessionStage()
        listModel.gridSelected = true
        if gridView == nil {
            let dataSource = GridStageView.DataSource(
                profile: { [weak self] pid in
                    self?.acDelegate?.profiles.first { $0.id == pid }
                },
                tabsModel: { [weak self] pid in
                    self?.listModel.entries.first { $0.id == pid }?.model
                },
                runState: { [weak self] pid in
                    self?.listModel.profileRows.first { $0.id == pid }?.state ?? .off
                },
                onStart: { [weak self] pid in self?.acDelegate?.startProfile(pid) },
                onJump: { [weak self] pid, windowIndex in
                    self?.jumpFromGrid(profileID: pid, windowIndex: windowIndex)
                },
                sessionTitle: { [weak self] pid, w in
                    self?.acDelegate?.agentSessionStore.session(profileID: pid, windowIndex: w)
                        .flatMap(AgentSession.liveTitle)
                })
            let v = GridStageView(store: gridStore, dataSource: dataSource)
            v.translatesAutoresizingMaskIntoConstraints = false
            gridSlot.addSubview(v)
            NSLayoutConstraint.activate([
                v.topAnchor.constraint(equalTo: gridSlot.topAnchor),
                v.leadingAnchor.constraint(equalTo: gridSlot.leadingAnchor),
                v.trailingAnchor.constraint(equalTo: gridSlot.trailingAnchor),
                v.bottomAnchor.constraint(equalTo: gridSlot.bottomAnchor),
            ])
            gridView = v
        }
        gridSlot.isHidden = false
        // The grid takes the whole stage. The right file pane is auto-shown from
        // the SELECTED TERMINAL's directory (onAutoSetOpen) — in grid mode there's
        // no such terminal, so it just lingers empty over the grid. Hide it while
        // the grid is up; `filePaneOpen` (the logical/persisted state) is left
        // untouched so hideGrid restores it.
        filePaneHost.isHidden = true
        filePaneResizeHandle?.isHidden = true
        filePaneWidthConstraint?.constant = 0
        // The browser pane folds away too (suspended, not torn down); it
        // comes back with the session or workspace it belongs to.
        applyBrowserPaneState(animated: false)
        gridView?.reconcile()
    }

    /// Hide the grid and release its surfaces (membership persists).
    func hideGrid() {
        guard listModel.gridSelected else { return }
        listModel.gridSelected = false
        gridSlot.isHidden = true
        gridView?.retireAll()
        // Back to a terminal on the stage: restore the file pane to its logical
        // open/closed state (grid hid it unconditionally above).
        filePaneHost.isHidden = !filePaneOpen
        filePaneResizeHandle?.isHidden = !filePaneOpen
        filePaneWidthConstraint?.constant = filePaneOpen ? expandedFilePaneWidth : 0
        applyBrowserPaneState(animated: false)
    }

    /// Grid cell "open in workspace": leave the grid on that terminal's tab.
    private func jumpFromGrid(profileID: Profile.ID, windowIndex: Int) {
        hideGrid()
        if let entry = listModel.entries.first(where: { $0.id == profileID }),
           let position = entry.model.tabs.firstIndex(where: { $0.index == windowIndex }) {
            selectTab(profileID: profileID, index: position)
        } else {
            selectRow(profileID)
        }
    }

    func addToGrid(profileID: Profile.ID, windowIndex: Int, label: String) {
        gridStore.add(profileID: profileID, windowIndex: windowIndex, label: label)
        if listModel.gridSelected { gridView?.reconcile() }
    }

    /// ⌘D: pin a terminal AND land on it — switches the stage to the grid
    /// and hands the (possibly pre-existing) cell keyboard focus.
    func addToGridAndReveal(profileID: Profile.ID, windowIndex: Int, label: String) {
        gridStore.add(profileID: profileID, windowIndex: windowIndex, label: label)
        showGrid()   // creates the grid view if needed + reconciles, so the cell exists
        gridView?.focusCell(id: GridCell.id(profileID: profileID, windowIndex: windowIndex))
    }

    /// Bulk convenience: every worktree tab of a workspace into the grid.
    func addAllWorktreesToGrid(profileID: Profile.ID) {
        guard let entry = listModel.entries.first(where: { $0.id == profileID }) else { return }
        for tab in entry.model.tabs where tab.isWorktree {
            gridStore.add(profileID: profileID, windowIndex: tab.index, label: tab.shownLabel)
        }
        if listModel.gridSelected { gridView?.reconcile() }
    }

    /// Select any profile row — running or not. A running, attached profile
    /// mounts its framebuffer; a running-but-detached one reattaches; an
    /// off/suspended one shows its Start card in the stage.
    func selectRow(_ id: Profile.ID) {
        hideGrid()
        clearAutomationBoard()
        clearTaskBoard()
        clearInbox()
        clearDockerDashboard()
        clearKubeDashboard()
        clearRegistryDashboard()
        clearVMDashboard()
        clearSessionStage()
        selectedID = id
        listModel.selectedID = id
        browserPaneDidChangeWorkspace()   // swap the browser pane to this workspace
        if let pane = pane(id) { mountSelected(pane); return }
        let state = listModel.profileRows.first { $0.id == id }?.state ?? .off
        switch state {
        case .running, .booting:
            acDelegate?.connectProfile(id)   // reattach a backgrounded VM
        case .off, .suspended:
            mountSelected(nil)               // drop any stale framebuffer behind the overlay
            showVMDashboard(id)              // spec + config dashboard, not a bare "is down" card
        }
    }

    /// `id`'s pane is the one in the stage's slot.
    func isMounted(_ id: Profile.ID) -> Bool {
        guard let pane = pane(id) else { return false }
        return mountedPane === pane && pane.containerView.superview === paneSlot
    }

    private func mountSelected(_ pane: SessionPane?) {
        for sub in paneSlot.subviews where sub !== emptyStateHost { sub.removeFromSuperview() }
        mountedPane = pane
        guard let pane else { applyOpacityChrome(for: nil); updateEmptyState(); return }
        let v = pane.containerView
        v.translatesAutoresizingMaskIntoConstraints = false
        paneSlot.addSubview(v)
        NSLayoutConstraint.activate([
            v.topAnchor.constraint(equalTo: paneSlot.topAnchor),
            v.bottomAnchor.constraint(equalTo: paneSlot.bottomAnchor),
            v.leadingAnchor.constraint(equalTo: paneSlot.leadingAnchor),
            v.trailingAnchor.constraint(equalTo: paneSlot.trailingAnchor),
        ])
        pane.remountForSelection()
        makeFirstResponder(pane.preferredFirstResponder)
        applyOpacityChrome(for: pane)
        updateEmptyState()
        listModel.beautifiedActive = pane.viewMode == .beautified
    }

    /// Toolbar toggle: flip the selected pane between the raw terminal and the
    /// beautified transcript view. Per-pane + live; the pane persists the choice
    /// app-globally as the default for new panes.
    private func toggleBeautified(_ id: Profile.ID) {
        guard let pane = pane(id) else { return }
        pane.setViewMode(pane.viewMode == .beautified ? .terminal : .beautified)
        listModel.beautifiedActive = pane.viewMode == .beautified
        applyOpacityChrome(for: pane)   // drop/restore the terminal translucency
        makeFirstResponder(pane.preferredFirstResponder)
    }

    private func updateEmptyState() {
        // The empty/Start card shows whenever no framebuffer is mounted —
        // i.e. nothing selected, or the selected profile is off/suspended.
        emptyStateHost.isHidden = (mountedPane != nil)
    }

    // MARK: Sessions-first stage

    /// Wiring shared by the header, the launch surface and the rest page.
    /// The session actions, for windows of their own (the review).
    var stageActions: SessionStageActions { sessionStageActions }

    /// A session on an attached machine (Bromure Agent Host) is commanded
    /// there, not by this app's engine; true when `id` was one.
    private func routeToMachine(_ id: UUID, _ action: String, _ body: [String: Any] = [:]) -> Bool {
        guard let m = acDelegate?.machine(forSession: id) else { return false }
        m.hostSessionCommand(id, action, body)
        return true
    }

    private var sessionStageActions: SessionStageActions {
        var a = baseSessionStageActions
        // A board task's session: its brief, and the board's Restart Session.
        a.boardTask = { [weak self] id in
            guard let d = self?.acDelegate, let s = d.agentSessionStore.session(id),
                  let t = d.codingTaskEngine.task(profileID: s.profileID, sessionID: id, branch: nil)
            else { return nil }
            let engine = d.codingTaskEngine
            let tid = t.id
            return BoardTaskLink(title: t.title, brief: t.details,
                                 restart: t.stage == .inProgress ? { engine.resumeSession(tid) } : nil,
                                 lastError: t.lastError)
        }
        return a
    }

    private var baseSessionStageActions: SessionStageActions {
        SessionStageActions(
            resume: { [weak self] id in
                if self?.routeToMachine(id, "resume") == true { return }
                self?.acDelegate?.agentSessionEngine.resume(id)
                self?.sessionStageDidChange()
            },
            close: { [weak self] id in
                guard let self, let delegate = self.acDelegate else { return }
                if self.routeToMachine(id, "close") { return }
                let title = delegate.sessionRecord(id)?.title ?? ""
                delegate.agentSessionEngine.close(id)
                self.sessionStageDidChange()
                self.toasts.show(String(format: NSLocalizedString("Ended %@", comment: "undo toast"),
                                        UndoToastHost.quoted(title))) { [weak self] in
                    self?.acDelegate?.agentSessionEngine.resume(id)
                    self?.sessionStageDidChange()
                }
            },
            rename: { [weak self] id, title in
                if self?.routeToMachine(id, "rename", ["title": title]) == true { return }
                self?.acDelegate?.agentSessionEngine.rename(id, to: title)
            },
            setNickname: { [weak self] id, nick, reclaim in
                if self?.routeToMachine(id, "nickname", ["nickname": nick, "reclaim": reclaim]) == true { return nil }
                return self?.acDelegate?.agentSessionStore.setNickname(id, nick, reclaim: reclaim)
            },
            checkNickname: { [weak self] id, nick in
                self?.acDelegate?.agentSessionStore.checkNickname(id, nick) ?? .ok
            },
            resumeWith: { [weak self] id, text in
                if self?.routeToMachine(id, "resume", ["message": text]) == true { return }
                self?.acDelegate?.agentSessionEngine.resume(id, message: text)
                self?.sessionStageDidChange()
            },
            resumeWithFiles: { [weak self] id, text, files in
                // Another machine's session: the files ride the route, and
                // its answer says whether they got there.
                if let m = self?.acDelegate?.machine(forSession: id) {
                    return await m.hostResume(id, message: text, files: files)
                }
                // Turned away on the spot: the composer gets it all back.
                if self?.acDelegate?.agentSessionEngine.resume(id, message: text, attachments: files) != nil {
                    return .failed
                }
                self?.sessionStageDidChange()
                return .sent
            },
            forget: { [weak self] id in
                guard let self else { return }
                if self.routeToMachine(id, "forget") {
                    if self.selectedSessionID == id { self.clearSessionStage(); self.selectInitialSession() }
                    return
                }
                self.acDelegate?.agentSessionEngine.transcripts.remove(id)
                self.acDelegate?.agentSessionStore.remove(id)
                if self.selectedSessionID == id {
                    self.clearSessionStage()
                    self.selectInitialSession()
                }
            },
            archive: { [weak self] id in
                guard let self, let delegate = self.acDelegate else { return }
                // A branch with work on it: keep it or throw it away?
                if let s = delegate.sessionRecord(id), SessionHome.branchNeedsWord(s) {
                    self.askBranchFate(s, deleting: false)
                    return
                }
                if self.routeToMachine(id, "archive") { return }
                let title = delegate.sessionRecord(id)?.title ?? ""
                delegate.agentSessionEngine.archive(id)
                self.sessionStageDidChange()
                self.toasts.show(String(format: NSLocalizedString("Archived %@", comment: "undo toast"),
                                        UndoToastHost.quoted(title))) { [weak self] in
                    self?.acDelegate?.agentSessionEngine.unarchive(id)
                    self?.sessionStageDidChange()
                }
            },
            unarchive: { [weak self] id in
                if self?.routeToMachine(id, "unarchive") == true { return }
                self?.acDelegate?.agentSessionEngine.unarchive(id)
                self?.sessionStageDidChange()
            },
            turnHistory: { [weak self] id in
                guard let host = self?.acDelegate, let session = host.sessionRecord(id), host.canTeleport(session) else { return nil }
                return { [weak host] in host?.openTurnHistory(sessionID: id) }
            },
            delete: { [weak self] id in
                if let s = self?.acDelegate?.sessionRecord(id), SessionHome.branchNeedsWord(s),
                   self?.acDelegate?.machine(forSession: id) != nil {
                    self?.askBranchFate(s, deleting: true)
                    return
                }
                if self?.routeToMachine(id, "delete") == true { return }
                self?.confirmDeleteSession(id)
            },
            teleport: { [weak self] id in
                guard let host = self?.acDelegate, let session = host.sessionRecord(id), host.canTeleport(session) else { return nil }
                return { [weak host] in host?.showTeleport(from: id) }
            },
            newWorktree: { [weak self] id, req in
                if let m = self?.acDelegate?.machine(forSession: id) {
                    // On a native machine: its host makes the checkout and
                    // the session; select it once the mirror carries it.
                    Task { @MainActor [weak self] in
                        var body: [String: Any] = ["name": req.name, "tool": req.tool.rawValue, "initGit": req.initGit]
                        if let msg = req.message { body["message"] = msg }
                        if let base = req.base { body["base"] = base }
                        let r = await m.hostControl("POST", "/agent-sessions/\(id.uuidString)/worktree", body)
                        guard let self, let newID = (r?.json["id"] as? String).flatMap(UUID.init(uuidString:)) else {
                            if let err = r?.json["error"] as? String { self?.debugToast(err) }
                            return
                        }
                        for _ in 0..<20 where self.acDelegate?.sessionRecord(newID) == nil {
                            try? await Task.sleep(nanoseconds: 250_000_000)
                        }
                        self.selectSession(newID)
                    }
                    return
                }
                guard let self, let delegate = self.acDelegate,
                      let newID = delegate.agentSessionEngine.startWorktree(
                          from: id, name: req.name, tool: req.tool, message: req.message,
                          initGit: req.initGit, base: req.base)
                else { return }
                self.selectSession(newID)
            },
            gitState: { [weak self] id in
                if let m = self?.acDelegate?.machine(forSession: id) {
                    guard let r = await m.hostControl("POST", "/agent-sessions/git-state", ["id": id.uuidString]),
                          r.status == 200 else { return nil }
                    return GitFolderState(json: r.json)
                }
                guard let engine = self?.acDelegate?.agentSessionEngine,
                      let s = engine.store.session(id) else { return nil }
                return await engine.gitState(profileID: s.profileID, cwd: s.cwd)
            },
            hostOffer: { [weak self] in self?.hostOffer() ?? .everything },
            mergeBranch: { [weak self] id, into, squash, removeAfter in
                var body: [String: Any] = ["squash": squash, "removeAfter": removeAfter]
                if let into { body["into"] = into }
                if self?.routeToMachine(id, "branch-merge", body) == true { return }
                self?.acDelegate?.agentSessionEngine.mergeBranch(id, into: into, squash: squash, removeAfter: removeAfter)
            },
            branchPullRequest: { [weak self] id in
                if self?.routeToMachine(id, "branch-pr") == true { return }
                self?.acDelegate?.agentSessionEngine.branchPullRequest(id)
                self?.sessionStageDidChange()
            },
            discardBranch: { [weak self] id in self?.confirmDiscardBranch(id) },
            showBranches: { [weak self] pid in self?.acDelegate?.branchesWindows.open(profileID: pid) },
            declineMerge: { [weak self] id in
                if self?.routeToMachine(id, "branch-decline") == true { return }
                self?.acDelegate?.agentSessionEngine.declineMerge(id)
            },
            reviewBranch: { [weak self] id in self?.acDelegate?.sessionReviews.open(sessionID: id) },
            represent: { [weak self] id in
                guard let self, self.selectedSessionID == id else { return }
                self.sessionStageDidChange()
            },
            showMachine: { [weak self] pid in self?.showVMDashboard(pid) },
            openSwitchboard: { [weak self] in
                guard let self, let delegate = self.acDelegate,
                      let id = delegate.switchboardEngine.ensureSwitchboard() else { return }
                self.selectSession(id)
            },
            editMachine: { [weak self] pid in self?.acDelegate?.sidebarEditProfile(pid) },
            setSquelch: { [weak self] pid, on in self?.acDelegate?.setSquelch(pid, on) },
            openLinux: { [weak self] sid in self?.showLinux(for: sid) },
            openRoom: { [weak self] id in self?.showRoom(id) },
            newRoom: { [weak self] name, sid in
                guard let self, let delegate = self.acDelegate else { return }
                self.showRoom(delegate.roomCreate(name: name, sessions: sid.map { [$0] } ?? []).id)
            },
            moveToRoom: { [weak self] sid, rid in
                guard let self else { return }
                let from = self.acDelegate?.sessionRecord(sid)?.roomID
                self.acDelegate?.roomMove(sid, to: rid)
                self.roomController?.refresh()
                if rid == nil, let from { self.offerRoomUndo(sid, back: from) }
            },
            renameRoom: { [weak self] id, name in self?.acDelegate?.agentRoomStore.rename(id, to: name) },
            setRoomColor: { [weak self] id, hex in self?.acDelegate?.agentRoomStore.setColor(id, hex) },
            deleteRoom: { [weak self] id in self?.confirmDeleteRoom(id) },
            archiveRoom: { [weak self] id in
                self?.acDelegate?.roomArchive(id)
                self?.roomController?.refresh()
            },
            unarchiveRoom: { [weak self] id in
                self?.acDelegate?.roomUnarchive(id)
                self?.roomController?.refresh()
            },
            ungroupRoom: { [weak self] id in
                guard let self else { return }
                if self.listModel.selectedRoomID == id { self.clearRoom(); self.selectInitialSession() }
                self.acDelegate?.roomUngroup(id)
            },
            newSessionInRoom: { [weak self] id in self?.showNewSession(room: id) },
            groupSessions: { [weak self] dragged, onto in
                guard let self, let delegate = self.acDelegate,
                      let rid = delegate.roomGroup(dragged: dragged, onto: onto) else { return }
                if self.listModel.selectedRoomID == rid { self.roomController?.refresh() } else { self.showRoom(rid) }
            })
    }

    /// Delete a room and every session in it (after a word): their agents
    /// stop and they leave the list; to keep them, ungroup the room instead.
    private func confirmDeleteRoom(_ id: UUID) {
        guard let delegate = acDelegate, let room = delegate.agentRoomStore.room(id) else { return }
        let alert = NSAlert()
        alert.messageText = String(format: NSLocalizedString("Delete “%@” and every session in it?", comment: "delete room"), room.name)
        alert.informativeText = NSLocalizedString("Their agents stop and the sessions leave the list. Their folders stay on the machines. To keep the sessions, ungroup the room instead.", comment: "delete room")
        alert.addButton(withTitle: NSLocalizedString("Delete Room", comment: "delete room"))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        alert.beginSheetModal(for: self) { [weak self] resp in
            guard resp == .alertFirstButtonReturn, let self else { return }
            if self.listModel.selectedRoomID == id {
                self.clearRoom()
                self.selectInitialSession()
            }
            delegate.roomDelete(room.id)
        }
    }

    /// Delete a session — after a word when its agent is running; at once
    /// otherwise. The stage moves on when it was the one on show.
    /// Undo for a session taken out of a room: back in.
    private func offerRoomUndo(_ sid: UUID, back room: UUID) {
        let name = acDelegate?.agentRoomStore.room(room)?.name ?? ""
        toasts.show(String(format: NSLocalizedString("Removed from %@", comment: "undo toast"),
                           UndoToastHost.quoted(name))) { [weak self] in
            self?.acDelegate?.roomMove(sid, to: room)
            self?.roomController?.refresh()
        }
    }

    private var fleetPrompter: FleetAdmissionPrompter?

    /// The toast that offers Undo after a quick action.
    private lazy var toasts = UndoToastHost(window: self)
    func debugToast(_ text: String) { toasts.show(text) {} }
    /// A passing notice at the bottom of the window (no Undo).
    func showNotice(_ text: String) { toasts.show(text, undo: nil) }
    func debugBranchAction(_ action: String, _ id: UUID) {
        let a = sessionStageActions
        switch action {
        case "branch-archive": a.archive(id)
        case "branch-delete": a.delete(id)
        default: a.discardBranch(id)
        }
    }
    private var flagsMonitor: Any?

    /// "Discard branch": the checkout, the branch and the session go, after
    /// a word — there's no taking it back.
    private func confirmDiscardBranch(_ id: UUID) {
        guard let s = acDelegate?.sessionRecord(id) else { return }
        BranchAlerts.confirmDiscard(s, on: self) { [weak self] in
            guard let self else { return }
            if !self.routeToMachine(id, "branch-discard") {
                self.acDelegate?.agentSessionEngine.discardBranch(id)
            }
            if self.selectedSessionID == id { self.clearSessionStage(); self.selectInitialSession() }
            else { self.sessionStageDidChange() }
        }
    }

    /// Archiving or deleting a session whose branch holds work: keep the
    /// branch or throw it away with the session.
    private func askBranchFate(_ s: AgentSession, deleting: Bool) {
        guard let delegate = acDelegate else { return }
        let id = s.id
        BranchAlerts.askFate(s, deleting: deleting, on: self) { [weak self] discard in
            guard let self else { return }
            let engine = delegate.agentSessionEngine
            if discard {
                if !self.routeToMachine(id, "branch-discard") { engine.discardBranch(id) }
            } else if self.routeToMachine(id, "branch-keep") {
                _ = self.routeToMachine(id, deleting ? "delete" : "archive")
            } else {
                engine.keepBranchQuietly(id)
                deleting ? engine.delete(id) : engine.archive(id)
            }
            if (deleting || discard), self.selectedSessionID == id { self.clearSessionStage(); self.selectInitialSession() }
            else { self.sessionStageDidChange() }
            if discard {
                self.toasts.show(String(format: NSLocalizedString("Discarded %@", comment: "undo toast"),
                                        UndoToastHost.quoted(s.title)), undo: nil)
            } else if !deleting {
                self.toasts.show(String(format: NSLocalizedString("Archived %@ · branch kept", comment: "undo toast"),
                                        UndoToastHost.quoted(s.title))) { [weak self] in
                    if self?.routeToMachine(id, "unarchive") != true {
                        self?.acDelegate?.agentSessionEngine.unarchive(id)
                    }
                    self?.sessionStageDidChange()
                }
            }
        }
    }

    private func confirmDeleteSession(_ id: UUID) {
        guard let delegate = acDelegate, let s = delegate.sessionRecord(id) else { return }
        if SessionHome.branchNeedsWord(s) { askBranchFate(s, deleting: true); return }
        // Nothing running: gone at once, and a few seconds to take it back
        // (the record and its saved conversation are kept until then).
        if !SessionHome.isAgentLive(s, in: listModel) {
            let saved = delegate.agentSessionEngine.transcripts.load(id)
            delegate.agentSessionEngine.delete(id)
            if selectedSessionID == id { clearSessionStage(); selectInitialSession() } else { sessionStageDidChange() }
            toasts.show(String(format: NSLocalizedString("Deleted %@", comment: "undo toast"),
                               UndoToastHost.quoted(s.title))) { [weak self] in
                guard let self, let delegate = self.acDelegate else { return }
                delegate.agentSessionStore.upsert(s)
                if let saved { delegate.agentSessionEngine.transcripts.save(id, saved) }
                self.sessionStageDidChange()
            }
            return
        }
        let perform = { [weak self] in
            guard let self else { return }
            delegate.agentSessionEngine.delete(id)
            if self.selectedSessionID == id {
                self.clearSessionStage()
                self.selectInitialSession()
            } else {
                self.sessionStageDidChange()
            }
        }
        guard SessionHome.isAgentLive(s, in: listModel) else { perform(); return }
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

    private var rememberedSessionID: UUID? {
        UserDefaults.standard.string(forKey: Self.selectedSessionKey).flatMap { UUID(uuidString: $0) }
    }

    /// Home: the last session looked at, else the most pressing one, else
    /// the new-session screen. Runs once per window life (see `didShowHome`).
    func selectInitialSession() {
        guard let delegate = acDelegate else { return }
        didShowHome = true
        // The chat is the surface: a Files pane remembered from the classic
        // layout stays closed until changes show up or ⌃⌘E asks for it.
        if listModel.sessionsFirst, filePaneOpen {
            setFilePaneOpen(false, animated: false)
        }
        delegate.agentSessionStore.reconcile(entries: delegate.sessionEntries(for: listModel))
        // Home is the decisions inbox — once there's a workspace to have
        // agents in (before that, the new-session screen sets one up).
        if listModel.sessionsFirst, !delegate.profiles.isEmpty {
            showInbox()
        } else if let s = SessionHome.initialSession(in: delegate.homeSessionStore, model: listModel,
                                                     remembered: rememberedSessionID) {
            selectSession(s.id)
        } else {
            showNewSession()
        }
    }

    /// Keep the session list honest while the sidebar leads with it: bind
    /// launches to their tabs, notice ended sessions, adopt agent tabs
    /// started some other way.
    private func startSessionReconcile() {
        sessionReconcileTimer?.invalidate()
        sessionReconcileTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let delegate = self.acDelegate, self.listModel.sessionsFirst else { return }
                let entries = delegate.sessionEntries(for: self.listModel)
                delegate.agentSessionStore.reconcile(entries: entries)
                delegate.agentSessionEngine.probeLiveness(entries: entries)
                self.sessionStageDidChange()
            }
        }
    }

    /// The new-session screen as the stage surface.
    /// The workspaces the new-session screen was built with. It takes them
    /// by value, so when they change underneath it — the first workspace
    /// saved from the editor the wizard opened, a rename, a deletion — the
    /// screen is rebuilt (`workspacesDidChange`) instead of keeping
    /// "Let's set up a machine first" on stage next to a machine that exists.
    private var newSessionWorkspacesKey = ""
    private func workspacesKey(_ delegate: ACAppDelegate) -> String {
        delegate.profiles.map { "\($0.id.uuidString)|\($0.name)|\($0.allToolSpecs.map(\.tool.rawValue).joined(separator: ","))" }
            .joined(separator: ";")
    }

    /// A workspace appeared, went, or changed while the new-session screen is up.
    func workspacesDidChange() {
        guard listModel.sessionsFirst, listModel.newSessionSelected, let delegate = acDelegate,
              workspacesKey(delegate) != newSessionWorkspacesKey else { return }
        showNewSession()
    }

    func showNewSession(room: UUID? = nil) {
        guard let delegate = acDelegate else { return }
        guard clearAutomationEditor() else { return }   // dirty draft kept
        newSessionWorkspacesKey = workspacesKey(delegate)
        clearRoom()
        hideGrid()
        clearAutomationBoard()
        clearTaskBoard()
        clearInbox()
        clearDockerDashboard()
        clearKubeDashboard()
        clearRegistryDashboard()
        clearVMDashboard()
        selectedSessionID = nil
        listModel.selectedSessionID = nil
        listModel.selectedSessionProfileID = nil
        listModel.selectedSessionCwd = nil
        listModel.newSessionSelected = true
        sessionPresentationKey = nil
        setSessionHeader(visible: false)
        browserPaneDidChangeWorkspace()   // no machine here: no browser (and no globe)
        let running = Set(listModel.profileRows
            .filter { $0.state == .running || $0.state == .booting }.map(\.id))
        let store = delegate.homeSessionStore
        // Attached machines are targets too (the new session opens there).
        let local = LocalMachineHost.shared
        let machines = delegate.attachedMachines.values.filter(\.connected)
            .sorted {
                if local.isThisMac($0.id) != local.isThisMac($1.id) { return local.isThisMac($0.id) }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        let view = NewSessionView(
            profiles: delegate.profiles + machines.map(\.profile),
            runningIDs: running,
            recentFolders: { pid in
                var seen: [String] = []
                for s in store.sessions where s.profileID == pid && s.cwd != "~" {
                    let p = prettyGuestPath(s.cwd)
                    if !seen.contains(p) { seen.append(p) }
                    if seen.count >= 6 { break }
                }
                return seen
            },
            onStart: { [weak self] req in
                guard let self, let delegate = self.acDelegate else { return }
                if let machine = delegate.attachedMachines[req.profileID] {
                    self.startOnMachine(machine, req, room: room)
                    return
                }
                var req = req
                if let room { req.roomID = room }
                // The same start asked for again within seconds (Send
                // clicked twice): the one already started.
                let r = SessionStartCoalescer.shared.run(SessionStartCoalescer.key(req)) {
                    ["ok": true, "id": delegate.agentSessionEngine.start(req).uuidString]
                }
                guard let id = (r["id"] as? String).flatMap(UUID.init(uuidString:)) else { return }
                // Started from a room: back to its grid, where it launches.
                if let room, delegate.agentRoomStore.room(room) != nil {
                    self.showRoom(room)
                } else {
                    self.selectSession(id)
                }
            },
            onCancel: { [weak self] in
                guard let self, let delegate = self.acDelegate,
                      let s = SessionHome.initialSession(in: delegate.homeSessionStore,
                                                         model: self.listModel,
                                                         remembered: self.rememberedSessionID)
                else { return }   // nothing else to show: the screen stays
                self.selectSession(s.id)
            },
            onNewMachine: { [weak self] in
                self?.acDelegate?.beginNewWorkspace(withWizard: false)
            },
            listFolders: { [weak delegate] pid, path in
                await delegate?.listGuestFolders(profileID: pid, path: path)
            },
            readyTools: { [weak delegate] p in
                // This Mac: what's installed (the rest install on start);
                // another plain Mac runs whatever agent its user installed.
                if LocalMachineHost.shared.isThisMac(p.id), let have = LocalMachineHost.shared.installedAgents {
                    return Set(have.compactMap(Profile.Tool.init(rawValue:)))
                }
                if delegate?.attachedMachines[p.id] != nil { return Set(Profile.Tool.allCases) }
                return Set((delegate?.readyToolSpecs(for: p) ?? p.allToolSpecs).map(\.tool))
            },
            peerMentions: { [weak delegate] pid in
                delegate?.peerMentions(forWorkspace: pid, excluding: nil) ?? []
            },
            assignNickname: { [weak delegate] id, nick in
                delegate?.agentSessionStore.setNickname(id, nick)
            },
            recentStarts: NewSessionView.RecentStart.from(delegate.allSessionRecords,
                                                          profiles: delegate.profiles),
            instructionStore: delegate.instructionPresetStore,
            nativeTargets: Set(machines.map(\.id)),
            hostOffer: hostOffer())
        showSessionOverlay(view)
        if let room, let name = delegate.agentRoomStore.room(room)?.name {
            showRoomBanner(name)
        }
        makeKeyAndOrderFront(nil)
    }

    /// Every agent on this app's workspaces, and each machine's own.
    private func hostOffer() -> HostOffer {
        var o = HostOffer.everything
        o.machines = acDelegate?.attachedMachines.mapValues(\.agents) ?? [:]
        return o
    }

    /// Select a session: its live chat (terminal under the hood) while the
    /// agent runs, the launch surface while it's starting, else its
    /// ended/asleep page.
    func selectSession(_ id: UUID) {
        guard let delegate = acDelegate, let s = delegate.sessionRecord(id) else { return }
        // Already on stage: re-plan only if something changed.
        if selectedSessionID == id, !listModel.newSessionSelected {
            presentSession(s)
            makeKeyAndOrderFront(nil)
            delegate.markSessionRead(id)
            return
        }
        guard clearAutomationEditor() else { return }   // dirty draft kept
        hideGrid()
        clearAutomationBoard()
        clearTaskBoard()
        clearInbox()
        clearDockerDashboard()
        clearKubeDashboard()
        clearRegistryDashboard()
        clearVMDashboard()
        clearRoom()
        listModel.newSessionSelected = false
        selectedSessionID = id
        listModel.selectedSessionID = id
        listModel.selectedSessionProfileID = s.profileID
        listModel.selectedSessionCwd = s.cwd
        UserDefaults.standard.set(id.uuidString, forKey: Self.selectedSessionKey)
        sessionPresentationKey = nil   // a fresh surface on an explicit pick
        presentSession(s)
        makeKeyAndOrderFront(nil)
        delegate.markSessionRead(id)
    }

    /// The sessions whose chats this window's stage shows: the selected one,
    /// or a room's page (its zoomed cell).
    var sessionsOnStage: [UUID] {
        if listModel.newSessionSelected { return [] }
        if let rc = roomController { return rc.onScreenIDs }
        return listModel.selectedSessionID.map { [$0] } ?? []
    }

    /// Back to this window (or to the app): what's on its stage is seen.
    override func becomeKey() {
        super.becomeKey()
        for id in sessionsOnStage { acDelegate?.markSessionRead(id) }
    }

    /// The session behind a workspace's tmux window (a kanban run's tab, an
    /// agent started from a terminal): select it, adopting it first if the
    /// store hasn't seen it yet. Falls back to the plain tab.
    func selectSession(profileID: Profile.ID, windowIndex: Int) {
        guard let delegate = acDelegate else { return }
        delegate.agentSessionStore.reconcile(entries: delegate.sessionEntries(for: listModel))
        if let s = delegate.sessionRecord(profileID: profileID, windowIndex: windowIndex) {
            selectSession(s.id)
        } else if let entry = listModel.entries.first(where: { $0.id == profileID }),
                  let position = entry.model.tabs.firstIndex(where: { $0.index == windowIndex }) {
            clearSessionStage()
            selectTab(profileID: profileID, index: position)
        }
    }

    /// Re-plan the surface for the selected session after its state changed
    /// (the views call back through `represent`; the reconcile tick and the
    /// app delegate on pane add/remove). No-op when nothing changed.
    /// Ticks the session on stage has been missing from the store.
    private var missingSessionTicks = 0
    /// Workspaces a live session on stage is having a pane attached for.
    private var attachingForSession: Set<Profile.ID> = []

    func sessionStageDidChange() {
        guard let id = selectedSessionID else { return }
        guard let s = acDelegate?.sessionRecord(id) else {
            // Deleting a session clears the stage itself; here it's only
            // missing — an attached machine's sessions can drop out of one
            // poll. A few ticks in a row, not one, before the chat goes.
            missingSessionTicks += 1
            if missingSessionTicks >= 3 { missingSessionTicks = 0; clearSessionStage() }
            return
        }
        missingSessionTicks = 0
        presentSession(s)
    }

    private func presentSession(_ s: AgentSession) {
        guard let delegate = acDelegate else { return }
        let livePosition = SessionHome.liveTabPosition(for: s, in: listModel)
        let bucket = SessionHome.bucket(for: s, in: listModel)
        revealChangedFiles(for: s, live: livePosition != nil && pane(s.profileID) != nil)
        // An attached machine's session chats over the machine's link.
        let machine = delegate.attachedMachines[s.profileID]
        // The tab itself is the surface while the agent runs; an ended
        // session's shell is reachable as a terminal from the Machines list.
        let tabReachable = livePosition != nil && (pane(s.profileID) != nil || machine?.connected == true)
        let liveChat = tabReachable && bucket != .ended
        let liveTerminal = SessionTerminalPreference.showsTerminal(
            prefers: SessionTerminalPreference.enabled, tabLive: tabReachable && s.windowIndex != nil,
            launching: s.isLaunching) && !DemoMode.isLive(s.id)
        listModel.sessionTerminalShown = liveTerminal
        // B73: a live session in a workspace that runs with no pane here
        // (booted detached — at startup, by an automation or a CLI start —
        // or its window was closed with the VM kept up). Its roster still
        // reads (the headless entry), so the sidebar said "Needs you" while
        // the stage, finding no tab position, fell to the resting surface:
        // "Paused. Your next message picks it up", the local copy instead
        // of the live file, and no card for the agent's approval prompt.
        // Attach a pane quietly; its arrival re-plans this stage.
        if livePosition == nil, machine == nil, s.windowIndex != nil,
           bucket == .needsYou || bucket == .working || bucket == .idle,
           !delegate.isAttached(s.profileID), delegate.runningSessions[s.profileID] != nil,
           !attachingForSession.contains(s.profileID) {
            let pid = s.profileID
            attachingForSession.insert(pid)
            DispatchQueue.main.async { [weak self] in
                self?.attachingForSession.remove(pid)
                guard let delegate = self?.acDelegate, !delegate.isAttached(pid),
                      let running = delegate.runningSessions[pid] else { return }
                delegate.attachWindow(to: running, quiet: true)
            }
        }
        let key: String
        if DemoMode.isLive(s.id) {
            key = "demo:\(s.id.uuidString)"
        } else if liveChat || liveTerminal, let livePosition {
            key = SessionTerminalPreference.liveKey(terminal: liveTerminal, profileID: s.profileID, tab: livePosition)
        } else if s.isLaunching {
            key = "launch"
        } else {
            key = "rest:\(bucket.rawValue):\(s.lastError ?? "")"
        }
        // The merge-request banner comes and goes without a new presentation.
        if sessionHeaderHost?.isHidden == false {
            sessionHeaderHeight?.constant = SessionHome.headerHeight(s, base: Self.sessionHeaderHeightValue)
        }
        // Same plan — unless the live chat's pane fell out of the slot (see
        // `selectTab`): then it's planned again, not left blank.
        guard key != sessionPresentationKey
                || ((liveChat || liveTerminal) && machine == nil && !isMounted(s.profileID)) else { return }
        sessionPresentationKey = key
        setSessionHeader(visible: true)
        // The browser pane follows the session: its own state when live,
        // hidden while asleep. (A live chat's tab switch re-applies it too.)
        defer { browserPaneDidChangeWorkspace() }
        demoChat?.stop()
        demoChat = nil
        machineChat?.stop()
        machineChat = nil
        if liveTerminal, let machine, let w = s.windowIndex {
            showMachineTerminal(machine, window: w)
            return
        }
        if liveChat, let machine, let w = s.windowIndex {
            let m = makeMachineChatModel(machine, window: w, session: s)
            machineChat = m
            m.start()
            showSessionOverlay(BeautifiedSessionView(model: m))
            return
        }
        if DemoMode.isLive(s.id) {
            // Manual screenshots: the real chat view over the fixture.
            let m = DemoMode.chatModel(for: s, delegate: delegate)
            demoChat = m
            showSessionOverlay(BeautifiedSessionView(model: m))
            return
        }

        if liveChat || liveTerminal, let livePosition, let pane = pane(s.profileID) {
            hideSessionOverlay()
            pane.sessionTerminalWindow = liveTerminal ? s.windowIndex : nil
            // Before the tab switch mounts the view: the session's window is
            // an agent window whatever its title says yet, and a session
            // started with a message echoes it (with the thinking cue) the
            // moment the chat appears — no blank "send a message to begin".
            if let w = s.windowIndex {
                pane.agentWindows.insert(w)
                pane.agentHints[w] = s.tool.rawValue
                let cache = delegate.agentSessionEngine.transcripts
                let sid = s.id
                pane.transcriptSinks[w] = { data in cache.save(sid, data) }
                if s.openingShown != true, let msg = s.openingMessage, !msg.isEmpty,
                   Date().timeIntervalSince(s.createdAt) < 600 {
                    pane.beautifiedSeeds[w] = msg
                    delegate.agentSessionStore.mutate(s.id) { $0.openingShown = true }
                } else if let echo = SessionHome.quietEcho.removeValue(forKey: s.id) {
                    // Memory saver's wake: the message just sent is in the
                    // chat from its first frame, the agent on it.
                    pane.beautifiedSeeds[w] = echo
                }
            }
            // selectTab clears the other overlays and mounts the pane — as
            // the session's chat, never passing through the terminal (the
            // terminal-then-chat hop could strand a new session on Ghostty).
            selectTab(profileID: s.profileID, index: livePosition, asTerminal: false)
            applySessionViewMode(pane)
            return
        }
        let accent = Color(hex: delegate.profile(for: s.profileID)?.color.hexInUI
                           ?? machine?.accentHex ?? "#3B82F6")
        if s.isLaunching {
            showSessionOverlay(SessionLaunchView(
                store: delegate.homeSessionStore, model: listModel, sessionID: s.id,
                accent: accent, actions: sessionStageActions))
        } else {
            let cache = delegate.agentSessionEngine.transcripts
            showSessionOverlay(SessionRestView(
                store: delegate.homeSessionStore, model: listModel, sessionID: s.id,
                accent: accent, actions: sessionStageActions,
                fetchTranscript: { [weak self] s in
                    await self?.acDelegate?.fetchSessionTranscript(s)
                },
                cachedTranscript: { s in cache.load(s.id) }))
        }
    }

    /// The Files pane pops up on its own the first time changes show up in
    /// the folder of the session on stage — a file written since it began,
    /// uncommitted work git reports (the engine's probe) — while its tab is
    /// there to browse from. Once per batch of changes: closed by hand, it
    /// stays closed until the folder reads clean and gets dirty again.
    private func revealChangedFiles(for s: AgentSession, live: Bool) {
        guard listModel.sessionsFirst, live, let at = s.changesSeenAt else { return }
        let key = Self.changesKey(s.id, at)
        guard key != revealedChangesKey else { return }
        revealedChangesKey = key
        guard !filePaneOpen else { return }
        // B15: never at the chat's expense. With the browser open the Files
        // pane opens only as wide as the room left over (at least its
        // minimum), else not at all — the toolbar still opens it by hand.
        guard let width = autoFilePaneWidth() else { return }
        setFilePaneOpen(true, animated: true, width: width)
    }

    /// How wide the Files pane can open on its own without squeezing the
    /// chat below its floor; nil = not without squeezing it.
    private func autoFilePaneWidth() -> CGFloat? {
        let stageW = stage.bounds.width
        guard stageW > 0 else { return expandedFilePaneWidth }
        let browserW = browserPaneOpen ? (browserPaneWidthConstraint?.constant ?? 0) : 0
        let room = stageW - browserW - Self.terminalSlotMinWidth
        guard room >= Self.filePaneMinWidth else { return nil }
        return min(expandedFilePaneWidth, room)
    }

    private static func changesKey(_ id: UUID, _ at: Date) -> String {
        "\(id.uuidString)|\(Int(at.timeIntervalSince1970))"
    }

    /// Debug: what the stage shows for the selected session.
    var debugSessionSurface: [String: Any] {
        var d: [String: Any] = ["key": sessionPresentationKey ?? "", "machineChat": machineChat != nil,
                                "overlay": sessionHosting.map { String(describing: type(of: $0)).prefix(80) } ?? "none"]
        if let id = selectedSessionID, let s = acDelegate?.sessionRecord(id) {
            d["livePosition"] = SessionHome.liveTabPosition(for: s, in: listModel) ?? -1
            d["bucket"] = SessionHome.bucket(for: s, in: listModel).rawValue
            d["machineConnected"] = acDelegate?.attachedMachines[s.profileID]?.connected ?? false
            d["windowIndex"] = s.windowIndex ?? -1
        }
        return d
    }

    // MARK: Attached machines

    /// A native machine row's action (This Mac's before it attached: nil).
    func nativeMachineAction(_ id: UUID?, _ action: NativeMachineAction) {
        guard let delegate = acDelegate else { return }
        switch action {
        case .newSession:
            guard let id else { return }
            showNewSession(on: id)
        case .manageAgents:
            delegate.showMachineAgents(id)
        case .turnOff:
            delegate.confirmTurnOffThisMac(on: self)
        case .turnOn:
            LocalMachineHost.shared.confirmEnable(on: self)
        }
    }

    /// The new-session screen with machine `id` picked as the target.
    func showNewSession(on id: UUID) {
        UserDefaults.standard.set(id.uuidString, forKey: NewSessionView.lastProfileKey)
        showNewSession()
    }

    /// A new session on an attached machine: started there, selected once
    /// the machine lists it (its next poll). An agent This Mac doesn't have
    /// yet is installed first (the Agents window, its install under way).
    private func startOnMachine(_ machine: AttachedMachine, _ req: AgentSessionEngine.NewSessionRequest,
                                room: UUID? = nil) {
        let local = LocalMachineHost.shared
        if local.isThisMac(machine.id), let installed = local.installedAgents,
           !installed.contains(req.tool.rawValue) {
            acDelegate?.showMachineAgents(machine.id, install: [req.tool.rawValue])
            return
        }
        var body: [String: Any] = ["profile": machine.id.uuidString, "tool": req.tool.rawValue, "cwd": req.cwd]
        if let c = req.cloneURL, !c.isEmpty { body["cloneURL"] = c }
        if let m = req.openingMessage, !m.isEmpty { body["message"] = m }
        // Folders and big files don't travel in the request: copied into the
        // machine first (below), their paths in the message.
        let ahead = FolderUpload.goAhead(req.attachments, message: req.openingMessage)
        if !ahead, !req.attachments.isEmpty { body["attachments"] = req.attachments.map(\.wireDictionary) }
        // Send clicked again while the machine starts it: one session.
        let key = SessionStartCoalescer.machineKey(req, machine: machine.id, room: room)
        Task { @MainActor [weak self, weak machine] in
            // The same start under way (a click before, or a client's through
            // the hub): wait for it, then open its session — dropping this
            // click left the window on the new-session screen.
            var claim = SessionStartCoalescer.shared.claim(key)
            let giveUp = Date().addingTimeInterval(SessionStartCoalescer.pendingWait)
            while case .underWay = claim, Date() < giveUp {
                try? await Task.sleep(nanoseconds: 500_000_000)
                claim = SessionStartCoalescer.shared.claim(key)
            }
            let id: UUID
            switch claim {
            case .underWay:
                // The other start never answered: say so, as a failed one does.
                NSSound.beep()
                return
            case .done(let reply):
                guard let started = (reply["id"] as? String).flatMap(UUID.init(uuidString:)) else { return }
                id = started
            case .mine(let token):
                guard let machine else {
                    SessionStartCoalescer.shared.finish(key, token: token, reply: nil)
                    return
                }
                if ahead {
                    do {
                        let paths = try await FolderUpload.landAhead(req.attachments) { [weak machine] op in
                            guard let machine else { throw GuestExecError.vmOff }
                            return try await machine.hostFileOp(op, timeout: FolderUpload.seconds(for: op))
                        }
                        body["message"] = ([req.openingMessage ?? ""] + paths).filter { !$0.isEmpty }.joined(separator: " ")
                    } catch {
                        SessionStartCoalescer.shared.finish(key, token: token, reply: nil)
                        self?.machineStartFailed(machine, tool: req.tool, error: error.localizedDescription)
                        return
                    }
                }
                let r = await machine.control("POST", "/agent-sessions/start", body, timeout: 60,
                                              total: SessionStartCoalescer.machineStartBudget)
                guard let r, let started = (r.json["id"] as? String).flatMap(UUID.init(uuidString:)) else {
                    SessionStartCoalescer.shared.finish(key, token: token, reply: nil)
                    self?.machineStartFailed(machine, tool: req.tool, error: r?.json["error"] as? String)
                    return
                }
                id = started
                // The id too: a client's same start through this host gets it.
                SessionStartCoalescer.shared.finish(key, token: token, reply: ["ok": true, "id": id.uuidString])
            }
            guard let machine else { return }
            // Started from a room ("Add to Room"): into it, and back to its grid.
            if let room, let delegate = self?.acDelegate, delegate.agentRoomStore.room(room) != nil {
                delegate.assignMachineRoom(id, room)
                self?.showRoom(room)
                return
            }
            for _ in 0..<40 where machine.sessionStore.session(id) == nil {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            self?.selectSession(id)
        }
    }

    /// Say why a start on a machine failed (it used to only beep); a missing
    /// agent gets an Install button.
    private func machineStartFailed(_ machine: AttachedMachine, tool: Profile.Tool, error: String?) {
        let alert = NSAlert()
        alert.messageText = String(format: NSLocalizedString("Couldn’t start %@ on %@", comment: "machine start"),
                                   tool.displayName, machine.shownName)
        alert.informativeText = error ?? String(format: NSLocalizedString("%@ didn’t answer. Try again in a moment.", comment: "machine start"),
                                                machine.shownName)
        let missing = error?.contains("isn't installed") == true
        if missing {
            alert.addButton(withTitle: String(format: NSLocalizedString("Install %@", comment: "machine start"), tool.displayName))
            alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        }
        alert.beginSheetModal(for: self) { [weak self] resp in
            guard missing, resp == .alertFirstButtonReturn else { return }
            self?.acDelegate?.showMachineAgents(machine.id, install: [tool.rawValue])
        }
    }

    /// The chat for window `w` of an attached machine, wired like a VM
    /// session's (delegations, mentions, slash commands, the inline
    /// terminal) — not started.
    private func makeMachineChatModel(_ machine: AttachedMachine, window w: Int,
                                      session s: AgentSession) -> BeautifiedSessionModel {
        let provider = MachineTranscriptProvider(machine: machine, window: w, sessionID: s.id,
                                                 accent: Color(hex: machine.accentHex))
        let m = BeautifiedSessionModel(provider: provider)
        let mid = machine.id
        m.draftKey = "machine:\(mid.uuidString):\(w):\(s.id.uuidString)"
        m.cachedTranscript = SessionTranscriptCache.loadDetached
        m.delegationStore = acDelegate?.delegationStore
        m.sessionStore = acDelegate?.homeSessionStore
        m.currentSession = { [weak machine] in machine?.sessionStore.session(profileID: mid, windowIndex: w) }
        m.openSession = { [weak self] sid in self?.selectSession(sid) }
        m.workspaceName = { [weak self] pid in
            self?.acDelegate?.profile(for: pid)?.name ?? self?.acDelegate?.attachedMachines[pid]?.name ?? ""
        }
        m.peerMentions = { [weak self] in
            guard let d = self?.acDelegate else { return [] }
            return PeerMention.candidates(d.allSessionRecords, excluding: s.id, workspace: { pid in
                d.profile(for: pid)?.name ?? d.attachedMachines[pid]?.name ?? ""
            })
        }
        m.assignNickname = { [weak machine] sid, nick in
            machine?.hostSessionCommand(sid, "nickname", ["nickname": nick])
        }
        if s.openingShown != true, let msg = s.openingMessage, !msg.isEmpty,
           Date().timeIntervalSince(s.createdAt) < 600 {
            m.seedOpening(msg)
        }
        let tab = machine.tabsModel.tabs.first { $0.index == w }
        m.loadSlashCommands(agent: s.tool.rawValue, cwd: tab?.cwd ?? s.cwd)
        m.inlineTerminal = { [weak self, weak machine] in
            guard let self, let machine else { return nil }
            return self.machineTerminalController(machine).view(forWindow: w)
        }
        // The agent's account sign-in runs on the machine itself (its own
        // device-code login); the card shows the link and code.
        let sid = s.id
        let call: MachineSignIn.Call = { [weak machine] action, body in
            await machine?.control("POST", "/agent-sessions/\(sid.uuidString)/\(action)", body ?? [:], timeout: 20)
        }
        m.hostSignInMachine = machine.name
        m.hostSignIn = { _, events in MachineSignIn.run(call, events: events) }
        m.submitHostSignInCode = { code in Task { _ = await call("signin-code", ["code": code]) } }
        m.cancelHostSignIn = { Task { _ = await call("signin-cancel", nil) } }
        m.relaunchAfterSignIn = { Task { _ = await call("restart", nil) } }
        return m
    }

    /// Terminals on an attached machine attach through this app's control
    /// socket, which hands them down the machine's link.
    private func machineTerminalController(_ machine: AttachedMachine) -> TerminalSessionController {
        if let c = machineTerms[machine.id] { return c }
        let c = TerminalSessionController(profile: machine.profile)
        machineTerms[machine.id] = c
        return c
    }

    /// The machine's tmux window as a terminal on stage.
    private func showMachineTerminal(_ machine: AttachedMachine, window w: Int) {
        guard let view = machineTerminalController(machine).view(forWindow: w) else { return }
        showSessionOverlay(MachineTerminalView(terminal: view))
    }

    /// A tab picked in a machine's list: its session when it hosts one,
    /// else the terminal.
    private func showMachineTab(_ machine: AttachedMachine, position: Int) {
        guard position < machine.tabsModel.tabs.count else { return }
        let w = machine.tabsModel.tabs[position].index
        if let s = machine.sessionStore.session(profileID: machine.id, windowIndex: w) {
            selectSession(s.id)
            return
        }
        clearSessionStage()
        showMachineTerminal(machine, window: w)
    }

    /// A session on stage is a chat, or its terminal if that's what the user
    /// asked for. Pane-local — never rewrites the app-wide beautified default.
    private func applySessionViewMode(_ pane: SessionPane) {
        let mode: SessionViewMode = pane.sessionTerminalWindow == nil ? .beautified : .terminal
        // The session's tab hosts an agent even before its title says so.
        if let active = pane.model.activeTab { pane.agentWindows.insert(active.index) }
        pane.sessionOnStage = true
        pane.setViewMode(mode, persist: false)
        if pane.viewMode == mode { pane.updateNativeTerminalMount() }   // re-evaluate the agent gate
        listModel.beautifiedActive = pane.viewMode == .beautified
        applyOpacityChrome(for: pane)
        makeFirstResponder(pane.preferredFirstResponder)
    }

    /// Toolbar / ⌥⌘U: flip the session on stage between its chat and its
    /// terminal, in place. The choice holds: the next session opens the same
    /// way. With no tab to show, the machine's dashboard, and nothing to
    /// remember. From a machine's tab that hosts a session, that session.
    @objc func toggleLinux(_ sender: Any? = nil) {
        if let id = selectedSessionID {
            if listModel.sessionTerminalShown {
                SessionTerminalPreference.enabled = false
                selectSession(id)
            } else if let s = acDelegate?.sessionRecord(id), !s.isLaunching, s.windowIndex != nil,
                      SessionHome.liveTabPosition(for: s, in: listModel) != nil,
                      pane(s.profileID) != nil || acDelegate?.attachedMachines[s.profileID]?.connected == true {
                SessionTerminalPreference.enabled = true
                selectSession(id)
            } else {
                showLinux(for: id)
            }
        } else if let id = sessionOnSelectedTab {
            selectSession(id)
        }
    }

    /// The session hosted by the terminal tab on stage, if any.
    var sessionOnSelectedTab: UUID? {
        guard listModel.sessionsFirst, selectedSessionID == nil, !listModel.newSessionSelected,
              let pid = selectedID, let pane = pane(pid), let tab = pane.model.activeTab
        else { return nil }
        return acDelegate?.sessionRecord(profileID: pid, windowIndex: tab.index)?.id
    }

    /// The Linux machine behind a session: its terminal tab (unfolding the
    /// Machines list, where the tab lights up), or the machine's dashboard
    /// when the tab is gone.
    func showLinux(for id: UUID) {
        guard let delegate = acDelegate, let s = delegate.sessionRecord(id) else { return }
        if let m = delegate.attachedMachines[s.profileID], let w = s.windowIndex {
            clearSessionStage()
            showMachineTerminal(m, window: w)
            return
        }
        listModel.machinesExpanded = true
        if let position = SessionHome.liveTabPosition(for: s, in: listModel), pane(s.profileID) != nil {
            clearSessionStage()
            selectTab(profileID: s.profileID, index: position)
        } else if delegate.profile(for: s.profileID) != nil {
            showVMDashboard(s.profileID)
        }
    }

    private var roomController: RoomStageController?
    var debugRoomController: RoomStageController? { roomController }

    private func showSessionOverlay<V: View>(_ view: V) {
        // One surface dissolving into the next (a layer transition: the
        // views themselves stay fully drawn, so offscreen renders are whole).
        if !sessionSlot.isHidden, sessionHosting != nil {
            sessionSlot.wantsLayer = true
            let t = CATransition()
            t.type = .fade
            t.duration = 0.18
            t.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            sessionSlot.layer?.add(t, forKey: "surface")
        }
        sessionHosting?.removeFromSuperview()
        let host = NonMovableHostingView(rootView: view)
        host.sizingOptions = []   // never let SwiftUI size the window
        host.translatesAutoresizingMaskIntoConstraints = false
        sessionSlot.addSubview(host)
        NSLayoutConstraint.activate([
            host.topAnchor.constraint(equalTo: sessionSlot.topAnchor),
            host.bottomAnchor.constraint(equalTo: sessionSlot.bottomAnchor),
            host.leadingAnchor.constraint(equalTo: sessionSlot.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: sessionSlot.trailingAnchor),
        ])
        sessionHosting = host
        sessionSlot.isHidden = false
        // Lay the new surface out against the slot's current size right away;
        // a hosting view first sized while its slot was hidden otherwise
        // keeps that stale geometry until the next resize.
        sessionSlot.layoutSubtreeIfNeeded()
        makeFirstResponder(host)
    }

    private func hideSessionOverlay() {
        sessionSlot.isHidden = true
        sessionHosting?.removeFromSuperview()
        sessionHosting = nil
    }

    private func setSessionHeader(visible: Bool) {
        sessionHeaderHost.isHidden = !visible
        sessionHeaderHeight?.constant = visible
            ? SessionHome.headerHeight(selectedSessionID.flatMap { acDelegate?.sessionRecord($0) },
                                       base: Self.sessionHeaderHeightValue)
            : 0
        // B60: a session surface is a window-colored page. The stage's black
        // (a terminal's backing) showed as a band under the header for the
        // first frame, before the surface below had drawn — and the header
        // was drawn at its old height (title cut off). Canvas behind it, and
        // the new geometry laid out before anything is displayed.
        if visible {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                stage.layer?.backgroundColor = NSColor.acCanvas.cgColor
            }
            stage.layoutSubtreeIfNeeded()
        } else {
            applyOpacityChrome(for: selectedID.flatMap { pane($0) })
        }
    }

    /// Leave the session surfaces — a machine row, a board or a dashboard
    /// took the stage. The remembered session survives for the next launch.
    func clearSessionStage() {
        clearRoom()
        listModel.sessionTerminalShown = false
        guard selectedSessionID != nil || listModel.newSessionSelected || !sessionSlot.isHidden else { return }
        // Its machine, shown later from the Machines list or the grid, is a
        // terminal again.
        if let pid = listModel.selectedSessionProfileID { pane(pid)?.sessionOnStage = false }
        selectedSessionID = nil
        listModel.selectedSessionID = nil
        listModel.selectedSessionProfileID = nil
        listModel.selectedSessionCwd = nil
        listModel.newSessionSelected = false
        sessionPresentationKey = nil
        hideSessionOverlay()
        setSessionHeader(visible: false)
    }

    // MARK: Command palette (⌘K)

    private let palette = CommandPaletteHost()
    /// Doc/E2E hook: ⌘K open (never toggled closed).
    func debugShowCommandPalette() { if !palette.isShown { showCommandPalette() } }

    /// ⌘K: jump anywhere, run anything.
    func showCommandPalette() {
        guard let delegate = acDelegate else { return }
        var items: [PaletteItem] = [
            PaletteItem(section: .actions, title: NSLocalizedString("New Session", comment: "room stage"),
                        icon: "plus", keywords: "start agent", shortcut: "⌘N") { [weak self] in self?.showNewSession() },
            PaletteItem(section: .actions, title: NSLocalizedString("New Room…", comment: "session menu"),
                        icon: "square.grid.2x2", tint: .indigo, keywords: "group") { [weak self] in self?.promptNewRoom() },
            PaletteItem(section: .actions, title: NSLocalizedString("Security", comment: "security window title"),
                        icon: "shield.lefthalf.filled", tint: .green, keywords: "security events firewall audit log overview") {
                delegate.openSecurityTimelineAction(nil)
            },
            PaletteItem(section: .actions, title: NSLocalizedString("Coding Tasks", comment: "command palette"),
                        icon: "checklist", tint: .blue, keywords: "board kanban") { [weak self] in self?.showTaskBoard() },
            PaletteItem(section: .actions, title: NSLocalizedString("Automations", comment: "command palette"),
                        icon: "bolt.badge.clock.fill", tint: .orange, keywords: "board schedule") { [weak self] in self?.showAutomationBoard() },
            PaletteItem(section: .actions, title: NSLocalizedString("Preferences", comment: "command palette"),
                        icon: "gearshape", tint: .gray, keywords: "settings defaults", shortcut: "⌘,") {
                delegate.openPreferencesAction(nil)
            },
            PaletteItem(section: .actions, title: NSLocalizedString("New Machine…", comment: "command palette"),
                        icon: "cpu", tint: .teal, keywords: "workspace vm create") {
                delegate.beginNewWorkspace(withWizard: false)
            },
        ]
        if !ClientOnlyMode.isOn {
            items.append(PaletteItem(section: .actions, title: NSLocalizedString("Update Agents…", comment: ""),
                                     icon: "arrow.down.circle", tint: .blue,
                                     keywords: "upgrade reinstall restart claude codex models version") {
                delegate.updateAgents(on: nil)
            })
        }
        // The session on stage: branch it, or merge its branch.
        if let sid = selectedSessionID, let cur = delegate.sessionRecord(sid), !cur.isArchived {
            let actions = sessionStageActions
            if SessionHome.hasFolder(cur) {
                items.append(PaletteItem(section: .actions, title: NSLocalizedString("New Branch…", comment: "session menu"),
                                         subtitle: cur.title, icon: "arrow.triangle.branch", tint: .purple,
                                         keywords: "worktree git fork try") { [weak self] in
                    self?.listModel.newBranchRequest = sid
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
        let sessions = delegate.allSessionRecords.filter { !$0.isDeleted && !$0.isSwitchboard }
        let ordered = SessionHome.orderedAll(sessions, in: listModel) + SessionHome.archived(sessions)
        for s in ordered {
            let bucket = SessionHome.shownBucket(for: s, in: listModel)
            let ws = listModel.profileRows.first { $0.id == s.profileID }?.name ?? ""
            items.append(PaletteItem(section: .sessions,
                                     title: SessionHome.distinctTitle(s, among: sessions, in: listModel),
                                     subtitle: [ws, s.isArchived ? NSLocalizedString("Archived", comment: "sidebar section") : bucket.title]
                                        .filter { !$0.isEmpty }.joined(separator: " · "),
                                     icon: "text.bubble.fill", tint: bucket.tint,
                                     keywords: (s.nickname.map { "@" + $0 } ?? "") + " " + s.cwd) { [weak self] in
                self?.selectSession(s.id)
            })
        }
        for r in delegate.agentRoomStore.rooms {
            items.append(PaletteItem(section: .rooms, title: r.name,
                                     subtitle: RoomTally.summary(r, delegate.allSessionRecords, in: listModel),
                                     icon: "square.grid.2x2.fill", tint: Color(hex: r.colorHex), keywords: "room") { [weak self] in
                self?.showRoom(r.id)
            })
        }
        for m in delegate.attachedMachines.values {
            items.append(PaletteItem(section: .machines,
                                     title: String(format: NSLocalizedString("Branches on %@", comment: "branches window title"), m.name),
                                     icon: "arrow.triangle.branch", tint: .purple, keywords: "worktrees git stale native") { [weak self] in
                self?.acDelegate?.branchesWindows.open(profileID: m.id)
            })
            // A native machine's settings are its agents.
            items.append(PaletteItem(section: .machines,
                                     title: String(format: NSLocalizedString("“%@” Settings…", comment: "session menu: machine settings"), m.shownName),
                                     subtitle: NSLocalizedString("Coding agents and approvals", comment: "palette: native machine settings"),
                                     icon: "gearshape.fill", tint: NativeMachine.tint,
                                     keywords: "settings configure agents install approvals native") {
                delegate.sidebarEditProfile(m.id)
            })
        }
        for p in delegate.profiles {
            items.append(PaletteItem(section: .machines,
                                     title: String(format: NSLocalizedString("Branches on %@", comment: "branches window title"), p.name),
                                     icon: "arrow.triangle.branch", tint: .purple, keywords: "worktrees git stale") { [weak self] in
                self?.acDelegate?.branchesWindows.open(profileID: p.id)
            })
            items.append(PaletteItem(section: .machines, title: p.name,
                                     subtitle: NSLocalizedString("Machine Details", comment: "session menu"),
                                     icon: "cpu", tint: Color(hex: p.color.hexInUI), keywords: "machine workspace vm") { [weak self] in
                self?.showVMDashboard(p.id)
            })
            items.append(PaletteItem(section: .machines,
                                     title: String(format: NSLocalizedString("“%@” Settings…", comment: "session menu: machine settings"), p.name),
                                     icon: "gearshape.fill", tint: Color(hex: p.color.hexInUI), keywords: "settings configure edit") {
                delegate.sidebarEditProfile(p.id)
            })
        }
        palette.toggle(in: self, items: items) { [weak self] q in
            guard let self, let delegate = self.acDelegate else { return [] }
            return TranscriptSearchIndex.shared.matches(q).compactMap { id, snippet -> PaletteItem? in
                guard let s = delegate.sessionRecord(id), !s.isDeleted else { return nil }
                return PaletteItem(section: .messages, title: s.title, subtitle: snippet,
                                   icon: "text.bubble", tint: AgentAvatar.tint(for: s.tool)) { [weak self] in
                    self?.selectSession(id)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                        NotificationCenter.default.post(name: .bromureFindInChat, object: q)
                    }
                }
            }
            .sorted { $0.title < $1.title }
        }
    }

    // MARK: Rooms

    /// A room on stage: its sessions as a grid of live chats, its
    /// Switchboard docked underneath (RoomStage.swift).
    func showRoom(_ id: UUID) {
        guard let delegate = acDelegate, delegate.agentRoomStore.room(id) != nil else { return }
        guard clearAutomationEditor() else { return }   // dirty draft kept
        hideGrid()
        clearAutomationBoard()
        clearTaskBoard()
        clearInbox()
        clearDockerDashboard()
        clearKubeDashboard()
        clearRegistryDashboard()
        clearVMDashboard()
        clearSessionStage()   // also drops a previous room
        listModel.selectedRoomID = id
        let backend: RoomStageBackend = DemoMode.isOn ? DemoRoomBackend(delegate) : LocalRoomBackend(delegate)
        let controller = RoomStageController(roomID: id, backend: backend, listModel: listModel)
        controller.onNewSession = { [weak self] in self?.showNewSession(room: id) }
        controller.onOpenSession = { [weak self] sid in self?.selectSession(sid) }
        controller.onRemoveFromRoom = { [weak self] sid in
            self?.acDelegate?.roomMove(sid, to: nil)
            self?.roomController?.refresh()
            self?.offerRoomUndo(sid, back: id)
        }
        controller.onResume = { [weak self] sid in self?.acDelegate?.agentSessionEngine.resume(sid) }
        controller.onRename = { [weak self] name in self?.acDelegate?.agentRoomStore.rename(id, to: name) }
        controller.onResumeAll = { [weak self] ids in
            for sid in ids { self?.acDelegate?.agentSessionEngine.resume(sid) }
        }
        controller.onEndAll = { [weak self] ids in
            for sid in ids { self?.acDelegate?.agentSessionEngine.close(sid) }
        }
        controller.onUnarchive = { [weak self] in
            self?.acDelegate?.roomUnarchive(id)
            self?.roomController?.refresh()
        }
        roomController = controller
        // The chats on show are read, and so is each page, zoom, dock or tab
        // shown next. Wired BEFORE the view goes in (its appear and initial
        // onChange fire during showSessionOverlay's layout), marked at once
        // with the set that changed, and called once after the room opens:
        // the controller already knows what the stage opens on. A window
        // that isn't key reads them when it becomes key (`becomeKey`) --
        // opening a room in the window already focused got no becomeKey and
        // the assign-after-show missed the appear, so nothing was read
        // (Finding CWE-670, "Opening a room in the focused window never
        // marks the chats on screen").
        // The set is taken now, the store written a turn later: this runs
        // inside the view's onAppear/onChange too, mid view update.
        controller.onShownChanged = { [weak self, weak controller] in
            guard let ids = controller?.onScreenIDs, !ids.isEmpty else { return }
            DispatchQueue.main.async {
                guard let self, self.isKeyWindow, NSApp.isActive else { return }   // else becomeKey reads them
                for sid in ids { delegate.markSessionRead(sid) }
            }
        }
        setSessionHeader(visible: false)
        showSessionOverlay(RoomStageView(controller: controller))
        makeKeyAndOrderFront(nil)
        controller.onShownChanged?()
    }

    /// Leave the room stage (its chat models stop polling).
    func clearRoom() {
        guard roomController != nil || listModel.selectedRoomID != nil else { return }
        roomController?.stop()
        roomController = nil
        listModel.selectedRoomID = nil
        listModel.roomFocusProfileID = nil
        listModel.roomFocusCwd = nil
        if !sessionSlot.isHidden, selectedSessionID == nil, !listModel.newSessionSelected {
            hideSessionOverlay()
        }
    }

    /// Menu › New Room…: name it, then its (empty) grid takes the stage.
    func promptNewRoom() {
        guard let delegate = acDelegate else { return }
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
            self?.showRoom(delegate.roomCreate(name: name).id)
        }
    }

    /// The new-session screen, started from a room: a strip naming it.
    private func showRoomBanner(_ name: String) {
        guard let host = sessionHosting else { return }
        let banner = NSHostingView(rootView:
            Label(String(format: NSLocalizedString("New session in “%@”", comment: "room new session banner"), name),
                  systemImage: "square.grid.2x2.fill")
                .font(.system(size: 12, weight: .semibold))
                .padding(.horizontal, 12).padding(.vertical, 5)
                .background(Capsule().fill(Color.accentColor.opacity(0.14))))
        banner.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(banner)
        NSLayoutConstraint.activate([
            banner.topAnchor.constraint(equalTo: host.topAnchor, constant: 12),
            banner.centerXAnchor.constraint(equalTo: host.centerXAnchor),
        ])
    }

    // MARK: Docker dashboard overlay

    /// Show the Docker dashboard for a VM in the stage (over its framebuffer),
    /// and turn on the guest's expensive stats/images polling for the duration.
    func showDockerDashboard(_ id: Profile.ID, container: String? = nil) {
        guard let selPane = pane(id) else { return }
        guard clearAutomationEditor() else { return }   // dirty draft kept
        clearAutomationBoard()
        clearTaskBoard()
        clearInbox()
        hideGrid()
        clearVMDashboard()
        clearKubeDashboard()
        clearRegistryDashboard()
        clearSessionStage()
        if let prev = dockerSelectedID, prev != id, let p = pane(prev) {
            acDelegate?.setDockerWatch(false, in: p)   // hand off watch between VMs
        }
        if selectedID != id { select(profileID: id) }
        dockerSelectedID = id
        listModel.dockerSelectedID = id
        dockerHosting?.removeFromSuperview()
        let view = DockerDashboardView(
            model: selPane.model,
            accentHex: selPane.profile.color.hexInUI,
            onRun:    { [weak self] spec in
                guard let self, let p = self.pane(id) else { return }
                self.acDelegate?.requestDockerRun(spec: spec, in: p)
                // Interactive runs open a tmux tab — surface it by dropping the dashboard.
                if spec.interactive { self.clearDockerDashboard() }
            },
            onStart:  { [weak self] cid in if let p = self?.pane(id) { self?.acDelegate?.requestDockerStart(containerID: cid, in: p) } },
            onStop:   { [weak self] cid in if let p = self?.pane(id) { self?.acDelegate?.requestDockerStop(containerID: cid, in: p) } },
            onRemove: { [weak self] cid in if let p = self?.pane(id) { self?.acDelegate?.requestDockerRemove(containerID: cid, in: p) } },
            onAttach: { [weak self] cid, shell in self?.dockerAttach(profileID: id, containerID: cid, shell: shell) },
            onLogs:   { [weak self] cid in self?.dockerLogs(profileID: id, containerID: cid) },
            onVolumeCreate: { [weak self] name in if let p = self?.pane(id) { self?.acDelegate?.requestDockerVolumeCreate(name: name, in: p) } },
            onVolumeRemove: { [weak self] name in if let p = self?.pane(id) { self?.acDelegate?.requestDockerVolumeRemove(name: name, in: p) } },
            onInstallBinfmt: { [weak self] in if let p = self?.pane(id) { self?.acDelegate?.requestDockerBinfmtInstall(in: p) } },
            onUninstallBinfmt: { [weak self] in if let p = self?.pane(id) { self?.acDelegate?.requestDockerBinfmtUninstall(in: p) } },
            initialContainerID: container)
        let host = NonMovableHostingView(rootView: view)
        host.translatesAutoresizingMaskIntoConstraints = false
        dockerSlot.addSubview(host)
        NSLayoutConstraint.activate([
            host.topAnchor.constraint(equalTo: dockerSlot.topAnchor),
            host.bottomAnchor.constraint(equalTo: dockerSlot.bottomAnchor),
            host.leadingAnchor.constraint(equalTo: dockerSlot.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: dockerSlot.trailingAnchor),
        ])
        dockerHosting = host
        acDelegate?.setDockerWatch(true, in: selPane)
        updateDockerOverlay()
        makeFirstResponder(host)
    }

    /// Tear down the dashboard overlay and stop the guest's gated polling.
    func clearDockerDashboard() {
        guard dockerSelectedID != nil else { return }
        if let id = dockerSelectedID, let p = pane(id) {
            acDelegate?.setDockerWatch(false, in: p)
        }
        dockerSelectedID = nil
        listModel.dockerSelectedID = nil
        dockerHosting?.removeFromSuperview()
        dockerHosting = nil
        updateDockerOverlay()
    }

    private func updateDockerOverlay() {
        dockerSlot.isHidden = (dockerSelectedID == nil)
    }

    // MARK: Kubernetes cluster dashboard overlay

    /// Show a cluster's dashboard in the stage and switch the engine's probe
    /// to the fast/full cadence for the duration.
    func showKubeDashboard(_ id: UUID) {
        guard let delegate = acDelegate, delegate.kubeClusterStore.cluster(id) != nil else { return }
        guard clearAutomationEditor() else { return }   // dirty draft kept
        clearAutomationBoard()
        clearTaskBoard()
        clearInbox()
        hideGrid()
        clearVMDashboard()
        clearDockerDashboard()
        clearKubeDashboard()
        clearRegistryDashboard()
        clearSessionStage()
        if let prev = kubeSelectedID, prev != id { delegate.kubeClusterEngine.setWatch(prev, false) }
        kubeSelectedID = id
        listModel.kubeSelectedID = id
        kubeHosting?.removeFromSuperview()
        let engine = delegate.kubeClusterEngine
        let actions = KubeDashboardActions(
            start:   { engine.start(id) },
            stop:    { Task { await engine.stop(id) } },
            restart: { engine.restart(id) },
            delete:  { [weak self] in
                Task { @MainActor in
                    self?.clearKubeDashboard()
                    await engine.delete(id)
                }
            },
            setAccess: { engine.setAccess(id, $0) },
            setAutoStart: { engine.setAutoStart(id, $0) },
            copyKubeconfig: { if let y = engine.kubeconfigYAML(id) { platformCopyToPasteboard(y) } })
        let view = KubeDashboardView(
            store: delegate.kubeClusterStore, clusterID: id,
            workspaces: delegate.profiles.map { KubeWorkspaceRef(id: $0.id, name: $0.name) },
            actions: actions)
        let host = NonMovableHostingView(rootView: view)
        host.sizingOptions = []
        host.translatesAutoresizingMaskIntoConstraints = false
        kubeSlot.addSubview(host)
        NSLayoutConstraint.activate([
            host.topAnchor.constraint(equalTo: kubeSlot.topAnchor),
            host.bottomAnchor.constraint(equalTo: kubeSlot.bottomAnchor),
            host.leadingAnchor.constraint(equalTo: kubeSlot.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: kubeSlot.trailingAnchor),
        ])
        kubeHosting = host
        kubeSlot.isHidden = false
        engine.setWatch(id, true)
        makeFirstResponder(host)
    }

    func clearKubeDashboard() {
        guard let id = kubeSelectedID else { return }
        acDelegate?.kubeClusterEngine.setWatch(id, false)
        kubeSelectedID = nil
        listModel.kubeSelectedID = nil
        kubeHosting?.removeFromSuperview()
        kubeHosting = nil
        kubeSlot.isHidden = true
    }

    /// The creation sheet; on Create the engine provisions and the new
    /// cluster's dashboard (its setup log) takes the stage.
    func showNewKubeCluster() {
        guard let delegate = acDelegate, kubeSheetWindow == nil else { return }
        let hostGB = Int(ProcessInfo.processInfo.physicalMemory / (1024 * 1024 * 1024))
        let sheet = NewKubeClusterSheet(
            workspaces: delegate.profiles.map { KubeWorkspaceRef(id: $0.id, name: $0.name) },
            existingNames: delegate.kubeClusterStore.clusters.map(\.name),
            hostMemoryGB: hostGB,
            onCreate: { [weak self] name, spec, access, autoStart, synologyPassword in
                guard let self else { return }
                self.dismissKubeSheet()
                let cluster = delegate.kubeClusterEngine.create(name: name, spec: spec, access: access,
                                                                autoStart: autoStart, synologyPassword: synologyPassword)
                self.listModel.machinesExpanded = true
                self.showKubeDashboard(cluster.id)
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

    // MARK: Rewind home

    private var rewindSheetWindow: NSWindow?

    /// "Rewind home…" on a machine: the sheet over its home's rollback
    /// points. Lists and rewinds through the app delegate's store.
    func showRewindHome(_ id: Profile.ID) {
        guard let delegate = acDelegate, rewindSheetWindow == nil,
              let profile = delegate.profiles.first(where: { $0.id == id }) else { return }
        let sheet = HomeRewindSheet(
            name: profile.name,
            isRunning: { [weak self] in
                guard let self else { return false }
                let state = self.listModel.profileRows.first { $0.id == id }?.state
                return state == .running || state == .booting
            },
            list: { [weak delegate] in delegate?.homeCheckpoints(for: id) ?? [] },
            rewind: { [weak delegate] cp in delegate?.rewindHome(id, to: cp) },
            shutdown: { [weak delegate] in delegate?.shutdownProfile(id) },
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

    // MARK: Container registry dashboard overlay

    func showRegistryDashboard(_ id: UUID) {
        guard let delegate = acDelegate, delegate.kubeClusterStore.registry(id) != nil else { return }
        guard clearAutomationEditor() else { return }   // dirty draft kept
        clearAutomationBoard()
        clearTaskBoard()
        clearInbox()
        hideGrid()
        clearVMDashboard()
        clearDockerDashboard()
        clearKubeDashboard()
        clearRegistryDashboard()
        clearSessionStage()
        if let prev = registrySelectedID, prev != id { delegate.kubeClusterEngine.setWatch(prev, false) }
        registrySelectedID = id
        listModel.registrySelectedID = id
        registryHosting?.removeFromSuperview()
        let engine = delegate.kubeClusterEngine
        let actions = KubeRegistryActions(
            start:   { engine.startRegistry(id) },
            stop:    { Task { await engine.stopRegistry(id) } },
            restart: { engine.restartRegistry(id) },
            delete:  { [weak self] in
                Task { @MainActor in
                    self?.clearRegistryDashboard()
                    await engine.deleteRegistry(id)
                }
            },
            setAccess: { engine.setRegistryAccess(id, $0) },
            setAutoStart: { engine.setRegistryAutoStart(id, $0) })
        let view = KubeRegistryDashboardView(
            store: delegate.kubeClusterStore, registryID: id,
            workspaces: delegate.profiles.map { KubeWorkspaceRef(id: $0.id, name: $0.name) },
            actions: actions)
        let host = NonMovableHostingView(rootView: view)
        host.sizingOptions = []
        host.translatesAutoresizingMaskIntoConstraints = false
        registrySlot.addSubview(host)
        NSLayoutConstraint.activate([
            host.topAnchor.constraint(equalTo: registrySlot.topAnchor),
            host.bottomAnchor.constraint(equalTo: registrySlot.bottomAnchor),
            host.leadingAnchor.constraint(equalTo: registrySlot.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: registrySlot.trailingAnchor),
        ])
        registryHosting = host
        registrySlot.isHidden = false
        engine.setWatch(id, true)
        makeFirstResponder(host)
    }

    func clearRegistryDashboard() {
        guard let id = registrySelectedID else { return }
        acDelegate?.kubeClusterEngine.setWatch(id, false)
        registrySelectedID = nil
        listModel.registrySelectedID = nil
        registryHosting?.removeFromSuperview()
        registryHosting = nil
        registrySlot.isHidden = true
    }

    /// Debug/screenshot hook: unfold the Machines section of the sidebar.
    func expandMachines() {
        listModel.machinesExpanded = true
    }

    /// Debug/screenshot hook: close the cluster / registry creation sheet.
    func dismissInfrastructureSheet() {
        dismissKubeSheet()
    }

    func showNewRegistry() {
        guard let delegate = acDelegate, kubeSheetWindow == nil else { return }
        let sheet = NewRegistrySheet(
            workspaces: delegate.profiles.map { KubeWorkspaceRef(id: $0.id, name: $0.name) },
            existingNames: delegate.kubeClusterStore.registries.map(\.name),
            onCreate: { [weak self] name, memoryGB, diskGB, access, autoStart in
                guard let self else { return }
                self.dismissKubeSheet()
                let registry = delegate.kubeClusterEngine.createRegistry(
                    name: name, access: access, memoryGB: memoryGB, diskGB: diskGB, autoStart: autoStart)
                self.listModel.machinesExpanded = true
                self.showRegistryDashboard(registry.id)
            },
            onCancel: { [weak self] in self?.dismissKubeSheet() })
        let hc = NSHostingController(rootView: sheet)
        let win = NSWindow(contentViewController: hc)
        win.styleMask = [.titled]
        win.isReleasedWhenClosed = false
        kubeSheetWindow = win
        beginSheet(win)
    }

    func performRegistryAction(_ id: UUID, _ action: KubeRowAction) {
        guard let engine = acDelegate?.kubeClusterEngine else { return }
        switch action {
        case .start:   engine.startRegistry(id)
        case .stop:    Task { await engine.stopRegistry(id) }
        case .restart: engine.restartRegistry(id)
        case .access:  showRegistryDashboard(id)
        case .delete:
            guard let r = acDelegate?.kubeClusterStore.registry(id) else { return }
            let alert = NSAlert()
            alert.messageText = String(format: NSLocalizedString("Delete registry “%@”?", comment: "registry"), r.name)
            alert.informativeText = NSLocalizedString("Stops the registry VM and deletes every image it holds. Workspaces and clusters stop trusting its address. This can't be undone.", comment: "registry")
            alert.alertStyle = .warning
            alert.addButton(withTitle: NSLocalizedString("Delete", comment: ""))
            alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
            alert.beginSheetModal(for: self) { [weak self] resp in
                guard resp == .alertFirstButtonReturn else { return }
                if self?.registrySelectedID == id { self?.clearRegistryDashboard() }
                Task { await engine.deleteRegistry(id) }
            }
        }
    }

    /// Sidebar row verbs (⋯ menu / right-click).
    func performKubeAction(_ id: UUID, _ action: KubeRowAction) {
        guard let engine = acDelegate?.kubeClusterEngine else { return }
        switch action {
        case .start:   engine.start(id)
        case .stop:    Task { await engine.stop(id) }
        case .restart: engine.restart(id)
        case .access:  showKubeDashboard(id)
        case .delete:
            guard let c = acDelegate?.kubeClusterStore.cluster(id) else { return }
            let alert = NSAlert()
            alert.messageText = String(format: NSLocalizedString("Delete cluster “%@”?", comment: "k8s"), c.name)
            alert.informativeText = NSLocalizedString("Stops every node and deletes their disks, including all Longhorn volumes. Workspaces lose the cluster from their kubeconfig. This can't be undone.", comment: "k8s")
            alert.alertStyle = .warning
            alert.addButton(withTitle: NSLocalizedString("Delete", comment: ""))
            alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
            alert.beginSheetModal(for: self) { [weak self] resp in
                guard resp == .alertFirstButtonReturn else { return }
                if self?.kubeSelectedID == id { self?.clearKubeDashboard() }
                Task { await engine.delete(id) }
            }
        }
    }

    // MARK: VM dashboard overlay

    /// Show the workspace VM dashboard (vitals + config) over the framebuffer.
    /// Shown for any run state: a running VM gets live vitals; a suspended/off
    /// one shows the spec + config (more useful than a black framebuffer).
    func showVMDashboard(_ id: Profile.ID, editingNotes: Bool = false) {
        guard let profile = acDelegate?.profile(for: id) else { return }
        guard clearAutomationEditor() else { return }   // dirty draft kept
        clearAutomationBoard()
        clearTaskBoard()
        clearInbox()
        clearDockerDashboard()
        clearKubeDashboard()
        clearRegistryDashboard()
        clearSessionStage()
        let p = pane(id)
        let state = listModel.profileRows.first { $0.id == id }?.state ?? (p != nil ? .running : .off)
        vmDashboardSelectedID = id
        vmDashboardHosting?.removeFromSuperview()
        let info = acDelegate?.vmDashboardData(for: id)
        let view = VMDashboardView(
            model: p?.model,
            // The saved copy: the pane's is the one it booted with (its
            // notes from before a dashboard save).
            profile: profile,
            accentHex: profile.color.hexInUI,
            state: state,
            vCPUs: UbuntuSandboxVM.runtimeCPUs,
            diskAllocatedBytes: info?.diskAllocated ?? 0,
            diskCapacityBytes: info?.diskCapacity ?? 0,
            startedAt: info?.startedAt,
            onNewTerminal: { [weak self] in self?.newTab(profileID: id) },
            onSuspend:     { [weak self] in self?.acDelegate?.suspendProfile(id) },
            onReboot:      { [weak self] in self?.acDelegate?.restartProfile(id) },
            onShutdown:    { [weak self] in self?.acDelegate?.shutdownProfile(id) },
            onResume:      { [weak self] in self?.acDelegate?.startProfile(id); self?.clearVMDashboard() },
            onSaveNotes:   { [weak self] text, base in self?.acDelegate?.setNotes(id, text, ifStill: base) ?? .failed },
            startsEditingNotes: editingNotes)
        let host = NonMovableHostingView(rootView: view)
        host.translatesAutoresizingMaskIntoConstraints = false
        vmDashboardSlot.addSubview(host)
        NSLayoutConstraint.activate([
            host.topAnchor.constraint(equalTo: vmDashboardSlot.topAnchor),
            host.bottomAnchor.constraint(equalTo: vmDashboardSlot.bottomAnchor),
            host.leadingAnchor.constraint(equalTo: vmDashboardSlot.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: vmDashboardSlot.trailingAnchor),
        ])
        vmDashboardHosting = host
        updateVMOverlay()
    }

    /// The shown workspace's profile changed (a settings save, the sidebar
    /// refresh): the dashboard shows the new copy — notes, name, color —
    /// without being rebuilt, so its vitals history keeps.
    func refreshVMDashboard() {
        // The saved copy, never the pane's: a pane keeps the profile it
        // booted with, and would turn a running workspace's dashboard back
        // to its notes from before the save.
        guard let id = vmDashboardSelectedID, let host = vmDashboardHosting,
              let profile = acDelegate?.profile(for: id) else { return }
        var view = host.rootView
        guard view.profile != profile else { return }
        view.profile = profile
        view.accentHex = profile.color.hexInUI
        host.rootView = view
    }

    func clearVMDashboard() {
        guard vmDashboardSelectedID != nil else { return }
        vmDashboardSelectedID = nil
        vmDashboardHosting?.removeFromSuperview()
        vmDashboardHosting = nil
        updateVMOverlay()
    }

    private func updateVMOverlay() {
        vmDashboardSlot.isHidden = (vmDashboardSelectedID == nil)
    }

    // MARK: Automation editor overlay

    /// Show the automation editor as the stage surface — an existing
    /// automation's, or a blank one (id = nil, the sidebar "+").
    /// Rebuilt on every show so the profile snapshot (names, credentials,
    /// ask-before-use flags) is current.
    func showAutomationEditor(_ id: UUID?, prefill: AutomationPrefill? = nil,
                              trigger: ScheduledAutomation.TriggerKind? = nil) {
        guard let delegate = acDelegate else { return }
        if automationEditorVisible {
            // Re-clicking the automation that's already open must not
            // silently rebuild over an edited draft — keep the editor as-is.
            if id != nil, id == listModel.automationSelectedID,
               automationDraftDirty { return }
            // Switching to another automation (or "+") discards the current
            // draft — same warning as any other navigation away.
            guard clearAutomationEditor() else { return }
        }
        hideGrid()
        clearAutomationBoard()
        clearTaskBoard()
        clearInbox()
        clearDockerDashboard()
        clearKubeDashboard()
        clearRegistryDashboard()
        clearVMDashboard()
        clearSessionStage()
        automationEditorVisible = true
        automationDraftDirty = false
        listModel.automationSelectedID = id
        automationHosting?.removeFromSuperview()
        let view = AutomationEditorView(
            store: delegate.scheduledAutomationStore,
            // Bromure Sidecar Macs run automations too (as the fat client lists them).
            profiles: delegate.profiles + delegate.attachedMachines.values
                .sorted { $0.shownName.localizedStandardCompare($1.shownName) == .orderedAscending }
                .map(\.profile),
            sidecarIDs: Set(delegate.attachedMachines.keys),
            toolSpecs: { [weak delegate] p in delegate?.readyToolSpecs(for: p) ?? p.allToolSpecs },
            listFolders: { [weak delegate] pid, path in await delegate?.listGuestFolders(profileID: pid, path: path) },
            editing: id,
            prefill: prefill,
            initialTrigger: trigger,
            onSave: { [weak self] automation in
                self?.acDelegate?.saveAutomation(automation)
                self?.clearAutomationEditor(force: true)
                self?.showAutomationBoard(tab: .automations)
            },
            onRunNow: { [weak self] automation in
                self?.acDelegate?.saveAutomation(automation)
                self?.acDelegate?.runAutomationNow(automation.id)
                self?.clearAutomationEditor(force: true)
                self?.showAutomationBoard(tab: .runs)
            },
            onDelete: { [weak self] automationID in
                self?.acDelegate?.confirmDeleteAutomation(automationID)
            },
            onEditWorkspace: { [weak self] profileID in
                self?.acDelegate?.sidebarEditProfile(profileID)
            },
            onDirtyChange: { [weak self] dirty in
                self?.automationDraftDirty = dirty
            },
            onClose: { [weak self] in
                // Back to the hub; a dirty draft asks first.
                guard let self, self.clearAutomationEditor() else { return }
                self.showAutomationBoard()
            })
        let host = NonMovableHostingView(rootView: view)
        host.translatesAutoresizingMaskIntoConstraints = false
        automationSlot.addSubview(host)
        NSLayoutConstraint.activate([
            host.topAnchor.constraint(equalTo: automationSlot.topAnchor),
            host.bottomAnchor.constraint(equalTo: automationSlot.bottomAnchor),
            host.leadingAnchor.constraint(equalTo: automationSlot.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: automationSlot.trailingAnchor),
        ])
        automationHosting = host
        automationSlot.isHidden = false
        makeFirstResponder(host)
    }

    /// Tear the editor down. An edited draft warns first; false = the user
    /// chose to keep editing, so the caller must abort its navigation.
    /// `force` skips the warning — for after a save/delete, when the draft
    /// is no longer worth anything.
    @discardableResult
    func clearAutomationEditor(force: Bool = false) -> Bool {
        guard automationEditorVisible else { return true }
        if !force, automationDraftDirty {
            let alert = NSAlert()
            alert.messageText = NSLocalizedString(
                "Discard changes to this automation?", comment: "")
            alert.informativeText = NSLocalizedString(
                "You edited this automation but didn't save. Leaving now discards those changes.",
                comment: "")
            alert.alertStyle = .warning
            alert.addButton(withTitle: NSLocalizedString("Keep Editing", comment: ""))
            alert.addButton(withTitle: NSLocalizedString("Discard Changes", comment: ""))
            if alert.runModal() == .alertFirstButtonReturn { return false }
        }
        automationEditorVisible = false
        automationDraftDirty = false
        listModel.automationSelectedID = nil
        automationHosting?.removeFromSuperview()
        automationHosting = nil
        automationSlot.isHidden = true
        return true
    }

    /// Show the Automations hub as the stage surface (Overview / Findings /
    /// Repositories / Board). The hosting view is built once and kept —
    /// everything it renders reads live observable state.
    func showAutomationBoard(tab: AutomationHubModel.Tab? = nil) {
        if let tab { automationHub.tab = tab }
        guard let delegate = acDelegate else { return }
        guard clearAutomationEditor() else { return }   // dirty draft kept
        hideGrid()
        clearTaskBoard()
        clearInbox()
        clearDockerDashboard()
        clearKubeDashboard()
        clearRegistryDashboard()
        clearVMDashboard()
        clearSessionStage()
        listModel.automationBoardSelected = true
        if kanbanHosting == nil {
            let view = AutomationHubView(
                automationStore: delegate.scheduledAutomationStore,
                findingStore: delegate.findingStore,
                taskStore: delegate.codingTaskStore,
                model: listModel,
                hub: automationHub,
                workspaces: { [weak self] in self?.acDelegate?.watchWorkspaceChoices() ?? [] },
                promptGuardInstalled: { PromptInjectionModels.isInstalled(.promptGuard) },
                actions: AutomationHubView.Actions(
                    board: AutomationKanbanView.Actions(
                        selectAutomation: { [weak self] id in self?.showAutomationEditor(id) },
                        newAutomation: { [weak self] in self?.showAutomationEditor(nil) },
                        runNow: { [weak self] id in self?.acDelegate?.runAutomationNow(id) },
                        toggle: { [weak self] id in self?.acDelegate?.toggleAutomation(id) },
                        delete: { [weak self] id in self?.acDelegate?.confirmDeleteAutomation(id) },
                        openRun: { [weak self] run in self?.acDelegate?.openAutomationRun(run) },
                        acknowledge: { [weak self] id in
                            self?.acDelegate?.scheduledAutomationStore.acknowledge(id)
                        },
                        runAnyway: { [weak self] id in
                            self?.acDelegate?.scheduledAutomationEngine.runAnyway(id)
                        }),
                    newAutomation: { [weak self] kind in self?.showAutomationEditor(nil, trigger: kind) },
                    saveWatch: { [weak self] w, scan in self?.acDelegate?.saveWatch(w, scanNow: scan) },
                    deleteWatch: { [weak self] id in
                        self?.acDelegate?.repoWatchEngine.removeWatch(id, removeFindings: true)
                    },
                    toggleWatch: { [weak self] id in self?.acDelegate?.repoWatchEngine.toggleWatch(id) },
                    scanNow: { [weak self] id in self?.acDelegate?.repoWatchEngine.scanNow(id) },
                    scanBaseline: { [weak self] id in
                        self?.acDelegate?.repoWatchEngine.scanNow(id, baseline: true)
                    },
                    fix: { [weak self] id, confirmed, done in
                        guard let d = self?.acDelegate, let f = d.findingStore.finding(id) else {
                            done(.failed(NSLocalizedString("that finding is gone", comment: "finding hand-over failure")))
                            return
                        }
                        if f.handOverRefusal(confirmed: confirmed) != nil {
                            done(.flagged(warning: f.screenWarning ?? "")); return
                        }
                        done(d.repoWatchEngine.fix(id) == nil
                             ? .failed(NSLocalizedString("couldn't start the fix", comment: "finding hand-over failure"))
                             : .done)
                    },
                    routeToSwitchboard: { [weak self] id, room, confirmed, done in
                        guard let d = self?.acDelegate, let f = d.findingStore.finding(id) else {
                            done(.failed(NSLocalizedString("that finding is gone", comment: "finding hand-over failure")))
                            return
                        }
                        if f.handOverRefusal(confirmed: confirmed) != nil {
                            done(.flagged(warning: f.screenWarning ?? "")); return
                        }
                        done(d.routeFindingToSwitchboard(id, room: room, confirmed: confirmed)
                             ? .done
                             : .failed(NSLocalizedString("no Switchboard could be started", comment: "finding hand-over failure")))
                    },
                    switchboardRooms: { [weak self] in self?.acDelegate?.switchboardRoomChoices() ?? [] },
                    askSession: { [weak self] id, sid, confirmed, done in
                        Task { @MainActor in
                            guard let d = self?.acDelegate else {
                                done(.failed(NSLocalizedString("that session is gone", comment: "finding → session failure")))
                                return
                            }
                            if let f = d.findingStore.finding(id), f.handOverRefusal(confirmed: confirmed) != nil {
                                done(.flagged(warning: f.screenWarning ?? "")); return
                            }
                            done(await d.routeFindingToSession(id, session: sid, confirmed: confirmed).map { .failed($0) } ?? .done)
                        }
                    },
                    sessionChoices: { [weak self] in self?.acDelegate?.findingSessionChoices() ?? [] },
                    openTask: { [weak self] id in self?.acDelegate?.openFixTask(id) },
                    setStatus: { [weak self] id, status, note in
                        self?.acDelegate?.findingStore.setStatus(id, status, note: note)
                    },
                    markDuplicate: { [weak self] id, of in
                        self?.acDelegate?.findingStore.markDuplicate(id, of: of)
                    },
                    deleteFinding: { [weak self] id in self?.acDelegate?.findingStore.removeFinding(id) },
                    // The watch sheet's "Edit Workspace…": its credentials (the
                    // GitHub token a watch needs).
                    editWorkspace: { [weak self] id in
                        guard let d = self?.acDelegate,
                              let p = d.profiles.first(where: { $0.id == id }) else { return }
                        d.openEditorWindow(editing: p, category: .credentials)
                    },
                    fetchRepos: { [weak self] pid in
                        try await self?.acDelegate?.fetchGitHubRepos(profileID: pid) ?? []
                    }))
            let host = NonMovableHostingView(rootView: view)
            // The board's SwiftUI max-width must never resize the WINDOW —
            // same required-constraint gotcha as the file pane (sizingOptions).
            host.sizingOptions = []
            host.translatesAutoresizingMaskIntoConstraints = false
            kanbanSlot.addSubview(host)
            NSLayoutConstraint.activate([
                host.topAnchor.constraint(equalTo: kanbanSlot.topAnchor),
                host.bottomAnchor.constraint(equalTo: kanbanSlot.bottomAnchor),
                host.leadingAnchor.constraint(equalTo: kanbanSlot.leadingAnchor),
                host.trailingAnchor.constraint(equalTo: kanbanSlot.trailingAnchor),
            ])
            kanbanHosting = host
        }
        kanbanSlot.isHidden = false
    }

    /// Hide the board (the hosting view is kept for the next show).
    func clearAutomationBoard() {
        guard listModel.automationBoardSelected else { return }
        listModel.automationBoardSelected = false
        kanbanSlot.isHidden = true
    }

    /// Show the coding-task kanban board (Backlog / In Progress / Testing /
    /// Done) as the stage surface.
    func showTaskBoard() {
        guard let delegate = acDelegate else { return }
        guard clearAutomationEditor() else { return }   // dirty draft kept
        hideGrid()
        clearAutomationBoard()
        clearDockerDashboard()
        clearKubeDashboard()
        clearRegistryDashboard()
        clearVMDashboard()
        clearSessionStage()
        clearInbox()
        listModel.taskBoardSelected = true
        if taskBoardHosting == nil {
            let view = CodingKanbanView(
                store: delegate.codingTaskStore,
                model: listModel,
                profilesProvider: { [weak self] in self?.acDelegate?.profiles ?? [] },
                toolSpecs: { [weak self] p in self?.acDelegate?.readyToolSpecs(for: p) ?? p.allToolSpecs },
                actions: CodingKanbanView.Actions(
                    start: { [weak self] id in self?.acDelegate?.codingTaskEngine.start(id) },
                    plan: { [weak self] id in
                        self?.acDelegate?.codingTaskEngine.plan(id)
                        // The interview happens HERE, in the native window —
                        // the worktree tab is just the machinery underneath.
                        self?.acDelegate?.planSessionWindows.open(taskID: id)
                    },
                    openReview: { [weak self] id in
                        self?.acDelegate?.taskReviewWindows.open(taskID: id)
                    },
                    jumpToRun: { [weak self] task in
                        guard let self, let slug = task.branchSlug else { return }
                        // The run's tab is a session on the home screen.
                        if self.listModel.sessionsFirst,
                           let entry = self.listModel.entries.first(where: { $0.id == task.profileID }),
                           let tab = entry.model.tabs.first(where: {
                               AutomationBoard.branchMatches($0.worktreeBranch, slug: slug) }) {
                            self.selectSession(profileID: task.profileID, windowIndex: tab.index)
                            return
                        }
                        self.focusWorktreeTab(profileID: task.profileID, slug: slug)
                    },
                    moveToTesting: { [weak self] id in
                        self?.acDelegate?.codingTaskEngine.moveToTesting(id)
                    },
                    backToInProgress: { [weak self] id in
                        self?.acDelegate?.codingTaskEngine.moveToInProgress(id)
                    },
                    merge: { [weak self] id in
                        // The review window, on its Merge confirmation.
                        self?.acDelegate?.taskReviewWindows.open(taskID: id, confirm: .merge)
                    },
                    mergeBatch: { [weak self] ids, push in
                        self?.acDelegate?.codingTaskEngine.landBatch(ids, push: push)
                    },
                    closeNoMerge: { [weak self] id in
                        self?.acDelegate?.codingTaskEngine.closeWithoutMerge(id)
                    },
                    markDone: { [weak self] id in
                        self?.acDelegate?.codingTaskEngine.markDone(id)
                    },
                    stop: { [weak self] id in
                        self?.acDelegate?.codingTaskEngine.stopToBacklog(id)
                    },
                    startOver: { [weak self] id in
                        self?.acDelegate?.codingTaskEngine.startOver(id)
                    },
                    reorder: { [weak self] id, rank in
                        self?.acDelegate?.codingTaskStore.mutate(id) { $0.queueRank = rank }
                    },
                    delete: { [weak self] id in
                        self?.acDelegate?.codingTaskStore.remove(id)
                        self?.acDelegate?.codingTaskEngine.pumpQueue()
                    },
                    save: { [weak self] task in
                        self?.acDelegate?.codingTaskStore.upsert(task)
                    },
                    saveWithAttachments: { [weak self] task, add, remove, done in
                        done(self?.acDelegate?.codingTaskStore.save(task, adding: add, removing: remove))
                    },
                    validate: { [weak self] task in
                        // Persist the draft first so the result has a home.
                        self?.acDelegate?.codingTaskStore.upsert(task)
                        self?.acDelegate?.codingTaskEngine.validate(task.id)
                    },
                    openPlanSession: { [weak self] id in
                        self?.acDelegate?.planSessionWindows.open(taskID: id)
                    },
                    destroy: { [weak self] id in
                        self?.acDelegate?.codingTaskEngine.destroy(id)
                    },
                    resume: { [weak self] id in
                        self?.acDelegate?.codingTaskEngine.resumeSession(id)
                    },
                    openTranscript: { [weak self] id in
                        self?.acDelegate?.taskTranscriptWindows.open(taskID: id)
                    },
                    assignees: { [weak self] in self?.acDelegate?.taskDispatcher.choices() ?? TaskAssigneeChoices() },
                    assign: { [weak self] id, a in self?.acDelegate?.taskDispatcher.assign(id, to: a) },
                    answer: { [weak self] id, ask, text, files in
                        await self?.acDelegate?.taskDispatcher.answer(id, askID: ask, text: text,
                                                                      attachments: files) ?? false
                    },
                    recall: { [weak self] id, run in _ = self?.acDelegate?.taskDispatcher.recall(id, run: run) },
                    openAssignee: { [weak self] task in
                        guard let self, let a = task.assignment else { return }
                        switch a.kind {
                        case .session: self.selectSession(a.id)
                        case .room: self.showRoom(a.id)
                        case .worktree: break
                        case .switchboard:
                            if let sid = self.acDelegate?.switchboardEngine.switchboard?.id {
                                self.selectSession(sid)
                            }
                        }
                    },
                    retryLanding: { [weak self] id in self?.acDelegate?.codingTaskEngine.retryLanding(id) },
                    check: { [weak self] id, run in
                        guard let engine = self?.acDelegate?.codingTaskEngine else { return }
                        run ? engine.checkNow(id) : engine.skipCheck(id)
                    },
                    setBudget: { [weak self] in self?.acDelegate?.codingTaskEngine.setBudget($0, dollars: $1, size: $2) },
                    setSize: { [weak self] in self?.acDelegate?.codingTaskEngine.setSize($0, $1, model: $2, sendBack: $3) },
                    modelGroups: { TaskRoute.groups(ModelSettingsStore.shared.effective(for: $0)) }),
                sessionStore: delegate.homeSessionStore)
            let host = NonMovableHostingView(rootView: view)
            host.sizingOptions = []
            host.translatesAutoresizingMaskIntoConstraints = false
            taskBoardSlot.addSubview(host)
            NSLayoutConstraint.activate([
                host.topAnchor.constraint(equalTo: taskBoardSlot.topAnchor),
                host.bottomAnchor.constraint(equalTo: taskBoardSlot.bottomAnchor),
                host.leadingAnchor.constraint(equalTo: taskBoardSlot.leadingAnchor),
                host.trailingAnchor.constraint(equalTo: taskBoardSlot.trailingAnchor),
            ])
            taskBoardHosting = host
        }
        taskBoardSlot.isHidden = false
    }

    func clearTaskBoard() {
        guard listModel.taskBoardSelected else { return }
        listModel.taskBoardSelected = false
        taskBoardSlot.isHidden = true
    }

    /// The decisions inbox as the stage surface — the window's home.
    func showInbox(tab: DecisionInboxModel.Tab? = nil) {
        guard let delegate = acDelegate else { return }
        guard clearAutomationEditor() else { return }   // dirty draft kept
        hideGrid()
        clearAutomationBoard()
        clearDockerDashboard()
        clearKubeDashboard()
        clearRegistryDashboard()
        clearVMDashboard()
        clearSessionStage()
        clearTaskBoard()
        startInbox()
        if let tab { inbox.tab = tab; inbox.openID = nil }
        listModel.inboxSelected = true
        if inboxHosting == nil {
            let host = NonMovableHostingView(rootView: DecisionInboxView(model: inbox))
            host.sizingOptions = []
            host.translatesAutoresizingMaskIntoConstraints = false
            inboxSlot.addSubview(host)
            NSLayoutConstraint.activate([
                host.topAnchor.constraint(equalTo: inboxSlot.topAnchor),
                host.bottomAnchor.constraint(equalTo: inboxSlot.bottomAnchor),
                host.leadingAnchor.constraint(equalTo: inboxSlot.leadingAnchor),
                host.trailingAnchor.constraint(equalTo: inboxSlot.trailingAnchor),
            ])
            inboxHosting = host
        }
        inboxSlot.isHidden = false
        inbox.refresh()
        makeFirstResponder(inboxHosting)
    }

    /// The inbox keeps its counts current from the window's first home on
    /// (the sidebar shows them whatever is on stage).
    func startInbox() {
        guard inbox.host == nil, let delegate = acDelegate else { return }
        inbox.host = delegate
        inbox.start()
    }

    func clearInbox() {
        guard listModel.inboxSelected else { return }
        listModel.inboxSelected = false
        inboxSlot.isHidden = true
    }

    /// Land on a worktree tab from a board card: leave any overlay and
    /// select the tab (main-window position) — the grid's jump, reused.
    func focusWorktreeTab(profileID: Profile.ID, slug: String) {
        clearTaskBoard()
        clearInbox()
        clearAutomationBoard()
        hideGrid()
        clearSessionStage()
        if let entry = listModel.entries.first(where: { $0.id == profileID }),
           let position = entry.model.tabs.firstIndex(where: {
               AutomationBoard.branchMatches($0.worktreeBranch, slug: slug)
           }) {
            selectTab(profileID: profileID, index: position)
        } else {
            selectRow(profileID)
        }
        makeKeyAndOrderFront(nil)
    }

    /// Workspace name clicked in the source list → select it and surface its
    /// dashboard, whether the VM is running, suspended, or off.
    func selectWorkspaceName(_ id: Profile.ID) {
        guard clearAutomationEditor() else { return }   // dirty draft kept
        selectRow(id)
        showVMDashboard(id)
    }

    /// Honour the selected profile's terminal-transparency setting. The pane's
    /// own container layer carries the alpha; here we flip the *window* to
    /// non-opaque and clear the *stage* backing so that alpha composites against
    /// the desktop — frosted by the window-server blur — and ONLY the
    /// framebuffer: the sidebar/divider/titlebar stay opaque. Opaque profiles
    /// keep the solid black stage (nice during boot).
    private func applyOpacityChrome(for pane: SessionPane?) {
        // The beautified transcript is a chat surface — always opaque, never the
        // terminal's window translucency (which would show through as a scrim).
        let beautified = pane?.viewMode == .beautified
        let opacity = beautified ? 1.0 : (pane.map { min(1.0, max(0.3, $0.profile.windowOpacity)) } ?? 1.0)
        if opacity < 1.0 {
            isOpaque = false
            backgroundColor = .clear
            stage.layer?.backgroundColor = NSColor.clear.cgColor
            setBackgroundFrost(radius: Self.terminalFrostRadius)
        } else {
            isOpaque = true
            backgroundColor = nil
            // A session's page keeps the canvas behind it (see setSessionHeader).
            let sessionPage = sessionHeaderHost?.isHidden == false
            effectiveAppearance.performAsCurrentDrawingAppearance {
                stage.layer?.backgroundColor = (sessionPage ? NSColor.acCanvas : NSColor.black).cgColor
            }
            setBackgroundFrost(radius: 0)
        }
    }

    // MARK: Tab actions (forward to the pane)

    /// `asTerminal: false` — a session's chat is being put on stage; the
    /// tab is switched but not flipped to the terminal.
    func selectTab(profileID id: Profile.ID, index: Int, asTerminal: Bool = true) {
        guard clearAutomationEditor() else { return }   // dirty draft kept
        hideGrid()
        // The boards overlay the stage: without this, clicking a sidebar
        // tab while a kanban is up switches the (hidden) terminal and
        // looks like a dead click.
        clearTaskBoard()
        clearInbox()
        clearAutomationBoard()
        clearDockerDashboard()
        clearKubeDashboard()
        clearRegistryDashboard()
        clearVMDashboard()
        // Mount it when it isn't what the stage holds — not only when another
        // machine was picked: a pane removed and re-added while a room had
        // the stage (re-attached quietly, never mounted) kept `selectedID`,
        // and its sessions came back to a blank stage with no composer.
        // The tab first: mounting the pane builds the chat of its active tab,
        // which would be the session it showed last, not this one.
        if let p = pane(id), p.model.tabs.indices.contains(index) { p.model.activeIndex = index }
        if selectedID != id || !isMounted(id) { select(profileID: id) }
        guard let pane = pane(id) else { return }
        pane.switchTo(index: index)
        // A tab picked by hand from the Machines list is a terminal — the
        // chat is what sessions are for.
        if asTerminal {
            pane.sessionOnStage = false
            pane.setViewMode(.terminal, persist: false)
            pane.updateNativeTerminalMount()
            listModel.beautifiedActive = false
        }
    }
    func newTab(profileID id: Profile.ID) {
        guard clearAutomationEditor() else { return }   // dirty draft kept
        hideGrid()
        clearTaskBoard()
        clearInbox()
        clearAutomationBoard()
        clearDockerDashboard()
        clearKubeDashboard()
        clearRegistryDashboard()
        clearVMDashboard()
        if selectedID != id { select(profileID: id) }
        if let p = pane(id) { acDelegate?.spawnNewTab(in: p) }
    }
    func closeTab(profileID id: Profile.ID, index: Int) {
        pane(id)?.closeTab(at: index)
    }

    /// Right-click worktree actions. Reads the tab + its VM's primary tool and
    /// hands off to the delegate (dialogs + guest commands).
    func handleTabAction(profileID id: Profile.ID, index: Int, action: TabAction) {
        guard let p = pane(id), index < p.model.tabs.count else { return }
        let tab = p.model.tabs[index]
        let tool = p.profile.tool.rawValue
        switch action {
        case .newWorktree:
            guard let cwd = tab.cwd, !cwd.isEmpty else {
                // No cwd from the roster — almost always a VM still running an
                // older guest agent (worktrees shipped later). Tell the user
                // the fix instead of failing silently.
                let alert = NSAlert()
                alert.messageText = NSLocalizedString("This tab's working directory isn't available yet", comment: "")
                alert.informativeText = NSLocalizedString(
                    "The workspace is likely running an older in-VM agent. Restart the workspace (Shutdown, then Start) so it picks up worktree support, then try again.",
                    comment: "")
                alert.runModal()
                return
            }
            acDelegate?.presentCreateWorktree(cwd: cwd, defaultTool: tool, in: p)
        case .merge:
            acDelegate?.presentMergeWorktree(tab: tab, allTabs: p.model.tabs, in: p)
        case .attachTerminal:
            guard let branch = tab.worktreeBranch, !branch.isEmpty,
                  let root = tab.rootRepo, !root.isEmpty else { return }
            acDelegate?.requestAttachTerminal(mainRoot: root, branch: branch, in: p)
        case .removeWorktree:
            acDelegate?.confirmRemoveWorktree(tab: tab, in: p)
        case .resolveConflicts:
            guard let dir = tab.cwd else { return }
            acDelegate?.requestResolveWorktree(dir: dir, tool: tool, in: p)
        case .createAutomation:
            showAutomationEditor(nil, prefill: AutomationPrefill(
                profileID: id, repoPath: tab.cwd ?? "~"))
        }
    }
    func dockerAttach(profileID id: Profile.ID, containerID: String, shell: String) {
        // The new shell becomes the active tmux window; surface it by dropping
        // the dashboard so the framebuffer is visible.
        clearDockerDashboard()
        clearKubeDashboard()
        clearRegistryDashboard()
        if selectedID != id { select(profileID: id) }
        if let p = pane(id) {
            acDelegate?.requestDockerAttach(containerID: containerID, shell: shell, in: p)
        }
    }

    func dockerLogs(profileID id: Profile.ID, containerID: String) {
        // `docker logs -f` opens a tmux tab — surface it by dropping the dashboard.
        clearDockerDashboard()
        clearKubeDashboard()
        clearRegistryDashboard()
        if selectedID != id { select(profileID: id) }
        if let p = pane(id) {
            acDelegate?.requestDockerLogs(containerID: containerID, in: p)
        }
    }

    // MARK: - SessionPaneHost

    var paneHostWindow: NSWindow? { self }

    func paneRequestsClose(_ pane: SessionPane) {
        // Last tab closed (or relaunch failure) → run the profile's close
        // pipeline for this VM, then drop the pane.
        acDelegate?.closeVMFromSidebar(pane.profile.id)
    }

    func paneDidUpdateProfile(_ pane: SessionPane) {
        if let entry = listModel.entries.first(where: { $0.id == pane.profile.id }) {
            entry.name = pane.profile.name
            entry.accentHex = pane.profile.color.hexInUI
        }
        // A live opacity change on the visible VM re-applies the window chrome.
        if pane.profile.id == selectedID { applyOpacityChrome(for: pane) }
    }

    // MARK: - Shortcut routing (selected pane)

    private func selectedPane() -> SessionPane? {
        guard let id = selectedID else { return hostedPanes.first }
        return pane(id) ?? hostedPanes.first
    }

    func handleACShortcut(_ event: NSEvent) -> Bool {
        let userMods: NSEvent.ModifierFlags = [.command, .shift, .option, .control]
        guard event.modifierFlags.intersection(userMods) == [.command] else { return false }
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if listModel.sessionsFirst, handleSessionShortcut(chars, isRepeat: event.isARepeat) { return true }
        guard let pane = selectedPane() else { return false }
        return pane.performACShortcut(chars, isRepeat: event.isARepeat)
    }

    /// Sessions-first chords: ⌘N a new session, ⌘1–9 the sidebar's sessions
    /// in order, ⌘W ends the session on stage (after asking). On a machine's
    /// terminal the classic tab chords apply again.
    private func handleSessionShortcut(_ chars: String, isRepeat: Bool) -> Bool {
        if chars == "n" {
            if !isRepeat { showNewSession() }
            return true
        }
        guard let delegate = acDelegate,
              selectedSessionID != nil || listModel.newSessionSelected
        else { return false }
        if let n = Int(chars), (1...9).contains(n) {
            let ordered = SessionHome.sidebarOrder(delegate.allSessionRecords,
                                                   rooms: delegate.agentRoomStore.rooms, in: listModel)
            if !isRepeat, ordered.indices.contains(n - 1) { selectSession(ordered[n - 1].id) }
            return true
        }
        if chars == "w" {
            if !isRepeat, let id = selectedSessionID { confirmEndSession(id) }
            return true   // never the tab underneath
        }
        return false
    }

    /// ⌥⌘↑/↓: the previous / next session in the sidebar's order.
    func stepSession(_ delta: Int) -> Bool {
        guard listModel.sessionsFirst, let delegate = acDelegate else { return false }
        let ordered = SessionHome.sidebarOrder(delegate.allSessionRecords,
                                               rooms: delegate.agentRoomStore.rooms, in: listModel)
        guard !ordered.isEmpty else { return false }
        let i = selectedSessionID.flatMap { id in ordered.firstIndex { $0.id == id } }
        let next = i.map { ($0 + delta + ordered.count) % ordered.count } ?? (delta > 0 ? 0 : ordered.count - 1)
        selectSession(ordered[next].id)
        return true
    }

    /// ⌘⏎: resume the paused or finished session on stage.
    func resumeOnStage() -> Bool {
        guard let id = selectedSessionID, let delegate = acDelegate,
              let s = delegate.sessionRecord(id) else { return false }
        let bucket = SessionHome.bucket(for: s, in: listModel)
        guard bucket == .asleep || bucket == .ended, !SessionHome.isGone(s, in: listModel) else { return false }
        delegate.agentSessionEngine.resume(id)
        sessionStageDidChange()
        return true
    }

    private func confirmEndSession(_ id: UUID) {
        guard let delegate = acDelegate, let s = delegate.sessionRecord(id),
              s.windowIndex != nil, !s.hasEnded else { return }
        let alert = NSAlert()
        alert.messageText = String(format: NSLocalizedString("End “%@”?", comment: "end session"), s.title)
        alert.informativeText = NSLocalizedString("The agent stops. The conversation stays in its folder and can be resumed later.", comment: "end session")
        alert.addButton(withTitle: NSLocalizedString("End Session", comment: "end session"))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        alert.beginSheetModal(for: self) { [weak self] resp in
            guard resp == .alertFirstButtonReturn, let self else { return }
            // Same path as the row menu's End: ends it and offers Undo.
            self.sessionStageActions.close(id)
        }
    }

    override func makeKeyAndOrderFront(_ sender: Any?) {
        super.makeKeyAndOrderFront(sender)
        installOpaqueTitlebarBacking()
    }

    override func sendEvent(_ event: NSEvent) {
        // ⌃⌘S — hide/show the sidebar (classic macOS chord).
        // ⌃⌘E — hide/show the file-explorer pane.
        // ⌃⌘B — hide/show the agentic browser pane.
        if event.type == .keyDown,
           event.modifierFlags.contains([.command, .control]),
           let chord = event.charactersIgnoringModifiers?.lowercased(),
           chord == "s" || chord == "e" || chord == "b" {
            switch chord {
            case "s": toggleSidebar(nil)
            case "e": toggleFilePane(nil)
            default:  toggleBrowserPane(nil)
            }
            return
        }
        if event.type == .keyDown, handleACShortcut(event) { return }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if handleACShortcut(event) { return true }
        return super.performKeyEquivalent(with: event)
    }
}

// MARK: - Sidebar SwiftUI

// Internal (not private) so the fat-client `RemoteHostWindow` can reuse the
// exact same sidebar to render a mirrored remote host 1:1.
struct SessionSidebar: View {
    @Bindable var model: SessionListModel
    /// Grid membership — drives the pinned Grid node and its children.
    let gridStore: GridLayoutStore
    let onSelectGrid: () -> Void
    let onRemoveGridCell: (String) -> Void
    let onFocusGridCell: (String) -> Void
    /// Drop of a `GridDragPayload` string onto the Grid node.
    let onDropGridPayload: (String) -> Bool
    /// The Grid node's own setting changed (auto-fill) — a fat client pushes
    /// the layout so the server keeps the flag.
    var onGridEdited: () -> Void = {}
    let onAddAllToGrid: (Profile.ID) -> Void
    let onSelect: (Profile.ID) -> Void
    let onSelectTab: (Profile.ID, Int) -> Void
    let onNewTab: (Profile.ID) -> Void
    let onCloseTab: (Profile.ID, Int) -> Void
    /// Right-click worktree actions on a tab (create / merge / remove / resolve).
    let onTabAction: (Profile.ID, Int, TabAction) -> Void
    /// Open the VM's Docker dashboard in the stage.
    let onSelectDocker: (Profile.ID) -> Void
    /// (profileID, containerID) — open the dashboard on this container's detail.
    let onOpenContainer: (Profile.ID, String) -> Void
    let onDetachVM: (Profile.ID) -> Void
    let onCloseVM: (Profile.ID) -> Void
    let onStart: (Profile.ID) -> Void
    let onShutdown: (Profile.ID) -> Void
    let onSuspend: (Profile.ID) -> Void
    let onRestart: (Profile.ID) -> Void
    let onEdit: (Profile.ID) -> Void
    let onDuplicate: ((Profile.ID) -> Void)?
    let onReset: ((Profile.ID) -> Void)?
    let onDelete: (Profile.ID) -> Void
    /// A workspace marked compromised: wipe it, or clear a false alarm.
    /// nil where the host has no route for it.
    var onCompromise: ((Profile.ID, CompromiseRemedy) -> Void)? = nil
    let onNewProfile: () -> Void
    /// Scheduled automations — the third sidebar group, after the
    /// workspace rows.
    var automationStore: ScheduledAutomationStore
    /// Repository-watch findings: the Automations header's open-findings pill.
    var findingStore: FindingStore? = nil
    private var openFindingCount: Int {
        findingStore?.findings.filter { $0.status == .new }.count ?? 0
    }
    let onNewAutomation: () -> Void
    /// Open the automation kanban board as the stage surface.
    let onShowAutomationBoard: () -> Void
    /// Coding-task board (host window only — nil hides the Tasks section).
    var taskStore: CodingTaskStore? = nil
    var onShowTaskBoard: () -> Void = {}
    /// The Tasks "+": the board with a blank task's editor open.
    var onNewTask: () -> Void = {}
    /// Agent sessions (host window only) — the sessions-first sidebar's list.
    var sessionStore: AgentSessionStore? = nil
    /// Rooms of sessions (host window only).
    var roomStore: AgentRoomStore? = nil
    /// The decisions inbox (host window only): its lists head the sidebar,
    /// and the chats fold away under them.
    var inbox: DecisionInboxModel? = nil
    var onShowInbox: (DecisionInboxModel.Tab) -> Void = { _ in }
    /// The Sessions section's fold while the inbox is home (folded at
    /// first: the inbox is the way in). Without the inbox the section
    /// keeps its own fold.
    @AppStorage("sidebar.chatsExpanded") private var sessionsUnfolded = false
    /// Sessions-first sidebar (host window only): the new-session screen + selection.
    var onNewSession: () -> Void = {}
    var onSelectSession: (UUID) -> Void = { _ in }
    /// The rows' context menu (archive, end, delete).
    var sessionActions = SessionStageActions()
    /// Sessions whose conversation mentions the search, with the words
    /// around it (this Mac's transcript copies; empty on a fat client).
    var contentSearch: (String) -> [UUID: String] = { _ in [:] }
    /// A session's last reply, for its row's tooltip.
    var lastReply: (UUID) -> String? = { _ in nil }
    /// Kubernetes clusters — their own category under Machines.
    var kubeStore: KubeClusterStore? = nil
    var onSelectKube: (UUID) -> Void = { _ in }
    var onNewKube: () -> Void = {}
    var onKubeAction: (UUID, KubeRowAction) -> Void = { _, _ in }
    /// Container registries — sibling category of the clusters.
    var onSelectRegistry: (UUID) -> Void = { _ in }
    var onNewRegistry: () -> Void = {}
    var onRegistryAction: (UUID, KubeRowAction) -> Void = { _, _ in }
    /// The messaging connector — the third kind of managed machine.
    var onSelectConnector: (UUID) -> Void = { _ in }
    var onConnectorAction: (UUID, KubeRowAction) -> Void = { _, _ in }
    /// A machine's "Rewind home…": the window puts up the sheet.
    var onRewindHome: (Profile.ID) -> Void = { _ in }
    /// Admit, remove (block) or unblock a native machine.
    var onFleet: (UUID, FleetAction) -> Void = { _, _ in }
    /// A native machine's own actions (nil: This Mac before it attached).
    var onMachine: (UUID?, NativeMachineAction) -> Void = { _, _ in }
    /// Under everything, always in sight (a cloud environment's hours).
    var footer: AnyView? = nil
    /// The search text lives on the model (the debug hooks set it too).
    private var sessionFilter: String {
        get { model.sidebarFilter }
        nonmutating set { model.sidebarFilter = newValue }
    }

    var body: some View {
        if model.sidebarCollapsed {
            CompactRail(model: model,
                        onSelectGrid: onSelectGrid,
                        onSelectTab: onSelectTab,
                        sessionStore: model.sessionsFirst ? sessionStore : nil,
                        onSelectSession: onSelectSession,
                        onNewSession: onNewSession,
                        onOpenSwitchboard: sessionActions.openSwitchboard)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .background(Color.acSidebar)
        } else {
            fullSidebar
        }
    }

    private var fullSidebar: some View {
        VStack(spacing: 0) {
            if let taskStore, let sessionStore, model.sessionsFirst {
                sessionsFirstContent(sessionStore, taskStore)
            } else {
                legacyContent
            }
            footer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        // Solid (opaque) so the window's transparency for translucent profiles
        // only shows through the framebuffer, never the sidebar.
        .background(Color.acSidebar)
    }

    /// The classic source list: boards, then Workspaces (Grid + every VM with
    /// its terminals).
    @ViewBuilder
    private var legacyContent: some View {
        ScrollView {
            // Eager VStack, not LazyVStack: the sidebar has a bounded row
            // count, and a lazy stack under-reports its content height when
            // off-screen rows aren't realized. On any re-render (in client
            // mode the shared TabsModels mutate ~every 0.75s poll) that
            // transient shrink makes NSScrollView clamp the offset back to
            // the top — the "rubber band to the top, can't scroll down" bug.
            // Eager layout keeps the full height stable so the offset holds.
            VStack(alignment: .leading, spacing: 3) {
                // Boards first — the surfaces that summarize everything —
                // then the Workspaces group (label, Grid, rows).
                AutomationsSection(
                    store: automationStore,
                    model: model,
                    openFindings: openFindingCount,
                    onNew: onNewAutomation,
                    onShowBoard: onShowAutomationBoard)
                if let taskStore {
                    CodingTasksSection(
                        store: taskStore,
                        model: model,
                        onShowBoard: onShowTaskBoard,
                        onNew: onNewTask,
                        sessionStore: sessionStore)
                }
                SidebarSectionHeader(title: NSLocalizedString("Workspaces", comment: "sidebar section"),
                                     count: model.profileRows.count,
                                     onTitle: {},
                                     onAdd: onNewProfile,
                                     addHelp: NSLocalizedString("New workspace", comment: ""))
                workspaceRows
                kubeSection
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
        }
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
            TextField(NSLocalizedString("Search sessions", comment: "sidebar"), text: $model.sidebarFilter)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
            if !sessionFilter.isEmpty {
                Button { sessionFilter = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 26)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.05)))
    }

    /// Sessions-first: the search field, the new-session button, the
    /// Coding Tasks and Automations rows, one Sessions list, and the machines
    /// folded away at the bottom.
    @ViewBuilder
    private func sessionsFirstContent(_ sessionStore: AgentSessionStore, _ taskStore: CodingTaskStore) -> some View {
        VStack(spacing: 8) {
            searchField
            Button(action: onNewSession) {
                HStack(spacing: 6) {
                    Image(systemName: "plus")
                        .font(.system(size: 12, weight: .bold))
                    Text(NSLocalizedString("New session", comment: "sidebar"))
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    // The shortcut goes first when the sidebar is narrow.
                    ViewThatFits {
                        Text("⌘N")
                            .font(.system(size: 11))
                            .opacity(0.7)
                        Color.clear.frame(width: 0)
                    }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .frame(height: 32)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.accentColor))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(NSLocalizedString("Start an agent (⌘N)", comment: "sidebar"))
        }
        .padding(.horizontal, 10)
        .padding(.top, 6)

        ScrollView {
            VStack(alignment: .leading, spacing: 3) {
                // The inbox's lists first, then the boards, then the
                // sessions (folded under their header while the inbox is
                // home: it unfolds in place).
                // Only where there are sessions to wait on (a rich client's
                // server too old for them has none).
                if let inbox, model.sessionsFirst {
                    InboxNavSection(inbox: inbox, list: model,
                                    onShow: onShowInbox)
                        .padding(.bottom, 6)
                }
                CodingTasksSection(
                    store: taskStore,
                    model: model,
                    onShowBoard: onShowTaskBoard,
                    onNew: onNewTask,
                    sessionStore: sessionStore)
                AutomationsSection(
                    store: automationStore,
                    model: model,
                    openFindings: openFindingCount,
                    onNew: onNewAutomation,
                    onShowBoard: onShowAutomationBoard)
                SessionSectionsView(store: sessionStore, model: model,
                                    filter: sessionFilter, onSelect: onSelectSession,
                                    actions: sessionActions,
                                    rooms: roomStore?.rooms ?? [],
                                    contentSearch: contentSearch,
                                    lastReply: lastReply,
                                    fold: inbox != nil && model.sessionsFirst ? $sessionsUnfolded : nil)
                machinesSection
                nativeSection
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
        }
    }

    /// "Native Machines" — plain Macs attached to this app (Bromure Agent
    /// Host), apart from the VMs: their agents run unsandboxed, and every
    /// row here (and every session on them) says so. Absent while none is.
    @ViewBuilder
    private var nativeSection: some View {
        let rows = model.profileRows.filter { model.machineIDs.contains($0.id) }
        let placeholder = model.thisMacPlaceholder
        if !rows.isEmpty || placeholder != nil || !model.pendingMachines.isEmpty || !model.blockedMachines.isEmpty {
            SidebarSectionHeader(title: NativeMachine.sectionTitle,
                                 narrowTitle: NativeMachine.sectionNarrowTitle,
                                 expanded: model.nativeExpanded,
                                 badges: [(rows.filter { $0.state == .running }.count, .orange)],
                                 count: rows.count,
                                 help: NSLocalizedString("This Mac and other Macs whose agents run natively — not sandboxed", comment: "sidebar"),
                                 onTitle: { withAnimation(.easeInOut(duration: 0.15)) { model.toggleNativeMachines() } })
            if model.nativeExpanded {
                if let placeholder {
                    ThisMacPlaceholderRow(status: placeholder, onAction: { onMachine(nil, $0) })
                }
                ForEach(rows) { row in
                    let thisMac = row.id == model.thisMacID
                    NativeMachineSection(row: row,
                                         entry: model.entries.first { $0.id == row.id },
                                         isThisMac: thisMac,
                                         needsAgents: thisMac && model.thisMacAgents?.isEmpty == true,
                                         onSelectTab: onSelectTab,
                                         onRemove: { onFleet(row.id, .block) },
                                         onAction: { onMachine(row.id, $0) })
                }
                ForEach(model.pendingMachines) { m in
                    FleetAdmissionRow(machine: m, blocked: false, onAction: { onFleet(m.id, $0) })
                }
                ForEach(model.blockedMachines) { m in
                    FleetAdmissionRow(machine: m, blocked: true, onAction: { onFleet(m.id, $0) })
                }
            }
        }
    }

    /// "Virtual Machines" — the workspaces (VMs) behind the tasks, folded
    /// away by default. Expanded, it's the classic source list: Grid, each VM
    /// with its terminals and Docker, and the control menus. The header's
    /// green badge is how many are up; "+" makes a new one (Option-click
    /// runs the credential wizard first).
    @ViewBuilder
    private var machinesSection: some View {
        let vms = model.profileRows.filter { !model.machineIDs.contains($0.id) }
        let running = vms.filter { $0.state == .running || $0.state == .booting }.count
        SidebarSectionHeader(title: NSLocalizedString("Virtual Machines", comment: "sidebar section"),
                             narrowTitle: NSLocalizedString("VMs", comment: "sidebar section, when narrow"),
                             expanded: model.machinesExpanded,
                             badges: [(running, .green)],
                             count: vms.count,
                             help: NSLocalizedString("The isolated machines your sessions run in", comment: "sidebar"),
                             onTitle: { withAnimation(.easeInOut(duration: 0.15)) { model.toggleMachines() } },
                             onAdd: onNewProfile,
                             addHelp: NSLocalizedString("New workspace", comment: ""))
        if model.machinesExpanded {
            workspaceRows
            kubeSection
        }
    }

    /// "Kubernetes" — the clusters, a sibling category of the workspaces
    /// under Machines (shared node VMs, one dashboard each).
    @ViewBuilder
    private var kubeSection: some View {
        // Only once there is something to list: an empty category is noise
        // (Workspaces › Infrastructure creates the first cluster or registry).
        if let kubeStore {
            if !kubeStore.clusters.isEmpty {
                KubeClustersSection(store: kubeStore, model: model,
                                    onSelect: onSelectKube, onNew: onNewKube, onAction: onKubeAction)
            }
            if !kubeStore.registries.isEmpty {
                KubeRegistriesSection(store: kubeStore, model: model,
                                      onSelect: onSelectRegistry, onNew: onNewRegistry, onAction: onRegistryAction)
            }
            if let c = kubeStore.connector {
                ConnectorSection(connector: c, status: kubeStore.status(c.id),
                                 onSelect: { onSelectConnector(c.id) },
                                 onAction: { onConnectorAction(c.id, $0) })
            }
        }
    }

    /// Grid + one section per workspace — shared by the classic sidebar and
    /// the tasks-first Machines disclosure.
    @ViewBuilder
    private var workspaceRows: some View {
        GridSection(
            store: gridStore,
            model: model,
            onSelect: onSelectGrid,
            onRemoveCell: onRemoveGridCell,
            onFocusCell: onFocusGridCell,
            onDropPayload: onDropGridPayload,
            onSetAutoFill: { on in gridStore.setAutoFill(on); onGridEdited() })
        ForEach(model.profileRows.filter { !model.machineIDs.contains($0.id) }) { row in
            VMSection(
                row: row,
                entry: model.entries.first { $0.id == row.id },
                isSelected: model.selectedID == row.id && !model.newSessionSelected
                    && model.selectedSessionID == nil,
                isDockerActive: model.dockerSelectedID == row.id,
                onSelect: onSelect,
                onSelectTab: onSelectTab,
                onNewTab: onNewTab,
                onCloseTab: onCloseTab,
                onTabAction: onTabAction,
                onSelectDocker: onSelectDocker,
                onOpenContainer: onOpenContainer,
                onDetachVM: onDetachVM,
                onCloseVM: onCloseVM,
                onStart: onStart,
                onShutdown: onShutdown,
                onSuspend: onSuspend,
                onRestart: onRestart,
                onEdit: onEdit,
                onDuplicate: onDuplicate,
                onReset: onReset,
                onDelete: onDelete,
                onCompromise: onCompromise,
                onAddAllToGrid: onAddAllToGrid,
                onRewindHome: onRewindHome,
                sessionStore: model.sessionsFirst ? sessionStore : nil)
        }
    }
}

/// Collapsed sidebar: a flat icon rail — the Grid button, then one icon per
/// terminal (status dot riding it), workspaces separated by thin dividers.
/// No nesting, no names; tooltips carry the full context. Expand by dragging
/// the divider past the width threshold, or ⌃⌘S.
private struct CompactRail: View {
    @Bindable var model: SessionListModel
    let onSelectGrid: () -> Void
    let onSelectTab: (Profile.ID, Int) -> Void
    /// Sessions-first: the sessions come first on the rail — one avatar
    /// each, the way the full sidebar leads with them — over the machines'
    /// terminals.
    var sessionStore: AgentSessionStore? = nil
    var onSelectSession: (UUID) -> Void = { _ in }
    var onNewSession: () -> Void = {}
    var onOpenSwitchboard: () -> Void = {}

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 5) {
                if let sessionStore {
                    Button(action: onNewSession) {
                        Image(systemName: "plus")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(model.newSessionSelected ? Color.accentColor : .secondary)
                            .frame(width: 30, height: 26)
                            .background(RoundedRectangle(cornerRadius: 6)
                                .fill(model.newSessionSelected ? Color.accentColor.opacity(0.16) : .clear))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(NSLocalizedString("New session (⌘N)", comment: "rail"))
                    // The Switchboard, first — as the full sidebar pins it.
                    if SwitchboardGate.isVisible(sessionStore.sessions, in: model) {
                        RailSwitchboardButton(
                            dot: SwitchboardGate.switchboard(in: sessionStore.sessions)
                                .flatMap { SessionHome.dot(for: $0, in: model) },
                            summary: SwitchboardGate.summary(sessionStore.sessions, in: model),
                            isActive: SwitchboardGate.switchboard(in: sessionStore.sessions)
                                .map { model.selectedSessionID == $0.id
                                        && !model.gridSelected && !model.newSessionSelected } ?? false,
                            onSelect: onOpenSwitchboard)
                    }
                    ForEach(SessionHome.orderedAll(sessionStore.sessions, in: model)) { s in
                        RailSessionButton(
                            session: s,
                            bucket: SessionHome.shownBucket(for: s, in: model),
                            statusLine: SessionHome.statusLine(for: s, in: model),
                            accentHex: model.profileRows.first { $0.id == s.profileID }?.accentHex ?? "#888888",
                            isActive: model.selectedSessionID == s.id
                                && !model.gridSelected && !model.newSessionSelected,
                            unread: SessionHome.showsUnread(s, in: model),
                            onSelect: { onSelectSession(s.id) })
                    }
                    Divider().padding(.horizontal, 10)
                }
                Button(action: onSelectGrid) {
                    Image(systemName: "square.grid.2x2")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(model.gridSelected ? Color.accentColor : .secondary)
                        .frame(width: 30, height: 26)
                        .background(RoundedRectangle(cornerRadius: 6)
                            .fill(model.gridSelected ? Color.accentColor.opacity(0.16) : .clear))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Grid")

                ForEach(model.entries) { entry in
                    let accentHex = model.profileRows.first { $0.id == entry.id }?
                        .accentHex ?? entry.accentHex
                    // Prefer the freshly-rebuilt profileRows name (tracks renames),
                    // but fall back to the entry's own name so the tooltip is never
                    // blank — the VMEntry always carries it, in both modes.
                    let workspaceName = model.profileRows.first { $0.id == entry.id }?
                        .name ?? entry.name
                    Divider().padding(.horizontal, 10)
                    ForEach(Array(entry.model.tabs.enumerated()), id: \.element.id) { idx, tab in
                        if tab.containerID == nil {
                            RailTabButton(
                                tab: tab,
                                accentHex: accentHex,
                                workspaceName: workspaceName,
                                isActive: tab.id == entry.model.activeTab?.id
                                    && model.selectedID == entry.id
                                    && !model.gridSelected,
                                onSelect: { onSelectTab(entry.id, idx) })
                        }
                    }
                }
            }
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
        }
    }
}

/// The Switchboard on the rail: its glyph with its conversation's dot; the
/// summary as the tooltip.
private struct RailSwitchboardButton: View {
    let dot: AgentStatus?
    let summary: String
    let isActive: Bool
    let onSelect: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: onSelect) {
            ZStack(alignment: .bottomTrailing) {
                Image(systemName: "wand.and.rays")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(Color.accentColor.opacity(0.14)))
                if let dot { AgentStatusDot(status: dot).offset(x: 2, y: 2) }
            }
            .frame(width: 30, height: 26)
            .background(RoundedRectangle(cornerRadius: 6)
                .fill(isActive ? Color.accentColor.opacity(0.16)
                               : (hovering ? Color.primary.opacity(0.05) : .clear)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(NSLocalizedString("Switchboard", comment: "switchboard row")
              + (summary.isEmpty ? "" : " — " + summary))
    }
}

/// One session on the rail: its agent's avatar with the dot its bucket
/// earns (red needs you, orange working, green ready), the machine's
/// accent behind the one on stage; the title and status as the tooltip.
private struct RailSessionButton: View {
    let session: AgentSession
    let bucket: SessionBucket
    let statusLine: String
    let accentHex: String
    let isActive: Bool
    var unread = false
    let onSelect: () -> Void
    @State private var hovering = false

    private var dot: AgentStatus? {
        switch bucket {
        case .needsYou: return .needsInput
        case .working:  return .working
        case .idle:     return .done
        case .asleep, .ended: return nil
        }
    }

    var body: some View {
        Button(action: onSelect) {
            AgentAvatar(tool: session.tool, size: 22, status: dot)
                .opacity(bucket == .ended || bucket == .asleep ? 0.55 : 1)
                .overlay(alignment: .topTrailing) {
                    if unread { UnreadMark(size: 7).offset(x: 3, y: -2) }
                }
                .frame(width: 30, height: 26)
                .background(RoundedRectangle(cornerRadius: 6)
                    .fill(isActive ? Color(hex: accentHex).opacity(0.16)
                                   : (hovering ? Color.primary.opacity(0.05) : .clear)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("\(session.title) — \(statusLine)")
    }
}

/// One rail icon: the terminal's agent glyph (or a shell prompt) with its
/// status dot; active tab gets the workspace-accent backing.
private struct RailTabButton: View {
    let tab: TabsModel.Tab
    let accentHex: String
    let workspaceName: String
    let isActive: Bool
    let onSelect: () -> Void
    @State private var hovering = false

    private var agentKind: String? { BromureIcons.agentKind(forLabel: tab.shownLabel) }
    private var iconName: String {
        switch agentKind {
        case "claude", "codex", "grok", "kimi", "omp", "hermes", "muse": return agentKind ?? "robot"
        default: return "robot"
        }
    }

    var body: some View {
        Button(action: onSelect) {
            Group {
                if agentKind != nil {
                    SVGIcon(name: iconName, fallbackSymbol: "sparkles", size: 13)
                        .foregroundStyle(isActive ? Color(hex: accentHex) : .secondary)
                } else {
                    Image(systemName: "terminal")
                        .font(.system(size: 11))
                        .foregroundStyle(isActive ? Color(hex: accentHex) : .secondary)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                AgentStatusDot(status: tab.agentStatus).offset(x: 2, y: 1)
            }
            .frame(width: 30, height: 26)
            .background(RoundedRectangle(cornerRadius: 6)
                .fill(isActive ? Color(hex: accentHex).opacity(0.16)
                               : (hovering ? Color.primary.opacity(0.05) : .clear)))
            // Make the whole cell hoverable so the tooltip fires anywhere on the
            // icon, not just on the (small, often transparent-backed) glyph.
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(tab.shownLabel.isEmpty ? workspaceName : "\(workspaceName) — \(tab.shownLabel)")
    }
}

/// Pinned "Grid" node atop the source list: drop target for terminal drags,
/// expandable to show its members, click to make the grid the stage surface.
private struct GridSection: View {
    let store: GridLayoutStore
    @Bindable var model: SessionListModel
    let onSelect: () -> Void
    let onRemoveCell: (String) -> Void
    let onFocusCell: (String) -> Void
    let onDropPayload: (String) -> Bool
    /// "Add new terminals automatically" — the grid's auto-fill switch.
    let onSetAutoFill: (Bool) -> Void

    @AppStorage("sidebar.gridExpanded") private var expanded = true
    @State private var dropTargeted = false
    @State private var hovering = false

    private func agentStatus(for cell: GridCell) -> AgentStatus? {
        model.entries.first { $0.id == cell.profileID }?
            .model.tabs.first { $0.index == cell.windowIndex }?.agentStatus
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 8) {
                Image(systemName: "square.grid.2x2")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(model.gridSelected ? Color.accentColor : .secondary)
                    .frame(width: 22)
                Text("Grid")
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(1)
                if !store.cells.isEmpty {
                    Text("\(store.cells.count)")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.primary.opacity(0.08)))
                }
                Spacer()
                if !store.cells.isEmpty {
                    Button {
                        withAnimation(.easeOut(duration: 0.15)) { expanded.toggle() }
                    } label: {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(model.gridSelected ? Color.accentColor.opacity(0.16)
                          : dropTargeted ? Color.accentColor.opacity(0.22)
                          : (hovering ? Color.primary.opacity(0.04) : .clear)))
            .overlay {
                if dropTargeted {
                    RoundedRectangle(cornerRadius: 7)
                        .strokeBorder(Color.accentColor, lineWidth: 1.5)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: onSelect)
            .onHover { hovering = $0 }
            .dropDestination(for: String.self) { items, _ in
                var accepted = false
                for item in items where onDropPayload(item) { accepted = true }
                return accepted
            } isTargeted: { dropTargeted = $0 }
            .help(store.cells.isEmpty
                  ? "Drag terminals here to watch them side by side"
                  : "Show the terminal grid")
            .contextMenu {
                // Every new terminal joins the grid until the user rearranges
                // it by hand; this is the way back (and the way out).
                Toggle(NSLocalizedString("Add new terminals automatically", comment: "grid menu"),
                       isOn: Binding(get: { store.autoFill }, set: { onSetAutoFill($0) }))
            }

            if expanded, !store.cells.isEmpty {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(store.cells) { cell in
                        let workspace = model.profileRows.first { $0.id == cell.profileID }
                        HStack(spacing: 6) {
                            if let status = agentStatus(for: cell) {
                                AgentStatusDot(status: status)
                            } else {
                                Circle().fill(Color.secondary.opacity(0.35))
                                    .frame(width: 6, height: 6)
                            }
                            // Just the process name, tinted with the
                            // workspace's accent — the workspace is already
                            // conveyed by the dot color + grouping.
                            Text(cell.label)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(Color(hex: workspace?.accentHex ?? "#888888"))
                                .lineLimit(1)
                                .help(workspace.map { "\($0.name) — \(cell.label)" } ?? cell.label)
                            Spacer(minLength: 0)
                        }
                        .padding(.leading, 30)
                        .padding(.trailing, 8)
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                        .onTapGesture { onFocusCell(cell.id) }
                        .contextMenu {
                            Button("Remove from Grid") { onRemoveCell(cell.id) }
                        }
                    }
                }
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(Color.primary.opacity(0.10))
                        .frame(width: 1)
                        .padding(.leading, 17)
                        .padding(.vertical, 4)
                }
            }
        }
        .padding(.bottom, 5)
    }
}

/// "+" affordance at the bottom of the source list — creates a new profile.
/// "Kubernetes" — one row per cluster (state dot, name, nodes/pods line)
/// plus "+" to create one. Selecting a row puts its dashboard on stage.
private struct KubeClustersSection: View {
    let store: KubeClusterStore
    @Bindable var model: SessionListModel
    let onSelect: (UUID) -> Void
    let onNew: () -> Void
    let onAction: (UUID, KubeRowAction) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            SidebarSectionHeader(title: NSLocalizedString("Kubernetes", comment: "sidebar section"),
                                 count: store.clusters.count,
                                 onTitle: {},
                                 onAdd: onNew,
                                 addHelp: NSLocalizedString("New Kubernetes cluster", comment: "sidebar"))
            ForEach(store.clusters) { c in
                KubeClusterRow(cluster: c, status: store.status(c.id),
                               isSelected: model.kubeSelectedID == c.id,
                               onSelect: { onSelect(c.id) },
                               onAction: { onAction(c.id, $0) })
            }
        }
    }
}

/// "Registries" — the private container registries, one row each.
private struct KubeRegistriesSection: View {
    let store: KubeClusterStore
    @Bindable var model: SessionListModel
    let onSelect: (UUID) -> Void
    let onNew: () -> Void
    let onAction: (UUID, KubeRowAction) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            SidebarSectionHeader(title: NSLocalizedString("Registries", comment: "sidebar section"),
                                 count: store.registries.count,
                                 onTitle: {},
                                 onAdd: onNew,
                                 addHelp: NSLocalizedString("New container registry", comment: "sidebar"))
            ForEach(store.registries) { r in
                let st = store.status(r.id)
                KubeMachineRow(name: r.name, status: st, icon: "shippingbox.and.arrow.backward",
                               tint: KubeRegistryDashboardView.registryTint,
                               subline: registrySubline(r, st),
                               isSelected: model.registrySelectedID == r.id,
                               onSelect: { onSelect(r.id) }, onAction: { onAction(r.id, $0) })
            }
        }
    }

    private func registrySubline(_ r: KubeRegistry, _ st: KubeClusterStatus) -> String {
        switch st.phase {
        case .running:
            var parts: [String] = []
            if let a = st.address { parts.append(a) }
            if let info = st.registry { parts.append(String(format: NSLocalizedString("%d image(s)", comment: "registry row"), info.imageCount)) }
            return parts.joined(separator: " · ")
        case .creating, .starting:
            return st.step ?? st.phase.displayName
        default:
            return st.phase.displayName
        }
    }
}

/// "Messaging" — the messaging connector (Signal, WhatsApp, Slack), on or off like any
/// managed machine, with which phone channels it carries.
private struct ConnectorSection: View {
    let connector: MessagingConnector
    let status: KubeClusterStatus
    let onSelect: () -> Void
    let onAction: (KubeRowAction) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            SidebarSectionHeader(title: NSLocalizedString("Messaging", comment: "sidebar section"),
                                 count: 1, onTitle: {})
            KubeMachineRow(name: connector.name, status: status, icon: "message.fill",
                           tint: .green, subline: subline,
                           isSelected: false, onSelect: onSelect, onAction: onAction)
        }
    }

    private var subline: String {
        switch status.phase {
        case .running:
            let on = connector.channels.map(\.kind.displayName)
            return on.isEmpty ? NSLocalizedString("No phone connected", comment: "connector row")
                              : on.joined(separator: " · ")
        case .creating, .starting:
            return status.step ?? status.phase.displayName
        default:
            return status.phase.displayName
        }
    }
}

/// One managed-machine row (cluster or registry): icon with a state dot,
/// name, a one-line status, and the ⋯ / right-click verbs.
private struct KubeMachineRow: View {
    let name: String
    let status: KubeClusterStatus
    let icon: String
    let tint: Color
    let subline: String
    let isSelected: Bool
    let onSelect: () -> Void
    let onAction: (KubeRowAction) -> Void
    @State private var hovering = false

    private var dotColor: Color {
        switch status.phase {
        case .running: return .green
        case .error: return .red
        case .stopped: return Color.secondary.opacity(0.4)
        default: return .orange
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            ZStack(alignment: .bottomTrailing) {
                Image(systemName: icon)
                    .font(.system(size: 13))
                    .foregroundStyle(isSelected ? tint : .secondary)
                    .frame(width: 18, height: 16)
                Circle().fill(dotColor).frame(width: 6, height: 6).offset(x: 2, y: 1)
            }
            VStack(alignment: .leading, spacing: 0) {
                Text(name)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .foregroundStyle(isSelected ? .primary : .secondary)
                Text(subline)
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            if status.phase.isBusy { ProgressView().controlSize(.mini) }
            Menu {
                verbs
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: 18)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(isSelected ? tint.opacity(0.16) : (hovering ? Color.primary.opacity(0.04) : .clear)))
        .overlay(alignment: .leading) {
            if isSelected {
                RoundedRectangle(cornerRadius: 2).fill(tint).frame(width: 3, height: 18).offset(x: -5)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .onHover { hovering = $0 }
        .contextMenu { verbs }
    }

    @ViewBuilder private var verbs: some View {
        if status.phase == .running {
            Button(NSLocalizedString("Restart", comment: "")) { onAction(.restart) }
            Button(NSLocalizedString("Stop", comment: "")) { onAction(.stop) }
        } else if !status.phase.isBusy {
            Button(NSLocalizedString("Start", comment: "")) { onAction(.start) }
        }
        Button(NSLocalizedString("Workspace access…", comment: "")) { onAction(.access) }
        Divider()
        Button(NSLocalizedString("Delete…", comment: ""), role: .destructive) { onAction(.delete) }
            .disabled(status.phase.isBusy)
    }
}

private struct KubeClusterRow: View {
    let cluster: KubeCluster
    let status: KubeClusterStatus
    let isSelected: Bool
    let onSelect: () -> Void
    let onAction: (KubeRowAction) -> Void
    @State private var hovering = false

    private var dotColor: Color {
        switch status.phase {
        case .running: return .green
        case .error: return .red
        case .stopped: return Color.secondary.opacity(0.4)
        default: return .orange
        }
    }

    private var subline: String {
        switch status.phase {
        case .running:
            var parts: [String] = []
            if let p = status.probe {
                parts.append(String(format: NSLocalizedString("%d/%d nodes", comment: "k8s row"), p.readyNodes, max(p.nodes.count, cluster.spec.nodeCount)))
                parts.append(String(format: NSLocalizedString("%d pods", comment: "k8s row"), p.podSummary.running))
            } else {
                parts.append(String(format: NSLocalizedString("%d node(s)", comment: "k8s"), cluster.spec.nodeCount))
            }
            return parts.joined(separator: " · ")
        case .creating, .starting:
            return status.step ?? status.phase.displayName
        default:
            return status.phase.displayName
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            ZStack(alignment: .bottomTrailing) {
                Image(systemName: "helm")
                    .font(.system(size: 13))
                    .foregroundStyle(isSelected ? KubeDashboardView.kubeBlue : .secondary)
                    .frame(width: 18, height: 16)
                Circle().fill(dotColor).frame(width: 6, height: 6).offset(x: 2, y: 1)
            }
            VStack(alignment: .leading, spacing: 0) {
                Text(cluster.name)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .foregroundStyle(isSelected ? .primary : .secondary)
                Text(subline)
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            if status.phase.isBusy {
                ProgressView().controlSize(.mini)
            }
            Menu {
                if status.phase == .running {
                    Button(NSLocalizedString("Restart", comment: "")) { onAction(.restart) }
                    Button(NSLocalizedString("Stop", comment: "")) { onAction(.stop) }
                } else if !status.phase.isBusy {
                    Button(NSLocalizedString("Start", comment: "")) { onAction(.start) }
                }
                Button(NSLocalizedString("Workspace access…", comment: "")) { onAction(.access) }
                Divider()
                Button(NSLocalizedString("Delete cluster…", comment: ""), role: .destructive) { onAction(.delete) }
                    .disabled(status.phase.isBusy)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: 18)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(isSelected ? KubeDashboardView.kubeBlue.opacity(0.16)
                                 : (hovering ? Color.primary.opacity(0.04) : .clear)))
        .overlay(alignment: .leading) {
            if isSelected {
                RoundedRectangle(cornerRadius: 2)
                    .fill(KubeDashboardView.kubeBlue)
                    .frame(width: 3, height: 18)
                    .offset(x: -5)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .onHover { hovering = $0 }
        .contextMenu {
            if status.phase == .running {
                Button(NSLocalizedString("Restart", comment: "")) { onAction(.restart) }
                Button(NSLocalizedString("Stop", comment: "")) { onAction(.stop) }
            } else if !status.phase.isBusy {
                Button(NSLocalizedString("Start", comment: "")) { onAction(.start) }
            }
            Button(NSLocalizedString("Workspace access…", comment: "")) { onAction(.access) }
            Divider()
            Button(NSLocalizedString("Delete cluster…", comment: ""), role: .destructive) { onAction(.delete) }
        }
    }
}

/// One profile row — its run state, controls, and (when running) nested tabs.
private struct VMSection: View {
    let row: SessionListModel.ProfileRow
    /// Live tab model when the VM is running AND attached; nil otherwise.
    var entry: SessionListModel.VMEntry?
    let isSelected: Bool
    /// True when this VM's Docker dashboard is the active stage surface.
    let isDockerActive: Bool
    let onSelect: (Profile.ID) -> Void
    let onSelectTab: (Profile.ID, Int) -> Void
    let onNewTab: (Profile.ID) -> Void
    let onCloseTab: (Profile.ID, Int) -> Void
    let onTabAction: (Profile.ID, Int, TabAction) -> Void
    let onSelectDocker: (Profile.ID) -> Void
    let onOpenContainer: (Profile.ID, String) -> Void
    let onDetachVM: (Profile.ID) -> Void
    let onCloseVM: (Profile.ID) -> Void
    let onStart: (Profile.ID) -> Void
    let onShutdown: (Profile.ID) -> Void
    let onSuspend: (Profile.ID) -> Void
    let onRestart: (Profile.ID) -> Void
    let onEdit: (Profile.ID) -> Void
    let onDuplicate: ((Profile.ID) -> Void)?
    let onReset: ((Profile.ID) -> Void)?
    let onDelete: (Profile.ID) -> Void
    var onCompromise: ((Profile.ID, CompromiseRemedy) -> Void)? = nil
    let onAddAllToGrid: (Profile.ID) -> Void
    let onRewindHome: (Profile.ID) -> Void
    /// Sessions-first: a tab whose session the user renamed shows that name.
    var sessionStore: AgentSessionStore? = nil

    @State private var hovering = false

    private var isLive: Bool { row.state == .running || row.state == .booting }

    /// The tab's label: the tmux one, unless the session on it was named by
    /// hand — its `@display` can't follow (it's what binds the session to
    /// the tab), so the rename would otherwise never reach the sidebar.
    private func label(of tab: TabsModel.Tab) -> String {
        // The session's title (the agent names it, or the user did) over
        // the tab's, which is the first prompt it opened with.
        if let s = sessionStore?.session(profileID: row.id, windowIndex: tab.index),
           let title = AgentSession.liveTitle(s) {
            return title
        }
        return tab.shownLabel
    }

    private var stateLabel: String? {
        switch row.state {
        case .off:       return "Off"
        case .booting:   return "Starting…"
        case .suspended: return "Suspended"
        case .running:   return nil
        }
    }

    private func controlMenu(items: Bool = false) -> ControlMenu {
        ControlMenu(row: row,
                    onStart: onStart, onShutdown: onShutdown, onSuspend: onSuspend, onRestart: onRestart,
                    onEdit: onEdit, onDuplicate: onDuplicate,
                    onReset: onReset, onDelete: onDelete, onCompromise: onCompromise,
                    onAddAllToGrid: onAddAllToGrid, onRewindHome: onRewindHome,
                    itemsOnly: items)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            // Profile header
            HStack(spacing: 8) {
                VMIcon(accentHex: row.accentHex, state: row.state)
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 5) {
                        Text(row.name)
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(1)
                            .foregroundStyle(isSelected ? .primary : .secondary)
                            .help(row.notesExcerpt)   // its notes' opening; none: no tooltip
                        if row.compromised {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 9))
                                .foregroundStyle(.red)
                                .help(CompromiseRemedy.badgeHelp)
                        }
                    }
                    if let stateLabel {
                        Text(stateLabel)
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                    }
                }
                Spacer(minLength: 4)
                if isLive && hovering {
                    IconButton(system: "rectangle.portrait.and.arrow.right", help: "Pop out to its own window") {
                        onDetachVM(row.id)
                    }
                    IconButton(system: "xmark", help: "Close this VM") {
                        onCloseVM(row.id)
                    }
                }
                if isLive {
                    IconButton(system: "plus", help: "New tab (⌘T)") { onNewTab(row.id) }
                }
                controlMenu()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(isSelected ? Color(hex: row.accentHex).opacity(0.16)
                                     : (hovering ? Color.primary.opacity(0.04) : .clear)))
            .overlay(alignment: .leading) {
                if isSelected {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Color(hex: row.accentHex))
                        .frame(width: 3, height: 18)
                        .offset(x: -5)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { onSelect(row.id) }
            // Right-click: the same verbs as the "…" menu.
            .contextMenu { controlMenu(items: true) }

            // Nested rows for a running, attached VM: top-level tabs (attach
            // tabs are nested under their container instead), then the always-on
            // Docker node.
            if let entry {
                // Tree order (each worktree under its parent), not roster
                // order; `item.idx` stays the model position the select/
                // close/action APIs expect, `pos` is the visible row number
                // driving the ⌘-digit chord (matched in performACShortcut).
                let orderedTabs = worktreeDisplayOrdered(entry.model.tabs)
                    .filter { $0.tab.containerID == nil }
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(Array(orderedTabs.enumerated()), id: \.element.id) { pos, item in
                        let idx = item.idx
                        let tab = item.tab
                        TabRow(
                            label: label(of: tab),
                            // Derive the icon from the shown label: a worktree
                            // tab's display ("Refactor website (claude)")
                            // names its tool, so agentKind's contains-match
                            // picks the agent even when the live foreground
                            // program is momentarily bash/node. For ordinary
                            // tabs shownLabel == label, so this is a no-op.
                            agentKind: BromureIcons.agentKind(forLabel: tab.shownLabel),
                            agentStatus: tab.agentStatus,
                            isActive: tab.id == entry.model.activeTab?.id && isSelected,
                            accentHex: row.accentHex,
                            chord: (isSelected && pos < 9) ? pos + 1 : nil,
                            isWorktree: tab.isWorktree,
                            worktreeDepth: worktreeDepth(of: tab, in: entry.model.tabs),
                            canCreateWorktree: tab.isGitRepo,
                            isMergeTab: (tab.display?.hasPrefix("Merge → ") ?? false),
                            onSelect: { onSelectTab(row.id, idx) },
                            onClose: { onCloseTab(row.id, idx) },
                            onAction: { action in onTabAction(row.id, idx, action) })
                        // Draggable onto the sidebar's Grid node.
                        .draggable(GridDragPayload.encode(
                            profileID: row.id, windowIndex: tab.index,
                            label: tab.shownLabel))
                    }
                    // The Docker node only once something runs in it — a
                    // "Docker 0" line under every idle workspace is noise (the
                    // session's Containers button still opens the dashboard).
                    if entry.model.dockerContainers.contains(where: \.isRunning) {
                        DockerSection(
                            profileID: row.id,
                            model: entry.model,
                            accentHex: row.accentHex,
                            isSelected: isSelected,
                            isDockerActive: isDockerActive,
                            onOpen: { onSelectDocker(row.id) },
                            onOpenContainer: { cid in onOpenContainer(row.id, cid) },
                            onSelectTab: { idx in onSelectTab(row.id, idx) },
                            onCloseTab: { idx in onCloseTab(row.id, idx) })
                    }
                }
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(Color.primary.opacity(0.10))
                        .frame(width: 1)
                        .padding(.leading, 17)
                        .padding(.vertical, 4)
                }
            }
        }
        .padding(.bottom, 5)
        .onHover { hovering = $0 }
    }
}

/// State-aware "⋯" control menu for a profile row: start/stop/restart plus
/// edit / duplicate / reset / delete.
typealias CompromiseRemedy = SessionDisk.CompromiseRemedy

extension SessionDisk.CompromiseRemedy {
    /// The red triangle by a workspace's name.
    static var badgeHelp: String {
        NSLocalizedString(
            "Marked compromised: Bromure caught this workspace sending a credential somewhere it shouldn't (the request was blocked). Starting it asks to wipe its disk and home first. Right-click to wipe it now, or to clear the mark if it was a false alarm.",
            comment: "compromised workspace badge")
    }
}

private struct ControlMenu: View {
    let row: SessionListModel.ProfileRow
    let onStart: (Profile.ID) -> Void
    let onShutdown: (Profile.ID) -> Void
    let onSuspend: (Profile.ID) -> Void
    let onRestart: (Profile.ID) -> Void
    let onEdit: (Profile.ID) -> Void
    let onDuplicate: ((Profile.ID) -> Void)?
    let onReset: ((Profile.ID) -> Void)?
    let onDelete: (Profile.ID) -> Void
    var onCompromise: ((Profile.ID, CompromiseRemedy) -> Void)? = nil
    let onAddAllToGrid: (Profile.ID) -> Void
    let onRewindHome: (Profile.ID) -> Void

    /// The items alone (a right-click menu), not the "…" button.
    var itemsOnly = false

    var body: some View {
        if itemsOnly {
            items
        } else {
            Menu { items } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 20)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
    }

    @ViewBuilder private var items: some View {
            // A running or booting VM has the disk open: shut it down first
            // (the host refuses too).
            let inUse = row.state == .running || row.state == .booting
            if row.compromised, let onCompromise {
                Button(NSLocalizedString("Wipe and Restore…", comment: "compromised workspace")) {
                    onCompromise(row.id, .wipe)
                }.disabled(inUse)
                Button(NSLocalizedString("Clear Compromised Mark…", comment: "compromised workspace")) {
                    onCompromise(row.id, .clear)
                }
                Divider()
            }
            switch row.state {
            case .off:
                Button("Start") { onStart(row.id) }
            case .suspended:
                Button("Resume") { onStart(row.id) }
            case .running, .booting:
                Button("Shutdown") { onShutdown(row.id) }
                Button("Suspend") { onSuspend(row.id) }
                Button("Reboot") { onRestart(row.id) }
            }
            if row.state == .running {
                Divider()
                Button("Add Worktrees to Grid") { onAddAllToGrid(row.id) }
            }
            Divider()
            Button("Edit…") { onEdit(row.id) }
            // nil on a fat client: the server has no route for it.
            if let onDuplicate { Button("Duplicate") { onDuplicate(row.id) } }
            Button(NSLocalizedString("Rewind home…", comment: "machine menu")) { onRewindHome(row.id) }
            Divider()
            if let onReset { Button("Reset disk", role: .destructive) { onReset(row.id) }.disabled(inUse) }
            Button("Delete workspace", role: .destructive) { onDelete(row.id) }.disabled(inUse)
    }
}

/// The profile's tile with a run-state badge.
/// One native machine in the sidebar: a Mac, not a VM — its own icon with
/// the unsandboxed badge, "Not sandboxed" under its name, and its agents'
/// tabs. None of a VM's controls (no power, no settings): the machine is
/// its user's, and Bromure only reaches its agents.
private struct NativeMachineSection: View {
    let row: SessionListModel.ProfileRow
    var entry: SessionListModel.VMEntry?
    /// The Mac this app runs on (LocalMachine.swift): a desktop, not a
    /// laptop glyph, and it is turned off rather than removed.
    var isThisMac = false
    /// No agent installed yet: the row says how to get one.
    var needsAgents = false
    let onSelectTab: (Profile.ID, Int) -> Void
    var onRemove: () -> Void = {}
    var onAction: (NativeMachineAction) -> Void = { _ in }
    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 8) {
                NativeMachineIcon(symbol: isThisMac ? "desktopcomputer" : "laptopcomputer", dimmed: row.state == .off)
                VStack(alignment: .leading, spacing: 0) {
                    Text(row.name)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                        .foregroundStyle(.secondary)
                    Text(row.state == .off ? NSLocalizedString("Not connected", comment: "native machine")
                                           : NativeMachine.notSandboxed)
                        .font(.system(size: 10))
                        .foregroundStyle(row.state == .off ? AnyShapeStyle(.tertiary) : AnyShapeStyle(NativeMachine.tint))
                }
                Spacer(minLength: 4)
                if hovering, row.state != .off {
                    Button { onAction(.newSession) } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 18, height: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help(String(format: NSLocalizedString("New session on %@", comment: "native machine"), row.name))
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 7)
                .fill(hovering ? Color.primary.opacity(0.04) : .clear))
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .help(NativeMachine.help(row.name))
            .contextMenu {
                Button { onAction(.newSession) } label: {
                    Label(NSLocalizedString("New Session…", comment: "native machine"), systemImage: "plus.bubble")
                }
                .disabled(row.state == .off)
                Button { onAction(.manageAgents) } label: {
                    Label(NSLocalizedString("Manage Agents…", comment: "native machine"), systemImage: "square.and.arrow.down.on.square")
                }
                .disabled(row.state == .off)
                Divider()
                if isThisMac {
                    Button { onAction(.turnOff) } label: {
                        Label(NSLocalizedString("Stop Using This Mac…", comment: "native machine"), systemImage: "minus.circle")
                    }
                } else {
                    Button(role: .destructive, action: onRemove) {
                        Label(NSLocalizedString("Remove from Fleet…", comment: "native machine"), systemImage: "xmark.shield")
                    }
                }
            }

            if needsAgents, row.state != .off {
                Button { onAction(.manageAgents) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.down.circle.fill")
                        Text(NSLocalizedString("Install a coding agent…", comment: "native machine"))
                    }
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(NativeMachine.tint)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.leading, 30)
            }

            if let entry {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(Array(entry.model.tabs.enumerated()), id: \.element.id) { idx, tab in
                        TabRow(
                            label: tab.shownLabel,
                            agentKind: BromureIcons.agentKind(forLabel: tab.shownLabel),
                            agentStatus: tab.agentStatus,
                            isActive: false,
                            accentHex: "#F59E0B",
                            chord: nil,
                            onSelect: { onSelectTab(row.id, idx) },
                            onClose: {})
                    }
                }
                .padding(.leading, 14)
            }
        }
    }
}

/// What a native machine's row can ask for.
enum NativeMachineAction {
    case newSession
    case manageAgents
    /// This Mac only: stop hosting agents here (Settings › This Mac).
    case turnOff
    /// This Mac only: turn it back on, or try again after a failure.
    case turnOn
}

/// A native machine's tile: its glyph on a dashed orange plate, with the
/// unsandboxed badge.
private struct NativeMachineIcon: View {
    let symbol: String
    var dimmed = false

    var body: some View {
        RoundedRectangle(cornerRadius: 6)
            .fill(NativeMachine.tint.opacity(dimmed ? 0.08 : 0.15))
            .frame(width: 24, height: 24)
            .overlay(RoundedRectangle(cornerRadius: 6)
                .strokeBorder(NativeMachine.tint.opacity(0.7), style: StrokeStyle(lineWidth: 1, dash: [3, 2])))
            .overlay(Image(systemName: symbol)
                .font(.system(size: 12))
                .foregroundStyle(NativeMachine.tint.opacity(dimmed ? 0.5 : 1)))
            .overlay(alignment: .bottomTrailing) {
                NativeMachineBadge(size: 8)
                    .padding(1)
                    .background(Circle().fill(Color.acSidebar))
                    .offset(x: 4, y: 4)
            }
    }
}

/// This Mac while it isn't attached yet: starting, served by the
/// standalone Sidecar, or failing — so the row is there from the first
/// launch on and never silently missing.
private struct ThisMacPlaceholderRow: View {
    let status: String
    let onAction: (NativeMachineAction) -> Void

    var body: some View {
        HStack(spacing: 8) {
            NativeMachineIcon(symbol: "desktopcomputer", dimmed: true)
            VStack(alignment: .leading, spacing: 0) {
                Text(LocalMachineHost.displayName)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .foregroundStyle(.tertiary)
                Text(status)
                    .font(.system(size: 10))
                    .lineLimit(1)
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 4)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .contentShape(Rectangle())
        .help(status)
        .contextMenu {
            Button { onAction(.turnOn) } label: {
                Label(NSLocalizedString("Try Again", comment: "native machine"), systemImage: "arrow.clockwise")
            }
            Button { onAction(.turnOff) } label: {
                Label(NSLocalizedString("Stop Using This Mac…", comment: "native machine"), systemImage: "minus.circle")
            }
        }
    }
}

/// A native machine waiting for the user's answer, or blocked: its name,
/// dimmed, and the answer at hand.
private struct FleetAdmissionRow: View {
    let machine: FleetMachine
    let blocked: Bool
    let onAction: (FleetAction) -> Void

    var body: some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(NativeMachine.tint.opacity(0.5), style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
                .frame(width: 24, height: 24)
                .overlay(Image(systemName: blocked ? "nosign" : "questionmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary))
            VStack(alignment: .leading, spacing: 0) {
                Text(machine.name)
                    .font(.system(size: 13))
                    .lineLimit(1)
                    .foregroundStyle(.tertiary)
                Text(blocked ? NSLocalizedString("Blocked", comment: "native machine")
                             : NSLocalizedString("Wants to join", comment: "native machine"))
                    .font(.system(size: 10))
                    .foregroundStyle(blocked ? AnyShapeStyle(.tertiary) : AnyShapeStyle(NativeMachine.tint))
            }
            Spacer(minLength: 4)
            if !blocked {
                Button(NSLocalizedString("Allow", comment: "fleet admission")) { onAction(.allow) }
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .contextMenu {
            if blocked {
                Button(NSLocalizedString("Unblock", comment: "fleet admission")) { onAction(.unblock) }
                Button(NSLocalizedString("Allow Now", comment: "fleet admission")) { onAction(.allow) }
            } else {
                Button(NSLocalizedString("Allow", comment: "fleet admission")) { onAction(.allow) }
                Button(NSLocalizedString("Block", comment: "fleet admission"), role: .destructive) { onAction(.block) }
            }
        }
    }
}

private struct VMIcon: View {
    let accentHex: String
    let state: SessionListModel.RunState
    var body: some View {
        RoundedRectangle(cornerRadius: 6)
            .fill(Color(hex: accentHex).opacity(state == .off ? 0.10 : 0.18))
            .frame(width: 24, height: 24)
            .overlay(
                Image(systemName: "server.rack")
                    .font(.system(size: 13))
                    .foregroundStyle(Color(hex: accentHex).opacity(state == .off ? 0.55 : 1)))
            .overlay(alignment: .bottomTrailing) {
                Group {
                    if state == .booting {
                        LayerPulse(color: statusColor, diameter: 6.6, ring: Color.platformWindowBackground, ringWidth: 1.4,
                                   opacity: 0.4...1, duration: 0.8)
                    } else {
                        Circle()
                            .fill(statusColor)
                            .overlay(Circle().strokeBorder(Color.platformWindowBackground, lineWidth: 1.4))
                    }
                }
                .frame(width: 8, height: 8)
                .offset(x: 3, y: 3)
            }
    }
    private var statusColor: Color {
        switch state {
        case .booting:   return .orange
        case .running:   return .green
        case .suspended: return .yellow
        case .off:       return Color(nsColor: .tertiaryLabelColor)
        }
    }
}

private struct TabRow: View {
    let label: String
    let agentKind: String?
    let agentStatus: AgentStatus
    let isActive: Bool
    let accentHex: String
    /// ⌘-number for this tab (1–9), or nil for tabs past 9 / unfocused VMs.
    let chord: Int?
    var isWorktree: Bool = false
    /// Worktree nesting depth (drives extra indentation). 0 for ordinary tabs.
    var worktreeDepth: Int = 0
    /// The tab's cwd is a git repo → offer "New worktree…".
    var canCreateWorktree: Bool = false
    /// A "Merge → …" tab → offer "Have the agent resolve conflicts".
    var isMergeTab: Bool = false
    let onSelect: () -> Void
    let onClose: () -> Void
    var onAction: (TabAction) -> Void = { _ in }
    @State private var hovering = false

    private var isAgent: Bool { agentKind != nil }
    /// Dedicated tab glyph for the agents that ship one; other agents
    /// (aider/goose/…) keep the generic robot.
    private var agentIconName: String {
        switch agentKind {
        case "claude", "codex", "grok", "kimi", "omp", "hermes", "muse": return agentKind ?? "robot"
        default: return "robot"
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            // Invisible gutter the width of the Docker node's chevron, so a tab's
            // icon lines up with the Docker icon (and any other chevroned node)
            // rather than sitting a chevron's-width to its left.
            Color.clear.frame(width: 10, height: 14)
            // A worktree tab shows a small branch glyph before its program icon
            // so nested sub-agents read as branches, not plain tabs.
            if isWorktree {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 10))
                    .foregroundStyle(isActive ? Color(hex: accentHex) : .secondary)
            }
            Group {
                if isAgent {
                    // The agent's icon stays put; a small status dot rides its
                    // lower-trailing corner (orange pulsing = working, green =
                    // done, red = needs you).
                    SVGIcon(name: agentIconName, fallbackSymbol: "sparkles", size: 13)
                        .foregroundStyle(isActive ? Color(hex: accentHex) : .secondary)
                        .overlay(alignment: .bottomTrailing) {
                            AgentStatusDot(status: agentStatus).offset(x: 2, y: 1)
                        }
                } else {
                    Image(systemName: "terminal")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 18, height: 14)

            Text(label.isEmpty ? "shell" : label)
                .font(.system(size: 12, weight: isActive ? .medium : .regular))
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(isActive ? .primary : .secondary)
            Spacer(minLength: 2)
            if hovering {
                IconButton(system: "xmark", help: "Close tab (⌘W)", size: 9) { onClose() }
            } else if let chord {
                ChordLabel(chord)
            }
        }
        // Matches the Docker node's leading (20) so, with the chevron gutter
        // above, the tab icon and the Docker icon align at the same x. Worktree
        // depth adds indentation so nested worktrees step inward.
        .padding(.leading, 20 + CGFloat(worktreeDepth) * 14)
        .padding(.trailing, 8)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isActive ? Color.primary.opacity(0.08) : (hovering ? Color.primary.opacity(0.04) : .clear)))
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .onHover { hovering = $0 }
        .contextMenu {
            // "New worktree…" is ALWAYS present so right-click always opens a
            // menu. A worktree tab is itself a repo (recursion → nested
            // worktrees), so it counts as in-a-repo too. When the cwd isn't a
            // git repo the item is shown but disabled, with the reason inline —
            // never a silently-empty (invisible) menu.
            let inRepo = canCreateWorktree || isWorktree
            Button(inRepo
                   ? NSLocalizedString("New worktree…", comment: "Tab context menu: create a git worktree")
                   : NSLocalizedString("New worktree…  (Not in a git repo)",
                                       comment: "Tab context menu: disabled because the tab's cwd isn't a git repo")) {
                onAction(.newWorktree)
            }
            .disabled(!inRepo)

            // Always available: automations run in a plain tab when the cwd
            // isn't a git repo, so there's no gating to explain.
            Button(NSLocalizedString("New automation…",
                                     comment: "Tab context menu: create an automation seeded with this tab's directory")) {
                onAction(.createAutomation)
            }

            if isWorktree {
                Button(NSLocalizedString("Merge…", comment: "Tab context menu: merge a worktree into an ancestor")) {
                    onAction(.merge)
                }
                Button(NSLocalizedString("Attach terminal", comment: "Tab context menu: open a plain terminal tab in this worktree's checkout")) {
                    onAction(.attachTerminal)
                }
                Divider()
                Button(NSLocalizedString("Discard worktree", comment: "Tab context menu: remove worktree + delete branch"),
                       role: .destructive) {
                    onAction(.removeWorktree)
                }
            }
            if isMergeTab {
                Button(NSLocalizedString("Have the agent resolve conflicts",
                                         comment: "Tab context menu: spawn the agent to resolve a merge conflict")) {
                    onAction(.resolveConflicts)
                }
            }
        }
    }
}

/// Right-aligned ⌘-number affordance shown next to a tab, à la unpeel.
private struct ChordLabel: View {
    let n: Int
    init(_ n: Int) { self.n = n }
    var body: some View {
        Text("⌘\(n)")
            .font(.system(size: 11))
            .foregroundStyle(.tertiary)
            .monospacedDigit()
    }
}

/// The always-on "Docker" node under a workspace's tabs. The header opens the
/// dashboard (onOpen); the chevron expands a sub-tree of running containers,
/// each with its attach tabs nested underneath.
private struct DockerSection: View {
    let profileID: Profile.ID
    let model: TabsModel
    let accentHex: String
    let isSelected: Bool
    let isDockerActive: Bool
    let onOpen: () -> Void
    /// containerID — open the dashboard on this container's detail.
    let onOpenContainer: (String) -> Void
    /// model position of a nested attach tab
    let onSelectTab: (Int) -> Void
    let onCloseTab: (Int) -> Void
    /// The workspaces whose container list is folded.
    @AppStorage("sidebar.foldedDocker") private var foldedRaw = ""
    @State private var headerHover = false

    private var expanded: Bool {
        get { !foldedRaw.split(separator: ",").contains(Substring(profileID.uuidString)) }
        nonmutating set {
            var ids = foldedRaw.split(separator: ",").map(String.init).filter { $0 != profileID.uuidString }
            if !newValue { ids.append(profileID.uuidString) }
            foldedRaw = ids.joined(separator: ",")
        }
    }

    private var running: [DockerContainer] { model.dockerContainers.filter(\.isRunning) }

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 8) {
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .frame(width: 10)
                    .contentShape(Rectangle())
                    .onTapGesture { expanded.toggle() }   // chevron toggles only
                Image(systemName: "shippingbox.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(Color(hex: "#2496ED"))   // Docker blue
                    .frame(width: 16)
                Text("Docker")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isDockerActive ? .primary : .secondary)
                    .lineLimit(1)
                Text("\(running.count)")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Capsule().fill(Color.primary.opacity(0.08)))
                Spacer(minLength: 2)
            }
            .padding(.leading, 20)   // clear of the tree rule at x≈17
            .padding(.trailing, 8)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isDockerActive ? Color(hex: accentHex).opacity(0.14)
                                         : (headerHover ? Color.primary.opacity(0.04) : .clear)))
            .contentShape(Rectangle())
            .onTapGesture { onOpen() }              // rest of header → dashboard
            .onHover { headerHover = $0 }

            if expanded {
                ForEach(running) { container in
                    DockerContainerRow(
                        profileID: profileID,
                        container: container,
                        accentHex: accentHex,
                        isSelected: isSelected,
                        tabs: tabRows(for: container),
                        activeTabID: model.activeTab?.id,
                        onOpen: { onOpenContainer(container.id) },
                        onSelectTab: onSelectTab,
                        onCloseTab: onCloseTab)
                }
            }
        }
    }

    /// (model position, tab) for the attach tabs belonging to a container.
    private func tabRows(for c: DockerContainer) -> [(pos: Int, tab: TabsModel.Tab)] {
        // Attach tabs tag with the container id; interactive `docker run -it`
        // tabs tag with the container name (the id isn't known when launched).
        model.tabs.enumerated()
            .filter { $0.element.containerID == c.id || $0.element.containerID == c.name }
            .map { (pos: $0.offset, tab: $0.element) }
    }
}

/// One running container under the Docker node: a row that opens the attach
/// popover, plus its attach tabs nested underneath.
private struct DockerContainerRow: View {
    let profileID: Profile.ID
    let container: DockerContainer
    let accentHex: String
    let isSelected: Bool
    let tabs: [(pos: Int, tab: TabsModel.Tab)]
    let activeTabID: UUID?
    /// Open the dashboard on this container's detail screen.
    let onOpen: () -> Void
    let onSelectTab: (Int) -> Void
    let onCloseTab: (Int) -> Void
    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 8) {
                Circle()
                    .fill(Color.green)
                    .frame(width: 7, height: 7)
                    .frame(width: 18)
                Text(container.name.isEmpty ? container.shortID : container.name)
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 2)
                if hovering {
                    IconButton(system: "info.circle", help: "Details & attach", size: 10) { onOpen() }
                }
            }
            // Indented past the Docker node's icon (x≈38) so containers read as
            // nested under it rather than as siblings of the Docker row.
            .padding(.leading, 44)
            .padding(.trailing, 8)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(hovering ? Color.primary.opacity(0.04) : .clear))
            .contentShape(Rectangle())
            .onTapGesture(perform: onOpen)
            .onHover { hovering = $0 }

            ForEach(tabs, id: \.tab.id) { entry in
                DockerTabRow(
                    label: entry.tab.label,
                    isActive: entry.tab.id == activeTabID && isSelected,
                    accentHex: accentHex,
                    chord: (isSelected && entry.pos < 9) ? entry.pos + 1 : nil,
                    onSelect: { onSelectTab(entry.pos) },
                    onClose: { onCloseTab(entry.pos) })
                .draggable(GridDragPayload.encode(
                    profileID: profileID, windowIndex: entry.tab.index,
                    label: entry.tab.shownLabel))
            }
        }
    }
}

/// A `docker exec` attach tab, nested one level deeper than a container row.
private struct DockerTabRow: View {
    let label: String
    let isActive: Bool
    let accentHex: String
    let chord: Int?
    let onSelect: () -> Void
    let onClose: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "terminal")
                .font(.system(size: 10))
                .foregroundStyle(isActive ? Color(hex: accentHex) : .secondary)
                .frame(width: 16)
            Text(label.isEmpty ? "shell" : label)
                .font(.system(size: 11, weight: isActive ? .medium : .regular))
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(isActive ? .primary : .secondary)
            Spacer(minLength: 2)
            if hovering {
                IconButton(system: "xmark", help: "Close tab (⌘W)", size: 8) { onClose() }
            } else if let chord {
                ChordLabel(chord)
            }
        }
        // One step deeper than the container row (44) it nests under.
        .padding(.leading, 58)
        .padding(.trailing, 8)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isActive ? Color.primary.opacity(0.08)
                               : (hovering ? Color.primary.opacity(0.04) : .clear)))
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .onHover { hovering = $0 }
    }
}

private struct IconButton: View {
    let system: String
    let help: String
    var size: CGFloat = 11
    let action: () -> Void
    @State private var hovering = false
    var body: some View {
        Button(action: action) {
            Image(systemName: system)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 18, height: 18)
                .background(hovering ? Color.primary.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
    }
}

// MARK: - Window toolbar (per-selected-VM controls + IP)

private let unifiedToolbarItemID = NSToolbarItem.Identifier("io.bromure.ac.unified.controls")

@MainActor
final class UnifiedToolbarDelegate: NSObject, NSToolbarDelegate {
    private let rootView: UnifiedToolbarBar
    init(rootView: UnifiedToolbarBar) { self.rootView = rootView }

    func toolbarDefaultItemIdentifiers(_ t: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, unifiedToolbarItemID]
    }
    func toolbarAllowedItemIdentifiers(_ t: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, unifiedToolbarItemID]
    }
    func toolbar(_ t: NSToolbar,
                 itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard id == unifiedToolbarItemID else { return nil }
        let item = NSToolbarItem(itemIdentifier: id)
        let host = FlexibleHostingView(rootView: rootView)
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

/// The toolbar's trailing control cluster for the selected VM.
struct UnifiedToolbarBar: View {
    @Bindable var model: SessionListModel
    let onReboot: (Profile.ID) -> Void
    let onTrace: (Profile.ID) -> Void
    let onSettings: (Profile.ID) -> Void
    let onDetach: (Profile.ID) -> Void
    let onToggleFusion: (Profile.ID, Bool) -> Void
    let onToggleFilePane: () -> Void
    let onToggleBrowser: () -> Void
    var onTogglePolicyDrawer: () -> Void = {}
    let onToggleBeautified: (Profile.ID) -> Void
    /// The keys panel's (SessionKeysView).
    let keys: SessionKeysModel
    let onKeySettings: (Profile.ID) -> Void
    /// Sessions-first: the Linux pill — a session's terminal tab, and from
    /// that tab the session again.
    var onToggleLinux: () -> Void = {}
    /// The machine's dashboard (the machine menu's "Machine Details").
    var onDetails: ((Profile.ID) -> Void)? = nil
    /// ⌥ on the machine menu: delete every checkpoint of the machine. nil on a fat client.
    var onDeleteCheckpoints: ((Profile.ID) -> Void)? = nil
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

    /// A task is on stage (tasks-first): keep the machine-level controls
    /// (IP, reboot, trace, pop-out, Fusion, raw/beautified flip) for the
    /// machine's own tabs, so the default chrome reads like a task, not a VM.
    private var taskOnStage: Bool {
        model.sessionsFirst && (model.selectedSessionID != nil || model.newSessionSelected)
    }
    private var showMachineControls: Bool { !taskOnStage }
    /// The terminal on stage hosts a session: offer the way back to it.
    private var terminalHostsSession: Bool {
        guard model.sessionsFirst, !taskOnStage, let entry, let tab = entry.model.activeTab else { return false }
        return sessionForTab(entry.id, tab.index) != nil
    }

    /// A session whose machine isn't running: its name and colour still
    /// lead to the settings.
    private var restingMachine: SessionListModel.ProfileRow? {
        guard entry == nil, model.sessionsFirst, model.selectedRoomID == nil, !model.stageHasNoMachine,
              model.selectedSessionID != nil, let pid = model.selectedSessionProfileID else { return nil }
        return model.profileRows.first { $0.id == pid }
    }

    /// No running machine behind what's on stage, yet a session page:
    /// the machine controls stay, dimmed.
    private var placeholderControls: Bool {
        guard model.sessionsFirst, model.selectedRoomID == nil, !model.stageHasNoMachine else { return false }
        if restingMachine != nil { return true }
        return model.newSessionSelected
    }

    var body: some View {
        HStack(spacing: 6) {
            Spacer(minLength: 0)
            // B5/B13: a session whose machine is asleep, and the new-session
            // screen, keep the same controls in the same places — dimmed
            // where they need a running machine — so the bar doesn't jump
            // when a machine wakes or a session is picked.
            if placeholderControls {
                LinuxPill(back: false, action: {})
                    .disabled(true).opacity(0.45)
                    .help(NSLocalizedString("The Linux machine behind this session — available while it runs", comment: "toolbar"))
                if let row = restingMachine {
                    MachineMenu(name: row.name, accentHex: row.accentHex,
                                onSettings: { onSettings(row.id) },
                                onReboot: {}, onTrace: {}, onDetach: {},
                                onDetails: onDetails.map { f in { f(row.id) } },
                                running: false,
                                onDeleteCheckpoints: onDeleteCheckpoints.map { f in { f(row.id) } })
                    keysPill(row.id)
                }
                HeaderIcon(system: "globe", help: "Show or hide the agentic browser (⌃⌘B)",
                           active: false) {}
                    .disabled(true).opacity(0.45)
                HeaderIcon(system: "sidebar.right", help: "Show or hide the Files pane (⌃⌘E)",
                           active: model.filePaneOpen) { onToggleFilePane() }
            }
            // A room spans machines: nothing machine-specific in its bar —
            // the browser and Files follow the focused cell.
            if model.selectedRoomID != nil, entry != nil, !model.stageHasNoMachine {
                HeaderIcon(system: "globe", help: "Show or hide the agentic browser (⌃⌘B)",
                           active: model.browserPaneOpen) { onToggleBrowser() }
                HeaderIcon(system: "sidebar.right", help: "Show or hide the Files pane (⌃⌘E)",
                           active: model.filePaneOpen) { onToggleFilePane() }
            }
            // The new-session screen belongs to no machine: no controls at all.
            if model.selectedRoomID == nil, let entry, !model.stageHasNoMachine,
               !(model.sessionsFirst && model.newSessionSelected) {
                if showMachineControls {
                    if entry.model.streamingActive { StreamingDot() }
                    if let status = entry.model.engineStatus { EngineBadge(status: status) }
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
                            ip: entry.model.ipAddress,
                            onDeleteCheckpoints: onDeleteCheckpoints.map { f in { f(entry.id) } })
                keysPill(entry.id)
                PolicyDrawerButton(list: model, profileID: entry.id) { onTogglePolicyDrawer() }
                HeaderIcon(system: "globe", help: "Show or hide the agentic browser (⌃⌘B)",
                           active: model.browserPaneOpen) { onToggleBrowser() }
                // The one Files view: the folder's files, git changes, drag
                // out, drop in — the separate browser window is gone from here.
                HeaderIcon(system: "sidebar.right", help: "Show or hide the Files pane (⌃⌘E)",
                           active: model.filePaneOpen) { onToggleFilePane() }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
    }

    /// An attached Mac or PC keeps its own keys.
    @ViewBuilder private func keysPill(_ id: Profile.ID) -> some View {
        if !model.machineIDs.contains(id) {
            SessionKeysPill(model: keys, id: id, onSettings: onKeySettings, onRestart: onReboot)
        }
    }
}

/// The toolbar's machine menu: one labeled capsule — the machine's colour
/// and name — holding what used to be four unlabeled glyphs (settings,
/// reboot, trace, pop-out) plus its details.
struct MachineMenu: View {
    let name: String
    let accentHex: String
    let onSettings: () -> Void
    let onReboot: () -> Void
    let onTrace: () -> Void
    let onDetach: () -> Void
    var onDetails: (() -> Void)? = nil
    /// The machine's address, copied from the menu (no toolbar pill).
    var ip: String? = nil
    /// Off or suspended: only what works without it (settings, details).
    var running = true
    /// Shown only when the menu is opened with ⌥ held: rare, and it can stall the Mac.
    var onDeleteCheckpoints: (() -> Void)? = nil
    @State private var hovering = false

    @State private var anchor = MenuAnchor()

    var body: some View {
        Button(action: popUp) {
            HStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                    .fill(Color(hex: accentHex).gradient.opacity(running ? 1 : 0.4))
                    .frame(width: 9, height: 9)
                Text(name)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .frame(maxWidth: 160)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Capsule().fill(Color.primary.opacity(hovering ? 0.11 : 0.06)))
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
            .contentShape(Capsule())
            .background(MenuAnchorView(anchor: anchor))
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onHover { hovering = $0 }
        .help(NSLocalizedString("The machine: its settings, trace, reboot…", comment: "machine menu"))
    }

    /// A SwiftUI `Menu` flattens a custom label to text + icon in the
    /// toolbar, so the capsule is a plain button popping a real NSMenu
    /// under itself.
    private func popUp() {
        let menu = NSMenu()
        func add(_ title: String, _ symbol: String, _ run: @escaping () -> Void) {
            let item = ClosureMenuItem(title: title, run: run)
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            menu.addItem(item)
        }
        if !running {
            let note = NSMenuItem(title: NSLocalizedString("Not running — starts with your next message", comment: "machine menu"),
                                  action: nil, keyEquivalent: "")
            note.isEnabled = false
            menu.addItem(note)
            menu.addItem(.separator())
        }
        add(NSLocalizedString("Settings…", comment: "machine menu"), "gearshape", onSettings)
        if let onDetails {
            add(NSLocalizedString("Machine Details", comment: "session menu"), "cpu", onDetails)
        }
        if let ip, running {
            add(String(format: NSLocalizedString("Copy IP Address (%@)", comment: "machine menu"), ip), "network") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(ip, forType: .string)
            }
        }
        // Read when the menu opens: ⌥-click shows it, a plain click doesn't.
        if let onDeleteCheckpoints, NSEvent.modifierFlags.contains(.option) {
            menu.addItem(.separator())
            add(NSLocalizedString("Delete All Checkpoints…", comment: "machine menu"), "trash", onDeleteCheckpoints)
        }
        guard running else {
            popUpMenu(menu)
            return
        }
        menu.addItem(.separator())
        add(NSLocalizedString("Inspect Trace", comment: "machine menu"), "doc.text.magnifyingglass", onTrace)
        add(NSLocalizedString("Pop Out to Its Own Window", comment: "machine menu"),
            "rectangle.portrait.and.arrow.right", onDetach)
        menu.addItem(.separator())
        add(NSLocalizedString("Reboot", comment: "machine menu"), "arrow.clockwise.circle", onReboot)
        // ⌥ swaps it for a forced reboot (the handler reads ⌥ too).
        let force = ClosureMenuItem(title: NSLocalizedString("Force Reboot", comment: "reboot"), run: onReboot)
        force.image = NSImage(systemSymbolName: "bolt.circle", accessibilityDescription: nil)
        force.keyEquivalentModifierMask = .option
        force.isAlternate = true
        menu.items.last?.keyEquivalentModifierMask = []
        menu.addItem(force)
        popUpMenu(menu)
    }

    private func popUpMenu(_ menu: NSMenu) {
        guard let view = anchor.view else {
            if let e = NSApp.currentEvent, let v = e.window?.contentView {
                menu.popUp(positioning: nil, at: v.convert(e.locationInWindow, from: nil), in: v)
            }
            return
        }
        let y = view.isFlipped ? view.bounds.maxY + 4 : view.bounds.minY - 4
        menu.popUp(positioning: nil, at: NSPoint(x: view.bounds.minX, y: y), in: view)
    }
}

/// Holds the AppKit view behind a SwiftUI control, to anchor a menu.
final class MenuAnchor {
    weak var view: NSView?
}

struct MenuAnchorView: NSViewRepresentable {
    let anchor: MenuAnchor
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        anchor.view = v
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) { anchor.view = nsView }
}

/// An NSMenuItem that runs a closure.
final class ClosureMenuItem: NSMenuItem {
    private let run: () -> Void
    init(title: String, run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    @objc private func fire() { run() }
}

/// Toolbar pill: flips the session on stage to its terminal, and (`chat`)
/// back to its chat; from a machine's tab that hosts a session (`back`), that
/// session.
struct LinuxPill: View {
    let back: Bool
    var chat = false
    let action: () -> Void
    @State private var hovering = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: back || chat ? "text.bubble" : "terminal")
                    .font(.system(size: 12))
                Text(back ? NSLocalizedString("Session", comment: "toolbar")
                     : chat ? NSLocalizedString("Chat", comment: "toolbar")
                     : NSLocalizedString("Terminal", comment: "toolbar"))
                    .font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(hovering ? Color.primary.opacity(0.10) : .clear,
                        in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(back ? NSLocalizedString("Back to the session this terminal hosts (⌥⌘U)", comment: "toolbar")
                   : chat ? NSLocalizedString("Show this session as a chat (⌥⌘U)", comment: "toolbar")
                   : NSLocalizedString("Show this session's terminal (⌥⌘U)", comment: "toolbar"))
    }
}

/// Monospace IP pill in the toolbar; click to copy. (internal — the fat-client
/// remote window's toolbar reuses it.)
struct ToolbarIP: View {
    let ip: String
    @State private var copied = false
    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(ip, forType: .string)
            copied = true
            Task { try? await Task.sleep(nanoseconds: 1_200_000_000); copied = false }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: copied ? "checkmark" : "network").font(.system(size: 10))
                Text(copied ? "Copied" : ip).font(.system(.caption, design: .monospaced))
            }
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Capsule().fill(Color.primary.opacity(0.08)))
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .help("VM IP — click to copy")
    }
}

/// (internal — the fat-client remote window's toolbar reuses it.)
struct HeaderIcon: View {
    let system: String
    let help: String
    /// Tinted accent while the surface the button controls is showing.
    var active = false
    let action: () -> Void
    @State private var hovering = false
    var body: some View {
        Button(action: action) {
            Image(systemName: system)
                .font(.system(size: 13))
                .foregroundStyle(active ? AnyShapeStyle(Color.accentColor)
                                        : AnyShapeStyle(.secondary))
                .frame(width: 26, height: 24)
                .background(hovering ? Color.primary.opacity(0.10) : .clear, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
    }
}

/// (internal — the fat-client remote window's toolbar reuses it.)
struct FusionToggle: View {
    @Bindable var model: TabsModel
    let onToggle: (Bool) -> Void
    var body: some View {
        Button {
            guard model.fusionConfigurable else { return }
            model.fusionEngaged.toggle()
            onToggle(model.fusionEngaged)
        } label: {
            Image(systemName: model.fusionConfigurable ? "bolt.fill" : "bolt")
                .font(.system(size: 13))
                .foregroundStyle(!model.fusionConfigurable ? Color.secondary
                    : (model.fusionEngaged ? .yellow : Color(nsColor: .darkGray)))
                .frame(width: 26, height: 24)
        }
        .buttonStyle(.plain)
        .disabled(!model.fusionConfigurable)
        .help(model.fusionConfigurable
            ? (model.fusionEngaged ? "Fusion engaged — click to disengage" : "Fusion available — click to engage")
            : "Enable at least two models to use Fusion")
    }
}

private struct StreamingDot: View {
    var body: some View {
        Color.clear.frame(width: 8, height: 8)
            .overlay(LayerPulse(color: .red, diameter: 8, opacity: 0.5...1, duration: 1.4))
            .help("Session metadata is being sent to bromure.io")
    }
}

private struct EngineBadge: View {
    let status: TabsModel.EngineStatus
    var body: some View {
        switch status {
        case .starting(let d):
            HStack(spacing: 4) { ProgressView().controlSize(.small).scaleEffect(0.7); Image(systemName: "cpu").foregroundStyle(.secondary) }.help(d)
        case .ready(let m):
            Image(systemName: "cpu.fill").foregroundStyle(.green).help("Local model ready — \(m)")
        case .failed(let e):
            Image(systemName: "cpu").foregroundStyle(.orange).help("Local engine failed: \(e)")
        }
    }
}

private struct EmptyStageView: View {
    @Bindable var model: SessionListModel
    let onStart: (Profile.ID) -> Void

    private var selectedRow: SessionListModel.ProfileRow? {
        guard let id = model.selectedID else { return nil }
        return model.profileRows.first { $0.id == id }
    }

    var body: some View {
        VStack(spacing: 12) {
            if let row = selectedRow, row.state == .off || row.state == .suspended {
                VMIcon(accentHex: row.accentHex, state: row.state)
                    .scaleEffect(2.0)
                    .padding(.bottom, 10)
                Text(row.name)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                Text(row.state == .suspended
                     ? "Suspended — pick up where you left off"
                     : "This workspace isn't running")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.55))
                Button { onStart(row.id) } label: {
                    Label(row.state == .suspended ? "Resume" : "Start", systemImage: "play.fill")
                        .frame(width: 150)
                }
                .controlSize(.large)
                .buttonStyle(.borderedProminent)
                .tint(Color(hex: row.accentHex))
                .padding(.top, 4)
            } else {
                Image(systemName: "cube.transparent")
                    .font(.system(size: 40, weight: .thin))
                    .foregroundStyle(.white.opacity(0.5))
                Text(model.profileRows.isEmpty ? "No workspaces yet" : "No workspace selected")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.white.opacity(0.75))
                Text(model.profileRows.isEmpty
                     ? "Click + to create one"
                     : "Select a workspace on the left")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.45))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.opacity(0.001))
    }
}
