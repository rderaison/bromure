import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

/// A task on a model from another source than its agent's own.
@Suite("Task routes", .serialized)
@MainActor
struct TaskRouteTests {
    private func settings() -> ModelSettings {
        var s = ModelSettings()
        s.localServer = .init(baseURL: "http://10.0.0.5:8000/v1", apiKey: "sk-ext")
        return s
    }

    @Test("a route is a place and a name, and nothing a shell would read twice")
    func text() {
        #expect(TaskRoute("@server:qwen3:32b") == TaskRoute(place: "server", model: "qwen3:32b"))
        #expect(TaskRoute("@openrouter:z-ai/glm-5")?.text == "@openrouter:z-ai/glm-5")
        for bad in ["haiku", "@server:", "@:x", "@server", "@server:a b", "@server:--x", "@server:$(x)", "@server:a'b",
                    "@Ser ver:x", "@server:x\n", "@server:é"] {
            #expect(TaskRoute(bad) == nil, "\(bad)")
        }
        #expect(TaskRoute.name("@server:qwen3:32b") == "qwen3:32b" && TaskRoute.name("opus") == "opus")
        // A host from before routes takes one for no model at all.
        #expect(!TaskModels.isModel("@server:x"))
    }

    @Test("a task's own pick wins over its size, and a size can mean one too")
    func chosen() {
        var m = TaskModels()
        m.set(.claude, .small, "@server:qwen3")
        #expect(m.label(.claude, .small) == "Small (qwen3)")
        var t = CodingTask(title: "t", profileID: UUID(), tool: .claude)
        #expect(t.chosenModel(m) == nil && !t.runsFree(m))
        t.size = .small
        #expect(t.chosenModel(m) == "@server:qwen3" && t.runsFree(m))
        t.model = "@openrouter:z-ai/glm-5"
        #expect(t.chosenModel(m) == "@openrouter:z-ai/glm-5" && !t.runsFree(m))
        t.tool = .kimi
        #expect(t.chosenModel(m) == nil)
    }

    @Test("a route's key names its workspace and route, and can't be made up")
    func keys() throws {
        let a = UUID(), id = try #require(TaskRoute("@server:x")).id
        let key = EngineKey.forRoute(profileID: a, route: id)
        #expect(EngineKey.identity(forKey: key)?.profileID == a && EngineKey.identity(forKey: key)?.route == id)
        #expect(EngineKey.identity(forKey: EngineKey.perVM(profileID: a))?.route == nil)
        #expect(EngineKey.profileID(forKey: EngineKey.perVM(profileID: a)) == a)
        let other = try #require(TaskRoute("@server:y")).id
        #expect(EngineKey.profileID(forKey: key.replacingOccurrences(of: id, with: other)) == nil)
        let tag = try #require(EngineKey.perVM(profileID: a).split(separator: "-").last)
        #expect(EngineKey.profileID(forKey: key.split(separator: "-").dropLast().joined(separator: "-") + "-" + tag) == nil)
    }

    @Test("a route leads only where the settings have a usable source")
    func targets() {
        let s = settings(), id = UUID()
        #expect(TaskRoute("@server:q")?.target(s, profileID: id)?.engine?.base.absoluteString == "http://10.0.0.5:8000")
        #expect(TaskRoute("@server:q")?.target(ModelSettings(), profileID: id) == nil)
        #expect(TaskRoute("@openrouter:q")?.target(s, profileID: id) == nil)
        #expect(TaskRoute("@nowhere:q")?.target(s, profileID: id) == nil)
        #expect(TaskRoute("@device:not/installed")?.target(s, profileID: id) == nil)
        // Each task has a key of its own; only what's paid is counted.
        let one = UUID(), r = TaskRoute("@server:q")
        #expect(r?.id(for: one) != r?.id(for: UUID()) && r?.id(for: one) == r?.id(for: one))
        #expect(r?.target(s, profileID: id, task: one)?.spendKey == nil)
        #expect(TaskRouteTarget(engine: nil, model: "m", task: one, paid: true).spendKey == CodingTask.spendKey(one))
        let groups = TaskRoute.groups(s)
        #expect(groups.contains { $0.place == "server" } && !groups.contains { $0.place == "openrouter" })
        for g in groups { #expect(TaskModelGroup(row: g.row) == g) }
    }

    @Test("the proxy sends a route's key to its own model only, and refuses one that's gone")
    func proxy() throws {
        let pid = UUID(), route = try #require(TaskRoute("@server:gone")).id
        InferenceRepairProxy.shared.setExternalEngine(pid, .init(base: URL(string: "http://127.0.0.1:1")!, apiKey: nil))
        defer {
            InferenceRepairProxy.shared.setExternalEngine(pid, nil)
            InferenceRepairProxy.shared.setTaskRoutes(pid, [:])
        }
        func ask(_ path: String, _ method: String = "POST") throws -> String {
            let req = InferenceRepairProxy.Request(
                method: method, path: path,
                headers: [("Authorization", "Bearer \(EngineKey.forRoute(profileID: pid, route: route))")],
                body: try JSONSerialization.data(withJSONObject: ["model": "claude-opus-5-6", "max_tokens": 5,
                                                                  "messages": [["role": "user", "content": "hi"]]]))
            return String(decoding: InferenceRepairProxy.respond(to: req, enginePort: 0) ?? Data(), as: UTF8.self)
        }
        let gone = try ask("/v1/messages")
        #expect(gone.contains("503") && gone.contains("isn't set up any more"))
        InferenceRepairProxy.shared.addTaskRoute(pid, route, .init(engine: .init(base: URL(string: "http://127.0.0.1:1")!, apiKey: nil), model: "gone"))
        let models = try ask("/v1/models", "GET")
        #expect(models.contains("\"gone\"") && !models.contains("opus"))
        // Another workspace's key has no such route.
        #expect(InferenceRepairProxy.shared.taskRoute(route, for: UUID()) == nil)
    }

    @Test("a paid model of another source counts on the task's budget, and is held to it")
    func paid() throws {
        let r = TaskBudgetTests().rig(), proxy = InferenceRepairProxy.shared, before = proxy.spendLedger
        let route = try #require(TaskRoute("@openrouter:z-ai/glm-5")), id = route.id(for: r.id)
        proxy.spendLedger = r.engine.spendLedger
        defer {
            proxy.spendLedger = before; proxy.setTaskRoutes(r.ws, [:])
            try? FileManager.default.removeItem(at: r.host.home)
        }
        r.store.mutate(r.id) { $0.model = route.text; $0.launchedModel = route.text }
        #expect(r.store.task(r.id)?.budget?.conversations.contains(CodingTask.spendKey(r.id)) == true)
        func ask() throws -> String {
            let req = InferenceRepairProxy.Request(
                method: "POST", path: "/v1/chat/completions",
                headers: [("Authorization", "Bearer \(EngineKey.forRoute(profileID: r.ws, route: id))")],
                body: try JSONSerialization.data(withJSONObject: ["model": "x", "messages": [["role": "user", "content": "hi"]]]))
            return String(decoding: InferenceRepairProxy.respond(to: req, enginePort: 0) ?? Data(), as: UTF8.self)
        }
        let nowhere = ExternalEngine.Config(base: URL(string: "http://127.0.0.1:1")!, apiKey: nil)
        proxy.setTaskRoutes(r.ws, [id: .init(engine: nowhere, model: route.model, task: r.id, paid: true)])
        #expect(try !ask().contains("402"))
        // The seller's own figure, for a model without a known price.
        var m = ModelUsageMeter()
        m.read(["model": route.model, "usage": ["prompt_tokens": 900, "completion_tokens": 100, "cost": 1.25]])
        r.engine.spendLedger.record(m, profileID: r.ws, conversation: CodingTask.spendKey(r.id))
        r.engine.syncBudgets()
        #expect(r.store.task(r.id)?.budget?.isStopped == true && r.store.task(r.id)?.budget?.spend.dollars == 1.25)
        #expect(try ask().contains("402") && ask().contains("bromure_budget_used_up"))
        // The same task's key to a model that costs nothing isn't held.
        proxy.setTaskRoutes(r.ws, [id: .init(engine: nowhere, model: "free", task: r.id, paid: false)])
        #expect(try !ask().contains("402"))
    }

    @Test("a client from before planners doesn't take one away")
    func leadKept() throws {
        let r = TaskBudgetTests().rig(nil)
        defer { try? FileManager.default.removeItem(at: r.host.home) }
        r.store.mutate(r.id) { $0.stage = .backlog; $0.lead = TaskLead(tool: .claude, helpers: 3) }
        func save(_ change: (inout [String: Any]) -> Void) throws {
            let t = try #require(r.store.task(r.id))
            var doc = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(t)) as? [String: Any])
            change(&doc)
            _ = r.store.upsert(doc: doc) { d in
                (try? JSONSerialization.data(withJSONObject: d)).flatMap { try? JSONDecoder().decode(CodingTask.self, from: $0) }
            }
        }
        try save { $0["lead"] = nil }
        #expect(r.store.task(r.id)?.lead?.helpers == 3)
        // While its phases are carried out it stands, whoever saves.
        r.store.mutate(r.id) { $0.runsPlan = true }
        try save { $0["lead"] = NSNull() }
        #expect(r.store.task(r.id)?.lead?.helpers == 3)
        r.store.mutate(r.id) { $0.runsPlan = nil }
        try save { $0["lead"] = NSNull() }
        #expect(r.store.task(r.id)?.lead == nil)
    }

    @Test("values are swapped for a workspace whose task goes off this machine")
    func scope() {
        let pid = UUID()
        defer { InferenceRepairProxy.shared.setTaskRoutes(pid, [:]) }
        #expect(PIIEngineScope.offMacEngineHost(profileID: pid) == nil)
        InferenceRepairProxy.shared.setTaskRoutes(pid, ["a": .init(engine: nil, model: "m"),
            "b": .init(engine: .init(base: URL(string: "http://127.0.0.1:9")!, apiKey: nil), model: "m")])
        #expect(PIIEngineScope.offMacEngineHost(profileID: pid) == nil)
        InferenceRepairProxy.shared.setTaskRoutes(pid, ["c": .init(engine: .init(base: URL(string: "https://openrouter.ai/api")!, apiKey: "k"), model: "m")])
        #expect(PIIEngineScope.offMacEngineHost(profileID: pid) == "openrouter.ai")
    }

    @Test("a save leaves it alone; one that costs nothing frees a task out of budget")
    func budget() throws {
        let tests = TaskBudgetTests(), r = tests.rig()
        defer { try? FileManager.default.removeItem(at: r.host.home) }
        tests.spend(r, 60_000)
        #expect(r.store.task(r.id)?.budget?.isStopped == true)
        r.engine.setSize(r.id, nil, model: "@server:qwen3")
        // Its agent is still on the paid one: held until it's started anew.
        #expect(r.store.task(r.id)?.budget?.isStopped == true && r.store.task(r.id)?.budget?.free == nil)
        r.store.mutate(r.id) { $0.launchedModel = "@server:qwen3" }
        let t = try #require(r.store.task(r.id))
        #expect(t.model == "@server:qwen3" && t.budget?.isStopped == false && t.budget?.free == true)
        // A request on the old, paid model is refused all the same.
        #expect(r.engine.spendLedger.refusal(r.ws, "aaaa-1111") != nil)
        var edited = t
        edited.model = nil
        r.store.upsert(edited)
        #expect(r.store.task(r.id)?.model == "@server:qwen3")
        // Back on a paid one, the budget holds again.
        r.engine.setSize(r.id, .small, model: "nonsense")
        #expect(r.store.task(r.id)?.model == nil && r.store.task(r.id)?.size == .small)
        #expect(r.store.task(r.id)?.budget?.isStopped == true)
    }

    @Test("an agent isn't started on a model that can't be had")
    func refusals() async throws {
        let r = TaskBudgetTests().rig(nil)
        defer { try? FileManager.default.removeItem(at: r.host.home) }
        let t = try #require(r.store.task(r.id))
        #expect(await r.engine.launchModel("haiku", for: t) == ("haiku", nil))
        #expect(await r.engine.launchModel(nil, for: t) == (nil, nil))
        r.host.answer = { _ in "no\n" }
        #expect(await r.engine.launchModel("@server:q", for: t).refusal?.contains("Restart the workspace") == true)
        r.host.answer = { _ in "yes\n" }
        #expect(await r.engine.launchModel("@server:q", for: t).refusal?.contains("“q”") == true)
    }

    @Test("the guest starts Claude and Codex on it, and nothing else", .enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/python3")))
    func guest() throws {
        let agentd = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/AgentCoding/Resources/vm-setup/bromure-agentd.py")
        let home = testTemp.appendingPathComponent("route-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let argument = try #require(TaskRoute("@server:qwen3:32b")).launchArgument(profileID: UUID(), task: UUID(), context: 32768)
        let py = Process(), out = Pipe()
        py.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        py.environment = ["PYTHONDONTWRITEBYTECODE": "1", "HOME": home.path]
        py.arguments = ["-I", "-B", "-c", """
            import importlib.util, sys, json, os, shlex
            s = importlib.util.spec_from_file_location('agentd', sys.argv[1])
            m = importlib.util.module_from_spec(s); s.loader.exec_module(m)
            m.HOME, arg = sys.argv[2], sys.argv[3]
            r = json.loads(arg)
            flags, env = m._task_model("claude", arg, "wt/x")
            path = m._task_model_file("wt/x")
            assert flags == " --settings=" + path + " --model qwen3:32b" and env == {}, flags
            e = json.load(open(path))["env"]
            assert e["ANTHROPIC_AUTH_TOKEN"] == r["key"] and e["ANTHROPIC_BASE_URL"] == "https://bromure.llm"
            assert e["ANTHROPIC_API_KEY"] == "" and e["ANTHROPIC_DEFAULT_HAIKU_MODEL"] == "qwen3:32b"
            assert e["CLAUDE_CODE_MAX_CONTEXT_TOKENS"] == "32768"
            assert os.stat(path).st_mode & 0o777 == 0o600
            assert m._task_model("claude", "opus", "wt/x") == (" --model opus", {}) and not os.path.exists(path)
            flags, env = m._task_model("codex", arg, "wt/x")
            assert env == {"BROMURE_TASK_KEY": r["key"]} and r["key"] not in flags
            assert "model_context_window=32768" in flags and flags.endswith(" --model qwen3:32b")
            assert m._task_model("kimi", arg, "wt/x") is None
            y = os.path.join(m.HOME, ".omp", "agent", "models.yml"); os.makedirs(os.path.dirname(y))
            open(y, "w").write("providers:\\n  mine:\\n    api: x\\nother: 1\\n")
            flags, env = m._task_model("omp", arg, "wt/x")
            again = m._task_model("omp", arg, "wt/x")
            text = open(y).read()
            name = flags.split()[1].split("/")[0]
            assert again[0] == flags and text.count("  " + name + ":") == 1, text
            assert "  mine:" in text and text.endswith("other: 1\\n") and r["key"] not in text and "contextWindow: 32768" in text
            assert env == {"BROMURE_TASK_KEY": r["key"]} and flags.count(name + "/qwen3:32b") == 4
            for bad in ["{", "{}", json.dumps(dict(r, model="a b")), json.dumps(dict(r, key="x;y")),
                        json.dumps(dict(r, base="http://x")), json.dumps(dict(r, model="$(x)")), json.dumps(dict(r, model=3)),
                        json.dumps(dict(r, id="x")), json.dumps({k: v for k, v in r.items() if k != "id"})]:
                assert m._task_model("claude", bad, "wt/x") is None, bad
            d = os.path.join(m.HOME, ".codex", "sessions", "2026"); os.makedirs(d)
            def roll(n, sid, cwd, **k):
                p = os.path.join(d, "rollout-%d.jsonl" % n)
                open(p, "w").write(json.dumps({"payload": dict(id=sid, cwd=cwd, **k)}) + "\\n"); os.utime(p, (n, n))
            a, b = "0" * 8 + "-0000-0000-0000-" + "0" * 12, "1" * 8 + "-0000-0000-0000-" + "0" * 12
            roll(1, a, "/w"); roll(2, b, "/other"); roll(3, b, "/w", source={"subagent": 1})
            assert m._codex_session("/w") == a and m._codex_session("/none") == ""
            print("ok")
            """, agentd.path, home.path, argument]
        py.standardOutput = out
        try py.run()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        py.waitUntilExit()
        #expect(text == "ok\n")
    }

    @Test("a led task plans first; its phases then run by themselves, so many at a time, on the task's own agent")
    func led() async throws {
        let r = TaskBudgetTests().rig(nil)
        defer { try? FileManager.default.removeItem(at: r.host.home) }
        var parent = CodingTask(title: "big", profileID: r.ws, tool: .omp)
        parent.model = "@server:qwen3"
        parent.lead = TaskLead(tool: .claude, size: .large, helpers: 2)
        parent.budget = TaskBudget(dollars: 3)
        r.store.upsert(parent)
        #expect(parent.planTool == .claude && parent.lead?.label(TaskModels()) == "Claude Code (opus)")
        // While it's planned, its lead spends: not free.
        #expect(!parent.runsFree(TaskModels()))
        #expect(CodingTaskEngine.plannerPrompt(for: parent).contains("up to 2 at a time"))
        #expect(CodingTaskEngine.planBrief(fromPrompt: CodingTaskEngine.plannerPrompt(for: parent)) == "big")
        var ids: [UUID] = []
        for i in 0..<3 {
            var p = CodingTask(title: "p\(i)", profileID: r.ws, tool: .omp, stage: .planning, parentTaskID: parent.id)
            p.model = parent.model
            r.store.upsert(p); ids.append(p.id)
        }
        // Planned by hand: the phases wait for the user.
        r.engine.runPhases(of: parent.id)
        #expect(ids.allSatisfy { r.store.task($0)?.queuedAt == nil })
        r.engine.start(parent.id)
        #expect(r.store.task(parent.id)?.runsPlan == true && r.store.task(parent.id)?.stage == .backlog)
        #expect(ids.filter { r.store.task($0)?.isStarting == true }.count == 2)
        #expect(ids.filter { r.store.task($0)?.queuedAt != nil }.count == 1)
        #expect(ids.allSatisfy { r.store.task($0)?.budget?.dollars == 1 })
        // A save from an editor opened before doesn't call it off.
        r.store.upsert(parent)
        #expect(r.store.task(parent.id)?.runsPlan == true)
        // One goes to review: the third starts.
        let first = try #require(ids.first { r.store.task($0)?.isStarting == true })
        r.store.mutate(first) { $0.startingAt = nil; $0.stage = .inProgress }
        r.store.mutate(first) { $0.stage = .testing }
        for _ in 0..<200 where ids.contains(where: { r.store.task($0)?.queuedAt != nil }) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(ids.allSatisfy { r.store.task($0)?.queuedAt == nil })
        // So does one that's removed, stopped or couldn't start.
        var freed = 0
        r.store.onHelperFree = { freed += 1 }
        let rest = ids.filter { $0 != first }
        for id in rest { r.store.mutate(id) { $0.startingAt = nil; $0.stage = .inProgress } }
        #expect(freed == 0)
        r.store.mutate(rest[0]) { $0.stage = .backlog; $0.startingAt = nil }
        r.store.remove(rest[1])
        r.store.mutate(first) { $0.startingAt = nil }
        #expect(freed == 2)
        // A card moved by saving it does too.
        r.store.mutate(rest[0]) { $0.stage = .inProgress }
        var moved = try #require(r.store.task(rest[0]))
        moved.stage = .testing
        r.store.upsert(moved)
        #expect(freed == 3)
        #expect(CodingTaskEngine.helpersNote(CodingTask(title: "x", profileID: r.ws)).isEmpty)
    }
}
