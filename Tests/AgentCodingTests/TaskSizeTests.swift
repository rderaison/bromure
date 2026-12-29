import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

/// A task's size: the model its agent starts on, and moving it to another.
@Suite("Task sizes")
@MainActor
struct TaskSizeTests {
    @Test("each size is the user's model, else Claude's own name for one, else the agent's")
    func models() {
        var m = TaskModels()
        #expect(m.model(.claude, .small) == "haiku")
        #expect(m.model(.codex, .small) == nil)
        #expect(m.model(.kimi, .large) == nil)
        m.set(.codex, .small, " gpt-6-luna ")
        m.set(.claude, .large, "")
        #expect(m.model(.codex, .small) == "gpt-6-luna")
        #expect(m.model(.claude, .large) == nil)
        #expect(m.label(.codex, .small) == "Small (gpt-6-luna)")
        #expect(m.label(.claude, .large) == "Large")
        // A client reads the same from the host's row.
        #expect(TaskModels(m.row).model(.codex, .small) == "gpt-6-luna")
        #expect(TaskModels(m.row).model(.claude, .large) == nil)
        for bad in ["--resume", "a b", "a;b", "$(x)", "a*", "", "é", String(repeating: "a", count: 81)] {
            m.set(.claude, .small, bad)
            #expect(m.model(.claude, .small) == nil, "\(bad)")
        }
    }

    @Test("the model rides the launch and the resume; without one the lines are as before")
    func lines() throws {
        let run = ["/w", "slug", "t", "claude", "brief", "task"]
        let plain = try #require(GuestCommand.line(action: "run", args: run))
        #expect(GuestCommand.fields(plain, 9).filter { !$0.isEmpty }.count == 7)
        let f = GuestCommand.fields(try #require(GuestCommand.line(action: "run", args: run + ["", "haiku"])), 9)
        #expect(f[7] == GuestCommand.emptyPlaceholder && GuestCommand.decode(f[8]) == "haiku")
        let resume = ["/r", "wt/x", "main", "t", "claude", "go", "continue"]
        #expect(GuestCommand.fields(try #require(GuestCommand.line(action: "task-resume", args: resume)), 9)[8].isEmpty)
        let g = GuestCommand.fields(try #require(GuestCommand.line(action: "task-resume", args: resume + ["opus"])), 9)
        #expect(g[7] == "continue" && GuestCommand.decode(g[8]) == "opus")
        var t = CodingTask(title: "t", profileID: UUID())
        #expect(CodingTaskEngine.launchArgs(guestPath: "/w", slug: "s", task: t, brief: "b").count == 6)
        t.size = .small
        #expect(CodingTaskEngine.launchArgs(guestPath: "/w", slug: "s", task: t, brief: "b", model: "haiku").last == "haiku")
    }

    @Test("the guest makes it a flag for the agents that have one, and only of a plain name",
          .enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/python3")))
    func guestFlag() throws {
        let agentd = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/AgentCoding/Resources/vm-setup/bromure-agentd.py")
        let py = Process(), out = Pipe()
        py.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        py.environment = ["PYTHONDONTWRITEBYTECODE": "1"]
        py.arguments = ["-I", "-B", "-c", """
            import importlib.util, sys, base64
            s = importlib.util.spec_from_file_location('agentd', sys.argv[1])
            m = importlib.util.module_from_spec(s); s.loader.exec_module(m)
            got = []
            m._bg = lambda fn, *a: got.append((fn.__name__, a[-1]))
            b = lambda x: base64.b64encode(x.encode()).decode()
            head = " ".join([b("/w"), b("s"), b("t"), b("claude"), "-"])
            m._dispatch_command("automation-run", head + " " + b("task"))
            m._dispatch_command("automation-run", head + " " + b("task") + " - " + b("haiku"))
            r = " ".join([b("/r"), b("wt/x"), b("main"), b("t"), b("claude"), "-", "continue"])
            m._dispatch_command("task-resume", r)
            m._dispatch_command("task-resume", r + " " + b("opus"))
            flags = [m._model_flag(*a) for a in [("claude", "haiku"), ("codex", "gpt-6-luna"), ("kimi", "k"),
                                                 ("claude", ""), ("claude", "--x"), ("claude", "a b"), ("claude", "a\\n")]]
            print(got, flags)
            """, agentd.path]
        py.standardOutput = out
        try py.run()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        py.waitUntilExit()
        #expect(text.trimmingCharacters(in: .newlines)
            == "[('_automation_run', ''), ('_automation_run', 'haiku'), ('_task_resume', ''), ('_task_resume', 'opus')] "
             + "[' --model haiku', ' --model gpt-6-luna', '', '', '', '', '']")
    }

    @Test("a save leaves it alone; what the board offers next follows it")
    func offers() throws {
        var t = CodingTask(title: "t", profileID: UUID(), tool: .claude)
        let m = TaskModels()
        #expect(m.cheaper(for: t)?.model == "sonnet")
        t.size = .small
        #expect(m.cheaper(for: t) == nil)
        t.size = .medium
        #expect(m.cheaper(for: t) == .init(size: .small, model: "haiku"))
        #expect(m.stronger(for: t) == nil)
        t.check = TaskCheck(phase: .failed, runID: UUID(), checker: "codex", startedAt: Date(), sentBack: 1)
        #expect(m.stronger(for: t) == nil)
        t.check?.sentBack = TaskCheck.maxSendBacks
        #expect(m.stronger(for: t) == .init(size: .large, model: "opus"))
        t.budget = TaskBudget(dollars: 1)
        t.budget?.stoppedAt = Date()
        #expect(m.stronger(for: t) == nil)

        let store = CodingTaskStore(fileURL: testTemp.appendingPathComponent("size-\(UUID().uuidString).json"))
        t.launchedModel = "x"
        store.upsert(t)
        #expect(store.task(t.id)?.size == .medium && store.task(t.id)?.launchedModel == nil)
        t.size = nil
        store.upsert(t)
        #expect(store.task(t.id)?.size == .medium)
    }

    @Test("an agent is moved to another model only when it differs and the transcript is still")
    func moves() async throws {
        let r = TaskBudgetTests().rig(nil)
        defer { try? FileManager.default.removeItem(at: r.host.home) }
        try FileManager.default.createDirectory(at: r.host.home, withIntermediateDirectories: true)
        var asked: [String] = []
        r.host.answer = { cmd in
            asked.append(cmd)
            return cmd.contains("kill-window") ? "closed\n" : "60\n"
        }
        r.store.mutate(r.id) { $0.branch = "wt/x" }
        let task = { r.store.task(r.id)! }
        #expect(await !r.engine.closeForOtherModel(task(), branch: "wt/x"))
        #expect(asked.isEmpty)
        r.engine.setSize(r.id, .small)
        #expect(r.engine.model(for: task()) == "haiku")
        #expect(await r.engine.closeForOtherModel(task(), branch: "wt/x"))
        #expect(asked.count == 2)
        r.store.mutate(r.id) { $0.launchedModel = "haiku" }
        #expect(await !r.engine.closeForOtherModel(task(), branch: "wt/x"))
        // Oh My Pi too, which has no sizes.
        r.store.mutate(r.id) { $0.tool = .omp; $0.launchedModel = nil; $0.model = "@server:q" }
        #expect(await r.engine.closeForOtherModel(task(), branch: "wt/x"))
        r.store.mutate(r.id) { $0.tool = .claude; $0.launchedModel = "haiku" }
        // Can't be read: left alone.
        r.engine.setSize(r.id, nil)
        r.host.answer = { _ in "" }
        #expect(await !r.engine.closeForOtherModel(task(), branch: "wt/x"))
    }
}
