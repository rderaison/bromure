import Foundation
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import SandboxEngine
import AppKit
#endif

// The file-explorer pane's data layer: git status / file tree / diff / file
// contents for the active tab's repo, all sourced from INSIDE the guest.
// Every query is a shell command run over the guest shell channel (vsock
// 5800, `ACAppDelegate.guestExec`) — deliberately not the virtio share, so
// the pane keeps working when the VM is remote and no share is mounted.

/// Runs a shell command in a profile's guest and returns its stdout.
typealias GuestExecProvider =
    @MainActor (_ profileID: Profile.ID, _ command: String, _ timeout: Int) async throws -> String

// MARK: - Git file status

enum GitFileStatus: Sendable {
    case modified, added, untracked, deleted, renamed, conflicted

    var tint: Color {
        switch self {
        case .modified: .orange
        case .added, .untracked: .green
        case .deleted: .red
        case .renamed: .blue
        case .conflicted: .purple
        }
    }

    /// One-letter badge, VS Code convention.
    var badge: String {
        switch self {
        case .modified: "M"
        case .added: "A"
        case .untracked: "U"
        case .deleted: "D"
        case .renamed: "R"
        case .conflicted: "!"
        }
    }

    /// Parse a porcelain-v1 `XY` pair (index + worktree status).
    init?(porcelain xy: Substring) {
        guard xy.count == 2, let x = xy.first, let y = xy.last else { return nil }
        switch (x, y) {
        case ("?", "?"): self = .untracked
        case ("U", _), (_, "U"), ("A", "A"), ("D", "D"): self = .conflicted
        default:
            if x == "R" || y == "R" { self = .renamed }
            else if x == "D" || y == "D" { self = .deleted }
            else if x == "A" { self = .added }
            else if "MT".contains(x) || "MT".contains(y) { self = .modified }
            else { return nil }
        }
    }
}

// MARK: - File tree

/// One node of the repo tree. Reference type so the (potentially large) tree
/// is built once per refresh and shared; SwiftUI identity is the path.
final class FileNode: Identifiable {
    let name: String
    /// Repo-relative path ("Sources/App/main.swift").
    let path: String
    let isDirectory: Bool
    var children: [FileNode] = []
    var status: GitFileStatus?
    /// A descendant has a status — lets folders carry the "something changed
    /// in here" dot even while collapsed.
    var containsChanges = false
    /// False for a folder listed lazily whose contents haven't been fetched
    /// yet (they are, the moment it's unfolded).
    var childrenLoaded = true

    var id: String { path }

    init(name: String, path: String, isDirectory: Bool) {
        self.name = name
        self.path = path
        self.isDirectory = isDirectory
    }

    /// Build a tree from repo-relative file paths + a status map. Directories
    /// first, then files, both alphabetical (case-insensitive) — IDE order.
    static func tree(paths: [String], statuses: [String: GitFileStatus]) -> [FileNode] {
        let root = FileNode(name: "", path: "", isDirectory: true)
        var dirs: [String: FileNode] = ["": root]

        func directory(_ path: String) -> FileNode {
            if let d = dirs[path] { return d }
            let name = String(path.split(separator: "/").last ?? "")
            let parentPath = path.contains("/")
                ? String(path[..<path.lastIndex(of: "/")!]) : ""
            let node = FileNode(name: name, path: path, isDirectory: true)
            dirs[path] = node
            directory(parentPath).children.append(node)
            return node
        }

        // Deleted files vanish from `ls-files` once staged, so union in every
        // status path to keep them visible (struck through) in the tree.
        for p in Set(paths).union(statuses.keys) where !p.isEmpty {
            let name = String(p.split(separator: "/").last ?? "")
            let parentPath = p.contains("/") ? String(p[..<p.lastIndex(of: "/")!]) : ""
            let node = FileNode(name: name, path: p, isDirectory: false)
            node.status = statuses[p]
            directory(parentPath).children.append(node)
        }

        // Propagate "contains changes" up and sort each directory.
        @discardableResult
        func finalize(_ node: FileNode) -> Bool {
            var dirty = node.status != nil
            for child in node.children where finalize(child) { dirty = true }
            node.containsChanges = dirty && node.isDirectory
            node.children.sort {
                if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
                return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
            return dirty
        }
        finalize(root)
        return root.children
    }
}

// MARK: - Unified diff model

/// A parsed `git diff` for one file, ready to render with per-line coloring
/// and old/new line-number gutters.
struct DiffDocument {
    struct Line: Identifiable {
        enum Kind { case meta, hunk, context, addition, deletion }
        let id: Int
        let kind: Kind
        let text: String
        let oldLine: Int?
        let newLine: Int?
    }

    var lines: [Line] = []
    var additions = 0
    var deletions = 0

    init(unifiedDiff: String) {
        var oldLine = 0, newLine = 0, id = 0
        for raw in unifiedDiff.split(separator: "\n", omittingEmptySubsequences: false) {
            defer { id += 1 }
            let text = String(raw)
            if text.hasPrefix("@@") {
                // @@ -12,7 +12,9 @@ optional heading
                let parts = text.split(separator: " ")
                if parts.count >= 3,
                   let o = Int(parts[1].dropFirst().split(separator: ",").first ?? ""),
                   let n = Int(parts[2].dropFirst().split(separator: ",").first ?? "") {
                    oldLine = o
                    newLine = n
                }
                lines.append(Line(id: id, kind: .hunk, text: text, oldLine: nil, newLine: nil))
            } else if text.hasPrefix("+") && !text.hasPrefix("+++") {
                lines.append(Line(id: id, kind: .addition, text: String(text.dropFirst()),
                                  oldLine: nil, newLine: newLine))
                newLine += 1
                additions += 1
            } else if text.hasPrefix("-") && !text.hasPrefix("---") {
                lines.append(Line(id: id, kind: .deletion, text: String(text.dropFirst()),
                                  oldLine: oldLine, newLine: nil))
                oldLine += 1
                deletions += 1
            } else if text.hasPrefix(" ") {
                lines.append(Line(id: id, kind: .context, text: String(text.dropFirst()),
                                  oldLine: oldLine, newLine: newLine))
                oldLine += 1
                newLine += 1
            } else if !text.isEmpty {
                // diff --git / index / ---/+++ / "\ No newline at end of file"
                lines.append(Line(id: id, kind: .meta, text: text, oldLine: nil, newLine: nil))
            }
        }
    }
}

// MARK: - Model

/// Data model for the file-explorer pane. One instance per unified window;
/// re-pointed at whatever repo the selected VM's active tab sits in.
@MainActor
@Observable
final class FileExplorerModel {
    /// The git top level the shown folder sits in (nil = not a repo). Found
    /// by the guest on every refresh, so it's right wherever the user browses.
    private(set) var repoRoot: String?
    /// The folder on show (absolute guest path). Defaults to the tab's repo
    /// root when it sits in one, else the tab's own folder; ".." and entering
    /// a folder move it by hand until the tab's context changes.
    private(set) var root: String?
    private var manualRoot: String?
    private var contextCwd: String?
    private var contextRepo: String?
    /// Folders unfolded in the tree (root-relative); each is listed on refresh.
    private(set) var expandedDirs: Set<String> = []
    /// A download in flight — the progress pill.
    private(set) var transferText: String?
    /// Injected by the window: the guest file service (read/write/mkdir) —
    /// what makes dragging a file out and dropping one in work.
    var fileOpProvider: ((_ profileID: Profile.ID, _ op: [String: Any]) async throws -> [String: Any])?
    private static let chunkBytes = 6 * 1024 * 1024
    private let downloadRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("bromure-files", isDirectory: true)
        .appendingPathComponent("explorer", isDirectory: true)

    var canGoUp: Bool { (root ?? "/") != "/" }
    var canTransfer: Bool { fileOpProvider != nil && root != nil && profileID != nil }
    /// Also off: a file dropped starts the workspace (FolderUpload.waking).
    var canReceive: Bool { canTransfer }
    /// The profile whose guest the queries run in — changing VMs swaps this.
    private(set) var profileID: Profile.ID?

    private(set) var rootNodes: [FileNode] = []
    private(set) var statuses: [String: GitFileStatus] = [:]
    /// Where each status came from: the repository (absolute guest path)
    /// and the path inside it — what `git diff` needs, since a folder on
    /// show may hold several repositories (the home with a project in it).
    private(set) var statusOrigins: [String: (repo: String, path: String)] = [:]
    private(set) var loadError: String?
    /// A repository's `git status` failed (see `RepoGitPrograms.failedStatus`):
    /// its changes aren't marked — not "nothing changed".
    private(set) var statusFailed = false
    /// The VM is off or suspended, and what shows was read from its disk: no git, so no
    /// changes are marked; a file put in it starts it.
    enum Offline: Equatable {
        case disk
        /// It wasn't shut down cleanly: its last writes may be missing.
        case unsettled
        /// The same, its memory saved meanwhile.
        case suspended
    }
    private(set) var offline: Offline?
    /// The folders read from its disk, which doesn't change while it's off.
    @ObservationIgnored private var offlineDirs: [String] = []
    /// Status reads in a row that got no answer.
    @ObservationIgnored private var statusMisses = 0
    /// The last listing, to redraw the tree when the status lands.
    @ObservationIgnored private var listings: [String: [(name: String, isDir: Bool)]] = [:]
    /// True until the first listing for the current repo lands.
    private(set) var loading = false
    /// File count cap hit — tree truncated (giant repos).
    private(set) var truncated = false
    var changedOnly = false
    /// True while the pop-out viewer window is showing this model. Keeps the
    /// pane from parking the model when it collapses and keeps its git-status
    /// polling alive — the window follows the pane's selection live.
    var poppedOut = false

    private(set) var selectedPath: String?

    enum Detail {
        case none
        case loading
        case diff(DiffDocument)
        case markdown(String)
        case code(String, language: String?)
        /// An image or a video, shown by `MediaView` from `path` (absolute, on
        /// the machine) through `reader` -- read a chunk at a time, not
        /// through the text preview's 512 KB window.
        case media(path: String, reader: DisplayFileReader)
        case binary
        case tooLarge
        case error(String)
    }
    private(set) var detail: Detail = .none
    /// What the preview shows, in a word (the debug route, tests).
    var detailKind: String {
        switch detail {
        case .none: "none"
        case .loading: "loading"
        case .diff: "diff"
        case .markdown: "markdown"
        case .code: "code"
        case .media: "media"
        case .binary: "binary"
        case .tooLarge: "tooLarge"
        case .error(let m): "error: " + m
        }
    }

    enum DetailMode { case diff, preview }
    private(set) var detailMode: DetailMode = .preview

    /// Injected by the window: runs a command in a profile's guest.
    var execProvider: GuestExecProvider?
    /// The machine's own guarded type (an attached Sidecar's or a remote
    /// server's `/type`), tried before typing step by step over exec.
    var typeProvider: ((Profile.ID, PaneTarget, String) async -> RemoteTypeResult)?

    /// Newest-wins guards: a stale refresh/detail load for a previous repo or
    /// file must not clobber the current one.
    private var refreshGeneration = 0
    private var detailGeneration = 0
    /// A refresh of the folder on show is out (not yet answered). The pane's
    /// 4 s poll skips while one is: a poll that started a fresh refresh
    /// orphaned the slow one in flight — over a fat client, or against a
    /// guest still waking, every answer arrived after the next poll had
    /// bumped the generation, so none was ever applied and the first
    /// listing's spinner never went away.
    @ObservationIgnored private(set) var refreshInFlight = false
    /// "path|mode" the detail currently shows — a poll-driven reload of the
    /// same selection keeps the content up (no spinner flash every 4s).
    private var shownDetailKey: String?

    private static let maxFiles = 20_000
    private static let maxPreviewBytes = 512 * 1024
    private static let maxDiffBytes = 1024 * 1024

    // MARK: Review comments (diff pane → the live agent)

    /// A margin annotation drafted on the diff pane, to be batched to the
    /// coding agent running in the active tab.
    struct ReviewDraft: Identifiable, Equatable {
        let id = UUID()
        var file: String
        var line: Int
        var text: String
    }

    var reviewDrafts: [ReviewDraft] = []
    /// tmux window index of the active tab WHEN its front process is a
    /// coding agent — nil hides the commenting UI. Kept fresh by the pane.
    var agentTabIndex: Int?
    /// That tab's identity (its `@display` / `@worktree` markers), kept
    /// fresh with `agentTabIndex`.
    var agentTabTarget: PaneTarget?
    /// Where the drafts on hand go: the agent tab as it was when the first
    /// one was written (pinned to its window id once resolved) — never
    /// whatever tab took its index since.
    private(set) var reviewTarget: PaneTarget?
    var sendingReview = false

    func addReviewDraft(file: String, line: Int, text: String) {
        if reviewDrafts.isEmpty { pinReviewTarget() }
        reviewDrafts.append(ReviewDraft(file: file, line: line, text: text))
    }

    func removeReviewDraft(_ id: UUID) {
        reviewDrafts.removeAll { $0.id == id }
        if reviewDrafts.isEmpty { reviewTarget = nil }
    }

    /// Fix the drafts' destination to the current agent tab, and resolve
    /// its stable window id in the background.
    private func pinReviewTarget() {
        guard var t = agentTabTarget ?? agentTabIndex.map({ PaneTarget.index($0) }) else {
            reviewTarget = nil
            return
        }
        reviewTarget = t
        guard case .index(let i) = t.ref else { return }
        Task { [weak self] in
            guard let self,
                  let out = try? await self.exec(
                    "tmux display-message -p -t bromure:\(i) '#{window_id}' 2>/dev/null", timeout: 8)
            else { return }
            let id = out.trimmingCharacters(in: .whitespacesAndNewlines)
            // Still the same batch, still unpinned.
            guard PaneTypeGuard.isWindowID(id), !self.reviewDrafts.isEmpty,
                  self.reviewTarget == t else { return }
            t.ref = .windowID(id)
            t.expectWindowID = id
            self.reviewTarget = t
        }
    }

    /// Batch every draft into one feedback message and type it into the
    /// agent tab the drafts were written for. Clears the drafts on success.
    func submitReviewDrafts() async -> Bool {
        guard !reviewDrafts.isEmpty,
              let target = reviewTarget ?? agentTabTarget ?? agentTabIndex.map({ PaneTarget.index($0) })
        else { return false }
        var msg = "Review feedback on your current changes — address each point:"
        for d in reviewDrafts {
            msg += "\n- In \(d.file), line \(d.line): \(d.text)"
        }
        sendingReview = true
        defer { sendingReview = false }
        // Guarded: typed only into that window, still carrying its markers,
        // while an agent holds it (a shell would run the feedback as
        // commands); the drafts stay otherwise.
        // A menu or dialog up in the tab holds it too (`held`), and a type
        // that didn't go through is no success: the drafts stay.
        let out: String?
        if let profileID, let typeProvider, case .output(let o) = await typeProvider(profileID, target, msg) {
            out = o
        } else {
            out = await PaneTypeGuard.runType(target: target, text: msg) { [weak self] in
                try? await self?.exec($0, timeout: PaneTypeGuard.execTimeout)
            }
        }
        guard let out, PaneTypeGuard.typed(in: out) else { return false }
        reviewDrafts.removeAll()
        reviewTarget = nil
        return true
    }

    private func exec(_ command: String, timeout: Int = 30) async throws -> String {
        guard let profileID, let execProvider else {
            throw GuestExecError.vmNotRunning
        }
        return try await execProvider(profileID, command, timeout)
    }

    /// How long a listing may stay unanswered before it's asked for again.
    static let secondAsk: TimeInterval = 6

    /// Run a command that only reads, asked again once when the first request
    /// fails or stays unanswered: one lost on a link that has silently died
    /// would otherwise be waited on for its whole timeout, while a new one
    /// gets through. The first answer counts.
    private func execRead(_ command: String, timeout: Int, again: TimeInterval = secondAsk) async throws -> String {
        let (answers, box) = AsyncStream<Result<String, Error>?>.makeStream()
        func ask() {
            Task {
                do { box.yield(.success(try await exec(command, timeout: timeout))) }
                catch { box.yield(.failure(error)) }
            }
        }
        ask()
        let timer = Task {
            try await Task.sleep(nanoseconds: UInt64(again * 1_000_000_000))
            box.yield(nil)
        }
        defer { timer.cancel() }
        var asked = 1, failed = 0
        for await answer in answers {
            switch answer {
            case .success(let out)?: return out
            case .failure(let error)?:
                failed += 1
                if failed == 2 { throw error }
            case nil: break
            }
            if asked == 1 { asked = 2; ask() }
        }
        throw CancellationError()
    }

    /// Point the pane at the active tab: its folder, and the repo it sits in
    /// when it does. A hand-picked folder ("..", entering one) survives
    /// refreshes and is dropped when the tab's context changes. A nil cwd
    /// empties the pane (also used to park the model while the pane is
    /// closed).
    func setLocation(profileID: Profile.ID?, cwd: String?, repoRoot hint: String?) {
        let contextChanged = profileID != self.profileID || cwd != contextCwd || hint != contextRepo
        if contextChanged { manualRoot = nil }
        contextCwd = cwd
        contextRepo = hint
        let newRoot = manualRoot ?? hint ?? cwd
        guard contextChanged || newRoot != root else { return }
        self.profileID = profileID
        show(newRoot, repoHint: hint)
    }

    /// Compatibility: a repo root as both the folder and the repo.
    func setRepo(profileID: Profile.ID?, root: String?) {
        setLocation(profileID: profileID, cwd: root, repoRoot: root)
    }

    /// Up one folder — all the way to "/" if the user insists.
    func goUp() {
        guard let r = root, r != "/" else { return }
        let parent = (r as NSString).deletingLastPathComponent
        manualRoot = parent.isEmpty ? "/" : parent
        show(manualRoot, repoHint: contextRepo)
    }

    /// Make a folder of the tree the one on show.
    func enter(_ dir: String) {
        guard let r = root else { return }
        manualRoot = (r as NSString).appendingPathComponent(dir)
        show(manualRoot, repoHint: contextRepo)
    }

    func toggleExpanded(_ dir: String) {
        if expandedDirs.contains(dir) {
            expandedDirs.remove(dir)
        } else {
            expandedDirs.insert(dir)
            Task { await refresh() }
        }
    }

    func expand(_ dirs: Set<String>) {
        let new = dirs.subtracting(expandedDirs)
        guard !new.isEmpty else { return }
        expandedDirs.formUnion(new)
        Task { await refresh() }
    }

    private func show(_ newRoot: String?, repoHint: String?) {
        reviewDrafts.removeAll()
        root = newRoot
        repoRoot = newRoot.flatMap { r in
            repoHint.flatMap { r == $0 || r.hasPrefix($0 + "/") ? $0 : nil }
        }
        refreshGeneration += 1   // orphan any in-flight refresh
        detailGeneration += 1
        shownDetailKey = nil
        rootNodes = []
        statuses = [:]
        statusOrigins = [:]
        statusFailed = false
        statusMisses = 0
        offline = nil
        offlineDirs = []
        listings = [:]
        expandedDirs = []
        selectedPath = nil
        detail = .none
        loadError = nil
        truncated = false
        loading = newRoot != nil
        refreshInFlight = false   // the orphaned one's answer no longer counts
        guard newRoot != nil else { return }
        Task { await refresh() }
    }

    /// The periodic re-list: skipped while a refresh is still out, so a slow
    /// link answers instead of being superseded forever.
    func pollRefresh() async {
        guard !refreshInFlight else { return }
        await refresh(polled: true)
    }

    /// Re-list the folder (one level, plus every unfolded folder), then read
    /// the git status of the repositories in play -- safe on a timer. "In
    /// play" = the repo the folder sits in, plus the repo of every unfolded
    /// folder: browsing the home and unfolding a project in it shows that
    /// project's changes. Two round trips: the files show as soon as they're
    /// listed, whatever git takes (or never answers) in a big repository.
    /// Both payloads are base64-wrapped in the guest: filenames are raw
    /// bytes, and one non-UTF-8 name must not poison the channel.
    func refresh(polled: Bool = false) async {
        guard let root else { return }
        refreshGeneration += 1
        let generation = refreshGeneration
        refreshInFlight = true
        defer { if generation == refreshGeneration { refreshInFlight = false } }
        let dirs = [root] + expandedDirs.sorted().map { (root as NSString).appendingPathComponent($0) }
        let repos: [String]
        do {
            let out = try await GuestPriority.$current.withValue(.user) {
                try await execRead(Self.listCommand(root: root, dirs: dirs), timeout: 15)
            }
            guard generation == refreshGeneration, root == self.root else { return }
            let listed = Self.parseListing(out)
            repoRoot = listed.toplevel
            repos = listed.repos
            listings = listed.byDir
        } catch let e as GuestExecError where e.isDown && fileOpProvider != nil {
            guard generation == refreshGeneration else { return }
            if polled, let offline, (offline == .suspended) == e.isSuspended, offlineDirs == dirs { return }
            await readFromDisk(root: root, dirs: dirs, suspended: e.isSuspended, generation: generation)
            return
        } catch {
            guard generation == refreshGeneration else { return }
            loadError = error.localizedDescription
            loading = false
            return
        }
        // The marks of the last status stay until the new one is in.
        rootNodes = builtNodes(root: root)
        truncated = false
        loadError = nil
        loading = false
        offline = nil
        offlineDirs = []

        var sections: [(toplevel: String, porcelain: String)] = []
        do {
            if !repos.isEmpty { sections = Self.parseSections(try await exec(Self.statusCommand(repos: repos))) }
            guard generation == refreshGeneration, root == self.root else { return }
            statusMisses = 0
        } catch {
            guard generation == refreshGeneration, root == self.root else { return }
            // One lost answer keeps the marks; without any, or twice in a
            // row, say they aren't known.
            statusMisses += 1
            if statusMisses < 2, !statuses.isEmpty { return }
            setStatuses([:], [:], root: root)
            statusFailed = true
            return
        }
        let (mapped, origins) = Self.mapStatuses(root: root, sections: sections)
        setStatuses(mapped, origins, root: root)
        statusFailed = Self.statusFailed(in: sections)
        // The selected file's change state may have moved under us (the
        // agent edited it) — re-pull the detail so the diff stays live.
        if selectedPath != nil { await loadDetail() }
    }

    /// The same folders while the VM is off, from its disk: the file
    /// service's `list`, which the host answers then (OfflineFiles).
    private func readFromDisk(root: String, dirs: [String], suspended: Bool, generation: Int) async {
        var byDir: [String: [(name: String, isDir: Bool)]] = [:]
        var unsettled = false, cut = false, failure: String?
        for dir in dirs {
            do {
                let r = try await fileOp(["op": "list", "path": dir, "offline": true])
                unsettled = unsettled || r["unsettled"] as? Bool == true
                cut = cut || r["truncated"] as? Bool == true
                byDir[dir] = (r["entries"] as? [[String: Any]] ?? []).compactMap { e in
                    guard let name = e["name"] as? String, name != ".git" else { return nil }
                    return (name, e["dir"] as? Bool == true)
                }
            } catch {
                // An unfolded folder that's gone only shows empty.
                if dir == root { failure = error.localizedDescription }
            }
            guard generation == refreshGeneration, root == self.root else { return }
            if failure != nil { break }
        }
        loading = false
        let was = offline
        offline = failure == nil ? (suspended ? .suspended : unsettled ? .unsettled : .disk) : nil
        offlineDirs = failure == nil ? dirs : []
        listings = byDir
        statuses = [:]
        statusOrigins = [:]
        statusFailed = false
        statusMisses = 0
        rootNodes = Self.buildTree(root: root, listings: byDir, expanded: expandedDirs, statuses: [:])
        truncated = cut
        loadError = failure
        if was == nil, offline != nil, selectedPath != nil {
            detailMode = .preview
            await loadDetail()
        }
    }

    private func setStatuses(_ mapped: [String: GitFileStatus],
                             _ origins: [String: (repo: String, path: String)], root: String) {
        let changed = mapped != statuses
        statuses = mapped
        statusOrigins = origins
        if changed {
            rootNodes = builtNodes(root: root)
        }
    }

    /// "<toplevel>\003", each folder as "\002<path>\001<type><name>\0…", then
    /// "\003" and the distinct repositories among them, one a line. `find -L`
    /// so a symlinked folder (a shared folder) reads as a folder; .git hidden.
    nonisolated static func listCommand(root: String, dirs: [String]) -> String {
        let listing = dirs.map { d in
            let q = shellQuote(d)
            return "printf '\\002%s\\001' \(q); find -L \(q) -mindepth 1 -maxdepth 1 ! -name .git "
                + "-printf '%y%f\\0' 2>/dev/null"
        }.joined(separator: "; ")
        return "{ t=$(git -C \(shellQuote(root)) rev-parse --show-toplevel 2>/dev/null); printf '%s\\003' \"$t\"; "
            + "\(listing); printf '\\003'; for d in \(dirs.map(shellQuote).joined(separator: " ")); "
            + "do git -C \"$d\" rev-parse --show-toplevel 2>/dev/null; done | sort -u; true; } | base64 -w0"
    }

    /// Per repository: "\002<toplevel>\001<status --porcelain -z>".
    nonisolated static func statusCommand(repos: [String]) -> String {
        "{ for r in \(repos.map(shellQuote).joined(separator: " ")); do printf '\\002%s\\001' \"$r\"; "
            // The repository's own programs never run (RepoGitPrograms).
            // A status that fails says so (a NUL-ended failure entry): its
            // empty output read as "nothing changed" and hid every edit.
            + "\(RepoGitPrograms.off("\"$r\""))git -C \"$r\" status --porcelain -z --ignore-submodules=dirty 2>/dev/null "
            + "|| printf '%s\\0' \(shellQuote(RepoGitPrograms.statusFailedLine)); \(RepoGitPrograms.dirtySubmodules("\"$r\"", nul: true))done; true; } | base64 -w0"
    }

    nonisolated static func parseListing(_ out: String)
        -> (toplevel: String?, byDir: [String: [(name: String, isDir: Bool)]], repos: [String]) {
        let data = Data(base64Encoded: out.filter { !$0.isWhitespace }) ?? Data()
        let parts = data.split(separator: UInt8(0x03), maxSplits: 2, omittingEmptySubsequences: false)
        func text(_ d: Data) -> String {
            String(decoding: d, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let toplevel = parts.first.map(text) ?? ""
        var byDir: [String: [(name: String, isDir: Bool)]] = [:]
        if parts.count > 1 {
            for section in parts[1].split(separator: UInt8(0x02), omittingEmptySubsequences: true) {
                let kv = section.split(separator: UInt8(0x01), maxSplits: 1, omittingEmptySubsequences: false)
                guard let first = kv.first else { continue }
                let entries = kv.count > 1 ? kv[1].split(separator: UInt8(0)) : []
                byDir[String(decoding: first, as: UTF8.self)] = entries.compactMap { e in
                    guard let t = e.first else { return nil }
                    return (String(decoding: e.dropFirst(), as: UTF8.self), t == UInt8(ascii: "d"))
                }
            }
        }
        let repos = parts.count > 2 ? text(parts[2]).split(separator: "\n").map(String.init) : []
        return (toplevel.isEmpty ? nil : toplevel, byDir, repos)
    }

    nonisolated static func parseSections(_ out: String) -> [(toplevel: String, porcelain: String)] {
        let data = Data(base64Encoded: out.filter { !$0.isWhitespace }) ?? Data()
        return data.split(separator: UInt8(0x02), omittingEmptySubsequences: true).compactMap { section in
            let kv = section.split(separator: UInt8(0x01), maxSplits: 1, omittingEmptySubsequences: false)
            guard let first = kv.first else { return nil }
            return (String(decoding: first, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines),
                    kv.count > 1 ? String(decoding: kv[1], as: UTF8.self) : "")
        }
    }

    /// Each repository's statuses (toplevel-relative, as porcelain reports
    /// them) as paths relative to the folder on show: the folder may sit
    /// inside the repository (keep what's under it, strip the way down) or
    /// hold it (prefix the way in). Repositories elsewhere are ignored.
    /// Also where each mapped path came from, for `git diff`.
    static func mapStatuses(root: String, sections: [(toplevel: String, porcelain: String)])
        -> (statuses: [String: GitFileStatus], origins: [String: (repo: String, path: String)]) {
        var statuses: [String: GitFileStatus] = [:]
        var origins: [String: (repo: String, path: String)] = [:]
        let rootPrefix = root.hasSuffix("/") ? root : root + "/"
        for (top, raw) in sections where !top.isEmpty {
            let parsed = parsePorcelain(raw)
            if top == root {
                for (k, v) in parsed { statuses[k] = v; origins[k] = (top, k) }
            } else if root.hasPrefix(top + "/") {
                let prefix = String(root.dropFirst(top.count + 1)) + "/"
                for (k, v) in parsed where k.hasPrefix(prefix) {
                    let rel = String(k.dropFirst(prefix.count))
                    statuses[rel] = v; origins[rel] = (top, k)
                }
            } else if top.hasPrefix(rootPrefix) {
                let prefix = String(top.dropFirst(rootPrefix.count)) + "/"
                for (k, v) in parsed { statuses[prefix + k] = v; origins[prefix + k] = (top, k) }
            }
        }
        return (statuses, origins)
    }

    /// The tree from per-folder listings: folders first, then files, both
    /// alphabetical; a folder carries the "changed inside" dot from the
    /// statuses whether or not it's been unfolded.
    static func buildTree(root: String, listings: [String: [(name: String, isDir: Bool)]],
                          expanded: Set<String>, statuses: [String: GitFileStatus]) -> [FileNode] {
        var dirty = Set<String>()
        for k in statuses.keys {
            var p = k
            while let i = p.lastIndex(of: "/") { p = String(p[..<i]); dirty.insert(p) }
        }
        func nodes(dirAbs: String, rel: String) -> [FileNode] {
            var out: [FileNode] = []
            for e in listings[dirAbs] ?? [] {
                let path = rel.isEmpty ? e.name : rel + "/" + e.name
                let n = FileNode(name: e.name, path: path, isDirectory: e.isDir)
                if e.isDir {
                    n.containsChanges = dirty.contains(path)
                    if expanded.contains(path) {
                        n.children = nodes(dirAbs: (dirAbs as NSString).appendingPathComponent(e.name), rel: path)
                    } else {
                        n.childrenLoaded = false
                    }
                } else {
                    n.status = statuses[path]
                }
                out.append(n)
            }
            out.sort {
                if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
                return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
            return out
        }
        return nodes(dirAbs: root, rel: "")
    }

    // MARK: Transfers (the guest file service)

    /// Reads a file off the machine for the media preview (nil: no file
    /// service here).
    private func mediaReader() -> DisplayFileReader? {
        // Pinned to this machine: a preview's chunks never come from the one
        // selected next (transferOp).
        guard let profileID, let read = transferOp(for: profileID) else { return nil }
        return DisplayFileReader.chunked { op in try? await read(op) }
    }

    private func fileOp(_ op: [String: Any]) async throws -> [String: Any] {
        guard let profileID, let fileOpProvider else { throw GuestExecError.vmNotRunning }
        return try await fileOpProvider(profileID, op)
    }

    /// File ops pinned to the machine a transfer started on. The pane keeps
    /// this model across selections (setLocation), so `fileOp` follows the
    /// current one; a copy's writes, reads and cleanup must not — a failed
    /// upload's `remove` would otherwise hit the same path on the machine
    /// selected since, and closing the pane would strand the partial file.
    private func transferOp(for profileID: Profile.ID) -> FolderUpload.FileOp? {
        guard let fileOpProvider else { return nil }
        // From the disk of a VM that isn't on, as the listing was: also once
        // the pane shows something else, or the VM went off since. A guest
        // that's on takes no notice of it.
        let fromDisk = offline != nil && self.profileID == profileID
        return { [weak self] op in
            var op = op
            if fromDisk || (self?.offline != nil && self?.profileID == profileID) { op["offline"] = true }
            return try await fileOpProvider(profileID, op)
        }
    }

    /// Pull a file (root-relative) into the local cache; returns the local URL.
    func download(_ relPath: String) async throws -> URL {
        guard let pinned = downloader(for: relPath) else { throw CocoaError(.fileNoSuchFile) }
        return try await pinned()
    }

    /// A download of `relPath` pinned now to the machine and folder on show
    /// — its root, its id and its file channel. A drag-out's file is asked
    /// for at the drop, or later still (a promise a receiver fulfils when it
    /// needs it); by then the pane may show another workspace, whose file
    /// at the same path must not be the one delivered. nil: no file service.
    func downloader(for relPath: String) -> (@MainActor () async throws -> URL)? {
        guard let root, let profileID, let op = transferOp(for: profileID) else { return nil }
        let guestPath = (root as NSString).appendingPathComponent(relPath)
        let downloadRoot = self.downloadRoot
        let name = (relPath as NSString).lastPathComponent
        return { [weak self] in
            let local = downloadRoot
                .appendingPathComponent(profileID.uuidString, isDirectory: true)
                .appendingPathComponent(String(guestPath.drop(while: { $0 == "/" })))
            // The guest is untrusted: a crafted name must never steer the write
            // outside the cache root.
            let rootPath = downloadRoot.standardizedFileURL.path
            guard local.standardizedFileURL.path.hasPrefix(rootPath + "/") else {
                throw CocoaError(.fileWriteInvalidFileName)
            }
            try FileManager.default.createDirectory(at: local.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            // Each download fills a file of its own, renamed over the cache
            // entry only once complete: two downloads of one file (a drag and
            // a save, two drags) never write into each other, and a failed
            // one removes only its own partial file — never the copy another
            // has returned (Finding CWE-362).
            let partial = local.deletingLastPathComponent().appendingPathComponent(
                DisplayDownloads.partialName(suffix: "part"))
            let fd = open(partial.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
            guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            // Several chunks in flight (`ChunkedDownload`): one at a time, a
            // remote machine's file came at one chunk per round trip.
            do {
                try await ChunkedDownload.run(
                    chunk: Self.chunkBytes,
                    read: { offset, length in
                        try ChunkedDownload.chunk(fromReply: try await op(
                            ["op": "read", "path": guestPath, "offset": offset, "length": length]))
                    },
                    write: { offset, data in try handle.write(data, at: offset) },
                    progress: { done, _ in
                        self?.transferText = String(
                            format: NSLocalizedString("Copying %@ out… %@", comment: ""),
                            name, ByteCountFormatter.string(fromByteCount: done, countStyle: .file))
                    })
                try handle.close()
                // Atomically in place: a reader of the previous copy keeps it.
                guard rename(partial.path, local.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
            } catch {
                self?.transferText = nil
                try? FileManager.default.removeItem(at: partial)
                throw error
            }
            self?.transferText = nil
            return local
        }
    }

    /// Download, then put a copy in ~/Downloads and show it in the Finder.
    func saveToDownloads(_ relPath: String) {
        Task { @MainActor in
            do {
                let local = try await download(relPath)
                let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
                    ?? FileManager.default.temporaryDirectory
                // Off the main actor, under the first free name the copy itself claims.
                let dst = try await OffMainCopy.copyToFreeName(local, in: downloads)
#if os(macOS)
                FileTransferBridge.quarantine(dst)
                NSWorkspace.shared.activateFileViewerSelecting([dst])
#endif
            } catch {
                loadError = error.localizedDescription
                transferText = nil
            }
        }
    }

    /// Copy files dropped from the Finder into the folder on show (or the
    /// given root-relative folder), folders whole. They go through the app's
    /// queue (`UploadQueue`: two at a time), each with its own row here from
    /// the drop on.
    func receive(_ urls: [URL], into dir: String? = nil) {
        guard let root, canReceive, let profileID, let op = transferOp(for: profileID).map(FolderUpload.waking) else { return }
        let base = dir.map { (root as NSString).appendingPathComponent($0) } ?? root
        for src in urls {
            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: src.path, isDirectory: &isDir)
            let folder = isDir.boolValue
            let dest = (base as NSString).appendingPathComponent(src.lastPathComponent)
            var note: String?
            // iOS: a picked file is readable only inside its scope, which it
            // keeps until its turn has come and gone.
            let scoped = src.startAccessingSecurityScopedResource()
            let item = UploadQueue.shared.add(name: src.lastPathComponent, isDirectory: folder, profileID: profileID, path: dest) { item in
                guard folder else {
                    try await FolderUpload.write(src, to: dest, label: src.lastPathComponent, op: op) { item.report($0) }
                    return
                }
                // A folder travels as one archive (`FolderUpload`).
#if os(macOS)
                let skipped = try await FolderUpload.upload(src, into: dest, op: op) { item.report($0) }
                if skipped > 0 {
                    note = String(format: NSLocalizedString(
                        "%d items in “%@” weren't copied: they point outside the folder or aren't regular files.",
                        comment: "files pane: unsafe entries skipped when unpacking a dropped folder"),
                        skipped, src.lastPathComponent)
                }
#else
                try await Self.copyFolder(src, to: dest, op: op, item: item)
#endif
            } done: { [weak self] why in
                if scoped { src.stopAccessingSecurityScopedResource() }
                guard let self else { return }
                let said = why.flatMap { $0.isEmpty ? nil : $0 } ?? note
                Task { @MainActor in
                    if self.root != nil { await self.refresh() }
                    // After the refresh, which clears the error line.
                    if let said { self.uploadNote = said }
                }
            }
            item.wakes = offline != nil
        }
        uploadNote = nil
        relist()
    }

#if !os(macOS)
    static func copyFolder(_ src: URL, to dest: String, op: @escaping FolderUpload.FileOp, item: UploadItem) async throws {
        _ = try await op(["op": "mkdir", "path": dest])
        for child in try FileManager.default.contentsOfDirectory(at: src, includingPropertiesForKeys: [.isDirectoryKey]) {
            let to = (dest as NSString).appendingPathComponent(child.lastPathComponent)
            if (try? child.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false {
                try await copyFolder(child, to: to, op: op, item: item)
            } else {
                try await FolderUpload.write(child, to: to, label: child.lastPathComponent, op: op) { item.report($0) }
            }
        }
    }
#endif

    /// What the last drop has to say (a copy that failed, items left out):
    /// stays over the refreshes, until dismissed or the next drop.
    var uploadNote: String?

    /// The uploads into the machine on show.
    var uploads: [UploadItem] { UploadQueue.shared.items.filter { $0.profileID == profileID } }

    /// The upload on its way to `relPath`, if any.
    func upload(at relPath: String) -> UploadItem? {
        guard let root, !UploadQueue.shared.items.isEmpty else { return nil }
        let path = (root as NSString).appendingPathComponent(relPath)
        return UploadQueue.shared.items.first { $0.profileID == profileID && $0.path == path }
    }

    /// The listing as the pane shows it: what's being uploaded has its row
    /// already, and the hidden file it fills meanwhile has none.
    static func shown(_ listings: [String: [(name: String, isDir: Bool)]],
                      uploads: [(path: String, isDir: Bool)]) -> [String: [(name: String, isDir: Bool)]] {
        var out = listings.mapValues { $0.filter { !isStagingFile($0.name) } }
        for u in uploads {
            let dir = (u.path as NSString).deletingLastPathComponent, name = (u.path as NSString).lastPathComponent
            guard let there = out[dir], !there.contains(where: { $0.name == name }) else { continue }
            out[dir] = there + [(name, u.isDir)]
        }
        return out
    }
    /// `FolderUpload.write`'s temp file: ".bromure-<UUID>.part".
    static func isStagingFile(_ name: String) -> Bool {
        name.hasPrefix(".bromure-") && name.hasSuffix(".part") && name.utf8.count == 50
    }

    private func builtNodes(root: String) -> [FileNode] {
        Self.buildTree(root: root, listings: Self.shown(listings, uploads: uploads.map { ($0.path, $0.isDirectory) }),
                       expanded: expandedDirs, statuses: statuses)
    }
    /// The rows again, without asking the machine.
    private func relist() {
        guard let root, !listings.isEmpty else { return }
        rootNodes = builtNodes(root: root)
    }

    /// The type a dragged-out file travels as. The receiver names the copy
    /// after the type's preferred extension, which for some types isn't the
    /// file's own — ".yaml" is "yml" to the system, ".jpg" is "jpeg" — and
    /// that renamed the copy. Such a file travels as plain data under its
    /// full name instead; a file whose extension IS the preferred one keeps
    /// its type, so images still drop into image wells.
    nonisolated static func dragType(forFileName name: String) -> UTType {
        let ext = (name as NSString).pathExtension
        guard !ext.isEmpty, let declared = UTType(filenameExtension: ext),
              declared.preferredFilenameExtension?.lowercased() == ext.lowercased()
        else { return .data }
        return declared
    }

    static func nulSeparatedStrings(_ data: Data.SubSequence) -> [String] {
        data.split(separator: UInt8(0)).map { String(decoding: $0, as: UTF8.self) }
    }

    /// `git status --porcelain -z`: entries `XY path` NUL-separated; renames
    /// carry the ORIGINAL path as one extra NUL-separated token.
    /// Whether any repository's status came back as the failure entry.
    nonisolated static func statusFailed(in sections: [(toplevel: String, porcelain: String)]) -> Bool {
        sections.contains { s in
            s.porcelain.split(separator: "\u{0}").contains { $0 == RepoGitPrograms.statusFailedLine }
        }
    }

    static func parsePorcelain(_ raw: String) -> [String: GitFileStatus] {
        var result: [String: GitFileStatus] = [:]
        let tokens = raw.split(separator: "\u{0}", omittingEmptySubsequences: true)
        var i = 0
        while i < tokens.count {
            let entry = tokens[i]
            i += 1
            guard entry.count > 3 else { continue }
            let xy = entry.prefix(2)
            let path = String(entry.dropFirst(3))
            if xy.first == "R" || xy.last == "R" || xy.first == "C" || xy.last == "C" {
                i += 1   // skip the origin-path token
            }
            if let status = GitFileStatus(porcelain: xy) {
                result[path] = status
            }
        }
        return result
    }

    // MARK: Selection + detail (diff / preview)

    /// Diff only means something for tracked changes; untracked/added files
    /// have no HEAD side, so they get the preview.
    var selectionHasDiff: Bool {
        guard let p = selectedPath, let s = statuses[p] else { return false }
        return s != .untracked && s != .added
    }

    func select(_ path: String?) {
        selectedPath = path
        detailMode = {
            guard let path, let s = statuses[path], s != .untracked, s != .added
            else { return .preview }
            return .diff
        }()
        Task { await loadDetail() }
    }

    func setDetailMode(_ mode: DetailMode) {
        guard mode != detailMode else { return }
        detailMode = mode
        Task { await loadDetail() }
    }

    private func loadDetail() async {
        guard let root, let path = selectedPath else {
            detail = .none
            shownDetailKey = nil
            return
        }
        detailGeneration += 1
        let generation = detailGeneration
        let detailKey = "\(path)|\(detailMode)"
        if shownDetailKey != detailKey {
            detail = .loading
            shownDetailKey = detailKey
        }
        let qroot = shellQuote(root)
        let qpath = shellQuote(path)
        do {
            if detailMode == .diff && selectionHasDiff {
                // In the file's own repository — the folder on show may not
                // be one (the home, with the project unfolded in it).
                let (qrepo, qfile) = statusOrigins[path].map { (shellQuote($0.repo), shellQuote($0.path)) }
                    ?? (qroot, qpath)
                // base64 for the same reason as refresh(): the diff body is
                // whatever bytes the file contains.
                let out = try await exec(
                    RepoGitPrograms.off(qrepo)
                    + "git -C \(qrepo) diff HEAD --no-color \(RepoGitPrograms.diffFlags) -- \(qfile) " +
                    "| head -c \(Self.maxDiffBytes) | base64 -w0")
                guard generation == detailGeneration else { return }
                let data = Data(base64Encoded: out.filter { !$0.isWhitespace }) ?? Data()
                detail = .diff(DiffDocument(unifiedDiff: String(decoding: data, as: UTF8.self)))
            } else if statuses[path] == .deleted {
                guard generation == detailGeneration else { return }
                detail = .error("File was deleted — switch to Diff to see what was removed.")
            } else if DisplayMediaKind(path: path) != nil, let reader = mediaReader() {
                // An image or a video: shown, not called binary (or too large
                // at 512 KB). The file's version is in the cache key, so a
                // file the agent rewrites isn't shown as it was.
                let stamp = (try? await exec(Self.mediaStampCommand("\(qroot)/\(qpath)")))?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard generation == detailGeneration else { return }
                var scoped = reader
                scoped.scope = Self.mediaScope(profileID: profileID, stamp: stamp)
                detail = .media(path: (root as NSString).appendingPathComponent(path), reader: scoped)
            } else {
                let data: Data
                if offline != nil {
                    let r = try await fileOp(["op": "read", "path": (root as NSString).appendingPathComponent(path),
                                              "offline": true, "offset": 0, "length": Self.maxPreviewBytes + 1])
                    data = Data(base64Encoded: r["data"] as? String ?? "") ?? Data()
                } else {
                    let out = try await exec(
                        "head -c \(Self.maxPreviewBytes + 1) \(qroot)/\(qpath) | base64 -w0")
                    data = Data(base64Encoded: out.filter { !$0.isWhitespace }) ?? Data()
                }
                guard generation == detailGeneration else { return }
                if data.count > Self.maxPreviewBytes {
                    detail = .tooLarge
                } else if data.prefix(8192).contains(0) {
                    detail = .binary
                } else {
                    let text = String(decoding: data, as: UTF8.self)
                    let ext = (path as NSString).pathExtension.lowercased()
                    if ext == "md" || ext == "markdown" {
                        detail = .markdown(text)
                    } else {
                        detail = .code(text, language: Self.language(forExtension: ext))
                    }
                }
            }
        } catch {
            guard generation == detailGeneration else { return }
            detail = .error(error.localizedDescription)
        }
    }

    /// The version of the file a media preview reads, as `stat` sees it on
    /// the machine: of the file a symlink leads to (-L: the file service
    /// follows links, so a link pointed elsewhere is another picture), its
    /// device and inode (an editor's atomic rename is a new file), its size,
    /// and its modification and change times to the nanosecond (`%y`/`%z`:
    /// a same-size rewrite within the second is still a new version, and the
    /// change time can't be set back with `touch -d`). `quotedPath`: already
    /// shell-quoted.
    nonisolated static func mediaStampCommand(_ quotedPath: String) -> String {
        "stat -L -c '%d %i %s %y %z' \(quotedPath) 2>/dev/null"
    }

    /// The media cache scope for one read of a file at `stamp`. No stamp (the
    /// stat failed): a scope of its own each time, so nothing cached is
    /// taken for the file as it is now -- an empty stamp was one key forever.
    nonisolated static func mediaScope(profileID: UUID?, stamp: String) -> String {
        let version = stamp.isEmpty ? "unversioned-" + UUID().uuidString : stamp
        return "files\u{1}\(profileID?.uuidString ?? "")\u{1}\(version)"
    }

    /// highlight.js language name by file extension; nil → plain text.
    static func language(forExtension ext: String) -> String? {
        switch ext {
        case "swift": "swift"
        case "py": "python"
        case "js", "mjs", "cjs", "jsx": "javascript"
        case "ts", "tsx": "typescript"
        case "rb": "ruby"
        case "rs": "rust"
        case "go": "go"
        case "c", "h": "c"
        case "cpp", "cc", "hpp", "cxx": "cpp"
        case "m", "mm": "objectivec"
        case "java": "java"
        case "kt", "kts": "kotlin"
        case "cs": "csharp"
        case "php": "php"
        case "sh", "bash", "zsh": "bash"
        case "json": "json"
        case "yaml", "yml": "yaml"
        case "toml", "ini", "tf": "ini"
        case "xml", "plist", "sdef", "html", "htm": "xml"
        case "css": "css"
        case "scss", "sass": "scss"
        case "sql": "sql"
        case "diff", "patch": "diff"
        case "dockerfile": "dockerfile"
        case "proto": "protobuf"
        case "lua": "lua"
        case "pl", "pm": "perl"
        case "r": "r"
        case "vim": "vim"
        case "gradle": "gradle"
        case "cmake": "cmake"
        case "make", "mk": "makefile"
        default: nil
        }
    }
}

/// Single-quote a string for POSIX sh: ' → '\''.
private func shellQuote(_ s: String) -> String {
    "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
}
