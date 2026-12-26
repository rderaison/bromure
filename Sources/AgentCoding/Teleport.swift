import Foundation

// Teleport: a session's branch, with its edits, copied to a workspace, where
// a fresh agent goes on with it. The session is in another workspace, or on
// a Mac or PC attached with Bromure Sidecar. Between two workspaces of one
// host, the host does all of it (TeleportEngine): a client shows what the
// host answers here (TeleportView; the web client's teleport.ts) and says
// what the user chose. No repository data and no credential goes through it.
//
// POST /agent-sessions/<id>/teleport {"op": ...}
//   plan    {required?: [ref]}                        -> TeleportPlan
//   copy    {to, item, from, name, title}             -> {ok}
//   context {}                                        -> {context}
//   start   {run, to, required, checked, message}     -> TeleportStatus
//   status  {run}                                     -> TeleportStatus
// A host that has it says `"teleport": true` in /state.
//
// To another server's workspace: the two can't reach each other, so the
// client connected to both carries the package across (TeleportCrossing).
// Still never a credential: each server only says, or hears, what is needed.
// Asked of the session's host:
//   pack    {run, required, checked}                  -> TeleportPack
//   block   {run, offset}                             -> {data}
//   drop    {run}                                     -> {ok}
// Asked of the other one, the run in the session's place in the path:
//   destinations {tool, needs: [Credential]}          -> {destinations}
//   arrive  {run, to, tool, needs, title, message}    -> TeleportStatus
//   put     {run, offset, data}                       -> {received}
//   install {run, sha256}                             -> TeleportStatus
//   drop, status
// A host that has these, and takes an attached machine's session, says
// `"teleportAcross": true`.

/// Where a session can go, and what stands in the way.
struct TeleportPlan: Codable, Equatable {
    struct Credential: Codable, Equatable, Identifiable {
        /// CredentialRef's wire id.
        var id: String
        var title: String
        /// What another server looks for among its own.
        var need: TeleportNeed?
    }

    struct Missing: Codable, Equatable, Identifiable {
        var id: String
        var title: String
        /// The destination has none: the source's can be copied. Otherwise it
        /// has another one, to look at in its settings.
        var copies: Bool
        /// The destination has none, and there's none to copy from here.
        var none: Bool?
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
    /// The session's agent; nil: a host that can't send to another server.
    var tool: String?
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

/// A credential's description, without anything of its secret: enough for
/// another server to tell whether a workspace of its own has one like it.
struct TeleportNeed: Codable, Equatable {
    enum Kind: String, Codable { case git, docker, manual, database, aws, twilio, linear, digitalOcean }
    var kind: Kind
    var host: String?
    var name: String?
    /// The variables the agent finds it in.
    var variables: [String]?
    var hosts: [String]?
    var paths: [String]?
    var engine: String?
    var port: Int?
}

/// A package on its way out of the session's host.
struct TeleportPack: Codable, Equatable {
    enum Phase: String, Codable { case waking, packed, failed }
    var phase: Phase
    var size = 0
    var sha256 = ""
    var why: String?
    /// `failed`: what the repository was found to need after all.
    var required: [String]?
}

/// The answers' JSON.
enum TeleportWire {
    static func json<T: Encodable>(_ value: T) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any]) ?? ["error": "encoding"]
    }

    static func read<T: Decodable>(_ type: T.Type, _ json: Any?) -> T? {
        guard let json, JSONSerialization.isValidJSONObject(json), let d = try? JSONSerialization.data(withJSONObject: json) else { return nil }
        return try? JSONDecoder().decode(type, from: d)
    }
}
