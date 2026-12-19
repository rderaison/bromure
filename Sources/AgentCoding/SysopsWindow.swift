import SwiftUI
import AppKit

extension ACAppDelegate {
    @objc func connectSysops(_ sender: Any?) {
        if let window = sysopsWindow, window.isVisible {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 490, height: 320),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Connect to Sysops"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentViewController = NSHostingController(rootView: SysopsView(
            machines: profiles.filter { profile in
                !profile.mcpServers.contains { $0.enabled && $0.name == "infrastructure" }
            }.map { ($0.id, $0.name) },
            start: { [weak self, weak window] id in
                guard let self, self.profile(for: id) != nil else {
                    SysopsLink.connections.removeValue(forKey: id)?.disconnect()
                    return
                }
                window?.close()
                let sid = self.agentSessionEngine.start(.init(
                    profileID: id, tool: .claude, title: "Sysops",
                    instructions: SysopsLink.instructions))
                let w = self.ensureUnifiedWindow()
                w.makeKeyAndOrderFront(nil)
                w.selectSession(sid)
            }))
        sysopsWindow = window
        window.center()
        window.makeKeyAndOrderFront(nil)
    }
}

private struct SysopsView: View {
    let machines: [(id: UUID, name: String)]
    let start: (UUID) -> Void
    @State private var pending: SysopsLink?
    @State private var selected: UUID?
    @State private var address = ""
    @State private var problem: String?
    @State private var login: Task<Void, Never>?
    @State private var attempt: UUID?
    private var machine: UUID? { selected ?? machines.first?.id }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Sysops for Claude", systemImage: "server.rack").font(.title2.bold())
            if let id = machine {
                Picker("Local VM", selection: Binding(get: { id }, set: { selected = $0; problem = nil })) {
                    ForEach(machines, id: \.id) { m in Text(m.name).tag(m.id) }
                }.disabled(login != nil || pending != nil)
                if let link = pending {
                    Text("Choose one group for inventory and new jobs in this VM.")
                    ScrollView {
                        VStack(alignment: .leading) {
                            ForEach(link.groups, id: \.name) { group in
                                Button {
                                    link.choose(group.name)
                                    activate(link, id)
                                } label: {
                                    VStack(alignment: .leading) {
                                        Text("\(group.name) · \(group.hosts) hosts").bold()
                                        Text(group.operations.joined(separator: ", ")).font(.caption)
                                    }.frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                        }
                    }.frame(height: 165)
                    Button("Cancel") { cancel() }
                } else if let link = SysopsLink.connections[id] {
                    Text(link.endpoint.absoluteString).textSelection(.enabled)
                    Text("Group: \(link.selectedGroup ?? "")")
                    Text("Connected until you disconnect or quit AC. Disconnecting does not cancel jobs already submitted.")
                    HStack {
                        Button("Disconnect", role: .destructive) {
                            SysopsLink.connections.removeValue(forKey: id)?.disconnect()
                            address = link.endpoint.absoluteString
                        }
                        Spacer()
                        Button("Start Claude") { start(id) }.buttonStyle(.borderedProminent)
                    }
                } else {
                    TextField("https://sysops.example.com", text: $address)
                        .textFieldStyle(.roundedBorder).disabled(login != nil)
                    Text("Use a dedicated VM. All agents and processes in this VM can use the groups you grant in Sysops until you disconnect or quit AC.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if let problem { Text(problem).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
                    HStack {
                        if login != nil {
                            ProgressView().controlSize(.small)
                            Text("Waiting for Sysops…")
                            Spacer()
                            Button("Cancel") { cancel() }
                        } else {
                            Spacer()
                            Button("Sign in and start Claude") { connect(id) }
                                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                                .disabled(address.isEmpty)
                        }
                    }
                }
            } else {
                Text("Set up a local Claude VM with the built-in infrastructure MCP server enabled.")
            }
        }.padding(24).frame(width: 490).onDisappear { cancel() }
    }

    private func activate(_ link: SysopsLink, _ id: UUID) {
        pending = nil
        SysopsLink.connections[id] = link
        start(id)
    }

    private func cancel() {
        pending?.disconnect()
        pending = nil
        attempt = nil
        login?.cancel()
        login = nil
    }

    private func connect(_ id: UUID) {
        let nonce = UUID()
        attempt = nonce
        problem = nil
        login = Task { @MainActor in
            defer { if attempt == nonce { login = nil } }
            do {
                let link = try await SysopsLink.connect(address)
                guard !Task.isCancelled, attempt == nonce else { link.disconnect(); return }
                if link.selectedGroup != nil { activate(link, id) }
                else { pending = link }
            } catch {
                if attempt == nonce { problem = error.localizedDescription }
            }
        }
    }
}
