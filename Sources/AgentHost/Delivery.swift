import Foundation

/// A session's tab, as typing a message needs it.
struct SessionTab: TypingTab {
    let engine: SessionEngine
    let id: UUID
    let agent: String

    private func window() -> Tmux.Window?? {
        guard let all = Tmux.listWindows() else { return .none }
        return .some(all.first { $0.sessionID == id.uuidString })
    }

    func find() -> TypingTabState {
        switch window() {
        case .none: return .unknown
        case .some(.none): return .gone
        case .some(.some(let w)): return .open(w.windowID)
        }
    }

    func front() -> TypingFront {
        guard let found = window() else { return .unknown }
        guard let w = found else { return .other }
        return SessionEngine.front(tty: w.tty)
    }

    func screen() -> TypingScreen? {
        guard let w = window() ?? nil else { return nil }
        // With its colours: a placeholder isn't text in the box.
        let r = Tmux.run(["capture-pane", "-p", "-e", "-t", w.paneID])
        guard r.status == 0 else { return nil }
        let plain = AgentInputBox.rows(r.out).map(\.text).joined(separator: "\n")
        let box: String?
        switch AgentInputBox.content(r.out) {
        case .empty: box = ""
        case .text(let t): box = t
        case .unknown: box = nil
        }
        return TypingScreen(text: plain, menu: Tmux.menuOpen(screen: plain, agent: agent), box: box)
    }

    func readsAsMenu(_ text: String) -> Bool { Tmux.menuOpen(screen: text, agent: agent) }

    func paste(_ body: String) -> Bool {
        guard let w = window() ?? nil else { return false }
        return Tmux.paste(body, into: w.paneID)
    }

    func enter() -> Bool {
        guard let w = window() ?? nil else { return false }
        return Tmux.run(["send-keys", "-t", w.paneID, "Enter"]).status == 0
    }

    var isStarting: Bool {
        guard let since = engine.session(id)?.launchingSince else { return false }
        return Date().timeIntervalSince(since) < 2 * MessageTyping.startupGrace
    }

    var isFresh: Bool {
        guard let s = engine.session(id) else { return false }
        let opened = max(s.createdAt, s.resumedAt ?? .distantPast)
        return s.launchingSince != nil || Date().timeIntervalSince(opened) < MessageTyping.startupGrace
    }
}

/// Getting a message to a session's agent, and telling what came of it.
extension SessionEngine {
    /// Typed when the agent runs, else as the opening message of a resumed one.
    func deliver(_ id: UUID, _ text: String, patience: TimeInterval,
                 waiting: @escaping (String) -> Void = { _ in }) -> SendOps.Outcome {
        // Muse's `resume` takes no message: typed once it's up.
        let inLine = session(id)?.tool != "muse"
        switch ensureOpen(id, message: inLine ? text : nil) {
        case .failure(let e): return .failed(e)
        case .success(true) where inLine: return .resumed
        case .success: break
        }
        guard let s = session(id) else { return .failed(.notFound("unknown session")) }
        // Paths a client names for a Linux guest (drops, inbox) are under
        // /home/ubuntu; here they live in the real home. LF kept: a CR
        // typed is Return.
        let body = Self.completionSafe(HostExec.mapHome(text).replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n"))
        let r = MessageTyping(tab: SessionTab(engine: self, id: id, agent: s.tool), lanes: lanes,
                              patience: patience, waiting: waiting).type(body)
        guard let why = r.problem else { return .typed }
        AgentHostLog.log("sessions: message to \(id): \(why)")
        return .failed(.bad(why))
    }

    /// `deliver` for a message of ours that nobody waits for.
    @discardableResult
    func tell(_ id: UUID, _ text: String) -> HostError? {
        if case .failed(let e) = deliver(id, text, patience: SendOps.noticePatience) { return e }
        return nil
    }

    /// `text` with a space after it when it ends in a token an agent's
    /// composer completes -- a path, a slash command, an @-mention, a $skill
    /// (Bromure AC's PaneTypeGuard.completionSafe): the Enter would take the
    /// popup's pick.
    static func completionSafe(_ text: String) -> String {
        guard let end = text.last, !end.isWhitespace else { return text }
        let tokens = text.split(whereSeparator: \.isWhitespace)
        guard tokens.count >= 2, let last = tokens.last, let first = last.first,
              "/@$".contains(first) || last.contains("/") else { return text }
        return text + " "
    }

    /// Opens a tab for a session that has none, or whose agent ended and
    /// left its shell there (that tab stays, no longer the session's); false
    /// when it runs already. One at a time: two clicks on Resume opened two
    /// tabs.
    func ensureOpen(_ id: UUID, message: String?) -> Result<Bool, HostError> {
        launchLock.lock(); defer { launchLock.unlock() }
        guard let s = session(id) else { return .failure(.notFound("unknown session")) }
        if s.windowIndex != nil {
            guard let windows = Tmux.listWindows() else { return .failure(.failed(MessageTyping.noTmux)) }
            if let w = windows.first(where: { $0.sessionID == id.uuidString }) {
                // Only when `ps` says so: a failed look isn't an agent gone.
                let left = s.agentSeenAt != nil && s.launchingSince == nil
                    && Self.runningAgents(in: [w])?.isEmpty == true
                guard left else { return .success(false) }
                Tmux.setWindowOption(w.index, "@bromure_session", "")
            }
        }
        return openTab(s, message: message, resume: s.agentTranscriptID ?? "").map { true }
    }

    /// Starts session `s`'s agent in a new tab and binds it.
    func openTab(_ s: HostSession, message: String?, resume: String?) -> Result<Void, HostError> {
        let line: String
        switch Self.launchLine(tool: s.tool, message: message, resume: resume) {
        case .success(let l): line = l
        case .failure(let e): return .failure(e)
        }
        guard let idx = Tmux.newWindow(cwd: s.cwd, name: s.tool, command: line,
                                       options: ["@display": s.title, "@bromure_session": s.id.uuidString])
        else { return .failure(.failed("Couldn't open a tmux window")) }
        update(s.id) {
            $0.windowIndex = idx
            $0.launchDisplay = $0.title
            $0.launchingSince = Date()
            $0.resumedAt = Date()
            $0.endedAt = nil
            $0.archivedAt = nil
        }
        return .success(())
    }

    /// tmux refuses a command over 16 KB; a longer opening message goes in
    /// through a file the shell reads.
    static let maxLaunchLine = 12_000

    /// The tab's whole command: the agent under the user's shell.
    static func launchLine(tool: String, message: String?, resume: String?, cloneURL: String? = nil,
                           extraArgs: [String] = []) -> Result<String, HostError> {
        func line(_ word: String?) -> String {
            wrap(launchCommand(tool: tool, messageWord: word, resume: resume, cloneURL: cloneURL, extraArgs: extraArgs))
        }
        guard let message else { return .success(line(nil)) }
        let text = HostExec.mapHome(message)
        let inline = line(shellQuote(text))
        if inline.utf8.count <= maxLaunchLine { return .success(inline) }
        let file = AgentHostPaths.dropsDir.appendingPathComponent("message-\(UUID().uuidString).md")
        do {
            try FileManager.default.createDirectory(at: AgentHostPaths.dropsDir, withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch {
            return .failure(.failed("Couldn't save the message for the agent: \(error.localizedDescription)"))
        }
        return .success(line("\"$(cat \(shellQuote(file.path)))\""))
    }

    // MARK: The verbs

    /// `POST …/send {text}`.
    func sendCommand(_ id: UUID, _ text: String?) -> Result<[String: Any], HostError> {
        guard let text, !text.isEmpty else { return .failure(.bad("text required")) }
        return ops.start(id, deliver: { op in
            self.deliver(id, text, patience: SendOps.sendPatience, waiting: op.setWaiting)
        }).reply(within: SendOps.replyBudget)
    }

    /// `POST …/resume {message?, attachments?}`. ok is true while the
    /// message still waits (delivery "pending", with its op): a client from
    /// before that reads anything else as a session that didn't resume.
    func resumeCommand(_ id: UUID, _ body: [String: Any]) -> Result<[String: Any], HostError> {
        let files = (body["attachments"] as? [[String: Any]]) ?? []
        let staged: [String]
        switch Self.stage(files) {
        case .success(let s): staged = s
        case .failure(let e): return .failure(e)
        }
        let message = Self.withFiles((body["message"] as? String) ?? "", staged)
        if message.isEmpty {
            if case .failure(let e) = ensureOpen(id, message: nil) { return .failure(e) }
            update(id) { $0.archivedAt = nil }
            return .success(["ok": true])
        }
        update(id) { $0.archivedAt = nil }
        return ops.start(id, deliver: { op in
            self.deliver(id, message, patience: SendOps.noticePatience, waiting: op.setWaiting)
        }).reply(within: SendOps.replyBudget).map {
            var r = $0
            r["ok"] = true
            if !files.isEmpty { r["attachments"] = staged.count }
            return r
        }
    }

    /// Sends the draft review comments; each is marked sent only once they
    /// went in. While one send of them is under way, asking again answers
    /// for that one.
    func reviewSend(_ id: UUID) -> Result<[String: Any], HostError> {
        var count = 0
        let r = ops.review(id) { done in
            let drafts = (session(id)?.reviewComments ?? []).filter { $0.sentAt == nil }
            guard !drafts.isEmpty else { return nil }
            count = drafts.count
            let ids = Set(drafts.map(\.id)), message = Self.reviewMessage(drafts)
            return ops.start(id, deliver: { op in
                self.deliver(id, message, patience: SendOps.sendPatience, waiting: op.setWaiting)
            }, after: { outcome in
                if case .failed = outcome {} else {
                    self.update(id) { s in
                        s.reviewComments = s.reviewComments?.map { c in
                            var c = c
                            if ids.contains(c.id) { c.sentAt = Date() }
                            return c
                        }
                    }
                }
                done()
            })
        }
        guard let (op, mine) = r else { return .success(["ok": true, "sent": 0]) }
        return op.reply(within: SendOps.replyBudget).map {
            var r = $0
            let pending = r["delivery"] as? String == "pending"
            r["ok"] = true
            r["sent"] = mine && !pending ? count : 0
            return r
        }
    }

    // MARK: Files

    /// A message naming the files staged for it.
    static func withFiles(_ message: String, _ staged: [String]) -> String {
        guard !staged.isEmpty else { return message }
        return message + (message.isEmpty ? "" : "\n\n") + staged.joined(separator: "\n")
    }

    /// Files dropped on a client's composer ({name, data, folder?}), written
    /// to ~/.bromure/drops; their paths. All or an error: a message mustn't
    /// go without the file it talks about.
    static func stage(_ attachments: [[String: Any]]) -> Result<[String], HostError> {
        guard !attachments.isEmpty else { return .success([]) }
        let fm = FileManager.default
        let stamp = Int(Date().timeIntervalSince1970 * 1000)
        var paths: [String] = []
        for (i, a) in attachments.enumerated() {
            let name = ((a["name"] as? String ?? "") as NSString).lastPathComponent
            guard !name.isEmpty, name != "/", name != ".", name != "..",
                  let data = (a["data"] as? String).flatMap({ Data(base64Encoded: $0) }) else {
                return .failure(.bad("Couldn't read the attached file “\(name)”."))
            }
            let dest = AgentHostPaths.dropsDir.appendingPathComponent("\(stamp)_\(i)_\(name)")
            do {
                try fm.createDirectory(at: AgentHostPaths.dropsDir, withIntermediateDirectories: true)
                guard a["folder"] as? Bool == true else {
                    try data.write(to: dest)
                    paths.append(dest.path)
                    continue
                }
                let tar = dest.appendingPathExtension("tar")
                defer { try? fm.removeItem(at: tar) }
                try data.write(to: tar)
                try fm.createDirectory(at: dest, withIntermediateDirectories: true)
                let r = HostProcess.run(executable: "/usr/bin/tar", args: ["-xf", tar.path, "-C", dest.path],
                                        env: ["PATH": "/usr/bin:/bin"], timeout: 60)
                guard r.status == 0 else { throw HostError.failed(r.stderr) }
                paths.append(dest.path)
            } catch {
                return .failure(.failed("Couldn't save the attached file “\(name)”: "
                    + ((error as? HostError)?.message ?? error.localizedDescription)))
            }
        }
        return .success(paths)
    }
}
