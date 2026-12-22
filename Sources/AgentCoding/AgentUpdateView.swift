#if os(macOS)
import AppKit
import SwiftUI

/// Workspaces > Update Agents: each workspace's agents, reinstalled and restarted.
struct AgentUpdateView: View {
    @Bindable var model: AgentUpdateModel
    let retry: ([UUID]) -> Void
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
                Text(NSLocalizedString("Update Agents", comment: "agent update window")).font(.system(size: 20, weight: .bold))
                Text(NSLocalizedString("Every workspace gets the latest agents. Running ones restart with their conversation as soon as they’re idle.", comment: "agent update"))
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 24).padding(.top, 34).padding(.bottom, 14)
            ProgressView(value: Double(finished), total: Double(max(model.rows.count, 1)))
                .progressViewStyle(.linear).padding(.horizontal, 24)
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
                } else if !failed.isEmpty {
                    Button(NSLocalizedString("Try Again", comment: "agent update")) { retry(failed) }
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

/// The window over the app's one updater: closing it leaves the update running.
@MainActor
final class AgentUpdateWindow: NSWindowController {
    init(updater: AgentUpdater) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 600),
                              styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.title = NSLocalizedString("Update Agents", comment: "agent update window")
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.contentView = NSHostingView(rootView: AgentUpdateView(
            model: updater.model, retry: { updater.start($0) }, cancel: { updater.cancel() },
            close: { [weak window] in window?.performClose(nil) }))
        window.center()
    }
    required init?(coder: NSCoder) { fatalError() }
}

extension ACAppDelegate {
    /// One click: starts at once (or shows the update under way).
    @objc func updateAgentsAction(_ sender: Any?) {
        agentUpdater.start()
        let w = agentUpdateWindow ?? AgentUpdateWindow(updater: agentUpdater)
        agentUpdateWindow = w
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
        return AnyView(AgentUpdateView(model: m, retry: { _ in }, cancel: {}, close: {}))
    }
}
#endif
