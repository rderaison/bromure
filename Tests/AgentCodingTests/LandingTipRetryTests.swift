import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

/// Finding CWE-362, "An old landing poll can erase a retry's saved branch
/// tip". A verify whose checkout status failed answers TIP-STALE; back
/// after a Retry started another landing and saved a clean tip, it cleared
/// that tip by task id. The branch then merged and deleted, the landing
/// had neither ref nor commit and stayed pending.
@Suite("Landing: an old look's tip stays with its landing")
@MainActor
struct LandingTipRetryTests {
    /// A workspace whose first command waits until the test lets it answer.
    @MainActor
    final class Host: CodingTaskHost {
        let ws: Profile
        var answer = ""
        var started = false
        private var held: [CheckedContinuation<Void, Never>] = []
        init(ws: Profile) { self.ws = ws }
        func release() { let h = held; held = []; h.forEach { $0.resume() } }

        func guestExec(profileID: Profile.ID, command: String, timeout: Int) async throws -> String {
            if !started {
                started = true
                await withCheckedContinuation { held.append($0) }
            }
            return answer
        }
        func automationWorktreeCommand(profileNameOrID: String, action: String, args: [String]) -> Bool { true }
        func guestFileOp(profileID: Profile.ID, op: [String: Any], timeout: Int) async throws -> [String: Any] { ["ok": true] }
        func typeOnMachine(profileID: Profile.ID, target: PaneTarget, text: String) async -> RemoteTypeResult { .unsupported }
        func typeIntoPane(profileID: Profile.ID, target: PaneTarget, text: String, timeout: Int) async -> String? { nil }
        func fetchTaskTranscriptRaw(_ task: CodingTask, forArchive: Bool) async -> String? { nil }
        func pretrustGuestPath(profileID: Profile.ID, dir: String) async {}
        func waitForSessionQuiet(profileID: Profile.ID, branch: String, tool: Profile.Tool?,
                                 quiet: Int, cap: TimeInterval) async -> Bool { true }
        func profile(for id: Profile.ID) -> Profile? { id == ws.id ? ws : nil }
        func startProfileForAutomation(_ id: Profile.ID, detached: Bool) {}
        func unattendedLaunchRefusal(_ id: Profile.ID) -> String? { nil }
        func tabsModel(for id: Profile.ID) -> TabsModel? { nil }
        func archiveFinishedSession(profileID: Profile.ID, worktreeBranch: String,
                                    windowIDs: Set<String>?, strict: Bool) {}
        func planStreamLive(profileID: Profile.ID, branch: String) -> Bool { false }
        func endPlanStream(profileID: Profile.ID, branch: String) {}
        let agentSessionStore = AgentSessionStore(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("tip-sessions-\(UUID().uuidString).json"))
        func dispatcherSendBack(_ taskID: UUID, feedback: String) async -> Bool { false }
        func dispatcherSteerLanding(_ taskID: UUID, text: String) async -> Bool { false }
        func dispatcherRecall(_ taskID: UUID) {}
    }

    private static let tip = String(repeating: "a", count: 40)
    private static let retryTip = String(repeating: "b", count: 40)

    private func setUp() -> (Host, CodingTaskStore, CodingTaskEngine, CodingTask) {
        let ws = Profile(name: "ws", tool: .claude, authMode: .token)
        let host = Host(ws: ws)
        let store = CodingTaskStore(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("tip-\(UUID().uuidString).json"))
        let engine = CodingTaskEngine(store: store, delegate: host)
        var t = CodingTask(title: "Land me", profileID: ws.id)
        t.stage = .testing
        t.branch = "wt/land-me"
        t.rootRepo = "/home/ubuntu/repo"
        t.parentBranch = "main"
        var l = TaskLanding(mode: .merge, target: "main", phase: .needsYou,
                            startedAt: Date().addingTimeInterval(-60), keepBranch: false, push: nil)
        l.branchTip = Self.tip
        t.landing = l
        store.upsert(t)
        return (host, store, engine, t)
    }

    @Test("the finding: an old verify's TIP-STALE, back after a Retry saved a clean tip, leaves the retry's tip")
    func oldStaleKeepsRetryTip() async throws {
        let (host, store, engine, t) = setUp()
        host.answer = "TIP-STALE\nstatus-failed\n"
        let look = Task { await engine.landingVerification(t) }
        for _ in 0..<100 where !host.started { try? await Task.sleep(nanoseconds: 10_000_000) }
        #expect(host.started)
        // Retry: another landing, whose look saw the branch clean.
        store.mutate(t.id) {
            var l = TaskLanding(mode: .merge, target: "main", phase: .checking,
                                startedAt: Date(), keepBranch: false, push: nil)
            l.branchTip = Self.retryTip
            $0.landing = l
        }
        host.release()
        _ = await look.value
        #expect(store.task(t.id)?.landing?.branchTip == Self.retryTip)
    }

    @Test("the same answer for the landing it looked at still forgets its tip")
    func staleForgetsOwnTip() async throws {
        let (host, store, engine, t) = setUp()
        host.answer = "TIP-STALE\nstatus-failed\n"
        let look = Task { await engine.landingVerification(t) }
        for _ in 0..<100 where !host.started { try? await Task.sleep(nanoseconds: 10_000_000) }
        host.release()
        _ = await look.value
        #expect(store.task(t.id)?.landing?.branchTip == nil)
    }
}
