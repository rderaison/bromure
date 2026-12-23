import Foundation

/// `bromure-sidecar __run <muse|hermes> …`: starts an agent whose Bromure
/// hooks and MCP servers can't be written as fixed launch flags. Runs in the
/// session's tab, in the user's shell, and becomes the agent.
enum AgentRun {
    static func run(_ args: [String]) -> Int32 {
        guard let tool = args.first else { return 2 }
        let rest = Array(args.dropFirst())
        var argv = [tool]
        switch tool {
        case "muse":
            let env = ProcessInfo.processInfo.environment
            argv += MuseSettings.flags(
                settings: museSettings(env), exe: AgentHostPaths.stableExecutable,
                pane: env["TMUX_PANE"] ?? "",
                test: env.filter { HostEnvironment.testKeys.contains($0.key) })
        case "hermes":
            HermesSetup.apply(exe: AgentHostPaths.stableExecutable)
        default:
            return 2
        }
        argv += rest
        var c: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) }
        c.append(nil)
        execvp(tool, &c)
        FileHandle.standardError.write(Data("\(tool): \(String(cString: strerror(errno)))\n".utf8))
        return 127
    }

    // MARK: Muse Code

    /// The user's own Muse settings (its `hooks` and `mcpServers`).
    static func museSettings(_ env: [String: String]) -> [String: Any] {
        let config = env["XDG_CONFIG_HOME"].flatMap { $0.hasPrefix("/") ? $0 : nil } ?? (env["HOME"] ?? NSHomeDirectory()) + "/.config"
        guard let d = FileManager.default.contents(atPath: config + "/muse/settings.json") else { return [:] }
        return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] ?? [:]
    }
}

extension MuseSettings {
    static let events = Profile.museHookEvents
}

/// `bromure-sidecar __hook-muse <event> <pane>` and `__hook-hermes`: the
/// status and transcript hooks of the agents that aren't Claude.
enum AgentHooks {
    /// Muse Code: its events follow Claude's names and payloads. The hook
    /// also keeps the conversation, in Claude's format, for the chat view.
    static func muse(_ args: [String]) -> Int32 {
        defer { print("{}") }
        let input = FileHandle.standardInput.readDataToEndOfFile()
        guard let event = (try? JSONSerialization.jsonObject(with: input)) as? [String: Any] else { return 0 }
        let name = event["hook_event_name"] as? String ?? args.first ?? ""
        let sid = MuseMirror.pick(event, "session_id", "sessionId") as? String ?? ""
        guard TranscriptFile.isSessionID(sid) else { return 0 }
        guard MuseMirror.follows(name, event, env: ProcessInfo.processInfo.environment) else { return 0 }
        let cwd = event["cwd"] as? String ?? FileManager.default.currentDirectoryPath
        let path = MuseMirror.append(event: name, event, session: sid, cwd: cwd,
                                     root: TranscriptFile.museRoot(NSHomeDirectory()))
        let signal = Profile.museHookEvents.first { $0.event == name }?.signal ?? ""
        guard !signal.isEmpty, args.count > 1, HermesSetup.isPane(args[1]) else { return 0 }
        ClaudeHooks.report(pane: args[1], state: signal, notification: event["notification_type"] as? String,
                           transcript: path ?? "", agentSession: sid)
        return 0
    }

    /// Hermes: its turns run in one background gateway for all its chats, so
    /// the tab is found from the session (`HermesSetup.pane`). Only chats in
    /// our tabs are followed: the gateway serves the user's others too.
    static func hermes() -> Int32 {
        var answer: [String: Any] = [:]
        defer { print(String(decoding: (try? JSONSerialization.data(withJSONObject: answer)) ?? Data("{}".utf8), as: UTF8.self)) }
        let input = FileHandle.standardInput.readDataToEndOfFile()
        guard let event = (try? JSONSerialization.jsonObject(with: input)) as? [String: Any],
              let sid = event["session_id"] as? String, TranscriptFile.isSessionID(sid) else { return 0 }
        let home = HermesSetup.home(ProcessInfo.processInfo.environment)
        let tab = HermesSetup.pane(session: sid, home: home)
        // Our MCP servers run in the gateway as well: the call itself says
        // which tab it comes from (HermesMCP takes it out again).
        if event["hook_event_name"] as? String == "pre_tool_call",
           let args = HermesMCP.tagged(tool: event["tool_name"] as? String ?? "", args: event["tool_input"],
                                       tab: tab?.key ?? "", servers: HermesSetup.ourServers(home)) {
            answer = ["action": "modify", "args": args]
        }
        guard let tab, let python = HermesSetup.python(home) else { return 0 }
        var env = ProcessInfo.processInfo.environment
        env["BROMURE_HERMES_MIRROR"] = TranscriptFile.hermesRoot(NSHomeDirectory()).path
        env["HERMES_HOME"] = home
        let r = HostProcess.run(executable: python, args: ["-I", "-c", Profile.hermesHookScript], env: env,
                                stdin: input, timeout: 15)
        guard let line = r.stdout.split(separator: "\n").last,
              let out = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
              let signal = out["signal"] as? String else { return 0 }
        let payload = out["payload"] as? [String: Any] ?? [:]
        ClaudeHooks.report(pane: tab.pane, state: signal, notification: nil,
                           transcript: payload["transcript_path"] as? String ?? "", agentSession: sid)
        return 0
    }
}
