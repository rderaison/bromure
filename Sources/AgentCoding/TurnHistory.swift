import SwiftUI

extension ACAppDelegate {
    @objc func showTurnHistory() { openTurnHistory(sessionID: nil) }

    func openTurnHistory(sessionID: UUID?) {
        let window = NSWindow(contentViewController: NSHostingController(rootView: TurnHistory(host: self, sessionID: sessionID)))
        window.title = "Turn Checkpoints"
        window.setContentSize(NSSize(width: 940, height: 598))
        window.center()
        window.makeKeyAndOrderFront(nil)
    }
}

struct TurnSnapshot: Decodable, Identifiable, Hashable {
    let id: String
    let oid: String
    let label: String
    var date: Date { Date(timeIntervalSince1970: (Double(id) ?? 0) / 1_000_000_000) }
    var arguments: [String] { [id, oid] }
}

private struct TurnHistory: View {
    struct History: Decodable { let entries: [TurnSnapshot]; let enabled: Bool }
    struct Diff: Decodable { let preview: String; let tree: String }
    struct Recovery: Decodable { let folder: String }

    let host: ACAppDelegate
    @State private var sessionID: UUID?
    @State private var history: History?
    @State private var selected: TurnSnapshot?
    @State private var diff: Diff?
    @State private var busy = false
    @State private var errorMessage = ""
    @State private var confirm = false
    private var engine: AgentSessionEngine { host.agentSessionEngine }
    private var sessions: [AgentSession] {
        engine.store.sessions.filter { !$0.isDeleted && !$0.isSwitchboard && host.workspaceUp($0.profileID) != nil }
            .sorted { ($0.activeAt ?? $0.createdAt) > ($1.activeAt ?? $1.createdAt) }
    }

    @State private var query = ""
    @State private var hovered: String?
    @State private var activity = ""
    @Environment(\.colorScheme) private var scheme
    private var tint: Color { scheme == .dark ? Color(red: 0.61, green: 0.64, blue: 1) : Color(red: 0.31, green: 0.32, blue: 0.83) }
    private var surface: Color { Color(nsColor: .textBackgroundColor) }

    init(host: ACAppDelegate, sessionID: UUID?) {
        self.host = host
        _sessionID = State(initialValue: sessionID)
    }

    private func workspace(_ s: AgentSession) -> String {
        host.profiles.first { $0.id == s.profileID }?.name ?? ""
    }

    var body: some View {
        VStack(spacing: 0) {
            if let session = sessions.first(where: { $0.id == sessionID }) {
                header(session)
                Divider()
                if let history, !history.entries.isEmpty {
                    HStack(spacing: 0) {
                        timeline(history)
                        Divider()
                        preview
                    }
                } else {
                    emptyState
                }
                if !errorMessage.isEmpty {
                    Divider()
                    Label(errorMessage, systemImage: "exclamationmark.triangle")
                        .font(.callout).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(14)
                        .background(Color.orange.opacity(0.09))
                }
            } else {
                chooser
            }
        }
        .background(surface)
        .frame(minWidth: 780, idealWidth: 940, minHeight: 480, idealHeight: 598)
        .onChange(of: sessionID, initial: true) { _, id in
            history = nil
            selected = nil
            diff = nil
            errorMessage = ""
            if id != nil { perform("list") }
        }
        .alert("Replace working files with this checkpoint?", isPresented: $confirm) {
            Button("Cancel", role: .cancel) {}
            Button("Restore files", role: .destructive) { perform("restore") }
        } message: {
            Text("This can remove newer files. AC saves a recovery checkpoint first and refuses if the file snapshot changed since preview. Stop other writers before continuing.")
        }
    }

    private var chooser: some View {
        let matches = sessions.filter { s in
            query.isEmpty || [s.title, s.cwd, workspace(s)].contains { $0.localizedCaseInsensitiveContains(query) }
        }
        return VStack(alignment: .leading, spacing: 18) {
            Text("Choose a session").font(.system(size: 24, weight: .semibold))
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search sessions, workspaces or folders", text: $query).textFieldStyle(.plain)
                if !query.isEmpty {
                    Button("Clear", systemImage: "xmark.circle.fill") { query = "" }.labelStyle(.iconOnly).buttonStyle(.plain)
                }
            }.padding(12).background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 12))
            ScrollView {
                LazyVStack(spacing: 3) {
                    ForEach(matches) { s in
                        Button {
                            query = ""
                            sessionID = s.id
                        } label: {
                            HStack(spacing: 13) {
                                Image(systemName: "folder").foregroundStyle(tint).font(.title3)
                                identity(s)
                                Spacer()
                                Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                            }.padding(12).contentShape(Rectangle())
                            .background(hovered == s.id.uuidString ? tint.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 12))
                        }.buttonStyle(.plain).onHover { hovered = $0 ? s.id.uuidString : nil }
                    }
                }
            }.overlay {
                if matches.isEmpty { Text(query.isEmpty ? "No local VM sessions yet." : "No matching sessions.").foregroundStyle(.secondary) }
            }
            Text("Choose a Git project root. Sleeping workspaces wake when you open their history.")
                .font(.callout).foregroundStyle(.secondary)
        }.padding(28).frame(maxWidth: 780).frame(maxWidth: .infinity)
    }

    private func identity(_ s: AgentSession) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: s.title).font(.system(size: 15, weight: .semibold))
            Text(verbatim: workspace(s) + "  ·  " + s.cwd).font(.callout).foregroundStyle(.secondary).truncationMode(.middle)
        }.lineLimit(1).help(s.title + " · " + s.cwd)
    }

    private func header(_ s: AgentSession) -> some View {
        HStack(spacing: 14) {
            Button("Choose session", systemImage: "chevron.left") { sessionID = nil }
                .buttonStyle(.plain).labelStyle(.iconOnly).frame(width: 24, height: 28).help("Choose session")
            identity(s)
            Spacer(minLength: 8)
            if busy { ProgressView().controlSize(.small).help(activity) }
            if let history {
                Toggle("Auto-save", isOn: Binding(get: { history.enabled }, set: { _ in perform("toggle") }))
                    .toggleStyle(.switch).controlSize(.small).fixedSize().tint(tint)
                    .help("Save at supported turn boundaries for this checkout")
            }
            Button("Refresh", systemImage: "arrow.clockwise") { perform("list") }
                .labelStyle(.iconOnly).buttonStyle(.borderless).help("Refresh history")
            if history?.entries.isEmpty == false {
                saveButton
            }
        }.padding(.horizontal, 20).padding(.vertical, 13).disabled(busy)
    }

    private var saveButton: some View {
        Button("Save now", systemImage: "plus") { perform("save") }
            .buttonStyle(.borderedProminent).tint(tint).controlSize(.large).fixedSize()
    }

    private func emblem(_ symbol: String) -> some View {
        ZStack {
            ForEach(0..<3, id: \.self) { i in
                Circle().fill(tint.opacity(0.045 + Double(i) * 0.025))
                    .frame(width: CGFloat(110 - i * 22))
            }
            Image(systemName: symbol).font(.system(size: 29, weight: .medium)).foregroundStyle(tint)
        }.frame(width: 110, height: 110).accessibilityHidden(true)
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            if busy {
                Text(activity).foregroundStyle(.secondary)
            } else if history == nil {
                emblem("folder.badge.questionmark")
                Text("History unavailable").font(.title2.bold())
                Button("Choose another session") { sessionID = nil }
            } else {
                emblem("clock.arrow.circlepath")
                Text("Save your first checkpoint").font(.system(size: 23, weight: .semibold))
                Text("Capture the files on this branch. Later, compare changes, restore the files or start a new branch from here.")
                    .foregroundStyle(.secondary).lineSpacing(3).multilineTextAlignment(.center)
                    .frame(maxWidth: 360).fixedSize(horizontal: false, vertical: true)
                saveButton.padding(.top, 6)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(LinearGradient(colors: [surface, tint.opacity(0.045)], startPoint: .top, endPoint: .bottom))
    }

    private func timeline(_ history: History) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text("Timeline").font(.headline)
                Spacer()
                Text("\(history.entries.count) / 50").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }.padding(.horizontal, 20).padding(.vertical, 16)
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(history.entries.indices, id: \.self) { i in
                        let row = history.entries[i]
                        if i == 0 || !Calendar.current.isDate(history.entries[i-1].date, inSameDayAs: row.date) {
                            Text(day(row.date)).font(.callout.weight(.medium)).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10).padding(.vertical, 7)
                        }
                        point(row)
                    }
                }.padding(.horizontal, 10).padding(.bottom, 12)
            }
        }.frame(width: 245).background(tint.opacity(0.045))
    }

    private func day(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) { return "Today" }
        if Calendar.current.isDateInYesterday(date) { return "Yesterday" }
        return date.formatted(date: .abbreviated, time: .omitted)
    }

    private func point(_ row: TurnSnapshot) -> some View {
        let active = selected == row
        let icon = switch row.label {
        case "Manual checkpoint": "bookmark.fill"
        case "Before restore": "arrow.uturn.backward"
        case "After turn": "checkmark.circle.fill"
        default: "circle"
        }
        return Button {
            selected = row
            diff = nil
            perform("diff")
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    Rectangle().fill(tint.opacity(0.2)).frame(width: 1, height: 54)
                    Image(systemName: icon).font(.system(size: 13, weight: .medium)).foregroundStyle(tint)
                        .frame(width: 25, height: 25).background(surface, in: Circle())
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: row.label).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    Text(row.date.formatted(date: .omitted, time: .standard)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if active { Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(tint) }
            }.padding(.horizontal, 10).contentShape(Rectangle())
                .background(tint.opacity(active ? 0.14 : hovered == row.id ? 0.07 : 0), in: RoundedRectangle(cornerRadius: 12))
        }.buttonStyle(.plain).disabled(busy).onHover { hovered = $0 ? row.id : nil }
            .accessibilityAddTraits(active ? .isSelected : [])
            .help(row.date.formatted(date: .abbreviated, time: .standard))
    }

    private var preview: some View {
        VStack(spacing: 0) {
            if let selected {
                HStack(spacing: 10) {
                    Text("Current files").foregroundStyle(.secondary)
                    Image(systemName: "arrow.right").foregroundStyle(.tertiary)
                    Text(verbatim: selected.label).fontWeight(.semibold)
                    Spacer()
                    Text(selected.date.formatted(date: .abbreviated, time: .standard))
                        .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                }.padding(18)
                Divider()
            }
            if let diff, !diff.preview.isEmpty {
                TurnPatch(text: diff.preview).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 12) {
                    if busy {
                        Text(activity).foregroundStyle(.secondary)
                    } else if diff != nil {
                        emblem("checkmark")
                        Text("Files match").font(.title2.bold())
                        Text("This checkpoint matches your working files.").foregroundStyle(.secondary)
                    } else {
                        emblem("doc.text.magnifyingglass")
                        Text(selected == nil ? "Choose a checkpoint" : "Preview unavailable").font(.title2.bold())
                        Text("Select a point in the timeline to compare files.").foregroundStyle(.secondary)
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            HStack(spacing: 12) {
                Text("Chat and Git staging stay unchanged.").font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button("Open as new branch", systemImage: "arrow.triangle.branch") { perform("branch") }
                    .disabled(selected == nil)
                Button("Restore files…") { confirm = true }.disabled(diff?.preview.isEmpty != false)
            }.controlSize(.large).padding(16).disabled(busy)
        }
    }

    private func perform(_ operation: String) {
        guard !busy, let s = sessions.first(where: { $0.id == sessionID }) else { return }
        let snapshot = selected
        let preview = diff
        activity = switch operation {
        case "diff": "Comparing files…"
        case "save": "Saving checkpoint…"
        case "restore": "Restoring files…"
        case "branch": "Opening branch…"
        default: "Loading history…"
        }
        busy = true
        errorMessage = ""
        Task {
            defer { busy = false }
            do {
                guard await engine.ensureUp(s.profileID),
                      let url = acResourceBundle.url(forResource: "vm-setup/turn-checkpoints", withExtension: "py")
                else { errorMessage = "Workspace or checkpoint helper unavailable."; return }
                let script = try String(contentsOf: url, encoding: .utf8)
                let command = "cd " + BranchMergeCommands.q(SessionHome.guestPath(s.cwd))
                    + " && python3 -c " + BranchMergeCommands.q(script)
                func call(_ op: String, _ args: [String] = []) async throws -> Data {
                    let tail = ([op] + args).map(BranchMergeCommands.q).joined(separator: " ")
                    let result = try await host.guestExec(profileID: s.profileID, command: command + " " + tail,
                                                         timeout: 60)
                    return Data(result.utf8)
                }
                let decoder = JSONDecoder()
                switch operation {
                case "diff":
                    guard let snapshot else { return }
                    diff = try decoder.decode(Diff.self, from: await call("diff", snapshot.arguments))
                    return
                case "branch":
                    guard let snapshot else { return }
                    let folder = try decoder.decode(Recovery.self, from: await call("branch", snapshot.arguments)).folder
                    guard folder == "recovered-" + snapshot.id, snapshot.id.allSatisfy(\.isNumber) else {
                        errorMessage = "Unexpected checkout path."; return
                    }
                    let id = engine.start(.init(profileID: s.profileID, tool: s.tool, cwd: "~/" + folder,
                                                title: s.title + " · Recovered"))
                    host.ensureUnifiedWindow().selectSession(id)
                    return
                case "restore":
                    guard let snapshot, let preview, let live = engine.store.session(s.id), live.cwd == s.cwd,
                          !live.isDeleted, !live.isLaunching, live.transcriptWorking != true,
                          live.awaitingAnswer != true,
                          live.windowIndex.flatMap({ host.runningSessions[s.profileID]?.agentStatus[$0] }) != .working
                    else { errorMessage = "Wait for the agent to finish and refresh."; return }
                    _ = try await call("restore", snapshot.arguments + [preview.tree])
                case "save": _ = try await call("save")
                default: break
                }
                let updated = try decoder.decode(History.self, from: await call(operation == "toggle" ? "toggle" : "list"))
                history = updated
                diff = nil
                let previous = updated.entries.first { $0.id == snapshot?.id }
                selected = operation == "save" ? updated.entries.first : previous ?? updated.entries.first
                if let selected {
                    activity = "Comparing files…"
                    diff = try decoder.decode(Diff.self, from: await call("diff", selected.arguments))
                }
            } catch {
                diff = nil
                errorMessage = error.localizedDescription
            }
        }
    }
}

/// Keep Git's complete preview selectable, including the stat, binary notices
/// and any truncation warning. Only color +/- lines inside a patch hunk.
private struct TurnPatch: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        view.isEditable = false
        view.isSelectable = true
        view.textContainerInset = NSSize(width: 14, height: 14)
        view.isAutomaticLinkDetectionEnabled = false
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView, view.string != text else { return }
        let body = NSMutableAttributedString()
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 3
        var inHunk = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let value = line.element
            let header = value.hasPrefix("diff --git ")
            let range = value.hasPrefix("@@ ")
            if header { inHunk = false }
            if range { inHunk = true }
            var attributes: [NSAttributedString.Key: Any] = [
                .paragraphStyle: style,
                .font: NSFont.monospacedSystemFont(ofSize: 12, weight: header ? .bold : .regular),
                .foregroundColor: NSColor.labelColor
            ]
            if header || range {
                attributes[.foregroundColor] = NSColor.systemIndigo
                attributes[.backgroundColor] = NSColor.systemIndigo.withAlphaComponent(0.09)
            } else if inHunk && (value.first == "+" || value.first == "-") {
                let color: NSColor = value.first == "+" ? .systemGreen : .systemRed
                attributes[.backgroundColor] = color.withAlphaComponent(0.16)
            }
            if line.offset > 0 { body.append(NSAttributedString(string: "\n", attributes: attributes)) }
            body.append(NSAttributedString(string: String(value), attributes: attributes))
        }
        view.textStorage?.setAttributedString(body)
        view.scrollToBeginningOfDocument(nil)
    }
}
