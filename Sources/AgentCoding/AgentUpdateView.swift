#if os(macOS)
import AppKit
import SwiftUI

/// Workspaces > Update Agents: each workspace's agents, reinstalled and restarted.
struct AgentUpdateView: View {
    @Bindable var model: AgentUpdateModel
    /// Whose workspaces: this Mac, or a server's name.
    let machine: String
    let retry: ([UUID]?) -> Void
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
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(NSLocalizedString("Update Agents", comment: "agent update window")).font(.system(size: 20, weight: .bold))
                    Text(machine).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
                }
                Text(NSLocalizedString("Every workspace gets the latest agents. Running ones restart with their conversation as soon as they’re idle.", comment: "agent update"))
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 24).padding(.top, 34).padding(.bottom, 14)
            ProgressView(value: Double(finished), total: Double(max(model.rows.count, 1)))
                .progressViewStyle(.linear).padding(.horizontal, 24)
            if let note = model.note {
                Label(note, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 12)).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 24).padding(.top, 10)
            }
            ScrollView {
                LazyVStack(spacing: 8) { ForEach(model.rows) { AgentUpdateRow(row: $0) } }
                    .padding(.horizontal, 24).padding(.vertical, 14)
            }
            Divider()
            HStack(spacing: 10) {
                Text(String(format: NSLocalizedString("%d of %d workspaces", comment: "agent update progress"), finished, model.rows.count))
                    .font(.system(size: 12)).monospacedDigit().foregroundStyle(.secondary)
                Spacer()
                if model.running {
                    Button(NSLocalizedString("Stop", comment: "agent update"), action: cancel)
                        .disabled(model.cancelled)
                        .help(NSLocalizedString("Finish the agent being installed, then stop.", comment: "agent update"))
                } else if !failed.isEmpty || (model.rows.isEmpty && model.note != nil) {
                    Button(NSLocalizedString("Try Again", comment: "agent update")) { retry(failed.isEmpty ? nil : failed) }
                }
                Button(model.running ? NSLocalizedString("Hide", comment: "agent update") : NSLocalizedString("Done", comment: "machine agents"),
                       action: close)
                    .keyboardShortcut(.defaultAction)
            }
            .controlSize(.large)
            .padding(.horizontal, 24).padding(.vertical, 14)
        }
        .frame(minWidth: 480, minHeight: 380)
        .background(Color.platformWindowBackground)
    }
}

private struct AgentUpdateRow: View {
    let row: AgentUpdateModel.Row

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle().fill(Color(hex: row.accentHex)).frame(width: 8, height: 8)
                Text(row.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 8)
                Text(status).font(.system(size: 11.5)).foregroundStyle(statusTint)
                    .multilineTextAlignment(.trailing)
                if busy { ProgressView().controlSize(.mini) }
            }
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
            return row.restarted > 0
                ? String(format: NSLocalizedString("Restarted: %d", comment: "agent update; %d = agents"), row.restarted)
                : NSLocalizedString("Updated", comment: "agent update")
        }
    }
}

extension ACAppDelegate: AgentUpdateHost {
    func agentUpdateTargets() -> [Profile] {
        profiles.filter { !store.isEphemeral($0) && attachedMachines[$0.id] == nil && runningSessions[$0.id]?.kubeClusterID == nil }
    }
    func agentUpdateIsUp(_ id: Profile.ID) -> Bool { runningSessions[id] != nil }
    func agentUpdateReadyTools(_ p: Profile) -> [Profile.Tool] { readyToolSpecs(for: p).map(\.tool) }
    func agentUpdateStop(_ id: Profile.ID, suspend: Bool) async {
        _ = await stopSession(id, action: suspend ? .suspend : .shutdown)
    }
}

/// A server's update, run there and followed from here.
@MainActor
final class RemoteAgentUpdate {
    typealias Send = @Sendable ([String: Any]) async -> (status: Int, json: [String: Any])?

    let model = AgentUpdateModel()
    private let name: String
    private let send: Send
    private let every: UInt64
    private var poll: Task<Void, Never>?
    /// Commands sent: a status asked for before the last one says nothing of it.
    private var generation = 0

    init(name: String, every seconds: Double = 2, send: @escaping Send) {
        self.name = name
        self.every = UInt64(seconds * 1_000_000_000)
        self.send = send
    }

    convenience init(host: RemoteHost) {
        self.init(name: host.name) { body in
            guard let data = try? JSONSerialization.data(withJSONObject: body) else { return nil }
            return await Task.detached { () -> (status: Int, json: [String: Any])? in
                let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                return (try? RemoteTransport.client(for: host).request("POST", "/agent-update", body: body)).map { ($0.status, $0.json) }
            }.value
        }
    }

    deinit { poll?.cancel() }

    func start(_ ids: [UUID]? = nil) {
        var body: [String: Any] = ["action": "start"]
        if let ids { body["workspaces"] = ids.map(\.uuidString) }
        command(body)
    }
    func cancel() { command(["action": "stop"]) }
    /// The window closed: the update carries on there, unwatched.
    func stopWatching() { poll?.cancel(); poll = nil; generation += 1 }

    private func command(_ body: [String: Any]) {
        generation += 1
        let mine = generation
        Task {
            let answer = await send(body)
            guard mine == generation else { return }
            show(answer)
            watch()
        }
    }

    private func show(_ answer: (status: Int, json: [String: Any])?) {
        guard let answer else {
            // Unanswered, a start may still have been taken: Try Again asks
            // for the same one.
            model.note = String(format: model.running
                ? NSLocalizedString("%@ isn’t answering. Its update carries on.", comment: "agent update; %@ = a server's name")
                : NSLocalizedString("%@ didn’t answer. Try again in a moment.", comment: ""), name)
            return
        }
        if answer.status == 200, model.apply(answer.json) { model.note = nil; return }
        model.running = false
        model.note = answer.status == 404
            ? String(format: NSLocalizedString("Update Bromure on %@ first: it can’t update agents from here yet.", comment: "agent update; %@ = a server's name"), name)
            : answer.json["error"] as? String
                ?? String(format: NSLocalizedString("%@ didn’t answer. Try again in a moment.", comment: ""), name)
    }

    private var unsettled: Bool { model.running || model.rows.contains { $0.pending > 0 } }

    private func watch() {
        guard poll == nil, unsettled else { return }
        poll = Task { [weak self, every] in
            while let self, self.unsettled {
                let asked = self.generation, send = self.send
                let answer = await send(["action": "status"])
                if Task.isCancelled { return }
                if asked == self.generation { self.show(answer) }
                try? await Task.sleep(nanoseconds: every)
                if Task.isCancelled { return }
            }
            self?.poll = nil
        }
    }
}

/// The window over one machine's update: closing it leaves the update running.
@MainActor
final class AgentUpdateWindow: NSWindowController, NSWindowDelegate {
    /// Update that machine's workspaces (or show the update under way).
    let begin: () -> Void
    private let onClose: () -> Void

    convenience init(updater: AgentUpdater) {
        self.init(machine: LocalMachineHost.displayName, model: updater.model,
                  start: { updater.start($0) }, stop: { updater.cancel() }, onClose: {})
    }

    convenience init(remote: RemoteAgentUpdate, machine: String, onClose: @escaping () -> Void) {
        self.init(machine: machine, model: remote.model, start: { remote.start($0) }, stop: { remote.cancel() },
                  onClose: { remote.stopWatching(); onClose() })
    }

    private init(machine: String, model: AgentUpdateModel, start: @escaping ([UUID]?) -> Void,
                 stop: @escaping () -> Void, onClose: @escaping () -> Void) {
        begin = { start(nil) }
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
        window.contentView = NSHostingView(rootView: AgentUpdateView(
            model: model, machine: machine, retry: start, cancel: stop,
            close: { [weak window] in window?.performClose(nil) }))
        window.center()
    }
    required init?(coder: NSCoder) { fatalError() }

    func windowWillClose(_ notification: Notification) { onClose() }
}

extension ACAppDelegate {
    /// One click: starts at once (or shows the update under way), on the
    /// machine whose window is in front.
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
                remote: RemoteAgentUpdate(host: host), machine: host.name,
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

/// Demo rows (`__shot-ui agent-update`).
enum AgentUpdatePreview {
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
        ]
        return AnyView(AgentUpdateView(model: m, machine: LocalMachineHost.displayName, retry: { _ in }, cancel: {}, close: {}))
    }
}
#endif
