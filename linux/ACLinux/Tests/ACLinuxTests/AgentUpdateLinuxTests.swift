import Foundation
import Testing
import SandboxEngine
@testable import ACLinux

/// "Update Agents…" on a server: which workspaces it goes
/// to, and POST /agent-update (start, stop, status, a bad request).
@Suite("Agent update on a server: the targets")
struct AgentUpdateTargetLinuxTests {
    static func record(_ id: UUID, kube: String? = nil, registration: Bool? = nil, rescueFor: String? = nil) -> VMRecord {
        var r = RepairMarksTests.stopped(id.uuidString.lowercased())
        r.kube = kube
        r.registration = registration
        r.rescueFor = rescueFor
        return r
    }

    @Test("only the server's own lasting workspaces: no clone, attached Mac, sign-in, rescue or cluster machine")
    func onlyLastingWorkspaces() {
        let lasting = Profile(name: "lasting", tool: .claude, authMode: .token)
        let clone = Profile(name: "automation clone", tool: .claude, authMode: .token)
        let attached = Profile(name: "attached Mac", tool: .claude, authMode: .token)
        let node = Profile(name: "cluster node", tool: .claude, authMode: .token)
        let signIn = Profile(name: "sign-in", tool: .claude, authMode: .token)
        let rescue = Profile(name: "rescue", tool: .claude, authMode: .token)
        let noVM = Profile(name: "no VM here", tool: .claude, authMode: .token)
        let records = [
            Self.record(lasting.id), Self.record(clone.id), Self.record(attached.id),
            Self.record(node.id, kube: "cluster-1"), Self.record(signIn.id, registration: true),
            Self.record(rescue.id, rescueFor: lasting.id.uuidString.lowercased()),
        ]
        let targets = LinuxSessionHost.agentUpdateTargets(
            profiles: [lasting, clone, attached, node, signIn, rescue, noVM], records: records,
            isEphemeral: { $0.id == clone.id }, attached: [attached.id])
        #expect(targets.map(\.name) == ["lasting"])
    }

    @Test("a record's id matches its profile in any case")
    func idCase() {
        let p = Profile(name: "upper", tool: .codex, authMode: .token)
        var r = Self.record(p.id)
        r.id = p.id.uuidString.uppercased()
        #expect(LinuxSessionHost.agentUpdateTargets(profiles: [p], records: [r], isEphemeral: { _ in false }, attached: []).count == 1)
    }
}

@Suite("Agent update on a server: following one")
struct AgentUpdateMutationLinuxTests {
    @Test("a client polling /agent-update every 2 s leaves the state cache alone")
    func notAMutation() {
        // Daemon.handle notes a mutation exactly when this says so.
        #expect(!StateGeneration.isMutating("POST", path: "/agent-update"))
        #expect(!StateGeneration.isMutating("POST", path: "/agent-update?x=1"))
        // Only that path: other routes still count.
        #expect(StateGeneration.isMutating("POST", path: "/agent-sessions/start"))
        #expect(StateGeneration.isMutating("POST", path: "/vms/x/agent-update"))
    }
}

extension DaemonGlobalSuites {
    @Suite("Agent update on a server: POST /agent-update", .serialized)
    @MainActor
    struct AgentUpdateRouteLinuxTests {
        /// A daemon in a temp dir with no workspaces, and the session host's
        /// updater (as startSessionEngine makes it); undone by `done`.
        static func rig() async throws -> (Daemon, () async -> Void) {
            let (d, _, dir) = try await DaemonRepairGateTests.daemon()
            let priorRoot = ProfileStore.defaultRootDir
            ProfileStore.defaultRootDir = URL(fileURLWithPath: dir + "/profiles", isDirectory: true)
            let priorStores = SessionStores.shared, priorHost = LinuxSessionHost.shared
            let stores = SessionStores(stateDir: dir + "/stores")
            SessionStores.shared = stores
            let host = LinuxSessionHost(daemon: d, stateDir: dir + "/state")
            stores.engine = AgentSessionEngine(store: stores.sessions, delegate: host)
            host.agentUpdater = AgentUpdater(app: host)
            LinuxSessionHost.shared = host
            return (d, {
                LinuxSessionHost.shared = priorHost
                SessionStores.shared = priorStores
                ProfileStore.defaultRootDir = priorRoot
                await d.shutdown()
                try? FileManager.default.removeItem(atPath: dir)
            })
        }

        static func post(_ d: Daemon, _ body: JSONValue) async -> ControlResponse {
            await d.handle(ControlRequest(method: "POST", path: "/agent-update", body: body))
        }

        @Test("status, start and stop answer where the update stands; a bad request is a 400")
        func theThreeActions() async throws {
            let (d, done) = try await Self.rig()
            let status = await Self.post(d, ["action": "status"])
            #expect(status.status == 200)
            #expect(status.body["running"] == .bool(false) && status.body["rows"] == .array([]), "\(status.body)")

            // What it could cover, without starting anything.
            let plan = await Self.post(d, ["action": "plan"])
            #expect(plan.status == 200 && plan.body["plan"] == .bool(true) && plan.body["running"] == .bool(false)
                && plan.body["rows"] == .array([]), "\(plan.body)")

            // Started, then stopped in the same breath: it says so.
            let started = await Self.post(d, ["action": "start"])
            #expect(started.status == 200 && started.body["running"] != nil, "\(started.body)")
            let stopped = await Self.post(d, ["action": "stop"])
            #expect(stopped.status == 200)
            // No workspace to go to: it ends at once.
            var now = stopped
            for _ in 0..<100 where now.body["running"] == .bool(true) {
                try await Task.sleep(for: .milliseconds(20))
                now = await Self.post(d, ["action": "status"])
            }
            #expect(now.body["running"] == .bool(false) && now.body["rows"] == .array([]), "\(now.body)")

            // A retry of some: ids only.
            let retry = await Self.post(d, ["action": "start", "workspaces": [.string(UUID().uuidString)]])
            #expect(retry.status == 200, "\(retry.body)")

            for bad: JSONValue in [["action": "upgrade"], [:], ["action": "start", "workspaces": "all"],
                                   ["action": "start", "workspaces": ["not-an-id"]], ["action": "start", "workspaces": []],
                                   ["action": "start", "tools": []], ["action": "start", "tools": ["claude", "nope"]]] {
                let r = await Self.post(d, bad)
                #expect(r.status == 400 && r.body["error"] != nil, "\(bad) → \(r.status) \(r.body)")
            }
            await done()
        }

        /// The pending restarts wait on this: before b6f315111 it asked
        /// workspaceUp, which a server doesn't answer, so every agent stayed
        /// unreachable and "Restarts when idle" never cleared.
        @Test("an agent at rest in a running workspace is ready; busy, it's working; down or stopping, unreachable")
        func readinessOnAServer() async throws {
            let (d, done) = try await Self.rig()
            let host = try #require(LinuxSessionHost.shared), updater = try #require(host.agentUpdater)
            let stores = try #require(SessionStores.shared)
            let ws = UUID()
            let s = AgentSession(profileID: ws, tool: .codex, title: "t", cwd: "~", windowIndex: 1)
            stores.sessions.upsert(s)
            let outbox = host.stateDir + "/vms/" + ws.uuidString.lowercased() + "/outbox"
            try FileManager.default.createDirectory(atPath: outbox, withIntermediateDirectories: true)
            try "0\t0\tbash\n1\t1\tcodex\n".write(toFile: outbox + "/tabs.txt", atomically: true, encoding: .utf8)

            #expect(updater.readiness(s.id) == .unreachable, "the workspace isn't running")
            LinuxSessionHost.running.withLockedValue { _ = $0.insert(ws) }
            defer { LinuxSessionHost.running.withLockedValue { _ = $0.remove(ws) } }
            host.agentStatus[ws] = [1: .done]
            #expect(updater.readiness(s.id) == .ready, "its tab is idle")
            host.agentStatus[ws] = [1: .working]
            #expect(updater.readiness(s.id) == .working, "its tab is busy")
            host.agentStatus[ws] = [1: .done]
            LinuxSessionHost.stoppingNow.withLockedValue { _ = $0.insert(ws) }
            #expect(updater.readiness(s.id) == .unreachable, "the workspace is stopping")
            LinuxSessionHost.stoppingNow.withLockedValue { _ = $0.remove(ws) }
            #expect(updater.readiness(s.id) == .ready)
            await done()
        }

        @Test("without the session engine's updater: 503")
        func noUpdater() async throws {
            let (d, done) = try await Self.rig()
            LinuxSessionHost.shared?.agentUpdater = nil
            let r = await Self.post(d, ["action": "status"])
            #expect(r.status == 503)
            await done()
        }
    }
}
