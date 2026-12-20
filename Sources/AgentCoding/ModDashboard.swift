import AppKit
import SwiftUI

struct ModLink {
    let session: UUID
    let id: String

    init(session: UUID, mod: AgentMod) {
        self.session = session
        id = mod.id
    }

    init?(_ url: URL) {
        let parts = url.pathComponents
        guard parts.count == 3, let uuid = UUID(uuidString: parts[1]),
              parts[2].range(of: #"^[a-zA-Z0-9_-]{1,48}$"#, options: .regularExpression) != nil,
              url.absoluteString == "bromure://mod/\(uuid.uuidString)/\(parts[2])" else { return nil }
        session = uuid
        id = parts[2]
    }

    var address: String { "bromure://mod/\(session.uuidString)/\(id)" }
    var path: String { "/tmp/bromure-mod-\(session.uuidString.lowercased())-\(id).json" }
    var setup: String {
        """
        Set up auto-refresh for the existing “\(id)” dashboard. This is a simple file producer, no MCP calls or integration research needed. Create and run a small, bounded guest-side script that samples its real data every 5 seconds for 30 minutes. Write a complete show_mod JSON object with id "\(id)", a title, rows, charts and a timestamp in note, no actions/media/files. Atomically replace \(path) after each successful sample. Keep the JSON below 64 KiB. Do not change system settings or install packages. Tell me how to restart or stop it.
        """
    }

    @MainActor func save() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = id + ".inetloc"
        panel.title = "Save dashboard shortcut"
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        do {
            try PropertyListSerialization.data(fromPropertyList: ["URL": address], format: .xml, options: 0)
                .write(to: dest, options: .atomic)
        } catch { NSApp.presentError(error) }
    }
}

extension AgentMod {
    /// A file is a data source only. It cannot add actions or initiate reads
    /// of other guest files, and the published controls remain authoritative.
    func updating(from data: Data) -> AgentMod? {
        guard let text = String(data: data, encoding: .utf8),
              let update = Self.parse("show_mod", text), update.id == id,
              update.media.isEmpty, update.files.isEmpty else { return nil }
        return AgentMod(original: self, note: update.note, rows: update.rows, charts: update.charts)
    }
}

private final class DashboardPresentation: ObservableObject {
    @Published var fullScreen = false
}

@MainActor
final class ModWindow: NSObject, NSWindowDelegate {
    private static var windows: [String: ModWindow] = [:]
    private let window: NSWindow
    private let presentation: DashboardPresentation
    private let key: String
    private let model: BeautifiedSessionModel

    static func open(_ mod: AgentMod, model: BeautifiedSessionModel, session: UUID) {
        let key = session.uuidString + ":" + mod.id
        if let existing = windows[key], existing.model.dashboardConnected(session) {
            existing.window.makeKeyAndOrderFront(nil)
            return
        }
        windows[key]?.window.close()
        let controller = ModWindow(key: key, mod: mod, model: model, session: session)
        windows[key] = controller
        controller.window.makeKeyAndOrderFront(nil)
    }

    private init(key: String, mod: AgentMod, model: BeautifiedSessionModel, session: UUID) {
        self.key = key
        self.model = model
        model.retainDashboard()
        let presentation = DashboardPresentation()
        self.presentation = presentation
        window = NSWindow(contentViewController: NSHostingController(
            rootView: ModDashboard(model: model, session: session, original: mod, presentation: presentation)))
        super.init()
        window.delegate = self
        window.title = mod.title
        window.isReleasedWhenClosed = false
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.styleMask.formUnion([.resizable, .miniaturizable])
        let screen = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1200, height: 900)
        window.setContentSize(NSSize(width: min(1120, screen.width * 0.88), height: min(850, screen.height - 70)))
        window.center()
    }

    func windowDidEnterFullScreen(_ notification: Notification) { presentation.fullScreen = true }
    func windowDidExitFullScreen(_ notification: Notification) { presentation.fullScreen = false }

    func windowWillClose(_ notification: Notification) {
        model.releaseDashboard()
        Self.windows.removeValue(forKey: key)
    }
}

private struct ModDashboard: View {
    @ObservedObject var model: BeautifiedSessionModel
    let session: UUID
    let original: AgentMod
    @ObservedObject var presentation: DashboardPresentation
    @State private var showingNote = false
    private var compact: Bool { presentation.fullScreen }
    private enum Source { case published, file }
    @State private var source = Source.published
    @State private var seconds = 5
    @State private var lastRead: Date?
    @State private var problem: String?
    @State private var showSetup = false
    @State private var showChat = false
    @State private var unread = false
    @State private var feed: Data?
    @State private var connected = true

    private var link: ModLink { ModLink(session: session, mod: original) }
    private var path: String { link.path }

    private var published: AgentMod {
        AgentMod.latest(model.items).first { $0.id == original.id } ?? original
    }

    private var panel: AgentMod {
        let mod = published
        if source == .file, let feed, let update = mod.updating(from: feed) { return update }
        return mod
    }

    private var controls: some View {
        HStack {
            Image(systemName: "rectangle.3.group.fill")
                .foregroundStyle(.white).padding(7)
                .background(Color.indigo.gradient, in: RoundedRectangle(cornerRadius: 8))
            if compact {
                Text(verbatim: panel.title).font(.system(size: 17, weight: .semibold))
                    .lineLimit(1).help(panel.title)
                if let note = panel.note {
                    Button("Details", systemImage: "info.circle") { showingNote.toggle() }
                        .labelStyle(.iconOnly)
                        .help(note)
                        .popover(isPresented: $showingNote) {
                            ScrollView { Text(verbatim: note).textSelection(.enabled).padding(16) }
                                .frame(width: 340).frame(maxHeight: 260).fixedSize(horizontal: false, vertical: true)
                        }
                }
                if panel.actions?.isEmpty == false {
                    ModActions(mod: panel).frame(maxWidth: 300).padding(.leading, 8)
                }
            } else {
                Text(model.agentDisplayName).fontWeight(.medium)
            }
            if model.working { ProgressView().controlSize(.small) }
            Spacer()
            if source != .published {
                if lastRead == nil && problem == nil {
                    ProgressView("Connecting…").progressViewStyle(.circular).controlSize(.small)
                }
                if let lastRead {
                    HStack(spacing: 6) {
                        Circle().fill(connected && problem == nil ? Color.mint : Color.orange)
                            .frame(width: 7, height: 7)
                        Text("Read \(lastRead.formatted(date: .omitted, time: .standard))")
                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                    }
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(Color.secondary.opacity(0.08), in: Capsule())
                }
                Picker("Interval", selection: $seconds) {
                    ForEach([2, 5, 15, 30, 60], id: \.self) { Text("\($0)s").tag($0) }
                }.labelsHidden().fixedSize()
            }
            if source == .file, problem != nil {
                Button(lastRead == nil ? "Set up refresh…" : "Check feed…") { showSetup.toggle() }
                    .foregroundStyle(Color.accentColor)
                    .popover(isPresented: $showSetup) { setup }
            }
            Menu {
                Picker("Auto-refresh", selection: $source) {
                    Text("Off · Published Mod").tag(Source.published)
                    Text("Use a workspace feed").tag(Source.file)
                }.pickerStyle(.inline)
            } label: {
                Label(source == .published || problem != nil ? "Auto-refresh" : "Auto-refresh on",
                      systemImage: source == .published ? "arrow.clockwise" : "waveform.path.ecg")
            }.fixedSize()
            if model.canSaveLocalMod {
                if compact {
                    Button("Save shortcut…", systemImage: "arrow.down.doc") { link.save() }
                        .labelStyle(.iconOnly).help("Save shortcut…")
                } else {
                    Button("Save shortcut…", systemImage: "arrow.down.doc") { link.save() }
                }
            }
            Button("Full screen", systemImage: compact ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right") {
                NSApp.keyWindow?.toggleFullScreen(nil)
            }.labelStyle(.iconOnly).help("Toggle full screen")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, compact ? 16 : 24).padding(.vertical, compact ? 6 : 12)
        .background(.bar)
    }

    private var setup: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(lastRead == nil ? "Connect a data feed" : "Check your data feed").font(.headline)
                Spacer()
                ProgressView().controlSize(.small)
                Text("Checking every \(seconds)s").font(.callout).foregroundStyle(.secondary)
            }
            Text(problem ?? "").fixedSize(horizontal: false, vertical: true)
            Text("A script in your workspace can write updates here. Ask the agent to set one up, or use your own script.")
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: path).font(.caption.monospaced()).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(9).background(.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            Text("The setup request opens as a draft. Refreshing the data doesn’t send agent messages.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Turn off") { showSetup = false; source = .published }
                Spacer()
                Button("Draft setup request") {
                    showSetup = false
                    model.composerText += (model.composerText.isEmpty ? "" : "\n\n") + link.setup
                }.buttonStyle(.borderedProminent)
            }
        }.padding(18).frame(width: 380)
    }

    private func toggleChat(_ visible: Bool) {
        if visible { unread = false }
        showChat = visible
    }

    private var chatPanel: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "bubble.left.and.bubble.right").foregroundStyle(Color.accentColor)
                Text(model.agentDisplayName).font(.headline)
                if model.working { ProgressView().controlSize(.small) }
                Spacer()
                Button("Close chat", systemImage: "xmark.circle.fill") { toggleChat(false) }
                    .labelStyle(.iconOnly).buttonStyle(.plain).font(.title3)
                    .foregroundStyle(.secondary).help("Close chat").keyboardShortcut(.cancelAction)
            }.padding(.horizontal, 16).frame(height: 42)
            Divider()
            BeautifiedSessionView(model: model, parts: .transcript, delegations: false, showModShelf: false)
        }
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(.primary.opacity(0.12)))
        .shadow(color: .black.opacity(0.20), radius: 18, y: 6)
    }

    var body: some View {
        VStack(spacing: 0) {
            controls.disabled(!connected)
            Divider()
            if !connected {
                Text("Session disconnected. Reopen the dashboard from the active chat.").padding()
            }
            DashboardLayout(mod: panel, compact: compact)
                .overlay(alignment: .bottomTrailing) {
                    if showChat {
                        GeometryReader { geo in
                            chatPanel
                                .frame(width: min(510, max(1, geo.size.width - 32)),
                                       height: min(540, max(1, geo.size.height - 28)))
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                                .padding(.trailing, 14).padding(.bottom, 8)
                        }
                    }
                }
            HStack(spacing: 0) {
                BeautifiedSessionView(model: model, parts: .composer, delegations: false,
                                      composerSubmitted: { toggleChat(true) })
                    .disabled(!connected)
                Button { toggleChat(!showChat) } label: {
                    VStack(spacing: 4) {
                        Image(systemName: showChat ? "bubble.left.and.bubble.right.fill" : "bubble.left.and.bubble.right")
                            .font(.system(size: 18))
                            .overlay(alignment: .topTrailing) {
                                if unread || (!showChat && model.dialogOpen) {
                                    Circle().fill(Color.orange).frame(width: 9, height: 9).offset(x: 4, y: -3)
                                }
                            }
                        Text("Chat").font(.caption)
                    }
                    .foregroundStyle(showChat ? Color.accentColor : .secondary)
                    .frame(width: 52, height: 54)
                    .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain).padding(.trailing, 12)
                .accessibilityLabel(showChat ? "Hide chat" : "Show chat")
                .help(unread ? "New reply" : "Toggle session chat")
            }
        }
        .onChange(of: model.working) { wasBusy, isBusy in
            if wasBusy && !isBusy && !showChat { unread = true }
        }
        .onChange(of: model.dialogOpen) { _, open in if open { toggleChat(true) } }
        .frame(minWidth: 720, minHeight: 440)
        .environment(\.displayFileReader, model.displayFileReader)
        .environment(\.modDraft, { text in
            model.composerText += (model.composerText.isEmpty ? "" : "\n\n") + text
        })
        .task(id: source) {
            feed = nil; problem = nil; lastRead = nil; showSetup = false
            while !Task.isCancelled {
                connected = model.dashboardConnected(session)
                if connected { await refresh() }
                else { problem = nil }
                var elapsed = 0
                while elapsed < (source == .published ? 2 : seconds) {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    elapsed += 1
                    connected = model.dashboardConnected(session)
                }
            }
        }
    }

    @MainActor private func refresh() async {
        switch source {
        case .published: return
        case .file:
            let data = await model.displayFileReader.read(path, 65536)
            guard !Task.isCancelled else { return }
            guard let data, published.updating(from: data) != nil else {
                let first = problem == nil && lastRead == nil
                if data != nil {
                    problem = "This file needs a valid show_mod object with the ID “\(original.id)”. Use rows, charts or a note, without media or downloads."
                } else {
                    problem = lastRead == nil
                        ? "No readable feed yet. You’re seeing the dashboard the agent published."
                        : "The feed is unavailable. The last successful update stays visible while Bromure retries."
                }
                if first { showSetup = true }
                return
            }
            showSetup = false
            lastRead = Date()
            feed = data
            problem = nil
        }
    }
}
