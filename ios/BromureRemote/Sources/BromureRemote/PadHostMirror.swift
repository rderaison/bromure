import SwiftUI

// MARK: - iPad host mirror
//
// The iPad counterpart of the macOS `RemoteHostWindow`: a persistent sidebar
// (boards + machines, like the desktop's SessionSidebar) with the selected
// board / workspace filling the detail column. The same `RemoteHostController`
// mirror drives everything; the detail column hosts the same content views the
// iPhone pushes onto its stack (WorkspaceScreen, the kanbans, the grid).

/// What the detail column is showing.
enum PadSelection: Hashable {
    /// The decisions inbox: the desktop window's home.
    case inbox
    case coding
    case automations
    case grid
    case workspace(Profile.ID)
    /// Sessions-first (a server that reports agent sessions).
    case session(UUID)
    case newSession
    /// A room of sessions (its grid).
    case room(UUID)
    /// The new-session composer, the session joining a room.
    case newSessionInRoom(UUID)
}

struct PadHostMirror: View {
    let controller: RemoteHostController
    let host: RemoteHost
    /// A notification tap's target — selected once the mirror knows about it.
    let openWorkspace: WorkspaceDeepLink?
    /// Back to the server list (the sidebar's "Servers" button).
    let onClose: () -> Void
    /// What the detail column shows. Owned by RootView and shared with the
    /// iPhone layout, so an iPhone Duo unfolding (compact → regular) opens
    /// on what the folded phone was showing, and folding goes back to it.
    @Binding var selection: PadSelection?
    @State private var workspaceEdit: WorkspaceEdit?
    @State private var didDeepLink = false
    /// The tmux window a deep-linked workspace should open on (cleared after
    /// the workspace screen consumes it via `initialWindow`).
    @State private var deepLinkWindow: Int?
    /// Sessions-first: once the mirror reports sessions, the column opens on
    /// the one that needs you (or the new-session composer) — same as the
    /// desktop — instead of an empty "Select a workspace".
    @State private var didPickInitialSession = false
    /// The split view's width: under an iPad mini's it's an unfolded iPhone
    /// Duo, which gets a slimmer sidebar and one-up rooms.
    @State private var width: CGFloat = 0
    /// The Virtual Machines caret, shared with the iPhone list.
    @AppStorage("machines.vmExpanded") private var machinesExpanded = false
    /// The Native Machines caret, shared with the iPhone list.
    @AppStorage("machines.nativeExpanded") private var nativeExpanded = false
    private var narrow: Bool { width > 0 && width < PadHostMirror.narrowWidth }
    /// An iPad mini's portrait width; anything narrower in the regular size
    /// class is a foldable's inner screen.
    static let narrowWidth: CGFloat = 744

    var body: some View {
        NavigationSplitView {
            sidebar
                // 30% under the stock sidebar (320 pt): the detail column
                // is where the conversation is.
                .modifier(SidebarWidth(ideal: narrow ? 224 : nil))
        } detail: {
            NavigationStack { detail }
        }
        .navigationSplitViewStyle(.balanced)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { width = $0 }
        .environment(\.narrowRegular, narrow)
        .onAppear {
            controller.start()   // idempotent, same as the iPhone mirror
            AppBadge.set(waitingCount)
            routeInbox()
            tryDeepLink()
        }
        .onChange(of: waitingCount) { _, count in AppBadge.set(count) }
        .onChange(of: controller.revision) { tryDeepLink(); pickInitialSession() }
        // Foreground snap-back: after a long absence the P2P path is almost
        // certainly dead — drop it so the next dial re-establishes fresh.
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

    // MARK: Sidebar

    private var sidebar: some View {
        List(selection: $selection) {
            if !controller.connected {
                Section {
                    Label(controller.hasSnapshot ? "Reconnecting…" : "Connecting…",
                          systemImage: "wifi.exclamationmark")
                        .foregroundStyle(.orange)
                }
            }

            // Sessions-first, as on the desktop: New session, then the
            // boards, then the sessions — the machines below them.
            if controller.supportsSessions {
                Section { inboxRow }
                PadSessionSections(controller: controller,
                                   onOpen: { selection = .session($0) },
                                   onOpenRoom: { selection = .room($0) },
                                   onNewInRoom: { selection = .newSessionInRoom($0) }) {
                    boardRows
                }
            } else {
                Section("Boards") { boardRows }
            }

            machinesSection
            nativeSection
        }
        .listStyle(.sidebar)
        .navigationTitle(host.name.isEmpty ? host.address : host.name)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button {
                    onClose()
                } label: {
                    Label("Servers", systemImage: "chevron.backward")
                        .labelStyle(.titleAndIcon)
                }
                .accessibilityLabel("Back to servers")
            }
            ToolbarItem(placement: .primaryAction) { AgentUpdateMenu(host: host) }
            ToolbarItem(placement: .primaryAction) {
                Button { workspaceEdit = .new } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("New workspace")
            }
        }
    }

    /// One row, as the desktop sidebar's: its badge counts what waits on
    /// the user, else what just finished.
    private var inboxRow: some View {
        let model = MobileInbox.of(controller).model
        let asks = model.askCount, n = asks > 0 ? asks : model.freshCount
        return Label {
            HStack {
                Text("Inbox")
                Spacer()
                if n > 0 {
                    Text("\(n)")
                        .font(.footnote.weight(.bold)).monospacedDigit()
                        .padding(.horizontal, 7).padding(.vertical, 1)
                        .background(Capsule().fill(asks > 0 ? Color.accentColor : Color.secondary.opacity(0.18)))
                        .foregroundStyle(asks > 0 ? Color.white : Color.secondary)
                }
            }
        } icon: {
            Image(systemName: "tray.full")
        }
        .tag(PadSelection.inbox)
    }

    /// The inbox's "Open session" and a task's message: the detail column.
    private func routeInbox() {
        let inbox = MobileInbox.of(controller)
        // The binding alone: `selection = ...` is self, this view and its
        // controller, kept by the inbox (Finding CWE-401).
        let selection = $selection
        inbox.openSession = { selection.wrappedValue = .session($0) }
        inbox.openTasks = { selection.wrappedValue = .coding }
    }

    @ViewBuilder private var boardRows: some View {
        boardRow(.coding, "Coding Tasks", icon: "checklist", tint: .blue,
                 count: controller.taskStore.tasks.count)
        boardRow(.automations, "Automations", icon: "bolt.badge.clock.fill", tint: .orange,
                 count: controller.automationStore.automations.count)
    }

    /// The workspaces — VMs — with the Grid of their terminals, apart from
    /// the native machines (the desktop sidebar's "Virtual Machines").
    private var vmRows: [SessionListModel.ProfileRow] {
        controller.listModel.profileRows.filter { !controller.listModel.machineIDs.contains($0.id) }
    }

    /// Plain Macs attached through Bromure Sidecar: their agents run
    /// unsandboxed, so they're listed apart from the VMs, as on the desktop.
    private var nativeRows: [SessionListModel.ProfileRow] {
        controller.listModel.profileRows.filter { controller.listModel.machineIDs.contains($0.id) }
    }

    private var machinesSection: some View {
        // Folded away by default, as on the desktop: sessions first.
        Section(isExpanded: $machinesExpanded) {
            boardRow(.grid, "Grid", icon: "square.grid.2x2.fill", tint: .purple,
                     count: controller.gridStore.cells.count)
            if vmRows.isEmpty {
                Text(controller.hasSnapshot ? "No workspaces on this server."
                                            : "Loading workspaces…")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                ForEach(vmRows) { row in
                    workspaceRow(row)
                        .tag(PadSelection.workspace(row.id))
                        .contextMenu { workspaceMenu(row) }
                }
            }
            // The desktop sidebar closes the list with its "+" row; same
            // affordance here (the toolbar "+" stays for muscle memory).
            Button {
                workspaceEdit = .new
            } label: {
                Label("New Workspace…", systemImage: "plus")
                    .foregroundStyle(.tint)
            }
            .buttonStyle(.plain)
        } header: {
            machinesHeader("Virtual Machines", running: runningCount(vmRows))
        }
    }

    @ViewBuilder private var nativeSection: some View {
        let rows = nativeRows
        if !rows.isEmpty {
            // Folded away by default, like the Virtual Machines.
            Section(isExpanded: $nativeExpanded) {
                ForEach(rows) { row in
                    workspaceRow(row, native: true)
                        .tag(PadSelection.workspace(row.id))
                        .contextMenu { nativeMenu(row) }
                }
            } header: {
                machinesHeader("Native Machines", running: runningCount(rows))
            }
        }
    }

    private func machinesHeader(_ title: LocalizedStringKey, running: Int) -> some View {
        HStack {
            Text(title)
            Spacer()
            if running > 0 {
                Text("\(running) running")
                    .font(.caption2).foregroundStyle(.secondary)
                    .textCase(nil)
            }
        }
    }

    private func runningCount(_ rows: [SessionListModel.ProfileRow]) -> Int {
        rows.filter { $0.state == .running }.count
    }

    private func boardRow(_ sel: PadSelection, _ title: String,
                          icon: String, tint: Color, count: Int) -> some View {
        Label {
            HStack {
                Text(title)
                Spacer()
                if count > 0 {
                    Text("\(count)")
                        .font(.footnote.weight(.semibold)).monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
        } icon: {
            Image(systemName: icon).foregroundStyle(tint)
        }
        .tag(sel)
    }

    private func workspaceRow(_ row: SessionListModel.ProfileRow, native: Bool = false) -> some View {
        let accent = Color(hex: row.accentHex)
        let waiting = waitingWindows(row.id).count
        return Label {
            HStack(spacing: 6) {
                Text(row.name).lineLimit(1)
                Spacer()
                if row.compromised {
                    Image(systemName: "exclamationmark.shield.fill").foregroundStyle(.red)
                }
                if waiting > 0 {
                    Text("\(waiting)")
                        .font(.caption2.weight(.bold))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Color.red))
                        .foregroundStyle(.white)
                        .accessibilityLabel("\(waiting) agents need input")
                } else {
                    stateDot(row.state)
                }
            }
        } icon: {
            Image(systemName: native ? "desktopcomputer" : "cpu").foregroundStyle(accent)
        }
    }

    @ViewBuilder private func workspaceMenu(_ row: SessionListModel.ProfileRow) -> some View {
        Button {
            workspaceEdit = .existing(row.id)
        } label: { Label("Workspace Settings…", systemImage: "gearshape") }
        Divider()
        switch row.state {
        case .running, .booting:
            Button { controller.newTab(row.id) } label: {
                Label("New Terminal", systemImage: "plus.rectangle.on.rectangle")
            }
            Button { controller.suspendWorkspace(row.id) } label: {
                Label("Suspend", systemImage: "pause.circle")
            }
            Button { controller.restartWorkspace(row.id) } label: {
                Label("Reboot", systemImage: "arrow.clockwise.circle")
            }
            Button(role: .destructive) { controller.shutdownWorkspace(row.id) } label: {
                Label("Shut Down", systemImage: "power")
            }
        case .suspended, .off:
            Button { controller.startWorkspace(row.id) } label: {
                Label("Start", systemImage: "play.circle")
            }
        }
    }

    /// A native machine is a Mac, not a VM: no settings, boot or suspend —
    /// only a terminal on it while it's attached.
    @ViewBuilder private func nativeMenu(_ row: SessionListModel.ProfileRow) -> some View {
        if row.state == .running {
            Button { controller.newTab(row.id) } label: {
                Label("New Terminal", systemImage: "plus.rectangle.on.rectangle")
            }
        }
    }

    @ViewBuilder private func stateDot(_ s: SessionListModel.RunState) -> some View {
        switch s {
        case .running:   PulsingDot(color: .green, active: true)
        case .booting:   PulsingDot(color: .orange, active: true)
        case .suspended: PulsingDot(color: .yellow, active: false)
        case .off:       PulsingDot(color: .secondary, active: false)
        }
    }

    // MARK: Detail

    @ViewBuilder private var detail: some View {
        switch selection {
        case .inbox:
            MobileInboxScreen(controller: controller)
        case .coding:
            CodingBoardScreen(controller: controller)
        case .automations:
            AutomationsBoardScreen(controller: controller)
        case .grid:
            #if os(visionOS)
            VisionGridScreen(controller: controller)
            #else
            GridScreen(controller: controller)
            #endif
        case .workspace(let id):
            // .id() forces a fresh screen per workspace — its @StateObject
            // browser bridge and session caches are keyed to the profile at
            // init and must not survive a sidebar switch.
            WorkspaceScreen(controller: controller, profileID: id,
                            initialWindow: consumeDeepLinkWindow(id))
                .id(id)
        case .session(let id):
            MobileSessionScreen(controller: controller, sessionID: id,
                                onForget: { selection = .newSession },
                                onOpen: { selection = .session($0) })
                .id(id)
        case .room(let id):
            MobileRoomScreen(controller: controller, roomID: id,
                             onOpenSession: { selection = .session($0) },
                             onNewSession: { selection = .newSessionInRoom($0) },
                             onGone: { selection = .newSession })
                .id(id)
        case .newSessionInRoom(let rid):
            MobileNewSessionScreen(controller: controller,
                                   onStarted: { _ in selection = .room(rid) },
                                   onCancel: { selection = .room(rid) },
                                   room: rid)
        case .newSession:
            MobileNewSessionScreen(controller: controller,
                                   onStarted: { selection = .session($0) },
                                   onCancel: {
                                       if let s = SessionHome.initialSession(in: controller.sessionStore,
                                                                             model: controller.listModel,
                                                                             remembered: nil) {
                                           selection = .session(s.id)
                                       }
                                   })
        case nil:
            if controller.supportsSessions {
                ContentUnavailableView("Select a session",
                    systemImage: "bubble.left.and.bubble.right",
                    description: Text("Pick a session from the sidebar, or start a new one."))
            } else {
                ContentUnavailableView("Select a workspace",
                    systemImage: "cpu",
                    description: Text("Pick a workspace or a board from the sidebar."))
            }
        }
    }

    /// The desktop opens on the session that needs you; so does the pad.
    private func pickInitialSession() {
        guard !didPickInitialSession, controller.supportsSessions, controller.hasSnapshot,
              selection == nil, openWorkspace == nil
        else { return }
        didPickInitialSession = true
        #if DEBUG
        // Headless screenshot runs — same hooks as the phone's HostMirrorScreen.
        let env = ProcessInfo.processInfo.environment
        if let id = env["BROMURE_DEBUG_OPEN_SESSION"].flatMap(UUID.init(uuidString:)),
           controller.sessionStore.session(id) != nil {
            selection = .session(id); return
        }
        if let id = env["BROMURE_DEBUG_OPEN_ROOM"].flatMap(UUID.init(uuidString:)),
           controller.roomStore.room(id) != nil {
            selection = .room(id); return
        }
        if env["BROMURE_DEBUG_NEW_SESSION"] == "1" { selection = .newSession; return }
        if let board = env["BROMURE_DEBUG_OPEN_BOARD"] {
            selection = board == "automations" ? .automations : board == "inbox" ? .inbox : .coding; return
        }
        #endif
        // The desktop's home: the inbox, once there's a workspace for an
        // agent to work in.
        if !controller.profiles.isEmpty {
            selection = .inbox
        } else if let s = SessionHome.initialSession(in: controller.sessionStore,
                                              model: controller.listModel, remembered: nil) {
            selection = .session(s.id)
        } else {
            selection = .newSession
        }
    }

    // MARK: Waiting agents / deep link

    /// Tab indices of agents paused on a question for one workspace.
    private func waitingWindows(_ id: Profile.ID) -> [Int] {
        controller.tabsModel(for: id)?.tabs
            .filter { $0.agentStatus == .needsInput }
            .map(\.index) ?? []
    }

    private var waitingCount: Int {
        controller.listModel.entries.reduce(0) { acc, entry in
            acc + entry.model.tabs.filter { $0.agentStatus == .needsInput }.count
        }
    }

    /// Select the deep-linked workspace the moment the mirror knows it exists.
    private func tryDeepLink() {
        guard !didDeepLink, let target = openWorkspace,
              controller.listModel.profileRows.contains(where: { $0.id == target.profileID })
        else { return }
        didDeepLink = true
        deepLinkWindow = target.window
        selection = .workspace(target.profileID)
    }

    /// Hand the pending deep-link window to its workspace exactly once.
    private func consumeDeepLinkWindow(_ id: Profile.ID) -> Int? {
        guard didDeepLink, let target = openWorkspace, target.profileID == id else { return nil }
        return deepLinkWindow
    }

    // Decision prompts: `.decisionPrompts(controller)` above — the same
    // multi-button alert as the iPhone mirror (HostMirrorScreen.swift).
}

/// A fixed sidebar width when `ideal` is set; the system's otherwise.
private struct SidebarWidth: ViewModifier {
    let ideal: CGFloat?
    func body(content: Content) -> some View {
        if let ideal {
            content.navigationSplitViewColumnWidth(min: ideal - 24, ideal: ideal, max: ideal + 40)
        } else {
            content
        }
    }
}

extension EnvironmentValues {
    /// Regular width, but narrower than an iPad mini: an unfolded iPhone
    /// Duo. Set by PadHostMirror; layouts that assume iPad room tighten up.
    @Entry var narrowRegular: Bool = false
}
