import Foundation
import Observation

// MARK: - Agent sessions (the unit the home screen is built around)
//
// A session is one conversation with a coding agent: an agent (Claude Code,
// Codex, …) running in a folder of a workspace. Underneath it is a tmux
// window in that workspace's VM — the machinery the home screen hides. This
// file is platform-neutral: the model, the store that remembers sessions
// across launches and reconciles them with the live tab rosters, the
// grouping the sidebar shows. The shared row/section views are in
// AgentSessionViews.swift, and the macOS engine that starts/resumes sessions
// in AgentSessionEngine.swift.

/// A file (or folder) dropped onto a new session: the bytes it carries
/// into the guest. Loading one from a drag is UI (SessionStageViews).
struct DroppedFile: Equatable {
    let name: String
    let data: Data
    let isImage: Bool
    /// A dropped folder: no bytes, it's packed and copied when staged.
    var folder: URL? = nil
    /// `data` is a folder already packed (`FolderUpload.packed`) — how a
    /// folder reaches a server with a remote new session.
    var packedFolder = false
    /// A big file, by where it is: no bytes here, it's read a piece at a
    /// time when it's copied — any size, past this computer's memory too.
    var file: URL? = nil

    /// Past this a dropped file stays where it is (`file`).
    static let inlineBytes = 8 * 1024 * 1024
    /// Largest file whose bytes travel in a request or a task.
    static let maxBytes = 512 * 1024 * 1024

    var byteCount: Int64 {
        guard let file else { return Int64(data.count) }
        return ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// The same with its bytes in it (memory-mapped), for what stores or
    /// sends them whole; nil past `limit`, or unreadable.
    func inlined(upTo limit: Int = maxBytes) -> DroppedFile? {
        guard let file else { return data.count <= limit ? self : nil }
        guard byteCount <= Int64(limit), let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { return nil }
        return DroppedFile(name: name, data: data, isImage: isImage)
    }

    /// Under another name.
    func named(_ name: String) -> DroppedFile {
        DroppedFile(name: name, data: data, isImage: isImage, folder: folder, packedFolder: packedFolder, file: file)
    }

    /// Wire form for the remote session API: {name, data (base64), isImage},
    /// plus folder: true when `data` is a packed folder.
    var wireDictionary: [String: Any] {
        var d: [String: Any] = ["name": name, "data": data.base64EncodedString(), "isImage": isImage]
        if packedFolder { d["folder"] = true }
        return d
    }

    /// Files for the remote session API, a folder packed for the trip; nil
    /// when one couldn't be (a folder that won't pack) or, with
    /// `maxEncoded`, when they'd come to more base64 than that.
    static func wire(_ files: [DroppedFile], maxEncoded: Int? = nil) async -> [[String: Any]]? {
        try? await wireChecked(files, maxEncoded: maxEncoded)
    }

    enum WireError: Error { case tooLarge }

    /// `wire`, saying why not: `WireError.tooLarge` past `maxEncoded`, else
    /// the folder's packing error. The budget is checked BEFORE each file is
    /// encoded (by its raw length's base64 size) and a folder's archive
    /// before it's read — a request bound to be refused never holds a
    /// 512 MiB file's 683 MiB of base64 in memory (CWE-789).
    static func wireChecked(_ files: [DroppedFile], maxEncoded: Int? = nil) async throws -> [[String: Any]] {
        var out: [[String: Any]] = []
        var total = 0
        for f in files {
            var item = f
            #if os(macOS)
            if let folder = f.folder {
                let rawCap = maxEncoded.map { max(0, $0 - total) / 4 * 3 }
                let data: Data
                do { data = try await FolderUpload.packed(folder, maxBytes: rawCap) }
                catch FolderUpload.TooLarge.archive { throw WireError.tooLarge }
                item = DroppedFile(name: f.name, data: data, isImage: false, packedFolder: true)
            }
            #endif
            if f.file != nil {
                // Its size first: a file bound to be refused is never read.
                if let maxEncoded, total + encodedLength(Int(f.byteCount)) > maxEncoded { throw WireError.tooLarge }
                guard let read = f.inlined() else { throw f.byteCount > Int64(maxBytes) ? WireError.tooLarge : CocoaError(.fileReadUnknown) }
                item = read
            }
            total += encodedLength(item.data.count)
            if let maxEncoded, total > maxEncoded { throw WireError.tooLarge }
            out.append(item.wireDictionary)
        }
        return out
    }

    /// base64's length for `n` bytes.
    static func encodedLength(_ n: Int) -> Int { (n + 2) / 3 * 4 }

    init(name: String, data: Data, isImage: Bool, folder: URL? = nil, packedFolder: Bool = false, file: URL? = nil) {
        self.name = name; self.data = data; self.isImage = isImage
        self.folder = folder; self.packedFolder = packedFolder; self.file = file
    }

    init?(wire: [String: Any]) {
        guard let name = wire["name"] as? String,
              let b64 = wire["data"] as? String, let data = Data(base64Encoded: b64),
              data.count <= Self.maxBytes else { return nil }
        self.init(name: name, data: data, isImage: wire["isImage"] as? Bool ?? false,
                  packedFolder: wire["folder"] as? Bool ?? false)
    }
}

/// What a resume with files got to: all of it, the message without the
/// files, or nothing.
enum ResumeDelivery: Equatable {
    case sent, filesRefused, failed

    /// A host's reply to `/agent-sessions/<id>/resume` carrying `files`:
    /// it counts the files it took (an older one says only ok).
    static func from(status: Int?, json: [String: Any], files: Int) -> ResumeDelivery {
        guard status == 200, json["ok"] as? Bool == true else { return .failed }
        if files == 0 { return .sent }
        switch json["attachments"] as? Int {
        case files?: return .sent
        // An older app: it took the message, not the files.
        case nil: return .filesRefused
        // A host that counts but got fewer read the body wrong (cut short):
        // the message didn't get there either.
        default: return .failed
        }
    }

    /// A resume's request body — the message, and the files on the wire —
    /// with how many files it carries; nil when it can't fit what the host
    /// reads (a cut body would arrive unparsed: not sent, the composer keeps
    /// it). Budgeted before anything is encoded (or a folder read in), then
    /// checked as it goes (JSON escapes the message, and base64's "/").
    static func body(message: String, files: [DroppedFile]) async -> (json: [String: Any], files: Int)? {
        let budget = encodedBudget(message: message)
        guard budget >= 0, let wire = await DroppedFile.wire(files, maxEncoded: budget) else { return nil }
        var body: [String: Any] = ["message": message]
        if !wire.isEmpty { body["attachments"] = wire }
        guard fitsHost(body) else { return nil }
        return (body, wire.count)
    }

    /// The most of a request body a host reads (the Mac's AutomationServer,
    /// the Linux daemon's ControlSocket): a bigger one arrives cut, unparsed.
    static let hostReadBytes = 16 * 1024 * 1024

    /// The base64 budget for files sent with `message`: anything past it is
    /// over the host's cap for sure (checked before encoding). What fits
    /// is decided by the request itself (`fitsHost`) — a fixed margin under
    /// the cap refused starts and resumes the host would have read.
    static func encodedBudget(message: String?) -> Int {
        hostReadBytes - (message?.utf8.count ?? 0)
    }

    /// The request body as it will be sent (JSONSerialization, as the
    /// control clients send it) is within the host's read.
    static func fitsHost(_ body: [String: Any]) -> Bool {
        guard let json = try? JSONSerialization.data(withJSONObject: body) else { return false }
        return json.count <= hostReadBytes
    }
}

/// What the new-session screen hands to whoever starts sessions: the local
/// engine on macOS, the mirror controller (→ the server's engine) on a
/// fat client.
struct AgentSessionRequest {
    var profileID: UUID
    var tool: Profile.Tool
    /// Guest folder ("~" = home). With `cloneURL`, the clone target.
    var cwd: String = "~"
    var cloneURL: String? = nil
    var openingMessage: String? = nil
    /// Optional explicit name; else derived from the message / folder.
    var title: String? = nil
    /// Files dropped on the new-session composer: staged in the machine
    /// once it's up, their guest paths appended to the opening message.
    var attachments: [DroppedFile] = []
    /// `AgentSession.role` of the new session (nil = an ordinary one).
    var role: String? = nil
    /// The room the new session joins (nil = none).
    var roomID: UUID? = nil
    /// Added to the agent's system prompt (nil = none).
    var instructions: String? = nil
}

/// A worktree session's branch, as the last check read it.
struct BranchInfo: Codable, Equatable, Sendable {
    /// Commits on the branch the parent doesn't have.
    var ahead: Int
    /// Commits on the parent since the branch was made.
    var behind: Int
    /// Files with uncommitted changes in the checkout.
    var changed: Int
    var checkedAt: Date

    var isEmpty: Bool { ahead == 0 && changed == 0 }
}

/// What a folder is, git-wise, as the New Branch sheet needs to know:
/// a repository (on which branch, with which others to start from), one
/// without a commit yet, or none. `includes`: what the repository's
/// .worktreeinclude copies into every new checkout.
struct GitFolderState: Equatable, Sendable {
    enum Kind: String, Sendable { case repo, noCommits, notRepo }
    var kind: Kind
    var branch: String?
    var branches: [String] = []
    var includes: [String] = []
    var isRepo: Bool { kind == .repo }

    /// The guest command's output (see AgentSessionEngine.gitState).
    static func parse(_ out: String) -> GitFolderState? {
        var state: GitFolderState?
        var section = ""
        for raw in out.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            switch line {
            case "===BRANCHES===": section = "b"; continue
            case "===INCLUDE===": section = "i"; continue
            default: break
            }
            if state == nil {
                if line == "none" { return GitFolderState(kind: .notRepo) }
                if line == "empty" { state = GitFolderState(kind: .noCommits) }
                else if line.hasPrefix("repo") {
                    let b = String(line.dropFirst(4)).trimmingCharacters(in: .whitespaces)
                    state = GitFolderState(kind: .repo, branch: b.isEmpty || b == "HEAD" ? nil : b)
                }
                continue
            }
            if section == "b" { state?.branches.append(line) }
            if section == "i" { state?.includes.append(line) }
        }
        return state
    }

    /// Over the fat-client wire.
    var json: [String: Any] {
        var o: [String: Any] = ["kind": kind.rawValue, "repo": isRepo, "branches": branches, "includes": includes]
        if let branch { o["branch"] = branch }
        return o
    }

    init(kind: Kind, branch: String? = nil, branches: [String] = [], includes: [String] = []) {
        self.kind = kind; self.branch = branch; self.branches = branches; self.includes = includes
    }

    init?(json j: [String: Any]) {
        if let k = (j["kind"] as? String).flatMap(Kind.init(rawValue:)) { kind = k }
        else if let repo = j["repo"] as? Bool {
            // An older server: repo, or "" for no commit yet.
            kind = repo ? .repo : ((j["branch"] as? String) == "" ? .noCommits : .notRepo)
        } else { return nil }
        branch = (j["branch"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        branches = j["branches"] as? [String] ?? []
        includes = j["includes"] as? [String] ?? []
    }
}

/// One worktree on the machine.
struct WorktreeEntry: Identifiable, Equatable, Sendable {
    var id: String { dir }
    var dir: String
    var root: String
    var branch: String
    var parent: String
    var ahead: Int
    var changed: Int
    var lastCommit: Date?
    /// The name it was started under (the registry's display).
    var display: String

    var isEmpty: Bool { ahead == 0 && changed == 0 }

    /// Lists every worktree under ~/.bromure/worktrees: one tab-separated
    /// line each — dir, root, branch, parent, ahead, changed, last commit
    /// (epoch), display. A hidden repository's folder too (`.dotfiles`:
    /// `*` alone skips it; `.[!.]*` and `..?*` never match `.` or `..`).
    static let guestCommand = """
    for d in "$HOME"/.bromure/worktrees/*/*/ "$HOME"/.bromure/worktrees/.[!.]*/*/ "$HOME"/.bromure/worktrees/..?*/*/; do d="${d%/}"; [ -e "$d/.git" ] || continue; \
    cd "$d" 2>/dev/null || continue; \
    r=$(git worktree list --porcelain 2>/dev/null | head -1 | cut -c10-); \
    b=$(git rev-parse --abbrev-ref HEAD 2>/dev/null); \
    reg="$(dirname "$d")/.registry"; p=""; disp=""; \
    [ -f "$reg" ] && p=$(awk -F"$(printf '\\037')" -v b="$b" '$1==b{print $2}' "$reg" | tail -1) \
    && disp=$(awk -F"$(printf '\\037')" -v b="$b" '$1==b{print $3}' "$reg" | tail -1); \
    [ -n "$p" ] || p=$(git -C "$r" rev-parse --abbrev-ref HEAD 2>/dev/null); \
    a=$(git rev-list --count "$p..HEAD" 2>/dev/null || echo 0); \
    c=$( { \(RepoGitPrograms.off("."))git status --porcelain --ignore-submodules=dirty 2>/dev/null\(RepoGitPrograms.statusFailed); \(RepoGitPrograms.dirtySubmodules(".")) } | wc -l | tr -d ' '); \
    t=$(git log -1 --format=%ct 2>/dev/null || echo 0); \
    printf '%s\\t%s\\t%s\\t%s\\t%s\\t%s\\t%s\\t%s\\n' "$d" "$r" "$b" "$p" "$a" "$c" "$t" "$disp"; \
    done; true
    """

    static func parse(_ out: String) -> [WorktreeEntry] {
        out.split(separator: "\n").compactMap { line in
            let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 8, !f[0].isEmpty, !f[2].isEmpty else { return nil }
            let t = TimeInterval(f[6]) ?? 0
            return WorktreeEntry(dir: f[0], root: f[1], branch: f[2], parent: f[3],
                                 ahead: Int(f[4]) ?? 0, changed: Int(f[5]) ?? 0,
                                 lastCommit: t > 0 ? Date(timeIntervalSince1970: t) : nil,
                                 display: f[7])
        }
    }

    /// The session working on it, if any: same machine, same branch.
    func session(in sessions: [AgentSession], profileID: UUID) -> AgentSession? {
        sessions.filter { $0.profileID == profileID && $0.worktreeBranch == branch && !$0.isDeleted }
            .max { ($0.lastSeenAt ?? .distantPast) < ($1.lastSeenAt ?? .distantPast) }
    }
}

/// What the New Branch sheet asks for.
struct NewBranchRequest: Sendable {
    /// Empty = named after the message.
    var name: String
    var tool: Profile.Tool
    var message: String?
    /// Make the folder a repository first when it isn't one.
    var initGit: Bool
    /// The branch to start from (nil = the folder's current commit).
    var base: String?
}

/// A merge of a worktree session's branch, from the click to its landing.
struct BranchMerge: Codable, Equatable, Sendable {
    enum Phase: String, Codable, Sendable {
        /// An agent asked to merge (worktree_merge); the user says yes or no.
        case requested
        case merging, conflicts, merged, failed

        /// A phase this build doesn't know reads as stalled, not as an
        /// undecodable session.
        init(from decoder: Decoder) throws {
            self = Phase(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .failed
        }
    }
    var target: String
    var squash: Bool
    /// Remove the checkout and the branch once it's in.
    var removeAfter: Bool
    var startedAt: Date
    var phase: Phase
    var detail: String?
    /// The session whose agent asked for it (worktree_merge) — told how it
    /// went.
    var askedBy: UUID?
    /// The branch's commit as the merge began (`BranchMergeCommands.landedCheck`).
    var startTip: String?
}

/// A conversation's token use (input, cache reads, output), as a host sends
/// it with the session (`AgentSession.tokens`).
struct SessionTokens: Codable, Equatable, Sendable {
    var input = 0
    var cached = 0
    var output = 0
    var total: Int { input + cached + output }
}

struct AgentSession: Identifiable, Codable, Equatable, Sendable {
    var id: UUID
    var profileID: UUID
    var tool: Profile.Tool
    /// What the user calls it: the opening message's first line, the name
    /// the agent gave its session, or "<Agent> in <folder>".
    var title: String
    /// Guest path the agent runs in ("~" conventions).
    var cwd: String
    var cloneURL: String?
    var openingMessage: String?
    var createdAt: Date
    /// tmux window index of the live tab; nil once the tab is gone.
    /// Rebinding (or unbinding) forgets the window id stamped for the old one.
    var windowIndex: Int? {
        didSet {
            if oldValue != windowIndex {
                windowID = nil; agentProcessStart = nil
                agentProcessPID = nil; agentProcessUptime = nil
                shipWatch = nil; shipWatchSeen = nil
                if windowIndex != nil { releasedWindowIndex = nil }
            }
        }
    }
    /// When the agent process in the bound tab started (guest epoch
    /// seconds), as the liveness probe first saw it. Another process there
    /// later, after this one's agent had exited and with no launch or
    /// resume of ours, is somebody's new run: a new session (see
    /// `AgentSessionStore.checkAgentProcess`).
    var agentProcessStart: Int?
    /// That process's pid, and when it started in seconds since the guest
    /// booted (/proc/<pid>/stat's starttime). Unlike `agentProcessStart`
    /// (boot time + uptime, on the guest's wall clock) both survive a
    /// restore from saved state: the guest resyncs its clock after the
    /// restore, which moves the wall-clock start forward by however long
    /// the workspace was suspended — the same process, not a new run.
    var agentProcessPID: Int?
    var agentProcessUptime: Int?
    /// The tab index the session let go of because a new agent run started
    /// in it: never the session that run binds back to (it is a new one).
    var releasedWindowIndex: Int?
    /// The tmux window id ("@12") of the bound tab, as the liveness probe
    /// first saw it at `windowIndex`. Unlike the index it is never reused
    /// while the tmux server lives: a different id at the index means the
    /// tab is somebody else's (ours closed, another took its number) —
    /// see `AgentSessionStore.checkWindow`.
    var windowID: String?
    /// Set while a start/resume is in flight (boot, clone, tab creation),
    /// with the highest window index seen at launch so the new tab can be
    /// told apart from the ones already there.
    var launchingSince: Date?
    var launchBaselineIndex: Int?
    /// The highest tmux window id number ("@12" → 12) seen at launch, when
    /// the guest reports ids. Preferred over `launchBaselineIndex`: tmux
    /// reuses an index once its window closes (a tab closed as the launch
    /// went out left the new tab at or below the index baseline, never
    /// bound), never an id. Set and cleared with `launchBaselineIndex`.
    var launchBaselineWindowID: Int?
    var endedAt: Date?
    /// When a roster pass last found the session's tab — every 30 s while
    /// the tab is there (`seenStride`), idle or not: liveness, never activity.
    var lastSeenAt: Date?
    /// When the agent last finished a turn or stopped to ask (`noteReply`):
    /// what the card's "3m" and the stage's "Idle · 3 min" count from.
    var activeAt: Date?
    var lastError: String?
    /// When an agent was last seen RUNNING in the tab. A tab that is a bare
    /// shell only counts as "the agent exited" once it has run here before
    /// — while the tool is still installing/starting it's just starting.
    var agentSeenAt: Date?
    /// Latest liveness probe of the tab's tty (an agent process is in the
    /// foreground group). Authoritative over the roster label, which reads
    /// "bash" for agents that run under an interpreter (omp under bun).
    var agentAlive: Bool?
    /// The agent's own transcript says a turn is under way (Kimi's journal
    /// records turn boundaries; its hooks alone left "Ready" up while it
    /// worked). nil: not known / not read for this agent.
    var transcriptWorking: Bool?
    /// The chat shows an error card for the agent's last turn (the
    /// provider refused it, or could not be reached) and nothing has been
    /// answered since: "auth", "quota" or "generic". The session needs the
    /// user, whatever the agent's retries tell its hooks.
    var providerError: String?
    /// When the session was last resumed — restarts the starting grace.
    var resumedAt: Date?
    /// Memory saver shut its workspace down while the session sat idle: it
    /// reads Ready, not Paused — the next message boots the workspace and
    /// picks the conversation up. Cleared once the workspace runs again.
    var restingIdle: Bool?
    /// The opening message has been echoed into the live chat once.
    var openingShown: Bool?
    /// The user named this session by hand — the agent's own title never
    /// overrides it.
    var userTitled: Bool?
    /// The model the agent last answered with, as the host read it off the
    /// transcript — for surfaces with no copy of their own (a fat client's
    /// mirror header).
    var lastModel: String?
    /// The name the tab was given when WE opened it (`@display`). A tab at
    /// the same index carrying another name is somebody else's — the
    /// machine rebooted and the indices started over.
    var launchDisplay: String?
    /// A probe found the folder gone from the machine: the session can be
    /// read and forgotten, nothing else.
    var folderMissing: Bool?
    /// The agent is sitting at its sign-in screen (the beautified view saw
    /// it) — surfaced as "needs you" until the host signs in for it.
    var needsSignIn: Bool?
    /// The agent's screen shows a dialog waiting on the user — a picker
    /// (Codex `/model`), a checklist, a trust question — read by the
    /// beautified view. Its hooks still say "done", so without this the
    /// sidebar read "Ready" while the chat said the agent was asking.
    var awaitingAnswer: Bool?
    /// The pull request (`#41`) or branch Claude Code's `/ship` watch is
    /// tending in this tab, as its last turn's end reported it; `""` a watch
    /// whose target couldn't be read. nil: no watch (ClaudeShip).
    var shipWatch: String?
    /// When the watch was last reported: one not heard from in
    /// `ClaudeShip.staleAfter` is gone (the agent exited, the tab closed).
    var shipWatchSeen: Date?
    /// How many times the agent finished a turn or stopped to ask -- counted
    /// on the server, where the hooks land. `readReplies` is how far anyone
    /// has read: the session shows unread on every client while it's behind
    /// (a count, not a date, so no client's clock or the wire's whole-second
    /// dates can make a reply look read).
    var replies: Int?
    var readReplies: Int?
    /// The user put the conversation away: it leaves the session list for
    /// the Archived fold, still readable, and comes back the moment it is
    /// resumed. Archiving ends the agent (a running one, or one found
    /// running later).
    var archivedAt: Date?
    /// Screenshots only (`DemoMode.seed`): the state a fixture session
    /// shows (a `SessionBucket` raw value), carried in the record so a
    /// remote client's mirror shows it too. Never set otherwise.
    var demoBucket: Int?
    /// The user deleted it. Hidden everywhere at once; the record itself
    /// stays until its tab is gone from the roster (killed now, or when
    /// the machine wakes), so the dying tab isn't adopted as a stranger.
    var deletedAt: Date?
    /// Started as a git worktree off another session's folder. `cwd` is
    /// that folder until the tab binds — the guest picks the worktree's
    /// path and branch (unique suffixes and all), and the binder takes
    /// both from the tab.
    var worktreeOf: UUID?
    /// The worktree's branch ("wt/<slug>"), once the tab reported it.
    var worktreeBranch: String?
    /// The branch it was made from ("main") — where a merge goes by
    /// default — and the repository it's a checkout of.
    var branchParent: String?
    var branchRoot: String?
    /// What the branch holds, as the last check read it.
    var branchInfo: BranchInfo?
    /// A merge started from the session, followed until it lands.
    var branchMerge: BranchMerge?
    /// Review comments on the session's changes (the review window): kept
    /// until sent to the agent, then shown as sent.
    var reviewComments: [ReviewComment]?
    /// Files marked viewed in the review window: path → fingerprint of the
    /// diff that was seen (a later change to the file clears the mark).
    var reviewViewed: [String: String]?
    /// Changes were noticed in the session's folder during this run of it:
    /// uncommitted work git reports when the folder is in a repository,
    /// else a file written since the session began. Set when first
    /// noticed, cleared once the folder reads clean again (a commit) and
    /// on a resume — the Files pane pops up for each batch.
    var changesSeenAt: Date?
    /// Started by another session's agent as its delegate (see
    /// AgentDelegation.swift): listed under that session, and the
    /// delegation the two share.
    var parentSessionID: UUID?
    var delegationID: UUID?
    /// The name agents and the composer reach this session by ("@nick"):
    /// set by the user, unique on this host, stored without the "@".
    var nickname: String?
    /// The agent's own id for this conversation (Claude: the transcript
    /// file's name), as its hook reported it while it ran — what a resume
    /// targets, so two agents in one folder never pick up each other's.
    var agentTranscriptID: String?
    /// The guest boot its tab was seen in (the kernel's boot_id, read by
    /// the liveness probe). Window indices start over when the machine
    /// boots fresh, so a binding from another boot names somebody else's
    /// tab — see `AgentSessionStore.checkBoot`.
    var bootID: String?
    /// What the session is for, beyond "an agent in a folder". nil = an
    /// ordinary session; "switchboard" = the one that watches and drives the
    /// others (Switchboard.swift) — never listed with them.
    var role: String?
    /// The room it belongs to (Rooms: a named set of sessions with a
    /// Switchboard of its own). nil = not in a room.
    var roomID: UUID?
    /// Added to the agent's system prompt on every launch, resumes
    /// included (picked on the New session screen). nil = none.
    var instructions: String?
    /// What Squelch saved in this conversation, as the host counted it.
    /// Only on the wire: a host fills it in for its fat clients (its own
    /// numbers live in `SquelchLedger`); nothing local sets or stores it.
    var squelch: SquelchTally?
    /// The conversation's token use, as the host's transcript index counted
    /// it. Only on the wire, like `squelch`: a fat client has no copy of the
    /// host's transcripts to count (its header showed no tokens at all).
    var tokens: SessionTokens?

    init(id: UUID = UUID(), profileID: UUID, tool: Profile.Tool, title: String,
         cwd: String = "~", cloneURL: String? = nil, openingMessage: String? = nil,
         createdAt: Date = Date(), windowIndex: Int? = nil) {
        self.id = id
        self.profileID = profileID
        self.tool = tool
        self.title = title
        self.cwd = cwd
        self.cloneURL = cloneURL
        self.openingMessage = openingMessage
        self.createdAt = createdAt
        self.windowIndex = windowIndex
    }

    static let switchboardRole = "switchboard"
    var isSwitchboard: Bool { role == Self.switchboardRole }

    var isLaunching: Bool { launchingSince != nil }
    var hasEnded: Bool { endedAt != nil && windowIndex == nil }
    /// A reply nobody has read yet (see `replies`).
    var isUnread: Bool { (replies ?? 0) > (readReplies ?? 0) }
    var isArchived: Bool { archivedAt != nil }
    var isDeleted: Bool { deletedAt != nil }
    /// A session the store made from a tab it found (no launch of ours, no
    /// words of the user's): the kind that can be twinned by a bad roster,
    /// and dropped again without losing anything.
    var isPlainAdoptee: Bool {
        launchDisplay == nil && openingMessage == nil && cloneURL == nil && userTitled != true
    }

    /// The session this one came from: its delegator, else the session its
    /// worktree branched off. The sidebar nests it there.
    static func origin(of s: AgentSession) -> UUID? { s.parentSessionID ?? s.worktreeOf }

    /// A filesystem/branch-safe slug from a free-form name — the same rule
    /// the kanban's worktrees use ("Login fix" → "login-fix", branch
    /// `wt/login-fix`).
    /// ASCII only: a folder named in another script ("请用…") is one the
    /// agents' own stores mangle (Kimi drops the characters from its
    /// session bucket, so the transcript was never found) — accents fold
    /// ("café" → "cafe"), the rest is a separator.
    static func worktreeSlug(_ name: String) -> String {
        var out = ""
        var lastDash = false
        for ch in asciiFolded(name).lowercased() {
            if ch.isASCII && (ch.isLetter || ch.isNumber) {
                out.append(ch); lastDash = false
            } else if !lastDash {
                out.append("-"); lastDash = true
            }
        }
        let trimmed = String(out.trimmingCharacters(in: CharacterSet(charactersIn: "-")).prefix(40))
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return trimmed.isEmpty ? "worktree" : trimmed
    }

    /// Accents and other marks off Latin letters ("Café" → "Cafe"); other
    /// scripts are left as they are (the callers keep ASCII only).
    static func asciiFolded(_ s: String) -> String {
        s.applyingTransform(.stripDiacritics, reverse: false) ?? s
    }

    #if os(macOS)
    /// `providerError`'s value for a failure card.
    static func providerErrorKind(_ f: SessionFailure) -> String {
        switch f.kind {
        case .auth: return "auth"
        case .quota: return "quota"
        case .generic: return "generic"
        case .blocked: return "blocked"
        }
    }
    #endif

    /// "Fix the login redirect loop" from a multi-line opening message: the
    /// first line, its first sentence when that's a real one, polite
    /// preambles dropped ("Please", "Can you", "I want you to"), cut on a
    /// word at ~56 characters — a sidebar row, not the whole ask.
    static func title(fromMessage text: String) -> String {
        let first = text.split(whereSeparator: \.isNewline).first
            .map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
        var clean = first.drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespaces)
        // Its first sentence, when the line runs on past one.
        if let end = clean.firstIndex(where: { ".?!".contains($0) }),
           clean.index(after: end) < clean.endIndex, clean[clean.index(after: end)] == " " {
            let sentence = String(clean[...end]).trimmingCharacters(in: .whitespaces)
            if sentence.count >= 12 { clean = sentence }
        }
        for preamble in ["please ", "can you ", "could you ", "would you ", "i want you to ",
                         "i'd like you to ", "i would like you to ", "hey, ", "hi, ", "ok, ", "okay, "] {
            if clean.lowercased().hasPrefix(preamble), clean.count > preamble.count + 8 {
                clean = String(clean.dropFirst(preamble.count))
            }
        }
        clean = clean.trimmingCharacters(in: CharacterSet(charactersIn: " .?!"))
        if let f = clean.first { clean = f.uppercased() + clean.dropFirst() }
        let limit = 56
        if clean.count <= limit { return clean }
        var cut = String(clean.prefix(limit))
        if let sp = cut.lastIndex(of: " "), cut.distance(from: cut.startIndex, to: sp) > 24 {
            cut = String(cut[..<sp])
        }
        return cut.trimmingCharacters(in: .punctuationCharacters) + "…"
    }

    /// Whether `title` is one Bromure made up for `s` — the generic
    /// "<Agent> in <folder>", or its first request — rather than the agent's
    /// own name for the conversation or the user's.
    static func isPlaceholderTitle(_ title: String, of s: AgentSession, firstPrompt: String?) -> Bool {
        title.isEmpty || title == defaultTitle(tool: s.tool, cwd: s.cwd)
            || (firstPrompt.map { title == AgentSession.title(fromMessage: $0) || isCutPrompt(title, of: $0) } ?? false)
    }

    /// Whether `title` is just the start of `prompt`, cut short — what Kimi
    /// shows as its terminal title ("Count slowly from 1 to 30: for e").
    /// Whitespace compared as a terminal title shows it: Kimi titles a
    /// session with its first message as written, newlines included, and
    /// the terminal title shows them as spaces (or drops them) — a
    /// multi-line first message never matched its own title.
    static func isCutPrompt(_ title: String, of prompt: String) -> Bool {
        var t = foldedWhitespace(title)
        // A split emoji at the cut shows as a replacement character.
        while t.hasSuffix("\u{FFFD}") { t = String(t.dropLast()) }
        for mark in ["…", "..."] where t.hasSuffix(mark) { t = String(t.dropLast(mark.count)) }
        t = t.trimmingCharacters(in: .whitespaces).lowercased()
        guard t.count >= 8 else { return false }
        let spaced = foldedWhitespace(prompt).lowercased()
        let joined = foldedWhitespace(prompt.components(separatedBy: .newlines).joined()).lowercased()
        return [spaced, joined].contains { p in t.count < p.count && p.hasPrefix(t) }
    }

    /// Runs of whitespace (newlines included) as one space, ends trimmed.
    static func foldedWhitespace(_ s: String) -> String {
        s.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
    }

    /// Whether `t` is Kimi's session title as its terminal title shows it:
    /// cut at `kimiTitleCut` UTF-16 code units (JavaScript's
    /// `slice(0, 32)`), so a CJK title is 32 characters but one with an
    /// emoji fewer — and one whose last emoji was split lost that half
    /// (31 units, or 32 with a replacement character).
    static func isKimiTitleCut(_ t: String) -> Bool {
        let units = t.utf16.count
        if units == kimiTitleCut { return true }
        let hasAstral = t.unicodeScalars.contains { $0.value > 0xFFFF }
        return units == kimiTitleCut - 1 && (hasAstral || t.hasSuffix("\u{FFFD}"))
    }

    /// The session's name from the title its agent shows (its terminal
    /// title): `SessionHome.cleanAgentTitle`, except that an agent echoing
    /// the opening request cut short gets the same first-request title
    /// every agent gets — one titling path, whatever the agent.
    static func title(fromAgent raw: String, of s: AgentSession, firstPrompt: String? = nil) -> String? {
        // A dialog up: the terminal title is about what's asked, not the
        // conversation — Grok shows the pending action before the cut
        // title ("Remove the specified drop file… - Single-word ALPHA and…").
        if s.awaitingAnswer == true, !s.title.trimmingCharacters(in: .whitespaces).isEmpty { return nil }
        guard let t = SessionHome.cleanAgentTitle(raw, agent: s.tool.rawValue, cwd: s.cwd) else { return nil }
        // The session's name, cut, as one part beside something else (that
        // pending action): the name stays.
        if hasCutOwnTitlePart(t, of: s.title) || hasCutOwnTitlePart(raw, of: s.title) {
            return s.title.trimmingCharacters(in: .whitespaces)
        }
        let prompt = [s.openingMessage, firstPrompt].compactMap { $0 }.first { !$0.isEmpty }
        if let p = prompt, isCutPrompt(t, of: p) || isCutPrompt(raw, of: p) {
            return title(fromMessage: p)
        }
        // Kimi shows its session title cut at 32 characters, unmarked and
        // mid-word ("…exactly SECOND" of "…exactly SECOND-SESSION, no
        // tools"): never a name of its own. The fuller name the session
        // already has wins; else it ends on a whole word.
        if s.tool == .kimi, isKimiTitleCut(t) {
            var cut = t
            while cut.hasSuffix("\u{FFFD}") { cut = String(cut.dropLast()) }
            let have = s.title.trimmingCharacters(in: .whitespaces)
            if have.count > cut.count, have.lowercased().hasPrefix(cut.lowercased()) { return have }
            return SessionHome.wordCut(cut, limit: cut.count, cutPartialWord: true)
        }
        // A title cut short on its way here (the guest's tab roster caps a
        // pane title at 60 characters, spinner and status included: "…the
        // code word MA" of "…the code word MANGO") never replaces the
        // fuller name the session already has.
        if isPrefixCut(t, of: s.title) { return s.title.trimmingCharacters(in: .whitespaces) }
        return t
    }

    /// `title` is several parts (" - " and the like) and one of them —
    /// not the first — is the session's own name, whole or cut (8+
    /// characters): the rest is status the agent put beside it.
    static func hasCutOwnTitlePart(_ title: String, of name: String) -> Bool {
        let full = name.trimmingCharacters(in: .whitespaces)
        guard full.count >= 8 else { return false }
        var parts = [title]
        for sep in [" - ", " – ", " — ", " | ", " · "] { parts = parts.flatMap { $0.components(separatedBy: sep) } }
        guard parts.count >= 2 else { return false }
        return parts.dropFirst().contains { p in
            var c = p.trimmingCharacters(in: .whitespaces)
            for mark in ["…", "..."] where c.hasSuffix(mark) { c = String(c.dropLast(mark.count)) }
            c = c.trimmingCharacters(in: .whitespaces)
            return c.count >= 8 && (c.lowercased() == full.lowercased() || isPrefixCut(c, of: full))
        }
    }

    /// `cut` is `full` with its end missing: a strict, case-insensitive
    /// prefix of it (a trailing "…" on either side ignored).
    static func isPrefixCut(_ cut: String, of full: String) -> Bool {
        func bare(_ s: String) -> String {
            var t = s.trimmingCharacters(in: .whitespaces)
            for mark in ["…", "..."] where t.hasSuffix(mark) { t = String(t.dropLast(mark.count)) }
            return t.trimmingCharacters(in: .whitespaces).lowercased()
        }
        let c = bare(cut), f = bare(full)
        return !c.isEmpty && f.count > c.count && f.hasPrefix(c)
    }

    /// Where Kimi cuts the session title it puts in the terminal's title,
    /// in UTF-16 code units (`sessionTitle.trim().slice(0, 32)`).
    static let kimiTitleCut = 32

    /// "Claude Code in clock" — for sessions nobody named.
    static func defaultTitle(tool: Profile.Tool, cwd: String) -> String {
        let folder = (cwd as NSString).lastPathComponent
        if folder.isEmpty || folder == "~" || cwd == "/home/ubuntu" {
            return String(format: NSLocalizedString("%@ session", comment: "session title"), tool.displayName)
        }
        return String(format: NSLocalizedString("%@ in %@", comment: "session title"), tool.displayName, folder)
    }
}

// MARK: - Store

/// Sessions the user has (or had): persisted so the list survives an app
/// restart, reconciled every couple of seconds against the workspaces' live
/// tab rosters, and completed with agent tabs that were started some other
/// way (the terminal, a kanban run).
@MainActor
@Observable
final class AgentSessionStore {
    private(set) var sessions: [AgentSession] = []
    /// Per workspace, the tabs a launch of the host's own opened (reconcile
    /// step 2, past the launch baseline) → once a probe has read the tab,
    /// "<boot id>|<tmux window id>". Kept on the tab, not on a session:
    /// reconcile moves a tab between sessions on guest-settable options
    /// (@display, @label), and the store adopts any guest window labelled
    /// as an agent, so neither a session nor its options can say a tab is
    /// the host's (Finding CWE-807, "Guest-adopted tmux windows are spared
    /// from pid-pin eviction, so a guest can still fill every slot").
    /// Dropped once the index leaves the live roster, a probe reads another
    /// window or boot there, or the machine reboots. At most one per launch.
    private(set) var hostLaunchedTabs: [UUID: [Int: String?]] = [:]
    private var hostTabMissingSince: [UUID: [Int: Date]] = [:]

    /// The windows of the tabs the host launched in `profileID` that are
    /// still open.
    func hostLaunchedWindows(profileID: UUID) -> Set<Int> {
        Set(hostLaunchedTabs[profileID]?.keys.map { $0 } ?? [])
    }

    /// A probe read the window and boot at a session's index: seal an
    /// unsealed host tab there, or drop a sealed one it contradicts.
    private func noteProbedTab(_ s: AgentSession) {
        guard let w = s.windowIndex, let boot = s.bootID, let wid = s.windowID,
              let entry = hostLaunchedTabs[s.profileID]?[w] else { return }
        let seen = boot + "|" + wid
        if let sealed = entry {
            if sealed != seen { hostLaunchedTabs[s.profileID]?[w] = nil }
        } else {
            hostLaunchedTabs[s.profileID]?[w] = .some(seen)
        }
    }
    private let fileURL: URL
    /// Sessions whose tab was never found are given up after this long.
    static let launchTimeout: TimeInterval = 180

    /// A mirror holds another instance's sessions (a fat client's view of
    /// the server's): fed by `applyMirror`, never read from or written to disk.
    private let isMirror: Bool

    init(fileURL: URL? = nil) {
        isMirror = false
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let appSupport = FileManager.default.urls(
                for: .applicationSupportDirectory, in: .userDomainMask).first!
            self.fileURL = appSupport
                .appendingPathComponent("BromureAC", isDirectory: true)
                .appendingPathComponent("sessions.json")
        }
        load()
        // Once: sessions named by cutting their first message (before the
        // title rule) get a real title. Renamed ones are left alone.
        let key = "sessions.retitled.v1"
        if !UserDefaults.standard.bool(forKey: key) {
            UserDefaults.standard.set(true, forKey: key)
            if retitleFromOpeningMessages() > 0 { save() }
        }
    }

    /// Re-title sessions whose title is just their opening message cut
    /// short (never renamed by the user). Returns how many changed.
    @discardableResult
    func retitleFromOpeningMessages() -> Int {
        var n = 0
        for i in sessions.indices where sessions[i].userTitled != true {
            guard let msg = sessions[i].openingMessage, !msg.isEmpty else { continue }
            let title = sessions[i].title
            let bare = title.trimmingCharacters(in: CharacterSet(charactersIn: "….").union(.whitespaces))
            let first = msg.split(whereSeparator: \.isNewline).first.map(String.init) ?? msg
            guard bare.count >= 3, first.lowercased().hasPrefix(bare.lowercased()) else { continue }
            let better = AgentSession.title(fromMessage: msg)
            guard !better.isEmpty, better != title else { continue }
            sessions[i].title = better
            n += 1
        }
        return n
    }

    init(mirror: Bool) {
        isMirror = mirror
        fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("sessions-mirror.json")
    }

    /// Replace the whole list with the server's (a fat client's poll). Twins
    /// an older server may still carry (see `twins(in:)`) are left out of
    /// the mirror — the server's own copy is its business.
    func applyMirror(_ list: [AgentSession]) {
        let drop = Self.twins(in: list).drop
        let list = drop.isEmpty ? list : list.filter { !drop.contains($0.id) }
        guard list != sessions else { return }
        sessions = list
    }

    func session(_ id: UUID) -> AgentSession? { sessions.first { $0.id == id } }

    func upsert(_ s: AgentSession) {
        if let i = sessions.firstIndex(where: { $0.id == s.id }) { sessions[i] = s }
        else { sessions.insert(s, at: 0) }
        save()
    }

    /// Better names for sessions still called "<Agent> in <folder>": the
    /// agent's own title for the conversation (Claude generates one), else
    /// its first request. Never over a name the user gave, or one the agent
    /// chose; a first-request title gives way to the agent's once it exists.
    func adoptTranscriptTitles(_ ids: [UUID], lookup: (UUID) -> (agentTitle: String?, firstPrompt: String?)?) {
        for id in ids {
            guard let s = session(id), s.userTitled != true, let found = lookup(id) else { continue }
            guard AgentSession.isPlaceholderTitle(s.title, of: s, firstPrompt: found.firstPrompt) else { continue }
            let better = found.agentTitle
                ?? found.firstPrompt.map { AgentSession.title(fromMessage: $0) }
            guard let better, !better.isEmpty, better != s.title,
                  !Self.isPredecessorTitle(better, of: id, successorOf: successorOf, in: sessions) else { continue }
            mutate(id) { $0.title = better }
        }
    }

    /// Sessions that took over a tab another let go of to a new agent run
    /// (new → old), this app run.
    private(set) var successorOf: [UUID: UUID] = [:]

    /// Whether `title` is the session `id` took its tab over from's — what
    /// the tab's (or the folder's) previous conversation says, never this
    /// session's own.
    nonisolated static func isPredecessorTitle(_ title: String, of id: UUID, successorOf: [UUID: UUID],
                                               in sessions: [AgentSession]) -> Bool {
        guard let old = successorOf[id], let p = sessions.first(where: { $0.id == old }) else { return false }
        if p.title == title { return true }
        if let m = p.openingMessage, !m.isEmpty, AgentSession.title(fromMessage: m) == title { return true }
        return false
    }

    /// The agent finished a turn, or stopped to ask: one more reply to read.
    func noteReply(_ id: UUID) {
        guard !isMirror, let i = sessions.firstIndex(where: { $0.id == id }) else { return }
        sessions[i].replies = (sessions[i].replies ?? 0) + 1
        sessions[i].activeAt = Date()
        save()
        onReply?(id)
    }

    /// The agent did something that counts as activity without being a
    /// reply to read (a hook-less agent's turn ending): the card's time.
    func noteActive(_ id: UUID, at now: Date = Date()) {
        guard !isMirror, let i = sessions.firstIndex(where: { $0.id == id }) else { return }
        sessions[i].activeAt = now
        save()
    }

    /// Told after each `noteReply` (the app reads it at once if the session
    /// is on screen, and tells its clients).
    var onReply: ((UUID) -> Void)?

    /// Someone read the session, up to `seen` replies (what their screen
    /// showed; nil: all of them). Never goes back, never past the count.
    /// False when nothing changed.
    @discardableResult
    func markRead(_ id: UUID, upTo seen: Int? = nil) -> Bool {
        guard let i = sessions.firstIndex(where: { $0.id == id }), let n = sessions[i].replies else { return false }
        let upTo = min(seen ?? n, n)
        guard upTo > (sessions[i].readReplies ?? 0) else { return false }
        sessions[i].readReplies = upTo
        save()
        return true
    }

    func mutate(_ id: UUID, _ change: (inout AgentSession) -> Void) {
        guard let i = sessions.firstIndex(where: { $0.id == id }) else { return }
        change(&sessions[i])
        save()
    }

    func remove(_ id: UUID) {
        sessions.removeAll { $0.id == id }
        onRemove?(id)
        save()
    }

    /// Told whenever a session leaves the store (a forget, a dropped twin),
    /// so what hangs off it elsewhere — its transcript copy — goes too.
    var onRemove: ((UUID) -> Void)?

    /// Put a session away (or take it back out). Archiving is a flag: the
    /// engine ends the agent, the list moves the row to the Archived fold.
    func setArchived(_ id: UUID, _ archived: Bool, now: Date = Date()) {
        guard let i = sessions.firstIndex(where: { $0.id == id }),
              sessions[i].isArchived != archived else { return }
        sessions[i].archivedAt = archived ? now : nil
        // Put away = ended: no liveness verdict survives it (an archived
        // session read "agent alive" with its machine off — S3-5).
        if archived { sessions[i].agentAlive = nil; deadSince[id] = nil }
        save()
    }

    /// Whether a workspace is gone for good (deleted, by any path), for the
    /// sessions it leaves behind: they stay archived — no resume, no
    /// unarchive brings back a session there is no machine to run — and
    /// out of every peer's reach. The app sets it (the loaded workspaces
    /// and their directories); never gone until then.
    @ObservationIgnored var workspaceGone: (UUID) -> Bool = { _ in false }

    /// Archive the sessions of workspaces that are gone (deleted, by any
    /// path): "Paused" says a message carries on, but there's no machine
    /// left to wake, and peers shouldn't be offered them (the delegation
    /// tools never reach an archived session). `gone` answers per
    /// workspace id. Returns the sessions archived.
    @discardableResult
    func archiveSessions(ofGoneWorkspaces gone: (UUID) -> Bool, now: Date = Date()) -> [UUID] {
        var verdict: [UUID: Bool] = [:]
        var archived: [UUID] = []
        for i in sessions.indices where !sessions[i].isArchived && !sessions[i].isDeleted {
            let pid = sessions[i].profileID
            let isGone = verdict[pid] ?? gone(pid)
            verdict[pid] = isGone
            guard isGone else { continue }
            sessions[i].archivedAt = now
            sessions[i].agentAlive = nil
            deadSince[sessions[i].id] = nil
            archived.append(sessions[i].id)
        }
        if !archived.isEmpty { save() }
        return archived
    }

    /// Sessions on machines that aren't attached (off, suspended): no
    /// verdict about their agents holds any more — the next probe, once the
    /// machine is back, decides again.
    func clearLiveness(outside attached: Set<UUID>) {
        var changed = false
        // An index the probe never stamped, its machine gone meanwhile: it
        // may be anyone's tab when the machine is back.
        for s in sessions where !attached.contains(s.profileID) && s.windowID == nil {
            if let w = s.windowIndex { inheritedIndex[s.id] = w }
        }
        for i in sessions.indices where sessions[i].agentAlive != nil
            && !attached.contains(sessions[i].profileID) {
            sessions[i].agentAlive = nil
            deadSince[sessions[i].id] = nil
            changed = true
        }
        if changed { save() }
    }

    /// Give a session the name agents and the composer reach it by
    /// ("@nick"); nil or nothing usable clears it. Refuses a name another
    /// session holds — the reason, else nil.
    @discardableResult
    /// `reclaim`: take the name from the archived session holding it
    /// (the user said yes to `checkNickname`'s question).
    func setNickname(_ id: UUID, _ raw: String?, reclaim: Bool = false) -> String? {
        guard let i = sessions.firstIndex(where: { $0.id == id }) else {
            return NSLocalizedString("Unknown session.", comment: "nickname")
        }
        guard let raw, let nick = DelegationNotice.normalizeNickname(raw) else {
            sessions[i].nickname = nil
            save()
            return nil
        }
        if let j = holder(of: nick, besides: id) {
            guard reclaim, sessions[j].isArchived else {
                switch checkNickname(id, raw) {
                case .refused(let why), .reclaim(let why): return why
                case .ok: return nil
                }
            }
            sessions[j].nickname = nil
        }
        sessions[i].nickname = nick
        save()
        return nil
    }

    enum NicknameVerdict: Equatable {
        case ok
        /// Another live session has it.
        case refused(String)
        /// An archived session has it: the question to put to the user.
        case reclaim(String)
    }

    /// Whether `id` may take `raw`, without taking it — the sheet asks
    /// before it sets (a fat client asks its mirror, so a refusal shows at
    /// once instead of the name silently not taking).
    func checkNickname(_ id: UUID, _ raw: String) -> NicknameVerdict {
        guard let nick = DelegationNotice.normalizeNickname(raw), let j = holder(of: nick, besides: id)
        else { return .ok }
        let other = sessions[j]
        guard other.isArchived else {
            return .refused(String(format: NSLocalizedString("@%@ is already “%@”.", comment: "nickname"), nick, other.title))
        }
        let when = DateFormatter.localizedString(from: other.lastSeenAt ?? other.createdAt,
                                                 dateStyle: .medium, timeStyle: .none)
        return .reclaim(String(format: NSLocalizedString(
            "@%@ was used by archived session “%@”, last on %@. Reuse it for this session?",
            comment: "nickname: taking it from an archived session"), nick, other.title, when))
    }

    private func holder(of nick: String, besides id: UUID) -> Int? {
        sessions.firstIndex { $0.id != id && !$0.isDeleted && $0.nickname?.lowercased() == nick.lowercased() }
    }

    /// The Kimi sessions (`session_<uuid>`) the sessions on `profileID`
    /// other than `besides` own — never another tab's to read or take.
    func kimiSessionsClaimed(profileID: UUID, besides: UUID?) -> [String] {
        sessions.compactMap { o in
            guard o.id != besides, o.profileID == profileID, o.tool == .kimi, !o.isDeleted,
                  let id = o.agentTranscriptID, AgentSessionLocator.isKimiSessionID(id) else { return nil }
            return id
        }
    }

    /// `kimiSessionsClaimed` for a session the roster adopted, minus the
    /// conversations of unbound sessions it may be the twin of (the one it
    /// took the tab from, or one that let go of this very tab): reading
    /// and learning such a conversation is what folds the adoptee back
    /// into its original (`setTranscriptID`). Anyone else's stay off limits.
    func kimiSessionsClaimed(byAdoptee s: AgentSession) -> [String] {
        guard s.isPlainAdoptee || successorOf[s.id] != nil, let w = s.windowIndex else {
            return kimiSessionsClaimed(profileID: s.profileID, besides: s.id)
        }
        let twins = Set(sessions.filter { o in
            o.id != s.id && o.profileID == s.profileID && o.tool == s.tool
                && o.windowIndex == nil && o.launchingSince == nil && !o.isArchived && !o.isDeleted
                && (successorOf[s.id] == o.id || o.releasedWindowIndex == w)
        }.map(\.id))
        return sessions.compactMap { o in
            guard o.id != s.id, !twins.contains(o.id), o.profileID == s.profileID, o.tool == .kimi,
                  !o.isDeleted, let id = o.agentTranscriptID,
                  AgentSessionLocator.isKimiSessionID(id) else { return nil }
            return id
        }
    }

    /// Whether `s` is the only live Kimi tab in its folder that doesn't
    /// know its conversation yet — so the newest journal there nobody
    /// else claims can only be its own.
    func isSoleUnpinnedKimi(_ s: AgentSession) -> Bool {
        let cwd = SessionHome.guestPath(s.cwd)
        return !sessions.contains { o in
            o.id != s.id && o.profileID == s.profileID && o.tool == .kimi && !o.isDeleted
                && o.windowIndex != nil && SessionHome.guestPath(o.cwd) == cwd
                && o.agentTranscriptID.map(AgentSessionLocator.isKimiSessionID) != true
        }
    }

    /// Which conversation a chat for `s` may read — one rule for the app's own
    /// chat and the fat client's: the session's own, never the folder's newest
    /// (an archived session's, a second session's live one).
    func chatTranscriptPin(for s: AgentSession?, profileID: UUID) -> TranscriptPin {
        if let s, s.tool == .kimi, let id = s.agentTranscriptID, AgentSessionLocator.isKimiSessionID(id) {
            return TranscriptPin(kimiSession: id)
        }
        if let s, s.tool == .grok || s.tool == .codex || s.tool == .omp {
            var pin = TranscriptPin.conversation(tool: s.tool.rawValue, id: s.agentTranscriptID)
            if pin != TranscriptPin() { return pin }
            // Not pinned yet: never another session's conversation.
            pin.foreignConversations = conversationsClaimed(tool: s.tool, profileID: profileID, besides: s.id)
            return pin
        }
        var pin = TranscriptPin()
        pin.kimiExclude = kimiSessionsClaimed(profileID: profileID, besides: s?.id)
        return pin
    }

    /// The uuid-named conversations sessions of `tool` on `profileID` other
    /// than `besides` own, lowercased.
    func conversationsClaimed(tool: Profile.Tool, profileID: UUID, besides: UUID?) -> [String] {
        sessions.compactMap { o in
            guard o.id != besides, o.profileID == profileID, o.tool == tool, !o.isDeleted,
                  let id = o.agentTranscriptID, AgentSessionLocator.isConversationUUID(id) else { return nil }
            return id.lowercased()
        }
    }

    #if os(macOS) || BROMURE_LINUX   // the session engine's server side
    /// The Codex conversations (rollout uuids) the sessions on `profileID`
    /// other than `besides` own — never another session's to resume.
    func codexConversationsClaimed(profileID: UUID, besides: UUID?) -> [String] {
        conversationsClaimed(tool: .codex, profileID: profileID, besides: besides)
    }

    /// The same for Grok (its session folders' uuids).
    func grokConversationsClaimed(profileID: UUID, besides: UUID?) -> [String] {
        conversationsClaimed(tool: .grok, profileID: profileID, besides: besides)
    }

    /// The window a hook's status report belongs to: the one it was filed
    /// under (`index`), unless the conversation it names (`conversation`,
    /// the hook's session id) says otherwise —
    ///  • a session that owns that conversation: its window;
    ///  • a Codex window whose own conversation is another: not its report.
    ///    Codex runs hooks in its shared background server, which carries
    ///    the tab of whichever Codex started it — a second Codex session's
    ///    turns showed the first, idle one "Working". The report goes to
    ///    the one live Codex session that has no conversation of its own
    ///    yet, or nowhere (nil) when that's ambiguous.
    /// No conversation named (an older reporter): `index`.
    nonisolated static func statusWindow(index: Int, conversation: String?, profileID: UUID,
                                         sessions: [AgentSession]) -> Int? {
        statusRoute(index: index, conversation: conversation, profileID: profileID, sessions: sessions)?.window
    }

    /// `statusWindow`, with the session the conversation picked (`owner`),
    /// nil when the report simply stays at `index`. A report re-routed to
    /// another window takes its branch from that session -- bound to its tab
    /// together with the tab's branch -- not from the pane it was filed under,
    /// which is another tab's (Finding: "Rerouted Codex turn end loses branch
    /// before roster catches up").
    nonisolated static func statusRoute(index: Int, conversation: String?, profileID: UUID,
                                        sessions: [AgentSession]) -> (window: Int, owner: AgentSession?)? {
        guard let sid = conversation?.lowercased(), AgentSessionLocator.isConversationUUID(sid) else { return (index, nil) }
        let mine = sessions.filter { $0.profileID == profileID && !$0.isDeleted && !$0.isArchived }
        if let owner = mine.first(where: { $0.agentTranscriptID?.lowercased() == sid && $0.windowIndex != nil }),
           let w = owner.windowIndex {
            return (w, owner)
        }
        guard let here = mine.first(where: { $0.windowIndex == index }), here.tool == .codex,
              let own = here.agentTranscriptID, AgentSessionLocator.isConversationUUID(own),
              own.lowercased() != sid else { return (index, nil) }
        let unpinned = mine.filter {
            $0.tool == .codex && $0.windowIndex != nil && $0.id != here.id
                && $0.agentTranscriptID.map(AgentSessionLocator.isConversationUUID) != true
        }
        guard unpinned.count == 1, let w = unpinned[0].windowIndex else { return nil }
        return (w, unpinned[0])
    }
    #endif

    /// The conversation id the agent's hook reported for this session.
    /// A session the roster just adopted whose conversation turns out to be
    /// an unbound session's own is that session's tab, not a new one: the
    /// original gets its tab back and the adoptee goes (`foldTwin`).
    func setLastModel(_ id: UUID, _ model: String) {
        guard let i = sessions.firstIndex(where: { $0.id == id }), sessions[i].lastModel != model else { return }
        sessions[i].lastModel = model
        save()
    }

    func setTranscriptID(_ id: UUID, _ tid: String) {
        guard let i = sessions.firstIndex(where: { $0.id == id }), sessions[i].agentTranscriptID != tid else { return }
        if let o = Self.twinOrigin(of: sessions[i], transcriptID: tid, in: sessions,
                                   successorOf: successorOf[id]) {
            foldTwin(adoptee: id, into: o)
            return
        }
        sessions[i].agentTranscriptID = tid
        save()
    }

    /// The unbound session `adoptee` (a roster adoption: no launch, no
    /// words of the user's) duplicates, now that its live tab named
    /// conversation `tid`: same machine, same agent, same conversation id,
    /// let go of its tab (a restore read as a new run; a roster hiccup) and
    /// not being relaunched, archived or deleted.
    nonisolated static func twinOrigin(of adoptee: AgentSession, transcriptID tid: String,
                                       in list: [AgentSession], successorOf: UUID?) -> UUID? {
        guard adoptee.windowIndex != nil, !adoptee.isDeleted, !adoptee.isArchived,
              adoptee.isPlainAdoptee || successorOf != nil else { return nil }
        let t = tid.lowercased()
        let matches = list.filter { o in
            o.id != adoptee.id && o.profileID == adoptee.profileID && o.tool == adoptee.tool
                && o.windowIndex == nil && o.launchingSince == nil
                && !o.isDeleted && !o.isArchived
                && o.agentTranscriptID?.lowercased() == t
        }
        // The one it took the tab from, else the only candidate.
        if let p = successorOf, matches.contains(where: { $0.id == p }) { return p }
        return matches.count == 1 ? matches[0].id : nil
    }

    /// `original` takes back `adoptee`'s tab, liveness and process stamps;
    /// the adoptee leaves the store. The window showing the adoptee follows.
    private func foldTwin(adoptee: UUID, into original: UUID, now: Date = Date()) {
        guard let a = sessions.first(where: { $0.id == adoptee }),
              let i = sessions.firstIndex(where: { $0.id == original }) else { return }
        sessions[i].windowIndex = a.windowIndex      // clears releasedWindowIndex
        sessions[i].windowID = a.windowID
        sessions[i].bootID = a.bootID
        sessions[i].agentProcessStart = a.agentProcessStart
        sessions[i].agentProcessPID = a.agentProcessPID
        sessions[i].agentProcessUptime = a.agentProcessUptime
        sessions[i].releasedWindowIndex = nil
        sessions[i].endedAt = nil
        sessions[i].lastError = nil
        sessions[i].agentAlive = a.agentAlive
        sessions[i].agentSeenAt = a.agentSeenAt ?? sessions[i].agentSeenAt
        sessions[i].lastSeenAt = now
        if let w = a.windowIndex { succeededAt[entryKey(a.profileID, w)] = nil }
        sessions.removeAll { $0.id == adoptee }
        successorOf[adoptee] = nil
        deadSince[adoptee] = nil
        missingSince[adoptee] = nil
        onRemove?(adoptee)
        save()
        onSucceeded?(adoptee, original)
    }

    /// The session called "@nick", if any (case-insensitive).
    func session(nickname: String) -> AgentSession? {
        guard let nick = DelegationNotice.normalizeNickname(nickname)?.lowercased() else { return nil }
        return sessions.first { !$0.isDeleted && $0.nickname?.lowercased() == nick }
    }

    /// Mark a session deleted: gone from every list now, purged once its
    /// tab is (see `purgeDeleted`).
    func setDeleted(_ id: UUID, now: Date = Date()) {
        guard let i = sessions.firstIndex(where: { $0.id == id }), !sessions[i].isDeleted else { return }
        sessions[i].deletedAt = now
        save()
    }

    /// Deleted sessions whose tab is gone (or never came) leave the store.
    @discardableResult
    private func purgeDeleted() -> Bool {
        let gone = sessions.filter { $0.isDeleted && $0.windowIndex == nil && $0.launchingSince == nil }
        guard !gone.isEmpty else { return false }
        sessions.removeAll { s in gone.contains { $0.id == s.id } }
        for s in gone { onRemove?(s.id) }
        return true
    }

    /// Record a liveness probe result. In memory every tick; persisted only
    /// when the verdict flips, so the poll doesn't rewrite the file every
    /// few seconds.
    /// The liveness probe read the guest's boot id. A session bound in an
    /// earlier boot lost its tab with that boot — the index it holds now
    /// belongs to whatever opened since (a new session, a relaunch), and
    /// trusting it typed notices into that agent and showed its transcript.
    /// Unbind it (Ended, resumable); a binding without a boot yet takes
    /// this one. False when the session is no longer bound here. A session
    /// being resumed is only unbound: the boot is the resume's own doing,
    /// and its relaunch is on the way — it never "finished".
    @discardableResult
    func checkBoot(_ id: UUID, bootID: String, now: Date = Date()) -> Bool {
        guard !bootID.isEmpty, let i = sessions.firstIndex(where: { $0.id == id }),
              sessions[i].windowIndex != nil else { return false }
        if sessions[i].bootID == nil {
            sessions[i].bootID = bootID
            noteProbedTab(sessions[i])
            save()
            return true
        }
        guard sessions[i].bootID != bootID else { return true }
        hostLaunchedTabs[sessions[i].profileID] = nil   // a reboot: indices start over
        hostTabMissingSince[sessions[i].profileID] = nil
        sessions[i].windowIndex = nil
        sessions[i].bootID = nil
        if !sessions[i].isLaunching { sessions[i].endedAt = now }
        sessions[i].agentAlive = nil
        save()
        return false
    }

    /// The liveness probe read the tmux window id at the session's index.
    /// The first one seen is stamped; a different one later means the tab
    /// was closed and the index went to another window (a task's resumed
    /// tab, a new session): unbind, exactly like a boot change. Archived and
    /// deleted sessions are never stamped — a tab they'd claim now could
    /// only be a newcomer at their old index. False when the session is no
    /// longer bound to that window.
    @discardableResult
    func checkWindow(_ id: UUID, windowID: String, now: Date = Date()) -> Bool {
        guard !windowID.isEmpty, let i = sessions.firstIndex(where: { $0.id == id }),
              sessions[i].windowIndex != nil else { return false }
        if sessions[i].windowID == nil {
            if sessions[i].isArchived || sessions[i].isDeleted { return false }
            sessions[i].windowID = windowID
            noteProbedTab(sessions[i])
            save()
            return true
        }
        guard sessions[i].windowID != windowID else { return true }
        sessions[i].windowIndex = nil   // forgets the window id too
        if !sessions[i].isLaunching { sessions[i].endedAt = now }
        sessions[i].agentAlive = nil
        save()
        return false
    }

    /// The liveness probe read when the agent process in the session's tab
    /// started. The first one seen is stamped. A different one is the
    /// session's own when we started it (a launch, a resume or a restart in
    /// place); otherwise, once the session's agent had exited, it is the
    /// user starting the agent again in that tab — a NEW conversation:
    /// the session lets go of the tab (keeping its title, folder,
    /// transcript and held messages) and the roster adopts the tab as a
    /// session of its own. False when the session no longer holds the tab.
    @discardableResult
    func checkAgentProcess(_ id: UUID, start: Int, pid: Int? = nil, uptime: Int? = nil,
                           now: Date = Date()) -> Bool {
        guard start > 0, let i = sessions.firstIndex(where: { $0.id == id }),
              let w = sessions[i].windowIndex else { return false }
        let s = sessions[i]
        func stamp() {
            let changed = sessions[i].agentProcessStart != start
                || (pid != nil && sessions[i].agentProcessPID != pid)
                || (uptime != nil && sessions[i].agentProcessUptime != uptime)
            guard changed else { return }
            sessions[i].agentProcessStart = start
            if let pid { sessions[i].agentProcessPID = pid }
            if let uptime { sessions[i].agentProcessUptime = uptime }
            save()
        }
        guard let known = s.agentProcessStart else { stamp(); return true }
        switch Self.sameAgentProcess(s, start: start, pid: pid, uptime: uptime,
                                     restoredAt: restoredAt[s.profileID], now: now) {
        case .same:
            stamp()   // a restore's clock resync moved the wall-clock start
            return true
        case .different:
            break
        case .unknown:
            if abs(known - start) <= 2 { stamp(); return true }
        }
        guard Self.isNewAgentRun(s, start: start, now: now) else {
            stamp()
            return true
        }
        sessions[i].windowIndex = nil          // forgets the window id and start
        sessions[i].releasedWindowIndex = w
        if sessions[i].endedAt == nil { sessions[i].endedAt = now }
        sessions[i].agentAlive = nil
        deadSince[id] = nil
        save()
        succeededAt[entryKey(s.profileID, w)] = id
        return false
    }

    enum ProcessIdentity: Equatable { case same, different, unknown }

    /// Whether the process the probe saw is the one stamped on `s`, judged
    /// on what a restore from saved state doesn't change: the pid and its
    /// start in seconds since boot (the boot and the tmux window were
    /// checked before — `checkBoot`, `checkWindow`). A stamp from before
    /// the pid was read (an older build) can't tell; then, right after the
    /// workspace was restored, any shift of the wall-clock start is the
    /// guest's clock catching up, never a new run (a pid the stamp does
    /// know and that differs is a different process, restore or not).
    nonisolated static func sameAgentProcess(_ s: AgentSession, start: Int, pid: Int?, uptime: Int?,
                                             restoredAt: Date?, now: Date = Date()) -> ProcessIdentity {
        if let pid, let known = s.agentProcessPID {
            guard pid == known else { return .different }
            if let uptime, let k = s.agentProcessUptime, abs(uptime - k) > 2 { return .different }
            return .same
        }
        if let r = restoredAt, now.timeIntervalSince(r) < restoreGrace { return .same }
        return .unknown
    }

    /// How long after a restore from saved state a session's stamp that
    /// carries no pid (an older build's) forgives a shifted start.
    nonisolated static let restoreGrace: TimeInterval = 600
    /// Workspaces restored from saved state (in this app run), and when.
    @ObservationIgnored private(set) var restoredAt: [UUID: Date] = [:]

    /// A workspace came back from saved state: its agents are the very
    /// processes that were suspended, whatever their start reads now.
    func noteRestored(profileID: UUID, at: Date = Date()) {
        restoredAt[profileID] = at
    }

    /// A different agent process in `s`'s tab (started at `start`, guest
    /// epoch seconds) is a new run, not the session's: nothing of ours
    /// (re)started it — no launch under way, no resume or in-place restart
    /// (both stamp `resumedAt`) lately or around then. Whether the old
    /// agent had been SEEN gone doesn't matter: quitting and starting it
    /// again between two probes (or while the app was closed) is a new
    /// conversation all the same. "Lately" is on the host's clock, so a
    /// guest clock that drifted can't turn our own restart into a stranger.
    nonisolated static func isNewAgentRun(_ s: AgentSession, start: Int, now: Date = Date()) -> Bool {
        if s.isLaunching { return false }
        // A launch's first moments: a launcher may run the agent's binary
        // briefly before the real one.
        if now.timeIntervalSince(s.createdAt) < 120 { return false }
        if let r = s.resumedAt {
            if now.timeIntervalSince(r) < 120 { return false }
            if abs(r.timeIntervalSince1970 - TimeInterval(start)) <= 90 { return false }
        }
        return true
    }

    /// Tabs a session let go of to a new agent run, until the roster adopts
    /// that run (`onSucceeded` then tells the window to follow).
    private var succeededAt: [String: UUID] = [:]
    private func entryKey(_ profileID: UUID, _ index: Int) -> String { "\(profileID.uuidString)#\(index)" }
    /// A session let go of its tab to a new agent run, now a session of its
    /// own: (old, new). The window showing the old one follows.
    var onSucceeded: ((UUID, UUID) -> Void)?

    /// Let go of the session's tab (it is being closed, or it is another's).
    func unbind(_ id: UUID, now: Date = Date()) {
        guard let i = sessions.firstIndex(where: { $0.id == id }),
              sessions[i].windowIndex != nil else { return }
        sessions[i].windowIndex = nil
        if !sessions[i].isLaunching { sessions[i].endedAt = now }
        sessions[i].agentAlive = nil
        save()
    }

    /// What the agent's transcript says about its turn (see
    /// `AgentSession.transcriptWorking`). Persisted only on change.
    func setTranscriptWorking(_ id: UUID, _ working: Bool?) {
        guard let i = sessions.firstIndex(where: { $0.id == id }),
              sessions[i].transcriptWorking != working else { return }
        sessions[i].transcriptWorking = working
        save()
    }

    func setLiveness(_ id: UUID, alive: Bool, now: Date = Date()) {
        guard let i = sessions.firstIndex(where: { $0.id == id }) else { return }
        if alive {
            deadSince[id] = nil
        } else {
            // Two strikes: one probe that finds nothing (a busy guest, a
            // truncated ps) must not flip a live chat into "Ended" and back.
            let first = deadSince[id] ?? now
            deadSince[id] = first
            if now.timeIntervalSince(first) < Self.deadGrace, sessions[i].agentAlive != false { return }
        }
        let changed = sessions[i].agentAlive != alive
        // Written only when it moves: any write to `sessions` re-renders the sidebar.
        if changed { sessions[i].agentAlive = alive }
        if alive, Self.restamp(sessions[i].agentSeenAt, now, since: Self.started(sessions[i])) {
            sessions[i].agentSeenAt = now
        }
        if changed { save() }
    }

    /// How long a probe has to keep finding no agent before the verdict is
    /// "exited"; and how long a tab may be missing from the roster before
    /// the session is "ended" (a roster still loading shows nothing at all).
    static let deadGrace: TimeInterval = 6
    static let missingGrace: TimeInterval = 8

    /// How stale `lastSeenAt` / `agentSeenAt` get before a pass restamps
    /// them. Every pass used to (the state feed alone runs one up to 2.5
    /// times a second), so the store always changed: each pass re-rendered
    /// and re-measured the whole sidebar and rewrote sessions.json, most of a
    /// busy server's main thread. Both read in seconds-to-minutes.
    nonisolated static let seenStride: TimeInterval = 30

    /// Whether a seen-stamp is due: never set, `seenStride` old, or from
    /// before `since` (a restart or resume: "has the agent run since?"
    /// must answer yes on the first pass that sees it).
    nonisolated static func restamp(_ stamp: Date?, _ now: Date, since: Date = .distantPast) -> Bool {
        guard let stamp else { return true }
        return stamp < since || now.timeIntervalSince(stamp) >= seenStride
    }

    /// The session's last (re)start, as `agentExited` counts it.
    nonisolated static func started(_ s: AgentSession) -> Date {
        max(s.createdAt, s.resumedAt ?? .distantPast)
    }
    private var deadSince: [UUID: Date] = [:]
    private var missingSince: [UUID: Date] = [:]

    /// Unstamped bindings this run can't vouch for: read from disk (the
    /// guest may have rebooted since), or held while their machine was
    /// away. Anything else unstamped was bound from the live roster in this
    /// run — reconcile just saw that tab at that index.
    private var inheritedIndex: [UUID: Int] = [:]

    /// A binding reconcile made from the live roster in this run and the
    /// probe hasn't stamped yet (no window id, so `reapArchived` could never
    /// prove it): its index is this session's tab, closable now.
    func boundThisRun(_ s: AgentSession) -> Bool {
        guard let w = s.windowIndex, s.windowID == nil else { return false }
        return inheritedIndex[s.id] != w
    }

    /// The session bound to a workspace's tmux window, if any.
    /// A live (not archived, not deleted) one first: an archived session can
    /// still hold the index a newcomer just took, until the probe lets go.
    func session(profileID: UUID, windowIndex: Int) -> AgentSession? {
        sessions.first { $0.profileID == profileID && $0.windowIndex == windowIndex
            && !$0.isArchived && !$0.isDeleted }
            ?? sessions.first { $0.profileID == profileID && $0.windowIndex == windowIndex }
    }

    /// Bring the store in line with what the workspaces actually show:
    /// bind a launching session to its new tab, mark sessions whose tab went
    /// away as ended, adopt agent tabs nobody registered, refresh titles.
    /// Only ATTACHED workspaces (with a live roster) are judged — a
    /// suspended workspace's sessions are asleep, not gone.
    func reconcile(entries: [SessionListModel.VMEntry], now: Date = Date()) {
        var changed = false
        for entry in entries {
            let tabs = entry.model.tabs
            // A running workspace always has its shell window: an empty
            // roster is one that hasn't loaded yet (right after a launch or
            // a reattach) — judging it would end every session it hosts.
            // Likewise the pills a resume paints from its suspend snapshot
            // (labels only, all at index 0) and a fresh boot's placeholder:
            // adopting those once made a session at window 0 out of EVERY
            // saved pill. Only the guest's own roster counts.
            guard !tabs.isEmpty, entry.model.rosterLive else { continue }
            let indices = Set(tabs.map(\.index))
            // A host tab that closed: its index may go to anyone next. Not
            // on one roster without it (a refresh mid-way, a window moved
            // out and back): only once it's been gone `missingGrace`, as a
            // session's binding is.
            if let held = hostLaunchedTabs[entry.id] {
                for w in held.keys {
                    if indices.contains(w) { hostTabMissingSince[entry.id]?[w] = nil; continue }
                    let first = hostTabMissingSince[entry.id]?[w] ?? now
                    hostTabMissingSince[entry.id, default: [:]][w] = first
                    if now.timeIntervalSince(first) >= Self.missingGrace {
                        hostLaunchedTabs[entry.id]?[w] = nil
                        hostTabMissingSince[entry.id]?[w] = nil
                        changed = true
                    }
                }
            }
            // 0. Stale bindings: after a reboot the window indices start over,
            // so a session's index may now be another tab (one we opened
            // under a different name). Unbind first, so the launch waiting
            // for that very tab can claim it below.
            for i in sessions.indices where sessions[i].profileID == entry.id {
                let s = sessions[i]
                guard let w = s.windowIndex, let tab = tabs.first(where: { $0.index == w }) else { continue }
                var stale = false
                if let mine = s.launchDisplay, let d = tab.display, !d.isEmpty, d != mine { stale = true }
                // No launch name to compare (an adopted or older session): a
                // tab that works in another folder isn't this session's.
                // The home itself is exempt — an agent started there may
                // move to a scratch folder of its own.
                let home = SessionHome.guestPath("~")
                let mineCwd = SessionHome.guestPath(s.cwd)
                if !stale, s.launchDisplay == nil, mineCwd != home,
                   let tc = tab.cwd, !tc.isEmpty, SessionHome.guestPath(tc) != mineCwd {
                    stale = true
                }
                guard stale else { continue }
                sessions[i].windowIndex = nil
                if !s.isLaunching { sessions[i].endedAt = now }   // a resume under way
                sessions[i].agentAlive = nil
                changed = true
            }
            // 1. Sessions of this workspace with a tab: still there?
            for i in sessions.indices where sessions[i].profileID == entry.id {
                var s = sessions[i]
                if let w = s.windowIndex {
                    if indices.contains(w) {
                        missingSince[s.id] = nil
                        if s.endedAt != nil { s.endedAt = nil }
                        if Self.restamp(s.lastSeenAt, now) { s.lastSeenAt = now }
                        if let tab = tabs.first(where: { $0.index == w }) {
                            if Self.agentRunning(s, in: tab),
                               Self.restamp(s.agentSeenAt, now, since: Self.started(s)) { s.agentSeenAt = now }
                            // Not while its agent is known gone: a title in
                            // the tab then is a new run's (`checkAgentProcess`
                            // hands that tab to a session of its own).
                            if s.userTitled != true, s.agentAlive != false,
                               let raw = Self.agentTitle(from: tab),
                               let better = AgentSession.title(fromAgent: raw, of: s),
                               better != s.title,
                               !Self.isPredecessorTitle(better, of: s.id, successorOf: successorOf, in: sessions) {
                                s.title = better   // the agent named its session
                            }
                        }
                    } else {
                        // Gone for good, or a roster that's mid-refresh? Give
                        // it a moment before calling the session ended.
                        let first = missingSince[s.id] ?? now
                        missingSince[s.id] = first
                        if now.timeIntervalSince(first) >= Self.missingGrace {
                            missingSince[s.id] = nil
                            s.windowIndex = nil
                            s.agentAlive = nil
                            if !s.isLaunching { s.endedAt = now }   // a resume under way
                        }
                    }
                } else if s.launchingSince != nil, s.launchBaselineIndex != nil {
                    // 2. A launch waiting for its tab — only once the tab
                    // command is out (the baseline is set then; before that
                    // the workspace's own shell would be mistaken for it):
                    // the new tab carrying the session's name (see
                    // `launchTab`). Window indices are per machine: another
                    // workspace's session on index 1 says nothing about
                    // this one's tab 1.
                    let bound = Set(sessions.filter { $0.profileID == entry.id }.compactMap { $0.windowIndex })
                    let candidates = tabs.filter { t in
                        Self.isPastBaseline(t, of: s) && !bound.contains(t.index) && t.containerID == nil
                    }
                    let soleLaunch = !sessions.contains { o in
                        o.id != s.id && o.profileID == entry.id && o.windowIndex == nil
                            && o.launchingSince != nil && o.launchBaselineIndex != nil
                    }
                    if let tab = Self.launchTab(for: s, in: candidates, soleLaunch: soleLaunch) {
                        s.windowIndex = tab.index
                        hostLaunchedTabs[entry.id, default: [:]][tab.index] = .some(nil)   // sealed once probed
                        s.bootID = nil   // stamped by the next probe
                        s.launchingSince = nil
                        s.launchBaselineIndex = nil
                        s.launchBaselineWindowID = nil
                        s.endedAt = nil
                        s.lastError = nil
                        s.lastSeenAt = now
                        // A worktree session: the guest chose the folder
                        // and the branch — the tab knows both.
                        if s.worktreeOf != nil || tab.isWorktree {
                            if let c = tab.cwd, !c.isEmpty { s.cwd = c }
                            if let b = tab.worktreeBranch, !b.isEmpty { s.worktreeBranch = b }
                            if let p = tab.parentBranch, !p.isEmpty { s.branchParent = p }
                            if let r = tab.rootRepo, !r.isEmpty { s.branchRoot = r }
                        }
                    } else if let since = s.launchingSince,
                              now.timeIntervalSince(since) > Self.launchTimeout {
                        s.launchingSince = nil
                        s.lastError = NSLocalizedString(
                            "The agent never showed up. The workspace may run an older in-VM agent — reboot it (Virtual Machines › ⋯ › Reboot) and try again.",
                            comment: "session launch")
                    }
                }
                if s != sessions[i] { sessions[i] = s; changed = true }
            }
            // 3. Agent tabs nobody registered (started from a terminal, a
            // kanban run, an automation): they're sessions too — unless the
            // tab is a session of ours that lost its binding (a roster
            // hiccup, a relaunch): that one gets its tab back, no twin.
            let bound = Set(sessions.filter { $0.profileID == entry.id }.compactMap { $0.windowIndex })
            let pending = sessions.filter {
                $0.profileID == entry.id && $0.windowIndex == nil
                    && $0.launchingSince != nil && $0.launchBaselineIndex != nil
            }
            for tab in tabs where !bound.contains(tab.index) && tab.containerID == nil {
                // A tab a waiting launch may still claim — named for it, or
                // not named yet — is that launch's, not a stranger to adopt.
                if pending.contains(where: { Self.mayBeLaunchTab(tab, of: $0) }) { continue }
                guard let kind = AgentLabel.agentKind(forLabel: tab.label)
                        ?? AgentLabel.agentKind(forLabel: tab.shownLabel),
                      let tool = Profile.Tool(rawValue: kind) else { continue }
                let cwd = tab.cwd ?? "~"
                // The agent's own name for it, minus its glyphs ("π > tmp"
                // is not a title) — else the plain "<Agent> in <folder>".
                // A board task's (or automation's) tab carries the name WE
                // gave it — the task's title: the session is called that from
                // the start, and keeps it (not "<Agent> in <slug>" first,
                // then whatever the agent's terminal title says — an
                // internal prompt, after a send-back).
                let named = Self.boardTabTitle(tab)
                let title = named
                    ?? Self.agentTitle(from: tab)
                        .flatMap { SessionHome.cleanAgentTitle($0, agent: kind, cwd: cwd) }
                    ?? AgentSession.defaultTitle(tool: tool, cwd: cwd)
                let guestCwd = SessionHome.guestPath(cwd)
                if let i = sessions.firstIndex(where: { cand in
                    // Archived and deleted sessions want no tab: one carrying
                    // their old name now is a newcomer (a task's resumed tab
                    // reuses the task title) — binding it to them had it
                    // ended as "archived … is back" seconds after it opened.
                    guard cand.profileID == entry.id, cand.windowIndex == nil,
                          cand.launchingSince == nil, cand.tool == tool,
                          !cand.isArchived, !cand.isDeleted,
                          // It gave this tab up to a new agent run.
                          cand.releasedWindowIndex != tab.index else { return false }
                    // The tab still carries the name we opened it under…
                    if let d = tab.display, !d.isEmpty, d == cand.launchDisplay { return true }
                    // …or it reads exactly like the session, in the same folder.
                    return cand.title == title && SessionHome.guestPath(cand.cwd) == guestCwd
                }) {
                    sessions[i].windowIndex = tab.index
                    sessions[i].bootID = nil
                    sessions[i].endedAt = nil
                    sessions[i].lastError = nil
                    sessions[i].lastSeenAt = now
                    changed = true
                    continue
                }
                let old = succeededAt.removeValue(forKey: entryKey(entry.id, tab.index))
                // A new run in a tab another session let go of: the tab's
                // label may still carry that session's name — never this
                // one's (a relaunch read as a new session was titled after
                // the old one's first message).
                let predecessor = old.flatMap { o in sessions.first { $0.id == o } }
                var s = AgentSession(profileID: entry.id, tool: tool,
                                     title: named == nil && predecessor?.title == title
                                         ? AgentSession.defaultTitle(tool: tool, cwd: cwd) : title,
                                     cwd: cwd, windowIndex: tab.index)
                if named != nil { s.userTitled = true; s.launchDisplay = tab.display }
                s.lastSeenAt = now
                sessions.append(s)
                changed = true
                if let old {
                    successorOf[s.id] = old
                    onSucceeded?(old, s.id)
                }
            }
        }
        if dedupeTwins(now: now) { changed = true }
        if purgeDeleted() { changed = true }
        if changed {
            sessions.sort { activity($0) > activity($1) }
            save()
        }
    }

    /// The tab a launch opened, among the unowned tabs past its baseline:
    /// the one carrying its launch name (the guest sets @display on the
    /// window it opens), in the session's folder first when two share the
    /// name. A tab named for anything else is another launch's — two
    /// launches racing on one machine (a new session while a notice resumes
    /// a sleeping peer) used to swap tabs through a "first agent tab past
    /// the baseline" fallback, and each session showed, and was typed
    /// into, the other's agent. A tab not named yet (the roster caught it
    /// between new-window and set-option) is ours only when no other
    /// launch is waiting on the machine.
    static func launchTab(for s: AgentSession, in candidates: [TabsModel.Tab],
                          soleLaunch: Bool) -> TabsModel.Tab? {
        let name = s.launchDisplay ?? s.title
        let named = candidates.filter { $0.display == name }
        let mine = SessionHome.guestPath(s.cwd)
        if let tab = named.first(where: { $0.cwd.map(SessionHome.guestPath) == mine }) ?? named.first {
            return tab
        }
        guard soleLaunch else { return nil }
        let unnamed = candidates.filter { ($0.display ?? "").isEmpty }
        return unnamed.first { AgentLabel.agentKind(forLabel: $0.shownLabel) == s.tool.rawValue }
            ?? unnamed.first
    }

    /// Whether `tab` was opened after `launch` took its baseline: by tmux
    /// window id when both sides have one (never reused), else by index (a
    /// guest too old to report ids). No baseline yet → no tab is.
    static func isPastBaseline(_ tab: TabsModel.Tab, of launch: AgentSession) -> Bool {
        guard let baseline = launch.launchBaselineIndex else { return false }
        if let idBaseline = launch.launchBaselineWindowID,
           let id = PaneTypeGuard.windowNumber(tab.windowID) {
            return id > idBaseline
        }
        return tab.index > baseline
    }

    /// Whether `tab` may yet turn out to be `launch`'s: past its baseline,
    /// and named for it or not named at all.
    static func mayBeLaunchTab(_ tab: TabsModel.Tab, of launch: AgentSession) -> Bool {
        guard isPastBaseline(tab, of: launch) else { return false }
        let d = tab.display ?? ""
        return d.isEmpty || d == (launch.launchDisplay ?? launch.title)
    }

    /// Two sessions on one tmux window: one is a twin. Which one, and what
    /// becomes of it — see `twins(in:)`. True when anything changed.
    @discardableResult
    private func dedupeTwins(now: Date = Date()) -> Bool {
        let (drop, unbind) = Self.twins(in: sessions)
        guard !drop.isEmpty || !unbind.isEmpty else { return false }
        for i in sessions.indices where unbind.contains(sessions[i].id) {
            sessions[i].windowIndex = nil
            sessions[i].endedAt = now
            sessions[i].agentAlive = nil
            sessions[i].launchingSince = nil
        }
        sessions.removeAll { drop.contains($0.id) }
        for id in drop { onRemove?(id) }
        return true
    }

    /// Sessions bound to the same window of the same workspace can't both be
    /// right. The one to keep is the one that carries the most of the user
    /// (a launch of ours, an opening message, a name they gave it), else the
    /// oldest. Of the rest, plain adoptees are dropped — they hold nothing
    /// a tab doesn't (a bad roster once minted six of them for one window);
    /// anything richer is unbound instead, so it shows as Ended and can be
    /// resumed or forgotten by hand.
    static func twins(in list: [AgentSession]) -> (drop: Set<UUID>, unbind: Set<UUID>) {
        var byWindow: [String: [AgentSession]] = [:]
        for s in list {
            guard let w = s.windowIndex else { continue }
            byWindow["\(s.profileID.uuidString)#\(w)", default: []].append(s)
        }
        var drop = Set<UUID>(), unbind = Set<UUID>()
        for group in byWindow.values where group.count > 1 {
            let ranked = group.sorted { a, b in
                let ra = a.isPlainAdoptee ? 0 : 1, rb = b.isPlainAdoptee ? 0 : 1
                if ra != rb { return ra > rb }
                return a.createdAt < b.createdAt
            }
            for s in ranked.dropFirst() {
                if s.isPlainAdoptee { drop.insert(s.id) } else { unbind.insert(s.id) }
            }
        }
        return (drop, unbind)
    }

    /// The name the board gave a task tab (`@display` on a wt/ tab), when
    /// it is one — merge / PR helper tabs ("Merge → main") aside.
    static func boardTabTitle(_ tab: TabsModel.Tab) -> String? {
        guard tab.worktreeBranch?.hasPrefix("wt/") == true,
              let d = tab.display?.trimmingCharacters(in: .whitespaces), !d.isEmpty,
              !d.hasPrefix("Merge → "), !d.hasPrefix("PR → ") else { return nil }
        return d
    }

    /// The name an agent gave its session, as the guest folds it into the
    /// roster label ("<title> (claude)"); nil when the label is just the
    /// program name. (`display` is what WE named the tab — never a source.)
    static func agentTitle(from tab: TabsModel.Tab) -> String? {
        let label = tab.label.trimmingCharacters(in: .whitespaces)
        guard label.hasSuffix(")"), let open = label.lastIndex(of: "(") else { return nil }
        let title = label[..<open].trimmingCharacters(in: .whitespaces)
        return title.isEmpty ? nil : title
    }

    /// The chat's error card came up (`kind`) or went away (nil): a new
    /// answer from the model, a message from the user, a resume.
    func setProviderError(_ id: UUID, _ kind: String?) {
        guard let i = sessions.firstIndex(where: { $0.id == id }),
              sessions[i].providerError != kind else { return }
        sessions[i].providerError = kind
        save()
    }

    /// The beautified view's verdict on whether the tab shows a sign-in
    /// screen. Persisted only on change, like liveness.
    func setNeedsSignIn(_ id: UUID, _ needs: Bool) {
        guard let i = sessions.firstIndex(where: { $0.id == id }),
              (sessions[i].needsSignIn == true) != needs else { return }
        sessions[i].needsSignIn = needs ? true : nil
        save()
    }

    /// What a turn's end said about the tab's `/ship` watch: `ref` running
    /// (`#41`, a branch, `""`), or none. Saved on a change, and when a
    /// running one's last word gets old (the stale check goes by it).
    func setShipWatch(_ id: UUID, _ ref: String?, now: Date = Date()) {
        guard let i = sessions.firstIndex(where: { $0.id == id }) else { return }
        let was = sessions[i].shipWatch
        let seen = sessions[i].shipWatchSeen
        sessions[i].shipWatch = ref
        sessions[i].shipWatchSeen = ref == nil ? nil : now
        let refreshed = ref != nil && (seen.map { now.timeIntervalSince($0) > 600 } ?? true)
        if was != ref || refreshed { save() }
    }

    /// The machine stopped: none of its tabs watch anything any more.
    func clearShipWatches(profileID: UUID) {
        var changed = false
        for i in sessions.indices where sessions[i].profileID == profileID && sessions[i].shipWatch != nil {
            sessions[i].shipWatch = nil
            sessions[i].shipWatchSeen = nil
            changed = true
        }
        if changed { save() }
    }

    /// Watches running now: reported within `ClaudeShip.staleAfter`, in a
    /// live tab.
    func liveShipWatches(now: Date = Date()) -> Int {
        sessions.filter { s in
            guard s.shipWatch != nil, s.windowIndex != nil, !s.isArchived,
                  let seen = s.shipWatchSeen else { return false }
            return now.timeIntervalSince(seen) < ClaudeShip.staleAfter
        }.count
    }

    /// The beautified view's verdict on whether the agent's screen shows a
    /// dialog waiting on the user. Persisted only on change.
    /// True when it changed.
    @discardableResult
    func setAwaitingAnswer(_ id: UUID, _ waiting: Bool) -> Bool {
        guard let i = sessions.firstIndex(where: { $0.id == id }),
              (sessions[i].awaitingAnswer == true) != waiting else { return false }
        sessions[i].awaitingAnswer = waiting ? true : nil
        save()
        return true
    }

    /// The agent named its session (its terminal title, read by the
    /// liveness probe): take it unless the user named the session by hand.
    func setAgentTitle(_ id: UUID, _ title: String) {
        guard let i = sessions.firstIndex(where: { $0.id == id }),
              sessions[i].userTitled != true, sessions[i].title != title else { return }
        sessions[i].title = title
        save()
    }

    private func activity(_ s: AgentSession) -> Date {
        s.lastSeenAt ?? s.endedAt ?? s.createdAt
    }

    // MARK: Persistence

    private struct ReadPayload: Decodable {
        var sessions: StoreFile.Each<AgentSession>
        var hostLaunchedTabs: [String: [String: String]]? = nil
    }
    private struct FilePayload: Encodable {
        var sessions: [AgentSession]
        /// Sealed host tabs only ("<boot>|<window id>"): an unsealed one has
        /// nothing to check a restored roster against.
        var hostLaunchedTabs: [String: [String: String]]? = nil
    }

    private func load() {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        guard let payload = StoreFile.read(ReadPayload.self, from: fileURL, decoder: d,
                                           lost: \.sessions.lost) else { return }
        for (pid, held) in payload.hostLaunchedTabs ?? [:] {
            guard let id = UUID(uuidString: pid) else { continue }
            let tabs = Dictionary(uniqueKeysWithValues: held.compactMap { w, v in Int(w).map { ($0, Optional(v)) } })
            if !tabs.isEmpty { hostLaunchedTabs[id] = tabs }
        }
        // A launch can't survive a restart; whatever it made is adopted. A
        // liveness verdict is only as fresh as the last probe.
        sessions = payload.sessions.items.map { s in
            var s = s
            if s.launchingSince != nil { s.launchingSince = nil; s.launchBaselineIndex = nil; s.launchBaselineWindowID = nil }
            s.agentAlive = nil
            s.transcriptWorking = nil
            s.awaitingAnswer = nil
            // A title an earlier build took from the terminal with its
            // glyphs still on ("π ⁘ folder"): clean it, or fall back.
            if s.userTitled != true, s.title.hasPrefix("π") || s.title.hasPrefix("✳") {
                s.title = SessionHome.cleanAgentTitle(s.title, agent: s.tool.rawValue, cwd: s.cwd)
                    ?? s.openingMessage.flatMap { $0.isEmpty ? nil : AgentSession.title(fromMessage: $0) }
                    ?? AgentSession.defaultTitle(tool: s.tool, cwd: s.cwd)
            } else if s.userTitled != true, !s.title.hasSuffix("…") {
                // An agent suffix ("… - grok") or a folder cut short
                // ("run-this-exact-shell-...") an earlier build kept. A
                // title ending in "…" is our own first-request cut: kept.
                let tidy = AgentSession.title(fromAgent: s.title, of: s)
                    ?? s.openingMessage.flatMap { $0.isEmpty ? nil : AgentSession.title(fromMessage: $0) }
                if let tidy, tidy != s.title, s.title.hasSuffix("...") || tidy.count < s.title.count {
                    s.title = tidy
                }
            }
            return s
        }
        for s in sessions where s.windowID == nil {
            if let w = s.windowIndex { inheritedIndex[s.id] = w }
        }
        // Twins an earlier build left behind go now, before anything shows;
        // so does anything deleted whose tab is gone.
        let tidied = dedupeTwins()
        if purgeDeleted() || tidied { save() }
    }

    /// Is an agent running in the session's tab? The tty probe when we have
    /// one, else the roster label.
    @MainActor
    static func agentRunning(_ s: AgentSession, in tab: TabsModel.Tab) -> Bool {
        s.agentAlive ?? (AgentLabel.agentKind(forLabel: tab.label) != nil)
    }

    private func save() {
        guard !isMirror else { return }
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        let tabs = Dictionary(uniqueKeysWithValues: hostLaunchedTabs.map { pid, held in
            (pid.uuidString, Dictionary(uniqueKeysWithValues: held.compactMap { w, v in v.map { (String(w), $0) } }))
        }.filter { !$0.1.isEmpty })
        guard let data = try? e.encode(FilePayload(sessions: sessions, hostLaunchedTabs: tabs.isEmpty ? nil : tabs))
        else { return }
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
        var url = fileURL
        var rv = URLResourceValues()
        rv.isExcludedFromBackup = true
        try? url.setResourceValues(rv)
    }
}

// MARK: - Grouping

/// Where a session sits in the sidebar, in display order: by what it needs
/// from the user, never by which machine it runs on.
enum SessionBucket: Int, CaseIterable, Identifiable {
    case needsYou, working, idle, asleep, ended
    var id: Int { rawValue }

    var title: String {
        switch self {
        case .needsYou: return NSLocalizedString("Needs you", comment: "session bucket")
        case .working:  return NSLocalizedString("Working", comment: "session bucket")
        case .idle:     return NSLocalizedString("Ready", comment: "session bucket")
        // Both pick up again with a message — one word for both, everywhere
        // (sidebar, room cells, the stage): a machine asleep or an agent that
        // stopped, the user's next message carries on.
        case .asleep, .ended: return NSLocalizedString("Paused", comment: "session bucket")
        }
    }

    var badged: Bool { self == .needsYou }
}

enum SessionHome {
    /// `list` as the sidebar nests it: each session followed by the ones it
    /// started (delegates, branch sessions), depth-first, with its depth.
    static func nested(_ list: [AgentSession]) -> [(session: AgentSession, depth: Int)] {
        let ids = Set(list.map(\.id))
        var out: [(session: AgentSession, depth: Int)] = []
        var seen: Set<UUID> = []
        var started: [UUID: [AgentSession]] = [:]
        for s in list { if let o = AgentSession.origin(of: s) { started[o, default: []].append(s) } }
        func walk(_ s: AgentSession, _ depth: Int) {
            guard seen.insert(s.id).inserted else { return }
            out.append((s, depth))
            for c in started[s.id] ?? [] { walk(c, depth + 1) }
        }
        for s in list where AgentSession.origin(of: s).map({ !ids.contains($0) }) ?? true { walk(s, 0) }
        for s in list where !seen.contains(s.id) { walk(s, 0) }   // a cycle, somehow
        return out
    }

    /// Absolute guest path for a session cwd ("~" conventions), for
    /// comparing a session against a tab's reported cwd. Platform-neutral
    /// twin of the macOS automation engine's helper.
    nonisolated static func guestPath(_ path: String) -> String {
        let home = "/home/ubuntu"
        let trimmed = path.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty || trimmed == "~" { return home }
        if trimmed.hasPrefix("~/") { return home + String(trimmed.dropFirst(1)) }
        if trimmed.hasPrefix("/") { return trimmed }
        return home + "/" + trimmed
    }

    /// The session works in a folder of its own (not the bare home) — what
    /// a git worktree can branch off.
    nonisolated static func hasFolder(_ s: AgentSession) -> Bool {
        guestPath(s.cwd) != guestPath("~")
    }

    // MARK: Branch sessions

    /// A session on a branch of its own (a git worktree).
    nonisolated static func isBranch(_ s: AgentSession) -> Bool {
        !(s.worktreeBranch ?? "").isEmpty
    }

    /// Archiving or deleting it asks what becomes of the branch: it's a
    /// branch session, and its work hasn't been merged.
    nonisolated static func branchNeedsWord(_ s: AgentSession) -> Bool {
        isBranch(s) && s.branchMerge?.phase != .merged
    }

    /// "3 commits · 5 uncommitted files · 2 behind", "no changes yet"; nil
    /// before the machine was first asked.
    nonisolated static func branchSummary(_ s: AgentSession) -> String? {
        guard let i = s.branchInfo else { return nil }
        if i.isEmpty { return NSLocalizedString("no changes yet", comment: "branch status") }
        var parts: [String] = []
        if i.ahead > 0 {
            parts.append(i.ahead == 1 ? NSLocalizedString("1 commit", comment: "branch status")
                         : String(format: NSLocalizedString("%d commits", comment: "branch status"), i.ahead))
        }
        if i.changed > 0 {
            parts.append(i.changed == 1 ? NSLocalizedString("1 uncommitted file", comment: "branch status")
                         : String(format: NSLocalizedString("%d uncommitted files", comment: "branch status"), i.changed))
        }
        if i.behind > 0 {
            parts.append(String(format: NSLocalizedString("%d behind", comment: "branch status"), i.behind))
        }
        return parts.joined(separator: " · ")
    }

    /// The session header's height: its strip, plus the merge-request
    /// banner while an agent's request waits for an answer.
    nonisolated static func headerHeight(_ s: AgentSession?, base: CGFloat) -> CGFloat {
        base + (s?.branchMerge?.phase == .requested ? 51 : 0)
    }

    /// Where a merge stands, in words — nil when none is under way or done.
    nonisolated static func mergeLine(_ s: AgentSession) -> String? {
        guard let m = s.branchMerge else { return nil }
        switch m.phase {
        case .requested: return String(format: NSLocalizedString("Asks to merge into %@", comment: "branch status"), m.target)
        case .merging:   return String(format: NSLocalizedString("Merging into %@…", comment: "branch status"), m.target)
        case .conflicts: return String(format: NSLocalizedString("Merging into %@ — the agent is finishing it", comment: "branch status"), m.target)
        case .merged:    return String(format: NSLocalizedString("Merged into %@", comment: "branch status"), m.target)
        case .failed:    return NSLocalizedString("Merge stalled", comment: "branch status")
        }
    }

    /// The session's machine was deleted, or its folder is gone from the
    /// machine: it can be read and forgotten, nothing else.
    @MainActor
    static func isGone(_ s: AgentSession, in model: SessionListModel) -> Bool {
        goneReason(s, in: model) != nil
    }

    /// Why a session is gone, for the status line — nil when it isn't.
    @MainActor
    static func goneReason(_ s: AgentSession, in model: SessionListModel) -> String? {
        // No machines known at all (a mirror before its first snapshot) is
        // not the same as this machine being gone.
        if !model.profileRows.isEmpty, !model.profileRows.contains(where: { $0.id == s.profileID }) {
            return NSLocalizedString("Machine removed", comment: "session status")
        }
        if s.folderMissing == true {
            // A merged branch's checkout was removed on purpose: say what happened.
            if let m = s.branchMerge, m.phase == .merged { return mergeLine(s) }
            return NSLocalizedString("Folder removed", comment: "session status")
        }
        return nil
    }

    /// Every session in sidebar order: what needs you, then working, ready,
    /// asleep, ended — and the gone ones last. Archived ones live in their
    /// own fold (`archived(_:in:)`).
    @MainActor
    static func orderedAll(_ sessions: [AgentSession], in model: SessionListModel) -> [AgentSession] {
        let sessions = sessions.filter { !$0.isArchived && !$0.isDeleted && !$0.isSwitchboard }
        let groups = grouped(sessions.filter { !isGone($0, in: model) }, in: model)
        let gone = sessions.filter { isGone($0, in: model) }
            .sorted { lastActivity($0) > lastActivity($1) }
        return SessionBucket.allCases.flatMap { groups[$0] ?? [] } + gone
    }

    /// The sessions in the order the sidebar shows them — each room's
    /// members first, then the loose ones by state with delegates under
    /// their delegator (finished ones, folded away, left out): what ⌘1–9
    /// number and ⌥⌘↑/↓ walk.
    @MainActor
    static func sidebarOrder(_ sessions: [AgentSession], rooms: [AgentRoom], in model: SessionListModel) -> [AgentSession] {
        let list = orderedAll(sessions, in: model)
        let live = rooms.filter { !$0.isArchived }
        let roomIDs = Set(live.map(\.id))
        var out: [AgentSession] = []
        for r in live { out += SessionHome.nested(list.filter { $0.roomID == r.id }).map(\.session) }
        let loose = list.filter { $0.roomID.map { !roomIDs.contains($0) } ?? true }
        for b in SessionBucket.allCases where b != .ended {
            out += SessionHome.nested(loose.filter { bucket(for: $0, in: model) == b }).map(\.session)
        }
        return out
    }

    /// The put-away sessions, most recently archived first.
    static func archived(_ sessions: [AgentSession]) -> [AgentSession] {
        sessions.filter { $0.isArchived && !$0.isDeleted && !$0.isSwitchboard }
            .sorted { ($0.archivedAt ?? .distantPast) > ($1.archivedAt ?? .distantPast) }
    }

    /// An agent is running in the session's tab right now — what makes
    /// ending or deleting it worth a second look.
    @MainActor
    static func isAgentLive(_ s: AgentSession, in model: SessionListModel) -> Bool {
        guard let tab = liveTab(for: s, in: model) else { return false }
        return agentRunning(s, in: tab)
    }

    /// The workspace is attached AND its tab roster is the guest's own (not
    /// a boot placeholder or the pills painted from a suspend snapshot).
    @MainActor
    static func rosterLive(for profileID: UUID, in model: SessionListModel) -> Bool {
        model.sessionEntry(profileID)?.model.rosterLive ?? false
    }

    /// The session's live tab, when its workspace is attached, its roster
    /// is real, and the tab is still there.
    @MainActor
    static func liveTab(for s: AgentSession, in model: SessionListModel) -> TabsModel.Tab? {
        guard let w = s.windowIndex,
              let entry = model.sessionEntry(s.profileID),
              entry.model.rosterLive else { return nil }
        return entry.model.tabs.first { $0.index == w }
    }

    /// Position of the live tab in its pane's roster (what selectTab wants).
    @MainActor
    static func liveTabPosition(for s: AgentSession, in model: SessionListModel) -> Int? {
        guard let w = s.windowIndex,
              let entry = model.entries.first(where: { $0.id == s.profileID }),
              entry.model.rosterLive else { return nil }
        return entry.model.tabs.firstIndex { $0.index == w }
    }

    /// The tab is there but the agent process is gone (a bare shell): the
    /// conversation can be resumed in place.
    @MainActor
    static func agentExited(_ s: AgentSession, in model: SessionListModel) -> Bool {
        guard let tab = liveTab(for: s, in: model), !agentRunning(s, in: tab) else { return false }
        // Only a probe's verdict ends a session. Before the first probe (the
        // app just launched) the tab's label alone proves nothing — agents
        // under an interpreter read as "bash" — so an idle agent must not
        // flash "Ended" until the probe has had its say.
        guard s.agentAlive == false else { return false }
        // A bare shell where the agent HAS run since the last (re)start: it
        // exited. One where it hasn't run yet is still installing/starting —
        // give it five minutes from the (re)start.
        let started = max(s.createdAt, s.resumedAt ?? .distantPast)
        if let seen = s.agentSeenAt, seen >= started { return true }
        return Date().timeIntervalSince(started) > 300
    }

    /// Is an agent running in the session's tab? The tty probe result when
    /// there is one (authoritative — omp runs under bun and tmux reports the
    /// pane's foreground command as "bash"), else the raw roster label —
    /// never the pretty display name a session tab carries.
    @MainActor
    static func agentRunning(_ s: AgentSession, in tab: TabsModel.Tab) -> Bool {
        AgentSessionStore.agentRunning(s, in: tab)
    }

    /// A (re)launched agent the liveness probe hasn't judged yet — within a
    /// minute of the resume. "Starting…", whatever the tab's label says.
    static func isStartingUp(_ s: AgentSession, now: Date = Date()) -> Bool {
        guard s.agentAlive == nil, let resumed = s.resumedAt else { return false }
        return now.timeIntervalSince(resumed) < startingGrace
    }
    static let startingGrace: TimeInterval = 60

    @MainActor
    static func workspaceState(of s: AgentSession, in model: SessionListModel) -> SessionListModel.RunState {
        model.profileRows.first { $0.id == s.profileID }?.state ?? .off
    }

    /// Memory saver put the session to rest, and it isn't back yet (its
    /// machine off, or booting for the next message): the machine's coming
    /// and going is kept out of sight — no Paused, no Resume, no "Waking up".
    static func isQuiet(_ s: AgentSession) -> Bool {
        s.restingIdle == true && !s.hasEnded && !s.isArchived
    }

    /// Memory saver shut the session's workspace down while it sat idle,
    /// and it is still off: ready for a message (which boots it).
    @MainActor
    static func isResting(_ s: AgentSession, in model: SessionListModel) -> Bool {
        isQuiet(s) && workspaceState(of: s, in: model) == .off
    }

    /// What was just sent to a quiet session, shown at the end of its
    /// conversation until the live chat takes over (in memory only).
    @MainActor static var quietEcho: [UUID: String] = [:]

    /// The state the session SHOWS — its group, its dot, its status line.
    /// `bucket(for:)` except a resting one (`isResting`), which shows Ready:
    /// the next message picks it up as from any idle session. What to do
    /// with a message (type it, or resume) still goes by `bucket(for:)`.
    @MainActor
    static func shownBucket(for s: AgentSession, in model: SessionListModel) -> SessionBucket {
        let b = bucket(for: s, in: model)
        return b == .asleep && isResting(s, in: model) ? .idle : b
    }

    @MainActor
    static func bucket(for s: AgentSession, in model: SessionListModel) -> SessionBucket {
        // Manual / App Store screenshots: a fixture session's state, here
        // and in a remote client's mirror.
        if let raw = s.demoBucket, let demo = SessionBucket(rawValue: raw) { return demo }
        if isGone(s, in: model) { return .ended }
        #if os(macOS)
        if let demo = DemoMode.bucket(for: s.id) { return demo }   // manual screenshots
        #endif
        if s.isLaunching { return .working }
        if s.needsSignIn == true, !s.hasEnded, liveTab(for: s, in: model) != nil { return .needsYou }
        // An agent that died at launch (the error says why) needs the user —
        // the same "Couldn't start" the card and the stage show, not "Paused".
        if s.hasEnded { return !(s.lastError ?? "").isEmpty && !s.isArchived ? .needsYou : .ended }
        let ws = workspaceState(of: s, in: model)
        guard ws == .running || ws == .booting else { return .asleep }
        #if os(macOS) || BROMURE_LINUX
        // Its guest has gone silent: nothing it last said about this agent can
        // still be trusted, "working" least of all.
        guard !GuestLivenessStore.shared.isUnresponsive(s.profileID) else { return .asleep }
        #endif
        // Up, but tmux hasn't reported yet (a boot, a resume): still asleep
        // as far as the session can tell — not "Ended" for a few seconds.
        guard rosterLive(for: s.profileID, in: model) else { return .asleep }
        // The agent died starting (see `watchEarlyExit`): the user has to
        // look, not wait on a "working" that will never come.
        let failedStart = !(s.lastError ?? "").isEmpty
        guard let tab = liveTab(for: s, in: model) else {
            // Running workspace, tab not in the roster.
            return failedStart ? .needsYou : .ended
        }
        if !agentRunning(s, in: tab) {
            // A shell: the agent exited (resume) — or hasn't started yet.
            if failedStart { return .needsYou }
            return agentExited(s, in: model) ? .ended : .working
        }
        // Just relaunched, no probe verdict yet: still starting. The tab's
        // label flickers between the shell and the agent while it loads,
        // and reading Ready/Working off it flapped (Ready → Working → Ready).
        if isStartingUp(s) { return .working }
        // An error card is up: the user has to look — the agent may be
        // retrying (its hooks say "working") but nothing gets answered.
        if s.providerError != nil { return .needsYou }
        // Just answered: working on it, not still needing the user while the
        // keys go in and the agent's hooks catch up (seconds, and the
        // inbox, the dot and the Switchboard all said "Needs you").
        let answered = AnswerHolds.shared.holds(s.id, waitingSince: tab.needsInputSince)
        switch tab.agentStatus {
        case .needsInput: return answered ? .working : .needsYou
        // A dialog on its screen while its hooks still say working: a tool
        // blocked on the user (omp's `ask` runs inside its turn).
        case .working:    return s.awaitingAnswer == true && !answered ? .needsYou : .working
        // Its hooks say done, its transcript says a turn is running (Kimi).
        case .done:
            if s.transcriptWorking == true { return .working }
            // A dialog on its screen waits for the user's answer.
            guard s.awaitingAnswer == true else { return .idle }
            return answered ? .working : .needsYou
        }
    }

    /// The card's unread mark: a reply not yet read, while the agent isn't
    /// working on the next one (a new turn hides it; it comes back when
    /// that turn's reply does). Archived and ended sessions don't nag.
    @MainActor
    static func showsUnread(_ s: AgentSession, in model: SessionListModel) -> Bool {
        guard s.isUnread, !s.isArchived else { return false }
        switch bucket(for: s, in: model) {
        case .idle, .needsYou, .asleep: return true
        case .working, .ended: return false
        }
    }

    @MainActor
    static func dot(for s: AgentSession, in model: SessionListModel) -> AgentStatus? {
        switch bucket(for: s, in: model) {
        case .needsYou: return .needsInput
        case .working:  return .working
        case .idle:     return .done
        case .asleep, .ended: return nil
        }
    }

    /// The session's title — plus, when another of `among` has the very
    /// same one, what tells them apart: its @nickname, else its folder, else
    /// its machine ("Delegation MCP tool request · dtest-peer").
    @MainActor
    static func distinctTitle(_ s: AgentSession, among: [AgentSession], in model: SessionListModel) -> String {
        let twins = among.filter { $0.id != s.id && $0.title == s.title && !$0.isDeleted }
        guard !twins.isEmpty else { return s.title }
        if let nick = s.nickname, !nick.isEmpty { return s.title + " · @" + nick }
        let folder = (s.cwd as NSString).lastPathComponent
        if !folder.isEmpty, folder != "~", folder != "ubuntu", !folderEchoesTitle(folder, s.title) {
            return s.title + " · " + folder
        }
        // The machine, when that's what differs; else when it started.
        if let ws = model.profileRows.first(where: { $0.id == s.profileID })?.name,
           !twins.allSatisfy({ $0.profileID == s.profileID }) {
            return s.title + " · " + ws
        }
        return s.title + " · " + s.createdAt.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }

    /// A folder made from the title ("hello-260920-1412" for "Hello") says
    /// nothing the title doesn't.
    static func folderEchoesTitle(_ folder: String, _ title: String) -> Bool {
        func squash(_ s: String) -> String { s.lowercased().filter { $0.isLetter } }
        let f = squash(folder), t = squash(title)
        guard !f.isEmpty, !t.isEmpty else { return false }
        return f.hasPrefix(String(t.prefix(12))) || t.hasPrefix(f)
    }

    /// The `/ship` watch the session's tab runs, when one was reported
    /// lately (`""`: its target couldn't be read); nil when none.
    static func shipWatching(_ s: AgentSession, now: Date = Date()) -> String? {
        guard let ref = s.shipWatch, s.windowIndex != nil, let seen = s.shipWatchSeen,
              now.timeIntervalSince(seen) < ClaudeShip.staleAfter else { return nil }
        return ref
    }

    /// One line under the title.
    @MainActor
    static func statusLine(for s: AgentSession, in model: SessionListModel, now: Date = Date()) -> String {
        // Memory saver's wake: the message is being worked on, as far as
        // anyone needs to know.
        if s.isLaunching, isQuiet(s) {
            return NSLocalizedString("Working…", comment: "session status")
        }
        if s.isLaunching {
            switch workspaceState(of: s, in: model) {
            case .off, .suspended: return NSLocalizedString("Waking up…", comment: "session status")
            case .booting:         return NSLocalizedString("Almost there…", comment: "session status")
            case .running:         return NSLocalizedString("Starting…", comment: "session status")
            }
        }
        if let why = goneReason(s, in: model) { return why }
        if let e = s.lastError, !e.isEmpty { return NSLocalizedString("Couldn't start", comment: "session status") }
        // Short, so it fits beside the machine's name in a narrow sidebar.
        switch shownBucket(for: s, in: model) {
        case .needsYou:
            if s.needsSignIn == true { return NSLocalizedString("Sign in needed", comment: "session status") }
            if s.providerError == nil, s.awaitingAnswer == true {
                return NSLocalizedString("Asking you something", comment: "session status: the agent shows a dialog (a picker, a question) waiting on the user")
            }
            switch s.providerError {
            case "generic"?: return NSLocalizedString("Provider unreachable", comment: "session status")
            case "blocked"?: return NSLocalizedString("Blocked by Bromure", comment: "session status: Bromure's proxy blocked the agent's request")
            case "quota"?:   return NSLocalizedString("Usage limit reached", comment: "session status")
            case "auth"?:    return NSLocalizedString("Sign in needed", comment: "session status")
            default:         return NSLocalizedString("Needs you", comment: "session status")
            }
        case .working:
            if let tab = liveTab(for: s, in: model), !agentRunning(s, in: tab) || isStartingUp(s) {
                return NSLocalizedString("Starting…", comment: "session status")
            }
            return NSLocalizedString("Working…", comment: "session status")
        case .idle:
            // Between a /ship watch's wake-ups: ready for a message, and
            // tending a pull request.
            if let ref = shipWatching(s, now: now) {
                return ref.isEmpty
                    ? NSLocalizedString("Watching", comment: "session status: Claude Code's /ship is watching a pull request")
                    : String(format: NSLocalizedString("Watching %@", comment: "session status: Claude Code's /ship is watching a pull request, e.g. “Watching PR #41”"),
                             ClaudeShip.label(ref))
            }
            return NSLocalizedString("Ready", comment: "session status")
        case .asleep:
            // A workspace on its way up (booting, or attached with tmux not
            // yet heard from) is waking, not asleep.
            let ws = workspaceState(of: s, in: model)
            let attached = model.sessionEntry(s.profileID) != nil
            if ws == .booting || (ws == .running && attached) {
                return NSLocalizedString("Waking up…", comment: "session status")
            }
            return NSLocalizedString("Paused", comment: "session status")
        case .ended:
            // Resumable (a gone one said why above): paused, like a machine
            // asleep — "Finished" read as "can't go on".
            return s.isArchived
                ? NSLocalizedString("Archived", comment: "session status")
                : NSLocalizedString("Paused", comment: "session status")
        }
    }

    static func elapsed(since date: Date?, now: Date = Date()) -> String? {
        guard let date else { return nil }
        let s = max(0, wholeSeconds(now.timeIntervalSince(date)))
        if s < 60 { return NSLocalizedString("just now", comment: "elapsed") }
        if s < 3600 { return String(format: NSLocalizedString("%d min", comment: "elapsed"), s / 60) }
        if s < 86400 { return String(format: NSLocalizedString("%d h", comment: "elapsed"), s / 3600) }
        return String(format: NSLocalizedString("%d d", comment: "elapsed"), s / 86400)
    }

    /// An agent's terminal title as a session name, or nil when it isn't
    /// one: Claude Code writes "✳ Fixing the login flow", Oh My Pi "π > Build
    /// the site" (or "π ! …" when it needs you), and both fall back to the
    /// folder or their own name before they have anything to say.
    static func cleanAgentTitle(_ raw: String, agent: String, cwd: String?) -> String? {
        var t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        // Shell defaults: "ubuntu@host: ~/proj", a bare path.
        if t.contains("@") || t.hasPrefix("/") || t.hasPrefix("~") { return nil }
        // Oh My Pi's mark ("π > title", "π ! title", "π ⁘ title") — the pi
        // is a letter, so it goes first, by name.
        t = t.replacingOccurrences(of: #"^[πΠ]\s*"#, with: "", options: .regularExpression)
        // Then every glyph, spinner or status mark before the first letter
        // or digit ("✳ title", "◐ title", "> title", "⁘ title").
        guard let first = t.firstIndex(where: { $0.isLetter || $0.isNumber }) else { return nil }
        t = String(t[first...])
        t = t.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        // Status the agent shows in its title while it works ("Waiting for
        // response…", Grok's "Action Required - ⠼ - Running: Fetch: …"):
        // never a name. Its parts that are status or a spinner go; nothing
        // left = no title.
        guard let unstatused = stripStatusSegments(t) else { return nil }
        t = unstatused
        let lower = t.lowercased()
        guard !lower.isEmpty else { return nil }
        let agentNames: Set<String> = [agent, "claude code", "codex", "kimi code", "oh my pi", "omp", "hermes agent", "hermes", "muse code", "muse", "grok", "grok build", "bash", "shell", "tmux"]
        if agentNames.contains(lower) { return nil }
        // The agent's name tacked on ("… - grok", "codex · resume"): a
        // title of the conversation never carries the program's name.
        for name in agentNames {
            for sep in [" - ", " – ", " — ", " | ", " · "] {
                if lower.hasSuffix(sep + name) { t = String(t.dropLast(sep.count + name.count)) }
                if lower.hasPrefix(name + sep) { return nil }   // "claude · resume": a launch, not a title
            }
        }
        t = stripCutAgentSuffix(t, agent: agent)
        t = t.trimmingCharacters(in: .whitespaces)
        // Cut by the agent ("Countin…", "run-this-exact-shell-..."): end on
        // a whole word.
        var truncated = false
        for mark in ["…", "..."] where t.hasSuffix(mark) {
            t = String(t.dropLast(mark.count)).trimmingCharacters(in: .whitespaces)
            truncated = true
        }
        guard !t.isEmpty else { return nil }
        if let cwd, !cwd.isEmpty {
            let folder = (SessionHome.guestPath(cwd) as NSString).lastPathComponent.lowercased()
            // The folder's name, whole or cut short (Codex shows its first
            // 20 characters): a place, not a title.
            if t.lowercased() == folder || (truncated && folder.hasPrefix(t.lowercased())) { return nil }
        }
        if truncated { return wordCut(t, limit: t.count, cutPartialWord: true) }
        return t.count > 60 ? wordCut(t, limit: 60) : t
    }

    /// `title` without the agent's name tacked on and then cut short by
    /// whoever truncated the title ("… MANGO - gro", "… - gr", "… -"): the
    /// last part after a separator that is the start of the agent's own
    /// name (2+ letters) or of another agent's (3+).
    static func stripCutAgentSuffix(_ title: String, agent: String) -> String {
        var t = title.trimmingCharacters(in: .whitespaces)
        for sep in [" -", " –", " —", " |", " ·"] where t.hasSuffix(sep) {
            return String(t.dropLast(sep.count)).trimmingCharacters(in: .whitespaces)
        }
        let own = agent.lowercased()
        let others = ["claude code", "claude", "codex", "kimi code", "kimi", "oh my pi", "omp", "hermes agent", "hermes", "muse code", "muse", "grok build", "grok"]
        for sep in [" - ", " – ", " — ", " | ", " · "] {
            guard let r = t.range(of: sep, options: .backwards) else { continue }
            let tail = t[r.upperBound...].trimmingCharacters(in: .whitespaces).lowercased()
            guard !tail.isEmpty, !t[..<r.lowerBound].trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            let cutOwn = tail.count >= 2 && own.count > tail.count && own.hasPrefix(tail)
            let cutOther = tail.count >= 3 && others.contains { $0.count > tail.count && $0.hasPrefix(tail) }
            if cutOwn || cutOther {
                t = String(t[..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
                break
            }
        }
        return t
    }

    /// A gerund status part with a count or an ellipsis, as Grok writes
    /// while it works ("Writing edit (5)…", "Running command…",
    /// "Reading 3 files…"): status when it sits beside the title.
    static func isGerundStatus(_ text: String) -> Bool {
        var t = text.trimmingCharacters(in: .whitespaces)
        if let first = t.firstIndex(where: { $0.isLetter || $0.isNumber }) { t = String(t[first...]) }
        let opts: String.CompareOptions = [.regularExpression, .caseInsensitive]
        if isCountedAction(t) { return true }
        // A short gerund phrase ending in an ellipsis ("Running command…").
        return t.count <= 40 && t.range(of: #"^[a-z]+ing\b[^…]{0,36}(…|\.\.\.)$"#, options: opts) != nil
    }

    /// "Writing edit (5)…", "Reading files (2)": a counted action — status
    /// even on its own (no conversation is named like that).
    static func isCountedAction(_ text: String) -> Bool {
        var t = text.trimmingCharacters(in: .whitespaces)
        if let first = t.firstIndex(where: { $0.isLetter || $0.isNumber }) { t = String(t[first...]) }
        return t.range(of: #"^[a-z]+ing(\s+[a-z]+){0,2}\s*\(\d+\)\s*(…|\.\.\.)?$"#,
                       options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// `title` without the parts (between " - ", " | ", " · " …) that are an
    /// agent's status or spinner; nil when nothing else is left.
    static func stripStatusSegments(_ title: String) -> String? {
        let seps = [" - ", " – ", " — ", " | ", " · "]
        var parts = [title]
        for sep in seps { parts = parts.flatMap { $0.components(separatedBy: sep) } }
        let several = parts.filter { p in p.contains(where: { $0.isLetter || $0.isNumber }) }.count > 1
        let kept = parts.map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { p in p.contains(where: { $0.isLetter || $0.isNumber }) && !isAgentStatus(p)
                && !isCountedAction(p) && !(several && isGerundStatus(p)) }
        if kept.isEmpty { return nil }
        // Nothing dropped: as it was (its own separators kept).
        if kept.count == parts.count { return title }
        return kept.joined(separator: " - ")
    }

    /// An agent's working status, as it writes it into its terminal title
    /// ("Thinking…", "Waiting for response…", "Running: Fetch: …",
    /// "Action Required").
    static func isAgentStatus(_ text: String) -> Bool {
        var t = text.trimmingCharacters(in: .whitespaces)
        // A leading spinner or status glyph.
        if let first = t.firstIndex(where: { $0.isLetter || $0.isNumber }) { t = String(t[first...]) }
        let phrase = #"^(action required|needs? (your )?(input|approval|attention|permission)|permission required|approval required|(waiting|awaiting) (for )?(the )?(a )?(response|reply|input|approval|permission|confirmation|model|tools?|you|user)|press .{1,20} to [a-z ]{1,24})\s*(…|\.\.\.)?$"#
        let word = #"^(thinking|running|working|generating|responding|processing|compacting|loading|starting|connecting|ready|idle|done|interrupted|cancell?ed|retrying|streaming|executing|reasoning|planning|searching|reading|editing|writing|fetching|calling|summarizing|waiting)\s*(…|\.\.\.|:.*)?$"#
        let opts: String.CompareOptions = [.regularExpression, .caseInsensitive]
        return t.range(of: phrase, options: opts) != nil || t.range(of: word, options: opts) != nil
    }

    /// `text` cut to at most `limit` characters on a word boundary, with
    /// "…". `cutPartialWord`: the text was already cut mid-word by someone
    /// else — drop its last (partial) word even when it fits.
    static func wordCut(_ text: String, limit: Int, cutPartialWord: Bool = false) -> String {
        var cut = String(text.prefix(limit))
        if cutPartialWord || text.count > limit,
           let sp = cut.lastIndex(where: { $0 == " " }),
           cut.distance(from: cut.startIndex, to: sp) >= 12 {
            cut = String(cut[..<sp])
        }
        let trimmed = cut.trimmingCharacters(in: .whitespaces)
            .trimmingCharacters(in: CharacterSet(charactersIn: ",;:-–—"))
            .trimmingCharacters(in: .whitespaces)
        return trimmed + "…"
    }

    /// The sidebar's trailing timestamp: "now", "3m", "2h", "5d".
    static func elapsedCompact(since date: Date?, now: Date = Date()) -> String? {
        guard let date else { return nil }
        let s = max(0, wholeSeconds(now.timeIntervalSince(date)))
        if s < 60 { return NSLocalizedString("now", comment: "elapsed compact") }
        if s < 3600 { return String(format: NSLocalizedString("%dm", comment: "elapsed compact"), s / 60) }
        if s < 86400 { return String(format: NSLocalizedString("%dh", comment: "elapsed compact"), s / 3600) }
        return String(format: NSLocalizedString("%dd", comment: "elapsed compact"), s / 86400)
    }

    /// When the session last did something: its agent's last reply, its
    /// end, its last resume, its start — the latest. Not `lastSeenAt`: the
    /// roster stamps that on every pass while the tab is up, so every live
    /// session read "now", idle for hours or not.
    static func lastActivity(_ s: AgentSession) -> Date {
        [s.activeAt, s.endedAt, s.resumedAt].compactMap { $0 }.reduce(s.createdAt) { max($0, $1) }
    }

    /// The row's trailing timestamp: "now" while the agent works, else how
    /// long since it last did something; nothing while it starts.
    @MainActor
    static func rowWhen(_ s: AgentSession, in model: SessionListModel, now: Date = Date()) -> String? {
        if s.isLaunching { return nil }
        return elapsedCompact(since: bucket(for: s, in: model) == .working ? now : lastActivity(s), now: now)
    }

    @MainActor
    static func grouped(_ sessions: [AgentSession], in model: SessionListModel) -> [SessionBucket: [AgentSession]] {
        var out: [SessionBucket: [AgentSession]] = [:]
        for s in sessions { out[bucket(for: s, in: model), default: []].append(s) }
        return out
    }

    /// The sidebar's order (ended and archived ones, folded away, excluded)
    /// — what ⌘1–9 count.
    @MainActor
    static func ordered(_ sessions: [AgentSession], in model: SessionListModel) -> [AgentSession] {
        let groups = grouped(sessions.filter { !$0.isArchived && !$0.isDeleted && !$0.isSwitchboard }, in: model)
        return SessionBucket.allCases.filter { $0 != .ended }.flatMap { groups[$0] ?? [] }
    }

    /// The session the home screen opens on: the remembered one if it's
    /// still around, else the most pressing bucket's newest (never one that
    /// was put away).
    @MainActor
    static func initialSession(in store: AgentSessionStore, model: SessionListModel,
                               remembered: UUID?) -> AgentSession? {
        if let id = remembered, let s = store.session(id), !s.hasEnded, !s.isArchived, !s.isDeleted { return s }
        let groups = grouped(store.sessions.filter { !$0.isArchived && !$0.isDeleted && !$0.isSwitchboard }, in: model)
        for b in SessionBucket.allCases {
            if let s = groups[b]?.first { return s }
        }
        return nil
    }
}

// MARK: - Rooms

/// A named set of sessions — a project, a feature, a firefight — with a
/// Switchboard of its own that keeps track of those sessions only. Borrowed
/// from the Rooms window manager: pick a room and it's all that's in front
/// of you; nothing outside it is closed, just out of the way. Membership
/// lives on the session (`AgentSession.roomID`).
struct AgentRoom: Identifiable, Codable, Equatable, Sendable {
    var id: UUID
    var name: String
    var colorHex: String
    var createdAt: Date
    /// The grid the room shows, "<columns>x<rows>" (nil: sized to fit).
    var layout: String?
    /// Put away with all its sessions: the room sits in the Archived fold.
    var archivedAt: Date?
    var isArchived: Bool { archivedAt != nil }

    init(id: UUID = UUID(), name: String, colorHex: String, createdAt: Date = Date()) {
        self.id = id
        self.name = name
        self.colorHex = colorHex
        self.createdAt = createdAt
    }

    /// Room tiles, handed out in turn.
    static let palette = ["#6366F1", "#10B981", "#F59E0B", "#EC4899", "#06B6D4",
                          "#8B5CF6", "#EF4444", "#84CC16"]

    /// "Payments v2" → "payments-v2": the room Switchboard's folder name.
    var slug: String {
        let s = name.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" }
        let joined = String(s).split(separator: "-").joined(separator: "-")
        return joined.isEmpty ? String(id.uuidString.prefix(8)).lowercased() : String(joined.prefix(40))
    }
}

@MainActor
@Observable
final class AgentRoomStore {
    private(set) var rooms: [AgentRoom] = []
    private let fileURL: URL
    private let isMirror: Bool

    init(fileURL: URL? = nil) {
        isMirror = false
        self.fileURL = fileURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first!.appendingPathComponent("BromureAC", isDirectory: true)
            .appendingPathComponent("rooms.json")
        load()
    }

    init(mirror: Bool) {
        isMirror = mirror
        fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("rooms-mirror.json")
    }

    func room(_ id: UUID?) -> AgentRoom? {
        guard let id else { return nil }
        return rooms.first { $0.id == id }
    }

    /// A new room, its name made unique ("Payments", "Payments 2", …).
    @discardableResult
    func create(name raw: String) -> AgentRoom {
        let base = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let wanted = base.isEmpty ? NSLocalizedString("New Room", comment: "room default name") : base
        var name = wanted
        var n = 2
        let taken = Set(rooms.map { $0.name.lowercased() })
        while taken.contains(name.lowercased()) { name = "\(wanted) \(n)"; n += 1 }
        let color = AgentRoom.palette[rooms.count % AgentRoom.palette.count]
        let r = AgentRoom(name: name, colorHex: color)
        rooms.append(r)
        save()
        return r
    }

    func rename(_ id: UUID, to raw: String) {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let i = rooms.firstIndex(where: { $0.id == id }) else { return }
        rooms[i].name = name
        save()
    }

    func setArchived(_ id: UUID, _ archived: Bool) {
        guard let i = rooms.firstIndex(where: { $0.id == id }), rooms[i].isArchived != archived else { return }
        rooms[i].archivedAt = archived ? Date() : nil
        save()
    }

    /// Rooms on show, and the put-away ones.
    var activeRooms: [AgentRoom] { rooms.filter { !$0.isArchived } }
    var archivedRooms: [AgentRoom] { rooms.filter(\.isArchived) }

    func setLayout(_ id: UUID, _ layout: String?) {
        guard let i = rooms.firstIndex(where: { $0.id == id }), rooms[i].layout != layout else { return }
        rooms[i].layout = layout
        save()
    }

    func setColor(_ id: UUID, _ hex: String) {
        guard let i = rooms.firstIndex(where: { $0.id == id }) else { return }
        rooms[i].colorHex = hex
        save()
    }

    func remove(_ id: UUID) {
        rooms.removeAll { $0.id == id }
        save()
    }

    func applyMirror(_ list: [AgentRoom]) {
        if list != rooms { rooms = list }
    }

    private func load() {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        rooms = StoreFile.read(StoreFile.Each<AgentRoom>.self, from: fileURL, decoder: dec, lost: \.lost)?.items ?? []
    }

    private func save() {
        guard !isMirror else { return }
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(rooms) else { return }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
    }
}

/// A room's grid: columns × rows per page; more sessions than that go to
/// further pages, each a tab.
struct RoomLayout: Hashable {
    let cols: Int
    let rows: Int
    var size: Int { cols * rows }
    var string: String { "\(cols)x\(rows)" }

    static let all: [RoomLayout] = [.init(cols: 1, rows: 1), .init(cols: 2, rows: 1), .init(cols: 2, rows: 2),
                                    .init(cols: 3, rows: 2), .init(cols: 3, rows: 3), .init(cols: 4, rows: 4)]

    init(cols: Int, rows: Int) { self.cols = cols; self.rows = rows }

    init?(_ string: String) {
        let p = string.split(separator: "x").compactMap { Int($0) }
        guard p.count == 2, (1...6).contains(p[0]), (1...6).contains(p[1]) else { return nil }
        self.init(cols: p[0], rows: p[1])
    }

    /// The smallest layout that shows `n` sessions at once (4×4 beyond).
    static func fitting(_ n: Int) -> RoomLayout {
        all.first { $0.size >= n } ?? all.last!
    }

    /// Chunked into pages of `size`.
    func pages<T>(_ items: [T]) -> [[T]] {
        stride(from: 0, to: items.count, by: size).map { Array(items[$0..<min($0 + size, items.count)]) }
    }
}

/// What a room's row and header say about it.
enum RoomTally {
    /// The room's sessions, its own Switchboard left out. An archived room
    /// keeps its (archived) sessions; a live one shows only live ones.
    static func members(_ room: AgentRoom, in sessions: [AgentSession]) -> [AgentSession] {
        sessions.filter {
            $0.roomID == room.id && !$0.isSwitchboard && !$0.isDeleted && (room.isArchived || !$0.isArchived)
        }
    }

    static func switchboard(of room: AgentRoom, in sessions: [AgentSession]) -> AgentSession? {
        sessions.first { $0.isSwitchboard && $0.roomID == room.id && !$0.isDeleted }
    }

    /// "1 need you · 2 working", or how many sessions are in it.
    @MainActor
    static func summary(_ room: AgentRoom, _ sessions: [AgentSession], in model: SessionListModel) -> String {
        let list = members(room, in: sessions)
        guard !list.isEmpty else {
            return NSLocalizedString("Empty — drag sessions here", comment: "room row")
        }
        let active = SwitchboardGate.summary(list, in: model)
        if active != NSLocalizedString("Keeps track of your sessions", comment: "switchboard summary") { return active }
        return list.count == 1
            ? NSLocalizedString("1 session", comment: "room row")
            : String(format: NSLocalizedString("%d sessions", comment: "room row"), list.count)
    }

    /// The most pressing state among the room's sessions, for its dot.
    @MainActor
    static func dot(_ room: AgentRoom, _ sessions: [AgentSession], in model: SessionListModel) -> AgentStatus? {
        let buckets = members(room, in: sessions).map { SessionHome.bucket(for: $0, in: model) }
        if buckets.contains(.needsYou) { return .needsInput }
        if buckets.contains(.working) { return .working }
        if buckets.contains(.idle) { return .done }
        return nil
    }
}

// MARK: - Switchboard visibility

/// When the Switchboard earns a place in the list. It is a session like any
/// other underneath, but it only makes sense with several conversations to
/// keep track of: with one (or none) in flight the user is already looking
/// at the only thing that matters, and a second prompt would just be noise.
/// So the row appears once two or more sessions are in flight — or while
/// the Switchboard itself has something going on (a turn under way, a
/// question for the user), so what it's doing never vanishes mid-way.
enum SwitchboardGate {
    /// Sessions in flight: launching, working, ready or waiting on the
    /// user — not asleep, ended or put away.
    @MainActor
    static func activeCount(_ sessions: [AgentSession], in model: SessionListModel) -> Int {
        sessions.filter { s in
            guard !s.isSwitchboard, !s.isArchived, !s.isDeleted else { return false }
            switch SessionHome.bucket(for: s, in: model) {
            case .needsYou, .working, .idle: return true
            case .asleep, .ended: return false
            }
        }.count
    }

    /// The global Switchboard — the one that isn't a room's.
    static func switchboard(in sessions: [AgentSession]) -> AgentSession? {
        sessions.first { $0.isSwitchboard && !$0.isDeleted && $0.roomID == nil }
    }

    @MainActor
    static func isVisible(_ sessions: [AgentSession], in model: SessionListModel) -> Bool {
        guard model.switchboardAvailable else { return false }
        // B20: steady, not by live count — it used to pop in when a second
        // session went live, pushing the whole list down mid-click. Shown
        // once there is any session to keep track of (or a Switchboard).
        if switchboard(in: sessions) != nil { return true }
        return sessions.contains { !$0.isSwitchboard && !$0.isArchived && !$0.isDeleted }
    }

    /// "2 working · 1 needs you" — what the row says under its name.
    @MainActor
    static func summary(_ sessions: [AgentSession], in model: SessionListModel) -> String {
        var counts: [SessionBucket: Int] = [:]
        for s in sessions where !s.isSwitchboard && !s.isArchived && !s.isDeleted {
            counts[SessionHome.bucket(for: s, in: model), default: 0] += 1
        }
        var parts: [String] = []
        if let n = counts[.needsYou], n > 0 {
            parts.append(String(format: NSLocalizedString("%d need you", comment: "switchboard summary"), n))
        }
        if let n = counts[.working], n > 0 {
            parts.append(String(format: NSLocalizedString("%d working", comment: "switchboard summary"), n))
        }
        if let n = counts[.idle], n > 0 {
            parts.append(String(format: NSLocalizedString("%d ready", comment: "switchboard summary"), n))
        }
        return parts.isEmpty
            ? NSLocalizedString("Keeps track of your sessions", comment: "switchboard summary")
            : parts.joined(separator: " · ")
    }
}

// MARK: - Transcript cache

/// A local copy of each session's conversation, refreshed while the agent
/// is alive, so the session reads back with the machine asleep — nothing
/// to boot just to see what was said.
///
/// Two writers feed it: the beautified view (the history it holds, every
/// few seconds) and the engine's snapshot (what the file gained since the
/// last one). Neither may ever make the copy SHORTER: what comes in is cut
/// to whole JSONL records (a byte-capped read starts mid-line), stripped of
/// image payloads (a browser screenshot is ~0.5 MB of base64 per record —
/// one used to push the whole conversation out of a 300 KB window), and
/// MERGED record by record into what's held. Nothing held is ever dropped.
/// Work happens on a serial queue off the main thread; `load` waits for it.
final class SessionTranscriptCache: @unchecked Sendable {
    private let dir: URL
    /// One queue for every instance: the engine's copy and a view's reader
    /// see each other's writes in order.
    /// Each write drains its own autorelease pool: JSONSerialization's
    /// temporaries otherwise piled up while the queue never went idle.
    private static let queue = DispatchQueue(label: "io.bromure.ac.transcript-cache", qos: .utility,
                                             autoreleaseFrequency: .workItem)
    /// The app's copy (the engine's, and what launch screens read back).
    static let shared = SessionTranscriptCache()

    init(directory: URL? = nil) {
        if let directory {
            dir = directory
        } else {
            let appSupport = FileManager.default.urls(
                for: .applicationSupportDirectory, in: .userDomainMask).first!
            dir = appSupport
                .appendingPathComponent("BromureAC", isDirectory: true)
                .appendingPathComponent("transcripts", isDirectory: true)
        }
    }

    private func url(_ id: UUID) -> URL { dir.appendingPathComponent(id.uuidString + ".jsonl") }

    /// Merge `data` (a transcript, whole or a window of it) into the copy.
    /// Records it shares with the copy anchor it; a window that shares none
    /// is added only when it reads as the conversation's continuation (its
    /// records are no older than the copy's last) — another conversation's
    /// tail must not land in this one.
    func save(_ id: UUID, _ data: Data) { write(id, data, mode: .related) }

    /// `data` is known to continue the copy (the engine read the same file
    /// on from where it left off): add what's new, no age check.
    func append(_ id: UUID, _ data: Data) { write(id, data, mode: .continuation) }

    func load(_ id: UUID) -> Data? {
        let u = url(id)
        guard let data = Self.queue.sync(execute: { try? Data(contentsOf: u) }) else { return nil }
        return Self.parentOrdered(data)
    }

    /// The app's copy of `id`, read off the main thread (a chat's seed).
    static func loadDetached(_ id: UUID) async -> Data? {
        await Task.detached(priority: .userInitiated) { shared.load(id) }.value
    }

    func remove(_ id: UUID) {
        let u = url(id)
        pending.drop(id)
        Self.queue.async { [weak self] in
            try? FileManager.default.removeItem(at: u)
            self?.rawMemo[id] = nil
        }
    }

    /// Wait for the writes queued so far (tests).
    func flush() { Self.queue.sync {} }

    /// Tests: hold the queue until the returned closure is called, so saves
    /// pile up behind it as they do behind a slow write.
    func holdQueue() -> () -> Void {
        let gate = DispatchSemaphore(value: 0), held = DispatchSemaphore(value: 0)
        Self.queue.async { held.signal(); gate.wait() }
        held.wait()
        return { gate.signal() }
    }

    /// Tests: how many writes of `id`'s saves are waiting.
    func waitingSaves(_ id: UUID) -> Int { pending.count(id) }

    /// What the last save of `id` was handed, raw: the view hands the same
    /// growing buffer every few seconds, so only what it gained since needs
    /// cutting into records (and its images stripped). Queue-confined.
    private struct RawMemo { var count: Int; var head: Data; var tail: Data }
    private var rawMemo: [UUID: RawMemo] = [:]

    /// `.related` saves not yet written, oldest first, per session. A view
    /// hands its whole history (up to tens of MB) every few seconds; when
    /// the queue is behind, a save that only GREW the one still waiting
    /// takes its place instead of queueing another full copy — a backlog
    /// held one copy per save and ran the app to 19 GB.
    /// Only up to an append: a save waiting from before one is sealed, and
    /// a grown save after it queues after the append. Taking the sealed
    /// one's place ran the grown buffer AHEAD of the append — a new Kimi
    /// journal (A+B) refused as unknown, then the append stored only A, and
    /// B was lost from the copy (Finding CWE-362, "Transcript saves can
    /// jump ahead of a pending append").
    private let pending = PendingSaves()
    private final class PendingSaves: @unchecked Sendable {
        private let lock = NSLock()
        private var next = 0
        /// Per session, in the order queued: each write's token and data,
        /// and whether a write queued after it (an append) bars it from
        /// being grown.
        private var saves: [UUID: [(token: Int, data: Data, sealed: Bool)]] = [:]
        /// Queue `data`: the token its write takes it by, nil when it
        /// replaced a waiting save (that save's write takes it).
        func put(_ id: UUID, _ data: Data) -> Int? {
            lock.lock(); defer { lock.unlock() }
            if let last = saves[id]?.last, !last.sealed, SessionTranscriptCache.grows(last.data, into: data) {
                saves[id]![saves[id]!.count - 1].data = data
                return nil
            }
            next &+= 1
            saves[id, default: []].append((next, data, false))
            return next
        }
        /// An append is being queued: what waits so far runs before it, as
        /// queued -- a later save mustn't grow into it.
        func seal(_ id: UUID) {
            lock.lock(); defer { lock.unlock() }
            guard let n = saves[id]?.count, n > 0 else { return }
            saves[id]![n - 1].sealed = true
        }
        func take(_ id: UUID, _ token: Int) -> Data? {
            lock.lock(); defer { lock.unlock() }
            guard var l = saves[id], let i = l.firstIndex(where: { $0.token == token }) else { return nil }
            let d = l.remove(at: i).data
            saves[id] = l.isEmpty ? nil : l
            return d
        }
        func count(_ id: UUID) -> Int {
            lock.lock(); defer { lock.unlock() }
            return saves[id]?.count ?? 0
        }
        /// The session's copy is being removed: what waits for it goes too
        /// (it would be deleted right after being written); a save after
        /// this queues behind the removal.
        func drop(_ id: UUID) {
            lock.lock(); defer { lock.unlock() }
            saves[id] = nil
        }
    }

    /// `new` is `old` with more after it — the same buffer, grown (its
    /// first and last 64 bytes where `old` had them, as `RawMemo` checks).
    static func grows(_ old: Data, into new: Data) -> Bool {
        guard new.count >= old.count, !old.isEmpty else { return false }
        let n = min(64, old.count)
        return new.prefix(n) == old.prefix(n)
            && new[new.startIndex + old.count - n ..< new.startIndex + old.count] == old.suffix(n)
    }

    private func write(_ id: UUID, _ data0: Data, mode: MergeMode) {
        guard !data0.isEmpty else { return }
        let token: Int?
        if mode == .related {
            guard let t = pending.put(id, data0) else { return }
            token = t
        } else {
            pending.seal(id)
            token = nil
        }
        let u = url(id)
        let dir = self.dir
        Self.queue.async { [weak self] in
            guard let self else { return }
            // A save waiting here may have been replaced by a grown one.
            let data: Data
            if let token {
                guard let d = self.pending.take(id, token) else { return }
                data = d
            } else {
                data = data0
            }
            // The same buffer as last time, grown: only the growth is new.
            var incoming = data
            let tracked = mode == .related
            var mode = mode
            if tracked, let m = self.rawMemo[id], data.count >= m.count, m.count > 0,
               data.prefix(m.head.count) == m.head,
               data[data.startIndex + m.count - m.tail.count ..< data.startIndex + m.count] == m.tail {
                if data.count == m.count { return }
                let rest = data[(data.startIndex + m.count)...]
                // Only when the old buffer ended on a record boundary.
                if m.tail.last == 0x0A { incoming = Data(rest); mode = .continuation }
            }
            let old = try? Data(contentsOf: u)
            guard let merged = Self.merge(history: old ?? Data(), incoming: incoming, mode: mode,
                                          historyIsCopy: true) else {
                // Refused (or nothing in it): its growth must not pass as a
                // continuation next time either.
                if tracked { self.rawMemo[id] = nil }
                return
            }
            if tracked {
                self.rawMemo[id] = RawMemo(count: data.count, head: Data(data.prefix(64)),
                                           tail: Data(data.suffix(64)))
            }
            if let old, old == merged { return }
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? merged.write(to: u, options: .atomic)
            var v = u
            var rv = URLResourceValues()
            rv.isExcludedFromBackup = true
            try? v.setResourceValues(rv)
        }
    }

    // MARK: Records

    enum MergeMode: Equatable {
        /// `incoming` continues the history: new records are appended.
        case continuation
        /// Related by content: anchored on shared records; with none shared,
        /// appended only when no older than the history's end.
        case related
        /// Only merged when it shares a record with the history (a read of
        /// "the newest file in the folder", which may be another session's).
        case overlapOnly
    }

    /// The last `bytes` of a transcript, from the start of a line: what a
    /// fat client shows first over a slow link (`/transcript-tail`) while
    /// the whole conversation follows. A window that opens inside one
    /// record longer than itself starts at that record anyway (the last
    /// whole one must show); the whole transcript when it's no longer.
    nonisolated static func tail(_ data: Data, bytes: Int) -> Data {
        TranscriptSync.tail(data, bytes: bytes)
    }
    /// What `/transcript-tail` sends: a screenful or two of turns.
    nonisolated static let tailBytes = 131_072

    /// `history` with `incoming`'s new records merged in, both cut to whole,
    /// image-stripped records. Never loses a record of `history`. nil when
    /// `incoming` holds no record or was refused (see `MergeMode`).
    ///
    /// `historyIsCopy`: `history` is this cache's own file — already whole,
    /// stripped records — so it is only split into lines. Re-parsing every
    /// large record of it on each save is what left the queue minutes behind.
    static func merge(history: Data, incoming: Data, mode: MergeMode, historyIsCopy: Bool = false) -> Data? {
        let new = records(incoming)
        guard !new.isEmpty else { return nil }
        let old = historyIsCopy ? lines(history) : records(history)
        if old.isEmpty { return join(parentOrdered(new)) }
        // Another Kimi journal — a start record the copy doesn't hold — is
        // a different conversation, whatever it shares with the copy (its
        // tool-discovery lines carry no time and repeat byte for byte in
        // every session, so they "anchored" one conversation into another).
        // Never spliced in by a related/overlap read (B72); a session that
        // really starts a new conversation hands it over as a continuation
        // (the engine, on pinning it).
        if mode != .continuation, let started = kimiJournalStarts(old),
           let incoming = kimiJournalStarts(new), !incoming.isSubset(of: started) {
            return nil
        }
        let keysOld = old.map(key)
        var posOld: [RecordKey: Int] = [:]
        for (i, k) in keysOld.enumerated() where posOld[k] == nil { posOld[k] = i }
        // Unseen records go after the last shared one before them (after
        // the whole copy, past the last shared one); those in front of the
        // first shared one go before it (a "load earlier" window reaches
        // further back than the copy).
        var before: [Int: [Data]] = [:]
        var after: [Int: [Data]] = [:]
        var leading: [Data] = []
        var anchor: Int?
        var seen = Set<RecordKey>()
        for r in new {
            let k = key(r)
            guard seen.insert(k).inserted else { continue }
            if let p = posOld[k] {
                if anchor == nil, !leading.isEmpty { before[p, default: []] += leading; leading = [] }
                anchor = p
            } else if let a = anchor {
                after[a, default: []].append(r)
            } else {
                leading.append(r)
            }
        }
        var tailAppend: [Data] = []
        // What follows the last shared record is the newest: after
        // everything held, not wedged in front of records the read didn't
        // carry.
        if let a = anchor { tailAppend = after.removeValue(forKey: a) ?? [] }
        if anchor == nil, !leading.isEmpty {
            // Nothing in common.
            switch mode {
            case .overlapOnly:
                return nil
            case .related:
                if let tNew = firstTimestamp(leading), let tOld = lastTimestamp(old), tNew < tOld {
                    return nil
                }

            case .continuation:
                break
            }
            tailAppend = leading
        }
        var out: [Data] = []
        out.reserveCapacity(old.count + new.count)
        for (i, r) in old.enumerated() {
            if let b = before[i] { out += b }
            out.append(r)
            if let a = after[i] { out += a }
        }
        out += tailAppend
        return join(parentOrdered(out))
    }

    /// Claude's records name the one they follow (`parentUuid`). A record
    /// placed before its parent — two windows of one file merged with the
    /// reply ahead of its prompt — goes right after that parent; everything
    /// else keeps its place. (An archived session read "paste, READY, the
    /// prompt, the reply" while the live file had it right — S3-5.)
    static func parentOrdered(_ rs: [Data]) -> [Data] {
        guard rs.count > 1 else { return rs }
        var uuids: [String?] = []
        var parents: [String?] = []
        var pos: [String: Int] = [:]
        uuids.reserveCapacity(rs.count)
        parents.reserveCapacity(rs.count)
        for (i, r) in rs.enumerated() {
            let p = parentUUID(r)
            let u: String? = p == nil && r.range(of: parentKeyMarker) == nil ? nil : {
                if case .uuid(let u) = key(r) { return u }
                return nil
            }()
            uuids.append(u)
            parents.append(p)
            if let u, pos[u] == nil { pos[u] = i }
        }
        guard rs.indices.contains(where: { i in
            parents[i].flatMap { pos[$0] }.map { $0 > i } ?? false
        }) else { return rs }
        var emitted = [Bool](repeating: false, count: rs.count)
        var waiting: [String: [Int]] = [:]
        var out: [Data] = []
        out.reserveCapacity(rs.count)
        func emit(_ i: Int) {
            var stack = [i]
            while let j = stack.popLast() {
                guard !emitted[j] else { continue }
                emitted[j] = true
                out.append(rs[j])
                if let u = uuids[j], let kids = waiting.removeValue(forKey: u) {
                    stack.append(contentsOf: kids.reversed())
                }
            }
        }
        for i in rs.indices where !emitted[i] {
            if let p = parents[i], let pi = pos[p], pi != i, !emitted[pi] {
                waiting[p, default: []].append(i)
                continue
            }
            emit(i)
        }
        for i in rs.indices where !emitted[i] { emit(i) }   // a cycle: as they were
        return out
    }

    /// `parentOrdered` over a whole file (an older copy merged out of order
    /// reads back right); the bytes as they are when nothing moves.
    static func parentOrdered(_ data: Data) -> Data {
        guard data.range(of: parentKeyMarker) != nil else { return data }
        let lines = data.split(separator: 0x0A, omittingEmptySubsequences: true).map { Data($0) }
        let ordered = parentOrdered(lines)
        guard ordered != lines else { return data }
        return join(ordered)
    }

    private static let parentMarker = Data("\"parentUuid\":\"".utf8)
    /// Any Claude record (the first one's parent is null).
    private static let parentKeyMarker = Data("\"parentUuid\":".utf8)
    private static func parentUUID(_ r: Data) -> String? {
        guard let m = r.range(of: parentMarker), let end = r[m.upperBound...].firstIndex(of: 0x22),
              end > m.upperBound, end - m.upperBound <= 64 else { return nil }
        return String(decoding: r[m.upperBound..<end], as: UTF8.self)
    }

    /// Records are told apart by Claude's `uuid` when they carry one, else
    /// by their bytes (other agents' files are append-only too).
    enum RecordKey: Hashable { case uuid(String), line(Data) }

    private static let uuidMarker = Data("\"uuid\":\"".utf8)
    static func key(_ r: Data) -> RecordKey {
        if let m = r.range(of: uuidMarker), let end = r[m.upperBound...].firstIndex(of: 0x22),
           end > m.upperBound, end - m.upperBound <= 64 {
            return .uuid(String(decoding: r[m.upperBound..<end], as: UTF8.self))
        }
        return .line(r)
    }

    private static func join(_ rs: [Data]) -> Data {
        var out = Data()
        out.reserveCapacity(rs.reduce(0) { $0 + $1.count + 1 })
        for r in rs { out.append(r); out.append(0x0A) }
        return out
    }

    /// Lines longer than this are parsed for image payloads; base64 strings
    /// longer than `imageStringThreshold` are replaced.
    static let lineScanThreshold = 8_192
    static let imageStringThreshold = 4_096
    /// What an image stripped from a tool result reads as in the chat.
    static let imagePlaceholder = "[image omitted]"

    /// `data` as whole JSONL records: a first line that isn't a whole JSON
    /// object (a read that began mid-record) is dropped, so is an unfinished
    /// last one; image payloads are stripped.
    static func records(_ data: Data) -> [Data] {
        let lines = lines(data)
        let endsWhole = data.last == 0x0A
        var out: [Data] = []
        out.reserveCapacity(lines.count)
        for (i, line) in lines.enumerated() {
            let edge = i == 0 || (i == lines.count - 1 && !endsWhole)
            if line.count > lineScanThreshold || edge {
                switch stripped(line) {
                case .some(let s): out.append(s)
                case .none: if !edge { out.append(line) }   // not JSON: a cut record at an edge goes
                }
            } else {
                out.append(line)
            }
        }
        return out
    }

    /// `data`'s non-blank lines, as they are.
    /// Scanned over the raw buffer (memchr): through `Data`'s indexed
    /// accessors, a long transcript's split was most of a multi-second
    /// main-thread stall.
    static func lines(_ data: Data) -> [Data] {
        data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) -> [Data] in
            guard let base = buf.baseAddress, buf.count > 0 else { return [] }
            var lines: [Data] = []
            var start = 0
            let end = buf.count
            while start < end {
                let nl = memchr(base + start, 0x0A, end - start)
                    .map { base.distance(to: UnsafeRawPointer($0)) } ?? end
                var blank = true
                for i in start..<nl {
                    let b = buf[i]
                    if b != 0x20 && b != 0x09 && b != 0x0D { blank = false; break }
                }
                if !blank { lines.append(Data(bytes: base + start, count: nl - start)) }
                start = nl + 1
            }
            return lines
        }
    }

    /// The record with its image payloads replaced, the record itself when
    /// it has none, nil when it isn't a whole JSON object.
    static func stripped(_ line: Data) -> Data? {
        let trimmed = line.drop { $0 == 0x20 || $0 == 0x09 }
        guard trimmed.first == UInt8(ascii: "{"),
              let obj = try? JSONSerialization.jsonObject(with: Data(trimmed)) as? [String: Any]
        else { return nil }
        guard line.count > lineScanThreshold else { return line }
        var changed = false
        let out = strip(obj, inToolResult: false, changed: &changed)
        guard changed, JSONSerialization.isValidJSONObject(out),
              let data = try? JSONSerialization.data(withJSONObject: out, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return line }
        return data
    }

    private static func strip(_ v: Any, inToolResult: Bool, changed: inout Bool) -> Any {
        if let d = v as? [String: Any] {
            // Claude's image block: {"type":"image","source":{"type":"base64","data":…}}.
            if d["type"] as? String == "image", let src = d["source"] as? [String: Any],
               let b64 = src["data"] as? String, b64.utf8.count > imageStringThreshold {
                changed = true
                if inToolResult { return ["type": "text", "text": imagePlaceholder] }
                var s = src
                s["data"] = ""
                var o = d
                o["source"] = s
                o["omitted"] = true
                return o
            }
            let isResult = d["type"] as? String == "tool_result"
            var o: [String: Any] = [:]
            for (k, x) in d {
                o[k] = strip(x, inToolResult: inToolResult || (isResult && k == "content"), changed: &changed)
            }
            return o
        }
        if let a = v as? [Any] {
            return a.map { strip($0, inToolResult: inToolResult, changed: &changed) }
        }
        if let s = v as? String, s.utf8.count > imageStringThreshold, looksBase64(s) {
            changed = true
            return imagePlaceholder
        }
        return v
    }

    /// Base64 (optionally a `data:…;base64,` URL): no spaces, nothing but
    /// the alphabet in its first few hundred characters.
    static func looksBase64(_ s: String) -> Bool {
        var u = Substring(s)
        if u.hasPrefix("data:"), let comma = u.firstIndex(of: ","), u[..<comma].hasSuffix(";base64") {
            u = u[u.index(after: comma)...]
        }
        var n = 0
        for c in u.utf8.prefix(512) {
            let ok = (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || (c >= 48 && c <= 57)
                || c == 43 || c == 47 || c == 61 || c == 45 || c == 95
            if !ok { return false }
            n += 1
        }
        return n >= 64
    }

    private static func timestamp(_ r: Data) -> Date? {
        if r.range(of: Data("\"timestamp\"".utf8)) != nil,
           let obj = try? JSONSerialization.jsonObject(with: r) as? [String: Any],
           let t = obj["timestamp"] as? String {
            return isoFractional.date(from: t) ?? isoPlain.date(from: t)
        }
        // Kimi's journal: epoch milliseconds, `time` on each op and
        // `created_at` on its start record.
        guard r.range(of: Data("\"time\"".utf8)) != nil || r.range(of: Data("\"created_at\"".utf8)) != nil,
              let obj = try? JSONSerialization.jsonObject(with: r) as? [String: Any],
              let ms = (obj["time"] as? NSNumber) ?? (obj["created_at"] as? NSNumber),
              ms.doubleValue > 1e12 else { return nil }
        return loggedDate(epoch: ms.doubleValue / 1000)
    }

    private static let kimiStartMarker = Data("\"type\":\"metadata\"".utf8)
    /// The start records (`created_at`, ms) of the Kimi journals in `rs` —
    /// one per conversation; nil when `rs` holds none.
    static func kimiJournalStarts(_ rs: [Data]) -> Set<Int64>? {
        var out = Set<Int64>()
        for r in rs where r.count < 4096 && r.range(of: kimiStartMarker) != nil {
            guard let obj = try? JSONSerialization.jsonObject(with: r) as? [String: Any],
                  obj["type"] as? String == "metadata", obj["protocol_version"] != nil,
                  let at = obj["created_at"] as? NSNumber else { continue }
            out.insert(at.int64Value)
        }
        return out.isEmpty ? nil : out
    }
    private static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let isoPlain = ISO8601DateFormatter()
    private static func firstTimestamp(_ rs: [Data]) -> Date? {
        for r in rs.prefix(50) { if let t = timestamp(r) { return t } }
        return nil
    }
    private static func lastTimestamp(_ rs: [Data]) -> Date? {
        for r in rs.reversed().prefix(50) { if let t = timestamp(r) { return t } }
        return nil
    }
}

extension AgentSession {
    /// What a live session's tab is called on the machine list and the
    /// grid: its title, once it has one (the tab's own label is the first
    /// prompt it opened with). nil: ended, deleted or untitled — the tab's
    /// label stands.
    static func liveTitle(_ s: AgentSession) -> String? {
        let t = s.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.hasEnded, !s.isDeleted, !t.isEmpty else { return nil }
        return t
    }
}

/// The folder as the user thinks of it: "~/clock", never /home/ubuntu/clock.
func prettyGuestPath(_ path: String) -> String {
    let home = "/home/ubuntu"
    if path == home || path == "~" || path.isEmpty { return "~" }
    if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
    return path
}

/// Sessions the user just answered (a question, a dialog): read as working
/// for a few seconds rather than still waiting on them -- the answer's keys
/// take a second each to go in, and the agent's hooks say "working" only
/// once it picks up. Only the wait that was answered: one that began after
/// the answer (the agent asked again) shows at once. In memory, per app.
@MainActor
@Observable
final class AnswerHolds {
    static let shared = AnswerHolds()
    static let window: TimeInterval = 15

    private var at: [UUID: Date] = [:]

    /// `id` answered now (before its keys go in: they take seconds).
    func hold(_ id: UUID, now: Date = Date()) {
        at[id] = now
        // Ends on its own: whatever reads it is told to look again.
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64((Self.window + 0.1) * 1e9))
            if self?.at[id] == now { self?.at[id] = nil }
        }
    }

    /// The answer didn't go in: it still needs the user.
    func release(_ id: UUID) { at[id] = nil }

    /// `send` an answer to session `sid`, held while it goes in and the
    /// agent picks it up -- unless it fails.
    static func holding(_ sid: UUID, _ send: () async throws -> Void) async throws {
        shared.hold(sid)
        do { try await send() } catch { shared.release(sid); throw error }
    }

    /// Answered within the window, and the wait it answered is the one
    /// now (`waitingSince` nil: not known, taken as that one).
    func holds(_ id: UUID, waitingSince: Date?, now: Date = Date()) -> Bool {
        guard let a = at[id], now.timeIntervalSince(a) < Self.window else { return false }
        if let since = waitingSince, since > a { return false }
        return true
    }
}
