import Foundation
import Testing
@testable import bromure_ac

@Suite("Coding tasks")
struct CodingTasksTests {

    @Test("Task prompt carries title, details, and the commit directive")
    func prompt() {
        let task = CodingTask(title: "Fix the leak",
                              details: "## Context\nThe pool leaks fds.",
                              profileID: UUID())
        let p = CodingTaskEngine.prompt(for: task)
        #expect(p.hasPrefix("Fix the leak\n\n## Context"))
        #expect(p.contains("COMMIT all of your work"))
        #expect(p.contains("do not merge into any other branch"))
        // The explicit hand-to-review signal — its own word, not the Stop
        // hook's `done`: a turn's end alone hands nothing in.
        #expect(p.contains("agent-status.sh handin"))
        #expect(!p.contains("agent-status.sh done"))
        #expect(p.contains("Ending your turn does NOT hand the task in"))
        // Board MCP tools are announced.
        #expect(p.contains("board_ready_for_review"))
        // Delegation breaks completion detection — the prompt forbids it.
        #expect(p.contains("do NOT spawn subagents"))
    }

    @Test("Planner prompt: visible, plans-only, files phases via the MCP")
    func plannerPrompt() {
        let task = CodingTask(title: "Create an EDR", details: "eBPF based",
                              profileID: UUID())
        let p = CodingTaskEngine.plannerPrompt(for: task)
        #expect(p.contains("PLANNING this task, not implementing"))
        #expect(p.contains("board_create_subtasks"))
        #expect(p.contains("dependsOn"))
        #expect(p.contains("board_set_plan"))
        #expect(p.contains("Do NOT write any code"))
        #expect(p.contains("do NOT spawn subagents"))
        #expect(p.contains("agent-status.sh done"))
        #expect(p.contains("Create an EDR"))
    }

    @Test("Unmet dependencies: only non-Done deps block; deleted deps don't")
    func dependencies() {
        let pid = UUID()
        var dep = CodingTask(title: "one", profileID: pid)
        var mid = CodingTask(title: "two", profileID: pid)
        mid.dependsOn = [dep.id, UUID()]   // second id doesn't exist anywhere
        #expect(mid.unmetDependencies(in: [dep, mid]) == [dep.id])
        dep.stage = .done
        #expect(mid.unmetDependencies(in: [dep, mid]).isEmpty)
    }

    @Test("Feedback prompt lists unsent comments with file and line scopes")
    func feedback() {
        let comments = [
            ReviewComment(text: "Rename this", file: "src/pool.c"),
            ReviewComment(text: "Use a different method", file: "foo.js", line: 196),
            ReviewComment(text: "Add a test"),
        ]
        let p = CodingTaskEngine.feedbackPrompt(comments: comments)
        #expect(p.contains("- In src/pool.c: Rename this"))
        #expect(p.contains("- In foo.js, line 196: Use a different method"))
        #expect(p.contains("- Add a test"))
        #expect(p.contains("commit"))
    }

    @Test("Diff parser numbers new-file lines from hunk headers")
    func diffLineNumbers() {
        let raw = """
        diff --git a/foo.js b/foo.js
        index 111..222 100644
        --- a/foo.js
        +++ b/foo.js
        @@ -194,4 +194,5 @@ function f() {
         context194
        -removed
        +added195
        +added196
         context197
        """
        let files = TaskDiffParser.parse(raw)
        #expect(files.count == 1)
        let byText = { (t: String) in files[0].lines.first { $0.text.hasSuffix(t) } }
        #expect(byText("context194")?.newLine == 194)
        #expect(byText("removed")?.newLine == nil)
        #expect(byText("added195")?.newLine == 195)
        #expect(byText("added196")?.newLine == 196)
        #expect(byText("context197")?.newLine == 197)
    }

    @Test("Validation prompt is read-only, structured, and carries the brief")
    func validationPrompt() {
        let task = CodingTask(title: "Add caching",
                              details: "Use an LRU with 100 entries.",
                              profileID: UUID())
        let p = CodingTaskEngine.validationPrompt(for: task)
        #expect(p.contains("do NOT modify any files"))
        #expect(p.contains("## Questions"))
        #expect(p.contains("## Assumptions"))
        #expect(p.contains("## Risks"))
        #expect(p.contains("Add caching"))
        #expect(p.contains("LRU with 100 entries"))
    }

    @Test("validationInFlight: requested-and-unanswered only, bounded")
    func inFlight() {
        var task = CodingTask(title: "t", profileID: UUID())
        #expect(!task.validationInFlight)
        task.validationRequestedAt = Date()
        #expect(task.validationInFlight)
        task.validatedAt = Date()
        #expect(!task.validationInFlight)
        // A planning interview can legitimately run for a while — the bound
        // is an hour (the watchdog aborts dead sessions much sooner).
        task.validationRequestedAt = Date(timeIntervalSinceNow: -600)
        task.validatedAt = nil
        #expect(task.validationInFlight)
        task.validationRequestedAt = Date(timeIntervalSinceNow: -3700)  // stale
        #expect(!task.validationInFlight)
    }

    @Test("planTranscriptCommand: Claude project-dir encoding, since-gate, rejection")
    func transcriptCommand() {
        let cmd = CodingTaskEngine.planTranscriptCommand(
            guestCwd: "/home/ubuntu/edr/", since: 1_752_800_000)
        #expect(cmd?.contains("projects/-home-ubuntu-edr\"") == true)  // no trailing slash
        #expect(cmd?.contains("-newermt @1752800000") == true)
        // Guest-side candidates: Claude's REAL rule (flatten every
        // non-alphanumeric, keyed off the PHYSICAL path — folder shares are
        // symlinks) derived in-shell from both the logical and resolved cwd.
        #expect(cmd?.contains("d='/home/ubuntu/edr'") == true)
        #expect(cmd?.contains("readlink -f \"$d\"") == true)
        #expect(cmd?.contains("tr -c 'a-zA-Z0-9' '-'") == true)
        // A byte-cap cut can split a UTF-8 sequence; orphans are dropped
        // instead of collapsing the guest exec's strict decode.
        #expect(cmd?.contains("iconv -f UTF-8 -t UTF-8 -c") == true)
        // A dotted path is still searched under BOTH legacy encodings.
        let dotted = CodingTaskEngine.planTranscriptCommand(
            guestCwd: "/home/u/my.app", since: 5)
        #expect(dotted?.contains("-home-u-my.app") == true)
        #expect(dotted?.contains("-home-u-my-app") == true)
        // Quotes and other unquotable characters refuse rather than escape.
        #expect(CodingTaskEngine.planTranscriptCommand(guestCwd: "/e'vil", since: 0) == nil)
        #expect(CodingTaskEngine.planTranscriptCommand(guestCwd: "", since: 0) == nil)
        // The pending-question dump rides along, gated by the same since —
        // and stays LOGICAL-path-keyed (the hook writes it from $(pwd)).
        #expect(cmd?.contains("pq--home-ubuntu-edr.json") == true)
        #expect(cmd?.contains("tr -d '\\n'") == true)
    }

    @Test("Pending-question hook dump parses into live question items")
    func pendingQuestionParsing() {
        let transcript = """
        {"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"Let me check the repo."}]}}
        {"session_id":"s1","cwd":"/home/ubuntu/vm","hook_event_name":"PreToolUse","tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Which scan model?","header":"Scan model","multiSelect":false,"options":[{"label":"Remote network scan","description":"no creds"},{"label":"Authenticated local","description":"deeper"}]}]}}
        """
        let items = ClaudeTranscriptParser.parse(Data(transcript.utf8))
        #expect(items.count == 2)
        guard case .question(let q) = items[1].kind else {
            Issue.record("expected a pending question item"); return
        }
        #expect(q.question == "Which scan model?")
        #expect(q.options.count == 2)
    }

    @Test("transcriptAgeCommand: slug glob, cwd-marker fallback, rejection")
    func transcriptAge() {
        let cmd = CodingTaskEngine.transcriptAgeCommand(slug: "fix-leak-0720")
        #expect(cmd?.contains("*-fix-leak-0720") == true)
        #expect(cmd?.contains("wt/fix-leak-0720") == true)   // plain-tab fallback
        #expect(cmd?.contains("find") == true)   // recursive: subagent files count
        #expect(cmd?.contains("%T@") == true)
        #expect(CodingTaskEngine.transcriptAgeCommand(slug: "bad'slug") == nil)
        #expect(CodingTaskEngine.transcriptAgeCommand(slug: "") == nil)
    }

    @Test("ensureHeadCommand: root commit only, never git init")
    func ensureHeadCmd() {
        let cmd = CodingTaskEngine.ensureHeadCommand(quotedPath: "'/home/ubuntu/x'")
        #expect(cmd.contains("--allow-empty"))
        #expect(cmd.contains("rev-parse -q --verify HEAD"))
        // Must not create repos — a monorepo subdir task would grow a
        // nested repo. Only initRepoCommand may init.
        #expect(!cmd.contains("git init"))
        #expect(!cmd.contains("mkdir"))
    }

    @Test("initRepoCommand: idempotent init with a root commit")
    func initRepoCmd() {
        let cmd = CodingTaskEngine.initRepoCommand(quotedPath: "'/home/ubuntu/new'")
        #expect(cmd.contains("mkdir -p '/home/ubuntu/new'"))
        #expect(cmd.contains("git init -q"))
        #expect(cmd.contains("--allow-empty"))   // worktrees need a HEAD
        #expect(cmd.contains("--show-toplevel")) // no nested repo when already a root
    }

    @Test("AskUserQuestion parses into question items with options")
    func questionParsing() {
        let line = """
        {"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"AskUserQuestion","input":{"questions":[{"question":"Which runtime?","header":"Runtime","multiSelect":false,"options":[{"label":"Python stdlib","description":"zero deps"},{"label":"Docker","description":""}]},{"question":"Which checks?","header":"Checks","multiSelect":true,"options":[{"label":"CVE match","description":"feed"}]}]}}]}}
        """
        let items = ClaudeTranscriptParser.parse(Data(line.utf8))
        #expect(items.count == 2)
        guard case .question(let q1) = items[0].kind,
              case .question(let q2) = items[1].kind else {
            Issue.record("expected question items"); return
        }
        #expect(q1.question == "Which runtime?")
        #expect(q1.header == "Runtime")
        #expect(!q1.multiSelect)
        #expect(q1.options.map(\.label) == ["Python stdlib", "Docker"])
        #expect(q2.multiSelect)
        // Malformed input degrades to a generic tool row, not a crash.
        let bad = """
        {"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t2","name":"AskUserQuestion","input":{"nope":1}}]}}
        """
        let fallback = ClaudeTranscriptParser.parse(Data(bad.utf8))
        #expect(fallback.count == 1)
        if case .question = fallback[0].kind { Issue.record("should be generic tool row") }
    }

    @Test("answerKeysCommand: guarded, gated digits, named keys, beats between")
    func answerKeys() {
        let probe = "tmux capture-pane -p -t \"$_bt\" 2>/dev/null "
            // Both Claude footers: single-select "Enter to select",
            // multi-select "… Enter to confirm".
            + "| grep -qiE '\(PaneTypeGuard.pickerFooter)|enter to submit'"
        let cmd = CodingTaskEngine.answerKeysCommand(
            tabIndex: 3, keys: ["1", "Right", "Enter"])
        // The window is resolved to its id once and every key re-checks it
        // (an agent in front). Digits fire only while the picker is on
        // screen (instant-commit can close it a key early — a late digit is
        // stray text in the chat); named keys aren't gated on the picker.
        // An answer none of whose digits went in fails, and a first digit
        // with no picker on screen ends it before any other key.
        #expect(cmd == PaneTypeGuard.prelude(.index(3)) + "_dg=; "
            + "{ _bg || exit 1; if \(probe); then tmux send-keys -t \"$_bt\" -l 1 || exit 1; _dg=1; _dk='1'; "
            + "elif [ -z \"$_dg\" ]; then exit 1; fi; }; sleep 1; "
            + "{ _bg || exit 1; tmux send-keys -t \"$_bt\" Right || exit 1; }; sleep 1; "
            + "{ _bg || exit 1; tmux send-keys -t \"$_bt\" Enter || exit 1; }; [ -n \"$_dg\" ]")
        // Anything not a digit or known key name is dropped, not injected.
        #expect(CodingTaskEngine.answerKeysCommand(tabIndex: 0, keys: ["; rm -rf /"]).isEmpty)
    }

    @Test("A brief whose planning filed phases leaves the Backlog column")
    @MainActor
    func backlogHidesPlannedBriefs() {
        let store = CodingTaskStore(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("kb-\(UUID().uuidString).json"))
        var brief = CodingTask(title: "Build an EDR", profileID: UUID())
        store.upsert(brief)
        #expect(store.backlogTasks().count == 1)
        // Planning filed phases: validated + children present → hidden.
        brief.validationRequestedAt = Date(timeIntervalSinceNow: -60)
        brief.validatedAt = Date()
        store.upsert(brief)
        var phase = CodingTask(title: "Phase 1", profileID: brief.profileID)
        phase.stage = .planning
        phase.parentTaskID = brief.id
        store.upsert(phase)
        #expect(store.backlogTasks().isEmpty)
        // All phases deleted → the brief resurfaces.
        store.remove(phase.id)
        #expect(store.backlogTasks().count == 1)
    }

    @Test("Subtask dependsOn numbers span board_create_subtasks calls")
    @MainActor
    func crossCallSubtaskDependencies() async throws {
        let store = CodingTaskStore(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("kb-\(UUID().uuidString).json"))
        let pid = UUID()
        var parent = CodingTask(title: "Big plan", profileID: pid)
        parent.branchSlug = "big-plan"
        parent.stage = .inProgress
        store.upsert(parent)
        let server = TaskBoardMCPServer(profileID: pid,
                                        store: { store }, engine: { nil })
        func file(_ subtasks: [[String: Any]]) async {
            let req: [String: Any] = [
                "jsonrpc": "2.0", "id": 1, "method": "tools/call",
                "params": ["name": "board_create_subtasks",
                           "arguments": ["subtasks": subtasks]],
            ]
            let line = String(data: try! JSONSerialization.data(withJSONObject: req),
                              encoding: .utf8)!
            _ = await server.handle(line: line, branch: "wt/big-plan")
        }
        // Call 1 files phases 1+2 (2 depends on 1); call 2 files phase 3
        // depending on phase 2 — a plan-wide number, out of range for call
        // 2's own array. It used to be dropped, so phase 3 started early.
        await file([["title": "Phase 1"],
                    ["title": "Phase 2", "dependsOn": [1]]])
        await file([["title": "Phase 3", "dependsOn": [2]]])
        let phases = store.tasks.filter { $0.parentTaskID == parent.id }
            .sorted { $0.createdAt < $1.createdAt }
        try #require(phases.count == 3)
        #expect(phases[0].dependsOn == nil)
        #expect(phases[1].dependsOn == [phases[0].id])
        #expect(phases[2].dependsOn == [phases[1].id])
        // Phase 3 must therefore be blocked while phase 2 isn't Done.
        #expect(!phases[2].unmetDependencies(in: store.tasks).isEmpty)
    }

    @Test("board_set_dependencies corrects an under-declared graph")
    @MainActor
    func setDependenciesAfterFiling() async throws {
        let store = CodingTaskStore(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("kb-\(UUID().uuidString).json"))
        let pid = UUID()
        var parent = CodingTask(title: "Plan", profileID: pid)
        parent.branchSlug = "plan"
        parent.stage = .inProgress
        store.upsert(parent)
        let server = TaskBoardMCPServer(profileID: pid,
                                        store: { store }, engine: { nil })
        func call(_ name: String, _ arguments: [String: Any]) async -> String {
            let req: [String: Any] = [
                "jsonrpc": "2.0", "id": 1, "method": "tools/call",
                "params": ["name": name, "arguments": arguments],
            ]
            let line = String(data: try! JSONSerialization.data(withJSONObject: req),
                              encoding: .utf8)!
            return await server.handle(line: line, branch: "wt/plan") ?? ""
        }
        // The planner's real-world failure: dependencies in prose only.
        let filed = await call("board_create_subtasks", ["subtasks": [
            ["title": "Phase 1"], ["title": "Phase 2"], ["title": "Phase 3"],
        ]])
        // The response must expose the (missing) graph so the model notices.
        #expect(filed.contains("can start immediately"))
        #expect(filed.contains("board_set_dependencies"))
        _ = await call("board_set_dependencies", ["dependencies": [
            ["phase": 2, "dependsOn": [1]],
            ["phase": 3, "dependsOn": [2]],
        ]])
        let phases = store.tasks.filter { $0.parentTaskID == parent.id }
            .sorted { $0.createdAt < $1.createdAt }
        try #require(phases.count == 3)
        #expect(phases[0].dependsOn == nil)
        #expect(phases[1].dependsOn == [phases[0].id])
        #expect(phases[2].dependsOn == [phases[1].id])
    }

    @Test("planBrief extracts the user's brief from the planner meta-prompt")
    func planBriefExtraction() {
        let task = CodingTask(title: "VM scanner",
                              details: "Write a **Nessus-like** vuln scanner.",
                              profileID: UUID())
        let prompt = CodingTaskEngine.plannerPrompt(for: task)
        let brief = CodingTaskEngine.planBrief(fromPrompt: prompt)
        #expect(brief == "VM scanner\n\nWrite a **Nessus-like** vuln scanner.")
        // Ordinary user messages pass through untouched.
        #expect(CodingTaskEngine.planBrief(fromPrompt: "use Go please") == nil)
    }

    @Test("Resume prompt orients in the worktree, then carries the full brief")
    func resumePrompt() {
        let task = CodingTask(title: "Fix the leak", details: "pool leaks fds",
                              profileID: UUID())
        let p = CodingTaskEngine.resumePrompt(for: task)
        #expect(p.hasPrefix("This session was RESTARTED"))
        #expect(p.contains("git status"))
        #expect(p.contains("Fix the leak"))
        #expect(p.contains("agent-status.sh handin"))   // full directives ride along
    }

    @Test("Tasks decode without optional fields (forward compat)")
    func decodeCompat() throws {
        let json = """
        {"id":"\(UUID().uuidString)","title":"t","details":"","profileID":
         "\(UUID().uuidString)","repoPath":"~","tool":"claude","stage":"backlog",
         "comments":[],"createdAt":"2026-07-01T09:00:00Z","merged":false}
        """
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        let task = try d.decode(CodingTask.self, from: Data(json.utf8))
        #expect(task.stage == .backlog)
        #expect(task.branch == nil)
    }
}

@Suite("Task diff parser")
struct TaskDiffParserTests {

    @Test("Unified diff splits into files with counted +/- lines")
    func basics() {
        let raw = """
        diff --git a/src/a.c b/src/a.c
        index 111..222 100644
        --- a/src/a.c
        +++ b/src/a.c
        @@ -1,3 +1,4 @@
         context
        -old line
        +new line
        +added line
        diff --git a/README.md b/README.md
        new file mode 100644
        --- /dev/null
        +++ b/README.md
        @@ -0,0 +1 @@
        +hello
        """
        let files = TaskDiffParser.parse(raw)
        #expect(files.count == 2)
        guard files.count == 2 else { return }
        #expect(files[0].path == "src/a.c")
        #expect(files[0].added == 2)
        #expect(files[0].removed == 1)
        #expect(files[0].lines.first?.kind == .hunk)
        #expect(files[1].path == "README.md")
        #expect(files[1].added == 1)
    }

    @Test("Header noise (index/mode/rename/binary) never becomes diff lines")
    func noise() {
        let raw = """
        diff --git a/x b/x
        old mode 100644
        new mode 100755
        Binary files a/x and b/x differ
        """
        let files = TaskDiffParser.parse(raw)
        #expect(files.count == 1)
        #expect(files.first?.lines.isEmpty == true)
    }

    @Test("Review data splits marker-delimited guest output")
    func reviewData() {
        let raw = """
        ===LOG===
        abc1234 add feature
        ===STATUS===
        ?? notes.txt
         M src/a.c
        ===DIFF===
        diff --git a/src/a.c b/src/a.c
        @@ -1 +1 @@
        -a
        +b
        """
        let data = TaskReviewData.parse(raw)
        #expect(data.logLines == ["abc1234 add feature"])
        #expect(data.statusLines.count == 2)
        #expect(data.files.count == 1)
        #expect(data.files.first?.added == 1)
    }
}
