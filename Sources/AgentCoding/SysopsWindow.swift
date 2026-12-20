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
    @State private var selected: UUID?
    @State private var address = ""
    @State private var problem: String?
    @State private var rejected: SysopsCertificate?
    @State private var login: Task<Void, Never>?
    @State private var attempt: UUID?
    private var machine: UUID? { selected ?? machines.first?.id }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Sysops for Claude", systemImage: "server.rack").font(.title2.bold())
            if let id = machine {
                Picker("Local VM", selection: Binding(get: { id }, set: { selected = $0; problem = nil; rejected = nil })) {
                    ForEach(machines, id: \.id) { m in Text(m.name).tag(m.id) }
                }.disabled(login != nil)
                if let link = SysopsLink.connections[id] {
                    Text(link.endpoint.absoluteString).textSelection(.enabled)
                    if link.certificate != nil {
                        Label("Certificate trusted for this connection only", systemImage: "lock.trianglebadge.exclamationmark")
                            .foregroundStyle(.orange)
                    }
                    Text("Groups at login: \(link.groups.map(\.name).joined(separator: ", "))").lineLimit(3)
                    Text("Connected until you disconnect or quit AC. Disconnecting does not cancel jobs already submitted.")
                    HStack {
                        Button("Disconnect", role: .destructive) {
                            SysopsLink.connections.removeValue(forKey: id)?.disconnect()
                            address = link.endpoint.absoluteString
                        }
                        Spacer()
                        Button("Start Claude") { start(id) }.buttonStyle(.borderedProminent)
                    }
                } else if let certificate = rejected {
                    Label("Untrusted certificate", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                    Text(certificate.endpoint.absoluteString).bold().textSelection(.enabled)
                    Text(certificate.reason).fixedSize(horizontal: false, vertical: true)
                    Text("Verify this SHA-256 fingerprint with your Sysops administrator before continuing. Your browser checks the certificate separately.")
                        .fixedSize(horizontal: false, vertical: true)
                    Text(TrustedUpstreamCertificate.displayFingerprint(certificate.fingerprint))
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button("Cancel") { rejected = nil }.keyboardShortcut(.cancelAction)
                        Spacer()
                        Button("Trust for This Connection") { connect(id, trusting: certificate) }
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

    private func cancel() {
        attempt = nil
        login?.cancel()
        login = nil
    }

    private func connect(_ id: UUID, trusting certificate: SysopsCertificate? = nil) {
        rejected = nil
        let nonce = UUID()
        attempt = nonce
        problem = nil
        login = Task { @MainActor in
            defer { if attempt == nonce { login = nil } }
            do {
                let link = try await SysopsLink.connect(address, trusting: certificate)
                guard !Task.isCancelled, attempt == nonce else { link.disconnect(); return }
                SysopsLink.connections[id] = link
                start(id)
            } catch let issue as SysopsCertificate {
                if attempt == nonce { rejected = issue }
            } catch {
                if attempt == nonce { problem = error.localizedDescription }
            }
        }
    }
}
