import Foundation

/// A Mac or PC attached with Bromure Sidecar, as a session's source.
struct TeleportMachine {
    var name: String
    var connected: Bool
}

/// What Teleport needs from the app that holds the workspaces.
@MainActor
protocol TeleportHost: AgentSessionHost, ProfileEditHost {
    var teleportSessions: AgentSessionEngine? { get }
    /// Whether the workspace is up; nil: not one that can take part (an
    /// attached machine, a deleted one).
    func teleportUp(_ id: Profile.ID) -> Bool?
    /// The attached machine with that id.
    func teleportMachine(_ id: Profile.ID) -> TeleportMachine?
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

    /// A package for another server, and what came from one (by run).
    private struct Outgoing {
        var answer = TeleportPack(phase: .waking)
        var package: TeleportRelay.Package?
        var used = Date()
    }
    private struct Incoming {
        let to: UUID
        let tool: Profile.Tool
        let needs: [TeleportPlan.Credential]
        let title: String, message: String
        let file: String
        var received = 0
        var writing = false, installing = false
        /// Dropped while it was being installed: no session is started.
        var stopped = false
        var used = Date()
    }
    private var outgoing: [UUID: Outgoing] = [:]
    private var incoming: [UUID: Incoming] = [:]
    /// The client carrying one across went away: what's left of it goes too.
    private static let abandoned: TimeInterval = 600
    private static let atOnce = 4

    /// The git hosts of a machine's session's repository, as last read.
    private var machineHosts: [UUID: Set<String>] = [:]

    init(host: any TeleportHost) { self.host = host }

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ s: String) { errorDescription = s }
    }

    /// `remotely`: asked by a client, so a boot's questions go to it.
    func command(_ id: UUID, _ body: [String: Any], remotely: Bool) async -> [String: Any] {
        guard let host, let engine = host.teleportSessions else { return ["error": "no session host"] }
        let run = (body["run"] as? String).flatMap(UUID.init(uuidString:))
        switch body["op"] as? String {
        case "status":
            if let run { incoming[run]?.used = Date() }
            guard let r = runs.first(where: { $0.run == run }) else { return ["error": "unknown run"] }
            return TeleportWire.json(r)
        case "destinations", "arrive", "put", "install":
            return await receive(body, run: run, host, remotely: remotely)
        case "block":
            guard let run, let package = outgoing[run]?.package, let offset = body["offset"] as? Int,
                  offset >= 0, offset < package.size else { return ["error": "unknown run"] }
            outgoing[run]?.used = Date()
            do { return ["data": try await relay(host).read(package, at: offset)] } catch { return ["error": error.localizedDescription] }
        case "drop":
            guard let run else { return ["error": "run required"] }
            await drop(run)
            // A client that gave up hears if it was done after all.
            return ["ok": true].merging(runs.first { $0.run == run }.map(TeleportWire.json) ?? [:]) { a, _ in a }
        default: break
        }
        guard let s = host.sessionRecord(id), !s.isDeleted, !s.isArchived, !s.isSwitchboard,
              let from = await source(s, refresh: body["op"] as? String == "plan" && body["required"] == nil)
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
        case "pack":
            guard let run else { return ["error": "run required"] }
            if let o = outgoing[run] { outgoing[run]?.used = Date(); return TeleportWire.json(o.answer) }
            guard outgoing.values.filter({ $0.answer.phase != .failed }).count < Self.atOnce else { return ["error": Self.tooMany] }
            outgoing[run] = Outgoing()
            sweep(run)
            let required = refs(body) ?? [], checked = body["checked"] as? Bool ?? false
            Task { await pack(s, run: run, required: required, checked: checked, remotely: remotely) }
            return TeleportWire.json(TeleportPack(phase: .waking))
        case "start":
            guard let run, let to = (body["to"] as? String).flatMap(UUID.init(uuidString:)) else { return ["error": "run and to required"] }
            // The same click again (its answer got lost), or a second one
            // while the first goes on.
            if let r = runs.first(where: { $0.run == run || (sources[$0.run] == id && !$0.over) }) { return TeleportWire.json(r) }
            let r = begin(run, to: to)
            sources[run] = id
            let required = refs(body) ?? [], checked = body["checked"] as? Bool ?? false
            let message = body["message"] as? String ?? ""
            Task { await transfer(s, run: r, required: required, checked: checked, message: message, remotely: remotely) }
            return TeleportWire.json(r)
        default:
            return ["error": "unknown op"]
        }
    }

    private static var stopped: String { NSLocalizedString("It was stopped.", comment: "teleport") }

    private static var tooMany: String {
        NSLocalizedString("Too many sessions are being teleported at once. Try again in a moment.", comment: "teleport")
    }

    private func begin(_ run: UUID, to: UUID) -> TeleportStatus {
        let r = TeleportStatus(run: run, to: to, phase: .waking)
        runs.append(r)
        for old in runs.filter(\.over).dropLast(20) {
            sources[old.run] = nil
            runs.removeAll { $0.run == old.run }
        }
        return r
    }

    private func relay(_ host: any TeleportHost) -> TeleportRelay {
        TeleportRelay(exec: { try await host.guestExec(profileID: $0, command: $1, timeout: $2) },
                      file: { try await host.guestFileOp(profileID: $0, op: $1, timeout: 60) })
    }

    /// The session's workspace, or its machine as one; nil: it can't be sent.
    private func source(_ s: AgentSession, refresh: Bool = false) async -> Profile? {
        guard let host else { return nil }
        if let m = host.teleportMachine(s.profileID) {
            guard m.connected else { return nil }
            if refresh || machineHosts[s.id] == nil,
               let out = try? await host.guestExec(profileID: s.profileID, command: TeleportReadiness.machineHostCommand(s.cwd), timeout: 15) {
                if machineHosts.count > 200 { machineHosts = [:] }
                machineHosts[s.id] = Self.hosts(out)
            }
            return TeleportReadiness.machine(named: m.name, hosts: machineHosts[s.id] ?? [])
        }
        guard host.teleportUp(s.profileID) != nil else { return nil }
        return host.store.loadAll().first { $0.id == s.profileID }
    }

    private static func hosts(_ out: String) -> Set<String> {
        Set(out.split(whereSeparator: \.isNewline).map { TeleportReadiness.host(String($0)) }.filter { !$0.isEmpty })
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
        guard let host else {
            return TeleportPlan(from: from.name, options: [], required: [], checked: false, destinations: [])
        }
        let machine = host.teleportMachine(s.profileID) != nil
        return TeleportPlan(from: from.name,
                            options: options.map { .init(id: $0.id, title: from.teleportTitle($0), need: TeleportNeed($0, in: from)) },
                            required: needed.map(\.id), checked: checked,
                            destinations: destinations(s.tool, from: from, besides: s.profileID, copies: !machine,
                                                       needed: needed.map { ($0, $0.id, from.teleportTitle($0)) }),
                            tool: s.tool.rawValue,
                            going: runs.first { sources[$0.run] == s.id && !$0.over })
    }

    /// This host's workspaces, for an agent `tool` with what it needs of
    /// `from`'s. `copies`: what's missing can be copied from it.
    private func destinations(_ tool: Profile.Tool, from: Profile, besides: UUID?, copies: Bool,
                              needed: [(ref: CredentialRef, id: String, title: String)]) -> [TeleportPlan.Destination] {
        guard let host, let engine = host.teleportSessions else { return [] }
        let live = engine.store.sessions.filter { !$0.isDeleted && !$0.isArchived && $0.endedAt == nil }
        return host.store.loadAll().compactMap { p -> TeleportPlan.Destination? in
            guard p.id != besides, let up = host.teleportUp(p.id), !host.workspaceStopping(p.id) else { return nil }
            let there = live.filter { $0.profileID == p.id }
            return .init(id: p.id, name: p.name, memoryGB: p.memoryMB.map { $0 / 1024 } ?? p.memoryGB, running: up,
                         busy: there.filter { busy($0, host) }.count, open: there.count,
                         issue: issue(p, tool: tool, host),
                         missing: needed.compactMap { need in
                             let status = p.teleportStatus(need.ref, from: from)
                             return status == .present ? nil
                                 : .init(id: need.id, title: need.title, copies: copies && status == .missing,
                                         none: status == .missing ? true : nil)
                         })
        }
    }

    /// The saved credentials the repository's own remotes call for; nil when
    /// its workspace can't be asked now.
    private func repositoryNeeds(_ s: AgentSession, from: Profile) async -> Set<CredentialRef>? {
        guard let host else { return nil }
        // Read as its source was.
        if host.teleportMachine(s.profileID) != nil {
            return machineHosts[s.id].map { TeleportReadiness.suggested(in: from, hosts: $0) }
        }
        guard host.teleportUp(from.id) == true,
              let out = try? await host.guestExec(profileID: from.id, command: TeleportReadiness.hostCommand(s.cwd), timeout: 5)
        else { return nil }
        return TeleportReadiness.suggested(in: from, hosts: Self.hosts(out))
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
              host.teleportMachine(from.id) == nil,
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

    /// Whether the session can leave; asked again after each wait.
    private func check(_ s: AgentSession) throws {
        guard let host, let live = host.sessionRecord(s.id), !live.isDeleted, !live.isArchived,
              live.tool == s.tool, live.cwd == s.cwd, live.profileID == s.profileID,
              host.teleportUp(s.profileID) != nil || host.teleportMachine(s.profileID)?.connected == true else {
            throw Failure(NSLocalizedString("The session or its destination changed. Try again.", comment: "teleport"))
        }
        guard !busy(live, host), live.awaitingAnswer != true else {
            throw Failure(NSLocalizedString("The agent is busy. Teleport it once it’s done.", comment: "teleport"))
        }
    }

    /// Whether `target` can take it; asked again after each wait.
    private func check(_ target: UUID, tool: Profile.Tool, from: Profile,
                       needed: [(ref: CredentialRef, title: String)]) throws {
        guard let host, host.teleportUp(target) != nil, !host.workspaceStopping(target),
              let to = host.store.loadAll().first(where: { $0.id == target }) else {
            throw Failure(NSLocalizedString("The session or its destination changed. Try again.", comment: "teleport"))
        }
        if let issue = issue(to, tool: tool, host) { throw Failure(to.name + " · " + issue) }
        for need in needed where to.teleportStatus(need.ref, from: from) != .present {
            throw Failure(String(format: NSLocalizedString("%@ needs %@ credentials.", comment: "teleport: workspace, service"),
                                 to.name, need.title))
        }
    }

    private func check(_ s: AgentSession, to target: UUID, required: Set<CredentialRef>) async throws {
        try check(s)
        guard s.profileID != target, let from = await source(s) else {
            throw Failure(NSLocalizedString("The session or its destination changed. Try again.", comment: "teleport"))
        }
        // One the source no longer has counts as missing.
        try check(target, tool: s.tool, from: from, needed: required.map { ($0, from.teleportTitle($0)) })
    }

    /// Its workspace up (a machine is), and what its repository turned out to
    /// need that wasn't `required`.
    private func wake(_ s: AgentSession, required: Set<CredentialRef>, checked: Bool, remotely: Bool) async throws -> Set<CredentialRef> {
        guard let host, let engine = host.teleportSessions else { throw Failure("no session host") }
        if host.teleportMachine(s.profileID) == nil {
            guard await engine.ensureUp(s.profileID, remotely: remotely)
            else { throw Failure(NSLocalizedString("The session’s workspace didn’t start.", comment: "teleport")) }
        }
        guard !checked, let from = await source(s, refresh: true), let found = await repositoryNeeds(s, from: from) else { return [] }
        return found.subtracting(required)
    }

    private static var needsMore: Failure {
        Failure(NSLocalizedString("The repository needs more credentials than were listed. Check the destination again.", comment: "teleport"))
    }

    private func transfer(_ s: AgentSession, run r: TeleportStatus, required: Set<CredentialRef>, checked: Bool,
                          message: String, remotely: Bool) async {
        do {
            try await check(s, to: r.to, required: required)
            guard let host, let engine = host.teleportSessions else { throw Failure("no session host") }
            let more = try await wake(s, required: required, checked: checked, remotely: remotely)
            guard more.isEmpty else {
                update(r.run) { $0.required = required.union(more).map(\.id).sorted() }
                throw Self.needsMore
            }
            guard await engine.ensureUp(r.to, remotely: remotely)
            else { throw Failure(NSLocalizedString("The destination didn’t start.", comment: "teleport")) }
            update(r.run) { $0.phase = .copying }
            let cwd = try await relay(host).transfer(from: s.profileID, cwd: s.cwd, to: r.to,
                                                     machine: host.teleportMachine(s.profileID) != nil,
                                                     check: { try await self.check(s, to: r.to, required: required) },
                                                     progress: { p in self.update(r.run) { $0.percent = p } })
            let new = engine.start(.init(profileID: r.to, tool: s.tool, cwd: cwd, openingMessage: message,
                                         title: s.title + " · Teleport"), remotely: remotely)
            update(r.run) { $0.phase = .done; $0.percent = 100; $0.session = new }
        } catch {
            update(r.run) { $0.phase = .failed; $0.why = error.localizedDescription }
        }
    }

    // MARK: To another server

    private func pack(_ s: AgentSession, run: UUID, required: Set<CredentialRef>, checked: Bool, remotely: Bool) async {
        do {
            try check(s)
            let more = try await wake(s, required: required, checked: checked, remotely: remotely)
            guard more.isEmpty else {
                outgoing[run]?.answer.required = required.union(more).map(\.id).sorted()
                throw Self.needsMore
            }
            guard let host else { throw Failure("no session host") }
            try check(s)
            let package = try await relay(host).export(from: s.profileID, cwd: s.cwd,
                                                       machine: host.teleportMachine(s.profileID) != nil)
            // Dropped while it was made.
            guard outgoing[run] != nil else { await relay(host).remove(package.file, at: package.at); return }
            outgoing[run]?.package = package
            outgoing[run]?.used = Date()
            outgoing[run]?.answer = TeleportPack(phase: .packed, size: package.size, sha256: package.sha256)
        } catch {
            outgoing[run]?.answer.phase = .failed
            outgoing[run]?.answer.why = error.localizedDescription
        }
    }

    // MARK: From another server

    /// The needs a client passed on from the other server, stood in for by a
    /// workspace that has them.
    private func needs(_ list: [TeleportPlan.Credential]) -> (from: Profile, needed: [(ref: CredentialRef, id: String, title: String)]) {
        var from = Profile(name: "", tool: .claude, authMode: .token)
        let needed = list.compactMap { c in c.need?.add(to: &from).map { (ref: $0, id: c.id, title: c.title) } }
        return (from, needed)
    }

    private func check(_ i: Incoming) throws {
        let (from, needed) = needs(i.needs)
        try check(i.to, tool: i.tool, from: from, needed: needed.map { ($0.ref, $0.title) })
    }

    private func receive(_ body: [String: Any], run: UUID?, _ host: any TeleportHost, remotely: Bool) async -> [String: Any] {
        let op = body["op"] as? String
        if op == "destinations" || op == "arrive" {
            guard let tool = (body["tool"] as? String).flatMap(Profile.Tool.init(rawValue:)),
                  let list = TeleportWire.read([TeleportPlan.Credential].self, body["needs"]),
                  list.allSatisfy({ $0.need != nil }), list.count <= 100 else {
                return ["error": NSLocalizedString("That server can’t take this session. Update Bromure there.", comment: "teleport")]
            }
            if op == "destinations" {
                let (from, needed) = needs(list)
                return ["destinations": destinations(tool, from: from, besides: nil, copies: false, needed: needed).map(TeleportWire.json)]
            }
            guard let run, let to = (body["to"] as? String).flatMap(UUID.init(uuidString:)) else { return ["error": "run and to required"] }
            if let r = runs.first(where: { $0.run == run }) { return TeleportWire.json(r) }
            guard incoming.count < Self.atOnce else { return ["error": Self.tooMany] }
            let i = Incoming(to: to, tool: tool, needs: list, title: String((body["title"] as? String ?? "").prefix(300)),
                             message: body["message"] as? String ?? "", file: TeleportRelay.guestFile())
            incoming[run] = i
            let r = begin(run, to: to)
            sweep(run)
            Task { await arrive(i, run: run, remotely: remotely) }
            return TeleportWire.json(r)
        }
        guard let run, let i = incoming[run], let r = runs.first(where: { $0.run == run }), r.phase == .copying else {
            // A lost answer to the last step: how it went.
            if op == "install", let r = runs.first(where: { $0.run == run }) { return TeleportWire.json(r) }
            return ["error": "unknown run"]
        }
        incoming[run]?.used = Date()
        if op == "put" {
            guard let offset = body["offset"] as? Int, let text = body["data"] as? String,
                  let data = Data(base64Encoded: text), !data.isEmpty, data.count <= TeleportRelay.block else { return ["error": "data required"] }
            // One sent again after its answer got lost, maybe while the
            // first is still being written: where it's at.
            guard offset == i.received, !i.writing, !i.installing else { return ["received": i.received] }
            guard i.received + data.count <= TeleportRelay.limit else { return ["error": "Transfer exceeds 128 MiB."] }
            incoming[run]?.writing = true
            do {
                try await relay(host).append(text, to: i.file, at: i.to)
                // Dropped meanwhile: this may have made the file again.
                guard incoming[run] != nil else {
                    await relay(host).remove(i.file, at: i.to)
                    return ["error": "unknown run"]
                }
                incoming[run]?.received += data.count
                incoming[run]?.writing = false
                return ["received": i.received + data.count]
            } catch {
                // How much of it was written isn't known: not to be gone on with.
                await fail(run, error)
                return ["error": error.localizedDescription]
            }
        }
        guard !i.writing, let sum = body["sha256"] as? String, sum.count == 64, sum.allSatisfy(\.isHexDigit) else { return ["error": "sha256 required"] }
        if !i.installing {
            incoming[run]?.installing = true
            Task { await install(i, run: run, sha256: sum, remotely: remotely) }
        }
        return TeleportWire.json(r)
    }

    private func arrive(_ i: Incoming, run: UUID, remotely: Bool) async {
        do {
            try check(i)
            guard let host, let engine = host.teleportSessions, await engine.ensureUp(i.to, remotely: remotely)
            else { throw Failure(NSLocalizedString("The destination didn’t start.", comment: "teleport")) }
            try await relay(host).create(i.file, at: i.to)
            guard incoming[run] != nil else { await relay(host).remove(i.file, at: i.to); return }
            incoming[run]?.used = Date()
            update(run) { $0.phase = .copying }
        } catch { await fail(run, error) }
    }

    private func install(_ i: Incoming, run: UUID, sha256: String, remotely: Bool) async {
        do {
            try check(i)
            guard let host, let engine = host.teleportSessions else { throw Failure("no session host") }
            let cwd = try await relay(host).install(i.file, sha256: sha256, at: i.to)
            // Its client gave up, and may be asked to do it all again: one
            // session is enough.
            if incoming[run]?.stopped != false {
                await relay(host).uninstall(cwd, at: i.to)
                throw Failure(Self.stopped)
            }
            let new = engine.start(.init(profileID: i.to, tool: i.tool, cwd: cwd, openingMessage: i.message,
                                         title: i.title + " · Teleport"), remotely: remotely)
            update(run) { $0.phase = .done; $0.percent = 100; $0.session = new }
            await drop(run)
        } catch { await fail(run, error) }
    }

    private func fail(_ run: UUID, _ error: Error) async {
        update(run) { $0.phase = .failed; $0.why = error.localizedDescription }
        await drop(run)
    }

    /// What's left of a crossing here: done, given up, or abandoned.
    private func drop(_ run: UUID) async {
        guard let host else { return }
        if let o = outgoing.removeValue(forKey: run), let p = o.package { await relay(host).remove(p.file, at: p.at) }
        incoming[run]?.stopped = true
        if let i = incoming[run], !i.installing || runs.first(where: { $0.run == run })?.over == true {
            incoming[run] = nil
            update(run) { if !$0.over { $0.phase = .failed; $0.why = Self.stopped } }
            await relay(host).remove(i.file, at: i.to)
        }
    }

    private func sweep(_ run: UUID) {
        Task { [weak self] in
            while let self, let used = self.outgoing[run]?.used ?? self.incoming[run]?.used {
                if Date().timeIntervalSince(used) > Self.abandoned { await self.drop(run) }
                try? await Task.sleep(nanoseconds: 60_000_000_000)
            }
        }
    }
}

/// Moves a package in bounded blocks over the guests' and the machines'
/// existing bridges: no host file, no guest-to-guest connection, no shared
/// key. Integration tests use the same relay through the local AC control
/// socket on throwaway VMs.
@MainActor
struct TeleportRelay {
    let exec: (UUID, String, Int) async throws -> String
    /// A native file op ({"op": "read"…}).
    let file: (UUID, [String: Any]) async throws -> [String: Any]

    /// A made package, where it is.
    struct Package {
        let at: UUID
        let file: String
        let size: Int
        let sha256: String
    }

    nonisolated static let block = 1 << 20
    /// The helpers' 128 MiB, and the archive around it.
    nonisolated static let limit = 129 << 20
    nonisolated static func guestFile() -> String { "/tmp/teleport-" + UUID().uuidString }

    private func failure(_ message: String) -> NSError {
        NSError(domain: "Teleport", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private func helper(_ name: String, _ ext: String) throws -> String {
        guard let url = acResourceBundle.url(forResource: "vm-setup/" + name, withExtension: ext) else { throw failure("Missing transfer helper.") }
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// `machine`: an attached Mac or PC, where only bash, git and tar are
    /// counted on; its /tmp may be anyone's, its home isn't.
    func export(from source: UUID, cwd: String, machine: Bool) async throws -> Package {
        let folder = BranchMergeCommands.q(SessionHome.guestPath(cwd))
        let file = machine ? "/home/ubuntu/.bromure/teleport-" + UUID().uuidString : Self.guestFile()
        let command = machine
            ? try helper("teleport-export", "sh") + "\nteleport_export " + file + " " + folder
            : "python3 -c " + BranchMergeCommands.q(try helper("teleport", "py")) + " export " + file + " " + folder
        do {
            let fields = try await exec(source, command, 180).split(whereSeparator: \.isWhitespace)
            guard fields.count == 2, let size = Int(fields[0]), (1...Self.limit).contains(size),
                  fields[1].count == 64, fields[1].allSatisfy(\.isHexDigit) else { throw failure("Invalid export.") }
            return Package(at: source, file: file, size: size, sha256: String(fields[1]))
        } catch {
            await remove(file, at: source)
            throw error
        }
    }

    /// One block of it, in base64.
    func read(_ p: Package, at offset: Int) async throws -> String {
        let want = min(Self.block, p.size - offset)
        let r = try await file(p.at, ["op": "read", "path": p.file, "offset": offset, "length": want])
        guard let text = r["data"] as? String, Data(base64Encoded: text)?.count == want else {
            throw failure("Interrupted reading repository.")
        }
        return text
    }

    func create(_ path: String, at target: UUID) async throws {
        _ = try await exec(target, "set -C; umask 077; : > " + path, 30)
    }

    func append(_ data: String, to path: String, at target: UUID) async throws {
        _ = try await file(target, ["op": "write", "path": path, "data": data, "append": true])
    }

    /// The new checkout's folder.
    func install(_ path: String, sha256: String, at target: UUID) async throws -> String {
        let name = try await exec(target, "python3 -c " + BranchMergeCommands.q(try helper("teleport", "py"))
                                  + " install " + path + " " + sha256, 180).trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.hasPrefix("teleport-"), name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
        else { throw failure("Unexpected destination.") }
        return "~/" + name
    }

    /// A checkout `install` just made.
    func uninstall(_ folder: String, at id: UUID) async {
        guard folder.hasPrefix("~/teleport-"), !folder.dropFirst(2).contains("/") else { return }
        _ = try? await exec(id, "rm -rf -- " + BranchMergeCommands.q(SessionHome.guestPath(folder)), 60)
    }

    func remove(_ path: String, at id: UUID) async {
        _ = try? await file(id, ["op": "remove", "path": path])
    }

    func transfer(from source: UUID, cwd: String, to target: UUID, machine: Bool = false,
                  check: () async throws -> Void, progress: (Int) -> Void) async throws -> String {
        try await check()
        guard source != target else { throw failure("Invalid destination.") }
        let package = try await export(from: source, cwd: cwd, machine: machine)
        let there = Self.guestFile()
        do {
            try await create(there, at: target)
            for offset in stride(from: 0, to: package.size, by: Self.block) {
                try await append(try await read(package, at: offset), to: there, at: target)
                progress(min(package.size, offset + Self.block) * 100 / package.size)
            }
            try await check()
            let folder = try await install(there, sha256: package.sha256, at: target)
            await remove(package.file, at: source)
            await remove(there, at: target)
            return folder
        } catch {
            await remove(package.file, at: source)
            await remove(there, at: target)
            throw error
        }
    }
}
