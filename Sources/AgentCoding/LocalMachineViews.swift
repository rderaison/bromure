import AppKit
import SwiftUI

// MARK: - Coding agents on a native machine

/// What a native machine says about its agents (`GET /agents`, served by
/// Bromure Sidecar — embedded as This Mac, or standalone), and the calls
/// that change them.
@MainActor
@Observable
final class MachineAgentsModel {
    struct Agent: Identifiable, Equatable {
        let id: String
        var name: String
        var maker: String
        var blurb: String
        var phase: String
        var version: String?
        var line: String?
        var error: String?
        var log: String?
        var approvals: String
        var levels: [String]
        var fullyIntegrated: Bool

        var tool: Profile.Tool? { Profile.Tool(rawValue: id) }
        var installed: Bool { phase == "installed" }
        var working: Bool { phase == "installing" || phase == "queued" }
    }

    typealias Call = (String, String, [String: Any]?) async -> (status: Int, json: [String: Any])?

    let machineName: String
    private let call: Call
    var agents: [Agent] = []
    var busy = false
    var scanning = false
    /// The machine doesn't answer, or runs a Sidecar too old to say.
    var loadError: String?
    var loaded = false
    var selected: Set<String> = []
    /// Installs asked for before the first read (a start that found the
    /// agent missing): run once the list is in.
    @ObservationIgnored var pendingInstall: [String] = []
    @ObservationIgnored private var poller: Task<Void, Never>?
    @ObservationIgnored private var seeded = false
    @ObservationIgnored private var failures = 0
    /// Agents installed on the machine changed (the sidebar's setup cue).
    @ObservationIgnored var onInstalledChange: (() -> Void)?

    init(machineName: String, call: @escaping Call) {
        self.machineName = machineName
        self.call = call
    }

    func startPolling() {
        guard poller == nil else { return }
        poller = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                let fast = self?.busy == true || self?.scanning == true
                try? await Task.sleep(nanoseconds: fast ? 700_000_000 : 3_000_000_000)
            }
        }
    }

    func stopPolling() {
        poller?.cancel()
        poller = nil
    }

    func refresh() async {
        guard let r = await call("GET", "/agents", nil) else {
            // A host still starting (This Mac on first launch) misses a
            // poll or two: only a lasting silence is an error.
            failures += 1
            if failures >= 4 {
                loadError = String(format: NSLocalizedString("Can't reach %@ right now.", comment: "machine agents"), machineName)
            }
            return
        }
        failures = 0
        guard r.status == 200, let list = r.json["agents"] as? [[String: Any]] else {
            loadError = String(format: NSLocalizedString("%@ runs a Bromure Sidecar too old to manage its agents from here. Update it, or use its menu’s Manage Agents….", comment: "machine agents"), machineName)
            return
        }
        loadError = nil
        let before = Set(agents.filter(\.installed).map(\.id))
        agents = list.compactMap { d in
            guard let id = d["id"] as? String else { return nil }
            return Agent(id: id, name: d["name"] as? String ?? id, maker: d["maker"] as? String ?? "",
                         blurb: d["blurb"] as? String ?? "", phase: d["phase"] as? String ?? "unknown",
                         version: d["version"] as? String, line: d["line"] as? String,
                         error: d["error"] as? String, log: d["log"] as? String,
                         approvals: d["approvals"] as? String ?? "ask",
                         levels: d["approvalLevels"] as? [String] ?? ["ask", "auto", "full"],
                         fullyIntegrated: d["fullyIntegrated"] as? Bool ?? false)
        }
        busy = r.json["busy"] as? Bool ?? false
        scanning = r.json["scanning"] as? Bool ?? false
        let settled = !scanning && !agents.contains { $0.phase == "unknown" }
        if settled, !seeded {
            seeded = true
            loaded = true
            // Nothing here yet: Claude Code is the suggestion.
            if !agents.contains(where: \.installed), agents.contains(where: { $0.id == "claude" }) {
                selected.insert("claude")
            }
            if !pendingInstall.isEmpty {
                let ids = pendingInstall.filter { id in agents.contains { $0.id == id && !$0.installed } }
                pendingInstall = []
                if !ids.isEmpty { install(ids) }
            }
        }
        if Set(agents.filter(\.installed).map(\.id)) != before { onInstalledChange?() }
        startQueued()
    }

    func install(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        Task {
            let r = await call("POST", "/agents/install", ["ids": ids])
            // The machine runs one batch at a time: the rest goes next (and
            // stays ticked meanwhile).
            if r?.status == 409 {
                queued.append(contentsOf: ids.filter { !queued.contains($0) })
                selected.formUnion(ids)
            } else {
                selected.subtract(ids)
            }
            busy = true
            await refresh()
        }
    }

    /// Asked for while another install ran; started when it ends.
    @ObservationIgnored private var queued: [String] = []

    private func startQueued() {
        guard !busy, !queued.isEmpty else { return }
        let ids = queued.filter { id in agents.contains { $0.id == id && !$0.installed } }
        queued = []
        if !ids.isEmpty { install(ids) }
    }

    func rescan() {
        Task {
            _ = await call("POST", "/agents/scan", nil)
            scanning = true
            await refresh()
        }
    }

    func setApprovals(_ tool: String, _ level: String) {
        Task {
            _ = await call("POST", "/agents/approvals", ["tool": tool, "level": level])
            await refresh()
        }
    }
}

/// One window per machine: its agents, installed or not, and how each asks
/// before acting.
@MainActor
final class MachineAgentsWindow: NSWindowController, NSWindowDelegate {
    private static var open: [UUID: MachineAgentsWindow] = [:]
    let model: MachineAgentsModel

    /// The open one (debug renders).
    static var current: NSWindow? { open.values.first?.window }

    /// Show (or bring forward) machine `id`'s agents. `install`: agents to
    /// install right away (a session start found one missing).
    static func show(machine id: UUID, name: String, unsandboxedNote: Bool = true,
                     install: [String] = [], call: @escaping MachineAgentsModel.Call,
                     onInstalledChange: (() -> Void)? = nil) {
        if let w = open[id] {
            if !install.isEmpty { w.model.install(install) }
            w.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let model = MachineAgentsModel(machineName: name, call: call)
        model.pendingInstall = install
        model.onInstalledChange = onInstalledChange
        let w = MachineAgentsWindow(model: model, id: id)
        open[id] = w
        model.startPolling()
        w.window?.center()
        w.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private let machineID: UUID

    private init(model: MachineAgentsModel, id: UUID) {
        self.model = model
        self.machineID = id
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 700),
                              styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        window.title = String(format: NSLocalizedString("Coding Agents on %@", comment: "machine agents window"), model.machineName)
        window.contentMinSize = NSSize(width: 520, height: 480)
        super.init(window: window)
        window.contentView = NSHostingView(rootView: MachineAgentsView(model: model) { [weak window] in window?.performClose(nil) })
        window.delegate = self
    }

    required init?(coder: NSCoder) { fatalError() }

    func windowWillClose(_ notification: Notification) {
        model.stopPolling()
        Self.open[machineID] = nil
    }
}

/// The agent cards (and the loading / error line above them): the Agents
/// window's body, and the onboarding wizard's This Mac step.
struct MachineAgentsList: View {
    @Bindable var model: MachineAgentsModel
    @State private var logFor: String?

    var body: some View {
        VStack(spacing: 10) {
            if let err = model.loadError {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
            } else if !model.loaded {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(String(format: NSLocalizedString("Looking for agents on %@…", comment: "machine agents"), model.machineName))
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 12)
            }
            ForEach(model.agents) { a in
                MachineAgentCard(agent: a,
                                 selected: model.selected.contains(a.id),
                                 locked: model.busy,
                                 showLog: logFor == a.id,
                                 toggle: { toggle(a.id) },
                                 toggleLog: { logFor = logFor == a.id ? nil : a.id },
                                 update: { model.install([a.id]) },
                                 setApprovals: { level in setApprovals(a, level) })
            }
        }
    }

    private func toggle(_ id: String) {
        if model.selected.contains(id) { model.selected.remove(id) } else { model.selected.insert(id) }
    }

    /// "Never ask" on an unsandboxed machine is said plainly first.
    private func setApprovals(_ a: MachineAgentsModel.Agent, _ level: String) {
        guard level != a.approvals else { return }
        if level == "full" {
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = String(format: NSLocalizedString("Let %@ run anything without asking?", comment: "machine agents"), a.name)
            alert.informativeText = String(format: NSLocalizedString("%@ will run commands on %@ as you, with no confirmation and no sandbox — nothing like a Bromure VM stands between the agent and your files, keys and accounts. A prompt injection in anything it reads could act with your full access.", comment: "machine agents"), a.name, model.machineName)
            alert.addButton(withTitle: NSLocalizedString("Never Ask", comment: "machine agents"))
            alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        model.setApprovals(a.id, level)
    }
}

struct MachineAgentsView: View {
    @Bindable var model: MachineAgentsModel
    let close: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(.horizontal, 28)
                .padding(.top, 34)
                .padding(.bottom, 14)
            ScrollView {
                VStack(spacing: 10) {
                    UnsandboxedNote(machine: model.machineName)
                    MachineAgentsList(model: model)
                }
                .padding(.horizontal, 22)
                .padding(.bottom, 16)
            }
            footer
                .padding(.horizontal, 24)
                .padding(.vertical, 14)
                .background(.bar)
        }
        .frame(minWidth: 520, minHeight: 480)
        .background(Color.platformWindowBackground)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(NativeMachine.tint.opacity(0.16))
                .frame(width: 46, height: 46)
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(NativeMachine.tint.opacity(0.7), style: StrokeStyle(lineWidth: 1.2, dash: [4, 3])))
                .overlay(Image(systemName: "desktopcomputer")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(NativeMachine.tint))
            VStack(alignment: .leading, spacing: 5) {
                Text(String(format: NSLocalizedString("Coding Agents on %@", comment: "machine agents window"), model.machineName))
                    .font(.system(size: 22, weight: .bold))
                Text(NSLocalizedString("Pick the agents to run here. Each one is downloaded from its maker with their own installer, into your account — Bromure doesn’t bundle or host any of them.", comment: "machine agents"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Button {
                model.rescan()
            } label: {
                Label(NSLocalizedString("Look Again", comment: "machine agents"), systemImage: "arrow.clockwise")
            }
            .disabled(model.busy || model.scanning)
            .help(NSLocalizedString("Installed an agent from a terminal? Look for it again.", comment: "machine agents"))
            if model.busy {
                ProgressView().controlSize(.small)
                Text(NSLocalizedString("Installing…", comment: "machine agents"))
                    .font(.system(size: 12)).foregroundStyle(.secondary)
            }
            Spacer()
            let toInstall = model.agents.filter { model.selected.contains($0.id) && !$0.installed }.map(\.id)
            if !toInstall.isEmpty {
                Button(toInstall.count == 1
                       ? NSLocalizedString("Install 1 Agent", comment: "machine agents")
                       : String(format: NSLocalizedString("Install %d Agents", comment: "machine agents"), toInstall.count)) {
                    model.install(toInstall)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(model.busy)
                Button(NSLocalizedString("Done", comment: "machine agents"), action: close)
            } else {
                Button(NSLocalizedString("Done", comment: "machine agents"), action: close)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .controlSize(.large)
    }

}

/// The plain statement every unsandboxed surface makes.
struct UnsandboxedNote: View {
    let machine: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            NativeMachineBadge(size: 15)
            VStack(alignment: .leading, spacing: 3) {
                Text(NativeMachine.notSandboxed)
                    .font(.system(size: 12.5, weight: .semibold))
                Text(String(format: NSLocalizedString("Agents here run directly on %@ as you: they can read and change anything your account can — files, SSH keys, signed-in apps. Bromure still orchestrates them (sessions, rooms, delegation, the board) but can’t contain them. For code or prompts you don’t trust, use a VM workspace.", comment: "unsandboxed note"), machine))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(NativeMachine.tint.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(NativeMachine.tint.opacity(0.35)))
    }
}

private struct MachineAgentCard: View {
    let agent: MachineAgentsModel.Agent
    let selected: Bool
    let locked: Bool
    let showLog: Bool
    let toggle: () -> Void
    let toggleLog: () -> Void
    let update: () -> Void
    let setApprovals: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 12) {
                if let tool = agent.tool {
                    AgentAvatar(tool: tool, size: 36)
                } else {
                    RoundedRectangle(cornerRadius: 9).fill(.quaternary).frame(width: 36, height: 36)
                }
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(agent.name).font(.system(size: 14, weight: .semibold))
                        Text(agent.maker).font(.system(size: 11)).foregroundStyle(.tertiary)
                    }
                    Text(agent.blurb)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    status.padding(.top, 2)
                }
                Spacer(minLength: 8)
                trailing
            }
            if agent.installed {
                HStack(spacing: 8) {
                    Text(NSLocalizedString("Approvals", comment: "machine agents"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    Picker("", selection: Binding(get: { agent.approvals }, set: setApprovals)) {
                        ForEach(agent.levels, id: \.self) { level in
                            Text(Self.title(level, agent.id)).tag(level)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .fixedSize()
                    .controlSize(.small)
                    Spacer()
                }
                .padding(.leading, 48)
            }
            if showLog, let log = agent.log, !log.isEmpty {
                ScrollView {
                    Text(log)
                        .font(.system(size: 10.5, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
                .frame(height: 140)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.platformTextBackground))
                .padding(.leading, 48)
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(selected ? Color.accentColor.opacity(0.08) : Color.primary.opacity(0.035)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(selected ? Color.accentColor.opacity(0.6) : Color.primary.opacity(0.07)))
        .contentShape(Rectangle())
        .onTapGesture { if !agent.installed && !agent.working && !locked { toggle() } }
    }

    @ViewBuilder private var status: some View {
        switch agent.phase {
        case "installed":
            Label(agent.version.map { String(format: NSLocalizedString("Installed · %@", comment: "machine agents"), $0) }
                  ?? NSLocalizedString("Installed", comment: "machine agents"),
                  systemImage: "checkmark.circle.fill")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.green)
        case "installing", "queued":
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text(agent.phase == "queued" ? NSLocalizedString("Waiting…", comment: "machine agents")
                                             : (agent.line ?? NSLocalizedString("Installing…", comment: "machine agents")))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                logButton
            }
        case "failed":
            HStack(spacing: 6) {
                Label(agent.error ?? NSLocalizedString("The installer failed.", comment: "machine agents"),
                      systemImage: "xmark.octagon.fill")
                    .font(.system(size: 11)).foregroundStyle(.red)
                    .lineLimit(2)
                logButton
            }
        case "missing":
            Text(NSLocalizedString("Not installed", comment: "machine agents"))
                .font(.system(size: 11)).foregroundStyle(.tertiary)
        case "unchecked":
            // The machine's scan timed out (a slow login shell): no verdict.
            Label(NSLocalizedString("Couldn’t check", comment: "machine agents"), systemImage: "questionmark.circle")
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .help(NSLocalizedString("The check didn’t finish: the login shell took too long. Choose Look Again to retry.", comment: "machine agents"))
        default:
            Text(NSLocalizedString("Checking…", comment: "machine agents"))
                .font(.system(size: 11)).foregroundStyle(.tertiary)
        }
    }

    private var logButton: some View {
        Button(showLog ? NSLocalizedString("Hide Log", comment: "machine agents")
                       : NSLocalizedString("Show Log", comment: "machine agents"), action: toggleLog)
            .buttonStyle(.link)
            .font(.system(size: 11))
    }

    @ViewBuilder private var trailing: some View {
        if agent.installed {
            Button(NSLocalizedString("Update", comment: "machine agents"), action: update)
                .controlSize(.small)
                .disabled(locked)
                .help(NSLocalizedString("Run the maker’s installer again for the latest version", comment: "machine agents"))
        } else if !agent.working && agent.phase != "unknown" {
            Toggle("", isOn: Binding(get: { selected }, set: { _ in toggle() }))
                .toggleStyle(.checkbox)
                .labelsHidden()
                .disabled(locked)
        }
    }

    static func title(_ level: String, _ tool: String) -> String {
        switch (level, tool) {
        case ("ask", _): return NSLocalizedString("Ask before acting", comment: "agent approvals")
        case ("auto", "codex"): return NSLocalizedString("Never ask, keep Codex’s sandbox", comment: "agent approvals")
        case ("auto", "muse"): return NSLocalizedString("Never ask, keep Muse’s sandbox", comment: "agent approvals")
        case ("auto", "kimi"): return NSLocalizedString("Ask only when needed", comment: "agent approvals")
        case ("auto", _): return NSLocalizedString("Auto mode (asks only when risky)", comment: "agent approvals")
        case ("full", _): return NSLocalizedString("Never ask, no limits", comment: "agent approvals")
        default: return level
        }
    }
}

// MARK: - Settings › This Mac

/// The app-wide switch for This Mac, and the way to its agents.
struct ThisMacSettingsView: View {
    @State private var host = LocalMachineHost.shared
    var openAgents: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Toggle(isOn: Binding(get: { host.enabled },
                                 set: { $0 ? host.confirmEnable(on: NSApp.keyWindow) : (host.enabled = false) })) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(NSLocalizedString("Run agents directly on this Mac", comment: "This Mac settings"))
                        .font(.system(size: 13, weight: .semibold))
                    Text(NSLocalizedString("Adds This Mac beside your VMs: start sessions on it, put them in rooms, delegate to them — without a sandbox, an image download or a VM.", comment: "This Mac settings"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .toggleStyle(.switch)
            UnsandboxedNote(machine: LocalMachineHost.displayName)
            HStack(spacing: 10) {
                statusLine
                Spacer()
                Button(NSLocalizedString("Manage Agents…", comment: "This Mac settings"), action: openAgents)
                    .disabled(host.state != .running)
            }
        }
    }

    @ViewBuilder private var statusLine: some View {
        switch host.state {
        case .off:
            Label(NSLocalizedString("Off", comment: "This Mac state"), systemImage: "circle")
                .foregroundStyle(.secondary)
        case .starting:
            Label(NSLocalizedString("Starting…", comment: "This Mac"), systemImage: "hourglass")
                .foregroundStyle(.secondary)
        case .running:
            Label(host.installedAgents.map {
                $0.isEmpty ? NSLocalizedString("On · no agents installed yet", comment: "This Mac state")
                           : String(format: NSLocalizedString("On · %@", comment: "This Mac state: installed agents"),
                                    $0.compactMap { Profile.Tool(rawValue: $0)?.displayName }.joined(separator: ", "))
            } ?? NSLocalizedString("On", comment: "This Mac state"), systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .external:
            Label(NSLocalizedString("Served by the Bromure Sidecar app", comment: "This Mac state"), systemImage: "arrow.triangle.branch")
                .foregroundStyle(.secondary)
        case .unavailable(let why):
            Label(why, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
        }
    }
}
