import SwiftUI
import AppKit

extension ACAppDelegate {
    func restoreSysops(_ id: UUID) async {
        guard let profile = profile(for: id),
              !profile.mcpServers.contains(where: { $0.enabled && $0.name == "infrastructure" }) else { return }
        await SysopsLogins.shared.restore(id)
        bindSysopsFiles(id)
    }

    func bindSysopsFiles(_ id: UUID) {
        if let connection = SysopsLink.connections[id] {
            connection.guestFiles = { [weak self, weak connection] op in
                guard let self, let connection, op["op"] as? String == "remove" || SysopsLink.connections[id] === connection else {
                    throw SysopsLink.Failure("Sysops disconnected.")
                }
                _ = try await self.guestFileOp(profileID: id, op: op, timeout: 60)
            }
        }
    }

    @objc func connectSysops(_ sender: Any?) {
        if let window = sysopsWindow, window.isKeyWindow { return }
        let remote = keyRemoteWindow
        let controller = remote?.controller
        guard controller != nil || !ClientOnlyMode.isOn else { return }
        let preferred = remote.map { $0.workspaceInView ?? $0.workspaceOnStage } ?? unifiedWindow?.machineOnStage
        let machines = (controller?.profiles ?? profiles).filter { profile in
            SysopsWorkspace.eligible(profile) && controller?.agentHostWorkspaces.contains(profile.id) != true
                && controller?.isAgentHost != true
        }
        sysopsWindow?.close()
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 524, height: 340),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Connect to Sysops"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentViewController = NSHostingController(rootView: SysopsView(
            machines: machines.map { ($0.id, $0.name) }, preferred: preferred,
            remote: controller,
            restore: { [weak self] in await self?.restoreSysops($0) },
            start: { [weak self, weak window, weak remote] id in
                if let controller {
                    guard let remote, controller.connected, controller.profilesByID[id] != nil else {
                        throw SysopsLink.Failure("Reconnect to the original server and open Connect to Sysops again.")
                    }
                    try await remote.startSysopsSession(id)
                    window?.close()
                    return
                }
                guard let self, self.profile(for: id) != nil else {
                    SysopsLink.connections.removeValue(forKey: id)?.disconnect()
                    return
                }
                self.bindSysopsFiles(id)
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
    let preferred: UUID?
    let remote: RemoteHostController?
    let restore: (UUID) async -> Void
    let start: (UUID) async throws -> Void
    @ObservedObject private var logins = SysopsLogins.shared
    @State private var remember = true
    @State private var selected: UUID?
    @State private var address = ""
    @State private var problem: String?
    @State private var rejected: SysopsCertificate?
    @State private var login: Task<Void, Never>?
    @State private var attempt: UUID?
    private var machine: UUID? {
        selected ?? machines.first(where: { $0.id == preferred })?.id ?? machines.first?.id
    }

    @State private var accessIssue: SysopsLink.AccessIssue?
    @FocusState private var enteringURL: Bool
    @Environment(\.colorScheme) private var scheme
    private var accent: Color {
        scheme == .dark ? Color(red: 0.51, green: 0.71, blue: 1) : Color(red: 0.13, green: 0.33, blue: 0.77)
    }
    @State private var remoteStatus: SysopsStatus?
    @State private var remoteIssue: String?
    @State private var checked: UUID?
    @State private var checking = false
    private var link: SysopsStatus? {
        if remote != nil { return checked == machine ? remoteStatus : nil }
        return machine.flatMap { SysopsLink.connections[$0] }.map(SysopsStatus.init)
    }
    private func failure(_ id: UUID) -> String? {
        remote == nil ? logins.failures[id] : remoteIssue
    }
    private var controlFill: Color { scheme == .dark ? .white.opacity(0.06) : .white.opacity(0.91) }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            heading
            if let id = machine {
                fields(id)
                if remote == nil ? logins.restoring[id] != nil : checking || checked != id {
                    ProgressView("Checking saved access…").controlSize(.small)
                } else if let link {
                    connected(id, link)
                } else if let failure = failure(id) {
                    Text(failure).foregroundStyle(.secondary)
                    if let problem { Text(problem) }
                    HStack {
                        if remote == nil || remoteIssue != nil && problem == nil { Button("Forget login") { forget(id) } }
                        Spacer()
                        Button("Retry") { Task { await check(id) } }.buttonStyle(.borderedProminent)
                    }
                } else if let certificate = rejected {
                    certificateReview(id, certificate)
                } else {
                    if let accessIssue {
                        guidance(accessIssue)
                    } else if let problem {
                        Label {
                            Text(verbatim: problem).textSelection(.enabled)
                        } icon: {
                            Image(systemName: "info.circle.fill").foregroundStyle(accent)
                        }.font(.callout).fixedSize(horizontal: false, vertical: true)
                    }
                    signIn(id)
                }
            } else {
                Label("Choose a VM workspace with the built-in Infrastructure MCP server enabled. A custom server named infrastructure takes its place.",
                      systemImage: "desktopcomputer.trianglebadge.exclamationmark")
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 26).padding(.top, 8).padding(.bottom, 24)
        .frame(width: 524).fixedSize(horizontal: false, vertical: true)
        .background {
            LinearGradient(colors: [accent.opacity(0.09), .clear], startPoint: .topLeading, endPoint: .bottomTrailing)
                .background(Color(nsColor: .windowBackgroundColor)).ignoresSafeArea()
        }
        .onChange(of: address) { _, _ in accessIssue = nil; problem = nil }
        .task(id: machine) { if let machine { await check(machine) } }
        .onDisappear { cancel() }
    }

    private var heading: some View {
        HStack(spacing: 14) {
            Image(systemName: "server.rack").font(.system(size: 24, weight: .medium))
                .foregroundStyle(.white).frame(width: 48, height: 48)
                .background(LinearGradient(colors: [.indigo, .blue], startPoint: .topLeading, endPoint: .bottomTrailing),
                            in: RoundedRectangle(cornerRadius: 14))
                .shadow(color: .indigo.opacity(0.2), radius: 7, y: 3)
            VStack(alignment: .leading, spacing: 4) {
                Text(link == nil ? "Connect to Sysops" : "Connected to Sysops")
                    .font(.system(size: 22, weight: .semibold))
                Text(remote.map { "Server · " + $0.host.name } ?? (link == nil ? "Choose where Claude will manage your hosts." : "Access is shared across this workspace."))
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private func fields(_ id: UUID) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                fieldTitle("Workspace", "desktopcomputer")
                Menu {
                    ForEach(machines, id: \.id) { m in
                        Button {
                            selected = m.id
                            problem = nil
                            accessIssue = nil
                            rejected = nil
                        } label: {
                            if m.id == id { Label(m.name, systemImage: "checkmark") }
                            else { Text(verbatim: m.name) }
                        }
                    }
                } label: {
                    HStack {
                        Text(verbatim: machines.first { $0.id == id }?.name ?? "").lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Image(systemName: "chevron.up.chevron.down").font(.caption.bold()).foregroundStyle(.secondary)
                    }.contentShape(Rectangle())
                }.menuStyle(.borderlessButton).menuIndicator(.hidden)
                    .frame(maxWidth: .infinity, alignment: .leading).disabled(login != nil)
            }.padding(.horizontal, 15).frame(height: 46)
            Divider().padding(.leading, 15)
            HStack(spacing: 10) {
                fieldTitle("Sysops URL", "globe")
                if let endpoint = link?.endpoint ?? rejected?.endpoint {
                    Text(verbatim: endpoint.deletingLastPathComponent().absoluteString)
                        .textSelection(.enabled).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    TextField("https://sysops.example.com", text: $address)
                        .accessibilityLabel("Sysops URL").textFieldStyle(.plain)
                        .focused($enteringURL).disabled(login != nil)
                }
            }.padding(.horizontal, 15).frame(minHeight: 46)
            .background(enteringURL ? accent.opacity(0.045) : .clear)
        }
        .background(controlFill, in: RoundedRectangle(cornerRadius: 14))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(.primary.opacity(0.09)))
    }

    private func fieldTitle(_ title: LocalizedStringKey, _ icon: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).frame(width: 18)
            Text(title).font(.callout.weight(.medium))
        }.foregroundStyle(.secondary).frame(width: 106, alignment: .leading)
    }

    private func guidance(_ issue: SysopsLink.AccessIssue) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "person.2.badge.gearshape").font(.title3).foregroundStyle(accent)
            VStack(alignment: .leading, spacing: 7) {
                Text(issue.localizedDescription).font(.headline)
                Text(issue.guidance).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                if issue != .unreadable, let url = SysopsLink.settingsURL(for: address) {
                    Link(destination: url) {
                        HStack(spacing: 5) {
                            Text("Open Coding agents settings").fontWeight(.semibold)
                            Image(systemName: "arrow.up.right").font(.caption.bold())
                        }
                    }.foregroundStyle(accent).help(url.absoluteString).padding(.top, 4)
                }
            }
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
    }

    private func signIn(_ id: UUID) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            Label {
                Text("Use a dedicated workspace. All agents and processes in it share access. Downloads stay in the VM after disconnect.")
                    .lineSpacing(2).fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "lock.shield")
            }.font(.callout).foregroundStyle(.secondary)
            if let remote {
                Text("Sign in on this Mac. The login will be sent to \(remote.host.name) for this workspace.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Toggle(remote == nil ? "Remember this workspace in Keychain" : "Remember this login on the server", isOn: $remember)
                .disabled(login != nil)
            HStack(spacing: 10) {
                if login != nil {
                    ProgressView().controlSize(.small)
                    Text("Waiting for Sysops…").foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancel") { cancel() }.keyboardShortcut(.cancelAction)
                } else {
                    if accessIssue == nil, let url = SysopsLink.settingsURL(for: address) {
                        Link(destination: url) {
                            Label("Coding agents settings", systemImage: "arrow.up.right.square")
                        }.font(.callout).foregroundStyle(accent).help(url.absoluteString)
                    } else {
                        Text("Opens in your browser").font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(accessIssue == nil && problem == nil ? "Sign in and start Claude" : "Try signing in again") {
                        connect(id)
                    }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                        .disabled(address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }.controlSize(.large)
        }
    }

    private func certificateReview(_ id: UUID, _ certificate: SysopsCertificate) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Verify this server’s certificate", systemImage: "exclamationmark.triangle.fill").font(.headline)
                .foregroundStyle(.orange)
            Text(certificate.reason).fixedSize(horizontal: false, vertical: true)
            Text("Confirm this SHA-256 fingerprint with your Sysops admin before continuing. Your browser checks the certificate separately.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text(TrustedUpstreamCertificate.displayFingerprint(certificate.fingerprint))
                .font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true).padding(12)
                .background(controlFill, in: RoundedRectangle(cornerRadius: 10))
            HStack {
                Button("Cancel") { rejected = nil }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(remember ? "Trust and Remember Certificate" : "Trust for This Connection") { connect(id, trusting: certificate) }
            }.controlSize(.large).padding(.top, 6)
        }
    }

    private func connected(_ id: UUID, _ link: SysopsStatus) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if link.pinned {
                Label(!link.remembered ? "Certificate trusted for this connection only" : "Certificate pinned for this workspace", systemImage: "lock.trianglebadge.exclamationmark")
                    .foregroundStyle(.orange)
            }
            if !link.families.isEmpty {
                Label("Data at sign-in", systemImage: "chart.bar.doc.horizontal").font(.headline)
                Text(link.families.map { $0.capitalized }.joined(separator: " · ")).textSelection(.enabled)
            }
            if !link.groups.isEmpty {
                Label("Groups at sign-in", systemImage: "checkmark.circle.fill").font(.headline)
                Text(link.groups.joined(separator: ", ")).lineLimit(3).textSelection(.enabled)
            } else {
                Label("Data only. Host jobs are unavailable.", systemImage: "eye")
            }
            if let warning = failure(id) ?? problem { Text(warning).foregroundStyle(.orange) }
            Text(!link.remembered ? "Access ends on disconnect or when the host quits." : "Reconnects after restart. Disconnect removes the saved login. Submitted jobs keep running.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Disconnect", role: .destructive) {
                    forget(id)
                    address = link.endpoint.deletingLastPathComponent().absoluteString
                    selected = id
                }
                Spacer()
                if login != nil { ProgressView().controlSize(.small) }
                Button("Start Claude") {
                    login = Task { @MainActor in
                        defer { login = nil }
                        do { try await start(id) } catch { problem = error.localizedDescription }
                    }
                }.buttonStyle(.borderedProminent)
            }.controlSize(.large).disabled(login != nil)
        }
    }

    private func command(_ controller: RemoteHostController, _ id: UUID, _ action: String,
                         grant: SysopsGrant? = nil, seen: String? = nil) async throws -> [String: Any] {
        guard controller.connected, controller.profilesByID[id] != nil else {
            throw SysopsLink.Failure("Reconnect to this server before continuing.")
        }
        var body: [String: Any] = ["action": action, "workspace": id.uuidString]
        if let grant {
            body["grant"] = try JSONEncoder().encode(grant).base64EncodedString()
            body["remember"] = remember
            body["seen"] = seen
        }
        let host = controller.host
        let response = await Task.detached {
            try? RemoteTransport.client(for: host).request("POST", "/sysops/workspace", body: body, recvTimeoutSeconds: 90)
        }.value
        guard let response else {
            throw SysopsLink.Failure("The server didn’t answer. Reopen Connect to Sysops to check the connection.")
        }
        if let raw = response.json["issue"] as? String, let issue = SysopsLink.AccessIssue(rawValue: raw) {
            throw issue
        }
        guard response.status == 200, response.json["connected"] is Bool else {
            if response.status == 404 && response.json["workspace"] == nil {
                throw SysopsLink.Failure("Update the remote Bromure server to connect to Sysops.")
            }
            throw SysopsLink.Failure(response.json["error"] as? String ?? "Update the remote server to use Sysops.")
        }
        return response.json
    }

    private func check(_ id: UUID) async {
        guard let remote else { await restore(id); return }
        checking = true
        problem = nil
        remoteIssue = nil
        remoteStatus = nil
        defer { if !Task.isCancelled, machine == id { checking = false; checked = id } }
        do {
            let result = try await command(remote, id, "status")
            guard !Task.isCancelled, machine == id else { return }
            remoteIssue = result["problem"] as? String
            remoteStatus = (result["status"] as? [String: Any]).flatMap(SysopsStatus.init(wire:))
        } catch {
            guard !Task.isCancelled, machine == id else { return }
            remoteIssue = error.localizedDescription
            problem = "Check your connection or update the remote server, then retry."
        }
    }

    private func forget(_ id: UUID) {
        if let remote {
            login = Task { @MainActor in
                defer { login = nil }
                do {
                    _ = try await command(remote, id, "forget")
                    remoteStatus = nil
                    remoteIssue = nil
                    problem = nil
                } catch { problem = error.localizedDescription }
            }
            return
        }
        do { try logins.forget(id); problem = nil }
        catch { problem = error.localizedDescription }
    }

    private func cancel() {
        attempt = nil
        login?.cancel()
        login = nil
    }

    private func connect(_ id: UUID, trusting certificate: SysopsCertificate? = nil) {
        rejected = nil
        accessIssue = nil
        enteringURL = false
        let nonce = UUID()
        attempt = nonce
        problem = nil
        login = Task { @MainActor in
            defer { if attempt == nonce { login = nil } }
            do {
                let link = try await SysopsLink.connect(address, trusting: certificate, forHandoff: remote != nil)
                guard !Task.isCancelled, attempt == nonce else { link.disconnect(); return }
                if let remote {
                    // After a dropped reply the server may already own the grant.
                    defer { link.finishHandoff() }
                    let result = try await command(remote, id, "connect", grant: link.grant(for: id), seen: link.seenFingerprint)
                    guard !Task.isCancelled, attempt == nonce else { return }
                    guard let status = result["status"] as? [String: Any], let installed = SysopsStatus(wire: status) else {
                        throw SysopsLink.Failure("The server didn’t confirm the connection. Reopen Connect to Sysops.")
                    }
                    remoteStatus = installed
                    try await start(id)
                    return
                }
                do {
                    if remember { try logins.remember(link, for: id) }
                    else { try logins.forget(id) }
                } catch {
                    link.disconnect()
                    problem = error.localizedDescription
                    return
                }
                SysopsLink.connections[id] = link
                try await start(id)
            } catch let issue as SysopsCertificate {
                if attempt == nonce { rejected = issue }
            } catch let issue as SysopsLink.AccessIssue {
                if attempt == nonce { accessIssue = issue }
            } catch MCPOAuthBroker.BrokerError.accessDenied {
                if attempt == nonce { accessIssue = .denied }
            } catch MCPOAuthBroker.BrokerError.authorizationCancelled {
                if attempt == nonce { problem = "Sign-in didn’t finish. Try again and complete the steps in your browser." }
            } catch {
                guard attempt == nonce else { return }
                if (try? SysopsLink.endpoint(for: address)) == nil {
                    problem = "Enter the HTTPS address of your Sysops console, such as https://sysops.example.com."
                } else if error is URLError {
                    problem = "Couldn’t reach Sysops. Check the console address and your network connection."
                } else {
                    problem = error.localizedDescription
                }
            }
        }
    }
}
