import Foundation
import Testing
@testable import bromure_ac

// The Sidecar has these from the app's Profile, which its files can't see here.
extension HermesSetup { static let events = Profile.hermesHookEvents }
extension MuseSettings { static let events = Profile.museHookEvents }

/// Muse Code and Hermes on a plain Mac (Bromure Sidecar).
@Suite("Sidecar: Muse Code and Hermes")
struct SidecarAgentsTests {
    private let exe = "/tmp/a b/bromure-sidecar"

    private func tempDir() throws -> URL {
        let d = testTemp.appendingPathComponent("sidecar-agents-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    private func object(_ s: some StringProtocol) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any])
    }

    // MARK: Muse Code

    @Test("Muse's events become the chat and the status as the fixture says")
    func museMirror() throws {
        let f = try MuseHookFixture.load()
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        var seen = 0
        for c in f.cases {
            let name = try #require(c.event["hook_event_name"] as? String)
            let sid = try #require(c.event["session_id"] as? String), cwd = try #require(c.event["cwd"] as? String)
            let follows = MuseMirror.follows(name, c.event, env: c.env)
            let signal = follows ? Profile.museHookEvents.first { $0.event == name }?.signal : nil
            #expect((signal?.isEmpty == true ? nil : signal) == c.signal, "\(c.name)")
            guard follows else { #expect(c.messages.count == 0, "\(c.name)"); continue }
            let path = try #require(MuseMirror.append(event: name, c.event, session: sid, cwd: cwd, root: root))
            #expect(path == root.appendingPathComponent("\(f.folder)/\(sid).jsonl").path)
            let lines = try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n")
            let new = try lines[seen...].map { try object($0)["message"] as? NSDictionary }
            #expect(new as NSArray == c.messages, "\(c.name)")
            seen = lines.count
        }
    }

    private func flags(_ settings: [String: Any], test: [String: String] = [:]) throws -> [String: Any] {
        let f = MuseSettings.flags(settings: settings, exe: exe, pane: "%7", test: test)
        var out: [String: Any] = [:]
        for i in stride(from: 0, to: f.count, by: 2) {
            #expect(f[i] == "-c")
            let kv = f[i + 1].split(separator: "=", maxSplits: 1)
            out[String(kv[0])] = try JSONSerialization.jsonObject(with: Data(kv[1].utf8))
        }
        return out
    }

    @Test("A Muse run gets our hooks beside the user's own, and our servers but for names already taken")
    func museFlags() throws {
        let mine: [String: Any] = ["hooks": [["type": "command", "command": "say done"]]]
        let f = try flags(["hooks": ["Stop": [mine]], "mcpServers": ["browser": ["command": "mine"]]])
        let stop = try #require(f["hooks.Stop"] as? [[String: Any]])
        #expect(stop.count == 2 && stop[0] as NSDictionary == mine as NSDictionary)
        let ours = try #require((stop[1]["hooks"] as? [[String: Any]])?.first?["command"] as? String)
        #expect(ours == "\(shellQuote(exe)) __hook-muse Stop \(shellQuote("%7"))")
        #expect(f.keys.filter { $0.hasPrefix("hooks.") }.count == Profile.museHookEvents.count)
        #expect(f["mcpServers.browser"] == nil)
        let server = try #require(f["mcpServers.delegation"] as? [String: Any])
        #expect(server["command"] as? String == exe && server["args"] as? [String] == ["__mcp-delegation"])
        // Muse refuses a literal value: only a reference to a variable that's set.
        #expect(server["env"] as? [String: String] == ["TMUX_PANE": "${TMUX_PANE}"])
    }

    // MARK: Hermes's settings

    private func run(_ changes: [HermesSetup.Change], on servers: inout [String: Any], _ hooks: inout [String: Any]) throws {
        for c in changes {
            let (key, value): (String, Any?)
            switch c {
            case .set(let k, let v): (key, value) = (k, try JSONSerialization.jsonObject(with: Data(v.utf8), options: .fragmentsAllowed))
            case .unset(let k): (key, value) = (k, nil)
            }
            let p = key.split(separator: ".", maxSplits: 1).map(String.init)
            if p[0] == "mcp_servers" { servers[p[1]] = value } else { #expect(p[0] == "hooks"); hooks[p[1]] = value }
        }
    }

    @Test("Hermes's settings get our entries once, follow the app when it moves, and lose only ours")
    func hermesPlan() throws {
        let userHook: [String: Any] = ["command": "say hi", "timeout": 5]
        let userServers: [String: Any] = ["display": ["command": "mine"], "github": ["command": "gh-mcp"]]
        let userHooks: [String: Any] = ["on_session_end": [userHook], "on_session_reset": [userHook]]
        var servers = userServers, hooks = userHooks
        let first = HermesSetup.plan(servers: servers, hooks: hooks, exe: exe)
        #expect(first.servers == ["delegation", "browser"], "a server of the user's own with our name stays")
        try run(first.changes, on: &servers, &hooks)
        #expect(servers["display"] as? NSDictionary == ["command": "mine"])
        #expect((servers["browser"] as? [String: Any])?["args"] as? [String] == ["__mcp-hermes", "browser"])
        #expect((hooks["on_session_end"] as? [[String: Any]])?.map { $0["command"] as? String } == ["say hi", "\(shellQuote(exe)) __hook-hermes"])
        #expect(Profile.hermesHookEvents.allSatisfy { hooks[$0] != nil })
        #expect(HermesSetup.plan(servers: servers, hooks: hooks, exe: exe).changes.isEmpty, "nothing to do twice")

        try run(HermesSetup.plan(servers: servers, hooks: hooks, exe: "/new/bromure-sidecar").changes, on: &servers, &hooks)
        #expect((servers["browser"] as? [String: Any])?["command"] as? String == "/new/bromure-sidecar")
        #expect((hooks["on_session_end"] as? [Any])?.count == 2)

        try run(HermesSetup.plan(servers: servers, hooks: hooks, exe: nil).changes, on: &servers, &hooks)
        #expect(servers as NSDictionary == userServers as NSDictionary)
        #expect(hooks as NSDictionary == userHooks as NSDictionary)
    }

    @Test("Hermes's approvals list gains our hooks, and only ours leave it")
    func hermesApprovals() throws {
        let theirs: [String: Any] = ["event": "on_session_end", "command": "say hi", "approved_at": "x"]
        let on = try #require(HermesSetup.approvals(["approvals": [theirs], "v": 1], exe: exe))
        #expect((on["approvals"] as? [Any])?.count == 1 + Profile.hermesHookEvents.count && on["v"] as? Int == 1)
        #expect(HermesSetup.approvals(on, exe: exe) == nil)
        let moved = try #require(HermesSetup.approvals(on, exe: "/new"))
        #expect((moved["approvals"] as? [Any])?.count == 1 + Profile.hermesHookEvents.count)
        let off = try #require(HermesSetup.approvals(moved, exe: nil))
        #expect(off["approvals"] as? NSArray == [theirs] as NSArray)
        #expect(HermesSetup.approvals(["approvals": [theirs]], exe: nil) == nil)
    }

    /// The Windows Sidecar embeds the hook (sidecar/internal/hermes).
    @Test("The Windows Sidecar's copy of Hermes's hook is this one")
    func hermesScriptCopy() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let copy = try String(contentsOf: root.appendingPathComponent("sidecar/internal/hermes/hermes-hook.py"), encoding: .utf8)
        #expect(copy == Profile.hermesHookScript)
    }

    @Test("A Hermes chat's tab is the pane whose terminal noted it last")
    func hermesTab() throws {
        let home = try tempDir()
        defer { try? FileManager.default.removeItem(at: home) }
        let dir = home.appendingPathComponent("terminal-sessions")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (tty, sid, ts) in [("dev-ttys003", "local-a", 10.0), ("dev-ttys004", "local-a", 20), ("dev-ttys005", "local-b", 5), ("dev-ttys009", "local-c", 5)] {
            try JSONSerialization.data(withJSONObject: ["session_id": sid, "ts": ts]).write(to: dir.appendingPathComponent("tty-\(tty)"))
        }
        let panes = "/dev/ttys003 %1 88\n/dev/ttys004 %2 88\n/dev/ttys005 %3 88\nnot-a-tty %4 88\n"
        func tab(_ s: String) -> HermesSetup.Tab? { HermesSetup.tab(session: s, home: home.path, panes: panes) }
        #expect(tab("local-a") == .init(pane: "%2", key: "%2 88"))
        #expect(tab("local-b")?.pane == "%3")
        #expect(tab("local-c") == nil, "the user's own terminal, not a tab of ours")
        #expect(tab("20261223_101746_e4358c") == nil, "a subagent's chat")
    }

    @Test("A Hermes tool call carries its tab to our servers, whatever the agent wrote")
    func hermesTag() throws {
        let k = HermesMCP.tabKey
        let a = try #require(HermesMCP.tagged(tool: "mcp__display__show_media", args: ["path": "/x", k: "%9 1"], tab: "%2 88", servers: ["display"]))
        #expect(a as NSDictionary == ["path": "/x", k: "%2 88"])
        #expect(HermesMCP.tagged(tool: "mcp__browser__open", args: [:], tab: "%2 88", servers: ["display"]) == nil, "the user's own server")
        #expect(HermesMCP.tagged(tool: "terminal", args: [:], tab: "%2 88", servers: ["display"]) == nil)
        func line(_ args: [String: Any], _ method: String = "tools/call") throws -> Data {
            try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 4, "method": method, "params": ["name": "show_media", "arguments": args]])
        }
        let u = HermesMCP.untagged(try line(["path": "/x", k: "%2 88"]))
        #expect(u.tab == "%2 88")
        #expect(((try object(String(decoding: u.line, as: UTF8.self))["params"] as? [String: Any])?["arguments"] as? NSDictionary) == ["path": "/x"])
        #expect(HermesMCP.untagged(try line(["path": "/x"])).tab == "")
        for bad in ["", "%2", "%2 88 1", "; rm 88", "%x 88"] {
            let r = HermesMCP.untagged(try line([k: bad]))
            #expect(r.tab == "" && !String(decoding: r.line, as: UTF8.self).contains(k), "\(bad)")
        }
    }
}

/// Tests/Fixtures/protocol/muse-hook.json.
struct MuseHookFixture {
    struct Case { var name: String, env: [String: String], event: [String: Any], messages: NSArray, signal: String? }
    var folder: String, cases: [Case]

    static func load() throws -> MuseHookFixture {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Fixtures/protocol/muse-hook.json")
        let d = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        return MuseHookFixture(folder: try #require(d["folder"] as? String), cases: try #require(d["cases"] as? [[String: Any]]).map {
            Case(name: $0["name"] as? String ?? "", env: $0["env"] as? [String: String] ?? [:], event: $0["event"] as? [String: Any] ?? [:],
                 messages: $0["messages"] as? NSArray ?? [], signal: $0["signal"] as? String)
        })
    }
}
