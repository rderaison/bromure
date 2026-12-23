import Foundation

// Teleport: a session's branch, with its edits, copied to another of the
// host's workspaces, where a fresh agent goes on with it. The host does all
// of it (TeleportEngine): a client shows what the host answers here
// (TeleportView; the web client's teleport.ts) and says what the user chose.
// No repository data and no credential goes through a client.
//
// POST /agent-sessions/<id>/teleport {"op": ...}
//   plan    {required?: [ref]}                        -> TeleportPlan
//   copy    {to, item, from, name, title}             -> {ok}
//   context {}                                        -> {context}
//   start   {run, to, required, checked, message}     -> TeleportStatus
//   status  {run}                                     -> TeleportStatus
// A host that has it says `"teleport": true` in /state.

/// Where a session can go, and what stands in the way.
struct TeleportPlan: Codable, Equatable {
    struct Credential: Codable, Equatable, Identifiable {
        /// CredentialRef's wire id.
        var id: String
        var title: String
    }

    struct Missing: Codable, Equatable, Identifiable {
        var id: String
        var title: String
        /// The destination has none: the source's can be copied. Otherwise it
        /// has another one, to look at in its settings.
        var copies: Bool
    }

    struct Destination: Codable, Equatable, Identifiable {
        var id: UUID
        var name: String
        var memoryGB: Int
        var running: Bool
        /// Agents at work there, and sessions open.
        var busy: Int
        var open: Int
        /// Why its agent couldn't start there.
        var issue: String?
        var missing: [Missing] = []

        var ready: Bool { issue == nil && missing.isEmpty }
        var score: Int { min(memoryGB, 32) + (running ? 8 : 0) - busy * 16 - open }
    }

    /// The source workspace's name.
    var from: String
    /// What the source has that a destination could need.
    var options: [Credential]
    /// What the new session is taken to need (ids of `options`).
    var required: [String]
    /// The repository's remotes were read for `required`; false: its
    /// workspace is asleep, and they're read once it's up.
    var checked: Bool
    var destinations: [Destination]
    /// Its transfer under way, asked for earlier or elsewhere.
    var going: TeleportStatus?

    /// The ready ones, the best first.
    static func ranked(_ list: [Destination]) -> [Destination] {
        list.filter(\.ready).sorted { $0.score == $1.score ? $0.id.uuidString < $1.id.uuidString : $0.score > $1.score }
    }
}

/// How a transfer is going.
struct TeleportStatus: Codable, Equatable {
    enum Phase: String, Codable { case waking, copying, done, failed }
    var run: UUID
    var to: UUID
    var phase: Phase
    var percent = 0
    /// `done`: the session it started there.
    var session: UUID?
    /// `failed`: why.
    var why: String?
    /// `failed`: what it was found to need after all.
    var required: [String]?

    var over: Bool { phase == .done || phase == .failed }
}

/// The answers' JSON.
enum TeleportWire {
    static func json<T: Encodable>(_ value: T) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any]) ?? ["error": "encoding"]
    }

    static func read<T: Decodable>(_ type: T.Type, _ json: [String: Any]) -> T? {
        guard JSONSerialization.isValidJSONObject(json), let d = try? JSONSerialization.data(withJSONObject: json) else { return nil }
        return try? JSONDecoder().decode(type, from: d)
    }
}
