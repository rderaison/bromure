import SwiftUI

extension ACAppDelegate {
    @objc func showTurnHistory() {
        let window = NSWindow(contentViewController: NSHostingController(rootView: TurnHistory(host: self)))
        window.title = "Turn Checkpoints"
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

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Picker("Session", selection: $sessionID) {
                    Text("Choose a local VM session…").tag(nil as UUID?)
                    ForEach(sessions) { s in
                        let name = host.profiles.first { $0.id == s.profileID }?.name ?? ""
                        Text(name + " · " + s.title + " · " + s.cwd).tag(Optional(s.id))
                    }
                }.onChange(of: sessionID) { _, _ in
                    history = nil
                    selected = nil
                    diff = nil
                    if sessionID != nil { perform("list") }
                }
                Button("Refresh") { perform("list") }.disabled(sessionID == nil)
            }
            if let history {
                HStack {
                    Text("\(history.entries.count) of 50 · This branch and checkout").foregroundStyle(.secondary)
                    Spacer()
                    Button(history.enabled ? "Pause automatic saves" : "Enable automatic saves") { perform("toggle") }
                    Button("Save now") { perform("save") }
                }
            }
            HStack {
                ScrollView {
                    LazyVStack(spacing: 3) {
                        ForEach(history?.entries ?? []) { row in
                            Button {
                                if selected == row { perform("diff") }
                                else { selected = row }
                            } label: {
                                VStack(alignment: .leading) {
                                    Text(verbatim: row.label).font(.headline)
                                    Text(row.date.formatted(date: .abbreviated, time: .standard)).font(.caption)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(8)
                                .background(selected == row ? Color.accentColor.opacity(0.18) : .clear,
                                            in: RoundedRectangle(cornerRadius: 6))
                                .contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                    }
                }.frame(width: 215)
                .onChange(of: selected) { _, item in
                    diff = nil
                    if item != nil { perform("diff") }
                }
                VStack(alignment: .leading) {
                    Text("Current files → checkpoint").font(.headline)
                    ScrollView([.vertical, .horizontal]) {
                        Text(verbatim: diff.map { $0.preview.isEmpty ? "Files match." : $0.preview }
                             ?? "Select a checkpoint to see what would change.")
                            .font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                    }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }.padding(8)
            }
            if !errorMessage.isEmpty { Text(verbatim: errorMessage).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Text("File history only. Chat and Git staging stay as they are.").foregroundStyle(.secondary)
                Spacer()
                Button("Open as new branch") { perform("branch") }.disabled(selected == nil)
                Button("Restore files…") { confirm = true }.disabled(diff?.preview.isEmpty != false)
            }
        }.padding(16).frame(minWidth: 800, minHeight: 500).disabled(busy)
        .alert("Replace working files with this checkpoint?", isPresented: $confirm) {
            Button("Cancel", role: .cancel) {}
            Button("Restore files", role: .destructive) { perform("restore") }
        } message: {
            Text("This can remove newer files. AC saves a recovery checkpoint first and refuses if the file snapshot changed since preview. Stop other writers before continuing.")
        }
    }

    private func perform(_ operation: String) {
        guard !busy, let s = sessions.first(where: { $0.id == sessionID }) else { return }
        let snapshot = selected
        let preview = diff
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
                selected = nil
                diff = nil
                history = try decoder.decode(History.self, from: await call(operation == "toggle" ? "toggle" : "list"))
            } catch {
                diff = nil
                errorMessage = error.localizedDescription
            }
        }
    }
}
