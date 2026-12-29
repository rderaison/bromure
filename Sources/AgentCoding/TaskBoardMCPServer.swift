import Foundation
#if canImport(Virtualization)
@preconcurrency import Virtualization
#endif

// The coding-board MCP exposed to in-VM task agents: read the task card,
// record the agreed plan on it, split follow-up work into subtask cards, and
// hand the task to review — typed tools instead of prose conventions.
// Transport is the browser MCP's exact pattern: the guest launches a stdio
// shim (bromure-task-mcp.py) that pipes line-delimited JSON-RPC over vsock
// (port 5831) to this host-side handler. The shim's first line after every
// (re)connect is "bromure-hello <branch>", which binds the connection to the
// task whose worktree branch that is.

/// A line-oriented MCP handler a `TaskMCPVsockBridge` can serve: one
/// JSON-RPC request line in, one response line out (nil for notifications).
/// `branch` is what the shim announced with "bromure-hello", if anything.
@MainActor
protocol MCPLineHandler: AnyObject {
    func handle(line: String, branch: String?) async -> String?
    /// The answer to `line` couldn't be written (the connection is gone):
    /// whatever answering it took must not count as seen.
    @MainActor func responseNotWritten(to line: String, branch: String?)
}

extension MCPLineHandler {
    @MainActor func responseNotWritten(to line: String, branch: String?) {}
}

@MainActor
final class TaskBoardMCPServer: MCPLineHandler {
    private let profileID: Profile.ID
    private let store: () -> CodingTaskStore?
    private let engine: () -> CodingTaskEngine?

    init(profileID: Profile.ID,
         store: @escaping () -> CodingTaskStore?,
         engine: @escaping () -> CodingTaskEngine?) {
        self.profileID = profileID
        self.store = store
        self.engine = engine
    }

    // MARK: - JSON-RPC line handling

    /// Handle one request line for a connection bound to `branch`; returns
    /// the response line, or nil for notifications.
    func handle(line: String, branch: String?) async -> String? {
        guard let data = line.data(using: .utf8),
              let msg = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        let id = msg["id"]
        let method = msg["method"] as? String ?? ""
        let params = msg["params"] as? [String: Any] ?? [:]

        switch method {
        case "initialize":
            return respond(id: id, result: [
                "protocolVersion": "2025-03-26",
                "serverInfo": ["name": "bromure-board", "version": "1.0.0"],
                "capabilities": ["tools": ["listChanged": false]],
                "instructions": Self.serverInstructions,
            ])
        case "notifications/initialized", "notifications/cancelled":
            return nil
        case "ping":
            return respond(id: id, result: [:])
        case "tools/list":
            return respond(id: id, result: ["tools": Self.toolDefinitions])
        case "tools/call":
            let name = params["name"] as? String ?? ""
            let args = params["arguments"] as? [String: Any] ?? [:]
            if name == "board_report_landing" {
                return respond(id: id, result: await reportLanding(args: args, branch: branch))
            }
            return respond(id: id, result: callTool(name: name, args: args, branch: branch))
        default:
            guard id != nil else { return nil }
            return respondError(id: id, code: -32601, message: "Method not found: \(method)")
        }
    }

    // MARK: - Tools

    static let serverInstructions = """
    Tools for the Bromure coding board. This session IS a board task: \
    board_get_task returns your task (description, review comments, plan); \
    board_set_plan records the agreed plan on the task; \
    board_create_subtasks files follow-up work as phases in the Plan column \
    (declare inter-phase ordering in dependsOn — prose is not enforced); \
    board_set_dependencies corrects a filed phase's dependency list; \
    board_ready_for_review hands this task to the Review column — \
    call it as your last action once everything is committed; \
    board_report_landing reports how landing an approved task went \
    (merged, pr_opened, or blocked with the reason).
    """

    static let toolDefinitions: [[String: Any]] = [
        [
            "name": "board_get_task",
            "description": "The coding-board task this session is working on: title, description, stage, plan, and review comments.",
            "inputSchema": ["type": "object", "properties": [:] as [String: Any]],
        ],
        [
            "name": "board_set_plan",
            "description": "Record the agreed implementation plan (markdown) on this task. Overwrites the previous plan.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "plan": ["type": "string", "description": "The plan, markdown."],
                    "phaseCount": ["type": "integer",
                                   "description": "How many phases the plan has in total (filed or still to file). The brief only counts as done once that many phases are filed and done."],
                ],
                "required": ["plan"],
            ],
        ],
        [
            "name": "board_create_subtasks",
            "description": "File follow-up work as ordered phases (tasks) in the board's Plan column, linked to this task (same workspace and repository). Use for work that is out of scope for this session. Each may declare dependsOn: 1-based phase numbers (counting ALL phases filed for this task so far, across calls, in filing order) that must be DONE before it can start. dependsOn metadata is the ONLY sequencing the board enforces — dependencies described in a phase's text are ignored, and a phase without dependsOn can start in parallel with everything else.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "subtasks": [
                        "type": "array",
                        "items": [
                            "type": "object",
                            "properties": [
                                "title": ["type": "string"],
                                "details": ["type": "string", "description": "Markdown description of the phase."],
                                "dependsOn": ["type": "array", "items": ["type": "integer"],
                                              "description": "1-based phase numbers this one waits for, counting all phases filed for this task so far (earlier calls included)."],
                                "size": ["type": "string", "enum": TaskSize.allCases.map(\.rawValue),
                                         "description": "How capable a model the phase needs: small for mechanical, well-specified work; medium for ordinary features and fixes; large for design, hard debugging or wide changes. When unsure, the smaller one. The user can change it. Omit to leave it to the user."],
                            ],
                            "required": ["title"],
                        ],
                    ],
                ],
                "required": ["subtasks"],
            ],
        ],
        [
            "name": "board_set_dependencies",
            "description": "Declare or correct phase dependencies after filing. Each entry names a phase (1-based number in filing order across all of this task's phases) and the phase numbers it must wait for; the entry REPLACES that phase's dependency list. Use this when the graph echoed by board_create_subtasks doesn't match your plan.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "dependencies": [
                        "type": "array",
                        "items": [
                            "type": "object",
                            "properties": [
                                "phase": ["type": "integer"],
                                "dependsOn": ["type": "array", "items": ["type": "integer"]],
                            ],
                            "required": ["phase", "dependsOn"],
                        ],
                    ],
                ],
                "required": ["dependencies"],
            ],
        ],
        [
            "name": "board_ready_for_review",
            "description": "Hand this task to the Review column. Call ONLY after all work is committed to the branch.",
            "inputSchema": ["type": "object", "properties": [:] as [String: Any]],
        ],
        [
            "name": "board_report_landing",
            "description": "Report how landing this approved task went: \"merged\" once the target branch has your work (Bromure checks it in git), \"pr_opened\" with the pull request's URL, or \"blocked\" with the reason when you can't land it.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "status": ["type": "string", "enum": ["merged", "pr_opened", "blocked"]],
                    "summary": ["type": "string", "description": "One line: what landed where, or what's in the way."],
                    "prURL": ["type": "string", "description": "The pull request's URL (pr_opened)."],
                ],
                "required": ["status", "summary"],
            ],
        ],
    ]

    /// board_report_landing: the task's agent says how its landing went.
    private func reportLanding(args: [String: Any], branch: String?) async -> [String: Any] {
        // A task Bromure just saw land (Done, in its post-landing grace)
        // still answers its agent's report.
        guard let task = resolveTask(branch: branch) ?? recentlyLandedTask(branch: branch) else {
            return errorResult("This session isn't bound to a board task (branch: \(branch ?? "none")).")
        }
        guard let engine = engine() else { return errorResult("board unavailable") }
        let status = args["status"] as? String ?? ""
        let summary = args["summary"] as? String ?? ""
        let r = await engine.reportLanding(task.id, status: status, summary: summary,
                                           prURL: args["prURL"] as? String)
        BACDebug.log("tasks", "“\(task.title)”: landing reported via MCP (\(status))")
        return r.ok ? textResult(r.message) : errorResult(r.message)
    }

    /// The task this connection is working on: the branch's live task in
    /// this workspace (in progress or already in review for late calls).
    /// One line per phase of `parentID`, in filing order, with its recorded
    /// dependencies as plan-wide phase numbers — what create/set echo back.
    private func dependencyGraphSummary(parentID: UUID, store: CodingTaskStore) -> String {
        let phases = store.tasks
            .filter { $0.parentTaskID == parentID }
            .sorted { $0.createdAt < $1.createdAt }
        let numByID = Dictionary(uniqueKeysWithValues:
            phases.enumerated().map { ($1.id, $0 + 1) })
        return phases.map { p in
            let deps = (p.dependsOn ?? []).compactMap { numByID[$0] }.sorted()
            let suffix = deps.isEmpty
                ? "no dependencies — can start immediately"
                : "waits for \(deps.map(String.init).joined(separator: ", "))"
            return "\(numByID[p.id]!). \(p.title) (\(suffix))"
        }.joined(separator: "\n")
    }

    /// The branch's Done task while it is still in its post-landing grace.
    private func recentlyLandedTask(branch: String?) -> CodingTask? {
        guard let branch, branch.hasPrefix("wt/"), let store = store(),
              let engine = engine() else { return nil }
        let slugPart = String(branch.dropFirst(3))
        return store.tasks.first { t in
            guard t.profileID == profileID, t.stage == .done,
                  engine.inLandingGrace(t.id), let slug = t.branchSlug else { return false }
            return slugPart == slug || (slugPart.hasPrefix(slug + "-")
                && Int(slugPart.dropFirst(slug.count + 1)) != nil)
        }
    }

    private func resolveTask(branch: String?) -> CodingTask? {
        guard let branch, branch.hasPrefix("wt/"), let store = store() else { return nil }
        let slugPart = String(branch.dropFirst(3))
        return store.tasks.first { t in
            guard t.profileID == profileID,
                  t.stage != .done,   // backlog included: planner sessions bind their parent
                  let slug = t.branchSlug else { return false }
            return slugPart == slug || (slugPart.hasPrefix(slug + "-")
                && Int(slugPart.dropFirst(slug.count + 1)) != nil)
        }
    }

    private func callTool(name: String, args: [String: Any],
                          branch: String?) -> [String: Any] {
        guard let store = store() else { return errorResult("board unavailable") }
        guard let task = resolveTask(branch: branch) else {
            return errorResult(
                "This session isn't bound to a board task (branch: \(branch ?? "none")).")
        }
        switch name {
        case "board_get_task":
            var doc: [String: Any] = [
                "title": task.title,
                "details": task.details,
                "stage": task.stage.rawValue,
                "branch": task.branch ?? branch ?? "",
            ]
            if let plan = task.plan { doc["plan"] = plan }
            if !task.comments.isEmpty {
                doc["reviewComments"] = task.comments.map { c -> [String: Any] in
                    var out: [String: Any] = ["text": c.text, "sent": c.sentAt != nil]
                    if let f = c.file { out["file"] = f }
                    return out
                }
            }
            return textResult(jsonString(doc))
        case "board_set_plan":
            guard let plan = args["plan"] as? String,
                  !plan.trimmingCharacters(in: .whitespaces).isEmpty else {
                return errorResult("plan (markdown) is required")
            }
            let phaseCount = (args["phaseCount"] as? Int).flatMap { (1...200).contains($0) ? $0 : nil }
            store.mutate(task.id) {
                $0.plan = plan
                if let phaseCount { $0.plannedPhases = phaseCount }
                // A planner session delivering output ends the card's
                // in-flight spinner.
                if $0.stage == .backlog { $0.validatedAt = Date() }
            }
            BACDebug.log("tasks", "“\(task.title)”: plan recorded via MCP")
            return textResult("Plan recorded on the task.")
        case "board_create_subtasks":
            guard let raw = args["subtasks"] as? [[String: Any]], !raw.isEmpty else {
                return errorResult("subtasks (non-empty array) is required")
            }
            // Runaway-agent guard, not a plan-size limit — bigger plans just
            // file in batches (dependsOn numbers span calls).
            guard raw.count <= 40 else {
                return errorResult("at most 40 subtasks per call — file the plan in "
                    + "several calls (dependsOn phase numbers count ALL phases filed "
                    + "for this task so far, so cross-call dependencies work)")
            }
            // Phases already filed for this parent by EARLIER calls, in plan
            // order. dependsOn indices number the parent's whole phase list —
            // a planner that files its phases across several calls used to get
            // its cross-call dependencies silently dropped (out of range for
            // "this call's array"), so "Phase 3 depends on Phase 2" started
            // Phase 3 immediately.
            let priorTasks = store.tasks
                .filter { $0.parentTaskID == task.id }
                .sorted { $0.createdAt < $1.createdAt }
            let prior = priorTasks.map(\.id)
            var titles: [String] = []
            var slotIDs: [UUID?] = []   // one slot per raw entry; nil = skipped
            // Anchor after the last prior phase: within a call phases are
            // spaced 1s apart, so a later call's raw Date() could land BETWEEN
            // them and scramble plan order (and with it the numbering above).
            let base = max(Date(),
                           priorTasks.last?.createdAt.addingTimeInterval(1) ?? .distantPast)
            for item in raw {
                guard let title = item["title"] as? String,
                      !title.trimmingCharacters(in: .whitespaces).isEmpty else {
                    slotIDs.append(nil)
                    continue
                }
                var sub = CodingTask(
                    title: title,
                    details: item["details"] as? String ?? "",
                    profileID: task.profileID,
                    repoPath: task.repoPath,
                    tool: task.tool,
                    stage: .planning,
                    createdAt: base.addingTimeInterval(Double(titles.count) * 1.0),
                    parentTaskID: task.id)
                sub.size = (item["size"] as? String).flatMap(TaskSize.init(rawValue:))
                if task.lead != nil {
                    // Carried out as the task itself would have been.
                    sub.size = sub.size ?? task.size
                    sub.model = task.model
                    sub.checkWork = task.checkWork
                    sub.finish = task.finish
                }
                store.upsert(sub)
                titles.append(title)
                slotIDs.append(sub.id)
            }
            // Second pass: resolve dependsOn phase numbers against prior
            // phases + this call's, in filing order. (With no prior phases
            // this matches the old "indices into this call" numbering.)
            let all = prior + slotIDs.compactMap { $0 }
            for (i, item) in raw.enumerated() {
                guard let selfID = slotIDs[i] else { continue }
                let deps = ((item["dependsOn"] as? [Int]) ?? []).compactMap { idx -> UUID? in
                    guard idx >= 1, idx <= all.count, all[idx - 1] != selfID else { return nil }
                    return all[idx - 1]
                }
                if !deps.isEmpty { store.mutate(selfID) { $0.dependsOn = deps } }
            }
            guard !titles.isEmpty else { return errorResult("no valid subtasks") }
            store.mutate(task.id) {
                if $0.stage == .backlog { $0.validatedAt = Date() }
            }
            BACDebug.log("tasks", "“\(task.title)”: \(titles.count) subtask(s) filed via MCP")
            // Echo the RECORDED graph so the planner can catch a phase it
            // forgot to sequence (prose dependencies are not enforced).
            return textResult("Filed \(titles.count) phase(s). Recorded phase list:\n"
                + dependencyGraphSummary(parentID: task.id, store: store)
                + "\nOnly dependsOn metadata sequences phases — anything only "
                + "stated in a phase's description is NOT enforced. Fix omissions with "
                + "board_set_dependencies.")
        case "board_set_dependencies":
            guard let raw = args["dependencies"] as? [[String: Any]], !raw.isEmpty else {
                return errorResult("dependencies (non-empty array) is required")
            }
            let phases = store.tasks
                .filter { $0.parentTaskID == task.id }
                .sorted { $0.createdAt < $1.createdAt }
            guard !phases.isEmpty else {
                return errorResult("no phases filed for this task yet")
            }
            var updated = 0
            for item in raw {
                guard let n = item["phase"] as? Int, n >= 1, n <= phases.count else { continue }
                let selfID = phases[n - 1].id
                let deps = ((item["dependsOn"] as? [Int]) ?? []).compactMap { idx -> UUID? in
                    guard idx >= 1, idx <= phases.count, phases[idx - 1].id != selfID
                    else { return nil }
                    return phases[idx - 1].id
                }
                store.mutate(selfID) { $0.dependsOn = deps.isEmpty ? nil : deps }
                updated += 1
            }
            guard updated > 0 else { return errorResult("no valid phase numbers") }
            // A queued phase whose corrected deps are all Done starts now;
            // running/finished phases just carry the updated metadata.
            engine()?.pumpQueue()
            BACDebug.log("tasks", "“\(task.title)”: dependencies set on \(updated) phase(s) via MCP")
            return textResult("Recorded. Phase list is now:\n"
                + dependencyGraphSummary(parentID: task.id, store: store))
        case "board_ready_for_review":
            guard task.stage == .inProgress || task.stage == .planning else {
                return textResult("Already in \(task.stage.rawValue).")
            }
            engine()?.handToReview(profileID: profileID, worktreeBranch: branch)
            let now = store.task(task.id)?.stage
            guard now == .testing else {
                return errorResult("could not move the task to review — is the branch still checked out?")
            }
            BACDebug.log("tasks", "“\(task.title)”: handed to review via MCP")
            return textResult("Task moved to Review. The user reviews the diff from here; when they approve it you may be asked to land it.")
        default:
            return errorResult("Unknown tool: \(name)")
        }
    }

    // MARK: - JSON helpers (BrowserMCPServer conventions)

    private func textResult(_ s: String) -> [String: Any] {
        ["content": [["type": "text", "text": s]]]
    }

    private func errorResult(_ msg: String) -> [String: Any] {
        ["content": [["type": "text", "text": "Error: \(msg)"]], "isError": true]
    }

    private func jsonString(_ v: Any) -> String {
        guard JSONSerialization.isValidJSONObject(v),
              let data = try? JSONSerialization.data(
                withJSONObject: v, options: [.sortedKeys]),
              let s = String(data: data, encoding: .utf8) else { return "\(v)" }
        return s
    }

    private func respond(id: Any?, result: [String: Any]) -> String? {
        var msg: [String: Any] = ["jsonrpc": "2.0", "result": result]
        if let id { msg["id"] = id } else { return nil }
        guard let data = try? JSONSerialization.data(withJSONObject: msg),
              let s = String(data: data, encoding: .utf8) else { return nil }
        return s
    }

    private func respondError(id: Any?, code: Int, message: String) -> String? {
        var msg: [String: Any] = [
            "jsonrpc": "2.0",
            "error": ["code": code, "message": message],
        ]
        if let id { msg["id"] = id } else { return nil }
        guard let data = try? JSONSerialization.data(withJSONObject: msg),
              let s = String(data: data, encoding: .utf8) else { return nil }
        return s
    }
}

#if canImport(Virtualization)   // the Linux daemon bridges its own (hybrid vsock)
// MARK: - Vsock bridge

/// Host-side vsock listener for a line-oriented MCP — the task board on
/// port 5831, the automations MCP on 5833 — the browser bridge's pattern
/// minus the fat-client splicing. Each connection remembers the branch its
/// shim announced with "bromure-hello <branch>" (the board binds on it).
@MainActor
final class TaskMCPVsockBridge: NSObject {
    nonisolated static let vsockPort = SessionDisk.taskBoardMCPVsockPort

    private weak var socketDevice: VZVirtioSocketDevice?
    private var listenerDelegate: TaskMCPListenerDelegate?
    private let server: any MCPLineHandler
    private let port: UInt32
    private var connections: [ObjectIdentifier: Connection] = [:]

    /// `profileID`: the workspace whose quarantine refuses every request
    /// (QuarantineGatedMCP).
    init(socketDevice: VZVirtioSocketDevice, profileID: UUID? = nil, server: any MCPLineHandler,
         port: UInt32 = TaskMCPVsockBridge.vsockPort) {
        self.socketDevice = socketDevice
        self.server = profileID.map { QuarantineGatedMCP(server, profileID: $0) } ?? server
        self.port = port
        super.init()
        let delegate = TaskMCPListenerDelegate { [weak self] conn in self?.adopt(conn) }
        listenerDelegate = delegate
        let listener = VZVirtioSocketListener()
        listener.delegate = delegate
        socketDevice.setSocketListener(listener, forPort: port)
    }

    func stop() {
        socketDevice?.removeSocketListener(forPort: port)
        for (_, c) in connections { c.cancel() }
        connections.removeAll()
    }

    private func adopt(_ conn: VZVirtioSocketConnection) {
        let c = Connection(conn: conn, server: server) { [weak self] c in
            self?.connections.removeValue(forKey: ObjectIdentifier(c))
        }
        connections[ObjectIdentifier(c)] = c
        c.start()
    }

    private final class Connection {
        private let conn: VZVirtioSocketConnection
        private let fd: Int32
        private let server: any MCPLineHandler
        private let onClose: (Connection) -> Void
        private var readSource: DispatchSourceRead?
        private var pending = Data()
        /// The worktree branch the shim announced — binds tool calls to a task.
        private var branch: String?
        /// Replies go out off the main thread: a guest that stops reading
        /// must not freeze the app in write(2).
        private var writer: FDLineWriter!

        init(conn: VZVirtioSocketConnection, server: any MCPLineHandler,
             onClose: @escaping (Connection) -> Void) {
            self.conn = conn
            self.fd = conn.fileDescriptor
            self.server = server
            self.onClose = onClose
            self.writer = FDLineWriter(fd: fd, owner: conn, label: "taskmcp") { [weak self] in self?.cancel() }
        }

        func start() {
            let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
            readSource = src
            src.setEventHandler { [weak self] in self?.readAvailable() }
            src.setCancelHandler { [weak self] in
                guard let self else { return }
                // The fd closes once the writer is done with it.
                self.writer.close { [self] in
                    self.conn.close()
                    self.onClose(self)
                }
            }
            src.activate()
        }

        func cancel() {
            readSource?.cancel(); readSource = nil
            writer.close()   // queued replies are dropped; a blocked write wakes
        }

        private func readAvailable() {
            var buf = [UInt8](repeating: 0, count: 65536)
            let n = Darwin.read(fd, &buf, buf.count)
            if n <= 0 { cancel(); return }
            pending.append(contentsOf: buf[0..<n])
            if pending.count > 4 * 1024 * 1024 { cancel(); return }   // pathological
            while let nl = pending.firstIndex(of: 0x0A) {
                let lineData = pending[pending.startIndex..<nl]
                pending = Data(pending[(nl + 1)...])
                guard !lineData.isEmpty,
                      let line = String(data: Data(lineData), encoding: .utf8) else { continue }
                if line.hasPrefix("bromure-hello ") {
                    branch = String(line.dropFirst("bromure-hello ".count))
                        .trimmingCharacters(in: .whitespaces)
                    continue
                }
                let bound = branch
                let arrived = Date()
                if BACDebug.enabled, line.contains("\"tools/call\"") {
                    BACDebug.log("mcp", "tools/call arrived on the host")
                }
                MainActor.assumeIsolated {
                    _ = Task { [weak self] in
                        guard let self else { return }
                        if BACDebug.enabled, line.contains("\"tools/call\"") {
                            BACDebug.log("mcp", "tools/call dispatched after \(BACDebug.ms(arrived))")
                        }
                        // Held by the completion, not through the connection:
                        // a failed write cancels the connection (the bridge
                        // lets go of it) before `done(false)` runs, and what
                        // answering took (a delegation message) must still be
                        // given back.
                        let server = self.server
                        if let resp = await server.handle(line: line, branch: bound) {
                            self.writeLine(resp) { ok in
                                if !ok { server.responseNotWritten(to: line, branch: bound) }
                            }
                        }
                    }
                }
            }
        }

        /// `done(false)`: not all of it was written (the connection is gone).
        @MainActor
        private func writeLine(_ s: String, done: @escaping @MainActor (Bool) -> Void) {
            guard fd >= 0, readSource != nil else { done(false); return }
            writer.sendLine(s, done: done)
        }
    }
}

private final class TaskMCPListenerDelegate: NSObject, VZVirtioSocketListenerDelegate {
    let onConnection: (VZVirtioSocketConnection) -> Void
    init(onConnection: @escaping (VZVirtioSocketConnection) -> Void) {
        self.onConnection = onConnection
    }
    func listener(_ listener: VZVirtioSocketListener,
                  shouldAcceptNewConnection connection: VZVirtioSocketConnection,
                  from socketDevice: VZVirtioSocketDevice) -> Bool {
        DispatchQueue.main.async { self.onConnection(connection) }
        return true
    }
}
#endif
