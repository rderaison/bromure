import Foundation

/// Bromure's entries in the user's Hermes settings. Hermes runs every chat
/// in one background gateway, which takes hooks and MCP servers only from
/// its `config.yaml` -- no launch flag reaches it. So they go in there, set
/// with Hermes's own `hermes config`, one key each: the user's hooks and
/// servers stay as they are, and `bromure-sidecar hermes-cleanup` takes ours
/// out again.
enum HermesSetup {
    static let servers = ["delegation", "display", "browser"]

    struct Tab: Equatable {
        var pane: String
        /// The pane with its tmux server's pid: pane ids start again with it.
        var key: String
    }

    static func isPane(_ s: String) -> Bool {
        s.hasPrefix("%") && s.count > 1 && s.dropFirst().allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// Hermes notes each terminal's chat in `terminal-sessions/tty-<its
    /// tty>` (for `hermes -c`). The newest note naming the session, on a tty
    /// that is one of our panes, is its tab.
    static func tab(session: String, home: String, panes: String) -> Tab? {
        var best: (tab: Tab, at: Double)?
        for line in panes.split(separator: "\n") {
            let f = line.split(separator: " ").map(String.init)
            guard f.count == 3, f[0].hasPrefix("/dev/"), HermesSetup.isPane(f[1]) else { continue }
            let file = home + "/terminal-sessions/tty-" + f[0].dropFirst().replacingOccurrences(of: "/", with: "-")
            guard let d = FileManager.default.contents(atPath: file),
                  let note = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
                  note["session_id"] as? String == session else { continue }
            let at = (note["ts"] as? NSNumber)?.doubleValue ?? 0
            if best == nil || at > best!.at { best = (Tab(pane: f[1], key: "\(f[1]) \(f[2])"), at) }
        }
        return best?.tab
    }

    /// One `hermes config` change.
    enum Change: Equatable { case set(String, String), unset(String) }

    static func hookCommand(_ exe: String) -> String { "\(shellQuote(exe)) __hook-hermes" }
    private static func isOurHook(_ h: Any) -> Bool {
        ((h as? [String: Any])?["command"] as? String)?.hasSuffix(" __hook-hermes") == true
    }
    private static func isOurServer(_ s: Any?) -> Bool {
        ((s as? [String: Any])?["args"] as? [Any])?.first as? String == "__mcp-hermes"
    }

    /// What brings Hermes's settings (as `hermes config get` reads them) to
    /// having our entries -- or, `exe` nil, to having none -- and the servers
    /// that are ours (`test`: HostEnvironment.testKeys, set). A server of the user's that has our name stays.
    static func plan(servers have: [String: Any], hooks: [String: Any], exe: String?,
                     test: [String: String] = [:]) -> (changes: [Change], servers: [String]) {
        func json(_ v: Any) -> String {
            String(decoding: (try? JSONSerialization.data(withJSONObject: v, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data(), as: UTF8.self)
        }
        func same(_ a: Any, _ b: Any) -> Bool { (a as? NSObject)?.isEqual(b) == true }
        var changes: [Change] = [], ours: [String] = []
        for name in servers {
            let now = have[name]
            guard let exe else {
                if isOurServer(now) { changes.append(.unset("mcp_servers.\(name)")) }
                continue
            }
            if now != nil, !(now is NSNull), !isOurServer(now) { continue }
            ours.append(name)
            var want: [String: Any] = ["command": exe, "args": ["__mcp-hermes", name]]
            if !test.isEmpty { want["env"] = test }   // Hermes hands its servers a filtered environment
            if !same(now ?? [:], want) { changes.append(.set("mcp_servers.\(name)", json(want))) }
        }
        let events = Set(Self.events)
        for event in events.union(hooks.keys).sorted() {
            guard let list = hooks[event] as? [Any] ?? (hooks[event] == nil || hooks[event] is NSNull ? [] : nil) else { continue }
            var want = list.filter { !isOurHook($0) }
            if let exe, events.contains(event) { want.append(["command": hookCommand(exe), "timeout": 20] as [String: Any]) }
            if same(list, want) { continue }
            changes.append(want.isEmpty ? .unset("hooks.\(event)") : .set("hooks.\(event)", json(want)))
        }
        return (changes, ours)
    }

    /// Hermes's list of the hooks the user approved, with ours in it (`exe`
    /// nil: without). Only ours: `--accept-hooks` would approve all of them.
    static func approvals(_ list: [String: Any], exe: String?, now: Date = Date()) -> [String: Any]? {
        var out = list
        let had = list["approvals"] as? [Any] ?? []
        var rows = had.filter { exe == nil ? !isOurHook($0) : true }
        if let exe {
            let command = hookCommand(exe)
            rows.removeAll { isOurHook($0) && ($0 as? [String: Any])?["command"] as? String != command }
            let have = Set(rows.compactMap { $0 as? [String: Any] }.filter { $0["command"] as? String == command }.compactMap { $0["event"] as? String })
            let at = ISO8601DateFormatter().string(from: now)
            rows += events.filter { !have.contains($0) }.map { ["event": $0, "command": command, "approved_at": at] }
        }
        if (rows as NSArray).isEqual(had) { return nil }
        out["approvals"] = rows
        return out
    }
}

enum HermesMCP {
    static let tabKey = "_bromure_tab"

    /// The arguments of a call to one of our servers, with its tab; nil for
    /// any other tool. A tab the agent wrote itself is always replaced.
    static func tagged(tool: String, args: Any?, tab: String, servers: [String]) -> [String: Any]? {
        guard servers.contains(where: { tool.hasPrefix("mcp__\($0)__") }) else { return nil }
        var a = args as? [String: Any] ?? [:]
        a[tabKey] = tab
        return a
    }

    /// The tab a line is for ("" for none), and the line without it.
    static func untagged(_ line: Data) -> (tab: String, line: Data) {
        guard var msg = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              msg["method"] as? String == "tools/call",
              var params = msg["params"] as? [String: Any], var args = params["arguments"] as? [String: Any],
              let tab = args.removeValue(forKey: tabKey) else { return ("", line) }
        params["arguments"] = args
        msg["params"] = params
        let f = (tab as? String ?? "").split(separator: " ")
        let ok = f.count == 2 && HermesSetup.isPane(String(f[0])) && Int(f[1]) != nil
        let out = (try? JSONSerialization.data(withJSONObject: msg, options: [.withoutEscapingSlashes])) ?? line
        return (ok ? tab as! String : "", out)
    }
}
