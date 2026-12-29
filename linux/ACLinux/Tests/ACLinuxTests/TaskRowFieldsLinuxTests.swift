import Foundation
import Testing
@testable import ACLinux

extension DaemonGlobalSuites {
    /// A workspace's /state row says how its tasks finish, whether they're
    /// checked and which model each size means (`Profile.taskRowFields`): its
    /// own choice, else this host's app default, which a remote client can't
    /// read for itself. The daemon's template save sets those defaults.
    @Suite("The /state row carries taskFinish, taskCheck and taskModels", .serialized)
    @MainActor
    struct TaskRowFieldsLinuxTests {
        @Test func ownChoiceElseTheHostsDefault() async throws {
            let (d, _, dir) = try await DaemonRepairGateTests.daemon()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let host = LinuxSessionHost(daemon: d, stateDir: dir + "/state")
            var own = host.store.newProfileFromTemplate(name: "rows-own-\(UUID().uuidString.prefix(8))")
            own.taskFinish = .pullRequest
            own.taskCheck = true
            own.taskModels = ["claude": ["small": "claude-row-test-small"]]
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
            func models(_ i: Int) -> [String: [String: String]]? {
                field(i, "taskModels")?.foundationObject as? [String: [String: String]]
            }
            #expect(models(0)?["claude"]?["small"] == "claude-row-test-small")
            #expect(models(0)?["claude"]?["large"] == "opus", "what isn't chosen: Claude's own name")
            #expect(models(1) == TaskModels.appDefault.row)
            await d.shutdown()
        }

        @Test func theTemplatesSaveSetsTheDefaults() async throws {
            let (d, _, dir) = try await DaemonRepairGateTests.daemon()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let host = LinuxSessionHost(daemon: d, stateDir: dir + "/state")
            let before = (TaskChecking.appDefault, TaskModels.appDefault)
            defer { TaskChecking.appDefault = before.0; TaskModels.appDefault = before.1 }
            // Never turned on here: the default is in UserDefaults, which
            // the suite's other processes read (TaskCheckTests needs it
            // off). The save writes the key, off as the template says.
            UserDefaults.standard.removeObject(forKey: TaskChecking.appDefaultKey)
            var template = host.store.loadTemplate()
            template.taskCheck = false
            template.taskModels = ["codex": ["large": "gpt-row-test-large"]]
            try host.store.saveTemplate(template)
            #expect(UserDefaults.standard.object(forKey: TaskChecking.appDefaultKey) as? Bool == false, "written by the save")
            #expect(TaskModels.appDefault.model(.codex, .large) == "gpt-row-test-large")
            await d.shutdown()
        }
    }
}
