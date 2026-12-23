import Foundation

/// Bromure's hooks and MCP servers in one run of Muse Code.
enum MuseSettings {
    /// Muse's hooks and MCP servers as settings for this run (`-c`), so the
    /// user's files are never touched. A run's hooks for an event replace the
    /// saved ones: the user's go in with ours. A server of theirs with the
    /// same name is kept instead of ours.
    /// `test`: an isolated test instance's `HostEnvironment.testKeys`.
    static func flags(settings: [String: Any], exe: String, pane: String, test: [String: String] = [:]) -> [String] {
        func json(_ v: Any) -> String {
            let d = (try? JSONSerialization.data(withJSONObject: v, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
            return String(decoding: d, as: UTF8.self)
        }
        let prefix = test.isEmpty ? "" : "/usr/bin/env " + test.sorted { $0.key < $1.key }.map { "\($0.key)=\(shellQuote($0.value)) " }.joined()
        let hooks = settings["hooks"] as? [String: Any] ?? [:]
        let servers = settings["mcpServers"] as? [String: Any] ?? [:]
        // Muse takes an `env` value only as a reference to a variable that's set.
        let env = Dictionary(uniqueKeysWithValues: (test.keys + (pane.isEmpty ? [] : ["TMUX_PANE"])).map { ($0, "${\($0)}") })
        var out: [String] = []
        for (event, _) in events {
            // Muse hands hooks a scrubbed environment: the tab goes along.
            let ours: [String: Any] = ["hooks": [["type": "command",
                                                  "command": "\(prefix)\(shellQuote(exe)) __hook-muse \(event) \(shellQuote(pane))"]]]
            out += ["-c", "hooks.\(event)=" + json((hooks[event] as? [Any] ?? []) + [ours])]
        }
        for name in ["delegation", "display", "browser"] where servers[name] == nil {
            out += ["-c", "mcpServers.\(name)=" + json(["command": exe, "args": ["__mcp-\(name)"],
                                                        "env": env] as [String: Any])]
        }
        return out
    }
}
