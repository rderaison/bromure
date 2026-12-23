import Foundation

/// What Teleport needs from the app that holds the workspaces.
@MainActor
protocol TeleportHost: AgentSessionHost, ProfileEditHost {
    var teleportSessions: AgentSessionEngine? { get }
    /// Whether the workspace is up; nil: not one that can take part (an
    /// attached machine, a deleted one).
    func teleportUp(_ id: Profile.ID) -> Bool?
    func subscribedProviders(for profile: Profile) -> Set<ModelProvider>
    func tabAgentStatus(profileID: Profile.ID, window: Int) -> AgentStatus?
}

/// The host's side of Teleport (Teleport.swift says what's asked of it), for
/// its own window and for its clients alike.
@MainActor
final class TeleportEngine {
    private weak var host: (any TeleportHost)?
    /// The transfers under way and the last ones, oldest first.
    private(set) var runs: [TeleportStatus] = []
    private var sources: [UUID: UUID] = [:]

    init(host: any TeleportHost) { self.host = host }

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ s: String) { errorDescription = s }
    }

    /// `remotely`: asked by a client, so a boot's questions go to it.
    func command(_ id: UUID, _ body: [String: Any], remotely: Bool) async -> [String: Any] {
        guard let host, let engine = host.teleportSessions else { return ["error": "no session host"] }
        if body["op"] as? String == "status" {
            guard let run = (body["run"] as? String).flatMap(UUID.init(uuidString:)),
                  let r = runs.first(where: { $0.run == run }) else { return ["error": "unknown run"] }
            return TeleportWire.json(r)
        }
        guard let s = engine.store.session(id), !s.isDeleted, !s.isArchived, !s.isSwitchboard,
              host.teleportUp(s.profileID) != nil,
              let from = host.store.loadAll().first(where: { $0.id == s.profileID })
        else { return ["error": NSLocalizedString("This session can’t be teleported.", comment: "teleport")] }
        switch body["op"] as? String {
        case "plan":
            return TeleportWire.json(await plan(s, from: from, required: refs(body)))
        case "copy":
            do { try copy(body, from: from); return ["ok": true] } catch { return ["error": error.localizedDescription] }
        case "context":
            guard let data = await engine.readableTranscript(s) else {
                return ["error": NSLocalizedString("The conversation can’t be read right now.", comment: "teleport")]
            }
            return ["context": Self.context(data, tool: s.tool)]
        case "start":
            guard let run = (body["run"] as? String).flatMap(UUID.init(uuidString:)),
                  let to = (body["to"] as? String).flatMap(UUID.init(uuidString:)) else { return ["error": "run and to required"] }
            // The same click again (its answer got lost), or a second one
            // while the first goes on.
            if let r = runs.first(where: { $0.run == run || (sources[$0.run] == id && !$0.over) }) { return TeleportWire.json(r) }
            let r = TeleportStatus(run: run, to: to, phase: .waking)
            runs.append(r)
            sources[run] = id
            for old in runs.filter(\.over).dropLast(20) {
                sources[old.run] = nil
                runs.removeAll { $0.run == old.run }
            }
            let required = refs(body) ?? [], checked = body["checked"] as? Bool ?? false
            let message = body["message"] as? String ?? ""
            Task { await transfer(s, run: r, required: required, checked: checked, message: message, remotely: remotely) }
            return TeleportWire.json(r)
        default:
            return ["error": "unknown op"]
        }
    }

    private func refs(_ body: [String: Any]) -> Set<CredentialRef>? {
        (body["required"] as? [String]).map { Set($0.compactMap(CredentialRef.init(wireID:))) }
    }

    // MARK: The plan

    private func issue(_ p: Profile, tool: Profile.Tool, _ host: any TeleportHost) -> String? {
        let subscriptions = host.subscribedProviders(for: p)
        let launch = p.overlaidWithGlobalModels(ModelSettingsStore.shared.effective(for: p), subscribed: subscriptions)
        return TeleportReadiness.modelIssue(tool, launch: launch, subscriptions: subscriptions)
    }

    private func busy(_ s: AgentSession, _ host: any TeleportHost) -> Bool {
        if s.isLaunching || s.transcriptWorking == true { return true }
        guard let tab = s.windowIndex, let status = host.tabAgentStatus(profileID: s.profileID, window: tab) else { return false }
        return status == .working || status == .needsInput
    }

    private func plan(_ s: AgentSession, from: Profile, required: Set<CredentialRef>?) async -> TeleportPlan {
        var need = required, checked = false
        if required == nil {
            let found = await repositoryNeeds(s, from: from)
            checked = found != nil
            // Asleep: go by where it was cloned from.
            need = found ?? TeleportReadiness.suggested(
                in: from, hosts: Set([TeleportReadiness.gitHost(s.cloneURL)].compactMap { $0 }))
        }
        let options = from.teleportOptions
        let needed = options.filter { need?.contains($0) == true }
        guard let host, let engine = host.teleportSessions else {
            return TeleportPlan(from: from.name, options: [], required: [], checked: false, destinations: [])
        }
        let live = engine.store.sessions.filter { !$0.isDeleted && !$0.isArchived && $0.endedAt == nil }
        let list = host.store.loadAll().compactMap { p -> TeleportPlan.Destination? in
            guard p.id != from.id, let up = host.teleportUp(p.id), !host.workspaceStopping(p.id) else { return nil }
            let there = live.filter { $0.profileID == p.id }
            return .init(id: p.id, name: p.name, memoryGB: p.memoryMB.map { $0 / 1024 } ?? p.memoryGB, running: up,
                         busy: there.filter { busy($0, host) }.count, open: there.count,
                         issue: issue(p, tool: s.tool, host),
                         missing: needed.compactMap { ref in
                             let status = p.teleportStatus(ref, from: from)
                             return status == .present ? nil
                                 : .init(id: ref.id, title: from.teleportTitle(ref), copies: status == .missing)
                         })
        }
        return TeleportPlan(from: from.name, options: options.map { .init(id: $0.id, title: from.teleportTitle($0)) },
                            required: needed.map(\.id), checked: checked, destinations: list,
                            going: runs.first { sources[$0.run] == s.id && !$0.over })
    }

    /// The saved credentials the repository's own remotes call for; nil when
    /// its workspace can't be asked now.
    private func repositoryNeeds(_ s: AgentSession, from: Profile) async -> Set<CredentialRef>? {
        guard let host, host.teleportUp(from.id) == true,
              let out = try? await host.guestExec(profileID: from.id, command: TeleportReadiness.hostCommand(s.cwd), timeout: 5)
        else { return nil }
        return TeleportReadiness.suggested(
            in: from, hosts: Set(out.split(whereSeparator: \.isNewline).map { TeleportReadiness.host(String($0)) }))
    }

    /// The end of the conversation, for the handoff.
    nonisolated static func context(_ transcript: Data, tool: Profile.Tool) -> String {
        let lines = AgentTranscript.parse(transcript, agent: tool.rawValue).compactMap { item -> String? in
            switch item.kind {
            case .userText(let text): return "User: " + text
            case .assistantText(let text): return "Agent: " + text
            default: return nil
            }
        }
        return String(lines.suffix(6).joined(separator: "\n").suffix(6000))
    }

    // MARK: A credential's copy

    /// The user saw these names on the button they pressed: anything renamed
    /// or changed since is asked again.
    private func copy(_ body: [String: Any], from: Profile) throws {
        let changed = Failure(NSLocalizedString("Something changed in the meantime. Check the credentials again.", comment: "teleport"))
        guard let host, let to = (body["to"] as? String).flatMap(UUID.init(uuidString:)),
              let item = (body["item"] as? String).flatMap(CredentialRef.init(wireID:)),
              let old = host.store.loadAll().first(where: { $0.id == to }),
              from.name == body["from"] as? String, old.name == body["name"] as? String,
              from.teleportTitle(item) == body["title"] as? String,
              host.teleportUp(to) != nil, !host.workspaceStopping(to) else { throw changed }
        var updated = old
        guard updated.addTeleportCredential(item, from: from) else { throw changed }
        try host.persistEditedProfile(&updated, editing: old, generateSSH: false)
        host.applyLiveEditToRunningSession(updated)
    }

    // MARK: The transfer

    private func update(_ run: UUID, _ change: (inout TeleportStatus) -> Void) {
        if let i = runs.firstIndex(where: { $0.run == run }) { change(&runs[i]) }
    }

    /// Whether the transfer can go on; asked again after each wait.
    private func check(_ s: AgentSession, to target: UUID, required: Set<CredentialRef>) throws {
        guard let host, let engine = host.teleportSessions else { throw Failure("no session host") }
        let saved = host.store.loadAll()
        guard s.profileID != target, host.teleportUp(s.profileID) != nil, host.teleportUp(target) != nil,
              !host.workspaceStopping(target),
              let from = saved.first(where: { $0.id == s.profileID }), let to = saved.first(where: { $0.id == target }),
              let live = engine.store.session(s.id), !live.isDeleted, !live.isArchived,
              live.tool == s.tool, live.cwd == s.cwd, live.profileID == s.profileID else {
            throw Failure(NSLocalizedString("The session or its destination changed. Try again.", comment: "teleport"))
        }
        guard !busy(live, host), live.awaitingAnswer != true else {
            throw Failure(NSLocalizedString("The agent is busy. Teleport it once it’s done.", comment: "teleport"))
        }
        if let issue = issue(to, tool: s.tool, host) { throw Failure(to.name + " · " + issue) }
        for ref in required where !from.teleportOptions.contains(ref) || to.teleportStatus(ref, from: from) != .present {
            throw Failure(String(format: NSLocalizedString("%@ needs %@ credentials.", comment: "teleport: workspace, service"),
                                 to.name, from.teleportTitle(ref)))
        }
    }

    private func transfer(_ s: AgentSession, run r: TeleportStatus, required: Set<CredentialRef>, checked: Bool,
                          message: String, remotely: Bool) async {
        do {
            try check(s, to: r.to, required: required)
            guard let host, let engine = host.teleportSessions, await engine.ensureUp(s.profileID, remotely: remotely)
            else { throw Failure(NSLocalizedString("The session’s workspace didn’t start.", comment: "teleport")) }
            if !checked, let from = host.store.loadAll().first(where: { $0.id == s.profileID }),
               let found = await repositoryNeeds(s, from: from), !found.isSubset(of: required) {
                update(r.run) { $0.required = required.union(found).map(\.id).sorted() }
                throw Failure(NSLocalizedString("The repository needs more credentials than were listed. Check the destination again.", comment: "teleport"))
            }
            guard await engine.ensureUp(r.to, remotely: remotely)
            else { throw Failure(NSLocalizedString("The destination didn’t start.", comment: "teleport")) }
            update(r.run) { $0.phase = .copying }
            let relay = TeleportRelay { try await host.guestExec(profileID: $0, command: $1, timeout: $2) }
            let cwd = try await relay.transfer(from: s.profileID, cwd: s.cwd, to: r.to,
                                               check: { try self.check(s, to: r.to, required: required) },
                                               progress: { p in self.update(r.run) { $0.percent = p } })
            let new = engine.start(.init(profileID: r.to, tool: s.tool, cwd: cwd, openingMessage: message,
                                         title: s.title + " · Teleport"), remotely: remotely)
            update(r.run) { $0.phase = .done; $0.percent = 100; $0.session = new }
        } catch {
            update(r.run) { $0.phase = .failed; $0.why = error.localizedDescription }
        }
    }
}

/// Relays bounded blocks over the guests' existing bridges: no host file, no
/// guest-to-guest connection, no shared key. Integration tests use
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
        guard source != target, let url = acResourceBundle.url(forResource: "vm-setup/teleport", withExtension: "py"),
              FileManager.default.fileExists(atPath: url.path)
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
