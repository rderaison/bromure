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

    var score: Int {
        min(memory, 32) + (running ? 8 : 0) + (familiar ? 6 : 0) - busy * 16 - open
    }

    static func rank(_ inventory: [Self], allowed: Set<UUID>, tool: Profile.Tool, minimum: Int) -> [Self] {
        inventory.filter { allowed.contains($0.id) && $0.tools.contains(tool) && $0.memory >= minimum }
            .sorted { $0.score == $1.score ? $0.id.uuidString < $1.id.uuidString : $0.score > $1.score }
    }
}

extension ACAppDelegate {
    @objc func showDispatch() {
        let window = NSWindow(contentViewController: NSHostingController(rootView: DispatchView(host: self)))
        window.title = "Smart Dispatch & Teleport"
        window.center()
        window.makeKeyAndOrderFront(nil)
    }

    private func activeAgent(_ session: AgentSession) -> Bool {
        if session.isLaunching || session.transcriptWorking == true { return true }
        guard let tab = session.windowIndex else { return false }
        let status = runningSessions[session.profileID]?.agentStatus[tab]
        return status == .working || status == .needsInput
    }

    func dispatchInventory(repo: String) -> [DispatchTarget] {
        profiles.compactMap { p in
            guard let running = workspaceUp(p.id), !workspaceStopping(p.id) else { return nil }
            let sessions = agentSessionEngine.store.sessions.filter { $0.profileID == p.id && !$0.isDeleted }
            let live = sessions.filter { !$0.isArchived && $0.endedAt == nil }
            return DispatchTarget(id: p.id, name: p.name, tools: Set(p.allToolSpecs.map(\.tool)),
                                  memory: p.memoryMB.map { $0 / 1024 } ?? p.memoryGB, running: running,
                                  busy: live.filter { activeAgent($0) }.count,
                                  open: live.count, familiar: !repo.isEmpty && sessions.contains { $0.cloneURL == repo })
        }
    }
}

private struct DispatchView: View {
    let host: ACAppDelegate
    @Environment(\.dismiss) private var dismiss
    @State private var moving = false
    @State private var sourceID: UUID?
    @State private var tool = Profile.Tool.claude
    @State private var minimum = 1
    @State private var allowed = Set<UUID>()
    @State private var repo = ""
    @State private var prompt = ""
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
    private var clone: String { moving ? "" : repo.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var inventory: [DispatchTarget] {
        host.dispatchInventory(repo: clone).filter { !moving || $0.id != source?.profileID }
    }
    private var requested: Profile.Tool { moving ? source?.tool ?? tool : tool }
    private var best: DispatchTarget? {
        DispatchTarget.rank(inventory, allowed: allowed, tool: requested, minimum: minimum).first
    }

    var body: some View {
        let displayed = best
        VStack(alignment: .leading, spacing: 12) {
            Picker("", selection: $moving) {
                Text("Smart Dispatch").tag(false)
                Text("Teleport").tag(true)
            }.pickerStyle(.segmented).labelsHidden()
            if moving {
                Picker("From", selection: $sourceID) {
                    Text("Choose a Git session…").tag(nil as UUID?)
                    ForEach(sources) { s in Text(s.title + " · " + s.cwd).tag(Optional(s.id)) }
                }.onChange(of: sourceID) { _, _ in handoff = ""; allowed.removeAll() }
                HStack {
                    Text("Handoff to a fresh agent")
                    Spacer()
                    Button("Insert recent context") { loadContext() }.disabled(source == nil)
                }
                TextEditor(text: $handoff).frame(height: 75)
                Text("Copies history and nonignored changes, which may contain secrets. The original stays in place.").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                HStack {
                    Picker("Agent", selection: $tool) {
                        ForEach(Profile.Tool.allCases, id: \.self) { Text($0.displayName) }
                    }
                    TextField("Optional repository URL", text: $repo)
                }
                Text("Opening message")
                TextEditor(text: $prompt).frame(height: 90)
            }
            Divider()
            HStack {
                Text("Allowed workspaces").font(.headline)
                Spacer()
                Stepper("At least \(minimum) GB", value: $minimum, in: 1...32)
            }
            ScrollView {
                VStack(alignment: .leading) {
                    ForEach(inventory) { t in
                        let eligible = t.tools.contains(requested) && t.memory >= minimum
                        Toggle(isOn: Binding(get: { allowed.contains(t.id) }, set: {
                            if $0 { allowed.insert(t.id) } else { allowed.remove(t.id) }
                        })) {
                            HStack {
                                Text(t.name)
                                Spacer()
                                if !t.tools.contains(requested) { Text("Missing " + requested.displayName) }
                                if t.familiar { Text("Recent repo") }
                                Text("\(t.memory) GB · \(t.busy) busy · \(t.open) open")
                                Text(t.running ? "Awake" : "Will wake")
                            }.font(.callout)
                        }.disabled(!eligible)
                    }
                }
            }.frame(height: 136)
            if !message.isEmpty { Text(message).font(.callout).textSelection(.enabled) }
            HStack {
                Text(displayed.map { "Selected · " + $0.name } ?? "Select eligible workspaces").bold()
                Spacer()
                Button(moving ? "Review transfer…" : "Start session") {
                    if moving { review = displayed } else { run(displayed?.id) }
                }.buttonStyle(.borderedProminent).disabled(displayed == nil || (moving && source == nil))
            }
        }.padding(20).frame(width: 600).disabled(busy)
        .onChange(of: moving) { _, _ in allowed.removeAll(); message = "" }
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
        if !moving {
            guard !clone.hasPrefix("-"), !clone.contains("\n") else { message = "Invalid URL."; return }
            let id = engine.start(.init(profileID: target, tool: tool, cloneURL: clone.isEmpty ? nil : clone,
                                        openingMessage: prompt))
            host.ensureUnifiedWindow().selectSession(id)
            dismiss()
            return
        }
        guard let s = source else { return }
        busy = true
        message = "Preparing both workspaces…"
        Task {
            defer { busy = false }
            do {
                let cwd = try await host.teleport(s, to: target) { message = "Copying · \($0)%" }
                let id = engine.start(.init(profileID: target, tool: s.tool, cwd: cwd, openingMessage: handoff,
                                            title: s.title + " · Teleport"))
                host.ensureUnifiedWindow().selectSession(id)
                dismiss()
            } catch { message = error.localizedDescription }
        }
    }
}

extension ACAppDelegate {
    /// Relay bounded blocks over the existing guest bridges. No host files,
    /// guest-to-guest connectivity or shared keys required.
    func teleport(_ s: AgentSession, to target: UUID, progress: (Int) -> Void) async throws -> String {
        func failure(_ message: String) -> NSError {
            NSError(domain: "Teleport", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
        func check() throws {
            guard s.profileID != target, workspaceUp(s.profileID) != nil, workspaceUp(target) != nil,
                  profiles.first(where: { $0.id == target })?.allToolSpecs.contains(where: { $0.tool == s.tool }) == true,
                  let live = agentSessionEngine.store.session(s.id), !live.isDeleted, !live.isArchived,
                  live.cwd == s.cwd, live.profileID == s.profileID, !live.isLaunching,
                  !activeAgent(live), live.awaitingAnswer != true else {
                throw failure("Use an idle session and a different workspace configured for its agent.")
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
