import Foundation

/// An agent session, as a fat client decodes it (`AgentSession`, JSON with
/// ISO-8601 dates): the same keys, the subset this host fills in. Unknown
/// extras (`transcriptPath`) are ignored by the client.
struct HostSession: Codable, Equatable {
    var id: UUID
    var profileID: UUID
    var tool: String
    var title: String
    var cwd: String
    var cloneURL: String?
    var openingMessage: String?
    var createdAt: Date
    var windowIndex: Int?
    var launchingSince: Date?
    var endedAt: Date?
    var lastSeenAt: Date?
    /// When the agent last finished a turn or asked (the window's hook
    /// stamp): what a client's session card counts from. `lastSeenAt` moves
    /// while the window is there, every 30 s (`restamp`).
    var activeAt: Date?
    var agentSeenAt: Date?
    var agentAlive: Bool?
    var resumedAt: Date?
    var userTitled: Bool?
    var launchDisplay: String?
    var archivedAt: Date?
    var deletedAt: Date?
    var nickname: String?
    var agentTranscriptID: String?
    /// Delegation (records kept by the Bromure AC that serves the MCP): the
    /// session that started this one as its delegate, and their delegation.
    var parentSessionID: UUID?
    var delegationID: UUID?
    /// A branch session (Worktrees.swift): the session it branched from,
    /// its branch, the branch it came from and the main checkout — and what
    /// the last probe read, and a merge under way (the shapes Bromure AC's
    /// BranchInfo / BranchMerge decode).
    var worktreeOf: UUID?
    var worktreeBranch: String?
    var branchParent: String?
    var branchRoot: String?
    var branchInfo: BranchInfo?
    var branchMerge: BranchMerge?
    var folderMissing: Bool?
    /// The review window's comments on this session's changes, and which
    /// files were marked viewed (at which diff) — Bromure AC's shapes, kept
    /// here because a server's copy of this record is rewritten from it.
    var reviewComments: [ReviewComment]?
    var reviewViewed: [String: String]?
    /// The transcript the agent's hook last reported (host-only).
    var transcriptPath: String?
    /// How many times the agent finished a turn or asked (`countsReply`),
    /// and how many of those someone has read (`POST …/read`): a client
    /// shows the session unread while `replies > readReplies`. Always in
    /// the JSON, 0 included — a client tells a host that counts by the key.
    @ZeroDefault var replies: Int = 0
    @ZeroDefault var readReplies: Int = 0
}

/// An Int that is always encoded, and reads as 0 from a record saved
/// before it existed (synthesized Codable would refuse the missing key).
@propertyWrapper
struct ZeroDefault: Codable, Equatable {
    var wrappedValue: Int
    init(wrappedValue: Int = 0) { self.wrappedValue = wrappedValue }
    init(from decoder: Decoder) throws { wrappedValue = try decoder.singleValueContainer().decode(Int.self) }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(wrappedValue)
    }
}

extension KeyedDecodingContainer {
    func decode(_ type: ZeroDefault.Type, forKey key: Key) throws -> ZeroDefault {
        try decodeIfPresent(type, forKey: key) ?? ZeroDefault()
    }
}

struct BranchInfo: Codable, Equatable {
    var ahead: Int
    var behind: Int
    var changed: Int
    var checkedAt: Date
}

struct BranchMerge: Codable, Equatable {
    var target: String
    var squash: Bool
    var removeAfter: Bool
    var startedAt: Date
    /// requested / merging / conflicts / merged / failed
    var phase: String
    var detail: String?
    var askedBy: UUID?
    /// The branch's commit as the merge began (`BranchMergeCommands.landedCheck`).
    var startTip: String?
}

/// Bromure AC's ReviewComment, over the wire.
struct ReviewComment: Codable, Equatable {
    var id: UUID
    var text: String
    var file: String?
    var line: Int?
    var createdAt: Date
    var sentAt: Date?
}
