import Foundation

/// The guest commands the session engine and the coding-task engine both
/// build: typing a relaunch line, reading a transcript chunk, cloning a repo,
/// branch names safe to hand git. On CodingTaskEngine wherever it is (the
/// macOS engine, the fat client's statics, the Linux daemon's).
extension CodingTaskEngine {
    /// Type a COMMAND LINE into a tab whose agent exited (a relaunch in
    /// place): only while a shell — not an agent, which would take it as a
    /// message — holds the pane, and only in the intended window.
    /// The line carries no control characters: they're typed as keys, and
    /// shell quoting doesn't hold them — an ESC ends the bracketed paste,
    /// then ^U, ^W, a CR… edit or run the line before Bromure's Enter (a
    /// message, or a dropped file's name in it, is quoted into the line).
    nonisolated static func shellLineCommand(target: PaneTarget, line: String) -> String {
        var t = target
        t.foreground = .shell
        // Line breaks first, as every typed text gets them (CRLF, a lone CR
        // → LF): written out, a CRLF prompt's CR put `\x0D` into the message.
        let text = visibleControls(PaneTypeGuard.normalizedText(line), keepNewlines: true)
        return PaneTypeGuard.typeCommand(target: t, text: text)
    }

    /// `text` with its control characters (C0 but `\n` when kept, DEL, C1)
    /// written out as visible text (`\x1B`), so none reaches a terminal as a
    /// key.
    nonisolated static func visibleControls(_ text: String, keepNewlines: Bool) -> String {
        var out = String.UnicodeScalarView()
        for u in text.unicodeScalars {
            let v = u.value
            if (v < 0x20 && !(keepNewlines && v == 0x0A)) || (0x7F...0x9F).contains(v) {
                out.append(contentsOf: String(format: "\\x%02X", v).unicodeScalars)
            } else {
                out.append(u)
            }
        }
        return String(out)
    }
    /// The shell that resolves `$f` — the transcript file a tab's agent is
    /// writing (its own pinned path first, else the newest store in the
    /// folder, floored by `since`). Shared by the one-shot tail and the
    /// beautified view's incremental reader.
    nonisolated static func transcriptLocatePrefix(
        path: String, since: Int, agent: String?, pinnedWindow: Int?,
        pin: TranscriptPin = TranscriptPin()) -> String {
        AgentSessionLocator.locatePrefix(path: path, since: since, agent: agent,
                                         pinnedWindow: pinnedWindow, pin: pin)
    }
    /// The beautified view's transcript reader: one round-trip that resolves
    /// the file and returns only what the host doesn't hold yet, so the view
    /// can keep the WHOLE conversation instead of re-reading a small tail on
    /// every poll. Output (empty when no transcript exists):
    ///
    ///     <file path>\n<pending-question line or empty>\n<file size>\n<start>\n<end>\n<bytes…>
    ///
    /// `tail` mode: when `$f` is `knownPath`, bytes from file offset
    /// `knownOffset` to the last complete line; otherwise (first read, another
    /// file, a truncated one) the last `bytes` of the file, aligned to a line.
    /// `earlier` mode: the `bytes` before `knownOffset` (the history's start),
    /// line-aligned, for "load earlier conversation". `start`/`end` are file
    /// offsets of the returned bytes; whole JSONL lines only, so the chunk is
    /// valid UTF-8 (the shell agent decodes stdout strictly) and the host can
    /// simply concatenate chunks.
    nonisolated static func transcriptChunkCommand(
        guestCwd: String, since: Int, agent: String? = nil, pinnedWindow: Int? = nil,
        pin: TranscriptPin = TranscriptPin(),
        knownPath: String?, knownOffset: Int, bytes: Int, earlier: Bool) -> String? {
        guard let path = AgentSessionLocator.sanitized(guestCwd: guestCwd)
        else { return nil }
        var cmd = transcriptLocatePrefix(path: path, since: since, agent: agent,
                                         pinnedWindow: pinnedWindow, pin: pin)
        cmd += "if [ -n \"$f\" ]; then printf '%s\\n' \"$f\"; "
        if agent == nil || agent == "claude" {
            // Same pending-AskUserQuestion dump as `planTranscriptCommand`,
            // on its own header line (it isn't part of the file, so it must
            // not land in the accumulated history).
            let enc2 = path.replacingOccurrences(of: ".", with: "-")
                .replacingOccurrences(of: "/", with: "-")
            let pq = "\"$HOME/.bromure/pq-\(enc2).json\""
            cmd += pendingQuestionDump(pq, since: since, framed: false) + "; "
        }
        cmd += "echo; "
        let py = transcriptReaderPython
        cmd += "python3 - \"$f\" \(shellQuote(knownPath ?? "")) \(knownOffset) \(bytes) "
            + (earlier ? "earlier" : "tail")
            + " <<'BROMURE_PY' | iconv -f UTF-8 -t UTF-8 -c\n" + py + "\nBROMURE_PY\nfi"
        return cmd
    }
    /// Waits (up to 30 s) for the guest's loopback proxy, when the command's
    /// environment names one (HTTPS_PROXY=http://127.0.0.1:<port>, from
    /// proxy.env). A workspace answers exec as soon as agentd is up, a few
    /// seconds before agentd's proxy bridge listens: a clone fired on the
    /// first answer (an automation on a freshly booted workspace) failed to
    /// connect. No proxy named (OpenShell), or a port that never opens: no
    /// wait, or the clone runs anyway and reports git's own error.
    nonisolated static let proxyReadyFragment =
        "_bp=\"${HTTPS_PROXY:-${https_proxy:-}}\"; "
            + "case \"$_bp\" in http://127.0.0.1:[0-9]*) "
            + "_bp=\"${_bp#http://127.0.0.1:}\"; _bp=\"${_bp%%/*}\"; _bi=0; "
            + "until (: </dev/tcp/127.0.0.1/\"$_bp\") 2>/dev/null || [ \"$_bi\" -ge 60 ]; "
            + "do _bi=$((_bi+1)); sleep 0.5; done;; esac; "

    /// The guest command that clones `quotedURL` into `quotedPath` for a task
    /// with a clone URL — only when the folder holds no repository yet: an
    /// existing repo is left untouched (restarts never re-clone over work),
    /// a non-empty non-repo folder is refused rather than clobbered. Never
    /// prompts: a missing credential fails fast instead of hanging the
    /// start; an unknown SSH host is pinned on first contact.
    nonisolated static func cloneRepoCommand(quotedPath: String, quotedURL: String) -> String {
        "if git -C \(quotedPath) rev-parse --show-toplevel >/dev/null 2>&1; then :; "
            + "elif [ -e \(quotedPath) ] && [ -n \"$(ls -A \(quotedPath) 2>/dev/null)\" ]; then "
            + "echo 'the folder exists and is not a git repository' >&2; exit 3; "
            + "else " + proxyReadyFragment + "mkdir -p \"$(dirname \(quotedPath))\" && "
            + "GIT_TERMINAL_PROMPT=0 GIT_SSH_COMMAND='ssh -o StrictHostKeyChecking=accept-new -o BatchMode=yes' "
            // `--`: a URL that starts with "-" is a URL, never an option
            // (`--upload-pack=<program>`, `-c core.sshCommand=…`).
            + "git clone --quiet -- \(quotedURL) \(quotedPath) 2>&1 | tail -5 >&2; "
            + "test \"${PIPESTATUS[0]}\" -eq 0; fi"
    }
    /// A branch name safe to hand git — Bromure's commands and an agent's
    /// brief alike: what `git check-ref-format --branch` accepts, and never
    /// an option. Quoting stops the shell, not git: a parent branch named
    /// `--upload-pack=./pwn.sh` (HEAD can point at one, and the worktree's
    /// parent is read from HEAD) ran that program from `git pull --rebase`.
    nonisolated static func isSafeBranchName(_ s: String) -> Bool {
        BranchMergeCommands.isSafeBranchName(s)
    }
    /// The first of these names that isn't a plain branch name, if any.
    nonisolated static func unsafeBranch(_ names: String?...) -> String? {
        names.compactMap { $0 }.first { !isSafeBranchName($0) }
    }
    nonisolated static func unsafeBranchWhy(_ name: String) -> String {
        String(format: NSLocalizedString(
            "“%@” isn't a plain branch name — git would read it as an option. Rename the branch, then retry.",
            comment: "task landing: an option-shaped branch name"), name)
    }

    /// The reader `transcriptChunkCommand` runs in the guest (argv: file,
    /// known path, offset, window bytes, "tail"|"earlier"); prints
    /// `size\nstart\nend\n` then the file's bytes [start, end) — whole
    /// lines only, `start` always at a line's beginning.
    ///
    /// Bounded both ways, so one exec never ships (or reads) far more than
    /// its window — what keeps a call over a slow tunnel inside its timeout:
    /// - a first read aligns BACK to the start of the line the window opens
    ///   in only within another window's worth; a longer line (a multi-MB
    ///   tool result or screenshot) is skipped forward past instead — unless
    ///   it is the last whole line, which must still show;
    /// - a tail read more than `tailJumpFactor` windows behind the file
    ///   (the chat was away while the agent wrote tens of MB) starts over
    ///   from a fresh window at the end; "load earlier" fetches the gap;
    /// - the line scans walk 64 KB blocks (the old first read loaded the
    ///   whole file before the window to find one newline: 86 MB for a
    ///   long Claude session).
    /// "Earlier" always makes progress: a line longer than the window comes
    /// back whole rather than as nothing (which stalled "load earlier").
    nonisolated static var tailJumpFactor: Int { TranscriptChunkReader.tailJumpFactor }
    nonisolated static var transcriptReaderPython: String { TranscriptChunkReader.python }

    nonisolated static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// The verify command's word for a checkout whose status can't be read.
    nonisolated static let treeUnknownWord = "TREEUNKNOWN"

    /// The guest command that tails a plan session's live agent transcript.
    /// The agent runs IN the task's configured directory, so the session
    /// store entry is derived from that path the way each tool encodes it;
    /// `since` (epoch seconds) skips transcripts of earlier sessions in the
    /// same directory. Output is capped so a long session stays cheap to
    /// poll. `agent` is a canonical `BromureIcons` agent kind — nil (or a
    /// tool without a known store) searches every store and takes the
    /// newest match, so a tab whose label hasn't resolved yet still reads.
    /// Nil return when the path has characters we won't quote.
    nonisolated static func planTranscriptCommand(guestCwd: String, since: Int,
                                                  agent: String? = nil,
                                                  pinnedWindow: Int? = nil,
                                                  pin: TranscriptPin = TranscriptPin()) -> String? {
        guard let path = AgentSessionLocator.sanitized(guestCwd: guestCwd)
        else { return nil }
        var cmd = transcriptLocatePrefix(path: path, since: since, agent: agent,
                                         pinnedWindow: pinnedWindow, pin: pin)
        // iconv -c drops the orphan bytes a byte-cap cut can leave mid
        // UTF-8 sequence — a strict decode downstream used to collapse the
        // whole response.
        cmd += "if [ -n \"$f\" ]; then tail -c 300000 \"$f\" | iconv -f UTF-8 -t UTF-8 -c; fi; "
        if agent == nil || agent == "claude" {
            // The pq file is a PreToolUse hook's dump of a PENDING
            // AskUserQuestion (see the guest agent's _seed_question_hooks):
            // Claude Code doesn't write the assistant turn to the transcript
            // until the question is answered, so this is the only way the
            // window can show the question while it's actually being asked.
            // tr strips newlines so a pretty-printed dump still parses as one
            // transcript line. The pq name stays LOGICAL-path-encoded — the
            // hook derives it from $(pwd), which keeps the symlink.
            let enc2 = path.replacingOccurrences(of: ".", with: "-")
                .replacingOccurrences(of: "/", with: "-")
            let pq = "\"$HOME/.bromure/pq-\(enc2).json\""
            cmd += pendingQuestionDump(pq, since: since, framed: true)
        }
        return cmd
    }

    /// Prints the pending-question dump `pq` (a shell-quoted path) when it's
    /// newer than `since`; `framed` puts it on lines of its own. On iOS, a
    /// missing dump falls back to the newest one of the last 5 minutes: the
    /// phone may only know the session's folder by a different spelling
    /// than the hook's $(pwd), which names the dump.
    nonisolated static func pendingQuestionDump(_ pq: String, since: Int, framed: Bool) -> String {
        let print = framed ? "echo; tr -d '\\n' < \"$q\"; echo" : "tr -d '\\n' < \"$q\""
        #if os(iOS)
        let fallback = "if [ ! -f \"$q\" ]; then n=$(date +%s); "
            + "q=$(find \"$HOME/.bromure\" -maxdepth 1 -name 'pq-*.json' "
            + "-newermt @$((n-300)) 2>/dev/null | xargs -r ls -t 2>/dev/null | head -1); fi; "
        #else
        let fallback = ""
        #endif
        return "q=\(pq); " + fallback
            + "if [ -n \"$q\" ] && [ -n \"$(find \"$q\" -newermt @\(AgentSessionLocator.findEpoch(since)) 2>/dev/null)\" ]; "
            + "then \(print); fi"
    }
}

// Typing into an agent's tab when it's free, through any machine's exec.
extension CodingTaskEngine {
    /// The same, through any machine's exec (an attached Mac's, say).
    static func typeWhenFree(exec: @escaping (String) async throws -> String, tabIndex: Int, text: String,
                             patience: TimeInterval = 600) async -> Bool {
        await typeWhenFreeResult(exec: exec, target: .index(tabIndex), text: text, patience: patience) == .typed
    }

    enum TypeResult: Equatable {
        case typed
        /// A menu or dialog stayed open.
        case menuOpen
        /// Someone else's text sat in the agent's input box.
        case draftInBox
        /// Typed twice, and the agent kept it neither time.
        case notTaken
        /// The guard refused: the window isn't the intended one any more, or
        /// no agent holds it. Nothing was typed; never retried.
        case refused(PaneRefusal)
    }



    /// The pane's bottom rows with their escapes, for `AgentInputBox`.
    nonisolated static func inputProbeCommand(tabIndex: Int) -> String {
        inputProbeCommand(target: .index(tabIndex))
    }

    nonisolated static func inputProbeCommand(target: PaneTarget) -> String {
        PaneTypeGuard.resolve(target)
            + "[ -n \"$_bt\" ] && tmux capture-pane -p -e -t \"$_bt\" 2>/dev/null | \(AgentPhrases.tailRows)"
    }

    nonisolated static func cursorProbeCommand(target: PaneTarget) -> String {
        PaneTypeGuard.resolve(target)
            + "[ -n \"$_bt\" ] && { \(AgentInputBox.cursorProbeCommand(target: "\"$_bt\"")); }"
    }

    /// `typeWhenFree` with why it gave up. Never types onto text already
    /// in the agent's input box: our own message from an earlier try that
    /// held off before Enter just gets its Enter; anything else (a user's
    /// draft, a stray command) holds the text until the box is clear —
    /// concatenating the two would send neither as meant. A guard refusal
    /// (wrong window, a shell in the foreground) ends it at once.
    /// `type`: the machine's own guarded type (an attached Sidecar's
    /// `/type`), tried before the step-by-step one over `exec` -- on Windows
    /// that takes longer than an exec may (`ACAppDelegate.typeOnMachine`).
    ///
    /// `lane`: the pane's key (`PaneTypingLanes.key`). Typings into one pane
    /// take turns, each to its end: two at once read each other's text in
    /// the box -- a second message opening with the same words took the
    /// first one's paste for its own, pressed its Enter, and reported its
    /// own text delivered without ever typing it (Finding CWE-362, "Bulk
    /// Switchboard routing can mark a finding delivered without sending
    /// its brief").
    ///
    /// `patience` runs from the call, the wait for the lane included: a
    /// typing still waiting at its deadline leaves the line, and one let in
    /// late gets only what's left (Finding: "Bulk Switchboard sends can
    /// outlive their timeout by hours in the pane queue" -- each waiter got
    /// a fresh 600 s once in, so twelve behind a draft took two hours, and
    /// clearing the draft an hour on sent requests long since given up).
    static func typeWhenFreeResult(exec: @escaping (String) async throws -> String,
                                   type: ((PaneTarget, String) async -> RemoteTypeResult)? = nil,
                                   target: PaneTarget,
                                   text: String, patience: TimeInterval = 600,
                                   lane: String? = nil) async -> TypeResult {
        let deadline = Date().addingTimeInterval(patience)
        guard let lane else {
            return await typeWhenFreeUnqueued(exec: exec, type: type, target: target,
                                              text: text, deadline: deadline)
        }
        guard await PaneTypingLanes.shared.acquire(lane, until: deadline) else {
            // Never let in: the pane stayed taken, for what holds the
            // typing ahead (a draft, a menu).
            return await PaneTypingLanes.shared.lastOutcome(lane) ?? .menuOpen
        }
        let r = await typeWhenFreeUnqueued(exec: exec, type: type, target: target,
                                           text: text, deadline: deadline,
                                           onHold: { await PaneTypingLanes.shared.note(lane, $0) })
        await PaneTypingLanes.shared.release(lane)
        return r
    }

    private static func typeWhenFreeUnqueued(exec: @escaping (String) async throws -> String,
                                             type: ((PaneTarget, String) async -> RemoteTypeResult)?,
                                             target: PaneTarget,
                                             text: String, deadline: Date,
                                             onHold: ((TypeResult) async -> Void)? = nil) async -> TypeResult {
        var last: TypeResult = .menuOpen
        let label = "\(target.ref)"
        // Our text went in last round but its Enter never took: what the box
        // shows now is ours, however the agent drew it (omp's paste chip).
        var typedUnconfirmed = false
        var unconfirmedRounds = 0
        /// Something of ours may be in the box: a round ran.
        var tried = false
        var drops = 0
        // One send, however many rounds it takes: what an earlier round
        // pasted is never pasted again.
        var agentTarget = target
        agentTarget.foreground = .agent
        if agentTarget.sendID == nil { agentTarget.sendID = UUID().uuidString }
        while true {
            let screen = (try? await exec(inputProbeCommand(target: target))) ?? ""
            // It wasn't in the box, and now the agent works: it went in late.
            if drops > 0, screen.lowercased().contains("esc to interrupt") { return .typed }
            var command: String? = nil   // nil: the guarded type (staged when long)
            var held = false
            var box = AgentInputBox.content(screen)
            if box == .unknown {
                // No ruled box: the terminal cursor's line (Kimi's prompt).
                let probe = (try? await exec(cursorProbeCommand(target: target))) ?? ""
                box = AgentInputBox.cursorContent(probe)
            }
            if case .text(let draft) = box {
                // Ours: its start. Any other text is the user's next draft,
                // which an Enter would send (Finding CWE-362). After our
                // unconfirmed round, a paste's stand-in may be ours or the
                // user's (`confirmTaken` already pressed what it could tie
                // to us): left alone, and not delivered -- typing ours again
                // could send it twice.
                // Before our first try, a few words that open our text too
                // ("Please…") are the user's: only a good stretch of it is ours.
                if AgentInputBox.isOwn(draft, of: text), tried || draft.count >= min(40, text.count) {
                    BACDebug.log("type", "\(label): our text is already in the box — Enter only")
                    command = guardedEnterCommand(target: target)
                } else if typedUnconfirmed && PaneTypeGuard.isPasteStandIn(draft) {
                    BACDebug.log("type", "\(label): a paste in the box that may not be ours — left alone")
                    return .draftInBox
                } else {
                    BACDebug.log("type", "held text for \(label): the input box has text in it")
                    held = true
                    last = .draftInBox
                }
            }
            if !held {
                let run: String?
                tried = true
                if let command {
                    run = try? await exec(command)
                } else if let type, case .output(let out) = await type(agentTarget, text) {
                    run = out
                } else {
                    run = await PaneTypeGuard.runType(target: agentTarget, text: text) { try? await exec($0) }
                }
                guard let out = run else {
                    // The guest couldn't be asked: nothing is known typed.
                    last = .refused(.gone)
                    guard Date() < deadline else { return last }
                    await onHold?(last)
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    continue
                }
                if let r = PaneTypeGuard.refusal(in: out) {
                    BACDebug.log("type", "REFUSED to type into \(label): \(r.rawValue)")
                    return .refused(r)
                }
                if PaneTypeGuard.typed(in: out) { return .typed }
                if PaneTypeGuard.unconfirmed(in: out) {
                    BACDebug.log("type", "\(label): the Enter didn't take — confirming again")
                    typedUnconfirmed = true
                    unconfirmedRounds += 1
                    last = .draftInBox
                    // Never Enter after Enter for long: twice more, then the
                    // caller says it wasn't delivered.
                    guard Date() < deadline, unconfirmedRounds < 3 else { return last }
                    await onHold?(last)
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    continue
                }
                if out.contains(typeHeldMarker) {
                    BACDebug.log("type", "held text for \(label): a menu or dialog is open")
                    last = .menuOpen
                } else if PaneTypeGuard.dropped(in: out) {
                    // Its box is empty and no turn began: once more, as a
                    // new send, unless the agent turns out to be on it.
                    BACDebug.log("type", "\(label): the agent didn't keep the text")
                    last = .notTaken
                    drops += 1
                    guard drops < 2 else { return last }
                    agentTarget.sendID = UUID().uuidString
                } else {
                    // Ran, but didn't go through (tmux refused it): try
                    // again — what did land is found in the box next time.
                    BACDebug.log("type", "typing into \(label) FAILED — retrying")
                    last = .refused(.gone)
                }
            }
            guard Date() < deadline else { return last }
            await onHold?(last)
            try? await Task.sleep(nanoseconds: 5_000_000_000)
        }
    }

    /// Whether the user has unsent text in the agent's box (not `text`,
    /// ours): a line typed now would go out glued to it.
    static func userDraft(in target: PaneTarget, besides text: String,
                          exec: (String) async -> String?) async -> Bool {
        guard let screen = await exec(inputProbeCommand(target: target)),
              case .text(let draft) = AgentInputBox.content(screen) else { return false }
        return !AgentInputBox.isOwn(draft, of: text)
    }

    /// Enter for text already in the box — unless a menu came up, or the
    /// window stopped being the intended agent's.
    nonisolated static func guardedEnterCommand(tabIndex: Int) -> String {
        guardedEnterCommand(target: .index(tabIndex))
    }

    nonisolated static func guardedEnterCommand(target: PaneTarget) -> String {
        PaneTypeGuard.prelude(target) + menuFunction + PaneTypeGuard.confirmFunctions
            + "if _bg; then if _bm; then echo \(typeHeldMarker); else \(PaneTypeGuard.confirmedEnter); fi; fi"
    }

    /// The user-facing reason a guarded send typed nothing.
    nonisolated static func refusalReason(_ r: PaneRefusal, worker: String) -> String {
        switch r {
        case .shell:
            return String(format: NSLocalizedString(
                "%@ isn't running in the task's session any more (only a shell is left), so nothing was typed — Restart Session to bring it back.",
                comment: "task send refused"), worker)
        case .identity, .gone, .agent:
            return String(format: NSLocalizedString(
                "The task's session tab is gone or now belongs to something else, so nothing was typed into it — Restart Session to bring %@ back.",
                comment: "task send refused"), worker)
        }
    }
}

/// One typing at a time per agent pane (see `typeWhenFreeResult`'s `lane`):
/// the next waits for the one before it to end -- typed, held or given up.
actor PaneTypingLanes {
    static let shared = PaneTypingLanes()
    private var busy: Set<String> = []
    private var waiting: [String: [(id: UUID, deadline: Date, turn: CheckedContinuation<Bool, Never>)]] = [:]
    /// The time a deadline is checked against (a test sets it ahead).
    private let now: @Sendable () -> Date

    init(now: @escaping @Sendable () -> Date = { Date() }) { self.now = now }
    /// What holds each pane's typing now (a draft, a menu): what a waiter
    /// that gave up reports -- the same keeps the pane taken.
    private var outcomes: [String: CodingTaskEngine.TypeResult] = [:]

    /// A pane on one machine: the workspace (or attached machine) and the
    /// pane as the caller names it.
    nonisolated static func key(profileID: UUID, target: PaneTarget) -> String {
        "\(profileID.uuidString)|\(target.ref)"
    }

    /// The lane, or false when `deadline` came first: out of the line then,
    /// never let in after.
    @discardableResult
    func acquire(_ key: String, until deadline: Date = .distantFuture) async -> Bool {
        guard busy.contains(key) else { busy.insert(key); return true }
        guard deadline > now() else { return false }
        let id = UUID()
        if deadline != .distantFuture {
            let wait = deadline.timeIntervalSince(now())
            Task {
                try? await Task.sleep(nanoseconds: UInt64(max(0, wait) * 1_000_000_000))
                await self.expire(key, id)
            }
        }
        return await withCheckedContinuation { waiting[key, default: []].append((id, deadline, $0)) }
    }

    private func expire(_ key: String, _ id: UUID) {
        guard var queue = waiting[key], let i = queue.firstIndex(where: { $0.id == id }) else { return }
        let gone = queue.remove(at: i)
        waiting[key] = queue.isEmpty ? nil : queue
        gone.turn.resume(returning: false)
    }

    /// The lane passes to the next in line whose deadline hasn't passed, or
    /// is free. A waiter past its deadline is let go with false here, its
    /// timer not run yet (a busy executor, a wake from sleep): handed the
    /// lane, an expired Switchboard send went in after its wait budget
    /// (Finding: "Pane handoff can grant an expired Switchboard send before
    /// its timer runs").
    func release(_ key: String) {
        outcomes[key] = nil
        var queue = waiting[key] ?? []
        let t = now()
        while !queue.isEmpty {
            let next = queue.removeFirst()
            guard next.deadline > t else { next.turn.resume(returning: false); continue }
            waiting[key] = queue.isEmpty ? nil : queue
            next.turn.resume(returning: true)
            return
        }
        waiting[key] = nil
        busy.remove(key)
    }

    /// The lane's holder is held, and why.
    func note(_ key: String, _ why: CodingTaskEngine.TypeResult) { outcomes[key] = why }

    func lastOutcome(_ key: String) -> CodingTaskEngine.TypeResult? { outcomes[key] }
}
