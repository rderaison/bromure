import Foundation
import Testing
@testable import ACLinux

extension DaemonGlobalSuites {
    /// A workspace's /state row says how its tasks finish and whether they're
    /// checked (`Profile.taskRowFields`): its own choice, else this host's
    /// app default, which a remote client can't read for itself.
    @Suite("The /state row carries taskFinish and taskCheck", .serialized)
    @MainActor
    struct TaskRowFieldsLinuxTests {
        @Test func ownChoiceElseTheHostsDefault() async throws {
            let (d, _, dir) = try await DaemonRepairGateTests.daemon()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let host = LinuxSessionHost(daemon: d, stateDir: dir + "/state")
            var own = host.store.newProfileFromTemplate(name: "rows-own-\(UUID().uuidString.prefix(8))")
            own.taskFinish = .pullRequest
            own.taskCheck = true
            own = try host.store.save(own)
            var plain = host.store.newProfileFromTemplate(name: "rows-plain-\(UUID().uuidString.prefix(8))")
            plain = try host.store.save(plain)
            defer {
                for p in [own, plain] { try? FileManager.default.removeItem(at: host.store.profileDirectory(for: p)) }
            }
            let recs = [own, plain].map { RepairMarksTests.stopped($0.id.uuidString.lowercased()) }
            for r in recs { try await d.registerForTesting(r) }

            let rows = await d.workspaceRows(recs)
            func field(_ i: Int, _ k: String) -> JSONValue? {
                guard case .object(let o) = rows[i] else { return nil }
                return o[k]
            }
            #expect(field(0, "taskFinish") == .string("pullRequest"))
            #expect(field(0, "taskCheck") == .bool(true))
            // Neither chosen: the host's defaults, both present.
            #expect(field(1, "taskFinish") == .string(TaskFinish.appDefault.rawValue))
            #expect(field(1, "taskCheck") == .bool(TaskChecking.appDefault))
            await d.shutdown()
        }
    }
}
