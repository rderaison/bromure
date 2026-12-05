import Foundation
import Testing
@testable import ACLinux

extension DaemonGlobalSuites {
    /// A turn's end finishes the run or task on the branch the hook read
    /// from its own pane (main's ACAppDelegate.finishAgentTurn, Finding
    /// CWE-362): never a late lookup by window index, which a tab closed
    /// meanwhile hands to the next. A report re-routed to a tab no roster
    /// lists yet asks the guest for that tab by its window id, in its boot.
    @Suite("A turn's end before the roster lists its tab", .serialized)
    @MainActor
    struct TurnEndBeforeRosterTests {
        static let boot = "3f2504e0-4f89-11d3-9a0c-0305e82c3301"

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

        static func routed(_ pid: UUID) -> LinuxSessionHost.TabIdentity? {
            var s = AgentSession(profileID: pid, tool: .codex, title: "t", cwd: "~", windowIndex: 3)
            s.windowID = "@7"; s.bootID = boot
            return LinuxSessionHost.TabIdentity(s)
        }

        @Test func aReportedBranchFinishesItsTaskWithoutAskingTheGuest() async throws {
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

        @Test func noBranchAndNoRoutedTabFinishesNothingAndAsksNothing() async throws {
            let (d, _, dir) = try await DaemonRepairGateTests.daemon()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let (host, stores, task, prior) = Self.setUp(d, dir)
            defer { SessionStores.shared = prior }
            var asked = 0
            host.finishAgentTurn(task.profileID, index: 3, branch: nil) { _ in asked += 1; return "wt/fix-x" }
            #expect(!(await Self.waitForStage(stores, task.id, .testing)))
            #expect(asked == 0)
            #expect(stores.codingTasks.task(task.id)?.stage == .inProgress)
            await d.shutdown()
        }

        @Test func aRoutedTabIsAskedForByWindowIdAndFinishesWhileStillAtItsIndex() async throws {
            let (d, _, dir) = try await DaemonRepairGateTests.daemon()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let (host, stores, task, prior) = Self.setUp(d, dir)
            defer { SessionStores.shared = prior }
            let tab = try #require(Self.routed(task.profileID))
            var asked: [String] = []
            host.finishAgentTurn(task.profileID, index: 3, branch: nil, routedTab: tab) { cmd in
                asked.append(cmd); return "3 wt/fix-x\n"
            }
            #expect(await Self.waitForStage(stores, task.id, .testing))
            #expect(asked == [tab.lookup])
            #expect(!tab.lookup.contains("bromure:"))
            await d.shutdown()
        }

        @Test func aRoutedTabThatMovedFinishesNothing() async throws {
            let (d, _, dir) = try await DaemonRepairGateTests.daemon()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let (host, stores, task, prior) = Self.setUp(d, dir)
            defer { SessionStores.shared = prior }
            let tab = try #require(Self.routed(task.profileID))
            host.finishAgentTurn(task.profileID, index: 3, branch: nil, routedTab: tab) { _ in "4 wt/fix-x" }
            #expect(!(await Self.waitForStage(stores, task.id, .testing)))
            await d.shutdown()
        }
    }
}
