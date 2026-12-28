import Foundation
import SandboxEngine
import Testing
@testable import ACLinux

extension DaemonGlobalSuites {
    /// What a workspace's stop forgets beyond its proxy policies (macOS:
    /// cleanupSessionRegistrations): its subscription stand-ins, its
    /// sandbox's status, the advisor's proposals and the steering's agents
    /// -- its own only.
    @Suite("A stopped workspace's session state", .serialized)
    struct SessionTeardownTests {
        @Test func itGoesWithTheSessionAndOnlyItsOwn() async throws {
            let (d, _, dir) = try await DaemonRepairGateTests.daemon()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let mitm = try #require(await d.mitm)
            let gone = UUID(), stays = UUID()
            let advisor = OpenShellAdvisor.shared, steering = PolicySteering.shared
            let status = GuestSandboxStatusStore.shared
            let policy = try OpenShellPolicy.parse("version: 1\n")
            let prior = advisor.policyProvider
            advisor.policyProvider = { $0 == gone || $0 == stays ? policy : prior($0) }
            defer {
                advisor.policyProvider = prior
                for pid in [gone, stays] {
                    advisor.reset(profileID: pid); steering.reset(profileID: pid); status.reset(profileID: pid)
                }
            }
            for pid in [gone, stays] {
                mitm.claudeStore.registerBogusKey("claude-\(pid)", for: pid)
                mitm.codexStore.registerBogusKey("codex-\(pid)", for: pid)
                mitm.grokStore.registerBogusKey("grok-\(pid)", for: pid)
                mitm.kimiStore.registerBogusKey("kimi-\(pid)", for: pid)
                mitm.nousStore.registerBogusKey("nous-\(pid)", for: pid)
                advisor.recordDenial(profileID: pid, layer: "sni", host: "api.example.com", port: 443,
                                     method: nil, path: nil, reason: "no rule")
                steering.noteAgent(profileID: pid, pid: 4242, window: 2)
                status.update(profileID: pid, report: ["filesystem": "enforced", "sentry": "running"])
                #expect(advisor.pending(for: pid).count == 1)
                #expect(steering.agentWindows(profileID: pid) == [2])
                #expect(status.status(for: pid)?.filesystem == "enforced")
            }

            await d.clearWorkspaceProxyState(gone)

            func owners(_ pid: UUID) -> [UUID?] {
                [mitm.claudeStore.profileForBogusKey("claude-\(pid)"), mitm.codexStore.profileForBogusKey("codex-\(pid)"),
                 mitm.grokStore.profileForBogusKey("grok-\(pid)"), mitm.kimiStore.profileForBogusKey("kimi-\(pid)"),
                 mitm.nousStore.profileForBogusKey("nous-\(pid)")]
            }
            #expect(owners(gone) == [nil, nil, nil, nil, nil])
            #expect(advisor.proposals(for: gone).isEmpty)
            #expect(steering.agentWindows(profileID: gone).isEmpty)
            #expect(status.status(for: gone) == nil && status.sentryState(for: gone) == nil)
            // The other workspace, still running, keeps its own.
            #expect(owners(stays) == Array(repeating: stays, count: 5))
            #expect(advisor.pending(for: stays).count == 1)
            #expect(steering.agentWindows(profileID: stays) == [2])
            #expect(status.status(for: stays) != nil)
        }
    }
}
