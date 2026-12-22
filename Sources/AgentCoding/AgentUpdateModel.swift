import Foundation
import Observation

/// One update of every workspace: what the window shows.
@MainActor @Observable
final class AgentUpdateModel {
    struct AgentRow: Identifiable, Equatable {
        enum Phase: Equatable {
            case waiting, updating
            case done(before: String?, after: String)
            case failed(String)
        }
        let tool: Profile.Tool
        var phase = Phase.waiting
        var id: String { tool.rawValue }
    }
    struct Row: Identifiable, Equatable {
        enum Phase: Equatable { case queued, starting, updating, restarting, finished, failed(String), skipped }
        let id: UUID
        let name: String
        let accentHex: String
        var phase = Phase.queued
        var agents: [AgentRow] = []
        var restarted = 0
        /// Agents to restart once they're idle.
        var pending = 0
        /// Agents left running their old version, for the user to restart:
        /// a native machine can't tell when they're idle.
        var manual = 0
        var failed: Bool {
            if case .failed = phase { return true }
            return agents.contains { if case .failed = $0.phase { return true } else { return false } }
        }
    }
    var rows: [Row] = []
    var running = false
    var cancelled = false
    /// Why what's shown may be out of date, or never began (a server's update).
    var note: String?

    func edit(_ id: UUID, _ change: (inout Row) -> Void) {
        guard let i = rows.firstIndex(where: { $0.id == id }) else { return }
        change(&rows[i])
    }

    // MARK: Over the wire (POST /agent-update): a client's window shows its server's update.

    var snapshot: [String: Any] {
        ["running": running, "cancelled": cancelled, "rows": rows.map(\.wire)]
    }

    /// Show a server's answer; false when it isn't one.
    func apply(_ o: [String: Any]) -> Bool {
        guard let running = o["running"] as? Bool, let rows = o["rows"] as? [[String: Any]] else { return false }
        self.running = running
        cancelled = o["cancelled"] as? Bool ?? false
        self.rows = rows.compactMap(Row.init(wire:))
        return true
    }
}

extension AgentUpdateModel.AgentRow {
    var wire: [String: Any] {
        var o: [String: Any] = ["tool": tool.rawValue]
        switch phase {
        case .waiting: o["phase"] = "waiting"
        case .updating: o["phase"] = "updating"
        case .done(let before, let after): o["phase"] = "done"; o["before"] = before; o["after"] = after
        case .failed(let why): o["phase"] = "failed"; o["why"] = why
        }
        return o
    }

    /// nil for an agent this build doesn't know.
    init?(wire o: [String: Any]) {
        guard let tool = (o["tool"] as? String).flatMap(Profile.Tool.init(rawValue:)) else { return nil }
        self.init(tool: tool)
        switch o["phase"] as? String {
        case "updating": phase = .updating
        case "done": phase = .done(before: o["before"] as? String, after: o["after"] as? String ?? "")
        case "failed": phase = .failed(o["why"] as? String ?? "")
        default: phase = .waiting
        }
    }
}

extension AgentUpdateModel.Row {
    var wire: [String: Any] {
        var o: [String: Any] = ["id": id.uuidString, "name": name, "color": accentHex, "agents": agents.map(\.wire),
                                "restarted": restarted, "pending": pending, "manual": manual]
        switch phase {
        case .queued: o["phase"] = "queued"
        case .starting: o["phase"] = "starting"
        case .updating: o["phase"] = "updating"
        case .restarting: o["phase"] = "restarting"
        case .finished: o["phase"] = "finished"
        case .skipped: o["phase"] = "skipped"
        case .failed(let why): o["phase"] = "failed"; o["why"] = why
        }
        return o
    }

    init?(wire o: [String: Any]) {
        guard let id = (o["id"] as? String).flatMap(UUID.init(uuidString:)) else { return nil }
        self.init(id: id, name: o["name"] as? String ?? "", accentHex: o["color"] as? String ?? "")
        agents = (o["agents"] as? [[String: Any]] ?? []).compactMap(AgentUpdateModel.AgentRow.init(wire:))
        restarted = o["restarted"] as? Int ?? 0
        pending = o["pending"] as? Int ?? 0
        manual = o["manual"] as? Int ?? 0
        switch o["phase"] as? String {
        case "starting": phase = .starting
        case "updating": phase = .updating
        case "restarting": phase = .restarting
        case "finished": phase = .finished
        case "skipped": phase = .skipped
        case "failed": phase = .failed(o["why"] as? String ?? "")
        default: phase = .queued
        }
    }
}

#if os(macOS) || os(iOS) || os(visionOS)
/// A server's update, run there and followed from here.
@MainActor
final class RemoteAgentUpdate {
    typealias Send = @Sendable ([String: Any]) async -> (status: Int, json: [String: Any])?

    let model = AgentUpdateModel()
    private let name: String
    private let send: Send
    private let every: UInt64
    private var poll: Task<Void, Never>?
    /// Commands sent: a status asked for before the last one says nothing of it.
    private var generation = 0

    init(name: String, every seconds: Double = 2, send: @escaping Send) {
        self.name = name
        self.every = UInt64(seconds * 1_000_000_000)
        self.send = send
    }

    convenience init(host: RemoteHost) {
        self.init(name: host.name) { body in
            guard let data = try? JSONSerialization.data(withJSONObject: body) else { return nil }
            return await Task.detached { () -> (status: Int, json: [String: Any])? in
                let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                return (try? RemoteTransport.client(for: host).request("POST", "/agent-update", body: body)).map { ($0.status, $0.json) }
            }.value
        }
    }

    deinit { poll?.cancel() }

    func start(_ ids: [UUID]? = nil) {
        var body: [String: Any] = ["action": "start"]
        if let ids { body["workspaces"] = ids.map(\.uuidString) }
        command(body)
    }
    func cancel() { command(["action": "stop"]) }
    /// The window closed: the update carries on there, unwatched.
    func stopWatching() { poll?.cancel(); poll = nil; generation += 1 }

    private func command(_ body: [String: Any]) {
        generation += 1
        let mine = generation
        Task {
            let answer = await send(body)
            guard mine == generation else { return }
            show(answer)
            watch()
        }
    }

    private func show(_ answer: (status: Int, json: [String: Any])?) {
        guard let answer else {
            // Unanswered, a start may still have been taken: Try Again asks
            // for the same one.
            model.note = String(format: model.running
                ? NSLocalizedString("%@ isn’t answering. Its update carries on.", comment: "agent update; %@ = a server's name")
                : NSLocalizedString("%@ didn’t answer. Try again in a moment.", comment: ""), name)
            return
        }
        if answer.status == 200, model.apply(answer.json) { model.note = nil; return }
        model.running = false
        model.note = answer.status == 404
            ? String(format: NSLocalizedString("Update Bromure on %@ first: it can’t update agents from here yet.", comment: "agent update; %@ = a server's name"), name)
            : answer.json["error"] as? String
                ?? String(format: NSLocalizedString("%@ didn’t answer. Try again in a moment.", comment: ""), name)
    }

    private var unsettled: Bool { model.running || model.rows.contains { $0.pending > 0 } }

    private func watch() {
        guard poll == nil, unsettled else { return }
        poll = Task { [weak self, every] in
            while let self, self.unsettled {
                let asked = self.generation, send = self.send
                let answer = await send(["action": "status"])
                if Task.isCancelled { return }
                if asked == self.generation { self.show(answer) }
                try? await Task.sleep(nanoseconds: every)
                if Task.isCancelled { return }
            }
            self?.poll = nil
        }
    }
}
#endif
