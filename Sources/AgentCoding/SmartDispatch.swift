import SwiftUI

/// Placement works on an inventory snapshot. A future provisioning service
/// can supply candidates without exposing its credentials to the ranker.
struct DispatchTarget: Identifiable {
    let id: UUID
    let name: String
    let tools: Set<Profile.Tool>
    let memory: Int
    let running: Bool
    let busy: Int
    let open: Int
    let familiar: Bool

    var modelIssue: String?
    var missing: [CredentialRef] = []

    var score: Int {
        min(memory, 32) + (running ? 8 : 0) + (familiar ? 6 : 0) - busy * 16 - open
    }

    static func rank(_ inventory: [Self], allowed: Set<UUID>, tool: Profile.Tool, minimum: Int) -> [Self] {
        inventory.filter { allowed.contains($0.id) && $0.modelIssue == nil && $0.missing.isEmpty && $0.tools.contains(tool) && $0.memory >= minimum }
            .sorted { $0.score == $1.score ? $0.id.uuidString < $1.id.uuidString : $0.score > $1.score }
    }
}

extension ACAppDelegate {
    func showTeleport(from id: UUID) {
        guard let session = sessionRecord(id) else { return }
        let window = NSWindow(contentViewController: NSHostingController(rootView: DispatchView(host: self, sourceID: id)))
        window.title = "Teleport · " + session.title
        window.center()
        window.makeKeyAndOrderFront(nil)
    }

    private func activeAgent(_ session: AgentSession) -> Bool {
        if session.isLaunching || session.transcriptWorking == true { return true }
        guard let tab = session.windowIndex else { return false }
        let status = runningSessions[session.profileID]?.agentStatus[tab]
        return status == .working || status == .needsInput
    }

    func teleportModelIssue(_ p: Profile, tool: Profile.Tool) -> String? {
        let subscriptions = subscribedProviders(for: p)
        let launch = p.overlaidWithGlobalModels(ModelSettingsStore.shared.effective(for: p), subscribed: subscriptions)
        return TeleportReadiness.modelIssue(tool, launch: launch, subscriptions: subscriptions)
    }

    func dispatchInventory(source: Profile, tool: Profile.Tool, required: Set<CredentialRef>) -> [DispatchTarget] {
        profiles.compactMap { p in
            guard p.id != source.id else { return nil }
            guard let running = workspaceUp(p.id), !workspaceStopping(p.id) else { return nil }
            let sessions = agentSessionEngine.store.sessions.filter { $0.profileID == p.id && !$0.isDeleted }
            let live = sessions.filter { !$0.isArchived && $0.endedAt == nil }
            return DispatchTarget(id: p.id, name: p.name, tools: Set(Profile.Tool.allCases),
                                  memory: p.memoryMB.map { $0 / 1024 } ?? p.memoryGB, running: running,
                                  busy: live.filter { activeAgent($0) }.count,
                                  open: live.count, familiar: false,
                                  modelIssue: teleportModelIssue(p, tool: tool),
                                  missing: required.filter { p.teleportStatus($0, from: source) != .present }
                                    .sorted { $0.id < $1.id })
        }
    }
}

private struct CredentialCopy {
    let source: UUID
    let destination: UUID
    let item: CredentialRef
    let title: String
    let from: String
    let to: String
}

private struct DispatchView: View {
    let host: ACAppDelegate
    @Environment(\.dismiss) private var dismiss
    @State private var sourceID: UUID?

    init(host: ACAppDelegate, sourceID: UUID) {
        self.host = host
        _sourceID = State(initialValue: sourceID)
    }
    @State private var tool = Profile.Tool.claude
    @State private var minimum = 1
    @State private var allowed = Set<UUID>()
    @State private var handoff = ""
    @State private var message = ""
    @State private var busy = false
    @State private var review: DispatchTarget?
    private var engine: AgentSessionEngine { host.agentSessionEngine }
    private var sources: [AgentSession] {
        engine.store.sessions.filter { !$0.isArchived && !$0.isDeleted && !$0.isSwitchboard &&
            host.workspaceUp($0.profileID) != nil }
    }
    private var source: AgentSession? { sources.first { $0.id == sourceID } }
    @State private var required = Set<CredentialRef>()
    @State private var copyRequest: CredentialCopy?
    @State private var scanning = false
    @State private var checkedRepository = false
    @State private var inventory: [DispatchTarget] = []
    private var origin: Profile? {
        guard let id = source?.profileID else { return nil }
        return host.profiles.first { $0.id == id }
    }

    private func refresh() {
        guard let origin else { inventory = []; return }
        inventory = host.dispatchInventory(source: origin, tool: requested, required: required)
    }

    private func repositoryRequirements(_ session: AgentSession, origin: Profile) async -> Set<CredentialRef>? {
        guard host.workspaceUp(origin.id) == true,
              let output = try? await host.guestExec(profileID: origin.id,
                  command: TeleportReadiness.hostCommand(session.cwd), timeout: 5) else { return nil }
        let hosts = Set(output.split(whereSeparator: \.isNewline).map { TeleportReadiness.host(String($0)) })
        return TeleportReadiness.suggested(in: origin, hosts: hosts)
    }

    private func detectRequirements() async {
        guard let source, let origin else { scanning = false; return }
        scanning = true
        let inferred = await repositoryRequirements(source, origin: origin)
        guard !Task.isCancelled else { return }
        checkedRepository = inferred != nil
        let fallback = Set([TeleportReadiness.gitHost(source.cloneURL)].compactMap { $0 })
        required = inferred ?? TeleportReadiness.suggested(in: origin, hosts: fallback)
        scanning = false
        refresh()
    }

    private func copyCredential(_ request: CredentialCopy) {
        let saved = host.store.loadAll()
        guard source?.profileID == request.source, required.contains(request.item),
              let from = saved.first(where: { $0.id == request.source }),
              let old = saved.first(where: { $0.id == request.destination }),
              from.name == request.from, old.name == request.to, from.teleportTitle(request.item) == request.title,
              host.workspaceUp(old.id) != nil, !host.workspaceStopping(old.id) else {
            message = "Workspace changed. Review the credentials again."
            return
        }
        var updated = old
        guard updated.addTeleportCredential(request.item, from: from) else {
            message = "Credential changed. Check the workspace settings."
            return
        }
        do {
            try host.persistEditedProfile(&updated, editing: old, generateSSH: false)
            host.applyLiveEditToRunningSession(updated)
            message = "Copied " + request.title + " to " + old.name + "."
        } catch {
            message = "Couldn’t save the credential. " + error.localizedDescription
        }
        refresh()
    }

    @ViewBuilder private func destination(_ t: DispatchTarget, origin: Profile) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: Binding(get: { allowed.contains(t.id) }, set: {
                if $0 { allowed.insert(t.id) } else { allowed.remove(t.id) }
            })) {
                HStack {
                    Text(t.name).fontWeight(.medium)
                    Spacer()
                    Text("\(t.memory) GB · \(t.busy) busy · \(t.open) open")
                    Text(t.running ? "Awake" : "Will wake")
                }
            }.disabled(t.modelIssue != nil || !t.missing.isEmpty || t.memory < minimum || scanning)
            if let target = host.profiles.first(where: { $0.id == t.id }) {
                if let issue = t.modelIssue {
                    HStack {
                        Text(issue).foregroundStyle(.secondary)
                        Spacer()
                        Button("Models…") { host.openEditorWindow(editing: target, category: .localModels) }
                    }.padding(.leading, 20)
                }
                ForEach(t.missing) { ref in
                    let title = origin.teleportTitle(ref)
                    let canCopy = target.teleportStatus(ref, from: origin) == .missing
                    HStack {
                        Text(canCopy ? "Missing " + title + " credentials" : "Check " + title + " credentials")
                        Spacer()
                        if canCopy {
                            Button("Copy…") {
                                copyRequest = CredentialCopy(source: origin.id, destination: t.id, item: ref,
                                    title: title, from: origin.name, to: target.name)
                            }.accessibilityLabel("Copy " + title + " to " + t.name)
                        }
                        Button("Credentials…") { host.openEditorWindow(editing: target, category: .credentials) }
                    }.padding(.leading, 20)
                }
            }
        }.font(.callout).controlSize(.small).padding(.vertical, 5)
    }

    private var requested: Profile.Tool { source?.tool ?? tool }
    private var best: DispatchTarget? {
        DispatchTarget.rank(inventory, allowed: allowed, tool: requested, minimum: minimum).first
    }

    var body: some View {
        let displayed = best
        VStack(alignment: .leading, spacing: 12) {
            Picker("From", selection: $sourceID) {
                Text("Choose a Git session…").tag(nil as UUID?)
                ForEach(sources) { s in Text(s.title + " · " + s.cwd).tag(Optional(s.id)) }
            }.onChange(of: sourceID) { _, _ in handoff = ""; message = ""; inventory = []; required.removeAll(); allowed.removeAll() }
            HStack {
                Text("Handoff to a fresh agent")
                Spacer()
                Button("Insert recent context") { loadContext() }.disabled(source == nil)
            }
            TextEditor(text: $handoff).frame(height: 75)
            Text("Copies history and nonignored changes, which may contain secrets. The original stays in place.").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack {
                Text("Destination").font(.headline)
                if scanning { ProgressView().controlSize(.small) }
                if let origin, !origin.teleportOptions.isEmpty {
                    Menu("Required credentials (\(required.count))") {
                        ForEach(origin.teleportOptions) { ref in
                            Toggle(origin.teleportTitle(ref), isOn: Binding(get: { required.contains(ref) }, set: {
                                if $0 { required.insert(ref) } else { required.remove(ref) }
                                refresh()
                            }))
                        }
                    }.fixedSize().disabled(scanning)
                }
                Spacer()
                Stepper("At least \(minimum) GB", value: $minimum, in: 1...32)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    if let origin {
                        ForEach(inventory) { t in
                            destination(t, origin: origin)
                            Divider()
                        }
                    }
                }
            }.frame(height: 218)
            if !message.isEmpty {
                Text(message).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            } else if !scanning && !checkedRepository {
                Text("Review required credentials. Git remotes couldn’t be checked yet.").font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Text(displayed.map { "Selected · " + $0.name } ?? "Select eligible workspaces").bold()
                Spacer()
                Button("Review transfer…") {
                    review = displayed
                }.buttonStyle(.borderedProminent).disabled(scanning || displayed == nil || source == nil)
            }
        }.padding(20).frame(width: 600).disabled(busy)
        .task(id: sourceID) { await detectRequirements() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in refresh() }
        .alert("Copy \(copyRequest?.title ?? "") credentials?",
               isPresented: Binding(get: { copyRequest != nil }, set: { if !$0 { copyRequest = nil } }),
               presenting: copyRequest) { request in
            Button("Cancel", role: .cancel) {}
            Button("Copy to " + request.to) { copyCredential(request) }
        } message: { request in
            Text("Agents in \(request.to) will be able to use this credential from \(request.from). The copy keeps its approval settings and stays in \(request.to) even if you cancel Teleport.")
        }
        .alert("Copy this repository and send the handoff to \(review?.name ?? "")?",
               isPresented: Binding(get: { review != nil }, set: { if !$0 { review = nil } }),
               presenting: review) { target in
            Button("Cancel", role: .cancel) {}
            Button("Teleport") { run(target.id) }
        } message: { _ in
            Text("Only use a destination you trust with all history and unignored files. Remote settings, agent credentials and running processes stay behind.")
        }
    }

    private func loadContext() {
        guard let s = source else { return }
        busy = true
        Task {
            defer { busy = false }
            guard let data = await engine.readableTranscript(s) else { message = "Transcript unavailable."; return }
            let lines = AgentTranscript.parse(data, agent: s.tool.rawValue).compactMap { item -> String? in
                switch item.kind {
                case .userText(let text): return "User: " + text
                case .assistantText(let text): return "Agent: " + text
                default: return nil
                }
            }
            handoff += "\nPrior conversation for context:\n" + lines.suffix(6).joined(separator: "\n").suffix(6000)
            message = "Review the handoff before sending."
        }
    }

    private func run(_ target: UUID?) {
        guard let target, best?.id == target else { message = "Placement changed. Review again."; return }
        guard let s = source else { return }
        busy = true
        message = "Preparing both workspaces…"
        Task {
            defer { busy = false }
            do {
                if !checkedRepository, let origin, !origin.gitHTTPSCredentials.isEmpty,
                   await engine.ensureUp(s.profileID),
                   let found = await repositoryRequirements(s, origin: origin) {
                    checkedRepository = true
                    if !found.isSubset(of: required) {
                        required.formUnion(found)
                        refresh()
                        message = "Found Git credentials after waking the workspace. Review the destination again."
                        return
                    }
                }
                let cwd = try await host.teleport(s, to: target, required: required) { message = "Copying · \($0)%" }
                let id = engine.start(.init(profileID: target, tool: s.tool, cwd: cwd, openingMessage: handoff,
                                            title: s.title + " · Teleport"))
                host.ensureUnifiedWindow().selectSession(id)
                dismiss()
            } catch { refresh(); message = error.localizedDescription }
        }
    }
}

extension ACAppDelegate {
    /// Relay bounded blocks over the existing guest bridges. No host files,
    /// guest-to-guest connectivity or shared keys required.
    func teleport(_ s: AgentSession, to target: UUID, required: Set<CredentialRef>, progress: (Int) -> Void) async throws -> String {
        func failure(_ message: String) -> NSError {
            NSError(domain: "Teleport", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
        func check() throws {
            guard s.profileID != target, workspaceUp(s.profileID) != nil, workspaceUp(target) != nil,
                  let from = profiles.first(where: { $0.id == s.profileID }),
                  let to = profiles.first(where: { $0.id == target }), !workspaceStopping(target),
                  let live = agentSessionEngine.store.session(s.id), !live.isDeleted, !live.isArchived,
                  live.tool == s.tool, live.cwd == s.cwd, live.profileID == s.profileID, !live.isLaunching,
                  !activeAgent(live), live.awaitingAnswer != true else {
                throw failure("Use an idle session and a different workspace configured for its agent.")
            }
            if let issue = teleportModelIssue(to, tool: s.tool) { throw failure(to.name + " · " + issue) }
            for ref in required where !from.teleportOptions.contains(ref) || to.teleportStatus(ref, from: from) != .present {
                throw failure(to.name + " needs " + from.teleportTitle(ref) + " credentials.")
            }
        }
        try check()
        guard await agentSessionEngine.ensureUp(s.profileID), await agentSessionEngine.ensureUp(target)
        else { throw failure("Could not prepare the workspaces.") }
        let relay = TeleportRelay { id, command, timeout in
            try await self.guestExec(profileID: id, command: command, timeout: timeout)
        }
        return try await relay.transfer(from: s.profileID, cwd: s.cwd, to: target, check: check, progress: progress)
    }
}

/// The VM bridge is the only transport dependency. Integration tests use
/// the same relay through the local AC control socket on throwaway VMs.
@MainActor
struct TeleportRelay {
    let exec: (UUID, String, Int) async throws -> String

    private func guestExec(profileID: UUID, command: String, timeout: Int = 30) async throws -> String {
        try await exec(profileID, command, timeout)
    }

    // The sandbox reads at most 64 KiB for argv plus environment. A
    // 40 KiB argument already fails in a stock VM. Reserve space for
    // the shell wrapper, environment and base64 expansion.
    nonisolated static let teleportBlockSize = 12 * 1024

    func transfer(from source: UUID, cwd: String, to target: UUID,
                  check: () throws -> Void, progress: (Int) -> Void) async throws -> String {
        func failure(_ message: String) -> NSError {
            NSError(domain: "Teleport", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
        try check()
        guard source != target, let url = acResourceBundle.url(forResource: "vm-setup/teleport", withExtension: "py")
        else { throw failure("Invalid destination or missing transfer helper.") }
        let helper = "python3 -c " + BranchMergeCommands.q(try String(contentsOf: url, encoding: .utf8))
        let file = "/tmp/teleport-" + UUID().uuidString
        func cleanup() async {
            for id in [source, target] {
                _ = try? await guestExec(profileID: id, command: "unlink " + file, timeout: 5)
            }
        }
        do {
            let folder = try await copy()
            await cleanup()
            return folder
        } catch {
            await cleanup()
            throw error
        }

        func copy() async throws -> String {
            let info = try await guestExec(profileID: source, command:
                helper + " export " + file + " " + BranchMergeCommands.q(SessionHome.guestPath(cwd)), timeout: 180)
            let fields = info.split(whereSeparator: \.isWhitespace)
            guard fields.count == 2, let size = Int(fields[0]), (1...134217728).contains(size),
                  fields[1].count == 64, fields[1].allSatisfy(\.isHexDigit) else { throw failure("Invalid export.") }
            let block = Self.teleportBlockSize
            for offset in stride(from: 0, to: size, by: block) {
                let cmd = "dd if=\(file) bs=\(block) skip=\(offset / block) count=1 status=none | base64 -w0"
                let text = try await guestExec(profileID: source, command: cmd)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard let data = Data(base64Encoded: text), data.count == min(block, size - offset) else {
                    throw failure("Interrupted reading repository.")
                }
                let out = offset == 0 ? "set -C; umask 077; " : ""
                let redirect = offset == 0 ? ">" : ">>"
                _ = try await guestExec(profileID: target, command:
                    out + "printf %s '\(data.base64EncodedString())' | base64 -d \(redirect) \(file)")
                progress(min(size, offset + block) * 100 / size)
            }
            try check()
            let name = try await guestExec(profileID: target, command:
                helper + " install " + file + " " + String(fields[1]), timeout: 180)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard name.hasPrefix("teleport-"), name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
            else { throw failure("Unexpected destination.") }
            return "~/" + name
        }
    }
}
