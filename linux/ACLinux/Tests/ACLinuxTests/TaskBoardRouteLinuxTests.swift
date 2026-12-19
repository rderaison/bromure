import Foundation
import Testing
@testable import ACLinux

extension DaemonGlobalSuites {
    /// The board's attachments, hand-ins and take-backs as a client and a
    /// guest reach them on a Linux server (macOS: TaskAttachmentsTests' API
    /// tests over ACAutomationServer, onAgentStatus, onTaskCommand's recall;
    /// the store and the engines are the shared suites').
    @Suite("Task board routes: attachments, hand-ins, take-backs", .serialized)
    @MainActor
    struct TaskBoardRouteLinuxTests {
        struct Rig {
            let daemon: Daemon
            let stores: SessionStores
            let dir: String, daemonDir: String
            let prior: SessionStores?

            @MainActor init() async throws {
                dir = try shortTempDir()
                let d = try await DaemonRepairGateTests.daemon()
                daemon = d.0
                daemonDir = d.2
                prior = SessionStores.shared
                stores = SessionStores(stateDir: dir + "/stores")
                SessionStores.shared = stores
                stores.codingTaskEngine = CodingTaskEngine(store: stores.codingTasks, delegate: nil)
            }
            @MainActor func done() async {
                await daemon.shutdown()
                SessionStores.shared = prior
                try? FileManager.default.removeItem(atPath: dir)
                try? FileManager.default.removeItem(atPath: daemonDir)
            }
            func call(_ method: String, _ path: String, _ body: [String: Any] = [:]) async throws -> ControlResponse {
                let json = try #require(JSONValue(foundation: body))
                return try #require(await daemon.boardRoute(method, path, json))
            }
        }

        @Test func aFileIsAddedInPiecesListedAndTakenOffOnlyByItsOwnRoutes() async throws {
            let rig = try await Rig()
            let t = CodingTask(title: "Implement the spec", profileID: UUID())
            rig.stores.codingTasks.upsert(t)
            let base = "/tasks/\(t.id.uuidString)/attachments"
            let store = rig.stores.codingTasks

            // In two pieces: on the task only once it's whole.
            let first = try await rig.call("POST", base, ["name": "../spec.md", "isImage": false, "size": 4,
                                                          "data": Data("sp".utf8).base64EncodedString()])
            #expect(first.status == 200, "\(first.body)")
            #expect(store.task(t.id)?.attachments == nil)
            let upload = try #require(store.pendingUploads.keys.first)
            let last = try await rig.call("POST", base, ["append": upload.uuidString,
                                                         "data": Data("ec".utf8).base64EncodedString()])
            #expect(last.status == 200, "\(last.body)")
            let a = try #require(store.task(t.id)?.attachments?.first)
            #expect(a.name == "spec.md" && a.size == 4)
            #expect(try Data(contentsOf: store.attachmentURL(taskID: t.id, attachmentID: a.id)) == Data("spec".utf8))

            // A read, or a verb that isn't one, runs nothing.
            let item = base + "/" + a.id.uuidString
            #expect(try await rig.call("GET", item).status == 405)
            #expect(try await rig.call("GET", "/tasks/\(t.id.uuidString)/start").status == 405)
            #expect(try await rig.call("DELETE", base).status == 405)
            #expect(try await rig.call("POST", item).status == 400)
            #expect(store.task(t.id)?.stage == .backlog && store.task(t.id)?.attachments?.count == 1)

            // Both ways of taking it off leave the task.
            #expect(try await rig.call("DELETE", item).status == 200)
            #expect(store.task(t.id) != nil && store.task(t.id)?.attachments == nil)
            let b = try store.addAttachment(to: t.id, name: "b", data: Data("b".utf8), isImage: false)
            #expect(try await rig.call("POST", base + "/" + b.id.uuidString + "/remove").status == 200)
            #expect(store.task(t.id)?.attachments == nil)
            await rig.done()
        }

        /// A turn's end leaves the task In Progress; the hand-in, in a file of
        /// its own beside the tab's next report, moves it to Review.
        @Test func onlyAHandInMovesATaskToReview() async throws {
            let rig = try await Rig()
            let host = LinuxSessionHost(daemon: rig.daemon, stateDir: rig.dir)
            let pid = UUID()
            var t = CodingTask(title: "Fix x", profileID: pid)
            t.stage = .inProgress
            t.branchSlug = "fix-x"
            t.startedAt = Date()
            t.explicitHandIn = true
            rig.stores.codingTasks.upsert(t)
            LinuxSessionHost.running.withLockedValue { _ = $0.insert(pid) }
            defer { LinuxSessionHost.running.withLockedValue { _ = $0.remove(pid) } }
            let outbox = rig.dir + "/vms/" + pid.uuidString.lowercased() + "/outbox"

            try ShipWatchLinuxTests.report(outbox, window: 3, "done\n\nworktree wt/fix-x")
            host.readAgentStatus()
            #expect(rig.stores.codingTasks.task(t.id)?.stage == .inProgress)
            #expect(rig.stores.codingTasks.task(t.id)?.turnEndedAt != nil)

            let own = outbox + "/agent-status-3-handin-1797634218044-412.txt"
            try "done\n\nworktree wt/fix-x\nhandin".write(toFile: own, atomically: true, encoding: .utf8)
            try ShipWatchLinuxTests.report(outbox, window: 3, "working\nconv-1")
            host.readAgentStatus()
            for _ in 0..<100 where rig.stores.codingTasks.task(t.id)?.stage != .testing {
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            #expect(rig.stores.codingTasks.task(t.id)?.stage == .testing)
            #expect(!FileManager.default.fileExists(atPath: own), "a report is read once")
            await rig.done()
        }
    }
}
