import Foundation
import Testing
@testable import ACLinux

extension DaemonGlobalSuites {
    /// The AppleScript verbs over the control socket on a Linux server
    /// (`POST /scripting`; macOS: ScriptCall in ScriptCommands.swift), which
    /// the fat-client E2E suite drives through the SSH tunnel: debug runs
    /// only, and each verb answers as macOS's does.
    @Suite("Scripting verbs", .serialized)
    struct ScriptingLinuxTests {
        static func call(_ d: Daemon, _ verb: String, _ direct: String? = nil, _ args: [String: Any]? = nil) async -> String {
            await ScriptCall(directParameter: direct, evaluatedArguments: args).run(verb, on: d)
        }

        @Test func theRouteNeedsTheDebugSwitch() async throws {
            // The unit tests don't run with BROMURE_DEBUG_CLAUDE.
            try #require(ProcessInfo.processInfo.environment["BROMURE_DEBUG_CLAUDE"] == nil)
            let (d, dir, prior) = try await ProfileSubRouteTests.daemon()
            defer { ProfileStore.defaultRootDir = prior; try? FileManager.default.removeItem(atPath: dir) }
            #expect(await d.scripting(["command": "list profiles"]).status == 403)
            #expect(await d.health().body["debugEnabled"] == .bool(false))
            await d.shutdown()
        }

        @Test func theVerbsAnswerAsMacOS() async throws {
            let (d, dir, prior) = try await ProfileSubRouteTests.daemon()
            defer { ProfileStore.defaultRootDir = prior; try? FileManager.default.removeItem(atPath: dir) }
            var p = Profile(name: "Scripted", tool: .claude, authMode: .token, color: .green)
            p.apiKey = "sk-test-not-real"
            p = try ProfileStore().save(p)
            let key = p.id.uuidString.lowercased()
            try await d.registerForTesting(RepairMarksTests.stopped(key))

            let list = await Self.call(d, "list profiles")
            let rows = try #require(try JSONSerialization.jsonObject(with: Data(list.utf8)) as? [[String: String]])
            #expect(rows.contains { $0["id"] == p.id.uuidString && $0["color"] == "green" }, "\(list)")

            // By name (any case) or id; a missing one and a bad key are errors.
            #expect(await Self.call(d, "get profile setting", "scripted", ["key": "color"]) == "green")
            #expect(await Self.call(d, "get profile setting", p.id.uuidString, ["key": "memoryGB"]) == String(p.memoryGB))
            #expect(await Self.call(d, "get profile setting", "nope", ["key": "color"]) == "error: profile not found")
            #expect(await Self.call(d, "get profile setting", "Scripted", ["key": "bogus"]) == "error: unknown key 'bogus'")

            // Without the debug switch the JSON carries no secrets.
            let json = await Self.call(d, "get profile json", "Scripted")
            #expect(json.hasPrefix("{") && !json.contains("sk-test-not-real"), "\(json.prefix(200))")
            #expect(await Self.call(d, "get profile json", "") == "error: profile name or UUID required")

            // App settings: known keys round-trip, unknown ones are refused.
            #expect(await Self.call(d, "get ac app setting", "automation.enabled") == "false")
            #expect(await Self.call(d, "set ac app setting", "automation.bindAddress", ["toValue": "0.0.0.0"]) == "ok")
            #expect(await Self.call(d, "get ac app setting", "automation.bindAddress") == "0.0.0.0")
            #expect(await Self.call(d, "set ac app setting", "automation.port", ["toValue": "x"]) == "error: port must be in 1..65535")
            #expect(await Self.call(d, "get ac app setting", "nope").hasPrefix("error: unknown app setting"))

            // No windows on a server; an unknown verb is named.
            #expect(await Self.call(d, "get main window id") == "0")
            #expect(await Self.call(d, "open ac profile editor", "Scripted").hasPrefix("error:"))
            #expect(await Self.call(d, "bogus verb") == "error: unknown command 'bogus verb'")
            #expect(await Self.call(d, "list ac sessions") == "[]")

            // A stopped workspace is deleted with its VM.
            #expect(await Self.call(d, "delete ac profile", "Scripted") == "ok")
            #expect(ProfileStore().loadAll().first { $0.id == p.id } == nil)
            #expect(await Self.call(d, "delete ac profile", "Scripted") == "error: profile not found")
            await d.shutdown()
        }
    }
}
