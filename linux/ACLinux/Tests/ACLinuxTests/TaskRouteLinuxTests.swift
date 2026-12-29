import Foundation
import Testing
@testable import ACLinux

extension DaemonGlobalSuites {
    /// Tasks on another source's model, on a server (macOS:
    /// CodingTaskHost+App's prepareTaskRoute / registerTaskRoutes): the
    /// proxy told where a task's key leads, again after a restart and when
    /// a task changes; its workspace counted off this machine for the PII
    /// swap; the /state row lists the sources; no on-device engine, so an
    /// "@device:" model is refused. The custom server here is a TEST-NET
    /// address nothing answers on: no request leaves.
    @Suite("Tasks on any model, on the Linux host", .serialized)
    @MainActor
    struct TaskRouteLinuxTests {
        static let server = "http://198.51.100.20:11434/v1"

        /// The global Models settings with only a custom server (or nothing),
        /// in memory only; put back after.
        static func withSettings<T>(server: Bool, _ body: () async throws -> T) async rethrows -> T {
            let before = ModelSettingsStore.shared.settings
            defer { ModelSettingsStore.shared.settings = before }
            var s = ModelSettings()
            if server { s.localServer = LocalServer(baseURL: Self.server) }
            ModelSettingsStore.shared.settings = s
            return try await body()
        }

        static func rig() async throws -> (Daemon, LinuxSessionHost, Profile, String) {
            let (d, _, dir) = try await DaemonRepairGateTests.daemon()
            let host = LinuxSessionHost(daemon: d, stateDir: dir + "/state")
            var p = host.store.newProfileFromTemplate(name: "routes-\(UUID().uuidString.prefix(8))")
            p = try host.store.save(p)
            return (d, host, p, dir)
        }

        static func done(_ d: Daemon, _ host: LinuxSessionHost, _ p: Profile, _ dir: String) async {
            InferenceRepairProxy.shared.setTaskRoutes(p.id, [:])
            try? FileManager.default.removeItem(at: host.store.profileDirectory(for: p))
            await d.shutdown()
            try? FileManager.default.removeItem(atPath: dir)
        }

        @Test func aTaskOnTheServerGetsItsOwnKeyAndOnlyItsModel() async throws {
            let (d, host, p, dir) = try await Self.rig()
            await Self.withSettings(server: true) {
                let route = TaskRoute("@server:qwen-route-test")!
                let task = CodingTask(title: "on the server", profileID: p.id, tool: .codex)
                let arg = await host.prepareTaskRoute(route, for: task)
                let o = arg.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
                #expect(o?["model"] as? String == "qwen-route-test")
                // The task's own key: the proxy knows the task by it.
                #expect(o?["key"] as? String == EngineKey.forRoute(profileID: p.id, route: route.id(for: task.id)))
                #expect(o?["id"] as? String == route.id)
                #expect(o?["base"] as? String == "https://\(InferenceService.localMitmHost)")
                #expect(o?["context"] as? Int == 128_000, "unknown: what a workspace's local model gets")
                let target = InferenceRepairProxy.shared.taskRoute(route.id(for: task.id), for: p.id)
                #expect(target?.model == "qwen-route-test")
                #expect(target?.engine?.base.host == "198.51.100.20")
                #expect(target?.task == task.id && target?.paid == false, "the user's own server costs nothing")
                #expect(InferenceRepairProxy.shared.taskRoute(route.id, for: p.id) == nil, "only under the task's own id")
                // One ledger for the MITM proxy, the task engine and the repair proxy.
                #expect(InferenceRepairProxy.shared.spendLedger === ModelSpendLedger.shared)
                // Its workspace's turns go off this machine: the PII swap applies.
                #expect(PIIEngineScope.offMacEngineHost(profileID: p.id) == "198.51.100.20")
            }
            await Self.done(d, host, p, dir)
        }

        @Test func noOnDeviceEngineAndNoSourceNotSetUp() async throws {
            let (d, host, p, dir) = try await Self.rig()
            let task = CodingTask(title: "x", profileID: p.id, tool: .codex)
            await Self.withSettings(server: false) {
                #expect(await host.prepareTaskRoute(TaskRoute("@device:mlx-community/x")!, for: task) == nil)
                #expect(await host.prepareTaskRoute(TaskRoute("@server:qwen")!, for: task) == nil, "no custom server set")
                #expect(await host.prepareTaskRoute(TaskRoute("@openrouter:some/model")!, for: task) == nil, "no key for it")
                #expect(InferenceRepairProxy.shared.taskEngines(for: p.id).isEmpty)
                // Never offered here.
                #expect(TaskRoute.groups(ModelSettingsStore.shared.effective(for: p)).allSatisfy { $0.place != TaskRoute.device })
            }
            #expect(TaskRoute.deviceRefusal(task: ["model": "@device:mlx-community/x"]) != nil)
            #expect(TaskRoute.deviceRefusal(task: ["lead": ["tool": "claude", "model": "@device:x"]]) != nil, "nor its planner")
            #expect(TaskRoute.deviceRefusal(task: ["model": "@server:qwen", "lead": ["tool": "claude"]]) == nil)
            #expect(TaskRoute.deviceRefusal(task: ["title": "plain"]) == nil)
            // A client's save of one: refused, said.
            let r = await d.boardRoute("POST", "/tasks", JSONValue(foundation: ["title": "x", "model": "@device:x"]) ?? .null)
            #expect(r?.status == 400)
            #expect((r?.body.foundationObject as? [String: Any])?["error"] as? String == TaskRoute.deviceRefusal)
            await Self.done(d, host, p, dir)
        }

        /// What a restart (or a task's change) tells the proxy: every
        /// workspace's routes from its tasks as they are; a task done, its
        /// route gone. The size command takes a model, never an on-device one.
        @Test func routesFollowTheTasksAndTheSizeCommandTakesAModel() async throws {
            let (d, host, p, dir) = try await Self.rig()
            let before = SessionStores.shared
            let stores = SessionStores(stateDir: dir + "/stores")
            SessionStores.shared = stores
            stores.codingTaskEngine = CodingTaskEngine(store: stores.codingTasks, delegate: host)
            await Self.withSettings(server: true) {
                var t = CodingTask(title: "on the server", profileID: p.id, tool: .codex)
                t.model = "@server:qwen-route-test"
                stores.codingTasks.upsert(t)
                let route = TaskRoute(t.model)!
                host.registerAllTaskRoutes()
                #expect(InferenceRepairProxy.shared.taskRoute(route.id(for: t.id), for: p.id)?.model == "qwen-route-test")
                stores.codingTasks.mutate(t.id) { $0.stage = .done }
                host.registerAllTaskRoutes()
                #expect(InferenceRepairProxy.shared.taskRoute(route.id(for: t.id), for: p.id) == nil, "done: let go")

                let other = CodingTask(title: "sized", profileID: p.id, tool: .claude)
                stores.codingTasks.upsert(other)
                let refused = stores.taskCommand(other.id, "size", ["model": "@device:x"])
                #expect(refused["error"] as? String == TaskRoute.deviceRefusal)
                #expect(stores.codingTasks.task(other.id)?.model == nil)
                _ = stores.taskCommand(other.id, "size", ["model": "@server:qwen-route-test"])
                #expect(stores.codingTasks.task(other.id)?.model == "@server:qwen-route-test")
                #expect(stores.codingTasks.task(other.id)?.size == nil, "a model of its own wins over a size")
            }
            SessionStores.shared = before
            await Self.done(d, host, p, dir)
        }

        /// A client's save without `lead` keeps the stored planner; an
        /// explicit null removes it (the route's JSON null reaches the
        /// store as one).
        @Test func aSaveWithoutALeadKeepsItAndNullRemovesIt() async throws {
            let (d, host, p, dir) = try await Self.rig()
            let before = SessionStores.shared
            let stores = SessionStores(stateDir: dir + "/stores")
            SessionStores.shared = stores
            var t = CodingTask(title: "planned", profileID: p.id, tool: .codex)
            t.lead = TaskLead(tool: .claude, helpers: 3)
            stores.codingTasks.upsert(t)
            func save(_ extra: [String: JSONValue]) async -> Int? {
                guard case .object(var o)? = JSONValue.encoding(t) else { return nil }
                o.removeValue(forKey: "lead")
                o["title"] = .string("planned, renamed")
                for (k, v) in extra { o[k] = v }
                return await d.boardRoute("POST", "/tasks", .object(o))?.status
            }
            #expect(await save([:]) == 200)
            #expect(stores.codingTasks.task(t.id)?.lead?.helpers == 3, "an older client's save keeps it")
            #expect(stores.codingTasks.task(t.id)?.title == "planned, renamed")
            #expect(await save(["lead": .null]) == 200)
            #expect(stores.codingTasks.task(t.id)?.lead == nil, "null: no planner")
            SessionStores.shared = before
            await Self.done(d, host, p, dir)
        }

        /// The row lists the sources its tasks can run on, and is there
        /// even with none (its absence says an older host).
        @Test func theRowListsTheSourcesEvenWhenThereAreNone() async throws {
            let (d, host, p, dir) = try await Self.rig()
            let rec = RepairMarksTests.stopped(p.id.uuidString.lowercased())
            try await d.registerForTesting(rec)
            func options() async -> [[String: Any]]? {
                guard case .object(let o) = await d.workspaceRows([rec])[0] else { return nil }
                return o["taskModelOptions"]?.foundationObject as? [[String: Any]]
            }
            await Self.withSettings(server: false) {
                let none = await options()
                #expect(none != nil && none!.isEmpty)
            }
            await Self.withSettings(server: true) {
                let one = await options()
                #expect(one?.count == 1)
                #expect(one?.first?["place"] as? String == TaskRoute.server)
                #expect(one?.first?["models"] is [String])
            }
            await Self.done(d, host, p, dir)
        }
    }
}
