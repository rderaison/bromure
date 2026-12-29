import SwiftUI

// MARK: - Host mirror (iOS)
//
// Owns a `RemoteHostController` — the SAME poll/reconcile engine the macOS
// mirror window uses — and renders its live state on a small screen: the
// workspace list, the automation and coding-task boards, and per-workspace
// detail (terminals, dashboard, docker, files). Every list here is driven by
// the reused mirror stores, refreshed by the 0.75 s /state poll.

/// A workspace window to open straight away — set when a tapped notification
/// deep-links to the exact agent that's waiting.
struct WorkspaceDeepLink: Hashable {
    let profileID: UUID
    let window: Int?
}

struct HostMirrorScreen: View {
    /// Owned by the app's per-host store, NOT created here — so leaving the host
    /// can deterministically stop it (poll + P2P teardown) instead of relying on
    /// @State dealloc, which never closed the peer path and left a stale
    /// connection to be reused (and stall) on reconnect.
    let controller: RemoteHostController
    let host: RemoteHost
    /// When set (a notification tap), push straight to this workspace window
    /// once the mirror has connected and knows about it.
    let openWorkspace: WorkspaceDeepLink?
    @State private var deepWorkspace: WorkspaceDeepLink?
    @State private var didDeepLink = false
    /// The workspace editor sheet (the desktop's ProfileEditorView): "+" opens
    /// a fresh draft, a card's context menu opens the existing profile.
    @State private var workspaceEdit: WorkspaceEdit?
    /// Sessions-first (a server that reports agent sessions): the tapped
    /// session pushes its stage; "+" presents the new-session composer and
    /// the session it started opens once the sheet is down.
    @State private var openSessionID: UUID?
    /// A room pushed (its tabs of sessions + Switchboard).
    @State private var openRoomID: UUID?
    /// A board or the Grid pushed. Like every destination the iPad layout
    /// can show (`PadSelection`), it goes through state that publishes the
    /// fold focus -- an inline NavigationLink left the focus on whatever was
    /// opened before, and an unfold lost the screen.
    @State private var openBoard: PhoneBoard?
    enum PhoneBoard: Hashable { case inbox, coding, automations, grid }
    /// The room a new session is being started in (nil = none).
    @State private var newSessionRoom: UUID?
    @State private var newSession = false
    @State private var pendingSessionID: UUID?
    /// What's open on this server, shared with the iPad layout (RootView
    /// owns it): an iPhone Duo folding or unfolding swaps this screen for
    /// PadHostMirror and back, and the session, room or machine on screen
    /// must survive the swap.
    @Binding private var focus: PadSelection?
    @State private var didRestoreFocus = false
    /// The layout this stack is on screen in. RootView swaps it for the iPad
    /// layout when this turns regular (an unfold), so a pop seen while it's
    /// regular is that teardown, not the user going Back.
    @Environment(\.horizontalSizeClass) private var stackSizeClass
    /// The Virtual Machines caret, shared with the iPad sidebar.
    @AppStorage("machines.vmExpanded") private var machinesExpanded = false
    /// The Native Machines caret, shared with the iPad sidebar.
    @AppStorage("machines.nativeExpanded") private var nativeExpanded = false
    #if DEBUG
    @State private var didDebugRoute = false
    #endif

    init(controller: RemoteHostController, host: RemoteHost,
         openWorkspace: WorkspaceDeepLink? = nil,
         focus: Binding<PadSelection?> = .constant(nil)) {
        self.controller = controller
        self.host = host
        self._focus = focus
        self.openWorkspace = openWorkspace
    }

    /// Coming from the iPad layout (an unfolded iPhone Duo just folded):
    /// reopen what it showed. Once — afterwards this stack is the truth.
    private func restoreFocus() {
        guard !didRestoreFocus else { return }
        didRestoreFocus = true
        switch focus {
        case .session(let id): openSessionID = id
        case .room(let id): openRoomID = id
        case .workspace(let pid): deepWorkspace = WorkspaceDeepLink(profileID: pid, window: nil)
        case .inbox: openBoard = .inbox
        case .coding: openBoard = .coding
        case .automations: openBoard = .automations
        case .grid: openBoard = .grid
        default: break
        }
    }

    /// What was just opened. Going back home doesn't clear it: an unfold
    /// then shows the last thing open, much as the iPad opens on a session.
    private func publishFocus(_ f: PadSelection) {
        guard didRestoreFocus else { return }
        focus = f
    }

    /// A session just closed over an open room while this phone stack is on
    /// screen: the user went Back to the room (not a teardown for the iPad
    /// layout, which runs with a regular size class).
    nonisolated static func backToRoom(closedSession: UUID?, openRoom: UUID?,
                                       sizeClass: UserInterfaceSizeClass?) -> Bool {
        closedSession != nil && openRoom != nil && sizeClass == .compact
    }

    /// Push the deep-linked workspace the moment the mirror knows it exists
    /// (the profile-id guard means a stale link for another server no-ops).
    private func tryDeepLink() {
        guard !didDeepLink, let target = openWorkspace,
              controller.listModel.profileRows.contains(where: { $0.id == target.profileID })
        else { return }
        didDeepLink = true
        deepWorkspace = target
    }

    private func runningCount(_ rows: [SessionListModel.ProfileRow]) -> Int {
        rows.filter { $0.state == .running }.count
    }

    #if DEBUG
    /// Headless screenshot runs (no taps on a simulator without Simulator.app):
    /// `BROMURE_DEBUG_OPEN_SESSION=<id>` pushes that session once the mirror
    /// reports it; `BROMURE_DEBUG_OPEN_ROOM=<id>` a room;
    /// `BROMURE_DEBUG_NEW_SESSION=1` presents the composer;
    /// `BROMURE_DEBUG_OPEN_BOARD=coding|automations|inbox` opens that board.
    private func debugRoute() {
        guard !didDebugRoute, controller.supportsSessions else { return }
        let env = ProcessInfo.processInfo.environment
        if let id = env["BROMURE_DEBUG_OPEN_SESSION"].flatMap(UUID.init(uuidString:)),
           controller.sessionStore.session(id) != nil {
            didDebugRoute = true
            openSessionID = id
        } else if let id = env["BROMURE_DEBUG_OPEN_ROOM"].flatMap(UUID.init(uuidString:)),
                  controller.roomStore.room(id) != nil {
            didDebugRoute = true
            openRoomID = id
        } else if env["BROMURE_DEBUG_NEW_SESSION"] == "1" {
            didDebugRoute = true
            newSession = true
        } else if let board = env["BROMURE_DEBUG_OPEN_BOARD"] {
            didDebugRoute = true
            openBoard = board == "automations" ? .automations : board == "inbox" ? .inbox : .coding
        }
    }
    #endif

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if !controller.connected { reconnectBanner } else if controller.linkSlow { slowBanner }

                // Sessions-first, as on the desktop: New session, then the
                // boards, then the sessions — the machines below them.
                if controller.supportsSessions {
                    newSessionButton
                    Button { openBoard = .inbox } label: { MobileInboxCard(controller: controller) }
                        .buttonStyle(.plain)
                }

                boardsRow

                if controller.supportsSessions {
                    MobileSessionsSection(controller: controller,
                                          onSelect: { openSessionID = $0 },
                                          onNew: { newSessionRoom = nil; newSession = true },
                                          onSelectRoom: { openRoomID = $0 },
                                          onNewInRoom: { newSessionRoom = $0; newSession = true })
                }

                // The sessions list already surfaces agents waiting for a
                // reply ("Needs you"); the tab-level list is for older servers.
                if !controller.supportsSessions, !waitingAgents.isEmpty { waitingSection }

                workspacesSection
                nativeSection
            }
            .padding(16)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle(host.name.isEmpty ? host.address : host.name)
        // Inline: the name rides the Back button's row instead of a large
        // title on a row of its own.
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            // `start()` is idempotent, so re-appearing (popping back from a
            // pushed workspace/grid) is a no-op. Crucially we do NOT stop on
            // disappear: a NavigationStack push fires the parent's onDisappear,
            // and stopping there froze the mirror (stale tabs, dead grid cells)
            // for as long as a child was open. The poll runs for the whole time
            // the host is open; the controller invalidates its timer on dealloc
            // when the mirror is finally popped.
            controller.start()
            AppBadge.set(waitingAgents.count)
            // The inbox's "Open session" and a task's message: off the
            // inbox, onto the session or the board (Back comes home).
            let inbox = MobileInbox.of(controller)
            // Pop, then push on the next turn: one stack change at a time,
            // or the push can be dropped.
            // The bindings alone, not self -- this view and its controller,
            // kept by the inbox (Finding CWE-401).
            let board = $openBoard, session = $openSessionID
            inbox.openSession = { id in
                board.wrappedValue = nil
                DispatchQueue.main.async { session.wrappedValue = id }
            }
            inbox.openTasks = { board.wrappedValue = .coding }
            restoreFocus()
            tryDeepLink()
        }
        // Keep the shared focus in step with what this stack opens. Openings,
        // and one pop: Back from a session pushed over a room shows the room
        // again, so the room is what's open. Other pops publish nothing: a
        // switch to the iPad layout tears this stack down, popping its
        // destinations to nil one by one, and publishing those would walk the
        // focus back to nothing before the iPad reads it (that teardown runs
        // with the size class already regular, so it's told apart).
        .onChange(of: openSessionID) { old, id in
            if let id {
                publishFocus(.session(id))
            } else if Self.backToRoom(closedSession: old, openRoom: openRoomID,
                                      sizeClass: stackSizeClass), let room = openRoomID {
                publishFocus(.room(room))
            }
        }
        .onChange(of: openRoomID) { _, id in
            if let id, openSessionID == nil { publishFocus(.room(id)) }
        }
        .onChange(of: deepWorkspace) { _, link in
            if let link, openSessionID == nil, openRoomID == nil { publishFocus(.workspace(link.profileID)) }
        }
        .onChange(of: openBoard) { _, board in
            switch board {
            case .inbox: publishFocus(.inbox)
            case .coding: publishFocus(.coding)
            case .automations: publishFocus(.automations)
            case .grid: publishFocus(.grid)
            case nil: break
            }
        }
        // Mirror the "agents waiting for input" count onto the app-icon badge.
        .onChange(of: waitingAgents.count) { _, count in AppBadge.set(count) }
        // Once the mirror connects and the workspaces load, a tapped
        // notification pushes straight to the waiting agent's window.
        .onChange(of: controller.revision) {
            tryDeepLink()
            #if DEBUG
            debugRoute()
            #endif
        }
        .navigationDestination(item: $deepWorkspace) { link in
            WorkspaceScreen(controller: controller, profileID: link.profileID,
                            initialWindow: link.window)
        }
        .navigationDestination(item: $openBoard) { board in
            switch board {
            case .inbox: MobileInboxScreen(controller: controller)
            case .coding: CodingBoardScreen(controller: controller)
            case .automations: AutomationsBoardScreen(controller: controller)
            case .grid: GridScreen(controller: controller)
            }
        }
        .navigationDestination(item: $openSessionID) { id in
            MobileSessionScreen(controller: controller, sessionID: id,
                                onForget: { openSessionID = nil },
                                onOpen: { openSessionID = $0 })
        }
        .navigationDestination(item: $openRoomID) { id in
            MobileRoomScreen(controller: controller, roomID: id,
                             onOpenSession: { openSessionID = $0 },
                             onNewSession: { newSessionRoom = $0; newSession = true },
                             onGone: { openRoomID = nil })
        }
        .sheet(isPresented: $newSession, onDismiss: {
            // A session started from a room shows up in the room already.
            if let id = pendingSessionID {
                pendingSessionID = nil
                if newSessionRoom == nil { openSessionID = id }
            }
            newSessionRoom = nil
        }) {
            NavigationStack {
                MobileNewSessionScreen(controller: controller,
                                       onStarted: { id in pendingSessionID = id; newSession = false },
                                       onCancel: { newSession = false },
                                       room: newSessionRoom)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { newSession = false }
                        }
                    }
            }
        }
        // Snap the mirror back to life when the app returns to the foreground.
        // After a long absence the P2P path is almost certainly dead — tear it
        // down so the next dial re-establishes a fresh one, rather than looping
        // on a locally-alive-but-remotely-dead shim (which just re-polls to no
        // avail). The controller + attached terminals then reconnect on it.
        .onReceive(NotificationCenter.default.publisher(for: .bromureDidForeground)) { note in
            let away = (note.userInfo?["awaySeconds"] as? TimeInterval) ?? 0
            if away > 20, let pid = host.peerDeviceID {
                P2PBroker.shared.closePeer(pid)
            }
            controller.foregroundKick()
        }
        .decisionPrompts(controller)
        .sheet(item: $workspaceEdit) { edit in
            WorkspaceEditorSheet(controller: controller, editing: edit.editingID) {
                workspaceEdit = nil
            }
        }
    }

    // MARK: At a Glance — agents waiting for input

    /// One coding agent paused on a question (its tab is in the red
    /// `needsInput` state), across every running workspace.
    struct WaitingAgent: Identifiable {
        let profileID: Profile.ID
        let windowIndex: Int
        let workspaceName: String
        let tabLabel: String
        let accentHex: String
        var id: String { "\(profileID.uuidString):\(windowIndex)" }
    }

    private var waitingAgents: [WaitingAgent] {
        controller.listModel.entries.flatMap { entry in
            entry.model.tabs
                .filter { $0.agentStatus == .needsInput }
                .map { tab in
                    WaitingAgent(
                        profileID: entry.id,
                        windowIndex: tab.index,
                        workspaceName: entry.name,
                        tabLabel: tab.shownLabel.isEmpty ? "shell" : tab.shownLabel,
                        accentHex: entry.accentHex)
                }
        }
    }

    // MARK: Dashboard sections

    private var reconnectBanner: some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small).tint(.orange)
            VStack(alignment: .leading, spacing: 1) {
                Text(controller.hasSnapshot ? "Reconnecting…" : "Connecting…")
                    .font(.subheadline.weight(.semibold))
                if let err = controller.lastError, controller.hasSnapshot {
                    Text(err).font(.caption)
                }
                if controller.hasSnapshot, !controller.linkReadout.isEmpty {
                    Text(controller.linkReadout).font(.caption2.monospacedDigit())
                }
            }
            Spacer()
        }
        .foregroundStyle(.orange)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(Color.orange.opacity(0.14)))
    }

    /// The link is up but slow (high latency, or polls struggling): a calm
    /// note with the measured numbers — content stays live.
    private var slowBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "tortoise")
            VStack(alignment: .leading, spacing: 1) {
                Text("Slow connection").font(.footnote.weight(.semibold))
                if !controller.linkReadout.isEmpty {
                    Text(controller.linkReadout).font(.caption2.monospacedDigit())
                }
            }
            Spacer()
        }
        .foregroundStyle(.secondary)
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(Color.secondary.opacity(0.10)))
    }

    private var boardsRow: some View {
        HStack(spacing: 12) {
            Button { openBoard = .coding } label: {
                boardCard("Coding Tasks", icon: "checklist",
                          count: controller.taskStore.tasks.count, tint: .blue)
            }.buttonStyle(.plain)
            Button { openBoard = .automations } label: {
                boardCard("Automations", icon: "bolt.badge.clock.fill",
                          count: controller.automationStore.automations.count, tint: .orange)
            }.buttonStyle(.plain)
        }
    }

    private var newSessionButton: some View {
        Button { newSessionRoom = nil; newSession = true } label: {
            Label("New Session", systemImage: "plus")
                .font(.body.weight(.semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.accentColor))
                .foregroundStyle(.white)
        }
        .buttonStyle(.plain)
    }

    /// The workspaces — VMs — apart from the native machines (the desktop
    /// sidebar's "Virtual Machines").
    private var vmRows: [SessionListModel.ProfileRow] {
        controller.listModel.profileRows.filter { !controller.listModel.machineIDs.contains($0.id) }
    }

    /// Plain Macs attached through Bromure Sidecar: their agents run
    /// unsandboxed, so they're listed apart from the VMs, as on the desktop.
    private var nativeRows: [SessionListModel.ProfileRow] {
        controller.listModel.profileRows.filter { controller.listModel.machineIDs.contains($0.id) }
    }

    private func boardCard(_ title: String, icon: String, count: Int, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: icon).font(.system(size: 17, weight: .semibold)).foregroundStyle(tint)
                Spacer()
                if count > 0 {
                    Text("\(count)")
                        .font(.footnote.weight(.bold)).monospacedDigit()
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(Capsule().fill(tint.opacity(0.18)))
                        .foregroundStyle(tint)
                }
            }
            Text(title).font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1).minimumScaleFactor(0.85)
        }
        .padding(12)
        .frame(maxWidth: .infinity, minHeight: 82, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(Color(uiColor: .secondarySystemGroupedBackground)))
    }

    private var waitingSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeader("Needs your input", icon: "exclamationmark.bubble.fill", tint: .red)
            ForEach(waitingAgents) { agent in
                Button {
                    deepWorkspace = WorkspaceDeepLink(profileID: agent.profileID, window: agent.windowIndex)
                } label: { waitingAgentCard(agent) }
                .buttonStyle(.plain)
            }
        }
    }

    private func waitingAgentCard(_ agent: WaitingAgent) -> some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.red.opacity(0.15)).frame(width: 42, height: 42)
                PulsingDot(color: .red, active: true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(agent.tabLabel).font(.body.weight(.semibold)).lineLimit(1)
                Text(agent.workspaceName).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            Text("Reply").font(.caption.weight(.bold)).foregroundStyle(.red)
            Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                .foregroundStyle(.red.opacity(0.55))
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(Color.red.opacity(0.09)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(Color.red.opacity(0.3), lineWidth: 1))
    }

    @ViewBuilder private var workspacesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                // Folded away by default, as on the desktop: sessions first.
                Button {
                    withAnimation(.easeOut(duration: 0.18)) { machinesExpanded.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        Text("Virtual Machines").font(.headline).foregroundStyle(.primary)
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(machinesExpanded ? 90 : 0))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(machinesExpanded ? "Hide virtual machines" : "Show virtual machines")
                Spacer()
                if !vmRows.isEmpty {
                    Text("\(runningCount(vmRows)) running")
                        .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                }
                AgentUpdateMenu(host: host)
                Button { workspaceEdit = .new } label: {
                    Image(systemName: "plus").font(.body)
                }
                .accessibilityLabel("New workspace")
            }
            if machinesExpanded {
                Button { openBoard = .grid } label: { gridCard }
                    .buttonStyle(.plain)
                if vmRows.isEmpty {
                    Text(controller.hasSnapshot ? "No workspaces on this server."
                                                : "Loading workspaces…")
                        .font(.callout).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 8)
                } else {
                    ForEach(vmRows) { row in
                        Button {
                            deepWorkspace = WorkspaceDeepLink(profileID: row.id, window: nil)
                        } label: { workspaceCard(row) }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button {
                                workspaceEdit = .existing(row.id)
                            } label: { Label("Workspace Settings…", systemImage: "gearshape") }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private var nativeSection: some View {
        let rows = nativeRows
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    // Folded away by default, like the Virtual Machines.
                    Button {
                        withAnimation(.easeOut(duration: 0.18)) { nativeExpanded.toggle() }
                    } label: {
                        HStack(spacing: 6) {
                            Text("Native Machines").font(.headline).foregroundStyle(.primary)
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.tertiary)
                                .rotationEffect(.degrees(nativeExpanded ? 90 : 0))
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(nativeExpanded ? "Hide native machines" : "Show native machines")
                    Spacer()
                    Text("\(runningCount(rows)) running")
                        .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                }
                if nativeExpanded {
                    ForEach(rows) { row in
                        Button {
                            deepWorkspace = WorkspaceDeepLink(profileID: row.id, window: nil)
                        } label: { workspaceCard(row, native: true) }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private var gridCard: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.purple.opacity(0.18)).frame(width: 42, height: 42)
                Image(systemName: "square.grid.2x2.fill")
                    .font(.system(size: 18, weight: .medium)).foregroundStyle(.purple)
            }
            Text("Grid").font(.body.weight(.semibold))
            Spacer(minLength: 4)
            let cells = controller.gridStore.cells.count
            if cells > 0 {
                Text("\(cells)").font(.footnote.weight(.semibold)).monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(Color(uiColor: .secondarySystemGroupedBackground)))
    }

    private func workspaceCard(_ row: SessionListModel.ProfileRow, native: Bool = false) -> some View {
        let accent = Color(hex: row.accentHex)
        return HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(accent.opacity(0.18)).frame(width: 42, height: 42)
                Image(systemName: native ? "desktopcomputer" : "cpu")
                    .font(.system(size: 18, weight: .medium)).foregroundStyle(accent)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(row.name).font(.body.weight(.semibold)).lineLimit(1)
                HStack(spacing: 5) {
                    stateDot(row.state)
                    Text(stateLabel(row.state)).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 4)
            if row.compromised {
                Image(systemName: "exclamationmark.shield.fill").foregroundStyle(.red)
            }
            Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(Color(uiColor: .secondarySystemGroupedBackground)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(row.state == .running ? accent.opacity(0.4) : .clear, lineWidth: 1))
    }

    @ViewBuilder private func stateDot(_ s: SessionListModel.RunState) -> some View {
        switch s {
        case .running:   PulsingDot(color: .green, active: true)
        case .booting:   PulsingDot(color: .orange, active: true)
        case .suspended: PulsingDot(color: .yellow, active: false)
        case .off:       PulsingDot(color: .secondary, active: false)
        }
    }

    private func sectionHeader(_ title: String, icon: String? = nil,
                               tint: Color = .primary, trailing: String? = nil) -> some View {
        HStack(spacing: 6) {
            if let icon { Image(systemName: icon).font(.subheadline).foregroundStyle(tint) }
            Text(title).font(.headline)
            Spacer()
            if let trailing {
                Text(trailing).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            }
        }
    }

    private func stateLabel(_ s: SessionListModel.RunState) -> String {
        switch s {
        case .running: "Running"
        case .booting: "Booting…"
        case .suspended: "Suspended"
        case .off: "Off"
        }
    }

}

// MARK: - Decision prompts (mirror of the macOS NSAlert path)

/// The server's pending prompt as a native alert with EVERY button it sent,
/// in order — the base-image upgrade offer has three ("Yes, upgrade" / "No"
/// / "Remind me later"), and collapsing to two used to lose the last one.
/// A "wipe" first button is styled destructive; a "Cancel" button takes the
/// cancel role. Shared by the iPhone and iPad mirrors.
struct DecisionPromptAlert: ViewModifier {
    let controller: RemoteHostController

    private var shown: Binding<Bool> {
        // Dismissal is the answer itself (the prompt leaves the list); a
        // swipe-away can't happen on an alert.
        Binding(get: { controller.decisionPrompts.first != nil }, set: { _ in })
    }

    func body(content: Content) -> some View {
        content.alert(controller.decisionPrompts.first?.title ?? "",
                      isPresented: shown,
                      presenting: controller.decisionPrompts.first) { prompt in
            ForEach(Array(prompt.buttons.enumerated()), id: \.offset) { i, title in
                Button(title, role: Self.role(title, index: i)) {
                    controller.answerPrompt(prompt.id, choice: i)
                }
            }
        } message: { prompt in
            Text(prompt.message)
        }
    }

    private static func role(_ title: String, index: Int) -> ButtonRole? {
        let low = title.lowercased()
        if index == 0, low.contains("wipe") { return .destructive }
        if low == "cancel" { return .cancel }
        return nil
    }
}

extension View {
    func decisionPrompts(_ controller: RemoteHostController) -> some View {
        modifier(DecisionPromptAlert(controller: controller))
    }
}

// MARK: - Boards

struct CodingBoardScreen: View {
    let controller: RemoteHostController
    @State private var openedTask: TranscriptTarget?
    var body: some View {
        CodingKanbanView(
            store: controller.taskStore,
            model: controller.listModel,
            profilesProvider: { controller.profiles },
            toolSpecs: { controller.readyToolSpecs(for: $0) },
            actions: CodingKanbanView.Actions(
                start: { controller.taskCommand($0, "start") },
                plan: { controller.taskCommand($0, "plan") },
                // No diff review on iOS yet (the desktop's review window is
                // AppKit): the agent's final report, the transcript a tap away.
                openReview: { openedTask = TranscriptTarget(id: $0, report: true) },
                jumpToRun: { _ in },
                moveToTesting: { controller.taskCommand($0, "to-testing") },
                backToInProgress: { controller.taskCommand($0, "to-in-progress") },
                merge: { controller.taskCommand($0, "land", body: ["mode": "merge"]) },
                closeNoMerge: { controller.taskCommand($0, "close-no-merge") },
                markDone: { controller.taskCommand($0, "mark-done") },
                stop: { controller.taskCommand($0, "stop") },
                startOver: { controller.taskCommand($0, "start-over") },
                reorder: { controller.taskCommand($0, "rank", body: ["rank": $1]) },
                mergeNeedsConfirm: true,
                delete: { controller.deleteTask($0) },
                save: { controller.upsertTask($0) },
                takesAttachments: { controller.hostTakesAttachments },
                saveWithAttachments: { task, add, remove, done in
                    Task { @MainActor in done(await controller.saveTask(task, adding: add, removing: remove)) }
                },
                validate: { controller.upsertTask($0) },
                openPlanSession: { _ in },
                destroy: { controller.taskCommand($0, "destroy") },
                resume: { controller.taskCommand($0, "resume") },
                openTranscript: { openedTask = TranscriptTarget(id: $0) },
                // Cancel… on an assigned card: from the run it confirmed.
                recall: { controller.taskCommand($0, "recall", body: $1.map { ["run": $0] }) },
                retryLanding: { controller.taskCommand($0, "retry-landing") },
                check: { controller.taskCommand($0, "check", body: ["run": $1]) },
                setBudget: { controller.setTaskBudget($0, $1, $2) },
                    setSize: { controller.setTaskSize($0, $1, model: $2, sendBack: $3) },
                    offersSizes: { controller.sizesTasks },
                    offersBudgets: { controller.hostHasBudgets },
                    offersChecks: { controller.checksTasks }),
            sessionStore: controller.sessionStore)
        // Title, icon and "New Task" come from the board itself, straight into
        // this stack's navigation bar — one header, not two.
        .sheet(item: $openedTask) { t in
            TranscriptScreen(
                title: controller.taskStore.task(t.id)?.title ?? "Task",
                subtitle: nil,
                fetch: { await controller.fetchTaskTranscript(t.id) },
                agent: controller.taskStore.task(t.id)?.tool.rawValue,
                // What the agent said when it delivered or merged: the
                // report when no transcript can be read (as on the desktop).
                fallbackReport: controller.taskStore.task(t.id).flatMap { $0.mergeReport ?? $0.deliverySummary },
                reportOnly: t.report)
        }
    }
}

/// A UUID made presentable via `.sheet(item:)`; `report` opens a task's
/// transcript on the agent's final report.
struct TranscriptTarget: Identifiable {
    let id: UUID
    var report = false
}

/// A fetched-once transcript rendered natively — shared by a finished coding
/// task and a completed automation run. Both pull the JSONL from the host over
/// the tunnel and render it with the shared `TranscriptItemView`.
struct TranscriptScreen: View {
    let title: String
    let subtitle: String?
    let fetch: () async -> Data?
    /// Canonical agent kind of the tool that wrote the transcript (the
    /// task's / automation's tool); nil sniffs the format from the lines.
    var agent: String? = nil
    /// Shown as the report when the transcript can't be read.
    var fallbackReport: String? = nil
    /// Open on the agent's final report (a finished task's "Read Report")
    /// rather than the whole conversation; the toolbar switches.
    @State var reportOnly = false
    @Environment(\.dismiss) private var dismiss
    @State private var items: [TranscriptItem]?
    @State private var report: [TranscriptItem]?
    @State private var failed = false

    private var shown: [TranscriptItem]? { reportOnly ? (report ?? items) : items }

    var body: some View {
        NavigationStack {
            Group {
                if let items = shown {
                    if items.isEmpty {
                        ContentUnavailableView("Empty transcript", systemImage: "doc.text",
                            description: Text("This run captured no transcript."))
                    } else {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 10) {
                                TranscriptRowsView(items: items)
                            }
                            .padding(14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .background(Color.platformWindowBackground)
                    }
                } else if failed {
                    ContentUnavailableView("No transcript", systemImage: "doc.questionmark",
                        description: Text(subtitle?.isEmpty == false
                                          ? subtitle! : "This run's transcript couldn't be read."))
                } else {
                    ProgressView("Loading transcript…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .cancellationAction) {
                    if report != nil {
                        Button(reportOnly ? "Transcript" : "Report") { reportOnly.toggle() }
                    }
                }
            }
        }
        .task {
            if let data = await fetch(), !data.isEmpty {
                items = AgentTranscript.parse(data, agent: agent)
                if let r = TaskReviewSummary.finalReport(fromTranscript: String(decoding: data, as: UTF8.self),
                                                         agent: agent), !r.isEmpty {
                    report = [TranscriptItem(id: 0, kind: .assistantText(r), timestamp: nil)]
                }
            } else if let r = fallbackReport, !r.isEmpty {
                // No transcript, but the agent's own word on what it did.
                items = [TranscriptItem(id: 0, kind: .assistantText(r), timestamp: nil)]
            } else {
                failed = true
            }
        }
    }
}

/// Which automation the editor sheet is on: a fresh one or an existing id.
enum AutomationEdit: Identifiable {
    case new
    case existing(UUID)
    var id: String {
        switch self {
        case .new: return "new"
        case .existing(let u): return u.uuidString
        }
    }
    var editingID: UUID? {
        switch self {
        case .new: return nil
        case .existing(let u): return u
        }
    }
}

struct AutomationsBoardScreen: View {
    let controller: RemoteHostController
    @State private var editing: AutomationEdit?
    @State private var openedRun: AutomationRunRecord?

    var body: some View {
        AutomationKanbanView(
            store: controller.automationStore,
            model: controller.listModel,
            actions: AutomationKanbanView.Actions(
                selectAutomation: { editing = .existing($0) },
                newAutomation: { editing = .new },
                runNow: { controller.runAutomation($0) },
                toggle: { controller.toggleAutomation($0) },
                delete: { controller.deleteAutomation($0) },
                openRun: { openedRun = $0 },
                acknowledge: { controller.acknowledgeRun($0) }))
        // The board supplies the bar's title + icon (see CodingBoardScreen);
        // "+" stays here because this screen owns the editor sheet.
        .sheet(item: $openedRun) { run in
            TranscriptScreen(
                title: controller.automationStore.automation(run.automationID)?.name ?? "Automation Run",
                subtitle: run.detail,
                fetch: { await controller.fetchRunTranscript(run.id) },
                agent: controller.automationStore.automation(run.automationID)?.tool.rawValue)
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { editing = .new } label: { Image(systemName: "plus") }
                    .accessibilityLabel("New automation")
            }
        }
        .sheet(item: $editing) { edit in
            AutomationEditorSheet(controller: controller, editing: edit.editingID) {
                editing = nil
            }
        }
    }
}

/// Wraps the shared `AutomationEditorView` in a sheet with a Cancel affordance;
/// the editor's own footer holds Delete / Run Now / Save, which route over the
/// tunnel and dismiss.
private struct AutomationEditorSheet: View {
    let controller: RemoteHostController
    let editing: UUID?
    let onClose: () -> Void

    var body: some View {
        NavigationStack {
            AutomationEditorView(
                store: controller.automationStore,
                profiles: controller.profiles,
                credentials: { [controller] id in
                    controller.credentials(for: id).map { ($0.github, $0.linear) }
                },
                sidecarIDs: controller.listModel.machineIDs,
                toolSpecs: { [controller] p in controller.readyToolSpecs(for: p) },
                sources: controller.automationSources,
                listFolders: { await controller.listSessionFolders(profileID: $0, path: $1) },
                editing: editing,
                onSave: { auto in
                    controller.upsertAutomation(auto)
                    onClose()
                },
                onRunNow: { auto in
                    controller.upsertAutomation(auto)
                    controller.runAutomation(auto.id)
                    onClose()
                },
                onDelete: { id in
                    controller.deleteAutomation(id)
                    onClose()
                },
                onEditWorkspace: { _ in })
            .navigationTitle(editing == nil ? "New Automation" : "Edit Automation")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onClose)
                }
            }
        }
    }
}

// MARK: - Grid (at a glance)

/// The mirrored terminal grid: each arranged cell shows its live terminal (for
/// running workspaces), so several agents are visible at once; tap a cell's
/// header to open it full-screen. Grid membership is edited on the desktop app
/// and mirrors here read-only.
struct GridScreen: View {
    let controller: RemoteHostController
    /// One live attach per cell, keyed by cell id; reconciled against the
    /// mirrored grid + run states so removed/stopped cells tear down.
    @State private var sessions: [String: AttachSession] = [:]
    /// Pinch-to-zoom magnification of the whole grid: bigger tiles / fewer
    /// columns as you pinch in, an overview of smaller tiles as you pinch out.
    /// `zoom` tracks the live gesture; `zoomBase` is the committed value.
    /// (Phone layout only — the iPad fill layout is sized by the viewport.)
    @State private var zoom: CGFloat = 1
    @State private var zoomBase: CGFloat = 1
    /// iPad gets the desktop-stage behavior: tile the cells to FILL the
    /// detail area (4 cells = 4 big quarters) instead of fixed-height tiles.
    @Environment(\.horizontalSizeClass) private var hSize

    private var cells: [GridCell] { controller.gridStore.cells }

    private let baseCellHeight: CGFloat = 200
    private let baseMinWidth: CGFloat = 300
    private var cellHeight: CGFloat { baseCellHeight * zoom }

    var body: some View {
        // Memory saver on the server: what this screen shows stays up.
        screen.showsWorkspaces(Set(cells.map(\.profileID)), on: controller)
    }

    @ViewBuilder private var screen: some View {
        Group {
            if cells.isEmpty {
                ContentUnavailableView("No grid",
                    systemImage: "square.grid.2x2",
                    description: Text("Arrange a grid in the desktop app, or long-press a terminal tab and “Send to Grid.”"))
            } else if hSize == .regular {
                fillGrid
            } else {
                scrollGrid
            }
        }
        .navigationTitle("Grid")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { reconcile() }
        .onChange(of: cells.map(\.id)) { reconcile() }
        .onChange(of: controller.revision) { reconcile() }
        .onDisappear {
            sessions.values.forEach { $0.stop() }
            sessions = [:]
        }
    }

    /// Phone: fixed-height tiles in a scrolling adaptive grid, pinch to zoom.
    private var scrollGrid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: baseMinWidth * zoom,
                                                   maximum: 700), spacing: 12)],
                      spacing: 12) {
                ForEach(cells) { cell in cellView(cell, height: cellHeight) }
            }
            .padding(12)
        }
        .simultaneousGesture(
            MagnificationGesture()
                .onChanged { v in zoom = min(2.2, max(0.55, zoomBase * v)) }
                .onEnded { _ in zoomBase = zoom }
        )
    }

    /// iPad: pack rows × columns so the cells split the whole viewport — the
    /// same use-every-pixel behavior as the desktop grid stage. Falls back to
    /// the scrolling layout when so many cells would make the tiles unreadable.
    private var fillGrid: some View {
        GeometryReader { geo in
            let spacing: CGFloat = 12
            let inset: CGFloat = 12
            let (cols, rows) = Self.bestPacking(count: cells.count,
                                                in: geo.size)
            let w = (geo.size.width - inset * 2 - spacing * CGFloat(cols - 1)) / CGFloat(cols)
            let h = (geo.size.height - inset * 2 - spacing * CGFloat(rows - 1)) / CGFloat(rows)
            if h < 170 || w < 240 {
                scrollGrid
            } else {
                VStack(spacing: spacing) {
                    ForEach(0..<rows, id: \.self) { r in
                        HStack(spacing: spacing) {
                            ForEach(rowCells(r, cols: cols)) { cell in
                                // -34: the tile's header row + divider, so the
                                // terminal fills the rest of the tile exactly.
                                cellView(cell, height: h - 34)
                                    .frame(width: w)
                            }
                            // A ragged last row keeps its cells the same size,
                            // leading-aligned like the desktop stage.
                            if rowCells(r, cols: cols).count < cols { Spacer(minLength: 0) }
                        }
                    }
                }
                .padding(inset)
            }
        }
    }

    private func rowCells(_ row: Int, cols: Int) -> [GridCell] {
        let start = row * cols
        guard start < cells.count else { return [] }
        return Array(cells[start..<min(start + cols, cells.count)])
    }

    /// Choose the column count whose resulting tile shape is closest to a
    /// comfortable terminal aspect (~1.5:1), given the viewport.
    static func bestPacking(count: Int, in size: CGSize) -> (cols: Int, rows: Int) {
        guard count > 0, size.width > 0, size.height > 0 else { return (1, 1) }
        var best = (cols: 1, rows: count)
        var bestScore = CGFloat.infinity
        for cols in 1...count {
            let rows = Int(ceil(Double(count) / Double(cols)))
            let aspect = (size.width / CGFloat(cols)) / (size.height / CGFloat(rows))
            let score = abs(log(aspect / 1.5))
            if score < bestScore { bestScore = score; best = (cols, rows) }
        }
        return best
    }

    @ViewBuilder private func cellView(_ cell: GridCell, height: CGFloat) -> some View {
        let name = controller.profile(for: cell.profileID)?.name ?? "?"
        let accent = controller.profile(for: cell.profileID)?.color.hexInUI ?? "#888888"
        let state = controller.runState(for: cell.profileID)
        let running = state == .running || state == .booting
        let status = controller.tabsModel(for: cell.profileID)?.tabs
            .first { $0.index == cell.windowIndex }?.agentStatus
        // The whole tile is one tap target: the preview terminal is display
        // only (touches pass through), so tapping anywhere "focuses" it —
        // pushes the full workspace terminal for that window.
        NavigationLink {
            WorkspaceScreen(controller: controller, profileID: cell.profileID,
                            initialWindow: cell.windowIndex)
        } label: {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Circle().fill(Color(hex: accent)).frame(width: 8, height: 8)
                    Text(cell.label.isEmpty ? name : cell.label)
                        .font(.callout.weight(.medium)).lineLimit(1)
                    if let status { AgentStatusDot(status: status) }
                    Spacer()
                    Text(name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.caption2).foregroundStyle(.tertiary)
                }
                .padding(8)
                Divider()
                Group {
                    if running, let session = sessions[cell.id] {
                        // Preview font grows with the tile so a quarter-screen
                        // iPad cell reads comfortably, not like a thumbnail.
                        RemoteTerminalView(session: session, interactive: false,
                                           fixedFontSize: max(9, min(13, height / 34)))
                            .background(Color.black)
                    } else {
                        ZStack {
                            Color.platformControlBackground
                            VStack(spacing: 4) {
                                Image(systemName: running ? "hourglass" : "moon.zzz")
                                    .foregroundStyle(.secondary)
                                Text(running ? "Attaching…" : "Workspace off")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .frame(height: height)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(role: .destructive) {
                controller.gridStore.remove(id: cell.id)
                controller.pushGridLayout()
            } label: { Label("Remove from Grid", systemImage: "xmark") }
        }
        .overlay(RoundedRectangle(cornerRadius: 10)
            .strokeBorder(status == .needsInput ? Color.red : Color.primary.opacity(0.12),
                          lineWidth: status == .needsInput ? 2 : 1))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    /// Attach running cells, stop + drop cells that are gone or stopped.
    private func reconcile() {
        var next: [String: AttachSession] = [:]
        for cell in cells {
            let state = controller.runState(for: cell.profileID)
            guard state == .running || state == .booting else { continue }
            next[cell.id] = sessions[cell.id]
                ?? AttachSession(host: controller.host,
                                 vmID: cell.profileID.uuidString,
                                 windowIndex: cell.windowIndex)
        }
        for (id, s) in sessions where next[id] == nil { s.stop() }
        // Only reassign when the cell set actually changed, so a routine poll
        // doesn't churn @State (and re-mount the live terminals).
        if Set(next.keys) != Set(sessions.keys) { sessions = next }
    }
}
