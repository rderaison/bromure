import Foundation
import Testing
@testable import bromure_ac

@Suite("Muse Code")
struct MuseCodeTests {

    // MARK: Plugin

    @Test("The plugin's manifest names one hook per event, each with a script of its own")
    func pluginManifest() throws {
        let files = Profile.musePluginFiles
        let text = try #require(files[".muse-plugin/plugin.json"])
        let manifest = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        #expect(manifest["schemaVersion"] as? Int == 1)
        #expect(manifest["name"] as? String == Profile.musePluginName)
        let compat = try #require(manifest["compat"] as? [String: Any])
        #expect(compat["manifestDir"] as? String == ".muse-plugin")
        let caps = try #require(manifest["capabilities"] as? [String: Any])
        let hooks = try #require(caps["hooks"] as? [[String: Any]])
        #expect(hooks.count == Profile.museHookEvents.count)
        var sources = Set<String>()
        for hook in hooks {
            let id = try #require(hook["id"] as? String)
            #expect(id.allSatisfy { $0.isLowercase || $0 == "-" }, "hook id \(id)")
            let argv = try #require(hook["command"] as? [String])
            #expect(argv.count == 2 && argv[0] == "sh")
            // Muse refuses two hook ids sharing a source file.
            #expect(sources.insert(argv[1]).inserted)
            let script = try #require(files[argv[1]], "no file for \(argv[1])")
            let event = try #require(hook["event"] as? String)
            #expect(script.contains("\(Profile.museHookGuestPath) \(event)\n"))
        }
        #expect(Profile.museHookID("UserPromptSubmit") == "user-prompt-submit")
        #expect(Profile.museHookID("Stop") == "stop")
    }

    // MARK: Hook script

    /// Runs the hook for each event JSON in `events`, with `home` as its
    /// home, and returns the mirrored transcript's lines.
    private func runHook(_ events: [[String: Any]], home: URL) throws -> [[String: Any]] {
        let script = Profile.museHookScript.replacingOccurrences(
            of: "HOME = pwd.getpwuid(os.getuid()).pw_dir", with: "HOME = \(String(reflecting: home.path))")
        let path = home.appendingPathComponent("muse-hook.py")
        try script.write(to: path, atomically: true, encoding: .utf8)
        for event in events {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            p.arguments = ["-I", path.path, event["hook_event_name"] as? String ?? ""]
            p.environment = ["PATH": "/usr/bin:/bin"]   // no TMUX_PANE: no status report
            let input = Pipe(), output = Pipe()
            p.standardInput = input
            p.standardOutput = output
            try p.run()
            input.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: event))
            try input.fileHandleForWriting.close()
            p.waitUntilExit()
            let out = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            #expect(p.terminationStatus == 0)
            #expect(out.trimmingCharacters(in: .whitespacesAndNewlines) == "{}")
        }
        let file = home.appendingPathComponent(".bromure/muse-transcripts/-work-app/s-1.jsonl")
        let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        return text.split(separator: "\n").compactMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        }
    }

    @Test("The hook mirrors a turn in Claude Code's JSONL shape, which the transcript reader shows")
    func mirrorsTurn() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("muse-hook-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let base: [String: Any] = ["session_id": "s-1", "cwd": "/work/app",
                                   "transcript_path": "/x/session.jsonl"]
        let lines = try runHook([
            base.merging(["hook_event_name": "SessionStart"]) { $1 },
            base.merging(["hook_event_name": "UserPromptSubmit", "prompt": "List the files"]) { $1 },
            base.merging(["hook_event_name": "PreToolUse", "tool_name": "bash",
                          "tool_input": ["command": "ls"], "tool_use_id": "call-1"]) { $1 },
            base.merging(["hook_event_name": "PostToolUse", "tool_name": "bash",
                          "tool_input": ["command": "ls"], "tool_use_id": "call-1",
                          "tool_response": ["stdout": "a.txt\nb.txt"]]) { $1 },
            base.merging(["hook_event_name": "Stop", "last_assistant_message": "Two files."]) { $1 },
        ], home: home)
        #expect(lines.map { $0["type"] as? String } == ["user", "assistant", "user", "assistant"])
        #expect(Set(lines.compactMap { $0["uuid"] as? String }).count == 4)

        let data = Data(lines.map { String(decoding: try! JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
            .joined(separator: "\n").utf8)
        let items = AgentTranscript.parse(data, agent: "muse")
        #expect(!items.isEmpty)
        let dump = items.map { String(describing: $0) }.joined(separator: "\n")
        #expect(dump.contains("List the files"))
        #expect(dump.contains("a.txt"))
        #expect(dump.contains("Two files."))
    }

    /// The same cases as Bromure Sidecar's (Swift and Go): a subagent's
    /// events come with its parent's session id.
    @Test("The chat and the status leave a subagent's events out, unless it waits on the user")
    func hookFixture() throws {
        let f = try MuseHookFixture.load()
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("muse-hook-\(UUID().uuidString)")
        let dir = home.appendingPathComponent(".bromure")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let script = Profile.museHookScript.replacingOccurrences(
            of: "HOME = pwd.getpwuid(os.getuid()).pw_dir", with: "HOME = \(String(reflecting: home.path))")
        let path = home.appendingPathComponent("muse-hook.py")
        try script.write(to: path, atomically: true, encoding: .utf8)
        try "echo \"$1 $2\" >> '\(home.path)/signals'\n".write(to: dir.appendingPathComponent("agent-status.sh"), atomically: true, encoding: .utf8)
        func lines(_ file: String) -> [String] {
            ((try? String(contentsOf: home.appendingPathComponent(file), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }
        for c in f.cases {
            let sid = try #require(c.event["session_id"] as? String)
            let mirror = ".bromure/muse-transcripts/\(f.folder)/\(sid).jsonl"
            let before = (lines(mirror).count, lines("signals").count)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            p.arguments = ["-I", path.path, c.event["hook_event_name"] as? String ?? ""]
            p.environment = ["PATH": "/usr/bin:/bin", "TMUX_PANE": "%7"].merging(c.env) { $1 }
            let input = Pipe()
            p.standardInput = input
            p.standardOutput = FileHandle.nullDevice
            try p.run()
            try input.fileHandleForWriting.write(contentsOf: JSONSerialization.data(withJSONObject: c.event))
            try input.fileHandleForWriting.close()
            p.waitUntilExit()
            let new = try lines(mirror).dropFirst(before.0).map {
                (try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])?["message"] as? NSDictionary
            }
            #expect(new as NSArray == c.messages, "\(c.name)")
            #expect(Array(lines("signals").dropFirst(before.1)) == (c.signal.map { ["\($0) %7"] } ?? []), "\(c.name)")
        }
    }

    @Test("A session id that isn't a plain name writes nothing")
    func rejectsOddSessionID() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("muse-hook-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        _ = try runHook([["hook_event_name": "UserPromptSubmit", "session_id": "../../etc",
                          "cwd": "/work/app", "prompt": "x"]], home: home)
        let root = home.appendingPathComponent(".bromure/muse-transcripts")
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    // MARK: Models

    @Test("Muse runs Meta's models only: no other provider, server or on-device model")
    func metaOnly() {
        #expect(ModelAgent.muse.nativeCloudProvider == .meta)
        #expect(!ModelAgent.muse.runsOtherProviders)
        #expect(ModelProvider.meta.canRoute(.muse, native: .meta))
        for p in ModelProvider.allCases where p != .meta {
            #expect(!p.canRoute(.muse, native: .meta), "\(p)")
        }
        // Meta's API is OpenAI-compatible: other agents may use a Meta key.
        #expect(ModelProvider.meta.canRoute(.codex, native: .openai))
        #expect(ModelProvider.meta.openAICompatibleBase == MuseCode.apiBase)

        var s = ModelSettings()
        s.tiers[.medium] = ModelRef(source: .localServer, modelID: "qwen")
        #expect(Profile.modelRef(for: .muse, in: s) == nil)
        #expect(Profile.modelRef(for: .codex, in: s)?.modelID == "qwen")
    }

    @Test("An API key is exported as META_API_KEY, as a stand-in")
    func apiKeyEnv() {
        var p = Profile(name: "m", tool: .muse, authMode: .token)
        p.apiKey = "real-meta-key"
        let plan = p.makeTokenPlan(salt: Data("s".utf8))
        let lines = SessionDisk.apiKeyEnvLines(profile: p, tokenPlan: plan, registrationMode: false)
        let line = lines.first { $0.hasPrefix("export META_API_KEY=") }
        #expect(line != nil)
        #expect(line?.contains("real-meta-key") == false)
        #expect(line?.contains("meta-brm-") == true)
    }

    @Test("A Muse session resumes its own conversation by id")
    @MainActor func resumeByID() {
        let uuid = "01a284d2-7780-7992-8a9a-9b9c52f2bf0d"   // a Muse session id
        var s = AgentSession(profileID: UUID(), tool: .muse, title: "t")
        #expect(AgentSessionEngine.resumeFlags(for: s) == "resume --last")
        #expect(AgentSessionEngine.resumeFlags(for: s, sharedFolder: true) == "")
        s.agentTranscriptID = uuid
        #expect(AgentSessionEngine.resumeFlags(for: s) == "resume \(uuid)")
        #expect(AgentSessionEngine.resumeFlags(for: s, sharedFolder: true) == "resume \(uuid)")
        // The probe reads the id off the mirror the hook pinned.
        #expect(AgentSessionEngine.parseProbe("2\tmuse\t\(uuid)\tTitle").first?.transcriptID == uuid)
    }

    /// Runs `filter` (a shell pipeline) on `input`; its output, trimmed.
    private func shell(_ filter: String, _ input: String) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", filter]
        let i = Pipe(), o = Pipe()
        p.standardInput = i
        p.standardOutput = o
        try p.run()
        i.fileHandleForWriting.write(Data(input.utf8))
        try i.fileHandleForWriting.close()
        p.waitUntilExit()
        return String(decoding: o.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @Test("A tab running Muse counts as an agent's (its launcher execs muse-bin-<version>)")
    func seenRunning() throws {
        // A tab the session launched, as `ps -t <tty> -o args=` lists it.
        let ps = "-bash\n/home/ubuntu/.local/bin/muse-bin-1.5.0-R11039.1 resume --last\n"
        #expect(try shell(AgentPaneProbe.agentFilter, ps) == "muse")
        #expect(try shell("grep -E -o -m1 '\(AgentSessionEngine.agentNames)' | head -1", ps) == "muse")
    }

    @Test("Sessions resume with `muse resume --last`; instructions open the first message")
    @MainActor func launchFlags() {
        #expect(Profile.Tool.muse.resumeFlags == "resume --last")
        #expect(AgentSessionEngine.instructionFlags(tool: .muse, text: "x", path: "/p", resuming: false) == "")
        #expect(AgentLabel.agentKind(forLabel: "muse") == "muse")
        #expect(AgentLabel.agentKind(forLabel: "Fix the build (muse)") == "muse")
    }

    @Test("Muse and Meta are offered only by a host that lists them, and on a Sidecar machine by its own list")
    func hostOffer() {
        let old = HostOffer(state: [:])
        #expect(!old.has(.muse) && !old.has(.meta))
        #expect(old.has(.hermes) && old.has(.claude) && old.has(.nous))
        #expect(old.tools() == Profile.Tool.allCases.filter { $0 != .muse })
        let mac = UUID(), pc = UUID(), vm = UUID()
        func machine(_ id: UUID, _ agents: [String]?) -> [String: Any] {
            var w: [String: Any] = ["id": id.uuidString, "hostKind": "agent-host"]
            w["agents"] = agents
            return w
        }
        let new = HostOffer(state: ["agents": Profile.Tool.allCases.map(\.rawValue),
                                    "modelProviders": ModelProvider.allCases.map(\.rawValue)],
                            machines: HostOffer.machines([machine(mac, nil), machine(pc, ["claude", "hermes", "muse"]),
                                                          ["id": vm.uuidString, "agents": ["claude"]]]))
        #expect(new.has(.muse, on: vm) && new.has(.meta))
        #expect(!new.has(.muse, on: mac) && !new.has(.hermes, on: mac) && new.has(.codex, on: mac), "an older Sidecar")
        #expect(new.tools(on: pc) == [.claude, .hermes, .muse])
        // Its settings offer what it runs, not all the host knows.
        #expect(new.at(pc).tools() == [.claude, .hermes, .muse] && new.at(vm).tools() == Profile.Tool.allCases)
        let oldHost = HostOffer(state: [:], machines: [pc: ["claude", "muse"]])
        #expect(!oldHost.has(.muse, on: pc), "this host would refuse it")
        #expect(HostOffer.everything.tools() == Profile.Tool.allCases)
    }
}
