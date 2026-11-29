import Foundation
import Testing
@testable import ACLinux

extension DaemonGlobalSuites {
    /// A turn that ends moments after its tab opened, before the roster names
    /// the tab's branch (main's ACAppDelegate.finishAgentTurn, E2E 26.2): the
    /// finish was dropped and the task sat In Progress for good. Now the
    /// window's own `@worktree` tag is asked of the guest's tmux.
    @Suite("A turn's end before the roster lists its tab", .serialized)
    @MainActor
    struct TurnEndBeforeRosterTests {
        @Test func theTagIsReadOffTheWindow() {
            #expect(LinuxSessionHost.worktreeTagCommand(4)
                == "tmux display-message -p -t bromure:4 '#{@worktree}' 2>/dev/null")
            #expect(LinuxSessionHost.worktreeTag("wt/fix-x\n") == "wt/fix-x")
            for none in [nil, "", "\n", "main", " feature/wt/x"] as [String?] {
                #expect(LinuxSessionHost.worktreeTag(none) == nil, "\(String(describing: none))")
            }
        }

        static func setUp(_ d: Daemon, _ dir: String) -> (LinuxSessionHost, SessionStores, CodingTask, SessionStores?) {
            let prior = SessionStores.shared
            let stores = SessionStores(stateDir: dir + "/stores")
            stores.codingTaskEngine = CodingTaskEngine(store: stores.codingTasks, delegate: nil)
            SessionStores.shared = stores
            var task = CodingTask(title: "Fix x", profileID: UUID())
            task.stage = .inProgress
            task.branchSlug = "fix-x"
            task.startedAt = Date()
            stores.codingTasks.upsert(task)
            return (LinuxSessionHost(daemon: d, stateDir: dir + "/state"), stores, task, prior)
        }

        static func waitForStage(_ stores: SessionStores, _ id: UUID, _ stage: CodingTask.Stage) async -> Bool {
            for _ in 0..<100 {
                if stores.codingTasks.task(id)?.stage == stage { return true }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return false
        }

        @Test func aTaggedTabFinishesItsTask() async throws {
            let (d, _, dir) = try await DaemonRepairGateTests.daemon()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let (host, stores, task, prior) = Self.setUp(d, dir)
            defer { SessionStores.shared = prior }
            var asked: [String] = []
            // No roster entry, so no branch: the guest is asked.
            host.finishAgentTurn(task.profileID, index: 3, branch: nil) { cmd in
                asked.append(cmd); return "wt/fix-x\n"
            }
            #expect(await Self.waitForStage(stores, task.id, .testing), "the task moved to Review")
            #expect(asked == [LinuxSessionHost.worktreeTagCommand(3)])
            await d.shutdown()
        }

        @Test func anUntaggedTabFinishesNothing() async throws {
            let (d, _, dir) = try await DaemonRepairGateTests.daemon()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let (host, stores, task, prior) = Self.setUp(d, dir)
            defer { SessionStores.shared = prior }
            var asked = 0
            host.finishAgentTurn(task.profileID, index: 3, branch: nil) { _ in asked += 1; return "" }
            #expect(!(await Self.waitForStage(stores, task.id, .testing)))
            #expect(asked == 1)
            #expect(stores.codingTasks.task(task.id)?.stage == .inProgress)
            await d.shutdown()
        }

        @Test func aKnownBranchIsNotAskedAgain() async throws {
            let (d, _, dir) = try await DaemonRepairGateTests.daemon()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let (host, stores, task, prior) = Self.setUp(d, dir)
            defer { SessionStores.shared = prior }
            var asked = 0
            host.finishAgentTurn(task.profileID, index: 3, branch: "wt/fix-x") { _ in asked += 1; return nil }
            #expect(await Self.waitForStage(stores, task.id, .testing))
            #expect(asked == 0)
            await d.shutdown()
        }
    }
}
