import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

/// The permission mode Bromure seeds for Claude Code: auto on Anthropic's
/// route, bypassPermissions on any other (where auto mode's classifier can't
/// run), and a mode the user chose left alone.
@Suite("Claude Code permission mode", .serialized)
struct ClaudePermissionModeTests {
    private static let python = "/usr/bin/python3"
    private static let repo = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    private typealias M = ClaudePermissionMode

    @Test("Anthropic's route: an API key or a subscription, with no Bedrock, gateway or base URL")
    func route() {
        #expect(M.onAnthropic(Profile(name: "a", tool: .claude, authMode: .token)))
        #expect(M.onAnthropic(Profile(name: "a", tool: .claude, authMode: .subscription)))
        #expect(!M.onAnthropic(Profile(name: "a", tool: .claude, authMode: .local)))
        #expect(!M.onAnthropic(Profile(name: "a", tool: .claude, authMode: .bedrock)))

        var p = Profile(name: "a", tool: .claude, authMode: .token)
        p.bedrockEnabled = true
        #expect(!M.onAnthropic(p))
        p = Profile(name: "a", tool: .claude, authMode: .token)
        p.claudeGatewayBaseURL = "https://openrouter.ai/api"
        #expect(!M.onAnthropic(p))
        // Pinned Anthropic models (gateway models with no base) stay on Anthropic.
        p = Profile(name: "a", tool: .claude, authMode: .token)
        p.claudeGatewayModels = ["medium": "claude-sonnet-5-5"]
        #expect(M.onAnthropic(p))

        p = Profile(name: "a", tool: .claude, authMode: .token)
        p.environmentVariables = [EnvironmentVariable(name: "ANTHROPIC_BASE_URL", value: "http://10.0.0.5:8000")]
        #expect(!M.onAnthropic(p))
        p.environmentVariables = [EnvironmentVariable(name: "ANTHROPIC_BASE_URL", value: "https://api.anthropic.com")]
        #expect(M.onAnthropic(p))
        // A name given twice: the guest exports both in order, the last wins.
        p.environmentVariables = [EnvironmentVariable(name: "ANTHROPIC_BASE_URL", value: "https://custom.example"),
                                  EnvironmentVariable(name: "ANTHROPIC_BASE_URL", value: "https://api.anthropic.com")]
        #expect(M.onAnthropic(p))
        #expect(M.seeded(for: p) == M.auto)
        p.environmentVariables.reverse()
        #expect(!M.onAnthropic(p))
        // A last entry that clears it (`export ANTHROPIC_BASE_URL=`): Anthropic.
        p.environmentVariables = [EnvironmentVariable(name: "ANTHROPIC_BASE_URL", value: "https://custom.example"),
                                  EnvironmentVariable(name: " ANTHROPIC_BASE_URL ", value: "")]
        #expect(M.onAnthropic(p))
        // An unusable entry isn't exported, so it doesn't override.
        p.environmentVariables = [EnvironmentVariable(name: "ANTHROPIC_BASE_URL", value: "https://custom.example"),
                                  EnvironmentVariable(name: "ANTHROPIC-BASE-URL", value: "https://api.anthropic.com")]
        #expect(!M.onAnthropic(p))
        p.environmentVariables = [EnvironmentVariable(name: "CLAUDE_CODE_USE_BEDROCK", value: "1"),
                                  EnvironmentVariable(name: "CLAUDE_CODE_USE_BEDROCK", value: "0")]
        #expect(M.onAnthropic(p))
        p.environmentVariables.reverse()
        #expect(!M.onAnthropic(p))
        p.environmentVariables = [EnvironmentVariable(name: "CLAUDE_CODE_USE_VERTEX", value: "1")]
        #expect(!M.onAnthropic(p))
        p.environmentVariables = [EnvironmentVariable(name: "CLAUDE_CODE_USE_VERTEX", value: "0")]
        #expect(M.onAnthropic(p))

        // Claude as an additional agent next to a local primary: Claude's own auth counts.
        p = Profile(name: "a", tool: .codex, authMode: .local)
        p.additionalTools = [Profile.ToolSpec(tool: .claude, authMode: .subscription)]
        #expect(M.onAnthropic(p))
        p.additionalTools = [Profile.ToolSpec(tool: .claude, authMode: .local)]
        #expect(!M.onAnthropic(p))

        #expect(M.seeded(for: Profile(name: "a", tool: .claude, authMode: .local)) == M.bypass)
        #expect(M.seeded(for: Profile(name: "a", tool: .claude, authMode: .token)) == M.auto)
    }

    private struct Pair: Equatable {
        var mode: String?, owned: String?
        init(_ mode: String?, _ owned: String?) { self.mode = mode; self.owned = owned }
    }

    private func rc(current: Any?, record: String??, desired: String) -> Pair {
        let r = M.reconcile(current: current, record: record, desired: desired)
        return Pair(r.mode as? String, r.owned)
    }

    @Test("Bromure's own mode follows the route; the user's stays")
    func reconcile() {
        // Unset: seeded, and owned.
        #expect(rc(current: nil, record: .some(nil), desired: M.bypass) == Pair(M.bypass, M.bypass))
        #expect(rc(current: NSNull(), record: nil, desired: M.auto) == Pair(M.auto, M.auto))
        // Ours: switches with the route, both ways.
        #expect(rc(current: M.auto, record: .some(M.auto), desired: M.bypass) == Pair(M.bypass, M.bypass))
        #expect(rc(current: M.bypass, record: .some(M.bypass), desired: M.auto) == Pair(M.auto, M.auto))
        // The user changed ours: theirs from now on.
        #expect(rc(current: "acceptEdits", record: .some(M.auto), desired: M.bypass) == Pair("acceptEdits", nil))
        #expect(rc(current: M.bypass, record: .some(M.auto), desired: M.auto) == Pair(M.bypass, nil))
        // Recorded as the user's: even auto stays auto.
        #expect(rc(current: M.auto, record: .some(nil), desired: M.bypass) == Pair(M.auto, nil))
        // No record (an earlier build): its auto seed is Bromure's and follows
        // the route (a route where auto can't run gets bypass); any other mode
        // already set is the user's.
        #expect(rc(current: M.auto, record: nil, desired: M.bypass) == Pair(M.bypass, M.bypass))
        #expect(rc(current: M.auto, record: nil, desired: M.auto) == Pair(M.auto, M.auto))
        #expect(rc(current: M.bypass, record: nil, desired: M.auto) == Pair(M.bypass, nil))
        #expect(rc(current: "default", record: nil, desired: M.bypass) == Pair("default", nil))
    }

    private func settings(_ url: URL) -> [String: Any] {
        guard let d = try? Data(contentsOf: url),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return [:] }
        return o
    }

    private func mode(_ url: URL) -> String? {
        (settings(url)["permissions"] as? [String: Any])?["defaultMode"] as? String
    }

    private func setMode(_ mode: String, in url: URL) throws {
        var s = settings(url)
        var perms = s["permissions"] as? [String: Any] ?? [:]
        perms["defaultMode"] = mode
        s["permissions"] = perms
        try JSONSerialization.data(withJSONObject: s).write(to: url)
    }

    @Test("The host's settings writer seeds, switches and then leaves the user's mode alone")
    func hostWriter() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("perm-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProfileStore(rootDir: root)
        var p = Profile(name: "ws", tool: .claude, authMode: .local)
        let claudeDir = store.homeDirectory(for: p).appendingPathComponent(".claude")
        let url = claudeDir.appendingPathComponent("settings.json")

        try store.prepareHomeDirectory(for: p, terminalDefaults: .fallback)
        #expect(mode(url) == M.bypass)
        #expect(settings(url)["skipDangerousModePermissionPrompt"] as? Bool == true)
        #expect(M.readRecord(in: claudeDir) == .some(M.bypass))

        // Back on Anthropic: ours, so it goes back to auto.
        p.authMode = .subscription
        try store.prepareHomeDirectory(for: p, terminalDefaults: .fallback)
        #expect(mode(url) == M.auto)

        // An explicit mode (the editor save's launch copy) wins over the profile's route.
        try store.prepareHomeDirectory(for: p, terminalDefaults: .fallback, claudePermissionMode: M.bypass)
        #expect(mode(url) == M.bypass)

        // The user picks a mode: kept on every later launch, whatever the route.
        try setMode("acceptEdits", in: url)
        try store.prepareHomeDirectory(for: p, terminalDefaults: .fallback)
        #expect(mode(url) == "acceptEdits")
        p.authMode = .local
        try store.prepareHomeDirectory(for: p, terminalDefaults: .fallback)
        #expect(mode(url) == "acceptEdits")
        // ... even when they later pick auto themselves.
        try setMode(M.auto, in: url)
        try store.prepareHomeDirectory(for: p, terminalDefaults: .fallback)
        #expect(mode(url) == M.auto)
    }

    /// Finding: "Legacy auto permission mode stalls Claude on non-Anthropic
    /// routes". An earlier build seeded auto with no record; kept as the
    /// user's, it stayed auto on a local route, where the classifier can't
    /// run and every Bash action asked.
    @Test("A home from an earlier build: its auto seed follows the route; another mode is the user's")
    func legacyHome() throws {
        for (before, after) in [(M.auto, M.bypass), ("plan", "plan")] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("perm-l-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let store = ProfileStore(rootDir: root)
            let p = Profile(name: "ws", tool: .claude, authMode: .local)
            let claudeDir = store.homeDirectory(for: p).appendingPathComponent(".claude")
            try FileManager.default.createDirectory(at: claudeDir, withIntermediateDirectories: true)
            let url = claudeDir.appendingPathComponent("settings.json")
            try #"{"permissions": {"defaultMode": "\#(before)"}}"#.write(to: url, atomically: true, encoding: .utf8)
            try store.prepareHomeDirectory(for: p, terminalDefaults: .fallback)
            #expect(mode(url) == after)
            if after == M.bypass {
                #expect(settings(url)["skipDangerousModePermissionPrompt"] as? Bool == true)
                #expect(M.readRecord(in: claudeDir) == .some(M.bypass))
                // Recorded as Bromure's: a mode the user picks later stays theirs.
                try setMode("plan", in: url)
                try store.prepareHomeDirectory(for: p, terminalDefaults: .fallback)
                #expect(mode(url) == "plan")
            } else {
                #expect(settings(url)["skipDangerousModePermissionPrompt"] == nil)
                #expect(M.readRecord(in: claudeDir) == .some(nil))
            }
        }
    }

    private func runGuest(spec: String, settingsJSON: String?, record: String?) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("perm-g-\(UUID().uuidString)")
        let guestHome = root.appendingPathComponent("guest-home"), seedIn = root.appendingPathComponent("guest-seed")
        let claudeDir = guestHome.appendingPathComponent(".claude")
        try FileManager.default.createDirectory(at: claudeDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: seedIn, withIntermediateDirectories: true)
        if let settingsJSON {
            try settingsJSON.write(to: claudeDir.appendingPathComponent("settings.json"), atomically: true, encoding: .utf8)
        }
        if let record {
            try record.write(to: claudeDir.appendingPathComponent(M.recordFile), atomically: true, encoding: .utf8)
        }
        try spec.write(to: seedIn.appendingPathComponent("claude-settings.spec.json"), atomically: true, encoding: .utf8)
        let agentd = Self.repo.appendingPathComponent("Sources/AgentCoding/Resources/vm-setup/bromure-agentd.py")
        let py = Process()
        py.executableURL = URL(fileURLWithPath: Self.python)
        py.arguments = ["-I", "-c", """
            import importlib.util, sys, os
            s = importlib.util.spec_from_file_location('agentd', sys.argv[1])
            m = importlib.util.module_from_spec(s); s.loader.exec_module(m)
            m.SEED_DIR = sys.argv[2]; m.HOME_MOUNT = sys.argv[3]; m.HOME = sys.argv[3]
            m._approve_claude_api_key = lambda *a: None; m._preonboard_claude = lambda *a: None
            m.log = lambda *a: None
            os.chown = lambda *a, **k: None
            m._seed_claude_settings()
            """, agentd.path, seedIn.path, guestHome.path]
        py.standardError = FileHandle.nullDevice
        try py.run(); py.waitUntilExit()
        #expect(py.terminationStatus == 0)
        return claudeDir
    }

    @Test("bromure-agentd's twin does the same in the guest",
          .enabled(if: FileManager.default.isExecutableFile(atPath: python)))
    func guestWriter() throws {
        let bypassSpec = #"{"usesClaude": true, "claudePermissionMode": "bypassPermissions"}"#
        let autoSpec = #"{"usesClaude": true, "claudePermissionMode": "auto"}"#

        // Fresh home on a custom server: bypass, pre-accepted, recorded.
        var dir = try runGuest(spec: bypassSpec, settingsJSON: nil, record: nil)
        var url = dir.appendingPathComponent("settings.json")
        #expect(mode(url) == M.bypass)
        #expect(settings(url)["skipDangerousModePermissionPrompt"] as? Bool == true)
        #expect(M.readRecord(in: dir) == .some(M.bypass))
        // The host reads what the guest wrote, and the reverse.
        #expect(settings(dir.appendingPathComponent(M.recordFile))["mode"] as? String == M.bypass)

        // Ours, route back to Anthropic: auto.
        dir = try runGuest(spec: autoSpec, settingsJSON: #"{"permissions": {"defaultMode": "bypassPermissions"}}"#,
                           record: #"{"mode": "bypassPermissions"}"#)
        #expect(mode(dir.appendingPathComponent("settings.json")) == M.auto)

        // Legacy auto, no record: an earlier build's seed, so it follows the route.
        dir = try runGuest(spec: bypassSpec, settingsJSON: #"{"permissions": {"defaultMode": "auto"}}"#, record: nil)
        url = dir.appendingPathComponent("settings.json")
        #expect(mode(url) == M.bypass)
        #expect(settings(url)["skipDangerousModePermissionPrompt"] as? Bool == true)
        #expect(M.readRecord(in: dir) == .some(M.bypass))
        // Another legacy mode, no record: the user's.
        dir = try runGuest(spec: bypassSpec, settingsJSON: #"{"permissions": {"defaultMode": "plan"}}"#, record: nil)
        url = dir.appendingPathComponent("settings.json")
        #expect(mode(url) == "plan")
        #expect(M.readRecord(in: dir) == .some(nil))

        // The user's mode: kept, recorded as theirs, no pre-accept added.
        dir = try runGuest(spec: bypassSpec, settingsJSON: #"{"permissions": {"defaultMode": "acceptEdits"}}"#,
                           record: #"{"mode": "auto"}"#)
        url = dir.appendingPathComponent("settings.json")
        #expect(mode(url) == "acceptEdits")
        #expect(settings(url)["skipDangerousModePermissionPrompt"] == nil)
        #expect(M.readRecord(in: dir) == .some(nil))
        dir = try runGuest(spec: bypassSpec, settingsJSON: #"{"permissions": {"defaultMode": "auto"}}"#,
                           record: #"{"mode": null}"#)
        #expect(mode(dir.appendingPathComponent("settings.json")) == M.auto)

        // A spec from before the field: auto.
        dir = try runGuest(spec: #"{"usesClaude": true}"#, settingsJSON: nil, record: nil)
        #expect(mode(dir.appendingPathComponent("settings.json")) == M.auto)
    }

    @Test("The seed spec carries the route's mode")
    func seedSpec() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("perm-s-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProfileStore(rootDir: root)
        for (auth, want) in [(Profile.AuthMode.local, M.bypass), (.subscription, M.auto)] {
            let p = Profile(name: "ws", tool: .claude, authMode: auth)
            let seed = root.appendingPathComponent("seed-\(auth.rawValue)")
            try FileManager.default.createDirectory(at: seed, withIntermediateDirectories: true)
            try store.writeHomeSeedFiles(for: p, into: seed, terminalDefaults: .fallback)
            try store.finalizeHomeSeed(for: p, seedDir: seed, anthropicEnvKey: nil, bedrockBearerFake: nil)
            let spec = settings(seed.appendingPathComponent("claude-settings.spec.json"))
            #expect(spec["claudePermissionMode"] as? String == want)
        }
    }
}
