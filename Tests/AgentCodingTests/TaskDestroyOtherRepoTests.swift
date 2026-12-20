import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

/// Finding: "Destroying a board task can force-remove another repository's
/// matching worktree". A card with no recorded repository looked its
/// checkout up; the lookup's fallback took a folder of the task's name on
/// the same branch in ANY repository, and destroy removed that -- another
/// repository's checkout (forced) and branch.
@Suite("Task destroy: only the task's own repository's checkout")
@MainActor
struct TaskDestroyOtherRepoTests {
    /// A workspace whose guest is a temp HOME: the worktree lookup runs
    /// there for real (bash); anything else (tmux) answers nothing.
    @MainActor
    final class Host: CodingTaskHost {
        let ws: Profile
        let home: URL
        var removes: [[String]] = []
        init(ws: Profile, home: URL) { self.ws = ws; self.home = home }

        func guestExec(profileID: Profile.ID, command: String, timeout: Int) async throws -> String {
            guard command.hasPrefix("root=$(git -C ") else { return "" }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/bash")
            p.arguments = ["-c", command]
            p.currentDirectoryURL = home
            var env = ProcessInfo.processInfo.environment
            env["HOME"] = home.path
            env["GIT_CONFIG_NOSYSTEM"] = "1"
            p.environment = env
            let out = Pipe(); p.standardOutput = out; p.standardError = Pipe()
            try p.run(); p.waitUntilExit()
            return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        }
        func automationWorktreeCommand(profileNameOrID: String, action: String, args: [String]) -> Bool {
            if action == "remove" { removes.append(args) }
            return true
        }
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
            .appendingPathComponent("destroy-sessions-\(UUID().uuidString).json"))
        func dispatcherSendBack(_ taskID: UUID, feedback: String) async -> Bool { false }
        func dispatcherSteerLanding(_ taskID: UUID, text: String) async -> Bool { false }
        func dispatcherRecall(_ taskID: UUID) {}
    }

    private func run(_ script: String, home: URL) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-c", script]
        p.currentDirectoryURL = home
        var env = ProcessInfo.processInfo.environment
        env["HOME"] = home.path; env["GIT_CONFIG_NOSYSTEM"] = "1"
        p.environment = env
        p.standardOutput = Pipe(); p.standardError = Pipe()
        try p.run(); p.waitUntilExit()
    }

    /// Destroys a card on `wt/same` with no recorded repository, its
    /// session folder `repoPath`; the removes it asked for.
    private func destroy(repoPath: (URL) -> String) async throws -> (removes: [[String]], home: URL) {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("destroy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try WorktreeParentTests.twoRepos(home, aGone: true) { try run($0, home: home); return "" }
        let ws = Profile(name: "ws", tool: .claude, authMode: .token)
        let host = Host(ws: ws, home: home)
        let store = CodingTaskStore(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("destroy-\(UUID().uuidString).json"))
        let engine = CodingTaskEngine(store: store, delegate: host)
        var t = CodingTask(title: "Same", profileID: ws.id)
        t.stage = .testing
        t.branch = "wt/same"
        t.repoPath = repoPath(home)
        store.upsert(t)
        engine.destroy(t.id)
        let end = Date().addingTimeInterval(8)
        while host.removes.isEmpty, Date() < end { try? await Task.sleep(nanoseconds: 50_000_000) }
        return (host.removes, home)
    }

    @Test("the finding: its checkout gone, the session outside the repository: another repository's isn't removed")
    func otherRepositoryKept() async throws {
        let (removes, home) = try await destroy { $0.path }
        defer { try? FileManager.default.removeItem(at: home) }
        #expect(removes.isEmpty, "\(removes)")
    }

    @Test("the session in its repository: that repository's branch is removed, never the other's")
    func ownRepositoryRemoved() async throws {
        let (removes, home) = try await destroy { $0.appendingPathComponent("work/a").path }
        defer { try? FileManager.default.removeItem(at: home) }
        #expect(removes.count == 1 && removes.first?.first?.hasSuffix("/work/a") == true, "\(removes)")
        #expect(removes.first?.last == "wt/same")
    }
}
