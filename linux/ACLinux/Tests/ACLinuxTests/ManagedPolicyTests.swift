import Foundation
import Testing
@testable import ACLinux
import SandboxEngine

extension DaemonGlobalSuites {
    /// What an organization's managed policy (bromure.io) requires holds on a
    /// Linux server as on macOS: these were compiled out of the shared files
    /// (`#if os(macOS)`), so an enrolled server ignored them.
    @Suite("Managed policy in force", .serialized)
    struct ManagedPolicyTests {
        /// Runs `body` under `managed`, then puts back what was there.
        private func under(_ managed: OpenShellGovernance.Managed?, _ body: () throws -> Void) rethrows {
            let saved = OpenShellGovernance.shared.managed
            OpenShellGovernance.shared.setManaged(managed)
            defer { OpenShellGovernance.shared.setManaged(saved) }
            try body()
        }

        @Test func strictModesAreRequired() throws {
            let p = Profile(name: "plain", tool: .claude, authMode: .token)
            under(nil) {
                #expect(!p.effectiveStrictCredentials && !p.effectiveStrictSandbox)
                #expect(!GuardrailsConfig.make(for: p).strictCredentials)
            }
            var m = OpenShellGovernance.Managed()
            m.requireStrictCredentials = true
            under(m) {
                #expect(p.effectiveStrictCredentials && !p.effectiveStrictSandbox)
                #expect(GuardrailsConfig.make(for: p).strictCredentials, "the proxy's guard is on")
            }
            m = .init()
            m.requireStrictSandbox = true
            under(m) { #expect(p.effectiveStrictSandbox && !p.effectiveStrictCredentials) }
        }

        @Test func theSentryIsRaisedToTheFloorNeverLowered() {
            var p = Profile(name: "plain", tool: .claude, authMode: .token)
            p.kernelSentry = .off
            var m = OpenShellGovernance.Managed()
            m.minKernelSentry = "best_effort"
            under(m) {
                #expect(p.effectiveKernelSentry == .bestEffort)
                #expect(!Daemon.unenforceableProtections(p).isEmpty, "no catalog: not started without it")
                p.kernelSentry = .hard
                #expect(p.effectiveKernelSentry == .hard)
            }
        }

        @Test func reasoningIsUploadedOnlyWhenTheOrganizationOptsIn() {
            under(nil) {
                #expect(BACEventEmitter.staysLocal("agent.reasoning"))
                #expect(!BACEventEmitter.staysLocal("tool.use"))
            }
            var m = OpenShellGovernance.Managed()
            m.requireStrictSandbox = true
            under(m) { #expect(BACEventEmitter.staysLocal("agent.reasoning"), "a policy that says nothing of it") }
            m.captureAgentReasoning = true
            under(m) { #expect(!BACEventEmitter.staysLocal("agent.reasoning")) }
        }

        /// A firewall event's decision joins the flow the sentry reports.
        @Test func aFlowCarriesTheHostsDecision() async throws {
            final class Flows: @unchecked Sendable {
                private let lock = NSLock()
                private var items: [[String: AnyJSON]] = []
                func add(_ d: [String: AnyJSON]) { lock.withLock { items.append(d) } }
                var first: [String: AnyJSON]? { lock.withLock { items.first } }
            }
            let lineage = NetworkLineage.shared, pid = UUID(), flows = Flows()
            let before = lineage.emit
            lineage.emit = { id, type, data in
                if id == pid { if type == "net.flow" { flows.add(data) } } else { before(id, type, data) }
            }
            defer { lineage.emit = before }
            await BACEventEmitter.shared.emit(profileID: pid, eventType: "egress.firewall", eventData: [
                "action": .string("deny"), "layer": .string("l4"), "proto": .string("tcp"),
                "ip": .string("203.0.113.7"), "port": .int(443), "reason": .string("test rule")])
            lineage.noteFlow(profileID: pid, ["pid": 10, "start_ns": 5, "proto": "tcp", "dst": "203.0.113.7",
                                              "dport": 443, "sport": 40000, "comm": "curl"])
            for _ in 0..<1000 where flows.first == nil { try await Task.sleep(for: .milliseconds(10)) }
            let flow = try #require(flows.first)
            guard case .string(let decision)? = flow["decision"] else { Issue.record("no decision"); return }
            #expect(decision == "deny")
        }
    }
}
