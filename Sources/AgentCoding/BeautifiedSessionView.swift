import AppKit
import Combine
import CryptoKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Beautified live session (the "looks like Claude Code / Codex desktop" mode)
//
// An optional per-pane view mode that replaces the raw ghostty terminal with a
// native chat-style transcript of the agent running in that tab — reusing the
// same `TranscriptItemView` renderer the plan/run/task windows use — plus a
// composer that types the user's prompt straight into the agent.
//
// The terminal keeps running behind this (both are views of the same tmux
// window), so flipping between the two modes is safe and lossless. Data flows
// through the existing poll-by-exec machinery: the transcript is the agent's
// on-disk JSONL tailed via `guestExec`, and the composer injects keystrokes via
// `CodingTaskEngine.typeCommand` (the same path the fat client and automation
// use). No new guest agent is required.

/// Supplies a beautified session with its live data + input sink. Two concrete
/// providers exist: the local pane (`LocalTranscriptProvider`, runs guest
/// commands over vsock) and the fat client (`RemoteTranscriptProvider`, runs
/// them on the mirrored remote workspace over the tunnel). Keeping the model
/// provider-driven is what lets the exact same view + composer serve both.
@MainActor
protocol BeautifiedTranscriptProvider: AnyObject {
    var accent: Color { get }
    /// The active tmux window index (send-keys target), or nil if not ready.
    func activeTabIndex() -> Int?
    /// Run a guest command in the workspace, returning stdout (nil on failure).
    func execGuest(_ command: String, timeout: Int) async -> String?
    /// Have the machine at the other end of a slow link type a message
    /// itself (`PaneTypeGuard.runType` there): one request instead of one
    /// per typing step. `.unsupported`: type it step by step from here.
    func typeRemotely(_ target: PaneTarget, _ text: String) async -> RemoteTypeResult
    /// Whether the agent is currently working. Cross-agent: bromure already
    /// computes this per tab — Claude via its per-window hooks, every other
    /// agent via MITM request activity — so it drives the "thinking" cue for
    /// all supported agents uniformly.
    func isWorking() -> Bool
    /// Run one native file op (`{op,path,data,…}`) in the workspace guest — the
    /// file-browser data plane. Payloads ride base64 inside JSON (no shell), so
    /// unlike `execGuest` they aren't bound by the kernel's 128 KB per-argv
    /// cap — which a single filled base64 chunk would blow past. nil on failure.
    /// Used to stage dropped files (local: vsock; fat client: the tunnel).
    func guestFileOp(_ op: [String: Any]) async -> [String: Any]?
    /// Identifies this chat's transcript across chat models (a fat client's
    /// host + machine + window), so a chat shown again starts from what was
    /// already downloaded and reads only what's new. nil: no reuse.
    var historyCacheKey: String? { get }
    /// How much history a first read takes, when less than the default suits
    /// (a slow link); "load earlier" fetches the rest. nil: the default.
    var historyBytesHint: Int? { get }
    /// What ties the tab's transcript to its session's own conversation
    /// when the agent's store can't tell by tab (Kimi: the session id the
    /// engine pinned). Empty: the floor and the folder decide.
    func transcriptPin(window: Int) -> TranscriptPin
    /// Where text and keys for the chat in `window` may go: the window's
    /// stable id when known, and the markers it carries (`@display`,
    /// `@worktree`) — re-checked in the guest before every keystroke batch,
    /// so a reused index never takes another session's input.
    func paneTarget(window: Int) -> PaneTarget
    /// Whether the agent in `window` is working; nil when that window isn't
    /// known here (gone, roster not live). Drives delivery of the messages
    /// a chat holds while it's off screen.
    func isWorking(window: Int) -> Bool?
    /// The workspace's shared-folder mounts and how they read
    /// (`GuestSharePaths`). Empty: paths as logged.
    var guestPathNames: [String: String] { get }
    /// The chat went off stage (`true`) or back on: a fat client's reads for
    /// a chat nobody is looking at give way to the one on screen.
    func noteBackground(_ on: Bool)
}

extension BeautifiedTranscriptProvider {
    func noteBackground(_ on: Bool) {}
    func typeRemotely(_ target: PaneTarget, _ text: String) async -> RemoteTypeResult { .unsupported }
    var guestPathNames: [String: String] { [:] }
    var historyCacheKey: String? { nil }
    var historyBytesHint: Int? { nil }
    func transcriptPin(window: Int) -> TranscriptPin { TranscriptPin() }
    func paneTarget(window: Int) -> PaneTarget { .index(window) }
    func isWorking(window: Int) -> Bool? { activeTabIndex() == window ? isWorking() : nil }

    /// `paneTarget(window:)` pinned to the window's stable id — resolved in
    /// the guest when the target doesn't carry one yet. For text typed
    /// later (a held message): by then the index may be another tab's.
    func pinnedTarget(window: Int) async -> PaneTarget {
        var t = paneTarget(window: window)
        guard t.expectWindowID == nil, case .index(let i) = t.ref,
              let out = await execGuest(
                "tmux display-message -p -t bromure:\(i) '#{window_id}' 2>/dev/null", timeout: 8)
        else { return t }
        let id = out.trimmingCharacters(in: .whitespacesAndNewlines)
        guard PaneTypeGuard.isWindowID(id) else { return t }
        t.ref = .windowID(id)
        t.expectWindowID = id
        return t
    }

    /// Type a held message into the agent, guarded — the window's identity
    /// and an agent in front (`PaneTypeGuard`), and no menu open
    /// (`guardedTypeCommand`) — before the text and again before Enter.
    func deliverQueued(_ text: String, target: PaneTarget) async -> ChatQueueStore.Outcome {
        var t = target
        t.foreground = .agent
        let out: String?
        if case .output(let o) = await typeRemotely(t, text) {
            out = o
        } else {
            out = await PaneTypeGuard.runType(target: t, text: text) { await self.execGuest($0, timeout: 20) }
        }
        let outcome = ChatQueueStore.Outcome.of(out)
        if case .refused(let r) = outcome {
            BACDebug.log("beautified", "queued message refused (\(r.rawValue)) — nothing typed")
        }
        return outcome
    }
}

/// Where the host's copy of a transcript file ends: the file path and the
/// offset the next read continues from.
typealias TranscriptCursor = (path: String, offset: Int)

enum TranscriptFetchMode { case tail, earlier }

/// How one transcript read ended (`readTranscript`).
enum TranscriptRead {
    case fetched(TranscriptFetch)
    /// The machine answered: there is no transcript for the tab (yet), or
    /// the tab is gone.
    case none
    /// The machine couldn't be asked, or didn't answer in time.
    case failed
}

/// When an empty chat stops waiting and says what went wrong (`loadIssue`).
/// A populated chat never does: a failed poll there keeps what's on show.
struct TranscriptLoadTracker {
    enum Issue: Equatable {
        /// Reads keep failing (timing out over the link, the machine not
        /// answering).
        case failed
        /// The agent has been working a while and no transcript turns up.
        case notFound
    }
    private(set) var failStreak = 0
    private(set) var missingSince: Date?
    /// Consecutive failed reads before an empty chat says so — each one
    /// already waited out its timeout.
    nonisolated static let failuresBeforeError = 2
    /// How long a working agent may go without a transcript before the
    /// chat says it can't find one (a fresh agent writes its first record
    /// within seconds of the prompt).
    nonisolated static let missingGrace: TimeInterval = 20

    mutating func record(_ read: TranscriptRead, at now: Date, showing: Bool, working: Bool) -> Issue? {
        switch read {
        case .fetched:
            failStreak = 0
            missingSince = nil
            return nil
        case .failed:
            failStreak += 1
            missingSince = nil
            return !showing && failStreak >= Self.failuresBeforeError ? .failed : nil
        case .none:
            failStreak = 0
            guard !showing, working else { missingSince = nil; return nil }
            let since = missingSince ?? now
            missingSince = since
            return now.timeIntervalSince(since) >= Self.missingGrace ? .notFound : nil
        }
    }
}

/// One answer from `CodingTaskEngine.transcriptChunkCommand`.
struct TranscriptFetch {
    let path: String
    /// A pending AskUserQuestion dump (Claude), or empty. Transient: parsed
    /// with the history, never stored in it.
    let pq: Data
    let size: Int
    /// File offsets of `chunk`. `end` is the file offset to continue from —
    /// file bytes, which can exceed `chunk.count` when the transfer dropped
    /// invalid ones.
    let start: Int
    let end: Int
    let chunk: Data
    /// When the tab's agent process started (epoch seconds; 0 unknown):
    /// a turn the transcript left open before then was interrupted.
    var agentStarted: Int = 0

    /// Header = 5 newline-terminated lines (path, pq, size, start, end),
    /// then the bytes. nil for empty output (no transcript file).
    static func parse(_ data: Data) -> TranscriptFetch? {
        var cuts: [Data.Index] = []
        var i = data.startIndex
        while cuts.count < 5, i < data.endIndex, let nl = data[i...].firstIndex(of: 0x0A) {
            cuts.append(nl)
            i = data.index(after: nl)
        }
        guard cuts.count == 5 else { return nil }
        func field(_ k: Int) -> Data {
            let s = k == 0 ? data.startIndex : data.index(after: cuts[k - 1])
            return data[s..<cuts[k]]
        }
        func int(_ k: Int) -> Int? {
            Int(String(decoding: field(k), as: UTF8.self).trimmingCharacters(in: .whitespaces))
        }
        let path = String(decoding: field(0), as: UTF8.self)
        guard !path.isEmpty, let size = int(2), let start = int(3), let end = int(4) else { return nil }
        return TranscriptFetch(path: path, pq: Data(field(1)), size: size, start: start, end: end,
                               chunk: Data(data[data.index(after: cuts[4])...]))
    }
}

extension BeautifiedTranscriptProvider {
    /// The active tab's transcript as raw JSONL bytes. Resolves the tab's cwd
    /// AND a session floor in one guest round-trip, then tails the newest store.
    ///
    /// The floor (`since`) is when the tab's FOREGROUND process started: a
    /// freshly-launched `claude` (or any agent) is a new process, so its start
    /// time excludes the PREVIOUS session's transcript file — otherwise running
    /// `claude` (not `--resume`) showed the prior conversation until the new one
    /// wrote its first turn. Cross-agent (pure process timing). Falls back to 0
    /// (newest overall) if the foreground process can't be determined.
    ///
    /// EXCEPTION — a RESUMED session (`--resume`/`--continue`/`resume`): the
    /// agent reattaches an existing transcript whose file predates this process,
    /// so the process-start floor would hide it until the next turn bumps its
    /// mtime. When the foreground command line looks like a resume, drop the
    /// floor to 0 so the reattached transcript shows immediately.
    func fetchTranscript(known: TranscriptCursor?, mode: TranscriptFetchMode,
                         agent: String?) async -> TranscriptFetch? {
        if case .fetched(let f) = await readTranscript(known: known, mode: mode, agent: agent) { return f }
        return nil
    }

    /// `fetchTranscript`, telling apart "there is no transcript (yet)" from
    /// "the machine couldn't be asked" — a read that failed or timed out.
    /// The chat shows the second as an error with Retry rather than an
    /// empty conversation under an endless thinking cue.
    func readTranscript(known: TranscriptCursor?, mode: TranscriptFetchMode,
                        agent: String?) async -> TranscriptRead {
        guard let idx = activeTabIndex() else { return .none }
        guard let meta = await execGuest(AgentSessionLocator.floorProbeCommand(window: idx), timeout: 8)
        else { return .failed }
        // Switched away while that was on the wire: don't fetch a megabyte or
        // two of conversation for a chat nobody's looking at.
        if Task.isCancelled { return .none }
        guard let probe = AgentSessionLocator.parseFloorProbe(meta) else { return .none }
        let cwd = probe.cwd
        let since = probe.since
        // Kimi keys its store by folder: until the session's own id is
        // pinned, the tab's process names it (`-S`), or the read keeps to a
        // journal no other session owns, begun by this run when it's fresh.
        var pin = transcriptPin(window: idx)
        if agent == "kimi", pin.kimiSession == nil {
            pin = .kimiUnpinned(argsSession: probe.kimiSession, resumed: probe.resumed,
                                since: since, exclude: pin.kimiExclude)
        }
        guard !cwd.isEmpty,
              // Scope to the tab's OWN agent store. Passing nil here probed
              // every store and took the newest write across all of them —
              // so a tab running kimi in the same cwd as an omp tab showed
              // omp's transcript until kimi's file happened to become the
              // newest (the reported "wrong session, then it switches"). A
              // recognized agent reads only that agent's store; an unknown
              // one (e.g. a "bash"-labeled tab) still falls back to the
              // probe-every-store path inside the locator.
              let cmd = CodingTaskEngine.transcriptChunkCommand(
                  guestCwd: cwd, since: since, agent: agent, pinnedWindow: idx,
                  pin: pin,
                  knownPath: known?.path, knownOffset: known?.offset ?? -1,
                  bytes: mode == .earlier ? (historyBytesHint ?? BeautifiedSessionModel.earlierHistoryBytes)
                                          : (historyBytesHint ?? BeautifiedSessionModel.initialHistoryBytes),
                  earlier: mode == .earlier)
        else { return .none }
        guard let out = await execGuest(cmd, timeout: 30) else { return .failed }
        // Empty output: no transcript file for this tab (yet).
        guard var fetch = TranscriptFetch.parse(Data(out.utf8)) else { return .none }
        // The folder's newest was another session's conversation: show (and
        // copy, and count tokens from) nothing rather than its history.
        if AgentSessionEngine.isForeignConversation(path: fetch.path, agent: agent, pin: pin) {
            return .none
        }
        fetch.agentStarted = probe.started
        return .fetched(fetch)
    }

    /// Type `text` into the running agent (base64 → tmux send-keys + Enter).
    /// Guarded in the guest, in the same command as the keystrokes: nothing
    /// is typed unless an agent holds the tab's foreground (a shell would
    /// run the text), and nothing while one of its menus or approval
    /// dialogs is up (`.held` — a digit or Return would answer it).
    @discardableResult
    func send(_ text: String) async -> ChatQueueStore.Outcome {
        guard let idx = activeTabIndex() else { return .refused(.gone) }
        let target = paneTarget(window: idx)
        let out: String?
        if case .output(let o) = await typeRemotely(target, text) {
            out = o
        } else {
            out = await PaneTypeGuard.runType(target: target, text: text) {
                await self.execGuest($0, timeout: 20)
            }
        }
        let outcome = ChatQueueStore.Outcome.of(out)
        switch outcome {
        case .refused(let r): BACDebug.log("beautified", "send refused (\(r.rawValue)) — nothing typed into tab \(idx)")
        case .held: BACDebug.log("beautified", "send held — a menu or dialog is up in tab \(idx)")
        case .failed, .unreachable: BACDebug.log("beautified", "send into tab \(idx) FAILED — not typed")
        case .unconfirmed: BACDebug.log("beautified", "send into tab \(idx): the Enter never took — not delivered")
        case .dropped: BACDebug.log("beautified", "send into tab \(idx): the Enter never took and the box is empty")
        case .typed: break
        }
        return outcome
    }

    /// The active tab's visible terminal — for detecting states the transcript
    /// never records: an auth/subscription error the agent prints (no turn is
    /// written, so the transcript can't tell a stuck "Thinking…" from a dead
    /// session), or a blocking TUI prompt (folder-trust, `/login`) the beautified
    /// view hides. Cross-agent (pure tmux).
    func captureScreen() async -> String? {
        guard let idx = activeTabIndex() else { return nil }
        // `-J` joins wrapped lines, so a soft-wrapped `/login` OAuth URL comes
        // back whole (it's one logical line the terminal split to fit the pane).
        return await execGuest("tmux capture-pane -p -J -t bromure:\(idx) 2>/dev/null", timeout: 8)
    }

    /// Press a sequence of tmux key names into the active tab (e.g. Down, Enter
    /// to pick "Yes, I trust this folder", or a digit to choose a login method).
    /// Named keys only, with a beat so the TUI's debounce doesn't swallow them.
    func pressKeys(_ keys: [String]) async {
        guard let idx = activeTabIndex(), !keys.isEmpty else { return }
        let cmd = PaneTypeGuard.keysCommand(target: paneTarget(window: idx), keys: keys)
        guard !cmd.isEmpty else { return }
        _ = await execGuest(cmd, timeout: 15)
    }

    /// Type a literal string then Enter into the active tab — for a raw TUI
    /// field like `/login`'s "Paste code here >", not the chat composer.
    func typeText(_ text: String) async {
        guard let idx = activeTabIndex() else { return }
        _ = await execGuest(
            PaneTypeGuard.prelude(paneTarget(window: idx))
            + "if _bg; then \(PaneTypeGuard.literalSend(text)) && sleep 0.3 && _bg && tmux send-keys -t \"$_bt\" Enter; fi",
            timeout: 15)
    }

    /// Write dropped/attached files into the guest at deterministic paths and
    /// return the guest paths written (for the message text + thumbnails). Does
    /// NOT type anything — the model composes and sends the message. Local and
    /// fat client share this; only `guestFileOp` differs (vsock vs. tunnel).
    ///
    /// Uses the file-op write plane, NOT `execGuest` base64: a shell
    /// `printf %s '<b64>'` passes the chunk as one argv, and the guest runs the
    /// command as a single argv string — so a chunk over the kernel's 128 KB
    /// per-argv-string cap fails with E2BIG and the file never lands (the drop's
    /// path was referenced but the bytes were missing). File ops carry base64
    /// inside JSON, so they clear the cap and upload each file in a few large
    /// requests instead of many small exec round-trips over the tunnel.
    func stage(_ files: [DroppedFile]) async -> [String] {
        var paths: [String] = []
        // The write op opens the path directly (no mkdir), so ensure the
        // staging dir exists first; bail if we can't even create it.
        guard await guestFileOp(["op": "mkdir", "path": GuestDrop.baseDir]) != nil
        else { return paths }
        for (n, f) in files.enumerated() {
            let path = GuestDrop.path(index: n, name: f.name)
            #if os(macOS)
            if let folder = f.folder {
                // The folder's contents at `path` (see `FolderUpload`).
                let op: FolderUpload.FileOp = { [self] op in
                    guard let r = await self.guestFileOp(op) else { throw CocoaError(.fileWriteUnknown) }
                    return r
                }
                if (try? await FolderUpload.upload(folder, into: path, op: op)) != nil { paths.append(path) }
                continue
            }
            #endif
            var ok = true
            for op in GuestDrop.writeOps(guestPath: path, data: f.data) {
                if await guestFileOp(op) == nil { ok = false; break }
            }
            if ok { paths.append(path) }
        }
        return paths
    }
}

/// Builds the guest-side commands to stage a dropped file and the message that
/// references it to the agent.
enum GuestDrop {
    /// Fixed staging dir. Absolute (no `$HOME` resolution needed), so the guest
    /// paths are deterministic on the host — which lets the drop echo them and
    /// render thumbnails against the same paths the real transcript will show.
    /// Inside the home image, so a drop outlives a reboot of the machine and a
    /// turn that references it can still be read back later.
    static let baseDir = "/home/ubuntu/.bromure/drops"
    /// Where drops landed before they moved into the home: still recognized
    /// in old turns (the files themselves are gone with the reboot).
    static let legacyBaseDir = "/tmp/bromure-drops"
    /// What a dropped file's name is prefixed with per send, so two sends of
    /// "photo.png" never share a path — the thumbnail of an old turn must not
    /// turn into the newest drop's picture.
    static func stamp(now: Date = Date()) -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        return fmt.string(from: now) + "-" + String(UUID().uuidString.prefix(4)).lowercased()
    }
    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "tiff", "tif", "bmp",
    ]
    /// A drop path as staged (`baseDir/<leaf>`), whatever home the turn
    /// shows it under: a native Mac's agent reads `/Users/<you>/.bromure/
    /// drops/<leaf>` (Bromure Sidecar maps the Linux home to the real one).
    static func canonical(_ path: String) -> String {
        guard !path.hasPrefix(baseDir + "/"), let r = path.range(of: "/.bromure/drops/"),
              path.hasPrefix("/") else { return path }
        return baseDir + "/" + path[r.upperBound...]
    }

    /// The drop paths in a turn's text that name images, in order.
    static func imagePaths(in text: String) -> [String] {
        var out: [String] = []
        for tok in text.split(whereSeparator: { $0.isWhitespace }) {
            let path = String(tok)
            guard path.hasPrefix(baseDir + "/") || path.hasPrefix(legacyBaseDir + "/")
                    || (path.hasPrefix("/") && path.contains("/.bromure/drops/")),
                  imageExtensions.contains((path as NSString).pathExtension.lowercased()),
                  !out.contains(path) else { continue }
            out.append(path)
        }
        return out
    }
    /// Raw bytes per file-op write request — base64 of a chunk stays under the
    /// guest's ~10 MB request cap. (A file-op payload rides base64 inside JSON,
    /// so unlike a shell `printf` it isn't bound by the kernel's 128 KB
    /// per-argv-string cap, which a single filled chunk would blow past.)
    private static let writeChunk = 6 * 1024 * 1024

    /// A safe path component: everything outside `[A-Za-z0-9._-]` (plus unicode
    /// letters/digits) becomes `_`, so the name carries no shell metacharacters
    /// or path separators. `/` is already mapped to `_` (no traversal possible),
    /// and any `..` is collapsed as well so a leaf can never be a parent ref —
    /// a dropped name like `../../etc/passwd` becomes a single inert filename.
    static func safeName(_ name: String) -> String {
        var safe = String(name.map { c in
            (c.isLetter || c.isNumber || c == "." || c == "-" || c == "_") ? c : "_"
        })
        while safe.contains("..") { safe = safe.replacingOccurrences(of: "..", with: "_") }
        return (safe.isEmpty || safe == ".") ? "file" : String(safe.prefix(120))
    }

    /// The deterministic absolute guest path for the drop at `index`. Index
    /// prefix avoids collisions when two files sanitize alike. `safeName`
    /// guarantees the leaf has no `/` or `..`, so the result is always a direct
    /// child of `baseDir` — no path traversal.
    static func path(index: Int, name: String) -> String {
        let leaf = "\(index)_\(safeName(name))"
        precondition(!leaf.contains("/") && !leaf.contains(".."), "unsafe drop leaf")
        return "\(baseDir)/\(leaf)"
    }

    /// The file-op sequence writing `data` to `guestPath`: a truncating first
    /// write (`append:false`) then appends, chunked so each request's base64
    /// clears the guest's request cap. Empty data yields one truncating write
    /// (creates an empty file). The parent dir is created once by `stage`.
    /// `staged`: an upload's staging file, created owner-only (CWE-200).
    static func writeOps(guestPath: String, data: Data, staged: Bool = false) -> [[String: Any]] {
        var ops: [[String: Any]] = []
        var offset = 0
        var first = true
        repeat {
            let end = min(offset + writeChunk, data.count)
            let piece = data.subdata(in: offset..<end)
            var w: [String: Any] = ["op": "write", "path": guestPath,
                                    "data": piece.base64EncodedString(), "append": !first]
            if staged && first { w["staged"] = true }
            ops.append(w)
            offset = end
            first = false
        } while offset < data.count
        return ops
    }

}

/// The pictures this Mac uploaded, kept by their guest path, so a turn
/// that references one shows its thumbnail after a remount or a relaunch.
/// The record of record: the machine's copy is never read back (the agent
/// may have changed it), and a turn sent from elsewhere shows none. Paths
/// carry a per-send stamp, so a path names one picture for good.
enum DropImageStore {
    private static let dir: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("BromureAC/drop-images", isDirectory: true)
    }()

    private static func file(for path: String) -> URL {
        let digest = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
        return dir.appendingPathComponent(digest)
    }

    static func load(_ path: String) -> Data? { try? Data(contentsOf: file(for: path)) }

    static func store(_ data: Data, for path: String) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: file(for: path), options: .atomic)
    }
}

/// Reconciles the raw `isWorking()` signal with a user interrupt. A plain Esc
/// doesn't reliably fire Claude's `Stop` hook, so after a Stop the hook-derived
/// `isWorking()` can stay stuck `true` — which would make the "Thinking…" cue
/// spring back the moment the poll re-applied it. Once interrupted, the gate
/// reports NOT working (whatever the raw signal says) until the agent finally
/// reports idle on its own, or the user sends a new message.
struct WorkingGate {
    private(set) var interrupted = false
    /// Turns started (a send, a held message typed in): what a Stop's delayed
    /// second press checks, so it never lands on a turn begun after the Stop.
    private(set) var turns = 0

    /// User hit Stop/Esc — suppress "working" until reality catches up.
    mutating func interrupt() { interrupted = true }
    /// User sent a new message — a fresh turn supersedes the stop.
    mutating func userSent() { interrupted = false; turns &+= 1 }
    /// The composer's send, under way: the cue shows at once, but no turn
    /// counts until it is typed in (`turnStarted`). A send that fails, or is
    /// held, starts none, and a Stop's reclaim of omp's queue still applies.
    mutating func userSending() { interrupted = false }
    /// The composer's send was typed in: a turn begun.
    mutating func turnStarted() { turns &+= 1 }

    /// Still the turn a Stop at `turn` stopped: none started since.
    func sameTurn(as turn: Int) -> Bool { turns == turn }

    /// The effective working state for a raw `isWorking()` reading. While
    /// interrupted it stays `false`; the first idle reading releases the latch
    /// (reality agreed with the stop) so later turns show normally.
    mutating func effective(_ raw: Bool) -> Bool {
        if interrupted {
            if raw { return false }
            interrupted = false
        }
        return raw
    }
}

/// A message sent while the agent was busy (see `queued`).
struct QueuedMessage: Identifiable, Equatable, Codable {
    var id = UUID()
    var text: String
    var queuedAt = Date()
    /// Bromure holds it: the agent's queue can't be edited, so it's typed in
    /// when the turn ends. Otherwise it sits in the agent's own queue.
    var held: Bool
    /// The agent's own queue can give it back (Edit); a held one always can.
    var editable: Bool
    /// User turns in the transcript when it was queued.
    var baseline: Int
    /// Where the transcript file ended when it was queued: its delivery is
    /// looked for in what was written after.
    var path: String?
    var offset: Int = 0
    /// Where a held one is typed: the chat's window as it was when queued
    /// (its stable id and markers) — never whatever tab has its index by
    /// the time the agent is free.
    var target: PaneTarget?
    /// Why it couldn't be typed (shown on its row); nil while it waits.
    var failure: String?
    /// Being typed right now.
    var sending = false
    /// Held because the agent is asking the user something (a picker, an
    /// approval dialog): typing would answer it. Delivered once it closes.
    /// Optional so a queue saved before it existed still decodes.
    var awaitingAnswer: Bool? = nil
    var waitingOnDialog: Bool { awaitingAnswer == true }
    /// The session it was written in, when known: its paused view lists
    /// it, and the chat the session comes back in (maybe another tab)
    /// takes it over.
    var sessionID: UUID? = nil
    /// A held one Bromure typed in: the agent has it (maybe in its own
    /// queue — Kimi's "ctrl-s to steer"), the transcript doesn't yet. Shown
    /// until it lands as a turn. Optional so an older saved queue decodes.
    var delivered: Bool? = nil
    var isDelivered: Bool { delivered == true }
    /// Typed straight into the agent's own queue when it was sent. Apart from
    /// `delivered`: this one can still be recalled from the agent's queue, and
    /// is never typed again if it seems lost.
    var handedOver: Bool?
    /// The agent has it: only its own turn is left to come. Nothing should say
    /// it's still waiting to be sent. Never while held: taken back (omp's Esc)
    /// or found lost, it's waiting on Bromure again, whatever happened before.
    var agentHasIt: Bool { !held && (isDelivered || handedOver == true) }
    /// When the agent got it (typed in by Bromure, or handed to its own
    /// queue). Optional so an older saved queue decodes.
    var deliveredAt: Date? = nil
    /// How long a delivered row stays on the strip at most: the transcript
    /// doesn't always show the turn in a form the chat recognizes while the
    /// agent keeps working, and the row stayed for good ("Delivered — queued
    /// by …" until the user switched sessions).
    static let deliveredShownFor: TimeInterval = 30
    /// Delivered long enough ago to leave the strip (`deliveredShownFor`).
    func deliveredExpired(at now: Date) -> Bool {
        guard agentHasIt, let at = deliveredAt else { return false }
        return now.timeIntervalSince(at) >= Self.deliveredShownFor
    }
    /// The row offers Edit: never once the agent has it (it's the agent's
    /// now; editing would send it a second time).
    func offersEdit(alwaysEditable: Bool) -> Bool {
        guard !sending else { return false }
        if failure != nil { return true }
        if agentHasIt { return false }
        return editable || alwaysEditable
    }
    /// Times Bromure typed it in without the agent ever taking it (typed as
    /// a dialog closed, into a screen still redrawing): put back on hold
    /// once, then shown as not delivered — never silently dropped.
    var redeliveries: Int? = nil
}

/// What each agent does with a message submitted while it's busy, measured
/// on each TUI (claude 2.1, codex 0.153, kimi 0.41, grok 1.0, omp 18.1):
/// - claude: queues it and takes it in at the next tool boundary (steer);
///   ↑ on an empty input pulls ALL queued messages back into the box.
/// - omp: steers it in almost at once; Alt+↑ restores all queued ones.
/// - codex: steers it in after the next tool call (seconds); an Enter-steer
///   can't be recalled.
/// - kimi, grok: queue it as a follow-up for after the turn, recallable only
///   one at a time (kimi) or through a selection mode (grok) — the same
///   timing as holding it here, which is fully editable, so they're held.
enum AgentQueueSupport {
    enum Mode: Equatable {
        /// Into the agent's own queue at once. `recall`: the key (tmux name)
        /// that pulls its whole queue back into the input box; nil = it can't.
        case native(recall: String?)
        /// Held by Bromure, typed in when the agent is idle.
        case held
    }

    static func mode(for agent: String?) -> Mode {
        switch agent {
        case "claude": return .native(recall: "Up")
        case "omp":    return .native(recall: "M-Up")
        case "codex":  return .native(recall: nil)
        default:       return .held
        }
    }

    /// Whether Esc puts the agent's queue back into its input box, unsent
    /// (omp's `restoreQueuedMessagesToEditor`).
    static func escapeRestoresQueue(_ agent: String?) -> Bool { agent == "omp" }
}

/// Drives one beautified view: polls its provider for the live transcript and
/// relays composer input. `@MainActor` — it only touches provider calls (main-
/// actor) and SwiftUI state.
/// What's typed (and attached) in a chat's composer but not sent, kept
/// apart from the chat's model: a session switch builds a fresh model, and
/// the draft used to go with the old one.
@MainActor
enum ComposerDrafts {
    struct Draft { var text = ""; var attachments: [DroppedFile] = [] }
    private static var drafts: [String: Draft] = [:]
    static subscript(key: String) -> Draft {
        get { drafts[key] ?? Draft() }
        set {
            if newValue.text.isEmpty && newValue.attachments.isEmpty { drafts[key] = nil }
            else { drafts[key] = newValue }
        }
    }
}

@MainActor
final class BeautifiedSessionModel: ObservableObject {
    @Published var items: [TranscriptItem] = []
    /// Long messages of yours opened in full (item ids; see
    /// `TranscriptRow.userCollapses`). Kept here so a remount of the chat
    /// (a layout switch, a zoom) doesn't fold them again.
    @Published var expandedMessages: Set<Int> = []
    /// What's typed in the composer. Kept in its own observable (`composer`),
    /// NOT published by the model: every model change re-renders the whole
    /// chat, transcript included. Setting this replaces what the field shows
    /// (a send clearing it, a command completed, a draft brought back).
    var composerText: String {
        get { composer.text }
        set {
            composer.replace(newValue)
            if let draftKey { ComposerDrafts[draftKey].text = newValue }
        }
    }
    let composer = ComposerTextStore()

    /// The field reports what was typed: it already shows it, so nothing needs
    /// redrawing unless what's derived from the text changed (`ComposerTextStore`).
    func composerTyped(_ text: String) {
        let previous = composer.text
        composer.typed(text)
        if let draftKey { ComposerDrafts[draftKey].text = text }
        // A file dropped on the field arrives as its path. A key typed can't be
        // one, and telling needs a round trip to the pasteboard daemon per key.
        guard ComposerText.mayBeDrop(from: previous, to: text) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.composer.text == text else { return }
            let (rest, files) = DroppedFile.absorbHostPaths(in: text)
            guard !files.isEmpty else { return }
            self.drop(files)
            self.composerText = rest
        }
    }
    /// Where this chat's unsent draft is kept (`ComposerDrafts`): the machine
    /// and tab it's for. Setting it brings the draft back.
    var draftKey: String? {
        didSet {
            guard draftKey != oldValue else { return }
            // The queue follows the same key until the session is known
            // (`ChatQueueStore`; then it's keyed by the session).
            rekeyQueue()
            guard let draftKey else { return }
            let d = ComposerDrafts[draftKey]
            composerText = d.text
            pendingAttachments = d.attachments
        }
    }
    @Published var sending = false
    /// True until the first transcript fetch resolves — drives the placeholder.
    @Published var loading = true
    /// Why no conversation is on show, when reading it went wrong: an error
    /// row with Retry instead of an empty chat under an endless thinking
    /// cue (a long session over a slow tunnel, a machine that stopped
    /// answering, a transcript the lookup can't find). nil once anything
    /// shows.
    @Published private(set) var loadIssue: TranscriptLoadTracker.Issue?
    private var loadTracker = TranscriptLoadTracker()
    /// The transcript file's size as last read: "n of m MB" while history
    /// loads.
    @Published private(set) var transcriptFileSize = 0
    /// The live "working" cue shows — not over an empty chat that is
    /// showing why its conversation couldn't be read.
    var showsLiveCue: Bool { working && !(items.isEmpty && loadIssue != nil) }
    /// Bumped on every transcript mutation (poll replace + optimistic append),
    /// so the view scrolls to the tail even when the last item mutates in place
    /// (assistant streaming) without changing the item count.
    @Published var revision = 0
    /// The agent is actively working — drives the "thinking" cue. Set
    /// optimistically the instant a prompt is sent, then reconciled each poll
    /// from the per-tab agent status (hooks for Claude, MITM for the rest).
    @Published var working = false
    /// A detected agent failure the transcript never recorded — most importantly
    /// an invalid subscription / auth error, which the agent prints to its
    /// terminal but writes no turn for, leaving the view stuck on "Thinking…".
    /// When set it replaces the cue with a failure card and forces `working`
    /// false; cleared when the transcript makes progress or the user sends again.
    @Published var failure: SessionFailure? {
        didSet { if failure != oldValue { failureChanged?(failure) } }
    }
    /// The failure card came up (or went away): the session's status
    /// follows it — an agent retrying under an error card (omp on a 502)
    /// read "Working" in the header and the sidebar for minutes.
    var failureChanged: ((SessionFailure?) -> Void)?
    /// A blocking TUI prompt the agent is showing in its terminal that the
    /// beautified view otherwise hides — a folder-trust dialog or a `/login`
    /// flow. Surfaced so the user isn't left staring at a silent view while the
    /// agent waits for a keypress they can't see (the reported desync).
    @Published var prompt: TerminalPrompt?
    /// When the current working spell began — drives the elapsed time on the
    /// cue, so a long turn reads as intentional and a hung one shows its age.
    @Published var workingSince: Date?
    /// Messages sent while the agent was busy, not yet in the transcript.
    /// The TUI queues them itself (they only land in the transcript when the
    /// turn gets to them), so the plain echo aged out and they vanished.
    /// A mirror of this chat's list in `queueStore`, which outlives the
    /// model (a session switch rebuilds it) and keeps delivering the held
    /// ones while the chat is off screen. Changed only through the store.
    @Published private(set) var queued: [QueuedMessage] = []
    /// Where the queue lives (tests pass their own).
    var queueStore: ChatQueueStore = .shared {
        didSet {
            guard queueStore !== oldValue else { return }
            if queueAttached, let k = attachedQueueKey {
                oldValue.detach(k, owner: self); queueAttached = false; attachQueue()
            }
            bindQueue()
        }
    }
    /// A chat with no draft key (demo, bench) still queues, in memory only.
    private let anonymousQueueKey = ChatQueueStore.ephemeralPrefix + UUID().uuidString
    /// Keyed by the session once it's known (a new session reusing the
    /// tab must never see — let alone get — the last one's held messages),
    /// by the tab until then.
    var queueKey: String { boundSession.map(ChatQueueStore.sessionKey) ?? draftKey ?? anonymousQueueKey }
    /// The session this chat's queue is keyed by (`queueKey`).
    private(set) var boundSession: UUID? {
        didSet { if boundSession != oldValue { rekeyQueue() } }
    }
    /// The key the chat is registered under with the store.
    private var attachedQueueKey: String?
    /// When this chat opened: an unattributed message queued since is its.
    private let chatSince = Date()
    private var queueSub: AnyCancellable?
    /// Registered with the store as a chat showing `queueKey` (between
    /// `start` and `stop`).
    private var queueAttached = false
    /// The window the store's driver was made for (nil until known).
    private var queueDriverWindow: Int?
    /// Since when the agent has been idle (nil while working).
    private var idleSince: Date?
    /// The dialog seen open at the last check, and when one last closed: a
    /// held message waits for the agent's screen to settle after it (Codex
    /// redraws its whole TUI after its update prompt; text typed in that
    /// moment was lost, and the queue emptied with no turn).
    private var dialogWasOpen = false
    private var dialogClosedAt: Date?
    /// How long after a dialog closes before a held message is typed.
    static let settleAfterDialog: TimeInterval = 4

    /// Dropped image bytes keyed by their (deterministic) guest path, so the
    /// view can render a thumbnail wherever that path appears in the transcript
    /// — persisting across polls (the real user turn carries the same path).
    /// Filled by a send, else from this Mac's record of what it uploaded
    /// (`ensureDropImages`); never read back from the machine, whose copy
    /// the agent may have changed.
    @Published var imagesByPath: [String: Data] = [:]

    /// The delegations this session is part of — the panel above the
    /// composer. nil where the window keeps no such records (a bare tab).
    var delegationStore: DelegationStore?
    var sessionStore: AgentSessionStore?
    /// The session this chat is, as of now (a tab binds to its record a
    /// beat after launch).
    var currentSession: (() -> AgentSession?)? { didSet { bindQueue() } }
    /// The session's conversation as last copied to this Mac (the engine's
    /// `SessionTranscriptCache`, a mirror's last download): shown the moment
    /// the chat mounts, until its first read of the live file lands.
    var cachedTranscript: ((UUID) async -> Data?)?
    /// Put another session on stage (the other end of a delegation).
    var openSession: ((UUID) -> Void)?
    /// The board task this chat's session works on, when it is one: its
    /// opening brief (shown at the top of the chat) and the board's own
    /// "Restart Session" (the failure card offers it, as the card does).
    var boardTask: (() -> BoardTaskLink?)?
    /// The user answers a delegate's question on the agent's behalf:
    /// (delegation, ask, text). nil = read-only (a mirror).
    var answerDelegation: ((UUID, UUID, String) -> Void)?
    /// A workspace's name, for the panel (a delegate elsewhere).
    var workspaceName: ((UUID) -> String)?
    /// The sessions the composer's "@" palette can complete to — the
    /// nicknamed ones as they are, the rest with the name they'd get.
    var peerMentions: (() -> [PeerMention])?
    /// Give a session the nickname the palette proposed, as it's picked.
    var assignNickname: ((UUID, String) -> Void)?
    /// Requests this session made to sessions on other hosts (their records
    /// live there), with the host's name, for the panel.
    var remoteDelegations: (() -> [(Delegation, String)])?

    var accent: Color { provider.accent }

    /// The agent's slash commands for the "/" palette: built-ins at once,
    /// the user's own (custom commands, skills) once read from the guest.
    @Published var slashCommands: [SlashCommand] = []

    // MARK: Scratch terminal (/term)

    /// This session's scratch terminal — a shell of its own in the session's
    /// folder, on the same machine — created on first use (nil: this chat
    /// can't have one). Hiding it keeps it running.
    var scratchTerminal: (() -> NSView?)?
    /// The guest tmux session behind it (to end it for good).
    var scratchSessionName: String?
    /// The drawer is up.
    @Published var terminalShown = false
    /// A shell is running for it (shown or hidden).
    @Published var terminalAlive = false
    var canOpenTerminal: Bool { scratchTerminal != nil }

    /// What the "/" palette lists: Bromure's own commands, then the agent's.
    var paletteSlashCommands: [SlashCommand] {
        (canOpenTerminal ? [Self.termCommand] : []) + slashCommands
    }
    static let termCommand = SlashCommand(
        name: "term",
        description: NSLocalizedString("Open a terminal here, in this session's folder", comment: "slash palette"),
        source: .bromure, tag: "Bromure")
    static func isTerminalCommand(_ text: String) -> Bool {
        ["/term", "/terminal"].contains(text.lowercased())
    }

    func showTerminal() {
        guard canOpenTerminal else { return }
        terminalAlive = true
        terminalShown = true
    }

    func hideTerminal() { terminalShown = false }

    func toggleTerminal() { terminalShown ? hideTerminal() : showTerminal() }

    /// End the shell: its tmux session goes, the surface follows.
    func closeTerminal() {
        terminalShown = false
        terminalAlive = false
        guard let name = scratchSessionName else { return }
        let q = "'" + name.replacingOccurrences(of: "'", with: "'\\''") + "'"
        Task { [provider] in _ = await provider.execGuest("tmux kill-session -t \(q) 2>/dev/null; true", timeout: 10) }
    }

    /// The shell ended on its own (`exit`): fold the drawer away.
    func scratchTerminalEnded() {
        terminalShown = false
        terminalAlive = false
    }
    @Published var agentDisplayName: String = ""
    /// Every transcript read is handed here too (the session's local copy,
    /// readable once the machine sleeps).
    var transcriptSink: ((Data) -> Void)?

    /// The agent kind behind this tab ("claude", "codex", …), from the slash
    /// command load — decides which account a sign-in card offers.
    @Published var agentKind: String?
    /// A sign-in the host runs for this tab (a throwaway machine does the
    /// OAuth; the credential stays on the host): the pane wires it, the card
    /// shows its events. nil when this window can't offer it.
    var hostSignIn: ((SubscriptionProvider, @escaping (HostSignInEvent) -> Void) -> Void)?
    /// After a successful host sign-in: push the stand-in key into the
    /// workspace and start the agent again on it.
    var relaunchAfterSignIn: (() -> Void)?
    /// Agents with no account to sign into (Oh My Pi): where a model
    /// provider is added.
    var openProviderSettings: (() -> Void)?
    /// The tab shows (or stopped showing) a sign-in screen — the sidebar
    /// reflects it.
    var loginPromptChanged: ((Bool) -> Void)?
    /// The tab shows (or stopped showing) a dialog waiting on the user — a
    /// picker, a checklist, a trust question: the sidebar says so.
    var dialogPromptChanged: ((Bool) -> Void)?

    /// A prompt that waits on the user's answer (sign-in has its own state).
    static func isDialog(_ p: TerminalPrompt?) -> Bool {
        switch p?.kind {
        case .picker?, .checklist?, .trust?: return true
        default: return false
        }
    }
    /// The agent's transcript now ends on a refused turn (auth, quota…).
    /// Codex fires no hook for a failed turn — only the prompt's — so its
    /// tab would read "working" forever; the host turns this into "needs you".
    /// Fired for every new one (an agent may retry and fail again).
    var recordedFailureAppeared: (() -> Void)?
    /// What the host sign-in is doing right now, for the card. nil = idle.
    @Published var hostSignInStatus: String?
    /// Why the last host sign-in didn't land, shown in the card under the
    /// button until the next attempt.
    @Published var hostSignInError: String?
    /// The attached machine (Bromure Sidecar) this tab runs on: its sign-in
    /// happens there, unsandboxed — the card says so. nil for a VM.
    var hostSignInMachine: String?
    /// A machine sign-in's link and code, while it waits for the user.
    @Published var hostSignInDevice: HostSignInDevice?
    /// Claude's paste-back code, and giving up, for a machine sign-in.
    var submitHostSignInCode: ((String) -> Void)?
    var cancelHostSignIn: (() -> Void)?

    /// "Claude", "ChatGPT", "Grok", "Kimi" — the account, not the tool.
    var signInAccountName: String {
        signInProvider?.displayName ?? (agentDisplayName.isEmpty ? "Claude" : agentDisplayName)
    }

    var signInProvider: SubscriptionProvider? {
        agentKind.flatMap { SubscriptionProvider(rawValue: $0) }
    }

    /// The card's "Sign in…": run the account sign-in on the host and, once
    /// the credential is stored, restart the agent on the stand-in key. The
    /// login card stays up (pinned against the scan) while this runs.
    func startHostSignIn() {
        guard let provider = signInProvider, let hostSignIn, hostSignInStatus == nil else { return }
        if prompt?.kind != .login {
            withAnimation(.easeOut(duration: 0.2)) { prompt = TerminalPrompt(kind: .login); failure = nil }
        }
        hostSignInStatus = NSLocalizedString("Starting the sign-in…", comment: "sign-in")
        hostSignInError = nil
        hostSignIn(provider) { [weak self] event in
            Task { @MainActor in
                guard let self else { return }
                switch event {
                case .status(let text):
                    self.hostSignInStatus = text
                case .device(let d):
                    self.hostSignInDevice = d
                    self.hostSignInStatus = NSLocalizedString("Waiting for you to approve…", comment: "sign-in")
                case .finished(let ok, let message):
                    self.hostSignInDevice = nil
                    if ok {
                        self.settleRecordedFailure()
                        self.hostSignInStatus = String(format: NSLocalizedString(
                            "Signed in. Starting %@ again…", comment: "sign-in"), self.agentDisplayName)
                        self.relaunchAfterSignIn?()
                    } else {
                        self.hostSignInStatus = nil
                        self.hostSignInError = message ?? NSLocalizedString(
                            "The sign-in didn't complete. You can try again.", comment: "sign-in")
                    }
                }
            }
        }
    }

    func loadSlashCommands(agent: String?, cwd: String?) {
        guard let agent else { return }
        agentKind = agent
        agentDisplayName = Profile.Tool(rawValue: agent)?.displayName ?? agent
        let builtIn = SlashCommandCatalog.builtIn(for: agent)
        slashCommands = builtIn
        guard let cmd = SlashCommandCatalog.discoveryCommand(
            agent: agent, cwd: ScheduledAutomationEngine.guestPath(cwd ?? "~")) else { return }
        Task { [weak self] in
            guard let self, let out = await self.provider.execGuest(cmd, timeout: 10) else { return }
            let extra = SlashCommandCatalog.parseDiscovery(out)
            guard !extra.isEmpty else { return }
            var seen = Set(builtIn.map(\.name))
            var merged = builtIn
            for c in extra where !seen.contains(c.name) { merged.append(c); seen.insert(c.name) }
            self.slashCommands = merged
        }
    }

    private let provider: BeautifiedTranscriptProvider
    private var pollTask: Task<Void, Never>?
    /// How a display card (an agent's show_media) reads its file: the same
    /// guest file ops as the rest of the chat — local, or over the tunnel.
    lazy var displayFileReader: DisplayFileReader = {
        var r = DisplayFileReader.chunked { [weak self] op in await self?.provider.guestFileOp(op) }
        // Which machine: two machines' /tmp/screenshot.png are two pictures.
        r.scope = provider.historyCacheKey ?? "\(ObjectIdentifier(self).hashValue)"
        return r
    }()
    /// Ids for optimistic (locally-added) items — descend from Int.max so they
    /// never collide with the parser's ascending ids.
    private var nextOptimisticID = Int.max
    /// The parsed transcript (source of truth).
    private var parsedItems: [TranscriptItem] = []
    /// The recorded refusal the user has moved past — sent something, or
    /// signed in again — so it stops being the state while the transcript
    /// still ends on it (a slash command or a restart writes no new turn).
    private var settledFailureID: Int?
    /// The refused turn last reported to the host (`recordedFailureAppeared`).
    private var reportedFailureID: Int?
    /// Consecutive polls that parsed to EMPTY while we already had a transcript.
    /// A populated transcript that suddenly reads empty is almost always a
    /// transient fetch glitch — the session-floor probe momentarily resolving a
    /// short-lived foreground child of the agent (flooring out the store), or a
    /// guest/tunnel hiccup (more common on the fat client) — not the
    /// conversation being cleared. Tolerate a few before believing it.
    private var emptyParseStreak = 0
    private static let maxEmptyParseStreak = 4   // ~6s at the 1.5s cadence

    // MARK: Transcript history
    //
    // The view keeps the WHOLE conversation it has seen: the first read
    // takes the last `initialHistoryBytes` of the file, every poll after
    // appends only what the file gained (`transcriptChunkCommand`), and
    // "load earlier" prepends the bytes before that. Buffers are kept per
    // file — the session-floor probe can momentarily resolve another (or
    // no) file, and coming back must not cost a full reload.

    /// The bytes held for one transcript file: `data` starts at file offset
    /// `base`; `end` is the file offset the next tail read continues from.
    private struct TranscriptBuffer {
        var data = Data()
        var base = 0
        var end = 0
        /// Head-trim threshold; raised by "load earlier" so what the user
        /// asked for survives new output (`trimHead`).
        var budget = BeautifiedSessionModel.historyBudget
        /// While raised: the file offset where the history "load earlier"
        /// brought in ends; the budget is back to its base once the head
        /// trim has passed it.
        var raisedUntil: Int?
    }
    private var buffers: [String: TranscriptBuffer] = [:]
    /// Most recently used last; the oldest is dropped past `maxBuffers`.
    private var bufferOrder: [String] = []
    private static let maxBuffers = 3
    private var currentPath: String?
    private var pqLine = Data()
    private var firstScanRunning = false
    /// The history changed since the last parse.
    private var parseDirty = false
    private var lastParseAt = Date.distantPast
    private var lastParseDuration: TimeInterval = 0
    /// The local copy (`transcriptSink`) is behind the history.
    private var sinkDirty = false
    private var sinkAt = Date.distantPast
    /// How much of the file the first read takes (24 MB — most transcripts
    /// come whole), how much "load earlier" adds, and the size past which
    /// the head is trimmed. `BROMURE_TRANSCRIPT_HISTORY_BYTES` scales all
    /// three down for tests, so trims and "load earlier" can be exercised
    /// on a small transcript.
    nonisolated static let initialHistoryBytes: Int = {
        let env = ProcessInfo.processInfo.environment["BROMURE_TRANSCRIPT_HISTORY_BYTES"]
        return max(4_096, env.flatMap(Int.init) ?? 24_000_000)
    }()
    nonisolated static let earlierHistoryBytes = max(4_096, initialHistoryBytes / 3)
    nonisolated static let historyBudget = initialHistoryBytes + initialHistoryBytes * 2 / 3
    /// The history doesn't start at the file's beginning: earlier
    /// conversation can be fetched.
    @Published private(set) var canLoadEarlier = false
    @Published private(set) var loadingEarlier = false
    /// Bumped when the USER changed the transcript (sent a turn, the
    /// conversation on show was swapped): the view goes to the tail even if
    /// it was scrolled up reading. `revision` alone only follows the tail
    /// while the view is already there.
    @Published var localRevision = 0
    /// How many of the newest items the view lays out. The rows are eager
    /// (a lazy stack left the stage blank once a single row — a long
    /// answer — outgrew the viewport several times over, whatever the
    /// scroll offset), so the window bounds the cost; "show earlier
    /// messages" widens it, from the history already held.
    @Published var renderLimit = BeautifiedSessionModel.renderStep
    nonisolated static let renderStep: Int = {
        let env = ProcessInfo.processInfo.environment["BROMURE_TRANSCRIPT_RENDER_STEP"]
        return max(1, env.flatMap(Int.init) ?? 300)
    }()
    /// How much text (`BeautifiedSessionView.renderWeight`) the eager rows
    /// hold at most: a few screens — what keeps a scroll frame cheap
    /// without a lazy stack. Widened with `renderLimit`.
    @Published var renderChars = BeautifiedSessionModel.renderCharStep
    nonisolated static let renderCharStep: Int = {
        let env = ProcessInfo.processInfo.environment["BROMURE_TRANSCRIPT_RENDER_CHARS"]
        return max(1, env.flatMap(Int.init) ?? 30_000)
    }()
    /// The view's last measured scroll geometry, for the debug hook.
    var debugGeometry: [String: Double] = [:]
    /// Throttle for the terminal-state scan (capture-pane). It runs on its own
    /// cadence, independent of the transcript poll and of `isWorking` — a trust
    /// dialog and a `/login` menu both appear when the agent is NOT "working" and
    /// often before any transcript exists, so a working-gated scan misses them.
    private var lastScanAt = Date.distantPast
    private static let scanInterval: TimeInterval = 2
    /// Suppresses a stuck "working" after the user interrupts — a plain Esc
    /// doesn't reliably fire Claude's `Stop` hook, so `isWorking()` can stay true
    /// and the cue would spring back. See `WorkingGate`.
    private var gate = WorkingGate()
    /// Locally-echoed turns awaiting confirmation from the real transcript. Kept
    /// appended (so nothing flickers off) until the parse contains the same text
    /// — or they age out, in case the agent never records the turn.
    private struct Pending { let item: TranscriptItem; let added: Date; var ttl: TimeInterval = 45 }
    private var pending: [Pending] = []
    /// A session started with an opening message: the message is echoed
    /// before the agent has written anything, and the thinking cue is held
    /// up until the agent's first words land (or a generous timeout) — so a
    /// fresh session never opens on a blank "send a message to begin".
    private var seededUntil: Date?

    func seedOpening(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        pending.append(Pending(item: TranscriptItem(id: nextOptimisticID, kind: .userText(t), timestamp: nil),
                               added: Date(), ttl: 180))
        nextOptimisticID -= 1
        rebuild()
        localRevision &+= 1
        seededUntil = Date().addingTimeInterval(120)
        loading = false
        setWorking(true)
    }

    /// The seeded "working" holds until the agent has answered (an assistant
    /// turn in the real transcript) or the seed times out.
    /// The transcript's own "a turn is under way", for agents whose journal
    /// records turn boundaries (Kimi) — their hooks alone left the header
    /// on "Ready" while the agent worked.
    /// Kimi's own "turn open" record, as a fallback signal — only for a
    /// turn this agent process began: one left open by a process that was
    /// killed or restarted since (a relaunch + resume) was interrupted, and
    /// its "Running sleep 120…" isn't work going on.
    private func transcriptSaysWorking() -> Bool {
        guard agentKind == "kimi", let path = currentPath, let buf = buffers[path] else { return false }
        let floor = agentStartedAt > 0 ? Date(timeIntervalSince1970: TimeInterval(agentStartedAt)) : nil
        return KimiTranscriptParser.turnInProgress(buf.data, notBefore: floor)
    }
    /// When the tab's agent process started (`TranscriptFetch.agentStarted`).
    private var agentStartedAt = 0

    private func seedHolds() -> Bool {
        guard let until = seededUntil else { return false }
        let answered = parsedItems.contains {
            if case .assistantText = $0.kind { return true }
            if case .toolUse = $0.kind { return true }
            return false
        }
        if answered || Date() > until { seededUntil = nil; return false }
        return true
    }

    init(provider: BeautifiedTranscriptProvider) {
        self.provider = provider
        bindQueue()
    }

    // MARK: Queue store wiring

    private func bindQueue() {
        let key = queueKey
        // Still keyed by the tab (the session isn't known yet): what an
        // earlier session left there is never shown as this one's.
        // One written in the session that holds the tab now (held while a
        // card was up, before the chat's first poll bound it) is this
        // chat's: hiding it left the strip empty under an approval card.
        let screen = boundSession == nil && currentSession != nil
        let since = chatSince
        let current = currentSession
        queueSub = queueStore.$queues
            .map { ($0[key] ?? []).filter { q in
                guard screen else { return true }
                if q.sessionID == nil { return q.queuedAt >= since }
                return q.sessionID == current?()?.id
            } }
            .removeDuplicates()
            .sink { [weak self] list in
                guard let self, self.queued != list else { return }
                self.queued = list
                self.localRevision &+= 1
            }
    }

    /// The store's way to this chat's agent once it's off screen: status and
    /// guarded typing for its own window, through the same provider.
    private func queueDriver(window: Int) -> ChatQueueStore.Driver {
        let p = provider
        return ChatQueueStore.Driver(
            isWorking: { p.isWorking(window: window) },
            deliver: { text, target in await p.deliverQueued(text, target: target) },
            accepts: { [current = currentSession] q in Self.mayDeliver(q, current: current) })
    }

    private func attachQueue() {
        queueDriverWindow = provider.activeTabIndex()
        attachedQueueKey = queueKey
        queueStore.attach(queueKey, owner: self, driver: queueDriverWindow.map { queueDriver(window: $0) })
        queueAttached = true
    }

    private func detachQueue() {
        guard queueAttached else { return }
        queueAttached = false
        queueStore.detach(attachedQueueKey ?? queueKey, owner: self)
        attachedQueueKey = nil
    }

    /// The key changed (the tab, or the session became known): register
    /// under the new one and mirror its list.
    private func rekeyQueue() {
        if queueAttached, attachedQueueKey != queueKey {
            detachQueue()
            attachQueue()
        }
        bindQueue()
    }

    /// Whether a held message may be typed into this chat's tab: only one
    /// written in the session that holds the tab right now (asked live —
    /// the store delivers with the chat gone, and the tab may hold a new
    /// session by then). A chat with no session records takes its own.
    private func mayDeliver(_ q: QueuedMessage) -> Bool { Self.mayDeliver(q, current: currentSession) }
    private static func mayDeliver(_ q: QueuedMessage, current: (() -> AgentSession?)?) -> Bool {
        guard let current else { return true }
        guard let sid = current()?.id else { return false }
        return q.sessionID == sid
    }

    /// The session holding the tab is known: key the queue by it, and sort
    /// what the tab key still holds (`ChatQueueStore.claim`).
    private func bindSessionQueue() {
        guard let sid = currentSession?()?.id else { return }
        if boundSession != sid { boundSession = sid }
        if let tab = draftKey {
            queueStore.claim(tabKey: tab, session: sid,
                             agentStarted: agentStartedAt > 0
                                ? Date(timeIntervalSince1970: TimeInterval(agentStartedAt)) : nil,
                             chatSince: chatSince)
        }
    }

    private func rebuild() {
        // Where this session's time went (the flamegraph, the room timeline).
        if let sid = currentSession?()?.id {
            let base = currentPath.flatMap { buffers[$0]?.base } ?? 0
            SessionTimelineStore.shared.update(sid, items: parsedItems, startingMidFile: base > 0)
        }
        let combined = parsedItems + pending.map(\.item)
        guard combined != items else { return }
        items = combined
        revision &+= 1
    }

    /// Echo a locally-authored turn instantly (kept until the poll confirms it).
    @discardableResult
    private func appendOptimistic(_ kind: TranscriptItem.Kind) -> Int {
        let id = nextOptimisticID
        pending.append(Pending(item: TranscriptItem(id: id, kind: kind, timestamp: nil),
                               added: Date()))
        nextOptimisticID -= 1
        rebuild()
        localRevision &+= 1
        return id
    }

    /// Take back an echo whose message never went in (held, refused).
    private func removeOptimistic(_ id: Int) {
        pending.removeAll { $0.item.id == id }
        rebuild()
        localRevision &+= 1
    }

    // MARK: Queued messages

    /// User turns in the transcript so far — a queued message is looked for
    /// only among the turns after it was queued (an earlier identical one
    /// isn't it).
    private var userTurnCount: Int {
        parsedItems.reduce(0) { n, it in if case .userText = it.kind { return n + 1 }; return n }
    }

    nonisolated static func userTurns(_ items: [TranscriptItem]) -> [String] {
        items.compactMap { if case .userText(let t) = $0.kind { return t }; return nil }
    }

    /// How many user turns `chunk` adds read in front of `held` (the bytes
    /// already loaded): counted from the bytes themselves — a turn split
    /// at the old start and made whole by the chunk counts too — never by
    /// finding the old turns' text in the new list, which a repeated
    /// prompt ("thanks", "continue") put in the wrong place, both ways.
    nonisolated static func userTurnsPrepended(_ chunk: Data, before held: Data) -> Int {
        var joined = chunk
        joined.append(held)
        let count = { (d: Data) in userTurns(AgentTranscript.parse(d)).count }
        return max(0, count(joined) - count(held))
    }

    enum QueuedVerdict: Equatable { case keep, remove, lost }

    /// A queued row the transcript shows no sign of, settled by time.
    /// `noTurnSince`: the agent took no turn and wrote nothing since it was
    /// queued.
    /// - Handed straight to the agent's own queue: never typed again, so it
    ///   leaves `deliveredShownFor` after it went (the strip hides it then
    ///   too), or once the agent has been idle 20 s.
    /// - Typed in by Bromure (`isDelivered`): it may have been lost on the way
    ///   in, and only an idle agent tells -- after 20 s idle with no turn since
    ///   it goes back on hold (`lost`), else it leaves. Never earlier: past its
    ///   30 s the strip stops showing it, but it stays queued until then, or
    ///   a lost one had no way back (Finding: "Expired delivered message can
    ///   be deleted before lost-delivery recovery").
    /// - Anything else: it leaves once the agent has been idle 20 s.
    nonisolated static func settle(_ q: QueuedMessage, now: Date, idleSince: Date?,
                                   noTurnSince: Bool) -> QueuedVerdict {
        let idleLong = idleSince.map { now.timeIntervalSince($0) > 20 } ?? false
        if q.deliveredExpired(at: now), !q.isDelivered { return .remove }
        guard idleLong, now.timeIntervalSince(q.queuedAt) > 20 || q.deliveredExpired(at: now) else { return .keep }
        if q.isDelivered, noTurnSince { return .lost }
        return .remove
    }

    /// Drop queued messages the transcript now carries; deliver held ones
    /// once the agent is idle.
    private func reconcileQueued() {
        let now = Date()
        // The opening message's echo holds the thinking cue up until the
        // agent answers — but when that message is still HELD here (Kimi's
        // is typed once its TUI is up), the agent hasn't got it: nothing is
        // under way, and waiting for "idle" waited on the seed itself (a
        // fresh Kimi sat on "Crafting…" with its message queued, its TUI
        // saying "No session yet").
        let busy = working && !(seededUntil != nil && !provider.isWorking() && !transcriptSaysWorking())
        if busy { idleSince = nil } else if idleSince == nil { idleSince = now }
        let open = dialogOpen
        if dialogWasOpen, !open { dialogClosedAt = now }
        dialogWasOpen = open
        // What was held for this session while it was paused (or in the
        // tab it had before) is this chat's to deliver now.
        bindSessionQueue()
        if let sid = currentSession?()?.id, let w = provider.activeTabIndex() {
            queueStore.adopt(session: sid, into: queueKey, target: provider.paneTarget(window: w))
        }
        guard !queued.isEmpty else { return }
        let turns: [String] = parsedItems.compactMap {
            if case .userText(let t) = $0.kind { return t }
            return nil
        }
        // The window became known after the chat started: give the store
        // its way to the agent for when the chat goes off screen.
        if queueAttached, queueDriverWindow == nil, let w = provider.activeTabIndex() {
            queueDriverWindow = w
            queueStore.setDriver(queueKey, queueDriver(window: w))
        }
        queueStore.update(queueKey) { queued in
          var lost: Set<UUID> = []
          // Files-only messages and words, each to a turn of its own; the
          // ones still waiting are moved past the turns taken (`resolveByTurns`).
          Self.resolveByTurns(&queued, turns: turns)
          queued.removeAll { q in
            if Self.arrivedAnyway(q, turns: turns) { return true }
            guard !q.held else { return false }
            // Sent with files: the agent takes their paths in as attachments,
            // so its turn never carries the text Bromure typed.
            if Self.attachmentTurnArrived(q.text, since: turns.dropFirst(q.baseline)) { return true }
            // One Bromure typed in that came out a little changed (a
            // composer completion rewrote its end, the agent re-flowed it):
            // the turn it became still resolves the row.
            if q.agentHasIt, turns.dropFirst(q.baseline).contains(where: { Self.typedBecame(q.text, turn: $0) }) {
                return true
            }
            // Or take it in as something other than a user turn (Claude's
            // mid-turn `queued_command`): any record written since it was
            // queued that carries the text — bar Claude's own queue log.
            if deliveredInRaw(q) { return true }
            // No sign of it in the transcript: settled by time (`settle`).
            switch Self.settle(q, now: now, idleSince: idleSince,
                               noTurnSince: turns.count <= q.baseline && !transcriptGrew(since: q)) {
            case .keep: return false
            case .remove: return true
            case .lost: lost.insert(q.id); return false
            }
          }
          for i in queued.indices where lost.contains(queued[i].id) {
              queued[i].delivered = nil
              queued[i].deliveredAt = nil
              queued[i].editable = true
              queued[i].held = true
              queued[i].redeliveries = (queued[i].redeliveries ?? 0) + 1
              if (queued[i].redeliveries ?? 0) > 1 {
                  queued[i].failure = Self.notTakenText
              }
          }
        }
        // The dialog a message waited on is answered and the agent is back
        // at work: it now just waits for the turn to end.
        if !dialogOpen, working, queued.contains(where: \.waitingOnDialog) {
            queueStore.update(queueKey) { l in
                for i in l.indices where l[i].waitingOnDialog { l[i].awaitingAnswer = nil }
            }
        }
        // Held here: the turn ended — type the next one in now, alone (the
        // one after waits for this turn to end the same way).
        // Only the chat the store says delivers (two can show one session).
        // Never while the agent is asking something (the guest would hold
        // it anyway — that's the backstop, not the plan).
        if let idle = idleSince, now.timeIntervalSince(idle) > 1.5, !sending, !open,
           dialogClosedAt.map({ now.timeIntervalSince($0) > Self.settleAfterDialog }) ?? true,
           queued.contains(where: { ChatQueueStore.deliverable($0) && mayDeliver($0) }),
           queueStore.isOwner(queueKey, self) {
            deliverHeld()
        }
    }

    /// A held message marked as failed that a turn since its baseline
    /// carries after all: delivered, its stale banner goes. "Not
    /// delivered" (the user pressed Return in the terminal, the agent took
    /// it late), and "Not sent" too: a fat client's type call can lose its
    /// answer (the link dropped, an exec timed out) after the server typed
    /// the text — a failed send whose turn shows up went through. "Not
    /// sent" may as well never have gone in: only a turn that IS the
    /// message clears it, not one that merely contains or starts like it
    /// (an older prompt, a longer one about it).
    nonisolated static func arrivedAnyway(_ q: QueuedMessage, turns: [String]) -> Bool {
        guard q.held, let f = q.failure else { return false }
        let since = turns.dropFirst(q.baseline)
        if f == ChatQueueStore.notTypedText {
            let want = Self.squeezed(q.text)
            return !want.isEmpty && since.contains { Self.squeezed($0) == want }
        }
        guard f == ChatQueueStore.notDeliveredText || f == notTakenText else { return false }
        return since.contains { $0.contains(q.text) || typedBecame(q.text, turn: $0) }
    }

    /// Whether a message sent with files (their guest paths after its words,
    /// `send`) has become a turn. The agent takes the paths in as attachments
    /// (Claude writes an image as "[Image #1]", or not at all in the text), so
    /// the turn is compared without them: it carries the words. A message
    /// that was only files has no words to find: `fileOnlyArrivals`.
    nonisolated static func attachmentTurnArrived(_ typed: String, since turns: ArraySlice<String>) -> Bool {
        guard typed.contains(GuestDrop.baseDir) else { return false }
        let want = withoutAttachments(typed)
        guard !want.isEmpty else { return false }
        return turns.contains { withoutAttachments($0).contains(want) }
    }

    /// The first turn since `q` was queued that carries its words and hasn't
    /// resolved an earlier row with the same words (`taken`).
    nonisolated static func textTurn(_ q: QueuedMessage, turns: [String], taken: Set<Int>) -> Int? {
        turns.indices.first { $0 >= q.baseline && !taken.contains($0) && turns[$0].contains(q.text) }
    }

    /// A message of files only, no words.
    nonisolated static func isFileOnly(_ typed: String) -> Bool {
        typed.contains(GuestDrop.baseDir) && withoutAttachments(typed).isEmpty
    }

    /// Which of `rows` (in queue order) that were only files have become a turn.
    /// Any turn since one was queued used to count: several sent while the
    /// agent was busy share a baseline, so the first one's turn cleared them
    /// all, and an unrelated one (typed in the terminal) did too. Now a row
    /// is resolved by a turn that names one of its files (the agent kept the
    /// path: several sent together may come out as one turn), or else by a
    /// turn of attachments only ("[Image #1]", or no words at all) that no
    /// other row has taken, the earliest first. A turn with words is never
    /// one of these.
    nonisolated static func fileOnlyArrivals(_ rows: [QueuedMessage], turns: [String]) -> Set<UUID> {
        Set(fileOnlyClaims(rows, turns: turns).keys)
    }

    /// The not-held messages that have become a turn, files only
    /// (`fileOnlyArrivals`) or words (`textTurn`), taken out of `rows`. A
    /// claim lasted one pass only: the next poll, the resolved row gone, the
    /// same turn resolved the next one queued like it, a message the agent
    /// hadn't got. So each one still waiting that was queued after a
    /// resolved one like it (files only; the same words) has its baseline
    /// moved past that turn: its own turn comes later. In the rows, so it
    /// holds from poll to poll, and across launches. The ids removed.
    @discardableResult
    nonisolated static func resolveByTurns(_ rows: inout [QueuedMessage], turns: [String]) -> Set<UUID> {
        let files = fileOnlyClaims(rows, turns: turns)
        var claims: [(id: UUID, turn: Int, words: String?)] = files.map { ($0.key, $0.value, nil) }
        var textTurns: [String: Set<Int>] = [:]
        for q in rows where !q.held && files[q.id] == nil {
            // A TUI may merge several queued messages into one turn; the same
            // words sent twice need two turns carrying them.
            if let i = textTurn(q, turns: turns, taken: textTurns[q.text] ?? []) {
                textTurns[q.text, default: []].insert(i)
                claims.append((q.id, i, q.text))
            }
        }
        guard !claims.isEmpty else { return [] }
        let position = Dictionary(uniqueKeysWithValues: rows.enumerated().map { ($1.id, $0) })
        let gone = Set(claims.map(\.id))
        rows.removeAll { gone.contains($0.id) }
        for c in claims {
            guard let p = position[c.id] else { continue }
            for k in rows.indices where !rows[k].held && (position[rows[k].id] ?? 0) > p
                && rows[k].baseline <= c.turn {
                let alike = c.words.map { rows[k].text == $0 } ?? isFileOnly(rows[k].text)
                if alike { rows[k].baseline = c.turn + 1 }
            }
        }
        return gone
    }

    /// Each files-only message that has become a turn, and the turn.
    nonisolated static func fileOnlyClaims(_ rows: [QueuedMessage], turns: [String]) -> [UUID: Int] {
        let candidates = rows.filter { !$0.held && isFileOnly($0.text) }
        guard !candidates.isEmpty else { return [:] }
        func paths(_ s: String) -> [Substring] {
            s.split(whereSeparator: \.isWhitespace).filter { $0.hasPrefix(GuestDrop.baseDir) }
        }
        var arrived: [UUID: Int] = [:]
        var taken: Set<Int> = []
        // Named first (whole paths: a.png isn't a.png.bak): those turns are theirs.
        let named = turns.map { Set(paths($0)) }
        for q in candidates {
            let mine = paths(q.text)
            for i in turns.indices where i >= q.baseline && mine.contains(where: { named[i].contains($0) }) {
                arrived[q.id] = max(arrived[q.id] ?? i, i); taken.insert(i)
            }
        }
        // Then one attachment-only turn each, in order.
        for q in candidates where arrived[q.id] == nil {
            if let i = turns.indices.first(where: { $0 >= q.baseline && !taken.contains($0) && withoutAttachments(turns[$0]).isEmpty }) {
                arrived[q.id] = i; taken.insert(i)
            }
        }
        return arrived
    }

    /// The words of a message, without attachment paths or placeholders.
    nonisolated static func withoutAttachments(_ s: String) -> String {
        let noImages = s.replacingOccurrences(of: #"\[Image #\d+\]"#, with: " ", options: .regularExpression)
        return noImages.split(whereSeparator: \.isWhitespace)
            .filter { !$0.hasPrefix(GuestDrop.baseDir) && !$0.hasPrefix("~/.bromure/drops/") }
            .joined(separator: " ")
    }

    /// Whitespace runs folded, ends trimmed.
    nonisolated static func squeezed(_ s: String) -> String {
        s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Whether a recorded turn is a message Bromure typed, altered on the
    /// way in: the two share most of their opening (whitespace aside).
    nonisolated static func typedBecame(_ typed: String, turn: String) -> Bool {
        let a = Array(typed.split(whereSeparator: \.isWhitespace).joined(separator: " "))
        let b = Array(turn.split(whereSeparator: \.isWhitespace).joined(separator: " "))
        guard a.count >= 16, !b.isEmpty else { return false }
        var n = 0
        while n < min(a.count, b.count), a[n] == b[n] { n += 1 }
        return n >= 16 && Double(n) >= Double(a.count) * 0.6
    }

    /// A held message typed in twice without the agent taking it.
    nonisolated static var notTakenText: String {
        NSLocalizedString("Not delivered — the agent didn't take it in. Edit it or send it again.",
                          comment: "queued message: typed into the session twice, never became a turn")
    }

    /// Whether the agent wrote anything after `q` was typed in (its
    /// transcript grew past the offset recorded then). Unknown — another
    /// file, no offset — counts as yes: a message is never typed twice on a
    /// guess.
    private func transcriptGrew(since q: QueuedMessage) -> Bool {
        // Still no transcript at all (a fresh Kimi begins its journal only
        // with its first prompt): nothing came of it.
        guard let path = q.path else { return currentPath != nil }
        guard path == currentPath, let buf = buffers[path] else { return true }
        return buf.end > q.offset
    }

    private func deliveredInRaw(_ q: QueuedMessage) -> Bool {
        guard let path = q.path, path == currentPath, let buf = buffers[path],
              let needle = Self.jsonFragment(q.text) else { return false }
        let from = max(0, min(buf.data.count, q.offset - buf.base))
        let tail = buf.data[buf.data.startIndex + from ..< buf.data.endIndex]
        for line in tail.split(separator: UInt8(ascii: "\n")) where line.count >= needle.count {
            guard line.range(of: needle) != nil else { continue }
            if line.range(of: Data("\"queue-operation\"".utf8)) != nil { continue }
            return true
        }
        return false
    }

    /// `text` as it appears inside a JSON string (no slash escaping, as the
    /// agents write it).
    private static func jsonFragment(_ text: String) -> Data? {
        let enc = JSONEncoder()
        enc.outputFormatting = [.withoutEscapingSlashes]
        guard let d = try? enc.encode(text), d.count >= 2 else { return nil }
        return d.subdata(in: 1 ..< d.count - 1)
    }

    /// Type the held messages in, as one, into the window they were
    /// queued for (guarded: its identity, an agent in front, no menu up).
    /// A refusal leaves them on the strip, saying why.
    private func deliverHeld() {
        guard let w = queueDriverWindow ?? provider.activeTabIndex(),
              let next = ChatQueueStore.nextHeld(queued.filter { !ChatQueueStore.deliverable($0) || mayDeliver($0) })
        else { return }
        let text = next.text
        sending = true
        Task { [weak self] in
            guard let self else { return }
            // Where the transcript stands as it goes in: its arrival (or
            // that nothing came of it) is judged from here.
            let path = self.currentPath
            let offset = path.flatMap { self.buffers[$0]?.end } ?? 0
            let outcome = await self.queueStore.deliverHeld(
                self.queueKey, driver: self.queueDriver(window: w),
                fallback: self.provider.paneTarget(window: w))
            self.sending = false
            guard outcome == .typed || outcome == .dropped else { return }
            self.queueStore.update(self.queueKey) { l in
                for i in l.indices where l[i].id == next.id && l[i].isDelivered {
                    l[i].path = path
                    l[i].offset = offset
                }
            }
            self.gate.userSent()
            self.setWorking(true)
            // No echo bubble: the strip keeps the row ("Delivered") until
            // the transcript carries the turn — an echo too showed it twice.
            _ = text
            await self.poll()
        }
    }

    /// Take a queued message back into the composer to change it. One the
    /// agent itself holds is pulled out of its queue through its TUI (which
    /// recalls ALL of its queued messages at once), so they all come back.
    func editQueued(_ id: UUID) {
        guard let q = queued.first(where: { $0.id == id }), !q.sending else { return }
        guard q.editable || q.failure != nil else { return }
        var back: [QueuedMessage] = [q]
        if !q.held, case .native(let recall?) = AgentQueueSupport.mode(for: agentKind) {
            // The TUI hands back its whole queue: take all of ours with it,
            // then empty the input box (one line per C-u, and the recall
            // joins them with blank lines).
            back = queued.filter { !$0.held && !$0.isDelivered }
            let lines = back.reduce(0) { $0 + $1.text.split(separator: "\n", omittingEmptySubsequences: false).count + 1 }
            let keys = [[recall]] + Array(repeating: ["C-u"], count: lines + 1)
            Task { [weak self] in await self?.runKeys(keys) }
        }
        let ids = Set(back.map(\.id))
        queueStore.update(queueKey) { $0.removeAll { ids.contains($0.id) } }
        let text = back.map(\.text).joined(separator: "\n\n")
        composerText = composerText.isEmpty ? text : text + "\n\n" + composerText
        localRevision &+= 1
    }

    /// Drop a queued message. Only one Bromure holds (or one that couldn't
    /// be typed) can be dropped alone.
    func deleteQueued(_ id: UUID) {
        guard let q = queued.first(where: { $0.id == id }), q.held || q.failure != nil, !q.sending
        else { return }
        queueStore.update(queueKey) { $0.removeAll { $0.id == id } }
        localRevision &+= 1
    }

    /// Keystrokes into the agent's tab, one `tmux send-keys` per step.
    private func runKeys(_ steps: [[String]]) async {
        guard let idx = provider.activeTabIndex() else { return }
        let target = provider.paneTarget(window: idx)
        for keys in steps {
            let safe = keys.filter { k in !k.isEmpty && k.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" } }
            guard !safe.isEmpty else { continue }
            let out = await provider.execGuest(
                PaneTypeGuard.prelude(target)
                    + "if _bg; then tmux send-keys -t \"$_bt\" \(safe.joined(separator: " ")); fi",
                timeout: 10) ?? ""
            if PaneTypeGuard.refusal(in: out) != nil { return }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
    }

    /// Drop pending echoes the real transcript now contains (matched by text),
    /// or that have aged out (the agent never recorded them).
    /// Each text normalized once per call (`EchoKey`): it runs on every poll,
    /// and comparing every pending echo with every recorded turn afresh
    /// re-normalized a 200 KB paste once per turn of the conversation.
    private func reconcilePending() {
        guard !pending.isEmpty else { return }
        let now = Date()
        var recorded: [EchoKey]?
        pending.removeAll { p in
            if now.timeIntervalSince(p.added) > p.ttl { return true }
            guard case .userText(let t) = p.item.kind else { return true }
            if recorded == nil {
                recorded = parsedItems.compactMap {
                    if case .userText(let rt) = $0.kind { return EchoKey(rt) } else { return nil }
                }
            }
            let key = EchoKey(t)
            return recorded!.contains { key.matches($0) }
        }
    }

    /// Whether a recorded user turn is the echo sent from the composer —
    /// the agent may wrap a paste (`<pasted_content>`), turn CRLF into LF,
    /// or trim the ends; none of that makes it another message.
    /// A very large paste may be recorded cut short (omp kept 500,000 of
    /// 778,131 characters) or re-flowed: past `echoProbe` characters, the
    /// two are the same message when one's opening text (whitespace aside)
    /// is the other's.
    nonisolated static func echoMatches(_ echo: String, recorded: String) -> Bool {
        if echo == recorded { return true }
        return EchoKey(echo).matches(EchoKey(recorded))
    }
    nonisolated static let echoProbe = 4096

    /// A message as `echoMatches` compares it: normalized (paste wrapper,
    /// line ends, the ends trimmed) and, when long, its opening text with
    /// the whitespace taken out. Made once per text.
    struct EchoKey {
        let text: String
        let length: Int
        let head: Substring?

        init(_ s: String) {
            text = ClaudeTranscriptParser.unwrapPasted(s)
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            length = text.utf8.count
            let probe = BeautifiedSessionModel.echoProbe
            head = length >= probe
                ? Substring(text.prefix(probe * 4).filter { !$0.isWhitespace }.prefix(probe)) : nil
        }

        func matches(_ other: EchoKey) -> Bool {
            // Byte-equal first (cheap, and instant on a length mismatch); then
            // Swift's equality, which also takes a composed "é" for a
            // decomposed one.
            if ComposerText.same(text, other.text) || text == other.text { return true }
            guard let ha = head, let hb = other.head else { return false }
            return ha.count >= BeautifiedSessionModel.echoProbe / 2 && ha == hb
        }
    }

    /// Begin polling the live transcript: brisk while the agent is working
    /// (its turn streams into the file as it goes, and a lagging chat is
    /// what the user notices), relaxed once it's idle.
    func start() {
        guard pollTask == nil else { return }
        attachQueue()
        // Shown again (a room, a click back): start from what was downloaded
        // last time; the first read then only asks for what's new.
        var restored = false
        if buffers.isEmpty, let key = provider.historyCacheKey, let hit = Self.historyCache[key] {
            buffers[hit.path] = hit.buffer
            bufferOrder = [hit.path]
            currentPath = hit.path
            if hit.parsed.isEmpty {
                parseDirty = true
                restored = true
            } else {
                // Already parsed: on show in this very frame, not after a parse
                // that takes hundreds of milliseconds on a long conversation.
                // With the pending question those items were parsed with, or a
                // question answered since would never be parsed away.
                pqLine = hit.pq
                applyParsed(hit.parsed)
                rebuild()
                loading = false
            }
        }
        // The history on hand shows at once — over a tunnel the first poll
        // (terminal scan, then the fetch) is seconds away — with a quiet
        // "catching up" until that poll brings it current.
        // Nothing downloaded yet this run: the conversation shown a moment
        // ago (launch page, read-back) or this Mac's copy of it, so a chat
        // that just bound doesn't flash blank until its first read.
        var seedID: UUID?
        if !restored, parsedItems.isEmpty, let sid = currentSession?()?.id {
            if let memo = StageTranscriptMemo.get(sid) {
                applyParsed(memo)
                rebuild()
                loading = false
            } else if cachedTranscript != nil {
                seedID = sid
            }
        }
        if restored || !parsedItems.isEmpty || seedID != nil { catchingUp = true }
        pollTask = Task { [weak self] in
            if restored { await self?.showCached() }
            if let seedID { await self?.showCopy(seedID) }
            while !Task.isCancelled {
                await self?.poll()
                if Task.isCancelled { break }
                if self?.catchingUp == true { self?.catchingUp = false }
                let busy = self?.working ?? false
                let background = self?.background ?? false
                try? await Task.sleep(nanoseconds: background ? 5_000_000_000 : busy ? 400_000_000 : 1_200_000_000)
            }
        }
    }

    /// The downloaded history, parsed and shown before any network round trip.
    private func showCached() async {
        let parsed = await parseCurrent()
        // Stopped meanwhile: the poll that replaced this one parses it again.
        guard !Task.isCancelled else { parseDirty = true; return }
        guard !parsed.isEmpty else { return }
        applyParsed(parsed)
        rebuild()
        if loading { loading = false }
    }

    /// This Mac's copy of the conversation, before the first read — unless
    /// something real is already on show.
    private func showCopy(_ id: UUID) async {
        guard let data = await cachedTranscript?(id), !data.isEmpty, parsedItems.isEmpty else { return }
        let agent = agentKind ?? currentSession?()?.tool.rawValue
        let names = provider.guestPathNames
        let parsed = await Task.detached(priority: .userInitiated) {
            GuestSharePaths.rewrite(AgentTranscript.parse(data, agent: agent), names: names)
        }.value
        guard !Task.isCancelled, !parsed.isEmpty, parsedItems.isEmpty else { return }
        applyParsed(parsed)
        rebuild()
        if loading { loading = false }
    }

    /// Showing what's on hand while the first read of this showing lands.
    @Published var catchingUp = false

    /// Off stage but kept warm (the fat client keeps a few recent chats):
    /// the transcript keeps streaming, slowly, so coming back is a render
    /// rather than a download. No terminal scans meanwhile.
    private(set) var background = false

    func setBackground(_ on: Bool) {
        guard background != on else { return }
        background = on
        provider.noteBackground(on)
        guard !on else { return }
        // Back on stage: read now, not at the end of a slow sleep.
        pollTask?.cancel()
        pollTask = nil
        start()
    }

    func stop() {
        pollTask?.cancel()
        pollTask = nil
        // Off screen: the store keeps delivering what this chat held.
        detachQueue()
        flushSink(force: true)
        if let key = provider.historyCacheKey, let path = currentPath, let buf = buffers[path] {
            // Parsed only if it's what the buffer holds: a parse can be pending.
            Self.remember(key, path: path, buffer: buf, parsed: parseDirty ? [] : parsedItems, pq: pqLine)
        }
    }

    /// Downloaded history kept across chat models, by `historyCacheKey`,
    /// most recent last, within `historyCacheLimit` bytes.
    private static var historyCache: [String: (path: String, buffer: TranscriptBuffer, parsed: [TranscriptItem], pq: Data)] = [:]
    private static var historyCacheOrder: [String] = []
    private static let historyCacheLimit = 96_000_000
    private static func remember(_ key: String, path: String, buffer: TranscriptBuffer, parsed: [TranscriptItem], pq: Data) {
        historyCache[key] = (path, buffer, parsed, pq)
        historyCacheOrder.removeAll { $0 == key }
        historyCacheOrder.append(key)
        var total = historyCache.values.reduce(0) { $0 + $1.buffer.data.count }
        while total > historyCacheLimit, historyCacheOrder.count > 1 {
            let old = historyCacheOrder.removeFirst()
            total -= historyCache.removeValue(forKey: old)?.buffer.data.count ?? 0
        }
    }

    /// Fetch and parse a conversation into `historyCache` with no chat open, so
    /// opening it shows it at once. Only reads: no scan, no queue, no sink.
    /// False when the machine couldn't be asked or there's nothing to read.
    @discardableResult
    static func preloadHistory(provider: BeautifiedTranscriptProvider, agent: String?, profileID: UUID?) async -> Bool {
        guard let key = provider.historyCacheKey else { return false }
        let held = historyCache[key]
        let known = held.map { ($0.path, $0.buffer.end) }
        guard case .fetched(let f) = await provider.readTranscript(known: known, mode: .tail, agent: agent) else {
            return false
        }
        // A chat that opened meanwhile has moved on from what this read extends.
        guard historyCache[key]?.buffer.end == held?.buffer.end else { return false }
        var buf: TranscriptBuffer
        if let held, held.path == f.path, f.start == held.buffer.end {
            guard !f.chunk.isEmpty else { return true }   // nothing new: what's held stands
            buf = held.buffer
            buf.data.append(f.chunk)
            buf.end = f.end
        } else {
            buf = TranscriptBuffer(data: f.chunk, base: f.start, end: f.end)
        }
        if buf.data.count > buf.budget { trimHead(&buf) }
        let input = buf.data
        let names = provider.guestPathNames
        let items = await Task.detached(priority: .utility) {
            GuestSharePaths.rewrite(AgentTranscript.parse(input), names: names)
        }.value
        guard historyCache[key]?.buffer.end == held?.buffer.end else { return false }
        remember(key, path: f.path, buffer: buf, parsed: BromureBlockLog.shared.annotate(items, profileID: profileID), pq: Data())
        return true
    }

    /// Set `working`, tracking when a working spell begins (for the elapsed
    /// timer). A pending failure or blocking prompt always wins — the cue must
    /// never show over a failure/prompt card, so the view can't hang on
    /// "Thinking…" while the agent is actually dead or waiting on a keypress.
    private func setWorking(_ w: Bool) {
        // The gate suppresses a stuck `isWorking()` after an interrupt, releasing
        // once the agent truly reports idle.
        // A notice (Grok's data-retention banner) waits on nothing: the agent
        // works under it — the cue must still show (it read "not working"
        // while Grok's spinner ran).
        let effective = gate.effective(w) && failure == nil && (prompt == nil || prompt?.kind == .notice)
        if effective {
            if workingSince == nil { workingSince = Date() }
        } else if workingSince != nil {
            workingSince = nil
        }
        if working != effective { working = effective }
    }

    private func poll() async {
        let isWorking = provider.isWorking() || seedHolds() || screenSaysBusy
            || (compactingUntil.map { Date() < $0 } ?? false)
        // Terminal-state scan FIRST and unconditionally: a trust/login prompt (or
        // an auth error) can be on screen before any transcript store exists, so
        // it must not sit behind the transcript fetch's early return. (Kept
        // warm off stage: skipped — nobody sees its cards until it's back.)
        if background {
            screenSaysBusy = false
            await scanDialogOffStage()
        } else if parsedItems.isEmpty {
            // Nothing on show: over a tunnel the scan is a whole round trip the
            // conversation shouldn't wait behind. Side by side, not skipped: a
            // card still appears when the scan answers, as it did. One at a time,
            // for a chat that stays empty over a link slower than the scan interval.
            if !firstScanRunning {
                firstScanRunning = true
                Task { [weak self] in
                    await self?.scanTerminal()
                    self?.firstScanRunning = false
                }
            }
        } else {
            await scanTerminal()
        }
        // Stopped mid-poll (the user switched away): an exec under way isn't
        // interrupted by the cancel, so nothing after an await may assume
        // this chat is still the one on show. No read, no sink, no parse.
        if Task.isCancelled { return }
        // The session's own agent wins over the tab label's guess (an omp
        // under bun reads "bash", and fell back to the workspace's main
        // agent: "Message Kimi Code…" over an omp chat).
        if let s = currentSession?(), s.tool.rawValue != agentKind {
            loadSlashCommands(agent: s.tool.rawValue, cwd: s.cwd)
        }
        let known: TranscriptCursor? = currentPath.flatMap { p in buffers[p].map { (p, $0.end) } }
        // Published fields are written only when they change: every write
        // re-renders the whole chat (transcript included), and a poll runs
        // every 0.4–1.2 s — five chats in a room re-laid out their text
        // continuously for nothing.
        let read = await provider.readTranscript(known: known, mode: .tail, agent: agentKind)
        if Task.isCancelled { return }
        let issue = loadTracker.record(read, at: Date(), showing: !parsedItems.isEmpty, working: isWorking)
        if issue != loadIssue { loadIssue = issue }
        guard case .fetched(let fetch) = read else {
            setWorking(isWorking)
            // A failed read keeps "Loading…" up until it is called an error;
            // "no transcript" settles the placeholder at once.
            let failedRead: Bool = { if case .failed = read { return true }; return false }()
            if loading, !failedRead || issue != nil { loading = false }
            reconcileQueued()
            return
        }
        if loading { loading = false }
        if transcriptFileSize != fetch.size { transcriptFileSize = fetch.size }
        if fetch.agentStarted > 0 { agentStartedAt = fetch.agentStarted }
        ingest(fetch)
        flushSink(force: false)
        // Nothing new: nothing to parse. A long history parses off the main
        // actor, and once a parse takes a while it runs at most every couple
        // of seconds — polls in between still bank the file's growth.
        if parseDirty, !(lastParseDuration > 0.25 && Date().timeIntervalSince(lastParseAt) < 2) {
            let parsed = await parseCurrent()
            // Back on stage meanwhile (a warm chat): the new poll parses it.
            guard !Task.isCancelled else { parseDirty = true; return }
            // Don't blank a populated transcript on a transient empty read (see
            // `emptyParseStreak`) — that's the "beautified view goes all white" bug.
            // Keep the last good items until either real content returns or the
            // empties persist long enough to be a genuinely cleared session.
            if parsed.isEmpty, !parsedItems.isEmpty {
                emptyParseStreak += 1
                if emptyParseStreak < Self.maxEmptyParseStreak {
                    parseDirty = true   // re-check next poll even if nothing grows
                    setWorking(isWorking)
                    return
                }
            }
            emptyParseStreak = 0
            applyParsed(parsed)
        }
        reconcilePending()
        rebuild()
        setWorking(provider.isWorking() || seedHolds() || transcriptSaysWorking() || screenSaysBusy
                   || (compactingUntil.map { Date() < $0 } ?? false))
        reconcileQueued()
        settleBlockIfIdle()
        if !background { await backfillContinuity() }
    }

    /// A first read is a byte window from the file's end — 1.5 MB over a
    /// fat-client tunnel, which a couple of tool-heavy turns fill — so a
    /// new or re-read conversation could open on its last exchange alone,
    /// everything before it behind "Load earlier conversation". Keep the
    /// last few prompts in view: fetch earlier history until it holds
    /// `continuityPrompts` of the user's, or `continuityBytes`.
    private func backfillContinuity() async {
        for _ in 0..<8 {
            guard !Task.isCancelled, canLoadEarlier, !loadingEarlier, let path = currentPath, let held = buffers[path],
                  held.data.count < Self.continuityBytes,
                  Self.userPrompts(in: parsedItems) < Self.continuityPrompts
            else { return }
            await loadEarlier()
            guard let now = buffers[path], now.base < held.base else { return }   // no progress
        }
    }
    nonisolated static let continuityPrompts = 5
    /// 12 MB (scaled down with `BROMURE_TRANSCRIPT_HISTORY_BYTES`, so the E2E
    /// "load earlier" checks still find something to load).
    nonisolated static let continuityBytes = initialHistoryBytes / 2
    nonisolated static func userPrompts(in items: [TranscriptItem]) -> Int {
        items.reduce(0) { n, item in
            if case .userText = item.kind { return n + 1 }
            return n
        }
    }

    /// Bank one read into the per-file history: append when it continues
    /// where the host's copy ends, else start over from what came back.
    private func ingest(_ f: TranscriptFetch) {
        if f.pq != pqLine { pqLine = f.pq; parseDirty = true }
        var buf = buffers[f.path] ?? TranscriptBuffer()
        if buffers[f.path] != nil, f.start == buf.end {
            if !f.chunk.isEmpty {
                buf.data.append(f.chunk)
                buf.end = f.end
                parseDirty = true
                sinkDirty = true
            }
        } else {
            buf = TranscriptBuffer(data: f.chunk, base: f.start, end: f.end)
            parseDirty = true
            sinkDirty = true
        }
        if buf.data.count > buf.budget { Self.trimHead(&buf) }
        if currentPath != f.path {
            currentPath = f.path
            parseDirty = true
            renderLimit = Self.renderStep
            renderChars = Self.renderCharStep
            localRevision &+= 1   // another conversation: show its tail
        }
        buffers[f.path] = buf
        bufferOrder.removeAll { $0 == f.path }
        bufferOrder.append(f.path)
        while bufferOrder.count > Self.maxBuffers {
            buffers.removeValue(forKey: bufferOrder.removeFirst())
        }
        if canLoadEarlier != (buf.base > 0) { canLoadEarlier = buf.base > 0 }
    }

    /// Drop the oldest lines so the buffer is back to `initialHistoryBytes`
    /// (whole lines only; the base offset follows). Rare — a session has to
    /// write tens of MB while on show. A budget "load earlier" raised is
    /// trimmed to, less a window, not past: what it brought in goes oldest
    /// first, and the budget is back to its base once all of it has
    /// (Finding "Transcript trim discards loaded earlier history when the
    /// raised budget is reached").
    private static func trimHead(_ buf: inout TranscriptBuffer) {
        let keep = buf.raisedUntil == nil ? initialHistoryBytes
            : max(initialHistoryBytes, buf.budget - earlierHistoryBytes)
        let cut = buf.data.startIndex + (buf.data.count - keep)
        // Keep from the start of the line the cut lands in (never skip
        // forward: one giant last line would then be the whole history).
        guard cut > buf.data.startIndex, let nl = buf.data[..<cut].lastIndex(of: 0x0A) else { return }
        let keepFrom = buf.data.index(after: nl)
        guard keepFrom > buf.data.startIndex else { return }
        buf.base += keepFrom - buf.data.startIndex
        buf.data = Data(buf.data[keepFrom...])
        if let r = buf.raisedUntil, buf.base >= r { buf.budget = historyBudget; buf.raisedUntil = nil }
    }

    /// Parse the history on show (plus the pending-question line) off the
    /// main actor.
    private func parseCurrent() async -> [TranscriptItem] {
        parseDirty = false
        var input = currentPath.flatMap { buffers[$0]?.data } ?? Data()
        if !pqLine.isEmpty {
            input.append(0x0A)
            input.append(pqLine)
            input.append(0x0A)
        }
        let t0 = Date()
        let names = provider.guestPathNames
        let items = await Task.detached(priority: .userInitiated) {
            GuestSharePaths.rewrite(AgentTranscript.parse(input), names: names)
        }.value
        lastParseAt = Date()
        lastParseDuration = lastParseAt.timeIntervalSince(t0)
        // A bare 451 (Grok's error text names no engine): which block it
        // was, from the proxy's own record for this workspace.
        return BromureBlockLog.shared.annotate(items, profileID: currentSession?()?.profileID)
    }

    private func applyParsed(_ parsed: [TranscriptItem]) {
        guard parsed != parsedItems else { return }
        TranscriptMarkdownCache.prewarm(parsed)
        parsedItems = parsed
        noteLiveModel()
        ensureDropImages()
        // Real transcript progress ⇒ any earlier terminal card is stale —
        // unless that progress IS the agent recording a refused turn, which
        // is the failure, typed, in no particular language.
        let recorded = recordedFailure(in: parsed)
        // Each NEW refused turn — not only the first of a streak: an agent
        // that retries on its own (omp on a 502) went back to "working" on
        // the host after the first one, and the session read "Working"
        // under four error cards.
        if recorded != nil {
            let lastError = parsed.last(where: { if case .agentError = $0.kind { true } else { false } })?.id
            if lastError != reportedFailureID {
                reportedFailureID = lastError
                recordedFailureAppeared?()
            }
        }
        if failure != nil || prompt != nil || recorded != nil {
            let wasLogin = prompt?.kind == .login
            let wasDialog = Self.isDialog(prompt)
            // A Bromure block is its own row in the transcript ("Blocked by
            // Bromure"): no red card for it as well.
            withAnimation(.easeOut(duration: 0.2)) { failure = Self.cardFailure(recorded); prompt = nil }
            if wasLogin { loginPromptChanged?(false) }
            if wasDialog || awaitingDialogReported != false {
                awaitingDialogReported = false
                dialogPromptChanged?(false)
            }
            hostSignInStatus = nil
        }
    }

    /// Hand the history to the session's local copy — at most every few
    /// seconds while it grows, and when the view goes away.
    private func flushSink(force: Bool) {
        guard sinkDirty, let p = currentPath, let d = buffers[p]?.data, !d.isEmpty else { return }
        guard force || Date().timeIntervalSince(sinkAt) > 5 else { return }
        sinkAt = Date()
        sinkDirty = false
        transcriptSink?(d)
    }

    /// Debug: stage the pending attachments as a send would, without
    /// sending — the guest paths land in `debugStaged`.
    func debugStagePending() {
        let files = pendingAttachments
        pendingAttachments = []
        debugStaged = nil
        Task { debugStaged = await provider.stage(files) }
    }
    var debugStaged: [String]?

    /// Debug: the history on show, for the E2E hook.
    func debugHistoryState() -> [String: Any] {
        let buf = currentPath.flatMap { buffers[$0] }
        return ["path": currentPath ?? "", "base": buf?.base ?? -1, "end": buf?.end ?? -1,
                "held": buf?.data.count ?? 0, "budget": buf?.budget ?? 0,
                "canLoadEarlier": canLoadEarlier, "items": items.count,
                "buffers": buffers.count, "lastParseMs": Int(lastParseDuration * 1000),
                "fileSize": transcriptFileSize, "loading": loading,
                "loadIssue": loadIssue.map { $0 == .failed ? "failed" : "notFound" } ?? "",
                "geometry": debugGeometry]
    }

    /// Read again now — the error row's Retry.
    func retryLoad() {
        loadTracker = TranscriptLoadTracker()
        loadIssue = nil
        if parsedItems.isEmpty { loading = true }
        guard pollTask != nil else { return }
        pollTask?.cancel()
        pollTask = nil
        start()
    }

    /// Held history / file size, for the "Load earlier" progress label.
    var historyHeldBytes: Int { currentPath.flatMap { buffers[$0]?.data.count } ?? 0 }

    /// Fetch the conversation before what's held (`earlierHistoryBytes` at a
    /// time) and put it in front.
    func loadEarlier() async {
        guard !loadingEarlier, let path = currentPath, let held = buffers[path], held.base > 0 else { return }
        loadingEarlier = true
        defer { loadingEarlier = false }
        guard let fetch = await provider.fetchTranscript(known: (path, held.base), mode: .earlier, agent: agentKind),
              fetch.path == path, let before = buffers[path], fetch.end == before.base, !fetch.chunk.isEmpty
        else { return }
        // The user turns this puts in front: a queued message's baseline
        // counts the turns loaded, so it moves with them — else the turns
        // before a send read as written after it.
        let chunk = fetch.chunk, loaded = before.data
        let prepended = await Task.detached(priority: .userInitiated) {
            Self.userTurnsPrepended(chunk, before: loaded)
        }.value
        // Read again: the tail may have grown meanwhile (only the front
        // matters here), or the buffer been replaced (then not ours).
        guard var buf = buffers[path], buf.base == before.base else { return }
        var data = chunk
        data.append(buf.data)
        buf.data = data
        buf.raisedUntil = max(buf.raisedUntil ?? 0, buf.base)
        buf.base = fetch.start
        buf.budget = max(buf.budget, buf.data.count + Self.earlierHistoryBytes * 2)
        buffers[path] = buf
        // Moved now, with the bytes: until the reparse lands, a baseline
        // ahead of the loaded list only waits — it never clears a row on a
        // turn from before the send.
        if prepended > 0, !queued.isEmpty {
            queueStore.update(queueKey) { l in for i in l.indices { l[i].baseline += prepended } }
        }
        canLoadEarlier = buf.base > 0
        sinkDirty = true
        parseDirty = true
        let parsed = await parseCurrent()
        emptyParseStreak = 0
        applyParsed(parsed)
        reconcilePending()
        rebuild()
    }

    /// Sniff the tab's terminal for a state the transcript can't carry — a
    /// blocking prompt (folder-trust, `/login`) or an auth/quota/error banner —
    /// and reflect it into `prompt`/`failure`. Authoritative: it also CLEARS a
    /// card once the banner/prompt leaves the screen (e.g. the user answered it
    /// in the terminal). Throttled so the pane isn't captured every poll.
    private func scanTerminal() async {
        let now = Date()
        guard now.timeIntervalSince(lastScanAt) > Self.scanInterval else { return }
        lastScanAt = now
        guard let screen = await provider.captureScreen() else { return }
        // The agent's own busy line on screen (Grok's "[stop]", an "esc to
        // interrupt" hint): working, even when its hooks didn't say so.
        screenSaysBusy = Self.screenShowsBusy(screen)
        // A host sign-in in flight owns the card: the screen still shows the
        // login menu (or the error that led here) until the agent restarts.
        guard hostSignInStatus == nil else { return }
        let state = TerminalScan.classify(screen, agent: agentKind)
        // Only touch published state when it actually changes, so a steady error
        // banner doesn't re-fire the animation every scan.
        var newPrompt: TerminalPrompt? = { if case .prompt(let p) = state { return p } else { return nil } }()
        // An AskUserQuestion round has its own card; a generic picker read
        // off the same screen would double it.
        if newPrompt?.kind == .picker, !pendingQuestionItems.isEmpty { newPrompt = nil }
        var newFailure: SessionFailure? = { if case .failure(let f) = state { return f } else { return nil } }()
        // The terminal shows the agent's answers too: a line of prose that
        // happens to carry a needle is the conversation, not a banner. The
        // transcript holds the same words in that case.
        if let f = newFailure, transcriptEchoes(f.detail) { newFailure = nil }
        // A failed sign-in means the model can't answer at all: once it has
        // answered since the latest prompt, any auth wording on screen is
        // something it printed or ran (a grep through this very detector
        // raised the card), not the agent's state.
        if newFailure?.kind == .auth, SessionFailure.modelAnswered(since: parsedItems) { newFailure = nil }
        // What the agent recorded in its transcript beats any banner read
        // off the screen: typed by the agent, and still true once the
        // banner scrolls away.
        if newPrompt == nil, let recorded = recordedFailure(in: parsedItems) { newFailure = recorded }
        // A block the transcript carries is shown by its row, not a card.
        if newFailure?.kind == .blocked, Self.endsOnBlock(parsedItems) { newFailure = nil }
        // The sidebar's "Asking you something" follows the screen on every
        // scan (level, not edge): an edge lost to an unmount, a hook or a
        // restart left it stale for minutes. The store dedupes.
        let dialogNow = Self.isDialog(newPrompt)
        if dialogNow != awaitingDialogReported || dialogNow {
            awaitingDialogReported = dialogNow
            dialogPromptChanged?(dialogNow)
        }
        guard newPrompt != prompt || newFailure != failure else { return }
        let wasLogin = prompt?.kind == .login
        withAnimation(.easeOut(duration: 0.2)) {
            prompt = newPrompt
            failure = newFailure
        }
        let isLogin = newPrompt?.kind == .login
        if isLogin != wasLogin { loginPromptChanged?(isLogin) }
    }

    /// The last scan saw the agent's busy line.
    private var screenSaysBusy = false

    /// A `/compact` just went in: working a few seconds even before the
    /// screen shows its busy line.
    private var compactingUntil: Date?

    /// `/compact` (with or without instructions).
    nonisolated static func isCompactCommand(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespaces).lowercased()
        return t == "/compact" || t.hasPrefix("/compact ")
    }

    /// A working agent's own line at the bottom of its screen: Grok's
    /// "◆ Run … 1m22s ↓20.6k [↓][stop]" (its "[stop]" button), Claude's /
    /// Kimi's "esc to interrupt", "ctrl+c to interrupt". Never a dialog's
    /// footer ("Ctrl+c:cancel") or an idle hint.
    nonisolated static func screenShowsBusy(_ screen: String) -> Bool {
        let tail = screen.split(whereSeparator: \.isNewline).suffix(14)
        return tail.contains { raw in
            let l = raw.trimmingCharacters(in: .whitespaces).lowercased()
            return l.hasSuffix("[stop]") || l == "[stop]" || l.contains("esc to interrupt")
                || l.contains("ctrl+c to interrupt") || l.contains("ctrl-c to interrupt")
        }
    }

    /// Off stage the full scan is skipped, so a dialog answered (or gone)
    /// while the user looked elsewhere kept the session on "Asking you
    /// something" for good. A light check every few seconds: only whether a
    /// dialog is still on screen, for the sidebar — no cards.
    private func scanDialogOffStage() async {
        // Also while a message waits on a dialog: one that came up off stage
        // (a slash command's menu, an approval) is found here, so the session
        // reads "Asking you something" and its card is ready on return.
        guard Self.isDialog(prompt) || awaitingDialogReported != false
                || queued.contains(where: \.waitingOnDialog) else { return }
        let now = Date()
        guard now.timeIntervalSince(lastOffStageScanAt) > 5 else { return }
        lastOffStageScanAt = now
        guard let screen = await provider.captureScreen() else { return }
        let state = TerminalScan.classify(screen, agent: agentKind)
        let p: TerminalPrompt? = { if case .prompt(let p) = state { return p } else { return nil } }()
        if Self.isDialog(p) {
            if p != prompt { prompt = p }
            if awaitingDialogReported != true {
                awaitingDialogReported = true
                dialogPromptChanged?(true)
            }
            return
        }
        awaitingDialogReported = false
        if Self.isDialog(prompt) { prompt = nil }
        dialogPromptChanged?(false)
    }
    private var lastOffStageScanAt = Date.distantPast
    /// The last verdict handed to `dialogPromptChanged` (nil: none yet, so
    /// the first scan reports either way — a flag left by an earlier chat
    /// for this session is corrected).
    private var awaitingDialogReported: Bool?

    /// Tell the header which model this chat's transcript names (see
    /// `TranscriptSearchIndex.liveModels`). Throttled; off the main actor.
    private func noteLiveModel() {
        let now = Date()
        guard now.timeIntervalSince(lastModelScanAt) > 10, let sid = currentSession?()?.id,
              let path = currentPath, let data = buffers[path]?.data, !data.isEmpty else { return }
        lastModelScanAt = now
        Task { @MainActor in
            let m = await Task.detached(priority: .utility) {
                TranscriptSearchIndex.liveModel(in: data)
            }.value
            if let m { TranscriptSearchIndex.shared.noteLiveModel(sid, m) }
        }
    }
    private var lastModelScanAt = Date.distantPast

    /// The card for a recorded failure: none for a Bromure block (its
    /// transcript row says it — the two showed for every block).
    nonisolated static func cardFailure(_ f: SessionFailure?) -> SessionFailure? {
        f?.kind == .blocked ? nil : f
    }

    /// The conversation's last word is a Bromure block.
    nonisolated static func endsOnBlock(_ items: [TranscriptItem]) -> Bool {
        guard let last = items.last, case .agentError(let e) = last.kind else { return false }
        return e.kind == .blocked
    }

    /// After a block the agent is back at its prompt with nothing to ask:
    /// "Needs you" (its StopFailure, the refused-turn signal) is stale.
    /// Level, every poll, once it's been idle a few seconds with no dialog.
    var blockSettled: (() -> Void)?
    private func settleBlockIfIdle() {
        guard blockSettled != nil, Self.endsOnBlock(parsedItems), !working, !dialogOpen, prompt == nil,
              let idle = idleSince, Date().timeIntervalSince(idle) > 3 else { return }
        blockSettled?()
    }

    /// `SessionFailure.recorded(in:)`, unless the user has moved past it.
    private func recordedFailure(in items: [TranscriptItem]) -> SessionFailure? {
        guard let last = items.last(where: { if case .agentError = $0.kind { true } else { false } }),
              last.id != settledFailureID else { return nil }
        return SessionFailure.recorded(in: items)
    }

    private func settleRecordedFailure() {
        settledFailureID = parsedItems.last(where: { if case .agentError = $0.kind { true } else { false } })?.id
    }

    /// Whether a terminal line is a fragment of something the conversation
    /// itself says (its last few turns): letters and digits only, so the
    /// TUI's rendering of markdown (no backticks, wrapped lines) still
    /// matches the transcript's source.
    private func transcriptEchoes(_ line: String) -> Bool {
        func norm(_ s: String) -> String {
            s.lowercased().filter { $0.isLetter || $0.isNumber }
        }
        let d = norm(line)
        guard d.count >= 24 else { return false }
        let window = 32
        let start = d.index(d.startIndex, offsetBy: max(0, (d.count - window) / 2))
        let end = d.index(start, offsetBy: min(window, d.distance(from: start, to: d.endIndex)))
        let probe = String(d[start..<end])
        for item in parsedItems.suffix(8).reversed() {
            let text: String
            switch item.kind {
            case .assistantText(let t), .thinking(let t), .userText(let t): text = t
            case .toolResult(_, let c, _): text = c
            case .toolUse(_, _, let detail): text = detail
            default: continue
            }
            if norm(text).contains(probe) { return true }
        }
        return false
    }

    /// Answer Claude's folder-trust dialog inline (Down → "Yes, I trust this
    /// folder", Enter to confirm), so the user needn't hunt for the hidden
    /// terminal. Optimistically clears the card and marks the session working.
    func trustFolder() {
        guard let p = prompt, p.canAnswerTrust else { return }
        withAnimation(.easeOut(duration: 0.2)) { prompt = nil }
        setWorking(true)
        let keys = p.trustKeys
        Task { [weak self] in
            await self?.provider.pressKeys(keys)
            await self?.rescanSoon()
        }
    }

    /// Answer a generic modal picker with one of its options, or dismiss it
    /// (Esc — every Claude Code nudge takes it as "not now"). Optimistic:
    /// the card goes, the next scan confirms the screen moved on.
    /// Answer a checklist with the boxes the user left ticked (Space on each
    /// row that changes, then its button), or dismiss it (Esc).
    func answerChecklist(_ want: [Bool]?) {
        guard let p = prompt, p.kind == .checklist, let list = p.checklist else { return }
        withAnimation(.easeOut(duration: 0.2)) { prompt = nil }
        let keys = want.map { AgentScreen.checklistKeys(list, want: $0) } ?? ["Escape"]
        Task { [weak self] in
            await self?.provider.pressKeys(keys)
            await self?.rescanSoon()
        }
    }

    func answerPicker(_ index: Int?) {
        guard let p = prompt, p.kind == .picker else { return }
        withAnimation(.easeOut(duration: 0.2)) { prompt = nil }
        let keys = index.map { p.keys(picking: $0) } ?? ["Escape"]
        Task { [weak self] in
            await self?.provider.pressKeys(keys)
            await self?.rescanSoon()
        }
    }

    /// `/login` → choose a sign-in method (sends the option's digit). The next
    /// scan surfaces the OAuth URL stage.
    func chooseLoginMethod(_ index: Int) {
        Task { [weak self] in
            await self?.provider.pressKeys(["\(index)", "Enter"])
            await self?.rescanSoon()
        }
    }

    /// Open the `/login` OAuth URL in the host browser — the user approves there,
    /// then pastes the code back into the card (`submitLoginCode`).
    func openLoginURL() {
        guard let s = prompt?.authURL, AgentScreen.isSignInURL(s, agent: agentKind), let url = URL(string: s) else { return }
        // A device page carrying its code, read off the terminal: the code
        // is whatever the screen showed, so the user confirms the page
        // first (GuestURLGate.disposition, Finding CWE-345).
        if AgentScreen.prefillsDeviceCode(s) {
            ACAppDelegate.openGuestRelayedURL(url)
            return
        }
        NSWorkspace.shared.open(url)
    }

    /// Paste the verification code back into the agent's "Paste code here >"
    /// field, completing sign-in without ever touching the terminal.
    func submitLoginCode(_ code: String) {
        let c = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !c.isEmpty, prompt?.awaitingCode == true else { return }
        setWorking(true)
        Task { [weak self] in
            guard let self else { return }
            // Typed only into the paste prompt still on screen: the code
            // is a credential, and the pane may have moved on since the
            // card was drawn (an answer to anything else would get it).
            guard let screen = await self.provider.captureScreen(),
                  TerminalPrompt.detect(inScreen: screen, agent: self.agentKind)?.awaitingCode == true else {
                self.setWorking(false)
                await self.rescanSoon()
                return
            }
            await self.provider.typeText(c)
            await self.rescanSoon()
        }
    }

    /// Interrupt the running agent with the key it takes for that: the one its
    /// own busy line names ("esc to interrupt", "ctrl+c to interrupt", Grok's
    /// "[stop]" is Ctrl-C), else its kind's. Still at it a moment later (Claude
    /// running a command can need a second Esc), the same key once more, only
    /// while that busy line is up: a second Ctrl-C to an idle agent quits it,
    /// and a second Esc opens Claude's rewind. It used to be Esc for every
    /// agent, once, which Grok ignores. Optimistically drops the cue for
    /// instant feedback; the next poll reconciles from real status.
    func interrupt() {
        gate.interrupt()
        // Force the cue off now; the next poll feeds the real `isWorking()` to
        // the gate, which keeps it suppressed until the agent reports idle.
        withAnimation(.easeOut(duration: 0.15)) { working = false; workingSince = nil }
        // omp hands its whole queue back to the input box on Esc — not sent,
        // and our rows for it then aged out of the strip unseen. Ours are
        // taken back and held here, typed in (and confirmed) once it's idle.
        let kind = agentKind
        let restoring = queued.filter { !$0.held && !$0.isDelivered && !$0.sending }
        // The turn this Stop is for: Stop drops the cue at once, so a message
        // can be sent before the second press is due, and a new turn's busy
        // line would read as the old one still going (CWE-367).
        // And what the queue had typed in by then: off stage, the store's
        // drain types held messages without passing through the gate.
        let turn = StopTurn(gate: gate.turns,
                            delivered: Set(queueStore.messages(queueKey).filter(\.isDelivered).map(\.id)))
        Task { [weak self] in
            guard let self else { return }
            let key = Self.interruptKey(screen: await self.paneTail(), agent: kind)
            await self.provider.pressKeys([key])
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if self.stoppedTurnStillCurrent(turn), Self.screenShowsBusy(await self.paneTail()),
               self.stoppedTurnStillCurrent(turn) {
                BACDebug.log("beautified", "stop: still busy after \(key), once more")
                await self.provider.pressKeys([key])
            }
            if key == "Escape", AgentQueueSupport.escapeRestoresQueue(kind), !restoring.isEmpty {
                await self.reclaimAfterEscape(restoring, turn: turn)
            }
            await self.rescanSoon()
        }
    }

    /// Which turn a Stop was for: the gate's count, and the queue's
    /// messages already typed in.
    struct StopTurn { let gate: Int; let delivered: Set<UUID> }

    /// No turn started since the Stop at `turn` (a send, a held message the
    /// chat or the store's drain typed in), and nothing being typed in now.
    private func stoppedTurnStillCurrent(_ turn: StopTurn) -> Bool {
        guard gate.sameTurn(as: turn.gate), !sending else { return false }
        return !Self.queueStartedTurn(queueStore.messages(queueKey), since: turn.delivered)
    }

    /// A message of `queue` typed in since `delivered` was taken, or being typed now.
    nonisolated static func queueStartedTurn(_ queue: [QueuedMessage], since delivered: Set<UUID>) -> Bool {
        queue.contains { $0.sending || ($0.isDelivered && !delivered.contains($0.id)) }
    }

    /// The tmux key that interrupts this agent: what its busy line says, else
    /// what its kind takes (Grok: Ctrl-C; the others: Esc).
    nonisolated static func interruptKey(screen: String, agent: String?) -> String {
        for raw in screen.split(whereSeparator: \.isNewline).suffix(14).reversed() {
            let l = raw.trimmingCharacters(in: .whitespaces).lowercased()
            if l.contains("ctrl+c to interrupt") || l.contains("ctrl-c to interrupt") { return "C-c" }
            if l.contains("esc to interrupt") { return "Escape" }
            if l.hasSuffix("[stop]") || l == "[stop]" { return "C-c" }   // Grok's busy line
        }
        return agent == "grok" ? "C-c" : "Escape"
    }

    /// The last lines of the agent's pane, as on screen ("" if unreadable).
    private func paneTail() async -> String {
        guard let w = provider.activeTabIndex() else { return "" }
        let probe = PaneTypeGuard.resolve(provider.paneTarget(window: w))
            + "[ -n \"$_bt\" ] && tmux capture-pane -p -t \"$_bt\" 2>/dev/null | tail -n 30"
        return await provider.execGuest(probe, timeout: 4) ?? ""
    }

    /// After Esc: when the agent put our queued messages back into its input
    /// box, empty the box and hold them here instead.
    private func reclaimAfterEscape(_ restored: [QueuedMessage], turn: StopTurn) async {
        guard let first = restored.first, let w = provider.activeTabIndex() else { return }
        let target = provider.paneTarget(window: w)
        let probe = PaneTypeGuard.resolve(target)
            + "[ -n \"$_bt\" ] && tmux capture-pane -p -e -t \"$_bt\" 2>/dev/null | tail -n 30"
        func ownInBox() async -> Bool {
            let screen = await provider.execGuest(probe, timeout: 8) ?? ""
            if case .text(let d) = AgentInputBox.content(screen) { return AgentInputBox.isOwn(d, of: first.text) }
            return false
        }
        var inBox = false
        for _ in 0..<8 {
            try? await Task.sleep(nanoseconds: 400_000_000)
            if await ownInBox() { inBox = true; break }
        }
        // A send under way: wait it out (a fat client's can take tens of
        // seconds). One that failed or was held started no turn: the queue
        // omp gave back is still ours to hold, or these messages would age
        // out of the strip undelivered. The box is looked at again, as that
        // send may have left its own text in it (or emptied it).
        var stillInBox = inBox
        if sending {
            for _ in 0..<300 where sending { try? await Task.sleep(nanoseconds: 200_000_000) }
            if stoppedTurnStillCurrent(turn) { stillInBox = await ownInBox() }
        }
        // A turn sent since the Stop: what's in the box may be the user's now.
        guard stoppedTurnStillCurrent(turn) else {
            BACDebug.log("beautified", "after Esc: a turn started since the stop — box left as is")
            return
        }
        guard inBox || stillInBox else {
            BACDebug.log("beautified", "after Esc: queued text not in the input box — left as is")
            return
        }
        // Emptied only while it still shows the queue: one C-u per line (the
        // restore joins them with blank lines).
        if stillInBox {
            let lines = restored.reduce(0) { $0 + $1.text.split(separator: "\n", omittingEmptySubsequences: false).count + 1 }
            await runKeys(Array(repeating: ["C-u"], count: lines + 1))
        }
        let pinned = await provider.pinnedTarget(window: w)
        let ids = Set(restored.map(\.id))
        queueStore.update(queueKey) { l in
            for i in l.indices where ids.contains(l[i].id) {
                l[i].held = true
                l[i].editable = true
                l[i].target = pinned
            }
        }
        BACDebug.log("beautified", "after Esc: \(restored.count) queued message(s) taken back to hold")
    }

    /// The AskUserQuestion round the agent is waiting on right now: the
    /// trailing questions with nothing after them (the tool result only
    /// lands once they're answered), while the tab is still there to answer
    /// in. Empty when the round is answered, declined, or the session gone.
    var pendingQuestionItems: [TranscriptItem] {
        guard provider.activeTabIndex() != nil else { return [] }
        var out: [TranscriptItem] = []
        for item in items.reversed() {
            switch item.kind {
            case .question(let q):
                if q.isResolved { return out }
                out.insert(item, at: 0)
            case .todo: continue          // pinned above the composer, not part of the round
            default: return out
            }
        }
        return out
    }

    /// Answer the live picker with the batch card's key sequence. Only while
    /// the picker is ON SCREEN: keys sent after it closed go into the chat
    /// input and interrupt the tool call, which reads as the user declining.
    func answerQuestions(keys: [String]) async -> Bool {
        guard let idx = provider.activeTabIndex(), !keys.isEmpty else { return false }
        guard await provider.execGuest(CodingTaskEngine.pickerVisibleCommand(tabIndex: idx), timeout: 8) != nil
        else { return false }
        setWorking(true)
        // The session's own window, re-checked before every key.
        let ok = await provider.execGuest(
            PaneTypeGuard.answerKeysCommand(target: provider.paneTarget(window: idx), keys: keys),
            timeout: 60) != nil
        await rescanSoon()
        return ok
    }

    /// Force the throttled terminal scan to run on the next poll (so a card
    /// updates promptly after we send it a keystroke), then poll.
    private func rescanSoon() async {
        lastScanAt = .distantPast
        await poll()
    }

    /// Files dropped on the window, pending as composer attachments (thumbnail
    /// chips) until the user hits Send — TUI parity: the drop attaches, Send
    /// transmits your text plus the staged paths as ONE message.
    @Published var pendingAttachments: [DroppedFile] = [] {
        didSet { if let draftKey { ComposerDrafts[draftKey].attachments = pendingAttachments } }
    }

    /// The images user turns reference by their drop path that this view
    /// doesn't hold yet, from this Mac's record of what it uploaded. A turn
    /// sent from another client shows no thumbnail: the machine's copy is
    /// never read back, since the agent may have changed it.
    private func ensureDropImages() {
        for item in parsedItems {
            guard case .userText(let text) = item.kind else { continue }
            for path in GuestDrop.imagePaths(in: text) where imagesByPath[path] == nil {
                if let kept = DropImageStore.load(GuestDrop.canonical(path)) { imagesByPath[path] = kept }
            }
        }
    }

    /// Drop handler: queue the files as pending attachments. Nothing is sent
    /// until the user hits Send.
    func drop(_ files: [DroppedFile]) {
        pendingAttachments.append(contentsOf: files)
    }

    func removeAttachment(at index: Int) {
        guard pendingAttachments.indices.contains(index) else { return }
        pendingAttachments.remove(at: index)
    }

    /// Send the composer text + any pending attachments as one message: the
    /// attachments are staged in the guest and their paths appended to the text
    /// (just the paths — the agent reads them, like the TUI). Host file paths
    /// pasted/dropped into the TextField are translated the same way.
    func send() {
        let raw = composerText.trimmingCharacters(in: .whitespacesAndNewlines)
        let atts = pendingAttachments
        guard !raw.isEmpty || !atts.isEmpty, !sending else { return }
        // /term is Bromure's, not the agent's: the terminal drawer opens.
        if atts.isEmpty, Self.isTerminalCommand(raw), canOpenTerminal {
            composerText = ""
            showTerminal()
            return
        }
        // A slash command: the TUI answers on screen, not in the transcript.
        let isCommand = raw.hasPrefix("/") && atts.isEmpty && !raw.contains("\n")
        // The agent is asking the user something (an approval, a picker):
        // typing now would answer it — a "1" picks "Approve once", a Return
        // the highlighted option — so the message waits on the strip until
        // the card is answered. The guest re-checks the screen right before
        // every keystroke too (`PaneTypeGuard.typeCommand`).
        if dialogOpen {
            composerText = ""
            pendingAttachments = []
            holdForDialog(raw, attachments: atts)
            return
        }
        dismissCommandOutput()
        composerText = ""
        pendingAttachments = []
        failure = nil
        prompt = nil
        settleRecordedFailure()
        gate.userSending()                // a fresh send supersedes any prior stop
        // A slash command (/model, /cost, /help…) drives the TUI's own overlay;
        // it does NOT start an agent turn. Marking it "working" showed the
        // "Thinking…" cue the moment the command was sent, and — because a
        // slash command writes no transcript and fires no Stop hook — nothing
        // ever cleared it, so the chat sat on a phantom "Thinking…" while the
        // TUI was really waiting on the user inside a menu (the reported
        // desync). Only a real message marks the agent as working.
        // Busy: this message waits its turn — in the agent's own queue, or
        // (an agent whose queue can't be edited) held here until it's idle.
        let queuing = working && !isCommand
        let mode = AgentQueueSupport.mode(for: agentKind)
        let native = queuing && mode != .held
        let editable = !native || mode != .native(recall: nil)
        let queuedPath = currentPath
        let queuedOffset = currentPath.flatMap { buffers[$0]?.end } ?? 0
        let queuedWindow = provider.activeTabIndex()
        // `/compact` is a turn of its own (the model summarizes): working
        // until the screen's busy line goes — it fires no hook to say so.
        if Self.isCompactCommand(raw) { compactingUntil = Date().addingTimeInterval(8) }
        if !isCommand || Self.isCompactCommand(raw) { setWorking(true) }
        sending = true

        // Deterministic guest paths for this batch (computed before staging so
        // the optimistic echo + thumbnails are instant and match what lands),
        // stamped so no later send reuses them.
        let stamp = GuestDrop.stamp()
        let prefixed = atts.map {
            DroppedFile(name: "\(stamp)_\($0.name)", data: $0.data, isImage: $0.isImage, folder: $0.folder)
        }
        let attPaths = prefixed.enumerated().map { GuestDrop.path(index: $0.offset, name: $0.element.name) }
        for (i, f) in prefixed.enumerated() where f.isImage {
            imagesByPath[attPaths[i]] = f.data
            DropImageStore.store(f.data, for: attPaths[i])
        }

        Task { [weak self] in
            guard let self else { return }
            var text = await self.translateHostFiles(in: raw)
            if !attPaths.isEmpty {
                text = text.isEmpty ? attPaths.joined(separator: " ")
                                    : text + " " + attPaths.joined(separator: " ")
            }
            // A slash command is shown by its card, not as a turn: the
            // transcript never carries it as plain text (Claude Code writes
            // a tagged record the parser drops), so an echo would sit there
            // until it aged out.
            if queuing {
                if !prefixed.isEmpty { _ = await self.provider.stage(prefixed) }
                // A held one is typed later — maybe with this chat off
                // screen and the index someone else's: it carries the
                // window it is for, pinned to its stable id.
                var target: PaneTarget?
                if !native, let w = queuedWindow { target = await self.provider.pinnedTarget(window: w) }
                var entry = QueuedMessage(text: text, held: !native, editable: editable,
                                          baseline: self.userTurnCount,
                                          path: queuedPath, offset: queuedOffset, target: target)
                entry.sessionID = self.currentSession?()?.id
                self.bindSessionQueue()
                let key = self.queueKey
                self.queueStore.update(key) { $0.append(entry) }
                let outcome: ChatQueueStore.Outcome = native ? await self.provider.send(text) : .typed
                if native, outcome == .typed {
                    self.gate.turnStarted()
                    self.queueStore.update(key) { l in
                        guard let i = l.firstIndex(where: { $0.id == entry.id }) else { return }
                        l[i].handedOver = true
                        l[i].deliveredAt = Date()
                    }
                    self.sending = false
                    // The turn may already be there: an agent that had just
                    // finished takes it at once. Look now, not at the next poll.
                    await self.poll()
                    return
                }
                if outcome != .typed {
                    // Never typed (a dialog came up, or typing failed):
                    // Bromure holds it, saying why when it can't retry.
                    var pinned: PaneTarget?
                    if let w = queuedWindow { pinned = await self.provider.pinnedTarget(window: w) }
                    self.queueStore.update(key) { l in
                        guard let i = l.firstIndex(where: { $0.id == entry.id }) else { return }
                        l[i].held = true
                        l[i].editable = true
                        l[i].target = pinned
                        switch outcome {
                        case .held: l[i].awaitingAnswer = true
                        case .refused(let r): l[i].failure = ChatQueueStore.failureText(r)
                        case .unconfirmed: l[i].failure = ChatQueueStore.notDeliveredText
                        case .dropped: l[i].failure = Self.notTakenText
                        default: l[i].failure = ChatQueueStore.notTypedText
                        }
                    }
                    await self.rescanSoon()
                }
                self.sending = false
                return
            }
            // The turns before this send: a fat client's send can take tens
            // of seconds, and the turn it makes may be read meanwhile — a
            // failure marked after counted from then would never see it.
            let baseline = self.userTurnCount
            let echo: Int? = isCommand ? nil : self.appendOptimistic(.userText(text))
            if !prefixed.isEmpty { _ = await self.provider.stage(prefixed) }
            let before = isCommand ? await self.provider.captureScreen() : nil
            // Sent exactly as typed: the TUIs run the completion their popup
            // highlights, which is the exact match when the name is right —
            // hence the palette offers only names the agent really has (a
            // trailing space would turn it into a plain message for some).
            let outcome = await self.provider.send(text)
            self.sending = false
            switch outcome {
            case .held:
                // A menu or dialog was up after all: nothing went in. The
                // message waits on the strip until it's answered.
                if let echo { self.removeOptimistic(echo) }
                self.setWorking(false)
                await self.enqueueHeld(text, window: queuedWindow, awaitingAnswer: true, baseline: baseline)
                await self.rescanSoon()
                return
            case .refused(let r):
                // Nothing typed (the tab is gone or someone else's, or no
                // agent holds it): never a phantom bubble — and never
                // silent. Quietly putting the text back in the composer
                // read as "it emptied and nothing happened" (a renamed
                // Sidecar session refused every send). On the strip, with
                // why, to edit or drop.
                if let echo { self.removeOptimistic(echo) }
                self.setWorking(false)
                await self.enqueueHeld(text, window: queuedWindow, awaitingAnswer: false, baseline: baseline,
                                       failure: ChatQueueStore.failureText(r))
                return
            case .unconfirmed:
                // In the agent's box, but its Enter never took: not shown as
                // sent — on the strip, "Not delivered".
                if let echo { self.removeOptimistic(echo) }
                self.setWorking(false)
                await self.enqueueHeld(text, window: queuedWindow, awaitingAnswer: false, baseline: baseline,
                                       failure: ChatQueueStore.notDeliveredText)
                return
            case .dropped:
                // Its Enter never took and the box is empty: the agent
                // didn't keep it. On the strip, "Not delivered" — and gone
                // from it on its own if a turn turns out to carry it.
                if let echo { self.removeOptimistic(echo) }
                self.setWorking(false)
                await self.enqueueHeld(text, window: queuedWindow, awaitingAnswer: false, baseline: baseline,
                                       failure: Self.notTakenText)
                return
            case .failed, .unreachable:
                // Typing it failed (tmux refused it, the machine didn't
                // answer): never shown as sent — it stays on the strip,
                // "Not sent", to edit or drop.
                if let echo { self.removeOptimistic(echo) }
                self.setWorking(false)
                await self.enqueueHeld(text, window: queuedWindow, awaitingAnswer: false, baseline: baseline,
                                       failure: ChatQueueStore.notTypedText)
                return
            case .typed:
                self.gate.turnStarted()
            }
            if isCommand { self.watchCommand(raw, before: before) }
            await self.poll()
        }
    }

    /// The agent is asking the user something right now — an approval or a
    /// picker card, a checklist, a trust dialog, a pending question, a
    /// sign-in method menu — so text typed into its tab would answer it.
    var dialogOpen: Bool {
        if !pendingQuestionItems.isEmpty { return true }
        guard let p = prompt else { return false }
        switch p.kind {
        case .picker, .checklist, .trust: return true
        case .login: return !p.loginMethods.isEmpty || p.awaitingCode
        case .notice: return false
        }
    }

    /// The dialog a held message waits on has a card here to answer it:
    /// a recognized dialog, or the agent's terminal inline.
    var dialogCardShown: Bool { dialogOpen || commandOutput?.live == true }

    /// Close whatever menu holds the queue (the row's "Dismiss (Esc)"):
    /// Esc into the agent's tab, then a fresh look — the held message goes
    /// in once the agent is back at its prompt.
    func dismissAgentDialog() {
        // A command card whose menu is up closes it itself (with Esc).
        if commandOutput?.menu == true || commandOutput?.live == true {
            dismissCommandOutput()
            Task { [weak self] in await self?.rescanSoon() }
            return
        }
        Task { [weak self] in
            guard let self else { return }
            await self.provider.pressKeys(["Escape"])
            try? await Task.sleep(nanoseconds: 400_000_000)
            await self.rescanSoon()
        }
    }

    /// Hold a composer message (and its attachments) because a dialog is
    /// up: staged now, typed once the dialog has closed and the agent is
    /// free.
    private func holdForDialog(_ raw: String, attachments atts: [DroppedFile]) {
        let window = provider.activeTabIndex()
        let stamp = GuestDrop.stamp()
        let prefixed = atts.map {
            DroppedFile(name: "\(stamp)_\($0.name)", data: $0.data, isImage: $0.isImage, folder: $0.folder)
        }
        let attPaths = prefixed.enumerated().map { GuestDrop.path(index: $0.offset, name: $0.element.name) }
        for (i, f) in prefixed.enumerated() where f.isImage {
            imagesByPath[attPaths[i]] = f.data
            DropImageStore.store(f.data, for: attPaths[i])
        }
        sending = true
        Task { [weak self] in
            guard let self else { return }
            var text = await self.translateHostFiles(in: raw)
            if !attPaths.isEmpty {
                text = text.isEmpty ? attPaths.joined(separator: " ")
                                    : text + " " + attPaths.joined(separator: " ")
            }
            if !prefixed.isEmpty { _ = await self.provider.stage(prefixed) }
            await self.enqueueHeld(text, window: window, awaitingAnswer: true)
            self.sending = false
        }
    }

    /// Put `text` on the strip as held by Bromure, for the window it is for
    /// (pinned to its stable id).
    private func enqueueHeld(_ text: String, window: Int?, awaitingAnswer: Bool,
                             baseline: Int? = nil, failure: String? = nil) async {
        var target: PaneTarget?
        if let w = window { target = await provider.pinnedTarget(window: w) }
        // Keyed by the session once it's known, so the strip shows it now.
        bindSessionQueue()
        var q = QueuedMessage(text: text, held: true, editable: true, baseline: baseline ?? userTurnCount,
                              path: currentPath, offset: currentPath.flatMap { buffers[$0]?.end } ?? 0,
                              target: target, failure: failure, awaitingAnswer: awaitingAnswer ? true : nil)
        q.sessionID = currentSession?()?.id
        queueStore.update(queueKey) { $0.append(q) }
        localRevision &+= 1
    }

    // MARK: Slash commands → what the terminal printed

    /// What the TUI printed in answer to a slash command sent from the
    /// composer. Local commands (/help, /cost, /status, /model…) never reach
    /// the transcript, so the chat reads the screen instead — whatever is new
    /// since the command went out, minus the input box and status chrome.
    struct CommandOutput: Equatable {
        let command: String
        var lines: [String]
        /// The TUI opened a menu (a picker, a list to arrow through).
        var menu: Bool
        /// The card IS the terminal right now: the tab's own surface, inline,
        /// so the menu is answered here with the arrow keys and Return.
        var live: Bool
        /// The watch is over; what's here is what the command printed.
        var settled: Bool
        /// The user opened the inline terminal themselves (the card's toggle),
        /// rather than the watch bringing it up for a menu.
        var byHand = false

        /// The card only repeats a dialog the choice card below already
        /// offers (Codex's `/model` showed twice — the inline terminal the
        /// watch had brought up for the menu, then the card): hidden while
        /// that card is up. A terminal the user opened by hand always shows.
        func isRedundant(with prompt: TerminalPrompt?) -> Bool {
            guard !(live && byHand), let prompt else { return false }
            return prompt.kind == .picker || prompt.kind == .checklist
        }

        /// Whether the watch should bring the terminal inline for a menu on
        /// `screen`: not when the menu reads as a choice card (a picker or a
        /// checklist) — the card answers it, natively.
        static func goesLive(menu: Bool, screen: String, agent: String?) -> Bool {
            guard menu else { return false }
            guard let p = TerminalPrompt.detect(inScreen: screen, agent: agent) else { return true }
            return !(p.kind == .picker || p.kind == .checklist)
        }
    }
    @Published var commandOutput: CommandOutput?
    private var commandWatch: Task<Void, Never>?
    private var liveWatch: Task<Void, Never>?
    private var commandBaseline: Set<String> = []
    /// The tab's native terminal surface, for the inline card (nil when the
    /// pane has none — a fat-client mirror, say).
    var inlineTerminal: (() -> NSView?)?
    /// The tmux session behind the inline surface (a "view-…" grouped
    /// session of its own), so tmux's mouse mode can go on for that view
    /// alone while the terminal is inline — the wheel and clicks then act
    /// in the TUI on show — and off again when it folds.
    var inlineTerminalSession: (() -> String?)?

    private func setInlineMouse(_ on: Bool) {
        guard let name = inlineTerminalSession?() else { return }
        let quoted = "'" + name.replacingOccurrences(of: "'", with: "'\\''") + "'"
        Task { [weak self] in
            _ = await self?.provider.execGuest(
                "tmux set-option -t \(quoted) mouse \(on ? "on" : "off") 2>/dev/null; true", timeout: 10)
        }
    }

    /// The TUI's menu is still up as its card goes away or folds: close it
    /// there too (Esc, which every TUI honours), so the chat and the agent
    /// agree on where the conversation stands.
    private func closeTUIMenuIfOpen(_ out: CommandOutput?) {
        guard let out, out.live || out.menu else { return }
        Task { [weak self] in await self?.provider.pressKeys(["Escape"]) }
    }

    func dismissCommandOutput() {
        commandWatch?.cancel(); commandWatch = nil
        liveWatch?.cancel(); liveWatch = nil
        closeTUIMenuIfOpen(commandOutput)
        if commandOutput?.live == true { setInlineMouse(false) }
        if commandOutput != nil {
            withAnimation(.easeOut(duration: 0.15)) { commandOutput = nil }
        }
    }

    /// Grok's data-retention banner, answered from its card: a click on its
    /// own "[Opt out]" / "[Opt in]" button (the only way it takes an answer).
    /// The card goes once the banner leaves the screen (the next scan).
    func answerPrivacyNotice(optIn: Bool) {
        Task { [weak self] in
            guard let self, let idx = self.provider.activeTabIndex() else { return }
            let label = optIn ? AgentScreen.optInButton : AgentScreen.optOutButton
            _ = await self.provider.execGuest(
                PaneTypeGuard.prelude(self.provider.paneTarget(window: idx))
                + "if _bg; then \(AgentScreen.clickLabelCommand(label)); fi; true", timeout: 15)
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            self.lastScanAt = .distantPast
        }
    }

    /// A dialog that didn't fit (`TerminalPrompt.partial`): the agent's own
    /// terminal, inline, to answer it there. Goes away once the dialog does.
    func answerInTerminal() {
        guard inlineTerminal != nil else { return }
        commandWatch?.cancel(); commandWatch = nil
        commandBaseline = []
        withAnimation(.easeOut(duration: 0.15)) {
            commandOutput = CommandOutput(command: "", lines: [], menu: true, live: true,
                                          settled: false, byHand: true)
        }
        setInlineMouse(true)
        watchLive("")
    }

    /// Show the terminal inline for the current command (or fold it back).
    func toggleLiveCommand() {
        guard var out = commandOutput else { return }
        out.live.toggle()
        out.byHand = out.live
        commandWatch?.cancel(); commandWatch = nil
        withAnimation(.easeOut(duration: 0.15)) { commandOutput = out }
        setInlineMouse(out.live)
        if out.live {
            watchLive(out.command)
        } else {
            liveWatch?.cancel(); liveWatch = nil
            // Folded by hand with the menu still up: the agent would sit in it.
            closeTUIMenuIfOpen(out)
        }
    }

    private func watchCommand(_ command: String, before: String?) {
        commandWatch?.cancel()
        liveWatch?.cancel()
        commandBaseline = Set((before ?? "").split(whereSeparator: \.isNewline).map { Self.normalizedLine($0) })
        commandOutput = CommandOutput(command: command, lines: [], menu: false, live: false, settled: false)
        commandWatch = Task { [weak self] in
            // Captures at ~0.7, 1.6, 3, 5, 8 s: fast commands show at once,
            // slow ones (a network call behind /status) still land.
            let gaps: [UInt64] = [700, 900, 1400, 2000, 3000]
            for (i, gap) in gaps.enumerated() {
                try? await Task.sleep(nanoseconds: gap * 1_000_000)
                guard let self, !Task.isCancelled else { return }
                guard var out = self.commandOutput, out.command == command, !out.live else { return }
                let last = i == gaps.count - 1
                if let screen = await self.provider.captureScreen() {
                    out.menu = Self.looksLikeMenu(screen)
                    // Not the conversation re-wrapped by the redraw: only
                    // what the command printed.
                    out.lines = Self.commandLines(screen, excluding: self.commandBaseline, command: command)
                        .filter { !self.transcriptEchoes($0) }
                    // A menu is answered in the terminal — so bring the
                    // terminal here, the moment it shows.
                    if self.inlineTerminal != nil,
                       CommandOutput.goesLive(menu: out.menu, screen: screen, agent: self.agentKind) {
                        out.live = true
                        withAnimation(.easeOut(duration: 0.15)) { self.commandOutput = out }
                        self.setInlineMouse(true)
                        self.watchLive(command)
                        return
                    }
                }
                out.settled = last
                if out != self.commandOutput {
                    withAnimation(.easeOut(duration: 0.15)) { self.commandOutput = out }
                }
            }
        }
    }

    /// While the terminal is inline: fold the card back only once the TUI has
    /// returned to its idle input prompt — never while a menu is still up.
    ///
    /// The fold is judged on whether the screen still `looksLikeMenu`, not on
    /// how much of the opening frame survives. A menu is often multi-step: omp's
    /// `/model` hub keeps the list on screen while Enter assigns a role and only
    /// closes on Esc, and a login flow walks through several panes. Judging
    /// "gone" by the first frame's disappearing lines collapsed the terminal the
    /// instant the menu redrew for its next step, stranding the user mid-flow
    /// (the chat folded to a static card while the TUI still showed the menu).
    /// `looksLikeMenu` already tells a real menu (a footer hint, or a
    /// highlighted row sitting inside a list) from an idle prompt — Claude
    /// Code's input line starts with the same "❯" but has only chrome beneath
    /// it — so it stays live across every step and folds only at the idle
    /// prompt, held for two ticks so a one-frame redraw between steps never
    /// trips it. `sawMenu` guards a slow-drawing picker from folding before it
    /// has even appeared.
    private func watchLive(_ command: String) {
        liveWatch?.cancel()
        liveWatch = Task { [weak self] in
            var sawMenu = false
            var calm = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, var out = self.commandOutput, out.command == command, out.live else { return }
                guard let screen = await self.provider.captureScreen() else { continue }
                if Self.looksLikeMenu(screen) { sawMenu = true; calm = 0; continue }
                // Not a menu any more. Only fold once we've actually seen the
                // menu open, and only after the idle screen holds for two ticks.
                guard sawMenu else { continue }
                calm += 1
                guard calm >= 2 else { continue }
                if command.isEmpty {
                    // Opened to answer a dialog: nothing to show once it's gone.
                    self.setInlineMouse(false)
                    withAnimation(.easeOut(duration: 0.15)) { self.commandOutput = nil }
                    return
                }
                out.live = false
                out.menu = false
                out.settled = true
                self.setInlineMouse(false)
                out.lines = Self.commandLines(screen, excluding: self.commandBaseline, command: command)
                    .filter { !self.transcriptEchoes($0) }
                withAnimation(.easeOut(duration: 0.15)) { self.commandOutput = out }
                return
            }
        }
    }

    nonisolated static func normalizedLine(_ s: Substring) -> String {
        s.trimmingCharacters(in: .whitespaces)
    }

    /// The screen's lines that weren't there before the command, minus box
    /// borders, prompt rows and status bars. Capped so a long help screen
    /// stays a card.
    nonisolated static func commandLines(_ screen: String, excluding baseline: Set<String>,
                                         command: String) -> [String] {
        var out: [String] = []
        for raw in screen.split(whereSeparator: \.isNewline) {
            let line = normalizedLine(raw)
            if line.isEmpty || baseline.contains(line) { continue }
            if isChrome(line) || line == command || line.hasSuffix(" " + command) { continue }
            out.append(String(raw).replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression))
        }
        if out.count > 60 { out = Array(out.prefix(60)) + ["…"] }
        return out
    }

    /// Box borders, prompt rows, status bars.
    nonisolated static func isChrome(_ line: String) -> Bool {
        let box: Set<Character> = ["─", "│", "╭", "╮", "╯", "╰", "┃", "━", "┌", "┐", "└", "┘",
                                   "├", "┤", "═", "║", "╌", "┄", " "]
        if line.allSatisfy({ box.contains($0) }) { return true }
        for p in [">", "❯", "›", "π ", "⏵", "$ "] where line.hasPrefix(p) { return true }
        return false
    }

    /// The footer a picker prints while it's open ("Enter to confirm · Esc
    /// to exit", "↑/↓ providers · Esc close"). Never the idle prompt's own
    /// hints ("? for shortcuts", "esc to interrupt").
    nonisolated static func menuHints(_ screen: String) -> Bool {
        let tail = screen.split(whereSeparator: \.isNewline).suffix(30).joined(separator: "\n")
        let low = AgentPhrases.normalize(tail)
        return AgentPhrases.matches(tail, .footer, agent: nil)
            || (low.contains("arrow") && low.contains("select"))
    }

    /// A menu is open: its footer hints, or the shape of one — a cursor on
    /// one of sibling options at the bottom of the screen (`AgentScreen`),
    /// never the agent's input box, which starts with the same glyph.
    nonisolated static func looksLikeMenu(_ screen: String) -> Bool {
        if menuHints(screen) { return true }
        let lines = screen.split(whereSeparator: \.isNewline).suffix(40).map(String.init)
        return AgentScreen.liveMenu(lines, after: -1) != nil
    }

    /// Rewrite host file paths in `text` to guest paths, uploading each file
    /// — only files the user dropped or pasted as files (`offeredHostPaths`);
    /// a typed path is text, never an upload. Returns `text` unchanged (fast,
    /// no I/O) when it names no such file.
    private func translateHostFiles(in text: String) async -> String {
        let offered = DroppedFile.offeredHostPaths()
        guard !offered.isEmpty else { return text }
        // Only pieces naming an offered file, short enough for a path (a big
        // paste is tens of thousands of tokens, each a file-system lookup).
        // Lines too: the whole-string case (the composer holds just a path,
        // maybe with spaces).
        var hits: [(token: String, file: DroppedFile)] = []
        let stamp = GuestDrop.stamp()
        for tok in DroppedFile.pathCandidates(in: text, offered: offered) {
            guard let url = DroppedFile.hostFileURL(tok, offered: offered),
                  let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count <= DroppedFile.maxBytes else { continue }
            let isImg = UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) ?? false
            hits.append((tok, DroppedFile(name: "\(stamp)_\(url.lastPathComponent)", data: data, isImage: isImg)))
        }
        guard !hits.isEmpty else { return text }
        let staged = await provider.stage(hits.map(\.file))
        guard staged.count == hits.count else { return text }
        var out = text
        for (i, h) in hits.enumerated() {
            out = out.replacingOccurrences(of: h.token, with: staged[i])
            if h.file.isImage {
                imagesByPath[staged[i]] = h.file.data
                DropImageStore.store(h.file.data, for: staged[i])
            }
        }
        return out
    }
}

/// Local provider: runs the transcript + type commands in the workspace VM over
/// vsock (`guestExec`), resolving its window's guest cwd (the transcript
/// store is keyed off it).
@MainActor
final class LocalTranscriptProvider: BeautifiedTranscriptProvider {
    let accent: Color
    private weak var pane: SessionPane?
    /// The tmux window this chat is FOR, never the pane's active tab: a poll
    /// under way when the user switched sessions read the NEW tab's
    /// transcript into the old chat, whose sink saved it as the old
    /// session's copy — shown as that session's opening frame next time.
    private let window: Int

    init(pane: SessionPane, window: Int) {
        self.pane = pane
        self.window = window
        self.accent = Color(hex: pane.profile.color.hexInUI)
    }

    /// The window while the roster still lists it (gone = nothing to read,
    /// and nothing to type into — not somebody else's tab).
    func activeTabIndex() -> Int? {
        pane?.model.tabs.contains { $0.index == window } == true ? window : nil
    }

    func execGuest(_ command: String, timeout: Int) async -> String? {
        guard let pane, let delegate = pane.acDelegate else { return nil }
        return try? await delegate.guestExec(profileID: pane.profile.id, command: command, timeout: timeout)
    }

    func guestFileOp(_ op: [String: Any]) async -> [String: Any]? {
        guard let pane, let delegate = pane.acDelegate else { return nil }
        return try? await delegate.guestFileOp(profileID: pane.profile.id, op: op, timeout: 30)
    }

    /// A Bromure Sidecar types the message itself (`typeOnMachine`); a VM
    /// is typed into step by step from here.
    func typeRemotely(_ target: PaneTarget, _ text: String) async -> RemoteTypeResult {
        guard let pane, let delegate = pane.acDelegate else { return .unsupported }
        return await delegate.typeOnMachine(profileID: pane.profile.id, target: target, text: text)
    }

    func isWorking() -> Bool {
        pane?.model.tabs.first { $0.index == window }?.agentStatus == .working
    }

    func isWorking(window: Int) -> Bool? { pane?.chatIsWorking(window: window) }

    var guestPathNames: [String: String] {
        guard let pane else { return [:] }
        return GuestSharePaths.names(mountNames: SessionDisk.sharedFolders(pane.profile.folderPaths).map(\.mountName))
    }

    /// The Kimi session the engine pinned for the session in this tab (B72):
    /// its own journal, never the folder's newest.
    func transcriptPin(window: Int) -> TranscriptPin {
        pane?.chatTranscriptPin(window: window) ?? TranscriptPin()
    }

    func paneTarget(window: Int) -> PaneTarget {
        pane?.chatPaneTarget(window: window) ?? .index(window)
    }
}

/// The last messages of a chat, bottom-anchored: what shows (and re-flows)
/// while the window is being resized. Equatable, so it re-renders only when
/// its messages change.
private struct ResizePreview: View, Equatable {
    let items: [TranscriptItem]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Spacer(minLength: 0)
            TranscriptRowsView(items: items)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        .clipped()
        .background(Color.platformWindowBackground)
    }
}

/// Reports its window's live resize (start / end) — AppKit tells every
/// view in the window.
private struct LiveResizeObserver: NSViewRepresentable {
    let onChange: (Bool) -> Void

    func makeNSView(context: Context) -> Probe {
        let v = Probe()
        v.onChange = onChange
        return v
    }

    func updateNSView(_ v: Probe, context: Context) { v.onChange = onChange }

    final class Probe: NSView {
        var onChange: ((Bool) -> Void)?
        override func viewWillStartLiveResize() {
            super.viewWillStartLiveResize()
            onChange?(true)
        }
        override func viewDidEndLiveResize() {
            super.viewDidEndLiveResize()
            onChange?(false)
        }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

/// The delegation panel under a chat, isolated in its own view so the
/// store reads it needs (sessions, delegations — busy in a fat client's
/// mirror) don't re-render the transcript.
private struct DelegationPanelHost: View {
    @ObservedObject var model: BeautifiedSessionModel

    var body: some View {
        if let store = model.delegationStore, let me = model.currentSession?() {
            DelegationPanel(store: store, sessions: model.sessionStore, session: me,
                            accent: model.accent,
                            workspaceName: model.workspaceName,
                            remote: model.remoteDelegations?() ?? [],
                            open: { model.openSession?($0) },
                            answer: model.answerDelegation)
        }
    }
}

/// The beautified pane: a live, auto-scrolling transcript of the agent + a
/// A transcript sent to its tail stays there until the user scrolls it
/// away. Where the tail is can't tell the two apart: the jump is made
/// against estimated row heights, and as the lazy rows are measured the
/// tail moves — short of the view (stuck mid-chat) or past it (blank) —
/// for seconds in a grid of busy cells. So it's the user's own wheel or
/// drag over this scroll view that decides (`probe` marks where it is).
/// `__shot-ui chat-indicators`: see `TailFollow.assumeUserScrolling`.
enum ChatScrollDebug {
    static func assumeUserScrolling() { TailFollow.assumeUserScrolling = true }
}

private final class TailFollow {
    /// Follow the tail through layout drift.
    var sticky = true
    /// The tail marker's last reported position (nil: unloaded by the lazy
    /// stack). The watchdog reads it: a view stuck blank reports nothing
    /// new, so the preference callback alone never gets to fix it.
    var lastMarker: CGFloat?
    /// The user is scrolling this transcript: a wheel or drag over it
    /// just now (a wheel notch scrolls on for a few frames after it).
    /// `__shot-ui chat-indicators`: scrolling from code counts as the user's.
    static var assumeUserScrolling = false
    var userScrolling: Bool {
        if Self.assumeUserScrolling { return true }
        guard let v = probe.view, let e = Self.lastEvent, e.window === v.window,
              Date().timeIntervalSince(e.at) < 0.4 else { return false }
        return v.bounds.contains(v.convert(e.location, from: nil))
    }
    let probe = TailFollowProbe.Box()
    /// The transcript's laid-out height. Kept here, not in view state: it
    /// changes on every re-measure of the lazy rows, and as state each
    /// change re-rendered the view that re-measures them.
    var contentHeight: CGFloat = 0

    // MARK: Corrective scrolls
    //
    // Every scroll the view makes on its own (follow the tail, snap back
    // from past the end, the watchdog) goes through `snap`: never inside
    // the layout pass that noticed the drift (a scroll there re-runs the
    // lazy placement in the same transaction — at a narrow column, where
    // rows re-measure by whole screens, it never converged and the app
    // froze), at most one pending, and only so many in a row before it
    // waits for something new (B23).

    private var snapPending = false
    private var snapAnimated = false
    private var snapsInBurst = 0
    private var burstStart = Date.distantPast
    /// Snaps allowed per burst before backing off; a burst is `burstWindow`.
    static let snapBudget = 6
    static let burstWindow: TimeInterval = 1.0
    /// Snaps given up on: the next is allowed after `backoffUntil`.
    private(set) var backoffUntil = Date.distantPast
    /// How many snaps were refused for the budget (debug geometry).
    private(set) var refused = 0

    /// Scroll to the tail on the next turn of the main queue. Coalesced
    /// (one pending at a time) and budgeted: a layout that keeps moving
    /// the tail gets `snapBudget` tries a second, then a pause.
    func snap(_ perform: @escaping (_ animated: Bool) -> Void, animated: Bool = false) {
        if animated { snapAnimated = true }
        guard !snapPending else { return }
        let now = Date()
        guard now >= backoffUntil else { refused += 1; return }
        if now.timeIntervalSince(burstStart) > Self.burstWindow {
            burstStart = now
            snapsInBurst = 0
        }
        snapsInBurst += 1
        if snapsInBurst > Self.snapBudget {
            backoffUntil = now.addingTimeInterval(Self.burstWindow)
            refused += 1
            return
        }
        snapPending = true
        DispatchQueue.main.async { [self] in
            snapPending = false
            let a = snapAnimated
            snapAnimated = false
            perform(a)
        }
    }

    /// Something new happened (content, the user, a size): a fresh budget.
    func resetBudget() {
        snapsInBurst = 0
        backoffUntil = .distantPast
    }

    private struct UserEvent { let at: Date; weak var window: NSWindow?; let location: NSPoint }
    private static var lastEvent: UserEvent?
    private static var monitor: Any?
    /// One monitor for all transcripts: it only notes the last wheel/drag.
    static func watchUserScrolls() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .leftMouseDragged]) { e in
            lastEvent = UserEvent(at: Date(), window: e.window, location: e.locationInWindow)
            return e
        }
    }
}

/// "Catching up…" over a chat shown from its cached history.
private struct CatchingUpPill: View {
    var body: some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.mini)
            Text(NSLocalizedString("Catching up…", comment: "beautified: cached history shown, fetching the latest"))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Capsule().fill(.regularMaterial))
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08)))
        .shadow(color: .black.opacity(0.10), radius: 6, y: 2)
    }
}

/// An inert view behind a transcript's scroll view: where it sits is where
/// the user's scrolling counts as theirs.
/// Drops a click on a card that moved a moment ago: the pointer was aimed
/// at what sat there before the layout shifted (a queue row came in and
/// pushed the approval card up a row — "Approve once" became "Reject").
final class LayoutShiftGuard {
    /// How long after a move clicks are refused.
    static let settle: TimeInterval = 0.45
    private(set) var movedAt = Date.distantPast
    private var lastY: CGFloat?

    /// The card's position now. Appearing counts as a move (it came in
    /// under a pointer aimed at something else).
    func note(_ y: CGFloat, now: Date = Date()) {
        if lastY.map({ abs($0 - y) > 1 }) ?? true { movedAt = now }
        lastY = y
    }

    func allows(now: Date = Date()) -> Bool { now.timeIntervalSince(movedAt) >= Self.settle }
}

/// The chat's rows for the last inputs: a render with the same items,
/// width step and expanded messages reuses them instead of cutting every
/// reply again (the body runs on every model change).
final class TranscriptRowsMemo {
    /// Above which rows a day or a long pause is marked, for `cached`.
    private(set) var markers: [Int: TranscriptTimeMarker] = [:]
    private var items: [TranscriptItem] = []
    private var chunkLimit = -1
    private var expanded: Set<Int> = []
    private var cached = TranscriptLayout()

    func layout(_ items: [TranscriptItem], chunkLimit: Int, expanded: Set<Int>) -> TranscriptLayout {
        if chunkLimit == self.chunkLimit, expanded == self.expanded, items == self.items { return cached }
        self.items = items
        self.chunkLimit = chunkLimit
        self.expanded = expanded
        cached = TranscriptRow.layout(items, chunkLimit: chunkLimit, expanded: expanded)
        markers = TranscriptTimeline.markers(cached.rows)
        return cached
    }
}

/// Reports where a timed row sits (`RowTimesKey`); nothing for an untimed one.
private struct RowTimeProbe: ViewModifier {
    let date: Date?
    let space: String
    func body(content: Content) -> some View {
        if let date {
            content.background(GeometryReader { g in
                Color.clear.preference(key: RowTimesKey.self,
                                       value: [.init(date: date, minY: g.frame(in: .named(space)).minY)])
            })
        } else {
            content
        }
    }
}

private struct TailFollowProbe: NSViewRepresentable {
    final class Box { weak var view: NSView? }
    final class Inert: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
    let box: Box
    func makeNSView(context: Context) -> NSView {
        TailFollow.watchUserScrolls()
        let v = Inert()
        box.view = v
        return v
    }
    func updateNSView(_ v: NSView, context: Context) { box.view = v }
}

/// Codex-desktop-style composer. Mounted into the pane's container by
/// `SessionPane.updateNativeTerminalMount()` when the view mode is `.beautified`.
struct BeautifiedSessionView: View {
    /// How long the "While you were away" panel shows before it goes.
    static let whileAwayShownNanos: UInt64 = 3_000_000_000
    @ObservedObject var model: BeautifiedSessionModel
    /// Which parts to draw. A room's grid shows transcripts only and one
    /// composer below, addressed to the Switchboard or the focused cell.
    enum Parts { case all, transcript, composer }
    var parts: Parts = .all
    /// Overrides "Message <agent>…" (a room's composer names its target).
    var placeholder: String? = nil
    /// The delegation panel under the transcript. Off in a room's grid:
    /// a cell is a few lines tall and the panel took all of them.
    var delegations: Bool = true
    @State private var dropTargeted = false
    /// Keyboard highlight in the "/" palette.
    @State private var paletteIndex = 0
    /// The view shows the tail (within a small slack): new content keeps
    /// it there. Scrolled up to read, it stays put — only the user's own
    /// turn (`localRevision`) or a card needing them pulls it back down.
    @State private var pinnedToBottom = true
    /// Words to scroll to once they have loaded (opened from a search).
    @State private var pendingFind: String?
    /// The window is being live-resized: render the tail only.
    @State private var liveResizing = false
    /// Just mounted (a layout switch, a zoom, a tab): the first frame shows
    /// the tail, the full history follows right after — the switch is
    /// instant and the rest fills in behind it.
    @State private var settled = false
    /// The tail shown while the window is dragged, prepared ahead.
    @State private var previewItems: [TranscriptItem] = []
    /// The transcript's size, and the size it holds during a drag.
    @State private var transcriptSize: CGSize = .zero
    @State private var resizeFrozen: CGSize?
    /// The chat's rows, kept between renders (a reference: never re-renders).
    @State private var rowsMemo = TranscriptRowsMemo()
    /// What's new on arriving (the panel), and where it begins (the divider,
    /// which stays after the panel is put away).
    @State private var whileAway: UnseenSummary?
    /// The pointer is over the "While you were away" panel: it stays.
    @State private var hoveringAway = false
    @State private var newSince: Date?
    @State private var arrival = ChatArrivalTracker()
    /// Held, not observed: only `ScrubLabelView` observes it. As a @StateObject
    /// here, each change of the label would re-run this whole view, and every
    /// row's position report with it.
    @State private var scrub = ScrubLabelState()
    @State private var threadMemo = SwitchboardThreadMemo()
    @State private var threading: SwitchboardThreadingInputs?
    /// The Switchboard's chain on show alone (nil: the whole conversation).
    @State private var threadFilter: String?
    /// The filter was cleared to show a search hit: stay there, not at the end.
    @State private var keepPlaceOnFilterChange = false

    /// The newest items the chat lays out: at most `limit` of them, and
    /// newer-to-older until about `chars` of text (`renderWeight`) — the
    /// item that crosses the budget still shows (a huge reply is never
    /// cut off), and so do at least two.
    static func renderWindow(_ items: [TranscriptItem], limit: Int, chars: Int,
                             expanded: Set<Int> = []) -> [TranscriptItem] {
        var total = 0
        var n = 0
        for item in items.suffix(max(0, limit)).reversed() {
            if n >= 2, total >= chars { break }
            total += renderWeight(item, expanded: expanded.contains(item.id))
            n += 1
        }
        return Array(items.suffix(n))
    }

    /// What an item costs the eager rows: what of it shows — the agent's
    /// reply up to its Show all (`TranscriptRow.expandedChars`, all of it
    /// opened); a message of yours, its collapsed preview or opened start;
    /// a tool call, its result or a thought folds into an activity line, a
    /// small fixed cost.
    static func renderWeight(_ item: TranscriptItem, expanded: Bool = false) -> Int {
        switch item.kind {
        case .assistantText(let t): return expanded ? t.utf16.count : min(t.utf16.count, TranscriptRow.expandedChars)
        case .userText(let t):
            return min(t.utf16.count, expanded ? TranscriptRow.expandedChars : TranscriptRow.chunkChars * 3 / 2)
        default: return 120
        }
    }

    static func renderWeight<S: Sequence>(_ items: S) -> Int where S.Element == TranscriptItem {
        items.reduce(0) { $0 + renderWeight($1) }
    }

    /// The last messages up to about two screens of text (by characters;
    /// at most 12, at least 2): what re-flows while a window is dragged.
    static func resizeTail(_ items: [TranscriptItem], limit: Int) -> [TranscriptItem] {
        var chars = 0
        var n = 0
        for item in items.suffix(limit).reversed() {
            n += 1
            chars += item.approximateLength
            if n >= 12 || (n >= 2 && chars >= 8_000) { break }
        }
        return Array(items.suffix(n))
    }
    @State private var viewportHeight: CGFloat = 0
    /// Keeps the tail on show through layout drift until the user scrolls
    /// (a reference: flipping it must not re-render the view).
    @State private var tailFollow = TailFollow()
    /// ⌃` → this chat's terminal drawer, when the keys are inside this chat.
    @State private var terminalHotkey = ChatTerminalHotkey()
    @State private var chatHeight: CGFloat = 0
    private static let scrollSpace = "beautified-scroll"

    /// What's typed after a leading "/" — the palette shows for it until a
    /// space (the command is chosen) or a newline.
    private var paletteQuery: String? {
        model.composer.shape.palette
    }
    /// "@…" being typed as the last word: the sessions with a nickname
    /// that match, for the composer to complete ("Ask @seclio to…"). Never
    /// inside a slash command; gone once the word is closed with a space.
    private var mentionQuery: String? {
        guard model.peerMentions != nil else { return nil }
        return model.composer.shape.mention
    }
    /// Every session but this one: by its nickname, or by the name it
    /// would get (tagged so), matched on the name or the title. Named
    /// sessions first.
    private var mentionMatches: [SlashCommand] {
        guard let q = mentionQuery, let peers = model.peerMentions?() else { return [] }
        return PeerMentionCompletion.paletteRows(q, in: peers)
    }
    private var mentionMode: Bool { paletteQuery == nil && mentionQuery != nil }
    private var paletteCommands: [SlashCommand] {
        if mentionMode { return mentionMatches }
        guard let q = paletteQuery, !model.paletteSlashCommands.isEmpty else { return [] }
        return SlashCommandCatalog.matches(q, in: model.paletteSlashCommands)
    }
    private var paletteVisible: Bool { !paletteCommands.isEmpty }
    private var paletteCurrent: SlashCommand? {
        let cmds = paletteCommands
        return cmds.indices.contains(paletteIndex) ? cmds[paletteIndex] : cmds.first
    }

    /// Put the command into the composer. One that takes text gets a trailing
    /// space (the palette closes, the user types on); a bare one stays exact
    /// so ↩ sends it. A mention replaces the "@…" being typed, plus a space
    /// to go on with the sentence.
    private func complete(_ c: SlashCommand) {
        if mentionMode {
            // A session without a nickname gets the proposed one now, so
            // the "@name" being typed is one an agent can resolve.
            if let peer = model.peerMentions?().first(where: { $0.nick == c.name }), !peer.assigned {
                model.assignNickname?(peer.sessionID, peer.nick)
            }
            model.composerText = PeerMentionCompletion.complete(model.composerText, with: c.name)
            return
        }
        model.composerText = "/" + c.name + (c.takesArgument ? " " : "")
    }

    /// The palette's keys, offered by the composer before it acts on them.
    /// Arrows move the highlight, Tab completes, ↩ completes a partial
    /// command (an exact match falls through and the composer sends it),
    /// Escape clears. False = not the palette's key, the composer's own.
    private func handlePaletteKey(_ key: ComposerKey) -> Bool {
        switch key {
        case .up:
            guard paletteVisible else { return false }
            paletteIndex = max(0, paletteIndex - 1); return true
        case .down:
            guard paletteVisible else { return false }
            paletteIndex = min(paletteCommands.count - 1, paletteIndex + 1); return true
        case .tab:
            guard paletteVisible, let c = paletteCurrent else { return false }
            complete(c); return true
        case .enter:
            guard paletteVisible, let c = paletteCurrent else { return false }
            if mentionMode { complete(c); return true }
            guard c.name != paletteQuery else { return false }
            complete(c); return true
        case .escape:
            guard paletteVisible else { return false }
            if mentionMode {
                // Drop just the "@…" being typed; the sentence stays.
                model.composerText = PeerMentionCompletion.dismiss(model.composerText)
            } else {
                model.composerText = ""
            }
            return true
        }
    }

    /// While the agent asks something (an approval, a picker), the queue
    /// strip sits ABOVE the transcript: a held message landing there takes
    /// its room from the top, and the bottom-anchored card stays put. Under
    /// the transcript it pushed the card up a row per message, so a click
    /// aimed at "Approve once" landed on "Reject".
    private var queueStripOnTop: Bool { parts == .all && model.dialogOpen }

    @ViewBuilder
    private var queueStrip: some View {
        QueuedMessagesStrip(queued: model.queued, agent: model.agentDisplayName,
                            accent: model.accent,
                            onEdit: { model.editQueued($0) },
                            onDelete: { model.deleteQueued($0) },
                            dialogCardShown: model.dialogCardShown,
                            onAnswerInTerminal: model.inlineTerminal != nil ? { model.answerInTerminal() } : nil,
                            onDismissDialog: { model.dismissAgentDialog() })
    }

    var body: some View {
        VStack(spacing: 0) {
            if queueStripOnTop, !model.queued.isEmpty {
                queueStrip
                Divider().opacity(0.5)
            }
            if parts != .composer {
                transcriptParts
                    .environment(\.changesSessionID, model.currentSession?()?.id)
            }
            if parts != .transcript {
                // Its own observer: typing re-renders the composer, never
                // the transcript above it (`BeautifiedSessionModel.composer`).
                ComposerObserver(composer: model.composer) {
                    VStack(spacing: 0) { composerParts }
                        .animation(.easeOut(duration: 0.15), value: paletteVisible)
                        .onChange(of: paletteQuery) { _, _ in paletteIndex = 0 }
                }
            }
        }
        .animation(.spring(response: 0.34, dampingFraction: 0.86), value: model.terminalShown)
        .background {
            GeometryReader { g in
                Color.clear
                    .onAppear { chatHeight = g.size.height }
                    .onChange(of: g.size.height) { _, h in chatHeight = h }
            }
        }
        .background(ChatFrameAnchor(box: terminalHotkey.anchor))
        .onAppear {
            guard parts != .composer else { return }
            terminalHotkey.install { [weak model] in
                guard let model, model.canOpenTerminal else { return false }
                if model.terminalShown { hideTerminalAndRefocus() } else { model.showTerminal() }
                return true
            }
        }
        .onDisappear { terminalHotkey.remove() }
        .onChange(of: model.terminalShown) { _, shown in
            if !shown { terminalHotkey.focusComposer() }
        }
        // A chat surface, not a terminal: opaque so it never picks up the
        // window's terminal-translucency (which reads as a gray scrim here).
        // The canvas tone — the composer card is the white thing on it.
        .background(Color.platformWindowBackground)
        // Drop images or text-based files anywhere in the window → staged in
        // the guest and handed to the agent (the same thing the TUI does).
        .onDrop(of: [.fileURL, .image], isTargeted: $dropTargeted) { providers in
            parts == .transcript ? false : handleDrop(providers)
        }
        .overlay {
            if dropTargeted {
                ZStack {
                    Color.accentColor.opacity(0.08)
                    VStack(spacing: 8) {
                        Image(systemName: "arrow.down.doc").font(.system(size: 30))
                        Text(NSLocalizedString("Drop to attach", comment: "drop hint"))
                            .font(.system(size: 13, weight: .medium))
                    }
                    .foregroundStyle(Color.accentColor)
                }
                .allowsHitTesting(false)
            }
        }
    }

    /// The Switchboard's conversation told apart by session; nil for any other chat.
    /// Reads no store: a store read in a body re-runs the whole transcript on every
    /// change to it, and over a fat client that's every snapshot (see `refreshThreading`).
    private var threaded: ThreadedConversation? {
        guard let threading else { return nil }
        return threadMemo.conversation(model.items, aliases: threading.aliases)
    }

    /// What threading takes from the session store, looked at once a moment off
    /// the render path, and written only when it has changed.
    private func refreshThreading() {
        guard let me = model.currentSession?(), me.isSwitchboard, let store = model.sessionStore else {
            if threading != nil { threading = nil }
            return
        }
        let next = SwitchboardThreadingInputs(sessions: store.sessions)
        if next != threading { threading = next }
    }

    @ViewBuilder
    private var transcriptParts: some View {
            if let conversation = threaded, !conversation.threads.isEmpty {
                SwitchboardThreadBar(
                    conversation: conversation, filter: $threadFilter,
                    waiting: threading?.waiting ?? [],
                    onOpen: model.openSession)
                    .onAppear { if let picked = SwitchboardThreadsPreview.picked { threadFilter = picked } }
            }
            transcript
                // A window drag: the full transcript holds its size (no
                // re-layout) and hides; a small preview of its tail — kept
                // built all along, refreshed every 2 s — takes over and
                // re-flows live. No teardown or rebuild when the drag starts,
                // one layout at the final size when it ends.
                .frame(width: resizeFrozen?.width, height: resizeFrozen?.height, alignment: .topLeading)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .opacity(liveResizing ? 0 : 1)
                .overlay {
                    ResizePreview(items: previewItems)
                        .equatable()
                        .opacity(liveResizing ? 1 : 0)
                        .allowsHitTesting(false)
                }
                .overlay(alignment: .top) {
                    GuestUnresponsiveBanner(profileID: model.currentSession?()?.profileID)
                }
                // Shown from what was on hand; the latest round is on its way.
                // In the top-right corner, clear of where a line begins (centred
                // it sat on the first transcript line right after a switch).
                .overlay(alignment: .topTrailing) {
                    ZStack {
                        if model.catchingUp, !model.items.isEmpty {
                            CatchingUpPill()
                                .padding(.top, 8)
                                .padding(.trailing, 14)
                                .transition(.opacity.combined(with: .move(edge: .top)))
                                .allowsHitTesting(false)
                        }
                    }
                    // The pill only: the history lands in the same update,
                    // and animating the transcript's layout with it fought
                    // the tail follow.
                    .animation(.easeOut(duration: 0.2), value: model.catchingUp)
                }
                .clipped()
                .background {
                    GeometryReader { g in
                        Color.clear
                            .onAppear { transcriptSize = g.size }
                            .onChange(of: g.size) { _, new in transcriptSize = new }
                    }
                }
                .background(LiveResizeObserver { resizing in
                    resizeFrozen = resizing ? transcriptSize : nil
                    liveResizing = resizing
                })
                .task {
                    // After the first frame is up: the whole history.
                    if !settled {
                        try? await Task.sleep(nanoseconds: 150_000_000)
                        settled = true
                    }
                    // The resize preview, kept ready (at most 2 s behind).
                    while !Task.isCancelled {
                        let tail = Self.resizeTail(threaded?.items(in: threadFilter) ?? model.items, limit: model.renderLimit)
                        if tail != previewItems { previewItems = tail }
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                    }
                }
            // omp keeps its TODO pinned at the bottom at all times; the inline
            // card otherwise scrolls up out of view (the transcript auto-sticks
            // to the tail). Pin the current todo here, above the composer.
            if let todo = pinnedTodo { todoPinPanel(todo) }
            // What this session delegated (and to whom it answers), kept
            // in sight the same way.
            // Its own view: it reads the session and delegation stores,
            // which change with every mirror push — only the panel should
            // re-render then, not the whole transcript above it.
            if delegations { DelegationPanelHost(model: model) }
            // /term: a shell in this session's folder, right above the composer.
            if model.terminalShown {
                ScratchTerminalDrawer(model: model,
                                      maxHeight: max(160, chatHeight * 0.72),
                                      onHide: { hideTerminalAndRefocus() })
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
    }

    private func hideTerminalAndRefocus() {
        model.hideTerminal()
    }

    @ViewBuilder
    private var composerParts: some View {
            if paletteVisible {
                SlashCommandPalette(
                    commands: paletteCommands,
                    agentName: mentionMode
                        ? NSLocalizedString("sessions you can ask", comment: "mention palette")
                        : model.agentDisplayName,
                    highlighted: paletteIndex,
                    onPick: { c in
                        let mention = mentionMode
                        complete(c)
                        if !mention && !c.takesArgument { model.send() }
                    },
                    onHover: { paletteIndex = $0 },
                    prefix: mentionMode ? "@" : "/",
                    title: mentionMode ? NSLocalizedString("Sessions", comment: "mention palette") : nil)
                .padding(.horizontal, 12)
                .padding(.bottom, 6)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            Divider().opacity(0.5)
            if !model.queued.isEmpty, !queueStripOnTop { queueStrip }
            if !model.pendingAttachments.isEmpty {
                PendingAttachmentChips(files: model.pendingAttachments,
                                       onRemove: { model.removeAttachment(at: $0) })
                    .padding(.horizontal, 14)
                    .padding(.top, 8)
            }
            ChatComposer(
                placeholder: placeholder ?? (model.agentDisplayName.isEmpty
                    ? NSLocalizedString("Message the agent… (or drop files)", comment: "beautified composer")
                    : String(format: NSLocalizedString("Message %@… (or drop files)", comment: "beautified composer"),
                             model.agentDisplayName)),
                text: Binding(get: { model.composer.text }, set: { model.composerTyped($0) }),
                autofocus: true,
                busy: model.sending,
                accent: model.accent,
                canSendEmpty: !model.pendingAttachments.isEmpty,
                working: model.working,
                onStop: { model.interrupt() },
                onKey: { handlePaletteKey($0) },
                onPasteFiles: { model.drop($0) },
                onSend: { model.send() })
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
    }

    /// A board task's opening brief, shown at the top while the chat has no
    /// turn of the user's to carry it (the agent died at launch, or Kimi's
    /// brief is typed in once it's up).
    private var taskBrief: BoardTaskLink? {
        guard !model.canLoadEarlier,
              !model.items.contains(where: { if case .userText = $0.kind { true } else { false } }),
              let link = model.boardTask?(), !(link.brief.isEmpty && link.title.isEmpty) else { return nil }
        return link
    }

    /// "Loading conversation…", or why it couldn't be read with Retry —
    /// for a chat with nothing on show yet.
    @ViewBuilder
    private var historyStatusRow: some View {
        if let issue = model.loadIssue {
            VStack(spacing: 8) {
                Image(systemName: issue == .failed ? "exclamationmark.triangle" : "questionmark.folder")
                    .font(.system(size: 22)).foregroundStyle(.secondary)
                Text(issue == .failed
                     ? NSLocalizedString("Couldn't load this conversation — the machine didn't answer in time.",
                                         comment: "beautified: transcript reads keep failing or timing out")
                     : NSLocalizedString("This session's conversation wasn't found on its machine.",
                                         comment: "beautified: the agent works but no transcript file is found"))
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button(NSLocalizedString("Retry", comment: "beautified: read the conversation again")) {
                    model.retryLoad()
                }
                .controlSize(.small)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
        } else {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(NSLocalizedString("Loading conversation…", comment: "beautified: first transcript read in flight"))
                    .font(.system(size: 12)).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
        }
    }

    /// "12.3 MB".
    nonisolated static func megabytes(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    @ViewBuilder
    private var taskBriefRow: some View {
        if let brief = taskBrief {
            TaskBriefCard(link: brief, accent: model.accent).id("beautified-task-brief")
        }
    }

    @ViewBuilder
    private var transcript: some View {
        if model.items.isEmpty && !model.working && model.failure == nil && model.prompt == nil && taskBrief == nil {
            VStack(spacing: 10) {
                if model.loadIssue != nil {
                    historyStatusRow
                } else if model.loading {
                    ProgressView()
                    Text(NSLocalizedString("Loading transcript…", comment: "beautified"))
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                } else {
                    Image(systemName: "text.bubble")
                        .font(.system(size: 30)).foregroundStyle(.tertiary)
                    Text(model.agentDisplayName.isEmpty
                         ? NSLocalizedString("Say what you need — the agent is listening.",
                                             comment: "beautified empty")
                         : String(format: NSLocalizedString("%@ is ready. Say what you need.",
                                                            comment: "beautified empty"),
                                  model.agentDisplayName))
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    // EAGER rows, windowed by `renderWindow` (a few screens of
                    // text; "Show earlier" widens it). Never a LazyVStack: its
                    // rows' heights are estimates until drawn (a long chat's
                    // estimate was 75 % off), and every placement that drew
                    // one moved the content under the scroll anchor, so the
                    // next placement drew a different set — rows inserted
                    // and removed, their transition phases committed as new
                    // transactions, the selectable text's AppKit field
                    // re-measured each time — and SwiftUI looped in ONE
                    // flush of the hosting view, forever (P0: the app at
                    // 100 % CPU with its control socket dead; a 21 KB ⌘V
                    // that grew the composer set it off). An eager stack
                    // has no visible set to flip. Scrolling stays cheap
                    // because the window is bounded by text, not by items
                    // (`__bench-scroll … --chat --scroll-timing`).
                    VStack(alignment: .leading, spacing: 14) {
                        // While the window is being resized, only the last
                        // couple of screens re-flow live; the rest comes back
                        // when the drag ends.
                        let conversation = threaded
                        let source = conversation?.items(in: threadFilter) ?? model.items
                        let visible = !settled
                            ? Self.resizeTail(source, limit: model.renderLimit)
                            : Self.renderWindow(source, limit: model.renderLimit, chars: model.renderChars,
                                                expanded: model.expandedMessages)
                        let hidden = source.count - visible.count
                        if hidden > 0 || model.canLoadEarlier {
                            HStack {
                                Spacer()
                                Button {
                                    // Keep the reading position: the first row
                                    // on show stays where it is after rows land
                                    // above it.
                                    let anchor = visible.first(where: { !Self.isTodo($0) })?.id
                                    tailFollow.sticky = false
                                    if hidden > 0 {
                                        model.renderLimit += BeautifiedSessionModel.renderStep
                                        model.renderChars += BeautifiedSessionModel.renderCharStep
                                        DispatchQueue.main.async {
                                            if let anchor { proxy.scrollTo(anchor, anchor: .top) }
                                        }
                                    } else {
                                        Task {
                                            await model.loadEarlier()
                                            if let anchor { proxy.scrollTo(anchor, anchor: .top) }
                                        }
                                    }
                                } label: {
                                    if model.loadingEarlier {
                                        HStack(spacing: 6) {
                                            ProgressView().controlSize(.small)
                                            if model.transcriptFileSize > 0 {
                                                Text(String(format: NSLocalizedString(
                                                    "Loading earlier conversation… (%@ of %@)",
                                                    comment: "beautified history: bytes held of the transcript file's size"),
                                                    Self.megabytes(model.historyHeldBytes),
                                                    Self.megabytes(model.transcriptFileSize)))
                                            }
                                        }
                                    } else if hidden > 0 {
                                        let n = max(1, Self.renderWindow(
                                            source,
                                            limit: model.renderLimit + BeautifiedSessionModel.renderStep,
                                            chars: model.renderChars + BeautifiedSessionModel.renderCharStep,
                                            expanded: model.expandedMessages).count
                                            - visible.count)
                                        Label(n == 1
                                              ? NSLocalizedString("Show 1 earlier message",
                                                                  comment: "beautified history")
                                              : String(format: NSLocalizedString("Show %d earlier messages",
                                                                                 comment: "beautified history"), n),
                                              systemImage: "arrow.up.circle")
                                    } else {
                                        Label(NSLocalizedString("Load earlier conversation",
                                                                comment: "beautified history"),
                                              systemImage: "arrow.up.circle")
                                    }
                                }
                                .buttonStyle(.plain)
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .disabled(model.loadingEarlier)
                                Spacer()
                            }
                            .id("beautified-load-earlier")
                        }
                        taskBriefRow
                        // The round the agent is waiting on is one live card
                        // (pick, then Submit) instead of its static questions.
                        let live = model.pendingQuestionItems
                        let liveIDs = Set(live.map(\.id))
                        // The consolidated todo is shown pinned above the
                        // composer, not inline (where it scrolls away). Tool
                        // calls and thinking fold into one line per run.
                        // Long replies cut to about a screen at THIS width
                        // (a narrow column wraps a piece into many screens).
                        // Built once per change of the items, width step or
                        // expanded messages — not on every render.
                        let chunkLimit = TranscriptRow.chunkLimit(forWidth: transcriptSize.width - 40)
                        let layout = rowsMemo.layout(visible.filter { !Self.isTodo($0) && !liveIDs.contains($0.id) },
                                                     chunkLimit: chunkLimit, expanded: model.expandedMessages)
                        let rows = layout.rows
                        let liveRun = model.working ? rows.last.flatMap { r -> Int? in
                            if case .activity = r { return r.id } else { return nil }
                        } : nil
                        let lastUserID = visible.last(where: {
                            if case .userText(let t) = $0.kind { return !DelegationNotice.isHostAside(t) } else { return false }
                        })?.id
                        // A reply cut into rows: Copy on ANY of its rows
                        // takes the whole reply (`layout.replies`).
                        let markers = rowsMemo.markers
                        let newRow = newSince.flatMap { UnseenSummary.firstRow(rows, since: $0) }
                        // Filtered to one chain, every row is about it: no headers.
                        let threadHeaders = conversation?.effective(threadFilter) == nil ? (conversation?.headers(rows) ?? [:]) : [:]
                        ForEach(rows) { row in
                            if let marker = markers[row.id] {
                                TranscriptTimeMarkerRow(marker: marker)
                            }
                            if row.id == newRow, let newSince {
                                TranscriptNewDivider(since: newSince).id(Self.newDividerID)
                            }
                            if let conversation, let keys = threadHeaders[row.id] {
                                SwitchboardThreadHeader(threads: keys.compactMap(conversation.thread),
                                                        onPick: { threadFilter = $0 })
                            }
                            switch row {
                            case .item(let item):
                                if let conversation, case .userText(let t) = item.kind,
                                   let notice = DelegationNotice.stripSwitchboard(t) {
                                    SwitchboardNoticeLine(
                                        text: notice,
                                        thread: conversation.threadsOf[item.id]?.first.flatMap(conversation.thread),
                                        time: item.timestamp, onPick: { threadFilter = $0 })
                                        .id(item.id)
                                        .modifier(RowTimeProbe(date: item.timestamp, space: Self.scrollSpace))
                                } else {
                                    itemRow(item, lastUserID: lastUserID, layout: layout)
                                        .modifier(RowTimeProbe(date: Self.scrubDate(item), space: Self.scrollSpace))
                                }
                            case .activity(let run):
                                ActivityGroupView(items: run, live: row.id == liveRun)
                                    .id(row.id)
                            case .changes(let c, _):
                                TurnChangesView(changes: c).id(row.id)
                            }
                        }
                        // A picture or chart the agent shows (display MCP)
                        // reads its file off the agent's machine.
                        .environment(\.displayFileReader, model.displayFileReader)
                        if !live.isEmpty {
                            let questions = live.compactMap {
                                if case .question(let q) = $0.kind { q } else { nil }
                            }
                            TranscriptQuestionBatchCard(questions: questions) { keys in
                                await model.answerQuestions(keys: keys)
                            }
                            // Fresh local picks per round, keyed by the texts
                            // (consecutive rounds can reuse item indices).
                            .id("q:" + questions.map(\.question).joined(separator: "\u{1f}"))
                        }
                        if let out = model.commandOutput, !out.isRedundant(with: model.prompt) {
                            CommandCard(output: out,
                                        terminal: out.live ? model.inlineTerminal?() : nil,
                                        canGoLive: model.inlineTerminal != nil,
                                        onToggleLive: { model.toggleLiveCommand() },
                                        onDismiss: { model.dismissCommandOutput() })
                                .id("beautified-command")
                                .transition(.opacity)
                        }
                        if let notice = model.prompt?.privacyNotice, model.prompt?.kind != .notice {
                            PromptCard(prompt: TerminalPrompt.privacyCard(notice),
                                       onPrivacy: { model.answerPrivacyNotice(optIn: $0) })
                                .id("beautified-privacy")
                                .transition(.opacity)
                        }
                        if let prompt = model.prompt {
                            PromptCard(prompt: prompt,
                                       providerName: model.signInAccountName,
                                       hostSignInAvailable: model.hostSignIn != nil && model.signInProvider != nil,
                                       signInStatus: model.hostSignInStatus,
                                       signInError: model.hostSignInError,
                                       machineName: model.hostSignInMachine,
                                       agentName: model.agentDisplayName,
                                       device: model.hostSignInDevice,
                                       onHostSignIn: { model.startHostSignIn() },
                                       onSubmitSignInCode: model.submitHostSignInCode,
                                       onCancelSignIn: model.cancelHostSignIn,
                                       onOpenProviderSettings: model.signInProvider == nil ? model.openProviderSettings : nil,
                                       onTrust: { model.trustFolder() },
                                       onPick: { model.answerPicker($0) },
                                       onChecklist: { model.answerChecklist($0) },
                                       onMethod: { model.chooseLoginMethod($0) },
                                       onOpenURL: { model.openLoginURL() },
                                       onSubmitCode: { model.submitLoginCode($0) },
                                       onOpenTerminal: model.inlineTerminal != nil
                                           ? { model.answerInTerminal() } : nil,
                                       onPrivacy: prompt.kind == .notice
                                           ? { model.answerPrivacyNotice(optIn: $0) } : nil)
                                .id("beautified-prompt")
                                .transition(.opacity)
                        } else if let failure = model.failure {
                            FailureCard(failure: failure,
                                        providerName: model.signInAccountName,
                                        onSignIn: model.hostSignIn != nil && model.signInProvider != nil
                                            ? { model.startHostSignIn() } : nil,
                                        agentName: model.agentDisplayName,
                                        onRestart: model.boardTask?()?.restart,
                                        taskError: model.boardTask?()?.lastError ?? model.currentSession?()?.lastError)
                                .id("beautified-failure")
                                .transition(.opacity)
                        } else if model.items.isEmpty, model.loadIssue != nil || model.loading {
                            // Nothing on show yet: say so — loading, or why
                            // it couldn't be read (with Retry) — rather than
                            // a bare thinking cue over an empty chat.
                            historyStatusRow.id("beautified-history-status")
                            if model.showsLiveCue { liveCue.id("beautified-thinking") }
                        } else if model.showsLiveCue, model.commandOutput == nil,
                                  !(model.items.last.map(TranscriptRow.isActivity) ?? false) {
                            // A run in progress shows its own step; otherwise the cue.
                            liveCue.id("beautified-thinking")
                        }
                        Color.clear.frame(height: 1).id(Self.tailID)
                            .background(GeometryReader { g in
                                Color.clear.preference(
                                    key: TailOffsetKey.self,
                                    value: g.frame(in: .named(Self.scrollSpace)).maxY)
                            })
                    }
                    .frame(maxWidth: 900, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 16)
                    // A short transcript sits at the bottom by FILLING the
                    // viewport, never by the scroll anchor alone: a ScrollView
                    // whose content is shorter than itself draws that content
                    // bottom-anchored but hit-tests (and exposes to
                    // accessibility) top-aligned, so every button in a fresh
                    // session's chat — trust, sign-in, a picker — was dead
                    // until the conversation outgrew the window.
                    .frame(maxWidth: .infinity, minHeight: max(0, viewportHeight), alignment: .bottom)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { h in
                        tailFollow.contentHeight = h
                        model.debugGeometry["content"] = h
                    }
                }
                // No `defaultScrollAnchor(.bottom)` — not even for the
                // initial offset only. On a lazy stack of rows of very
                // different heights (a reply that is screens of code, a
                // one-word answer) SwiftUI's own bottom anchoring never
                // converges once something changes the content's or the
                // viewport's size — the "Thinking…" cue landing on a send,
                // the composer growing on a paste: the main thread looped in
                // one transaction placing the lazy rows (P0 beach ball;
                // `__bench-scroll … --chat --composer --working` hangs with
                // it). Following the tail is `TailFollow`'s job (async,
                // coalesced, budgeted — the first jump is `snapToTail` on
                // appear); the overshoot snap and the watchdog catch a
                // transcript that shrank under the offset, and a short one
                // sits at the bottom by filling the viewport (`minHeight`).
                .background(TailFollowProbe(box: tailFollow.probe))
                .coordinateSpace(name: Self.scrollSpace)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { h in
                    // Whole points: a sub-point wobble isn't a new size (it
                    // re-laid the whole transcript through the min height).
                    let r = h.rounded()
                    if r != viewportHeight { viewportHeight = r; tailFollow.resetBudget() }
                    model.debugGeometry["viewport"] = r
                }
                .onPreferenceChange(RowTimesKey.self) { rows in
                    // Not a state of this view: the label redraws, the chat doesn't.
                    scrub.rowsMoved(rows, following: tailFollow.sticky)
                }
                .onPreferenceChange(TailOffsetKey.self) { marker in
                    // Runs inside the layout pass that moved the marker:
                    // record, decide, and leave every scroll to `snap`
                    // (async, coalesced, budgeted — see `TailFollow`).
                    tailFollow.lastMarker = marker
                    model.debugGeometry["refused"] = Double(tailFollow.refused)
                    // Following the tail and the user didn't scroll: the
                    // tail moved because rows were measured — go again.
                    let byUser = tailFollow.userScrolling
                    if byUser { tailFollow.resetBudget() }
                    if !byUser, tailFollow.sticky, viewportHeight > 0,
                       marker.map({ $0 > viewportHeight + 2 || $0 < viewportHeight - 40 }) ?? true {
                        if !pinnedToBottom { pinnedToBottom = true }
                        snapToTail(proxy)
                        return
                    }
                    // The marker unloaded by the lazy stack: scrolled far up.
                    // (Read as 0 it looked "past the end" and the overshoot
                    // snap below yanked a small pane — a room cell, the
                    // Switchboard dock — back down after a pixel.)
                    guard let tailY = marker else {
                        if byUser { tailFollow.sticky = false }
                        if pinnedToBottom, viewportHeight > 0 { pinnedToBottom = false }
                        model.debugGeometry["tailY"] = -1
                        model.debugGeometry["pinned"] = 0
                        return
                    }
                    // Within a screen's worth of slack of the end counts as
                    // "at the tail" (a third of a small pane); only flips
                    // write state.
                    let pinned = viewportHeight <= 0 || tailY <= viewportHeight + min(160, viewportHeight / 3)
                    if pinned != pinnedToBottom { pinnedToBottom = pinned }
                    if byUser { tailFollow.sticky = pinned }
                    model.debugGeometry["tailY"] = tailY
                    model.debugGeometry["pinned"] = pinned ? 1 : 0
                    // Overshot: the content is taller than the view, yet its
                    // end sits above the view's bottom edge — the offset is
                    // past the content (rows re-measured shorter than their
                    // estimate, or trimmed away) and what shows is blank.
                    // Snap back to the tail.
                    if viewportHeight > 0, tailFollow.contentHeight > viewportHeight, tailY < viewportHeight - 40 {
                        snapToTail(proxy)
                    }
                }
                .onAppear { refreshThreading() }   // no unthreaded first frame
                .task {
                    while !Task.isCancelled {
                        refreshThreading()
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                    }
                }
                .task(id: parts == .all) {
                    // What's new, once a moment: see `ChatArrivalTracker`.
                    guard parts == .all else { return }
                    while !Task.isCancelled {
                        if let id = model.currentSession?()?.id {
                            let window = tailFollow.probe.view?.window
                            let found = arrival.tick(
                                id: id, items: model.items, ready: settled && !model.catchingUp && !model.loading,
                                active: NSApp.isActive && window?.isKeyWindow == true,
                                atEnd: pinnedToBottom, store: .shared)
                            if let found {
                                newSince = found.since
                                whileAway = found
                            }
                        }
                        try? await Task.sleep(nanoseconds: 1_000_000_000)
                    }
                }
                // Said something yourself: you're here, and the panel has done its job.
                .onChange(of: model.localRevision) { _, _ in whileAway = nil }
                .task {
                    // Watchdog: following the tail, yet the tail isn't on
                    // screen (unloaded, or the offset drifted past it) and
                    // nothing re-reports — the chat sat blank until the user
                    // scrolled. Look again every beat; never while the user
                    // scrolls, never once they've scrolled up to read.
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 1_200_000_000)
                        let v = viewportHeight
                        guard tailFollow.sticky, !tailFollow.userScrolling, v > 0, !liveResizing else { continue }
                        let m = tailFollow.lastMarker
                        if m == nil || m! > v + 2 || m! < v - 40 {
                            model.debugGeometry["watchdog"] = (model.debugGeometry["watchdog"] ?? 0) + 1
                            snapToTail(proxy)
                        }
                    }
                }
                .onChange(of: model.commandOutput) { _, _ in scrollToTail(proxy) }
                .onChange(of: threadFilter) { _, _ in
                    if keepPlaceOnFilterChange { keepPlaceOnFilterChange = false } else { scrollToTail(proxy) }
                }
                // `revision` is read off the publisher (it fires before the
                // rows re-lay out), so "was it at the tail" is judged on the
                // content BEFORE the append — a big answer landing would
                // otherwise push the marker out of the slack first and read
                // as "scrolled up".
                .onReceive(model.$revision.dropFirst()) { _ in
                    tailFollow.resetBudget()
                    if pinnedToBottom { scrollToTail(proxy) }
                }
                .onChange(of: model.localRevision) { _, _ in scrollToTail(proxy) }
                .onChange(of: model.working) { _, _ in if pinnedToBottom { scrollToTail(proxy) } }
                .onChange(of: model.failure) { _, _ in scrollToTail(proxy) }
                .onChange(of: model.prompt) { _, _ in scrollToTail(proxy) }
                .onAppear {
                    tailFollow.sticky = true
                    snapToTail(proxy)
                }
                // Shown (a click, a switch back): the latest, once the whole
                // history is laid out — the first jump lands on the tail only.
                .onChange(of: settled) { _, done in if done { scrollToTail(proxy) } }
                // Opened from a search: to the first message with the words.
                .onReceive(NotificationCenter.default.publisher(for: .bromureFindInChat)) { note in
                    pendingFind = note.object as? String
                    applyFind(proxy)
                }
                .onChange(of: model.items.count) { _, _ in applyFind(proxy) }
                // Scrolled up while it keeps going: one click back down.
                .overlay(alignment: .top) {
                  VStack(spacing: 8) {
                    if let summary = whileAway {
                        WhileAwayPanel(summary: summary,
                                       onJump: { jumpToNew(summary, proxy) },
                                       onDismiss: { whileAway = nil })
                            .padding(.horizontal, 20)
                            .padding(.top, 10)
                            .transition(.opacity.combined(with: .move(edge: .top)))
                            .onHover { hoveringAway = $0 }
                            // Seen at a glance, then out of the way: it goes
                            // after a few seconds, not while the pointer is on it.
                            .task(id: summary) {
                                try? await Task.sleep(nanoseconds: Self.whileAwayShownNanos)
                                while hoveringAway, !Task.isCancelled {
                                    try? await Task.sleep(nanoseconds: 250_000_000)
                                }
                                guard !Task.isCancelled, whileAway == summary else { return }
                                whileAway = nil
                            }
                    }
                    ScrubLabelView(state: scrub).padding(.top, whileAway == nil ? 10 : 0)
                  }
                  .animation(.easeOut(duration: 0.15), value: whileAway == nil)
                }
                .overlay(alignment: .bottom) {
                  ZStack {
                    if !pinnedToBottom {
                        JumpToLatestButton { scrollToTail(proxy) }
                        .padding(.bottom, 12)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                    }
                  }
                  // Only the button animates: on the scroll view, the flip
                  // (decided from the tail marker mid-layout) animated the
                  // lazy rows' own re-measure, which moved the marker again.
                  .animation(.easeOut(duration: 0.18), value: pinnedToBottom)
                }
            }
        }
    }

    /// The live-activity cue shown while the agent works: a blinking caret when
    /// the tail is streaming assistant prose (it reads as "still writing"), and
    /// the cycling "Thinking…" verb otherwise — so the two never show at once.
    @ViewBuilder
    private var liveCue: some View {
        if let last = model.items.last, case .assistantText = last.kind {
            StreamingCaret()
        } else {
            ThinkingRow(since: model.workingSince)
        }
    }

    /// Scroll to the first message with the pending search words, once
    /// they've loaded.
    private func applyFind(_ proxy: ScrollViewProxy) {
        guard let q = pendingFind, !q.isEmpty,
              let i = model.items.firstIndex(where: { Self.says($0, q) }) else { return }
        pendingFind = nil
        let id = model.items[i].id
        showAllThreads()
        widenWindow(toInclude: id)
        tailFollow.sticky = false
        DispatchQueue.main.async {
            withAnimation(.easeInOut(duration: 0.25)) { proxy.scrollTo(id, anchor: .center) }
        }
    }

    /// Back to the whole conversation for a scroll to somewhere in it, staying
    /// put rather than going to the end as picking a thread does.
    private func showAllThreads() {
        guard threadFilter != nil else { return }
        keepPlaceOnFilterChange = true
        threadFilter = nil
    }

    /// Lay out far enough back to reach `id`, counted in what's drawn: the
    /// Switchboard's replies are cut into more items than the transcript has.
    private func widenWindow(toInclude id: Int) {
        let drawn = threaded?.items ?? model.items
        guard let i = drawn.firstIndex(where: { $0.id == id }) else { return }
        let needed = drawn.count - i
        if needed > model.renderLimit { model.renderLimit = needed }
        let weight = Self.renderWeight(drawn.suffix(needed))
        if weight > model.renderChars { model.renderChars = weight }
    }

    /// To where the new part begins: as `applyFind`, the rows have to be in the
    /// window first, and the tail no longer followed.
    private func jumpToNew(_ summary: UnseenSummary, _ proxy: ScrollViewProxy) {
        whileAway = nil
        // New, but with no row of its own (a question up as a card): that's at the end.
        // What's new may be outside the Switchboard thread on show.
        showAllThreads()
        guard let first = summary.firstItemIndex, model.items.indices.contains(first) else {
            scrollToTail(proxy)
            return
        }
        widenWindow(toInclude: model.items[first].id)
        tailFollow.sticky = false
        DispatchQueue.main.async {
            withAnimation(.easeInOut(duration: 0.25)) { proxy.scrollTo(Self.newDividerID, anchor: .top) }
        }
    }
    private static let newDividerID = "beautified-new-divider"

    /// The rows the floating label tells time by: your messages and the agent's.
    static func scrubDate(_ item: TranscriptItem) -> Date? {
        switch item.kind {
        case .userText, .assistantText: return item.timestamp
        default: return nil
        }
    }

    /// A message (yours or the agent's) that contains `q`.
    static func says(_ item: TranscriptItem, _ q: String) -> Bool {
        switch item.kind {
        case .userText(let t), .assistantText(let t):
            return t.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        default: return false
        }
    }

    /// True for the consolidated `.todo` item (omp's plan), which is pinned at
    /// the bottom rather than shown inline (where it scrolls out of view).
    static func isTodo(_ item: TranscriptItem) -> Bool {
        if case .todo = item.kind { return true } else { return false }
    }

    /// The todo to pin (the latest consolidated one, if any).
    private var pinnedTodo: TranscriptItem? {
        model.items.last(where: Self.isTodo)
    }

    /// The pinned TODO panel — omp keeps its plan visible at all times; this is
    /// the beautified-view equivalent, above the composer and capped so a long
    /// plan scrolls in place instead of eating the transcript.
    @ViewBuilder
    private func todoPinPanel(_ item: TranscriptItem) -> some View {
        if case .todo(let title, let rows) = item.kind {
            VStack(spacing: 0) {
                Divider().opacity(0.5)
                ScrollView {
                    TodoListView(title: title, rows: rows)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                }
                .frame(maxHeight: 190)
            }
            .background(Color.platformTextBackground)
        }
    }

    private func scrollToTail(_ proxy: ScrollViewProxy) {
        // Twice: once now-ish, once after the lazy rows have been measured
        // — a single animated scroll against estimated row heights could
        // stop short of, or past, the real tail. Rows measured later still
        // are caught by `tailFollow`. Both through `snap` (never inside the
        // update that asked; coalesced with any correction already queued).
        tailFollow.sticky = true
        tailFollow.resetBudget()
        snapToTail(proxy)
        DispatchQueue.main.async { snapToTail(proxy, animated: true) }
    }

    /// The one way this view scrolls itself to the tail (see `TailFollow.snap`).
    private func snapToTail(_ proxy: ScrollViewProxy, animated: Bool = false) {
        tailFollow.snap({ animate in
            if animate {
                withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(Self.tailID, anchor: .bottom) }
            } else {
                proxy.scrollTo(Self.tailID, anchor: .bottom)
            }
        }, animated: animated)
    }

    /// One transcript item. A user turn that references pictures this Mac
    /// uploaded shows them inside its bubble in place of their paths
    /// (persists after the poll, since the real user turn carries the same
    /// guest paths the drop echoed).
    @ViewBuilder
    private func itemRow(_ item: TranscriptItem, lastUserID: Int?, layout: TranscriptLayout) -> some View {
        if case .userText(let text) = item.kind, DelegationNotice.isHostAside(text) {
            // The host's aside: a system line, no timestamp/edit chrome.
            TranscriptItemView(item: item).id(item.id)
        } else if case .userText(let text) = item.kind {
            // A long message of yours shows its start (or, opened, comes in
            // pieces): Copy and Edit take all of it.
            let long = layout.longUsers[item.id]
            let whole = long?.whole ?? text
            let paths = GuestDrop.imagePaths(in: text).filter { model.imagesByPath[$0] != nil }
            // Your last message can be taken back into the composer to redo.
            MessageChrome(item: item, copyText: long?.whole,
                          onEdit: item.id == lastUserID ? { model.composerText = whole } : nil) {
                VStack(alignment: .leading, spacing: 4) {
                    TranscriptItemView(item: item,
                                       continuesMessage: long.map { $0.itemID != item.id } ?? false,
                                       attachments: paths.compactMap { model.imagesByPath[$0] },
                                       hiddenPaths: paths)
                    if let long, long.controls {
                        LongUserMessageBar(message: long) {
                            if long.expanded { model.expandedMessages.remove(long.itemID) } else { model.expandedMessages.insert(long.itemID) }
                        }
                    }
                }
            }
            .id(item.id)
        } else if case .assistantText = item.kind {
            if let whole = layout.replies[item.id] {
                MessageChrome(item: item, copyText: whole, wholeReply: whole) { replyRow(item, layout: layout) }
                    .id(item.id)
            } else {
                replyRow(item, layout: layout).id(item.id)
            }
        } else {
            TranscriptItemView(item: item)
                .id(item.id)
        }
    }

    /// A piece of the agent's reply; the last one shown of a reply of
    /// many screens carries its Show all / Show less.
    @ViewBuilder
    private func replyRow(_ item: TranscriptItem, layout: TranscriptLayout) -> some View {
        if let long = layout.longUsers[item.id], long.controls {
            VStack(alignment: .leading, spacing: 4) {
                TranscriptItemView(item: item)
                LongUserMessageBar(message: long) {
                    if long.expanded { model.expandedMessages.remove(long.itemID) } else { model.expandedMessages.insert(long.itemID) }
                }
            }
        } else {
            TranscriptItemView(item: item)
        }
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        Task { @MainActor in
            let files = await DroppedFile.load(providers)
            if !files.isEmpty { model.drop(files) }
        }
        return true
    }

    private static let tailID = "beautified-tail"

    /// The tail marker's bottom edge in the scroll view; nil when the lazy
    /// stack has unloaded it (it's scrolled well below the view).
    private struct TailOffsetKey: PreferenceKey {
        static var defaultValue: CGFloat? = nil
        static func reduce(value: inout CGFloat?, nextValue: () -> CGFloat?) { value = nextValue() ?? value }
    }
}

/// The composer's text (`BeautifiedSessionModel.composer`), observed by the
/// composer alone.
///
/// A keystroke publishes nothing. The text view has already drawn the letter;
/// an update here would run SwiftUI's graph over the composer and, through its
/// layout, the chat around it, at a cost that grew with the transcript. Only
/// what the chat shows differently because of the text is published.
final class ComposerTextStore: ObservableObject {
    /// What the chat's views take from the text.
    struct Shape: Equatable {
        /// Nothing to send (the send button).
        var blank = true
        /// "/…" being typed: the command palette's query.
        var palette: String?
        /// "@…" being typed as the last word: the session list's query.
        var mention: String?

        init() {}
        init(_ t: String) {
            blank = t.allSatisfy(\.isWhitespace)
            if t.hasPrefix("/"), !t.contains(" "), !t.contains("\n") { palette = String(t.dropFirst()) }
            mention = PeerMentionCompletion.query(in: t)
        }
    }

    private(set) var text = ""
    @Published private(set) var shape = Shape()
    /// Bumped when the text is replaced from outside, so the field picks it up.
    @Published private(set) var replacements = 0

    /// From the field, which is showing it already.
    func typed(_ s: String) {
        text = s
        let new = Shape(s)
        if new != shape { shape = new }
    }

    /// From anywhere else.
    func replace(_ s: String) {
        text = s
        let new = Shape(s)
        if new != shape { shape = new }
        replacements &+= 1
    }
}

/// Re-renders `content` when the composer's text changes — and only it: the
/// chat view around it doesn't observe the text.
private struct ComposerObserver<Content: View>: View {
    @ObservedObject var composer: ComposerTextStore
    @ViewBuilder let content: () -> Content
    var body: some View { content() }
}

/// A blinking caret shown at the tail of streaming assistant prose — the "still
/// writing" cue, the beautified-view counterpart to a terminal cursor. Shown in
/// place of `ThinkingRow` while the last turn is assistant text being extended.
///
/// It blinks in steps off a timeline, not with a repeat-forever animation:
/// one started in `onAppear` inside the lazy transcript took the row's
/// placement with it, re-laying the whole chat out every frame (100 % of a
/// core on a long chat, `__bench-scroll --chat --composer --working`).
private struct StreamingCaret: View {
    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.55)) { context in
            let lit = Int(context.date.timeIntervalSinceReferenceDate / 0.55) % 2 == 0
            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                .fill(Color.accentColor)
                .frame(width: 8, height: 16)
                .opacity(lit ? 0.9 : 0.12)
        }
        .frame(width: 8, height: 16)
        .padding(.vertical, 2)
        .accessibilityHidden(true)
    }
}


/// The "agent is working" cue — a spinner with a gently cycling gerund, plus a
/// live elapsed readout once a turn runs long (so a genuinely-long turn reads as
/// intentional, and a hung one visibly ages). The beautified-view equivalent of
/// Claude Code's "Crafting… (12s)".
private struct ThinkingRow: View {
    /// When the working spell began, for the elapsed readout; nil hides it.
    var since: Date?

    private static let verbs = ["Thinking", "Working", "Crafting", "Pondering",
                                "Reasoning", "Cooking", "Churning", "Noodling",
                                "Brewing", "Simmering", "Percolating", "Ruminating",
                                "Mulling", "Synthesizing", "Conjuring", "Tinkering",
                                "Wrangling", "Untangling", "Deliberating", "Contemplating",
                                "Scheming", "Calculating", "Processing", "Weaving",
                                "Distilling", "Formulating", "Marinating", "Puzzling"]
    /// Seconds each verb shows before the next.
    private static let period: TimeInterval = 7.2

    var body: some View {
        // Tick every second (for the elapsed readout); the verb still advances
        // once per `period` via the slot math, so the two can't drift.
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let slot = Int(context.date.timeIntervalSinceReferenceDate / Self.period)
            let verb = Self.verbs[((slot % Self.verbs.count) + Self.verbs.count) % Self.verbs.count]
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(verb + "…")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.secondary)
                if let since {
                    let s = Int(context.date.timeIntervalSince(since))
                    if s >= 4 {
                        Text(Self.elapsed(s))
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .monospacedDigit()
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 2)
        }
    }

    private static func elapsed(_ s: Int) -> String {
        s < 60 ? "· \(s)s" : "· \(s / 60)m \(s % 60)s"
    }
}

/// A failure the agent surfaced to its terminal but never wrote to the
/// transcript — most importantly an invalid subscription / auth error, which
/// otherwise leaves the beautified view stuck on "Thinking…". Detected by
/// sniffing the tail of the tab's terminal for high-signal error banners.
struct SessionFailure: Equatable {
    /// `blocked`: Bromure's own proxy refused the request (`BromureBlock`).
    enum Kind: Equatable { case auth, quota, generic, blocked }
    let kind: Kind
    /// A short human line lifted verbatim from the terminal (what the agent
    /// actually said), shown under the headline.
    let detail: String
    /// Which engine, when `kind == .blocked`.
    var blockedBy: BromureBlock? = nil

    var headline: String {
        switch kind {
        case .auth:    return NSLocalizedString("The agent couldn't authenticate", comment: "failure")
        case .quota:   return NSLocalizedString("The agent hit a usage limit", comment: "failure")
        case .generic: return NSLocalizedString("The agent stopped with an error", comment: "failure")
        case .blocked: return (blockedBy ?? .unknown).headline
        }
    }

    // High-signal banners live in `AgentPhrases` (.auth / .quota / .generic),
    // per agent. They're the fallback: a refusal the agent RECORDS comes from
    // its transcript, typed (`recorded(in:)`); the screen is read for what
    // never reaches it — a retry loop in progress, a logged-out banner at
    // startup. Deliberately phrase-specific — bare "error"/"401" are NOT
    // triggers — and a false positive self-heals the instant real
    // transcript content returns.

    static func detect(inScreen screen: String, agent: String? = nil) -> SessionFailure? {
        detect(tail: terminalTail(screen), agent: agent)
    }

    init(kind: Kind, detail: String) {
        self.kind = kind
        self.detail = detail
    }

    init(_ error: AgentAPIError) {
        switch error.kind {
        case .auth: kind = .auth
        case .quota, .rateLimit: kind = .quota
        case .overloaded, .other: kind = .generic
        case .blocked: kind = .blocked; blockedBy = error.blockedBy ?? .unknown
        }
        let line = error.message.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        detail = line.isEmpty ? (error.status.map { "HTTP \($0)" } ?? "") : Self.clean(line)
    }

    /// The refusal the agent recorded for its latest turn — the transcript's
    /// last word, with nothing (a new prompt, an answer) after it. Read from
    /// the agent's own error enum / HTTP status, so it holds in any locale
    /// and through any rewording of the banner.
    static func recorded(in items: [TranscriptItem]) -> SessionFailure? {
        for item in items.reversed() {
            switch item.kind {
            case .agentError(let e): return SessionFailure(e)
            case .todo: continue
            default: return nil
            }
        }
        return nil
    }

    /// Whether the model has answered since the user's latest prompt — a
    /// call, a thought, or text that isn't itself an auth error (Claude logs
    /// "API Error: 401 …" as an assistant message).
    static func modelAnswered(since items: [TranscriptItem]) -> Bool {
        for item in items.reversed() {
            switch item.kind {
            case .userText: return false
            case .toolUse, .thinking, .question, .todo: return true
            case .assistantText(let t):
                if !AgentPhrases.matches(t, .auth, agent: nil) { return true }
            default: continue
            }
        }
        return false
    }

    /// Scan a pre-split terminal tail (shared with `TerminalScan`, which splits
    /// once). Bottom-up: the lowest matching line is the current state.
    /// `agent`: the tab's agent, for the wording only it uses (nil = any).
    static func detect(tail: [String], agent: String? = nil) -> SessionFailure? {
        func match(_ topic: AgentPhrases.Topic) -> String? {
            for raw in tail.reversed() {
                let line = raw.trimmingCharacters(in: .whitespaces)
                guard !line.isEmpty else { continue }
                if AgentPhrases.matches(line, topic, agent: agent) { return clean(line) }
            }
            return nil
        }
        // Bromure's own block, as the agent printed it (its body names us).
        for raw in tail.reversed() {
            if let b = BromureBlock.of(raw) {
                var f = SessionFailure(kind: .blocked, detail: clean(raw))
                f.blockedBy = b
                return f
            }
        }
        if let d = match(.quota) { return SessionFailure(kind: .quota, detail: d) }
        if let d = match(.auth)  { return SessionFailure(kind: .auth,  detail: d) }
        // The launcher's "<tool> exited with status N": what the agent said
        // before it went is the useful part.
        if let d = AgentSessionEngine.earlyExitReason(tail.joined(separator: "\n")) {
            return SessionFailure(kind: .generic, detail: clean(d))
        }
        // The agent stopped before it could start a turn — a run that died
        // on configuration (Kimi: "No model configured") or a launcher that
        // reported a non-zero exit.
        if let d = match(.generic) { return SessionFailure(kind: .generic, detail: d) }
        return nil
    }

    /// Strip a TUI box/bullet gutter (either end) and clamp length so the
    /// line reads cleanly. A line that is nothing but box art (a frame's
    /// "╰────╯" scraped off the screen) is no reason at all: "".
    static func clean(_ line: String) -> String {
        let gutter = Set("│┃|>•*✗✘⎿⏺●─╮╯╭╰ ")
        func isArt(_ c: Character) -> Bool {
            gutter.contains(c) || c.unicodeScalars.allSatisfy {
                (0x2500...0x259F).contains($0.value) || $0.properties.isWhitespace
            }
        }
        var s = Substring(line)
        while let f = s.first, isArt(f) { s.removeFirst() }
        while let l = s.last, isArt(l) { s.removeLast() }
        let out = s.trimmingCharacters(in: .whitespaces)
        guard out.contains(where: { $0.isLetter || $0.isNumber }) else { return "" }
        return out.count > 160 ? String(out.prefix(160)) + "…" : out
    }

    /// What the card says under its headline: a board task's recorded
    /// reason (`CodingTask.lastError`) wins — it names the exit status —
    /// over the terminal scrape (a sign-in or usage-limit card keeps the
    /// agent's own words); "" when neither says anything.
    static func body(_ f: SessionFailure, taskError: String?) -> String {
        if f.kind == .generic, let e = taskError?.trimmingCharacters(in: .whitespacesAndNewlines),
           !e.isEmpty { return e }
        return clean(f.detail)
    }
}

/// The last N lines of a terminal snapshot — "now". Split once and shared by
/// both detectors (an old banner scrolled above this isn't the current state).
/// Blank lines inside are kept — they separate a dialog from what's around
/// it — and the empty rows below the content are not.
func terminalTail(_ screen: String, _ n: Int = 45) -> [String] {
    var lines = screen.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
    while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
    return Array(lines.suffix(n))
}

/// A blocking TUI prompt the agent is showing that the beautified view hides —
/// a folder-trust dialog or a `/login` flow. The whole `/login` interaction is
/// reconstructed as native UI (method buttons → an "Open sign-in page" button →
/// a paste-the-code field), so the user never has to find the hidden terminal.
/// Claude's trust dialog is likewise answerable inline (its arrow list puts
/// "Yes, I trust this folder" one Down from the default "No, exit").
struct TerminalPrompt: Equatable {
    /// `notice`: something the agent shows that isn't a dialog (Grok's
    /// data-retention banner) — told, not answered here.
    enum Kind: Equatable { case trust, login, picker, checklist, notice }
    let kind: Kind
    /// Trust: the folder path. (Login carries its state in the fields below.)
    var detail: String = ""
    /// Trust dialog we recognize well enough to answer inline.
    var canAnswerTrust: Bool = false
    /// The keystrokes that accept it: Claude's picker needs Down then Enter
    /// ("Yes, I trust this folder" is the second option); Codex defaults to
    /// "Yes, continue", so Enter alone.
    var trustKeys: [String] = ["Down", "Enter"]
    /// Login — the method menu (non-empty at the "Select login method" stage).
    var loginMethods: [LoginOption] = []
    /// Login — the OAuth sign-in URL, once the agent prints it.
    var authURL: String? = nil
    /// Login — the agent is waiting for the verification code ("Paste code here").
    var awaitingCode: Bool = false
    /// Login — a device-code sign-in: the code to confirm on the page.
    var deviceCode: String? = nil
    /// Picker — any other modal the agent put up ("Try the new fullscreen
    /// renderer?"): its title, its numbered options, and which one the
    /// cursor sits on (so an answer is arrow moves from there, then Enter).
    var title: String = ""
    var options: [LoginOption] = []
    var selectedOption: Int? = nil
    /// Checklist — a multi-select ("Select any you wish to enable."): its
    /// rows (`options`) and their check boxes as they stand on screen.
    var checklist: AgentScreen.Checklist? = nil
    /// Grok's data-retention banner, up with (or without) a dialog: what it
    /// says. Its own card, never mixed into a dialog's.
    var privacyNotice: String? = nil
    /// Picker — a dialog that's up but didn't fit the agent's terminal (its
    /// options cut off): `detail` holds what IS visible; the card offers the
    /// terminal instead of options it can't name.
    var partial: Bool = false

    var headline: String {
        switch kind {
        case .trust: return NSLocalizedString("The agent is waiting for you to trust this folder", comment: "prompt")
        case .login: return NSLocalizedString("Sign in to Claude", comment: "prompt")
        case .picker, .checklist:
            return title.isEmpty ? NSLocalizedString("The agent is asking", comment: "prompt") : title
        case .notice:
            return title
        }
    }

    /// The keystrokes that pick option `index`: from the highlighted row
    /// (the first one when unknown) to the target, then Enter. Arrow moves
    /// work in every Claude Code picker; digits only in some.
    func keys(picking index: Int) -> [String] {
        let from = selectedOption ?? options.first?.index ?? 1
        let moves = index - from
        return Array(repeating: moves > 0 ? "Down" : "Up", count: abs(moves)) + ["Enter"]
    }

    /// An option that approves more than this one action — Grok's "Yes, and
    /// don't ask again for anything (always-approve mode)", "always allow…",
    /// "approve for this session". The agent's own cursor often starts on
    /// it; the card never pushes it.
    static func isBlanketApproval(_ label: String) -> Bool {
        let l = AgentPhrases.normalize(label)
        return ["don't ask again", "always-approve", "always approve", "always allow",
                "for this session", "for the rest of the session", "yolo"].contains { l.contains($0) }
    }

    /// The options in the order the card lists them: one-off answers first,
    /// the blanket approvals last. Each keeps its own index (what the keys
    /// pick on screen).
    var cardOptions: [LoginOption] {
        options.filter { !Self.isBlanketApproval($0.label) } + options.filter { Self.isBlanketApproval($0.label) }
    }

    /// The option the card marks as the default: the agent's cursor row,
    /// unless that is a blanket approval — then the safest yes (allow once)
    /// when there is one, else none (all rows look alike).
    var cardHighlight: Int? {
        let current = selectedOption ?? options.first?.index
        guard let current, let row = options.first(where: { $0.index == current }) else { return nil }
        guard Self.isBlanketApproval(row.label) else { return current }
        return options.first(where: { o in
            let l = AgentPhrases.normalize(o.label)
            return !Self.isBlanketApproval(o.label) && (l.contains("once") || l.hasPrefix("yes"))
        })?.index
    }

    static func detect(inScreen screen: String, agent: String? = nil) -> TerminalPrompt? {
        detect(tail: terminalTail(screen), agent: agent)
    }

    /// `agent`: the tab's agent kind, for the wording only it uses (nil =
    /// any agent's). Shapes first — a sign-in URL, a live menu — wording
    /// only to name what a shape is (a sign-in method list, a trust dialog
    /// we can answer in one click).
    static func detect(tail: [String], agent: String? = nil) -> TerminalPrompt? {
        let lines = tail.map { String($0.reversed().drop(while: \.isWhitespace).reversed()) }
        let notice = AgentScreen.dataRetentionNotice(lines)
        guard var p = detectDialog(tail: tail, agent: agent) else {
            return notice.map(privacyCard)
        }
        p.privacyNotice = notice
        return p
    }

    /// The data-retention banner on its own.
    static func privacyCard(_ text: String) -> TerminalPrompt {
        TerminalPrompt(kind: .notice, detail: text,
                       title: NSLocalizedString("Grok asks whether xAI may keep your coding data",
                                                comment: "prompt: Grok data-retention banner"),
                       privacyNotice: text)
    }

    private static func detectDialog(tail: [String], agent: String?) -> TerminalPrompt? {
        // Indentation kept (it aligns an unnumbered menu); trailing blanks off.
        let lines = tail.map { String($0.reversed().drop(while: \.isWhitespace).reversed()) }
        let screen = lines.joined(separator: "\n")
        let low = AgentPhrases.normalize(screen)

        // Sign-in: a sign-in URL or a device code on screen (any agent, any
        // wording), or the agent's own login wording — Claude's `/login`
        // method menu, Codex's first-run picker, the logged-out banners.
        let url = AgentScreen.signInURL(lines, agent: agent)
        let loginWords = AgentScreen.loginShown(lines, agent: agent)
        if url != nil || loginWords {
            return TerminalPrompt(
                kind: .login,
                loginMethods: AgentScreen.numberedOptions(lines),
                authURL: url,
                awaitingCode: url.map(AgentScreen.wantsPastedCode) == true
                    || low.contains("paste code here") || low.contains("paste the authorization code"),
                deviceCode: AgentScreen.deviceCode(lines))
        }

        // Folder trust we know well enough to answer in one click (Claude's
        // "Yes, I trust this folder" is one Down from "No, exit"). Kimi's
        // ONE-SHOT runs never ask: they print a warning that names the
        // dialog ("this folder is not trusted; … choose Trust this folder")
        // and carry on — no options on screen, nothing to answer.
        let kimiWarningOnly = low.contains("folder is not trusted")
            && !low.contains("don't trust") && !low.contains("❯ trust")
        if AgentPhrases.matches(screen, .trust, agent: agent), !kimiWarningOnly {
            let folder = AgentScreen.folder(lines) ?? NSLocalizedString("this folder", comment: "prompt")
            if low.contains("yes, i trust this folder") {
                return TerminalPrompt(kind: .trust, detail: folder, canAnswerTrust: true,
                                      trustKeys: ["Down", "Enter"])
            }
            // Anyone else's trust dialog is answered from its own options.
            if let menu = AgentScreen.liveMenu(lines, after: -1) {
                let asked = AgentScreen.title(lines, before: menu.firstOffset)
                return TerminalPrompt(kind: .picker, detail: folder,
                                      title: asked.isEmpty
                                          ? NSLocalizedString("Trust this folder?", comment: "prompt") : asked,
                                      options: menu.options, selectedOption: menu.selected)
            }
            // Codex's older dialog defaults to "Yes, continue": Enter takes it.
            // Grok's (1.0.46: "y  Yes, proceed / n  No, quit — Enter or y to
            // trust") has letter-keyed rows, no cursor: Enter takes it too.
            return TerminalPrompt(kind: .trust, detail: folder,
                                  canAnswerTrust: low.contains("yes, continue")
                                      || low.contains("enter or y to trust"),
                                  trustKeys: ["Enter"])
        }

        // Any other dialog up right now — a permission prompt, auto mode's
        // pause, an upsell, a quota menu — read from its SHAPE: a cursor on
        // one of sibling options at the bottom of the screen. What it says
        // doesn't matter, so it holds in any language and through rewording.
        // The card shows what's asked and relays the user's pick; it never
        // answers on its own.
        // A checklist ("2 new MCP servers found in this project — Select any
        // you wish to enable."): Enter on a row only ticks it there, so a
        // one-pick card could never submit it. Its own card holds the ticks
        // and relays them, then the button.
        if let list = AgentScreen.checklist(lines) {
            // Its heading is the box's first line ("2 new MCP servers found
            // in this project"), the rest what it explains.
            let body = AgentScreen.context(lines, before: list.firstOffset, title: "")
                .split(separator: "\n").map(String.init)
            return TerminalPrompt(kind: .checklist,
                                  detail: body.dropFirst().joined(separator: "\n"),
                                  title: body.first ?? "", options: list.options, checklist: list)
        }
        if let menu = AgentScreen.liveMenu(lines, after: -1) {
            // Claude's AskUserQuestion picker: its own card answers it.
            let footer = lines[(menu.lastOffset + 1)...].joined(separator: " ")
            if AgentPhrases.matches(footer, .questionFooter, agent: agent) { return nil }
            let title = AgentScreen.title(lines, before: menu.firstOffset)
            return TerminalPrompt(kind: .picker,
                                  detail: AgentScreen.context(lines, before: menu.firstOffset, title: title),
                                  title: title, options: menu.options, selectedOption: menu.selected)
        }
        // A dialog too big for the pane: still a card — what's visible of it,
        // and the terminal to answer in — never a bare "Needs you".
        if let partial = AgentScreen.partialDialog(lines) {
            let title = AgentScreen.title(lines, before: partial.firstRow)
            let context = AgentScreen.context(lines, before: partial.firstRow, title: title)
            let rows = lines[partial.firstRow..<partial.footer]
                .map { AgentScreen.unboxed($0).trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !AgentScreen.isRule($0) && !AgentScreen.isKeyHintLine($0) }
            let detail = ([context] + rows).filter { !$0.isEmpty }.joined(separator: "\n")
            return TerminalPrompt(kind: .picker, detail: detail, title: title, partial: true)
        }
        return nil
    }
}

/// The one terminal state the beautified view surfaces. A blocking prompt wins
/// over an error banner — it's what the agent is waiting on right now.
enum TerminalState: Equatable {
    case prompt(TerminalPrompt)
    case failure(SessionFailure)
}

/// Classifies a terminal snapshot, splitting the tail once for both detectors.
enum TerminalScan {
    static func classify(_ screen: String, agent: String? = nil) -> TerminalState? {
        let tail = terminalTail(screen)
        if let p = TerminalPrompt.detect(tail: tail, agent: agent) { return .prompt(p) }
        if let f = SessionFailure.detect(tail: tail, agent: agent) { return .failure(f) }
        return nil
    }
}

/// What the terminal printed after a slash command: a monospace card under
/// the command, refreshed for a few seconds, with the way to the real
/// terminal when the command opened a menu there.
private struct CommandCard: View {
    let output: BeautifiedSessionModel.CommandOutput
    /// The tab's terminal surface to show inline while `output.live`.
    let terminal: NSView?
    let canGoLive: Bool
    let onToggleLive: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "terminal")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Text(output.command)
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                if !output.settled, !output.live { ProgressView().controlSize(.mini) }
                if output.live {
                    Text(NSLocalizedString("↑↓ move · ⏎ pick · esc close", comment: "command card"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                }
                Spacer(minLength: 0)
                if canGoLive {
                    Button(action: onToggleLive) {
                        Label(output.live
                              ? NSLocalizedString("Fold", comment: "command card")
                              : NSLocalizedString("Interact", comment: "command card"),
                              systemImage: output.live ? "rectangle.compress.vertical" : "keyboard")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .controlSize(.small)
                    .help(output.live
                          ? NSLocalizedString("Back to the printed output", comment: "command card")
                          : NSLocalizedString("Show the terminal here and type into it", comment: "command card"))
                }
                Button(action: onDismiss) {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .help(NSLocalizedString("Dismiss", comment: ""))
            }
            if output.live, let terminal {
                // The real thing: the tab's own surface, sized to a comfortable
                // picker. Keys go straight to the agent.
                InlineTerminalView(terminal: terminal)
                    .frame(height: 380)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.10)))
            } else if output.lines.isEmpty {
                Text(output.settled
                     ? NSLocalizedString("Nothing new appeared in the terminal.", comment: "command card")
                     : NSLocalizedString("Waiting for the terminal…", comment: "command card"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.tertiary)
            } else {
                // Wrapped to the card, never cut at its right edge (a wide
                // terminal's line ran past it, its end unreadable).
                Text(output.lines.joined(separator: "\n"))
                    .font(.system(size: 11.5, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                if output.menu, !canGoLive {
                    Text(NSLocalizedString("This command opened a menu in the terminal — make your pick there (⌥⌘U).", comment: "command card"))
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.04)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.08)))
    }
}

/// Hosts the tab's native terminal surface inside the chat for the length
/// of an interactive command. The surface is the same one the Linux view
/// mounts — one tmux client, re-parented — and goes back to being unmounted
/// when the card folds.
struct InlineTerminalView: NSViewRepresentable {
    let terminal: NSView

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        container.wantsLayer = true
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        guard terminal.superview !== container else { return }
        terminal.removeFromSuperview()
        terminal.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(terminal)
        NSLayoutConstraint.activate([
            terminal.topAnchor.constraint(equalTo: container.topAnchor),
            terminal.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            terminal.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            terminal.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        ])
        // The keys are the point: focus it as soon as it's on screen.
        DispatchQueue.main.async { container.window?.makeFirstResponder(terminal) }
    }

    static func dismantleNSView(_ container: NSView, coordinator: ()) {
        let win = container.window
        for sub in container.subviews { sub.removeFromSuperview() }
        win?.makeFirstResponder(nil)
    }
}

/// The failure card shown in place of the cue — red-accented so a dead session
/// is unmistakable, carrying the terminal's own error line and a nudge back to
/// the terminal, where the fix (re-login, top up) actually happens.
/// What a host-run sign-in reports to the card that started it.
enum HostSignInEvent: Equatable {
    case status(String)
    /// A headless sign-in on an attached machine: the page to open here and
    /// the one-time code to enter there (or, for Claude, a code to paste back).
    case device(HostSignInDevice)
    case finished(success: Bool, message: String?)
}

struct HostSignInDevice: Equatable {
    var url: URL
    var code: String?
    var paste: Bool
}

/// A session's sign-in on a Bromure Sidecar machine: the agent's own
/// device-code login runs there (AgentLogin), this side shows its link and
/// code and waits for it to land. `call` POSTs one of the session's actions
/// (signin, signin-state, …) and hands back the reply.
enum MachineSignIn {
    typealias Call = (_ action: String, _ body: [String: Any]?) async -> (status: Int, json: [String: Any])?

    static func run(_ call: @escaping Call, events: @escaping (HostSignInEvent) -> Void) {
        Task {
            guard let first = await call("signin", nil) else {
                events(.finished(success: false, message: NSLocalizedString(
                    "The machine didn't answer. Check that Bromure Sidecar is running there.", comment: "sign-in")))
                return
            }
            guard first.status == 200 else {
                events(.finished(success: false, message: first.json["error"] as? String))
                return
            }
            var shown: HostSignInDevice?
            let deadline = Date().addingTimeInterval(31 * 60)
            var state = first.json
            var misses = 0
            while Date() < deadline {
                let phase = state["phase"] as? String ?? ""
                switch phase {
                case "done":
                    events(.finished(success: true, message: nil))
                    return
                case "failed":
                    events(.finished(success: false, message: state["message"] as? String))
                    return
                case "idle":
                    events(.finished(success: false, message: NSLocalizedString(
                        "The sign-in stopped on the machine. You can try again.", comment: "sign-in")))
                    return
                case "waiting":
                    if let u = (state["url"] as? String).flatMap(URL.init(string:)) {
                        let d = HostSignInDevice(url: u, code: state["code"] as? String,
                                                 paste: state["needsPaste"] as? Bool ?? false)
                        if d != shown { shown = d; events(.device(d)) }
                    }
                default:
                    break
                }
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                if let r = await call("signin-state", nil), r.status == 200 {
                    state = r.json
                    misses = 0
                } else {
                    misses += 1
                    if misses >= 20 {
                        events(.finished(success: false, message: NSLocalizedString(
                            "Lost touch with the machine during the sign-in.", comment: "sign-in")))
                        return
                    }
                }
            }
            _ = await call("signin-cancel", nil)
            events(.finished(success: false, message: NSLocalizedString("The sign-in timed out.", comment: "sign-in")))
        }
    }
}

private struct FailureCard: View {
    let failure: SessionFailure
    /// Auth failures: the host sign-in, when this window can offer it.
    var providerName: String = ""
    var onSignIn: (() -> Void)? = nil
    /// A board task's session: the board's Restart Session, same words.
    var agentName: String = ""
    var onRestart: (() -> Void)? = nil
    /// The board's recorded reason the task's agent couldn't start.
    var taskError: String? = nil
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 15))
                .foregroundStyle(.red)
            VStack(alignment: .leading, spacing: 3) {
                Text(failure.headline)
                    .font(.system(size: 12.5, weight: .semibold))
                let bodyText = SessionFailure.body(failure, taskError: taskError)
                if !bodyText.isEmpty {
                    Text(bodyText)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if failure.kind == .auth, let onSignIn {
                    Button(action: onSignIn) {
                        Label(String(format: NSLocalizedString("Sign in to %@…", comment: "login"), providerName),
                              systemImage: "person.badge.key.fill")
                    }
                    .controlSize(.small).buttonStyle(.borderedProminent).tint(.red)
                    .padding(.top, 3)
                } else if failure.kind == .blocked {
                    // The provider was never reached: Bromure stopped it.
                    Text((failure.blockedBy ?? .unknown).recoveryHint ?? NSLocalizedString(
                        "Nothing reached the provider. The Security Timeline has the details; send again once it's resolved.",
                        comment: "failure hint: Bromure's proxy blocked the agent's request"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 1)
                } else if let onRestart {
                    Text(String(format: NSLocalizedString(
                        "Restart Session relaunches %@ on this task's worktree.",
                        comment: "failure hint: a board task's session"),
                        agentName.isEmpty ? NSLocalizedString("the agent", comment: "failure hint") : agentName))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .padding(.top, 1)
                    Button(action: onRestart) {
                        Label(NSLocalizedString("Restart Session", comment: ""), systemImage: "arrow.clockwise")
                    }
                    .controlSize(.small).buttonStyle(.borderedProminent).tint(.red)
                    .padding(.top, 3)
                } else {
                    Text(NSLocalizedString("Switch to the terminal to resolve it, then send again.",
                                           comment: "failure hint"))
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .padding(.top, 1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Color.red.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(Color.red.opacity(0.3)))
    }
}

/// The prompt card shown when the agent is blocked on a hidden TUI dialog —
/// amber (a wait, not a failure). It reconstructs the interaction natively so
/// the user never touches the terminal: Claude's folder-trust dialog gets a
/// one-click "Trust & continue"; `/login` becomes method buttons → an "Open
/// sign-in page" button → a paste-the-code field.
/// `__shot-ui machine-signin`: a machine sign-in card in its three states.
enum MachineSignInPreview {
    @MainActor static var cards: some View {
        let login = TerminalPrompt(kind: .login)
        return VStack(alignment: .leading, spacing: 14) {
            PromptCard(prompt: login, providerName: "ChatGPT", hostSignInAvailable: true,
                       machineName: "macdev2-native", agentName: "Codex")
            PromptCard(prompt: login, providerName: "ChatGPT", hostSignInAvailable: true,
                       signInStatus: "Waiting for you to approve…", machineName: "macdev2-native", agentName: "Codex",
                       device: HostSignInDevice(url: URL(string: "https://auth.openai.com/codex/device")!,
                                                code: "6URM-HUYT1", paste: false),
                       onCancelSignIn: {})
            PromptCard(prompt: login, providerName: "Claude", hostSignInAvailable: true,
                       signInStatus: "Waiting for you to approve…", machineName: "macdev2-native", agentName: "Claude Code",
                       device: HostSignInDevice(url: URL(string: "https://claude.com/cai/oauth/authorize")!,
                                                code: nil, paste: true),
                       onSubmitSignInCode: { _ in }, onCancelSignIn: {})
        }
    }
}

private struct PromptCard: View {
    let prompt: TerminalPrompt
    /// "Claude", "ChatGPT"… — the account the sign-in is for.
    var providerName: String = "Claude"
    /// The host can sign in for this tab (see BeautifiedSessionModel.hostSignIn).
    var hostSignInAvailable = false
    var signInStatus: String? = nil
    var signInError: String? = nil
    /// Signing in on an attached machine (not sandboxed): its name.
    var machineName: String? = nil
    var agentName: String = ""
    var device: HostSignInDevice? = nil
    var onHostSignIn: () -> Void = {}
    var onSubmitSignInCode: ((String) -> Void)? = nil
    var onCancelSignIn: (() -> Void)? = nil
    /// No account to sign into (Oh My Pi): the machine's provider settings.
    var onOpenProviderSettings: (() -> Void)? = nil
    var onTrust: () -> Void = {}
    /// Picker: the option's index, or nil to dismiss (Esc).
    var onPick: (Int?) -> Void = { _ in }
    /// Checklist: the boxes to leave ticked, or nil to dismiss (Esc).
    var onChecklist: ([Bool]?) -> Void = { _ in }
    var onMethod: (Int) -> Void = { _ in }
    var onOpenURL: () -> Void = {}
    var onSubmitCode: (String) -> Void = { _ in }
    /// A cut-off dialog: bring the agent's terminal here to answer it (nil
    /// when this pane has no terminal surface).
    var onOpenTerminal: (() -> Void)? = nil
    /// Grok's data-retention banner: true = opt in (nil: no buttons).
    var onPrivacy: ((Bool) -> Void)? = nil

    @State private var code = ""
    /// The checklist's boxes as the user sets them here (start: the screen's).
    @State private var ticks: [Bool] = []
    /// A click that lands just after the card moved was aimed at what was
    /// there before (a strip row came in, the chat re-anchored): dropped.
    @State private var shiftGuard = LayoutShiftGuard()

    /// `action`, unless the card has just moved under the pointer.
    private func guarded(_ action: @escaping () -> Void) -> () -> Void {
        { [shiftGuard] in
            guard shiftGuard.allows() else { NSSound.beep(); return }
            action()
        }
    }

    private var icon: String {
        switch prompt.kind {
        case .login: return "person.badge.key.fill"
        case .trust: return "hand.raised.fill"
        case .picker: return "questionmark.circle.fill"
        case .checklist: return "checklist"
        case .notice: return "hand.raised.circle.fill"
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 15))
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 6) {
                Text(headline).font(.system(size: 12.5, weight: .semibold))
                switch prompt.kind {
                case .trust: trustBody
                case .login: loginBody
                case .picker: pickerBody
                case .checklist: checklistBody
                case .notice: noticeBody
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Color.orange.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(Color.orange.opacity(0.3)))
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { y in
            shiftGuard.note(y)
        }
    }

    @ViewBuilder private var trustBody: some View {
        Text(prompt.detail)
            .font(.system(size: 11.5, design: .monospaced))
            .foregroundStyle(.secondary)
            .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
        if prompt.canAnswerTrust {
            Button(action: guarded(onTrust)) {
                Label(NSLocalizedString("Trust this folder & continue", comment: "prompt"),
                      systemImage: "checkmark.shield.fill")
            }
            .controlSize(.small).buttonStyle(.borderedProminent).tint(.orange)
        } else {
            // A dialog we can't drive from here. Say what's happening rather
            // than sending the user into the VM; the terminal is one click
            // away in the toolbar if they want it.
            Text(NSLocalizedString(
                "Waiting for the agent's trust dialog — it will continue once answered.",
                comment: "prompt hint"))
                .font(.system(size: 11)).foregroundStyle(.tertiary)
        }
    }

    /// The dialog's options, one row each (the highlighted one marked —
    /// it's what Enter would pick), and the way out. Stacked, plain SwiftUI
    /// rows whose labels wrap: a row of AppKit `.bordered` buttons with long
    /// labels (/model) overflowed a narrow room cell, and each truncation
    /// re-invalidated the lazy transcript's layout — a main-thread livelock.
    @ViewBuilder private var checklistBody: some View {
        let start = prompt.checklist?.checked ?? []
        if !prompt.detail.isEmpty {
            Text(prompt.detail)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .lineLimit(6).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        ForEach(Array(prompt.options.enumerated()), id: \.offset) { i, option in
            let on = ticks.indices.contains(i) ? ticks[i] : (start.indices.contains(i) && start[i])
            Button(action: guarded {
                if ticks.count != start.count { ticks = start }
                if ticks.indices.contains(i) { ticks[i].toggle() }
            }) {
                HStack(spacing: 8) {
                    Image(systemName: on ? "checkmark.square.fill" : "square")
                        .font(.system(size: 14))
                        .foregroundStyle(on ? Color.orange : Color.secondary)
                    Text(option.label).font(.system(size: 12, weight: .medium))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 9).padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(on ? Color.orange.opacity(0.10) : Color.primary.opacity(0.04)))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        HStack(spacing: 10) {
            Button(action: guarded {
                onChecklist(ticks.count == start.count ? ticks : start)
            }) {
                Text(prompt.checklist?.submitLabel ?? NSLocalizedString("Confirm", comment: "prompt checklist"))
            }
            .controlSize(.small).buttonStyle(.borderedProminent).tint(.orange)
            Button(NSLocalizedString("Dismiss", comment: "prompt picker (Esc)"), action: guarded { onChecklist(nil) })
                .buttonStyle(.plain)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
        }
        .padding(.top, 2)
        .onChange(of: prompt.checklist?.checked ?? []) { _, now in ticks = now }
        .onAppear { if ticks.count != start.count { ticks = start } }
    }

    /// A banner the agent shows (Grok's data-retention choice): what it
    /// says, and where it's answered.
    @ViewBuilder private var noticeBody: some View {
        if !prompt.detail.isEmpty {
            Text(prompt.detail)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        if let onPrivacy {
            // Opt out first and emphasised: it keeps the coding data private.
            HStack(spacing: 8) {
                Button(action: guarded { onPrivacy(false) }) {
                    Text(NSLocalizedString("Opt out", comment: "Grok data-retention banner: don't let xAI keep coding data"))
                }
                .controlSize(.small).buttonStyle(.borderedProminent).tint(.orange)
                Button(action: guarded { onPrivacy(true) }) {
                    Text(NSLocalizedString("Opt in", comment: "Grok data-retention banner: let xAI keep coding data"))
                }
                .controlSize(.small).buttonStyle(.bordered)
            }
            Text(NSLocalizedString("Grok's own setting; you can change it later in Grok's /settings.",
                                   comment: "Grok data-retention banner hint"))
                .font(.system(size: 11)).foregroundStyle(.tertiary)
        } else {
            Text(NSLocalizedString("Open the terminal (⌥⌘U) to answer there.", comment: "prompt hint"))
                .font(.system(size: 11)).foregroundStyle(.tertiary)
        }
    }

    @ViewBuilder private var partialPickerBody: some View {
        if !prompt.detail.isEmpty {
            Text(prompt.detail)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(10).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        Text(NSLocalizedString("This dialog doesn't fit in the agent's terminal, so its choices can't be shown here. Answer it in the terminal.",
                               comment: "prompt hint: a dialog cut off by a small terminal"))
            .font(.system(size: 11)).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        if let onOpenTerminal {
            Button(action: guarded(onOpenTerminal)) {
                Label(NSLocalizedString("Open the terminal", comment: "prompt: answer a cut-off dialog"),
                      systemImage: "terminal.fill")
            }
            .controlSize(.small).buttonStyle(.borderedProminent).tint(.orange)
        } else {
            Text(NSLocalizedString("Open the terminal (⌥⌘U) to answer there.", comment: "prompt hint"))
                .font(.system(size: 11)).foregroundStyle(.tertiary)
        }
    }

    @ViewBuilder private var pickerBody: some View {
        if prompt.partial { partialPickerBody } else { fullPickerBody }
    }

    @ViewBuilder private var fullPickerBody: some View {
        if !prompt.detail.isEmpty {
            // What's being asked about: the command, the blocked action.
            Text(prompt.detail)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(8).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        // One-off answers first, blanket approvals last; the default marked
        // only when it isn't a blanket approval (see `cardHighlight`).
        ForEach(prompt.cardOptions) { option in
            let highlighted = option.index == prompt.cardHighlight
            Button(action: guarded { onPick(option.index) }) {
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Text("\(option.index)").font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(.orange).frame(width: 14)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(option.label).font(.system(size: 12, weight: highlighted ? .semibold : .medium))
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                        if let detail = option.detail, !detail.isEmpty {
                            Text(detail).font(.system(size: 11)).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 9).padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(highlighted ? Color.orange.opacity(0.12) : Color.primary.opacity(0.04)))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(highlighted ? Color.orange.opacity(0.45) : Color.primary.opacity(0.10)))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        Button(NSLocalizedString("Dismiss", comment: "prompt picker (Esc)"), action: guarded { onPick(nil) })
            .buttonStyle(.plain)
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
        Text(NSLocalizedString("Or open the terminal (⌥⌘U) to answer there.", comment: "prompt hint"))
            .font(.system(size: 11)).foregroundStyle(.tertiary)
    }

    private var headline: String {
        guard prompt.kind == .login else { return prompt.headline }
        if onOpenProviderSettings != nil {
            return String(format: NSLocalizedString("%@ needs a model provider", comment: "prompt"), providerName)
        }
        return String(format: NSLocalizedString("Sign in to %@", comment: "prompt"), providerName)
    }

    @ViewBuilder private var loginBody: some View {
        if let onOpenProviderSettings {
            // No account to sign into: the machine needs an API key or a
            // local model for this agent.
            Text(String(format: NSLocalizedString(
                "%@ has no model provider on this machine yet. Add an API key or a local model in the machine's settings, then start the session again.",
                comment: "login"), providerName))
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button(action: onOpenProviderSettings) {
                Label(NSLocalizedString("Machine settings…", comment: "login"), systemImage: "gearshape")
            }
            .controlSize(.small).buttonStyle(.borderedProminent).tint(.orange)
        } else if hostSignInAvailable, let machineName {
            machineLoginBody(machineName)
        } else if hostSignInAvailable {
            // The host signs in: a throwaway machine does the OAuth, the
            // credential is stored on this Mac, the agent gets a stand-in key.
            Text(String(format: NSLocalizedString(
                "Bromure signs you in on this Mac and keeps your %@ account out of the machine — the agent only ever sees a stand-in key.",
                comment: "login"), providerName))
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let signInStatus {
                HStack(spacing: 7) {
                    ProgressView().controlSize(.small)
                    Text(signInStatus).font(.system(size: 11.5)).foregroundStyle(.secondary)
                }
                .padding(.top, 2)
            } else {
                Button(action: onHostSignIn) {
                    Label(String(format: NSLocalizedString("Sign in to %@…", comment: "login"), providerName),
                          systemImage: "person.badge.key.fill")
                }
                .controlSize(.small).buttonStyle(.borderedProminent).tint(.orange)
                if let signInError {
                    Text(signInError)
                        .font(.system(size: 11)).foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } else if !prompt.loginMethods.isEmpty {
            // Stage 1 — pick a sign-in method.
            Text(NSLocalizedString("How would you like to sign in?", comment: "login"))
                .font(.system(size: 11)).foregroundStyle(.secondary)
            ForEach(prompt.loginMethods) { m in
                Button(action: guarded { onMethod(m.index) }) {
                    HStack(spacing: 7) {
                        Text("\(m.index)").font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundStyle(.orange).frame(width: 14)
                        Text(m.label).font(.system(size: 12, weight: .medium)).foregroundStyle(.primary)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right").font(.system(size: 9)).foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 9).padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.primary.opacity(0.04)))
                    .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.10)))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        } else if prompt.authURL != nil || prompt.deviceCode != nil {
            // Stage 2 — approve in the browser: paste the code back (OAuth
            // code flow), or check the page shows the agent's code (device flow).
            Text(prompt.awaitingCode
                 ? NSLocalizedString("Open the sign-in page, approve access, then paste the code back here.", comment: "login")
                 : prompt.deviceCode == nil
                 ? NSLocalizedString("Open the sign-in page and approve access.", comment: "login")
                 : prompt.authURL == nil
                 ? NSLocalizedString("Approve the sign-in in your browser; it should show this code:", comment: "login")
                 : NSLocalizedString("Open the sign-in page and check that it shows this code:", comment: "login"))
                .font(.system(size: 11)).foregroundStyle(.secondary)
            if let code = prompt.deviceCode, !prompt.awaitingCode {
                Text(code)
                    .font(.system(size: 15, weight: .semibold, design: .monospaced))
                    .textSelection(.enabled)
            }
            if prompt.authURL != nil {
                Button(action: onOpenURL) {
                    Label(prompt.authURL.flatMap(AgentScreen.signInHost).map {
                        String(format: NSLocalizedString("Open %@", comment: "login: the sign-in page's host"), $0)
                    } ?? NSLocalizedString("Open sign-in page", comment: "login"),
                          systemImage: "arrow.up.right.square.fill")
                }
                .controlSize(.small).buttonStyle(.borderedProminent).tint(.orange)
            }
            if prompt.awaitingCode {
                HStack(spacing: 6) {
                    TextField(NSLocalizedString("Paste code", comment: "login"), text: $code)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(maxWidth: 280)
                        .onSubmit { submit() }
                    Button(NSLocalizedString("Submit", comment: "login")) { submit() }
                        .controlSize(.small)
                        .disabled(code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .padding(.top, 1)
            }
        } else {
            Text(NSLocalizedString("Starting sign-in…", comment: "login"))
                .font(.system(size: 11)).foregroundStyle(.tertiary)
        }
    }

    /// A sign-in on an attached machine: the agent's own login runs there;
    /// its credential stays there, outside any sandbox — said up front.
    @ViewBuilder private func machineLoginBody(_ machine: String) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: "exclamationmark.shield.fill")
                .font(.system(size: 12)).foregroundStyle(.yellow)
            Text(String(format: NSLocalizedString(
                "Not sandboxed. This signs %@ in on %@ itself, as if you ran its login in a terminal there. Your %@ credentials are stored on that Mac in the agent's own files: the agent — and anything else running as you on that Mac — can read and use them. Bromure never sees them, and can't swap or revoke them for you.",
                comment: "machine sign-in disclaimer"), agentName.isEmpty ? providerName : agentName, machine, providerName))
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.yellow.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.yellow.opacity(0.35)))
        if let device {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 8) {
                    Text("1").font(.system(size: 11, weight: .bold, design: .rounded)).foregroundStyle(.orange)
                    Button { NSWorkspace.shared.open(device.url) } label: {
                        Label(NSLocalizedString("Open sign-in page", comment: "login"),
                              systemImage: "arrow.up.right.square.fill")
                    }
                    .controlSize(.small).buttonStyle(.borderedProminent).tint(.orange)
                    Text(device.url.host ?? "")
                        .font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.tertiary)
                }
                if device.paste {
                    HStack(spacing: 8) {
                        Text("2").font(.system(size: 11, weight: .bold, design: .rounded)).foregroundStyle(.orange)
                        Text(NSLocalizedString("Approve access, then paste the code the page shows:", comment: "login"))
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    HStack(spacing: 6) {
                        TextField(NSLocalizedString("Paste code", comment: "login"), text: $code)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                            .frame(maxWidth: 280)
                            .onSubmit { submitSignInCode() }
                        Button(NSLocalizedString("Submit", comment: "login")) { submitSignInCode() }
                            .controlSize(.small)
                            .disabled(code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    .padding(.leading, 18)
                } else if let c = device.code {
                    HStack(spacing: 8) {
                        Text("2").font(.system(size: 11, weight: .bold, design: .rounded)).foregroundStyle(.orange)
                        Text(NSLocalizedString("Enter this code:", comment: "login"))
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                        Text(c)
                            .font(.system(size: 17, weight: .semibold, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(.horizontal, 8).padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color.primary.opacity(0.06)))
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(c, forType: .string)
                        } label: { Image(systemName: "doc.on.doc") }
                            .buttonStyle(.borderless).help(NSLocalizedString("Copy the code", comment: "login"))
                    }
                }
                HStack(spacing: 7) {
                    ProgressView().controlSize(.small)
                    Text(signInStatus ?? "").font(.system(size: 11.5)).foregroundStyle(.secondary)
                    if let onCancelSignIn {
                        Button(NSLocalizedString("Cancel", comment: "login"), action: onCancelSignIn)
                            .buttonStyle(.link).font(.system(size: 11))
                    }
                }
            }
            .padding(.top, 2)
        } else if let signInStatus {
            HStack(spacing: 7) {
                ProgressView().controlSize(.small)
                Text(signInStatus).font(.system(size: 11.5)).foregroundStyle(.secondary)
            }
            .padding(.top, 2)
        } else {
            Button(action: onHostSignIn) {
                Label(String(format: NSLocalizedString("Sign in to %@ on %@…", comment: "login"), providerName, machine),
                      systemImage: "person.badge.key.fill")
            }
            .controlSize(.small).buttonStyle(.borderedProminent).tint(.orange)
            if let signInError {
                Text(signInError)
                    .font(.system(size: 11)).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func submitSignInCode() {
        let c = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !c.isEmpty else { return }
        onSubmitSignInCode?(c)
        code = ""
    }

    private func submit() {
        let c = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !c.isEmpty else { return }
        onSubmitCode(c)
        code = ""
    }
}

// MARK: - Delegations panel

/// Above the composer: what this session delegated — each delegate's
/// state, its last word, a question waiting for an answer — or, when this
/// session is itself a delegate, whom it answers to. Folds to a line;
/// nothing at all when the session is on neither end.
struct DelegationPanel: View {
    let store: DelegationStore
    let sessions: AgentSessionStore?
    let session: AgentSession
    let accent: Color
    /// A workspace's name — a delegate or peer elsewhere says where it is.
    let workspaceName: ((UUID) -> String)?
    /// Requests of this session's whose records live on other hosts, with
    /// the host's name.
    var remote: [(Delegation, String)] = []
    let open: (UUID) -> Void
    /// nil = read-only (a fat client's mirror).
    let answer: ((UUID, UUID, String) -> Void)?
    @AppStorage("sessions.delegationsExpanded") private var expanded = true
    @AppStorage("sessions.requestsExpanded") private var requestsExpanded = false
    @State private var drafts: [UUID: String] = [:]

    private var remoteHosts: [UUID: String] {
        Dictionary(remote.map { ($0.0.id, $0.1) }, uniquingKeysWith: { a, _ in a })
    }

    var body: some View {
        let mine = (store.delegations(parent: session.id) + remote.map(\.0)).sorted { $0.createdAt < $1.createdAt }
        let asChild = store.openAsChild(session.id)
        if mine.isEmpty && asChild.isEmpty {
            EmptyView()
        } else {
            VStack(spacing: 0) {
                Divider().opacity(0.5)
                if asChild.count == 1 {
                    delegateStrip(asChild[0])
                } else if !asChild.isEmpty {
                    requestList(asChild)
                }
                if !mine.isEmpty { delegatorList(mine) }
            }
            .background(Color.platformTextBackground)
        }
    }

    // MARK: Delegate: whom I answer to

    /// "@nick" or “title” for the other end of a delegation.
    private func who(_ sessionID: UUID, label: String?) -> String {
        if let label, !label.isEmpty { return label }
        if let t = title(of: sessionID) { return "“\(t)”" }
        return NSLocalizedString("another session", comment: "delegation panel")
    }

    private func delegateStrip(_ d: Delegation) -> some View {
        HStack(spacing: 8) {
            Image(systemName: d.isRequest ? "bubble.left.and.text.bubble.right" : "arrow.triangle.branch")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(d.isRequest
                 ? String(format: NSLocalizedString("Request from %@", comment: "delegation panel"),
                          who(d.parentSessionID, label: d.parentLabel))
                 : String(format: NSLocalizedString("Delegated by %@", comment: "delegation panel"),
                          who(d.parentSessionID, label: d.parentLabel)))
                .font(.system(size: 11.5, weight: .medium))
                .lineLimit(1)
            if d.isRequest {
                Text(DelegationNotice.oneLine(d.brief, max: 120))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            statusPill(d)
            Spacer(minLength: 0)
            // The requester is on this host, or on another Mac (a fat client's
            // own session): only the former can be put on stage.
            if d.parentRemote == nil {
                Button(d.isRequest
                       ? NSLocalizedString("Show requester", comment: "delegation panel")
                       : NSLocalizedString("Show delegator", comment: "delegation panel")) { open(d.parentSessionID) }
                    .buttonStyle(.link)
                    .font(.system(size: 11))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .help(d.brief)
    }

    /// Several open requests fold under one line, like the delegations:
    /// stacked strips pushed the agent's own text out of view.
    private func requestList(_ list: [Delegation]) -> some View {
        let requests = list.filter(\.isRequest).count
        return VStack(spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { requestsExpanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: requestsExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .frame(width: 10)
                    Image(systemName: "bubble.left.and.text.bubble.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text(requests == list.count
                         ? NSLocalizedString("Requests", comment: "delegation panel")
                         : NSLocalizedString("Working for others", comment: "delegation panel"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text("\(list.count)")
                        .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.tertiary)
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            if requestsExpanded {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(list) { delegateStrip($0) }
                    }
                }
                .frame(maxHeight: 160)
            }
        }
    }

    // MARK: Delegator: my delegates

    private func delegatorList(_ list: [Delegation]) -> some View {
        let waiting = list.filter { $0.status == .waitingForParent }.count
        let delivered = list.filter { $0.status == .delivered }.count
        return VStack(spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .frame(width: 10)
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text(NSLocalizedString("Delegations", comment: "delegation panel"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text("\(list.count)")
                        .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.tertiary)
                    if waiting > 0 {
                        Text(waiting == 1
                             ? NSLocalizedString("1 question", comment: "delegation panel")
                             : String(format: NSLocalizedString("%d questions", comment: "delegation panel"), waiting))
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.orange)
                    }
                    if delivered > 0 {
                        Text(delivered == 1
                             ? NSLocalizedString("1 delivery", comment: "delegation panel")
                             : String(format: NSLocalizedString("%d deliveries", comment: "delegation panel"), delivered))
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.green)
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            if expanded {
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(list) { row($0) }
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 8)
                }
                .frame(maxHeight: 220)
            }
        }
    }

    private func row(_ d: Delegation) -> some View {
        let child = sessions?.session(d.childSessionID)
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                AgentAvatar(tool: child?.tool ?? session.tool, size: 20, status: dot(d))
                Button { open(d.childSessionID) } label: {
                    Text(d.isRequest ? (d.childLabel ?? d.title) : d.title)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .buttonStyle(.plain)
                .help(d.isRequest
                      ? NSLocalizedString("Open the peer's session", comment: "delegation panel")
                      : NSLocalizedString("Open the delegate's session", comment: "delegation panel"))
                if d.isRequest {
                    Text(NSLocalizedString("request", comment: "delegation panel tag"))
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5).padding(.vertical, 1.5)
                        .background(Capsule().fill(Color.primary.opacity(0.07)))
                }
                statusPill(d)
                if let host = remoteHosts[d.id] {
                    Text(host)
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .help(NSLocalizedString("The peer lives on this remote host, reached through its mirror", comment: "delegation panel"))
                } else if let pid = child?.profileID, pid != session.profileID,
                          let ws = workspaceName?(pid), !ws.isEmpty {
                    Text(ws)
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                if let b = child?.worktreeBranch, !b.isEmpty {
                    Text(b)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            if d.status == .waitingForParent, let ask = d.pendingAsk {
                askBox(d, ask)
            } else if let why = d.failure {
                Text(why)
                    .font(.system(size: 11)).foregroundStyle(.orange)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
            } else if let last = d.lastMessage {
                Text(lastLine(last))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.06)))
        .opacity(d.status.isOpen ? 1 : 0.6)
        .help(d.brief)
    }

    private func askBox(_ d: Delegation, _ ask: DelegationMessage) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(ask.text)
                .font(.system(size: 11.5))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if answer != nil {
                HStack(spacing: 6) {
                    TextField(NSLocalizedString("Answer for the agent…", comment: "delegation panel"),
                              text: Binding(get: { drafts[ask.id] ?? "" }, set: { drafts[ask.id] = $0 }))
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5))
                        .onSubmit { send(d, ask) }
                    Button(NSLocalizedString("Send", comment: "delegation panel")) { send(d, ask) }
                        .controlSize(.small)
                        .disabled((drafts[ask.id] ?? "").trimmingCharacters(in: .whitespaces).isEmpty)
                }
                Text(NSLocalizedString("Your agent can answer it too — this sends yours in its place.",
                                       comment: "delegation panel"))
                    .font(.system(size: 10)).foregroundStyle(.tertiary)
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.orange.opacity(0.08)))
    }

    private func send(_ d: Delegation, _ ask: DelegationMessage) {
        let t = (drafts[ask.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        answer?(d.id, ask.id, t)
        drafts[ask.id] = nil
    }

    // MARK: Bits

    private func title(of sessionID: UUID) -> String? { sessions?.session(sessionID)?.title }

    private func dot(_ d: Delegation) -> AgentStatus? {
        switch d.status {
        case .starting, .working: return .working
        case .waitingForParent, .delivered: return .needsInput
        case .done: return .done
        case .cancelled, .failed: return nil
        }
    }

    private func statusPill(_ d: Delegation) -> some View {
        let (label, tint): (String, Color) = {
            switch d.status {
            case .starting: return (NSLocalizedString("Starting", comment: "delegation status"), .secondary)
            case .working: return (NSLocalizedString("Working", comment: "delegation status"), .blue)
            case .waitingForParent: return (NSLocalizedString("Asked a question", comment: "delegation status"), .orange)
            case .delivered: return (NSLocalizedString("Delivered", comment: "delegation status"), .green)
            case .done:
                return (d.verdict == "rejected"
                        ? NSLocalizedString("Rejected", comment: "delegation status")
                        : NSLocalizedString("Accepted", comment: "delegation status"), .secondary)
            case .cancelled: return (NSLocalizedString("Cancelled", comment: "delegation status"), .secondary)
            case .failed: return (NSLocalizedString("Failed", comment: "delegation status"), .red)
            }
        }()
        return Text(label)
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(Capsule().fill(tint.opacity(0.12)))
    }

    private func lastLine(_ m: DelegationMessage) -> String {
        let who: String
        switch m.from {
        case .child: who = NSLocalizedString("Delegate", comment: "delegation panel")
        case .parent: who = NSLocalizedString("Your agent", comment: "delegation panel")
        case .user: who = NSLocalizedString("You", comment: "delegation panel")
        case .host: who = "Bromure"
        }
        let verb: String
        switch m.kind {
        case .ask: verb = NSLocalizedString("asked", comment: "delegation panel")
        case .answer: verb = NSLocalizedString("answered", comment: "delegation panel")
        case .report: verb = NSLocalizedString("reported", comment: "delegation panel")
        case .deliver: verb = NSLocalizedString("delivered", comment: "delegation panel")
        case .steer: verb = NSLocalizedString("steered", comment: "delegation panel")
        case .cancel: verb = NSLocalizedString("cancelled", comment: "delegation panel")
        case .note, .brief: verb = NSLocalizedString("noted", comment: "delegation panel")
        }
        return "\(who) \(verb): " + DelegationNotice.oneLine(m.text, max: 200)
    }
}


/// A message's hover tools: when it was said, Copy, and (your last message)
/// Edit — back into the composer to change and send again.
private struct MessageChrome<Content: View>: View {
    let item: TranscriptItem
    /// What Copy takes (the whole reply when this row is its first piece).
    var copyText: String? = nil
    var onEdit: (() -> Void)? = nil
    /// The reply this row is part of (any piece of a long one): adds Copy
    /// Reply / Copy as Markdown on a right-click.
    var wholeReply: String? = nil
    @ViewBuilder let content: Content
    @State private var hovering = false
    @State private var copied = false

    private var text: String {
        if let copyText { return copyText }
        switch item.kind {
        case .userText(let t), .assistantText(let t): return t
        default: return ""
        }
    }

    var body: some View {
        content
            .overlay(alignment: .topTrailing) {
                if hovering {
                    HStack(spacing: 8) {
                        if let t = item.timestamp {
                            Text(t.formatted(date: .omitted, time: .shortened))
                                .font(.system(size: 10.5).monospacedDigit())
                                .foregroundStyle(.secondary)
                                .help(t.formatted(date: .complete, time: .standard))
                        }
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(text, forType: .string)
                            copied = true
                            Task { try? await Task.sleep(nanoseconds: 1_200_000_000); copied = false }
                        } label: {
                            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        }
                        .help(wholeReply != nil
                              ? NSLocalizedString("Copy the whole reply as Markdown", comment: "message tools")
                              : NSLocalizedString("Copy", comment: "message tools"))
                        if let onEdit {
                            Button(action: onEdit) { Image(systemName: "pencil") }
                                .help(NSLocalizedString("Edit and send again", comment: "message tools"))
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(.regularMaterial, in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.08), radius: 4, y: 1)
                    .offset(y: -10)
                    .transition(.opacity)
                }
            }
            .onHover { inside in withAnimation(.easeOut(duration: 0.12)) { hovering = inside } }
            .replyCopyMenu(wholeReply)
    }
}


/// A paused or ended session's held messages (`QueuedMessage.sessionID`),
/// wherever its chat keyed them, above its rest composer: Edit takes one
/// back into the draft, Drop removes it. Delivered once the session is
/// back (its chat adopts them).
struct SessionQueueStrip: View {
    let sessionID: UUID
    let agent: String
    let accent: Color
    let onEdit: (String) -> Void
    @ObservedObject var store: ChatQueueStore = .shared

    var body: some View {
        let mine = store.messages(session: sessionID).map(\.message)
        if !mine.isEmpty {
            QueuedMessagesStrip(queued: mine, agent: agent, accent: accent,
                                onEdit: { id in
                                    guard let q = mine.first(where: { $0.id == id }) else { return }
                                    store.remove(id)
                                    onEdit(q.text)
                                },
                                onDelete: { store.remove($0) },
                                alwaysEditable: true)
                .clipShape(RoundedRectangle(cornerRadius: 8))
        }
    }
}

/// Messages waiting for the agent, above the composer: what the agent will
/// read next (or, held by Bromure, once it's done), each one editable.
struct QueuedMessagesStrip: View {
    let queued: [QueuedMessage]
    let agent: String
    let accent: Color
    let onEdit: (UUID) -> Void
    let onDelete: (UUID) -> Void
    /// Paused: nothing is in an agent's queue any more — every row can be
    /// taken back or dropped.
    var alwaysEditable = false
    /// A card for the dialog a message waits on is on show. When none is
    /// (the menu came up off stage, its card went with a stage switch), the
    /// row offers its own way out — never a wait on a card that isn't there.
    var dialogCardShown = true
    var onAnswerInTerminal: (() -> Void)? = nil
    var onDismissDialog: (() -> Void)? = nil

    private var waitingText: String {
        if dialogCardShown {
            return agent.isEmpty
                ? NSLocalizedString("Waiting — the agent is asking you something; answer the card first",
                                    comment: "queued message held while the agent shows a dialog")
                : String(format: NSLocalizedString("Waiting — %@ is asking you something; answer the card first",
                                                   comment: "queued message held while the agent shows a dialog"), agent)
        }
        return agent.isEmpty
            ? NSLocalizedString("Waiting — a menu is open in the agent's terminal; answer it there or dismiss it",
                                comment: "queued message held behind a menu no card shows")
            : String(format: NSLocalizedString("Waiting — a menu is open in %@'s terminal; answer it there or dismiss it",
                                               comment: "queued message held behind a menu no card shows"), agent)
    }

    /// The rows on show: a delivered one leaves after
    /// `QueuedMessage.deliveredShownFor` even if no chat's reconcile has run
    /// (one off stage, the paused view) -- checked every few seconds.
    nonisolated static func shown(_ queued: [QueuedMessage], at now: Date) -> [QueuedMessage] {
        queued.filter { !$0.deliveredExpired(at: now) }
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 5)) { context in
            let rows = Self.shown(queued, at: context.date)
            if !rows.isEmpty { strip(rows) }
        }
    }

    private func strip(_ rows: [QueuedMessage]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(rows) { q in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: q.failure != nil ? "exclamationmark.triangle"
                          : q.waitingOnDialog ? "hand.raised"
                          : q.agentHasIt ? "checkmark.circle"
                          : q.held ? "clock" : "text.line.last.and.arrowtriangle.forward")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(q.failure != nil ? Color.red : accent)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(q.text)
                            .font(.system(size: 12))
                            .lineLimit(2)
                            .truncationMode(.tail)
                        if let failure = q.failure {
                            Text(failure)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.red)
                        } else if q.waitingOnDialog {
                            Text(waitingText)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.orange)
                            if !dialogCardShown, onAnswerInTerminal != nil || onDismissDialog != nil {
                                HStack(spacing: 10) {
                                    if let onAnswerInTerminal {
                                        Button(NSLocalizedString("Open terminal", comment: "queued message: answer the agent's menu in its terminal"),
                                               action: onAnswerInTerminal)
                                    }
                                    if let onDismissDialog {
                                        Button(NSLocalizedString("Dismiss (Esc)", comment: "queued message: close the agent's menu with Esc"),
                                               action: onDismissDialog)
                                    }
                                }
                                .buttonStyle(.link)
                                .font(.system(size: 11))
                            }
                        } else if q.agentHasIt {
                            Text(agent.isEmpty
                                 ? NSLocalizedString("Delivered — queued by the agent", comment: "queued message typed in, not yet a turn in the transcript")
                                 : String(format: NSLocalizedString("Delivered — queued by %@", comment: "queued message typed in, not yet a turn in the transcript"), agent))
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                        } else {
                        Text(q.held
                             ? (agent.isEmpty
                                ? NSLocalizedString("Queued — sent when the agent is done", comment: "queued message")
                                : String(format: NSLocalizedString("Queued — sent when %@ is done", comment: "queued message"), agent))
                             : (agent.isEmpty
                                ? NSLocalizedString("Queued — the agent reads it next", comment: "queued message")
                                : String(format: NSLocalizedString("Queued — %@ reads it next", comment: "queued message"), agent)))
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 4)
                    if q.offersEdit(alwaysEditable: alwaysEditable) {
                        Button(NSLocalizedString("Edit", comment: "queued message")) { onEdit(q.id) }
                            .buttonStyle(.link)
                            .font(.system(size: 11))
                    }
                    if q.held || q.failure != nil || alwaysEditable, !q.sending {
                        Button { onDelete(q.id) } label: {
                            Image(systemName: "xmark").font(.system(size: 10, weight: .semibold))
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .help(NSLocalizedString("Don't send it", comment: "queued message"))
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(accent.opacity(0.06))
    }
}
