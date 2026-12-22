import SwiftUI

/// Workspaces > Update Agents…: which agents and where, then how it goes.
struct AgentUpdateScreen: View {
    let flow: AgentUpdateFlow
    /// Whose workspaces: this Mac, or a server's name.
    let machine: String
    let close: () -> Void

    var body: some View {
        if let pick = flow.pick {
            AgentUpdatePicker(pick: pick, machine: machine, update: flow.update, close: close)
        } else {
            AgentUpdateView(model: flow.model, machine: machine, asking: flow.asking, retry: flow.retry, cancel: flow.stop, close: close)
        }
    }
}

private struct AgentUpdateHeader: View {
    let machine: String
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(NSLocalizedString("Update Agents", comment: "agent update window")).font(.system(size: 20, weight: .bold))
                Text(machine).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
            }
            Text(text).font(.system(size: 12)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 24).padding(.top, 34).padding(.bottom, 14)
    }
}

/// The choice before an update.
struct AgentUpdatePicker: View {
    let pick: AgentUpdatePick
    let machine: String
    let update: () -> Void
    let close: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            AgentUpdateHeader(machine: machine, text: NSLocalizedString("Running agents restart with their conversation as soon as they’re idle.", comment: "agent update"))
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    title(NSLocalizedString("Agents", comment: ""))
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 8)], spacing: 8) {
                        ForEach(pick.tools, id: \.self) { tool($0) }
                    }
                    HStack {
                        title(NSLocalizedString("Workspaces", comment: ""))
                        Spacer()
                        Button(pick.allOn ? NSLocalizedString("Deselect All", comment: "agent update") : NSLocalizedString("Select All", comment: "")) {
                            pick.setAll(!pick.allOn)
                        }
                        .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(Color.accentColor)
                        .disabled(!pick.rows.contains(where: pick.available))
                    }
                    .padding(.top, 10)
                    ForEach(pick.rows) { row($0) }
                }
                .padding(.horizontal, 24).padding(.bottom, 14)
            }
            Divider()
            HStack(spacing: 10) {
                Text(String(format: NSLocalizedString("%d of %d workspaces", comment: "agent update progress"), pick.chosenRows.count, pick.rows.count))
                    .font(.system(size: 12)).monospacedDigit().foregroundStyle(.secondary)
                Spacer()
                Button(NSLocalizedString("Cancel", comment: ""), action: close).keyboardShortcut(.cancelAction)
                Button(NSLocalizedString("Update", comment: "agent update"), action: update)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(pick.chosenRows.isEmpty)
            }
            .controlSize(.large)
            .padding(.horizontal, 24).padding(.vertical, 14)
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 380)
        #endif
        .background(Color.platformWindowBackground)
    }

    private func title(_ s: String) -> some View {
        Text(s).font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
    }

    private func check(_ on: Bool) -> some View {
        Image(systemName: on ? "checkmark.circle.fill" : "circle")
            .font(.system(size: 15)).foregroundStyle(on ? Color.accentColor : Color.secondary.opacity(0.6))
    }

    private func tool(_ t: Profile.Tool) -> some View {
        let on = !pick.skippedTools.contains(t)
        return Button { pick.toggle(t) } label: {
            HStack(spacing: 8) {
                AgentAvatar(tool: t, size: 18)
                Text(t.displayName).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                Spacer(minLength: 4)
                check(on)
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(BoardPanel())
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func row(_ r: AgentUpdateModel.Row) -> some View {
        let on = pick.isOn(r), can = pick.available(r)
        return Button { pick.toggle(r) } label: {
            HStack(spacing: 10) {
                check(on)
                Circle().fill(Color(hex: r.accentHex)).frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 2) {
                    Text(r.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    if let s = Self.state(r) { Text(s).font(.system(size: 11)).foregroundStyle(.secondary) }
                }
                Spacer(minLength: 8)
                HStack(spacing: 4) {
                    ForEach(r.agents) { a in
                        AgentAvatar(tool: a.tool, size: 18).opacity(on && !pick.skippedTools.contains(a.tool) ? 1 : 0.3)
                            .accessibilityLabel(a.tool.displayName)
                    }
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(BoardPanel())
        .opacity(can ? 1 : 0.55)
        .disabled(!can)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    static func state(_ r: AgentUpdateModel.Row) -> String? {
        switch r.power {
        case .on: return nil
        case .off, .suspended: return NSLocalizedString("Started for the update, then put back", comment: "agent update; a workspace that is off or suspended")
        case .offline: return NSLocalizedString("Not connected", comment: "")
        }
    }
}

/// Each workspace's agents, reinstalled and restarted.
struct AgentUpdateView: View {
    @Bindable var model: AgentUpdateModel
    let machine: String
    var asking = false
    let retry: () -> Void
    let cancel: () -> Void
    let close: () -> Void

    private var failed: [UUID] { model.rows.filter(\.failed).map(\.id) }
    private var finished: Int {
        model.rows.filter { r in
            switch r.phase { case .finished, .failed, .skipped: return true; default: return false }
        }.count
    }

    var body: some View {
        VStack(spacing: 0) {
            AgentUpdateHeader(machine: machine, text: NSLocalizedString("Running agents restart with their conversation as soon as they’re idle.", comment: "agent update"))
            if asking {
                ProgressView().controlSize(.small).padding(.top, 40)
            } else {
                ProgressView(value: Double(finished), total: Double(max(model.rows.count, 1)))
                    .progressViewStyle(.linear).padding(.horizontal, 24)
            }
            if let note = model.note {
                Label(note, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 12)).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 24).padding(.top, 10)
            }
            ScrollView {
                LazyVStack(spacing: 8) { ForEach(asking ? [] : model.rows) { AgentUpdateRow(row: $0) } }
                    .padding(.horizontal, 24).padding(.vertical, 14)
            }
            Divider()
            HStack(spacing: 10) {
                Text(asking ? "" : String(format: NSLocalizedString("%d of %d workspaces", comment: "agent update progress"), finished, model.rows.count))
                    .font(.system(size: 12)).monospacedDigit().foregroundStyle(.secondary)
                Spacer()
                if model.running {
                    Button(NSLocalizedString("Stop", comment: "agent update"), action: cancel)
                        .disabled(model.cancelled)
                        .help(NSLocalizedString("Finish the agent being installed, then stop.", comment: "agent update"))
                } else if !asking, !failed.isEmpty || model.note != nil {
                    Button(NSLocalizedString("Try Again", comment: "agent update")) { retry() }
                }
                Button(model.running ? NSLocalizedString("Hide", comment: "agent update") : NSLocalizedString("Done", comment: "machine agents"),
                       action: close)
                    .keyboardShortcut(.defaultAction)
            }
            .controlSize(.large)
            .padding(.horizontal, 24).padding(.vertical, 14)
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 380)
        #endif
        .background(Color.platformWindowBackground)
    }
}

private struct AgentUpdateRow: View {
    let row: AgentUpdateModel.Row
    static let manualWhy = NSLocalizedString("These agents don’t say when they’re idle on this machine, so they keep their old version until you restart them.", comment: "agent update")

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle().fill(Color(hex: row.accentHex)).frame(width: 8, height: 8)
                Text(row.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 8)
                Text(status).font(.system(size: 11.5)).foregroundStyle(statusTint)
                    .help(row.manual > 0 ? Self.manualWhy : "")
                    .multilineTextAlignment(.trailing)
                if busy { ProgressView().controlSize(.mini) }
            }
            #if !os(macOS)   // no pointer to show the tooltip
            if row.manual > 0 {
                Text(Self.manualWhy).font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            #endif
            ForEach(row.agents) { a in
                HStack(spacing: 8) {
                    AgentAvatar(tool: a.tool, size: 18)
                    Text(a.tool.displayName).font(.system(size: 12))
                    Spacer(minLength: 8)
                    agent(a)
                }
            }
        }
        .padding(12)
        .modifier(BoardPanel())
    }

    @ViewBuilder private func agent(_ a: AgentUpdateModel.AgentRow) -> some View {
        switch a.phase {
        case .waiting: EmptyView()
        case .updating: Text(NSLocalizedString("Installing…", comment: "machine agents")).font(.system(size: 11.5)).foregroundStyle(.secondary)
        case .done(let before, let after):
            Text(before == nil || before == after ? after : "\(before ?? "") → \(after)")
                .font(.system(size: 11.5)).monospacedDigit()
                .foregroundStyle(before == after ? .secondary : .primary)
        case .failed(let why):
            Text(why).font(.system(size: 11.5)).foregroundStyle(.red).lineLimit(2).help(why)
        }
    }

    private var busy: Bool {
        switch row.phase { case .starting, .updating: return true; default: return false }
    }

    private var statusTint: Color {
        if case .failed = row.phase { return .red }
        return .secondary
    }

    private var status: String {
        switch row.phase {
        case .queued: return NSLocalizedString("Waiting", comment: "agent update")
        case .starting: return NSLocalizedString("Starting the workspace…", comment: "agent update")
        case .updating: return NSLocalizedString("Updating…", comment: "agent update")
        case .skipped: return NSLocalizedString("Skipped", comment: "agent update")
        case .failed(let why): return why
        case .restarting, .finished:
            if row.pending > 0 {
                return String(format: NSLocalizedString("Restarts when idle: %d", comment: "agent update; %d = agents"), row.pending)
            }
            if row.manual > 0 {
                return String(format: NSLocalizedString("Restart yourself: %d", comment: "agent update; %d = agents"), row.manual)
            }
            return row.restarted > 0
                ? String(format: NSLocalizedString("Restarted: %d", comment: "agent update; %d = agents"), row.restarted)
                : NSLocalizedString("Updated", comment: "agent update")
        }
    }
}

#if os(macOS)
extension ACAppDelegate: AgentUpdateHost {
    func agentUpdateMachines() -> [AttachedMachine] {
        attachedMachines.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    func agentUpdateTargets() -> [Profile] {
        profiles.filter { !store.isEphemeral($0) && attachedMachines[$0.id] == nil && runningSessions[$0.id]?.kubeClusterID == nil }
    }
    func agentUpdateIsUp(_ id: Profile.ID) -> Bool { runningSessions[id] != nil }
    func agentUpdateReadyTools(_ p: Profile) -> [Profile.Tool] { readyToolSpecs(for: p).map(\.tool) }
    func agentUpdateStop(_ id: Profile.ID, suspend: Bool) async {
        _ = await stopSession(id, action: suspend ? .suspend : .shutdown)
    }
}

/// The window over one machine's update: closing it leaves the update running.
@MainActor
final class AgentUpdateWindow: NSWindowController, NSWindowDelegate {
    /// Offer the choice (or show the update under way).
    let begin: () -> Void
    private let onClose: () -> Void

    convenience init(updater: AgentUpdater) {
        self.init(machine: LocalMachineHost.displayName, flow: AgentUpdateFlow(
            model: updater.model, machine: "local",
            plan: { let rows = await updater.plan(); return updater.model.running ? nil : rows },
            begin: { updater.start($0, tools: Set($1)) }, stop: { updater.cancel() }), onClose: {})
    }

    convenience init(remote: RemoteAgentUpdate, host: RemoteHost, onClose: @escaping () -> Void) {
        self.init(machine: host.name, flow: remote.flow(host), onClose: { remote.stopWatching(); onClose() })
    }

    private init(machine: String, flow: AgentUpdateFlow, onClose: @escaping () -> Void) {
        begin = { flow.open() }
        self.onClose = onClose
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 600),
                              styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.title = NSLocalizedString("Update Agents", comment: "agent update window") + " – " + machine
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        window.contentView = NSHostingView(rootView: AgentUpdateScreen(
            flow: flow, machine: machine,
            close: { [weak window] in window?.performClose(nil) }))
        window.center()
    }
    required init?(coder: NSCoder) { fatalError() }

    func windowWillClose(_ notification: Notification) { onClose() }
}

extension ACAppDelegate {
    /// The choice (or the update under way), on the machine whose window is
    /// in front.
    @objc func updateAgentsAction(_ sender: Any?) {
        if let w = keyAgentUpdateWindow { w.begin(); return }
        updateAgents(on: keyRemoteWindow)
    }

    /// The update window in front, if one is: the menu means its machine.
    var keyAgentUpdateWindow: AgentUpdateWindow? { NSApp.keyWindow?.windowController as? AgentUpdateWindow }

    /// `remote`'s workspaces, or this Mac's (nil).
    func updateAgents(on remote: RemoteHostWindow?) {
        guard remote != nil || !ClientOnlyMode.isOn else { return }
        let w: AgentUpdateWindow
        if let host = remote?.controller.host {
            w = remoteAgentUpdateWindows[host.id] ?? AgentUpdateWindow(
                remote: RemoteAgentUpdate(host: host), host: host,
                onClose: { [weak self] in self?.remoteAgentUpdateWindows[host.id] = nil })
            remoteAgentUpdateWindows[host.id] = w
        } else {
            w = agentUpdateWindow ?? AgentUpdateWindow(updater: agentUpdater)
            agentUpdateWindow = w
        }
        w.begin()
        w.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

/// Demo rows (`__shot-ui agent-update`, `agent-update-pick`).
enum AgentUpdatePreview {
    @MainActor static var picker: AnyView {
        func row(_ name: String, _ hex: String, _ tools: [Profile.Tool], _ power: AgentUpdateModel.Row.Power = .on) -> AgentUpdateModel.Row {
            .init(id: UUID(), name: name, accentHex: hex, agents: tools.map { .init(tool: $0) }, power: power)
        }
        let rows = [row("Platform", "#3B82F6", [.claude, .codex]), row("Payments", "#10B981", [.claude]),
                    row("Research", "#F59E0B", [.claude, .kimi], .suspended), row("Website", "#EC4899", [.codex]),
                    row("studio-native", "#5E8BDE", [.claude]), row("office-pc", "#8B5CF6", [.claude, .codex], .offline)]
        let pick = AgentUpdatePick(rows: rows, machine: "preview", defaults: UserDefaults(suiteName: "io.bromure.preview") ?? .standard)
        if !pick.skippedTools.contains(.kimi) { pick.toggle(.kimi) }
        if pick.isOn(rows[1]) { pick.toggle(rows[1]) }
        return AnyView(AgentUpdatePicker(pick: pick, machine: LocalMachineHost.displayName, update: {}, close: {}))
    }

    @MainActor static var view: AnyView {
        let m = AgentUpdateModel()
        m.running = true
        m.rows = [
            .init(id: UUID(), name: "Platform", accentHex: "#3B82F6", phase: .finished,
                  agents: [.init(tool: .claude, phase: .done(before: "2.1.340", after: "2.1.353")),
                           .init(tool: .codex, phase: .done(before: "0.98.0", after: "0.98.0"))], restarted: 3),
            .init(id: UUID(), name: "Payments", accentHex: "#10B981", phase: .restarting,
                  agents: [.init(tool: .claude, phase: .done(before: "2.1.340", after: "2.1.353"))], restarted: 1, pending: 2),
            .init(id: UUID(), name: "Research", accentHex: "#F59E0B", phase: .updating,
                  agents: [.init(tool: .claude, phase: .updating), .init(tool: .kimi)]),
            .init(id: UUID(), name: "Website", accentHex: "#EC4899"),
            .init(id: UUID(), name: "studio-native", accentHex: "#5E8BDE", phase: .finished,
                  agents: [.init(tool: .claude, phase: .done(before: "2.1.340", after: "2.1.353"))], restarted: 1, manual: 1),
        ]
        return AnyView(AgentUpdateView(model: m, machine: LocalMachineHost.displayName, retry: {}, cancel: {}, close: {}))
    }
}
#endif
