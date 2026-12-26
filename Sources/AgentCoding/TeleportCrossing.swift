import Foundation

/// Another Bromure this client is connected to, as a place to teleport to.
@MainActor
struct TeleportServer {
    let id: UUID
    let name: String
    /// POST /agent-sessions/<run>/teleport there; nil: no answer.
    let request: (UUID, [String: Any]) async -> [String: Any]?
    /// Show the session it started.
    let open: (UUID) -> Void
    let settings: (UUID, TeleportFix) -> Void
}

/// A session on its way to another server (Teleport.swift): neither can reach
/// the other, so this client, connected to both, carries the package across,
/// a block at a time. It goes on when the window closes, and ends with the app.
@MainActor
final class TeleportCrossing {
    /// By session. The last one's outcome stays until its window saw it.
    static private(set) var going: [UUID: TeleportCrossing] = [:]

    let server: TeleportServer
    let destination: String
    private(set) var status: TeleportStatus
    private let source: ([String: Any]) async -> [String: Any]?
    private var run: String { status.run.uuidString }

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ s: String) { errorDescription = s }
    }

    /// Whether one is under way to `server`, or from one of its sessions.
    static func involves(_ server: UUID, hasSession: (UUID) -> Bool) -> Bool {
        going.contains { !$1.status.over && ($1.server.id == server || hasSession($0)) }
    }

    static func forget(_ session: UUID) { if going[session]?.status.over == true { going[session] = nil } }

    /// `patience`: how long one step is asked again, for a link that drops.
    @discardableResult
    static func start(_ session: UUID, from source: @escaping ([String: Any]) async -> [String: Any]?,
                      to server: TeleportServer, _ d: TeleportPlan.Destination, tool: String, needs: [TeleportPlan.Credential],
                      required: [String], checked: Bool, title: String, message: String,
                      patience: TimeInterval = 120) -> TeleportCrossing {
        if let c = going[session], !c.status.over { return c }
        let c = TeleportCrossing(source: source, server: server, to: d)
        going[session] = c
        Task {
            await c.cross(["op": "pack", "run": c.run, "required": required, "checked": checked],
                          ["op": "arrive", "run": c.run, "to": d.id.uuidString, "tool": tool, "needs": needs.map(TeleportWire.json),
                           "title": title, "message": message], patience)
        }
        return c
    }

    private init(source: @escaping ([String: Any]) async -> [String: Any]?, server: TeleportServer, to d: TeleportPlan.Destination) {
        self.source = source; self.server = server
        destination = d.name
        status = TeleportStatus(run: UUID(), to: d.id, phase: .waking)
    }

    private func there(_ body: [String: Any]) async -> [String: Any]? { await server.request(status.run, body) }

    /// Asked until it's answered.
    private func insist(_ patience: TimeInterval, _ ask: () async -> [String: Any]?) async throws -> [String: Any] {
        let end = Date().addingTimeInterval(patience)
        while true {
            if let r = await ask() {
                if let why = r["error"] as? String { throw Failure(why) }
                return r
            }
            guard Date() < end else { throw Failure(NSLocalizedString("The host didn’t answer.", comment: "teleport")) }
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }

    private func arrival(_ r: [String: Any]) throws -> TeleportStatus {
        guard let s = TeleportWire.read(TeleportStatus.self, r) else { throw Failure(NSLocalizedString("The host didn’t answer.", comment: "teleport")) }
        if s.phase == .failed { throw Failure(s.why ?? "") }
        return s
    }

    private func cross(_ pack: [String: Any], _ arrive: [String: Any], _ patience: TimeInterval) async {
        var installing = false
        do {
            // Both wake up at once.
            var here = TeleportPack(phase: .waking), other = try arrival(try await insist(patience) { await self.there(arrive) })
            while here.phase != .packed || other.phase == .waking {
                if here.phase != .packed {
                    guard let p = TeleportWire.read(TeleportPack.self, try await insist(patience, { await self.source(pack) }))
                    else { throw Failure(NSLocalizedString("The host didn’t answer.", comment: "teleport")) }
                    here = p
                    if p.phase == .failed { status.required = p.required; throw Failure(p.why ?? "") }
                }
                if other.phase == .waking { other = try arrival(try await insist(patience) { await self.there(["op": "status", "run": self.run]) }) }
                if here.phase != .packed || other.phase == .waking { try await Task.sleep(nanoseconds: 500_000_000) }
            }
            status.phase = .copying
            var offset = 0, stuck = 0
            while offset < here.size {
                let block = try await insist(patience) { await self.source(["op": "block", "run": self.run, "offset": offset]) }
                guard let data = block["data"] as? String else { throw Failure("Interrupted reading repository.") }
                let r = try await insist(patience) { await self.there(["op": "put", "run": self.run, "offset": offset, "data": data]) }
                // Where it's at there: the same place when an earlier try of
                // this block is still being written.
                guard let got = r["received"] as? Int, got >= offset, got <= here.size else { throw Failure("Interrupted writing repository.") }
                stuck = got == offset ? stuck + 1 : 0
                guard stuck < 60 else { throw Failure("Interrupted writing repository.") }
                if got == offset { try await Task.sleep(nanoseconds: 1_000_000_000) }
                offset = got
                status.percent = offset * 100 / here.size
            }
            installing = true
            var end = try arrival(try await insist(patience) { await self.there(["op": "install", "run": self.run, "sha256": here.sha256]) })
            while end.phase != .done {
                try await Task.sleep(nanoseconds: 500_000_000)
                end = try arrival(try await insist(patience) { await self.there(["op": "status", "run": self.run]) })
            }
            status.session = end.session
            status.phase = .done
            _ = await source(["op": "drop", "run": run])
        } catch {
            _ = await source(["op": "drop", "run": run])
            let last = await there(["op": "drop", "run": run])
            // Given up as it was being installed: done all the same, or not
            // known, and a second try could make a second session.
            if let s = TeleportWire.read(TeleportStatus.self, last), s.phase == .done {
                status.session = s.session
                status.phase = .done
                return
            }
            status.why = installing && last == nil
                ? String(format: NSLocalizedString("“%@” didn’t answer. The session may have started there: check before trying again.", comment: "teleport: a server's name"), server.name)
                : error.localizedDescription
            status.phase = .failed
        }
    }
}
