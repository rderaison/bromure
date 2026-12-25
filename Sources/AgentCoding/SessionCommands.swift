import Crypto
import Foundation

/// The Switchboard's launch flags and its brief: what a session engine (macOS
/// or the Linux daemon) types to start one. SwitchboardEngine forwards here.
enum SwitchboardLaunch {
    /// The guest-side MCP config (staged in the meta share by SessionDisk)
    /// and the allow rule that lets its tools run without a prompt each.
    static let launchFlags = "--mcp-config \(SessionDisk.switchboardMCPConfigGuestPath) --allowedTools mcp__switchboard"
    /// What gives `tool` the switchboard MCP at launch: Claude its config
    /// file, Codex `-c` overrides (it has no project-scope config). Grok,
    /// Kimi and omp read it from the folder's project file, which the guest
    /// writes (agentd `_switchboard_mcp_setup`). No spaces inside a flag:
    /// the launcher word-splits them.
    static func launchFlags(for tool: Profile.Tool) -> String {
        switch tool {
        case .claude: return launchFlags
        case .codex:
            // env_vars: Codex filters MCP servers' environment; the shim
            // names its window from TMUX_PANE (see codexMCPConfig).
            return "-c mcp_servers.switchboard.command=\"python3\" "
                + "-c mcp_servers.switchboard.args=[\"\(SessionDisk.switchboardMCPShimGuestPath)\"] "
                + "-c mcp_servers.switchboard.env_vars=[\"TMUX\",\"TMUX_PANE\"] "
                + "-c mcp_servers.switchboard.startup_timeout_sec=\(SessionDisk.builtInMCPStartupTimeoutSec)"
        default: return ""
        }
    }

    /// The shell line that writes the brief into the Switchboard's folder
    /// before its agent starts (AgentSessionEngine.launch). A room's
    /// Switchboard gets the room section on top of the common brief. With
    /// `token`, the session's MCP token goes beside it (SwitchboardToken),
    /// 0600, for the guest's shim to present.
    static func briefCommand(guestFolder: String, roomName: String? = nil, token: String? = nil) -> String {
        let q = "'" + guestFolder.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let text = roomName.map { SwitchboardBrief.text + SwitchboardBrief.roomSection($0) } ?? SwitchboardBrief.text
        let b64 = Data(text.utf8).base64EncodedString()
        // CLAUDE.md for Claude, AGENTS.md for the others (Codex, Kimi, omp):
        // whichever agent runs finds it again after a resume.
        var cmd = "mkdir -p \(q) && echo \(b64) | base64 -d > \(q)/CLAUDE.md && cp \(q)/CLAUDE.md \(q)/AGENTS.md"
        // Hex only (a token can't carry shell syntax); written with umask 077.
        if let token, !token.isEmpty, token.allSatisfy(\.isHexDigit) {
            cmd += " && (umask 077 && printf %s \(token) > \(q)/\(SwitchboardToken.fileName).new"
                + " && mv -f \(q)/\(SwitchboardToken.fileName).new \(q)/\(SwitchboardToken.fileName))"
        }
        return cmd
    }
}

/// The Switchboard's MCP (vsock 5836) answers only its own session: the
/// caller's tmux window has to be the Switchboard's, and it has to present
/// that session's token, which the host writes into the Switchboard's folder
/// at each launch (0600, `.bromure-switchboard-token`; never on a command
/// line or in an environment). The token is HMAC-SHA256(host key, session
/// id): nothing to store, and a token can't be turned into another session's.
///
/// It's still a secret held by the guest's user: it stops an unrelated agent
/// tab that only guesses or claims a window index, not one that goes looking
/// for the file (every agent in the guest runs as the same user).
// TODO: bind the Switchboard's MCP connection host-side to the process in
// its tmux pane, which agentd can vouch for (it knows which pid runs in which
// window); a token readable by the guest's user can't keep out an agent of
// that user that reads it.
enum SwitchboardToken {
    static let fileName = ".bromure-switchboard-token"

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cachedKey: SymmetricKey?
    /// Where the key lives instead of the support folder (tests); setting it
    /// forgets the key in memory.
    nonisolated(unsafe) static var keyFolder: URL? {
        didSet { lock.lock(); cachedKey = nil; lock.unlock() }
    }

    /// This host's key: 32 random bytes, made once, 0600 in its support folder
    /// (macOS Application Support; on Linux the daemon's user's data folder).
    static func key() -> SymmetricKey {
        lock.lock(); defer { lock.unlock() }
        if let k = cachedKey { return k }
        let dir = keyFolder ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BromureAC", isDirectory: true)
        let url = dir.appendingPathComponent("switchboard-token.key")
        if let d = try? Data(contentsOf: url), d.count == 32 {
            cachedKey = SymmetricKey(data: d)
            return cachedKey!
        }
        let k = SymmetricKey(size: .bits256)
        let bytes = k.withUnsafeBytes { Data($0) }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        // Written whole beside it, then linked into place: link() fails when
        // another process made the key first, and then theirs is used.
        let tmp = url.appendingPathExtension("new.\(getpid())")
        _ = FileManager.default.createFile(atPath: tmp.path, contents: bytes, attributes: [.posixPermissions: 0o600])
        _ = link(tmp.path, url.path)
        _ = unlink(tmp.path)
        if let d = try? Data(contentsOf: url), d.count == 32 { cachedKey = SymmetricKey(data: d) } else { cachedKey = k }
        return cachedKey!
    }

    /// The Switchboard session's token (hex).
    static func token(for sessionID: UUID) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: Data(sessionID.uuidString.uppercased().utf8), using: key())
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    /// Whether `presented` is the session's token (compared in constant time).
    static func matches(_ presented: String?, sessionID: UUID) -> Bool {
        guard let presented, !presented.isEmpty else { return false }
        let want = Array(token(for: sessionID).utf8), got = Array(presented.utf8)
        guard want.count == got.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<want.count { diff |= want[i] ^ got[i] }
        return diff == 0
    }

    /// The window and the token of a shim's hello, `w<index> t<token>`.
    static func parseHello(_ hello: String?) -> (window: Int?, token: String?) {
        let parts = (hello ?? "").split(separator: " ").map(String.init)
        // "w<index>", as DelegationMCPServer.windowIndex(fromHello:) reads it.
        let window = parts.first.flatMap { $0.hasPrefix("w") ? Int($0.dropFirst()) : nil }.flatMap { $0 >= 0 ? $0 : nil }
        let token = parts.dropFirst().first { $0.hasPrefix("t") }.map { String($0.dropFirst()) }
        return (window, token)
    }
}

/// Which model a transcript names (the session header's model), read from
/// the raw bytes. TranscriptSearchIndex forwards here.
enum TranscriptModelSniff {
    /// The model `data` (a chat's buffer) last names, as the index reads it.
    static func liveModel(in data: Data) -> String? {
        codexModel(data) ?? model(in: data)
    }

    /// The last model the agent logged: Claude's per-message `"model"`,
    /// Codex's turn context, Kimi's `modelAlias`. Placeholders an agent
    /// logs in the model slot (Claude's `<synthetic>`, Kimi's internal
    /// "agent-loop") are skipped.
    static func model(in data: Data) -> String? {
        if let m = model(inText: String(decoding: data.suffix(2_000_000), as: UTF8.self)) { return m }
        // A long journal whose model is only named at its start (Kimi's
        // `profile.bind`): its head.
        guard data.count > 2_000_000 else { return nil }
        return model(inText: String(decoding: data.prefix(512_000), as: UTF8.self))
    }

    static func model(inText raw: String) -> String? {
        func last(_ pattern: String) -> String? {
            guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
            let all = re.matches(in: raw, range: NSRange(raw.startIndex..., in: raw))
            for m in all.reversed() {
                guard let r = Range(m.range(at: 1), in: raw) else { continue }
                let v = String(raw[r])
                if !placeholderModels.contains(v.lowercased()) { return v }
            }
            return nil
        }
        // An assistant message's own model first: a bare "model" key can
        // just as well sit in a tool's input or a file the agent read.
        return last(#""message"\s*:\s*\{\s*"model"\s*:\s*"([^"<]{2,80})""#)
            // Grok: its turn's usage, keyed by model ("modelUsage":{"grok-4.7-build":…}).
            ?? last(#""modelUsage"\s*:\s*\{\s*"([^"<]{2,80})"\s*:"#)
            ?? last(#""modelAlias"\s*:\s*"([^"<]{2,80})""#)
            ?? last(#""model"\s*:\s*"([^"<]{2,80})""#)
    }

    /// Codex: the model of its latest `turn_context` (a mid-session
    /// `/model` starts a new one) — never a "model" key in a tool's input.
    static func codexModel(_ data: Data) -> String? {
        let head = String(decoding: data.prefix(65_536), as: UTF8.self)
        guard ["\"type\":\"session_meta\"", "\"type\":\"turn_context\"", "\"type\":\"response_item\""]
            .contains(where: head.contains) else { return nil }
        return CodexTranscriptParser.latestModel(data.suffix(4_000_000))
    }

    /// Values agents put in a model field that name no model.
    static let placeholderModels: Set<String> = ["agent-loop", "synthetic", "unknown", "default"]
}

/// A conversation's token use, read from the raw bytes of its transcript,
/// and whose conversation those are. TranscriptSearchIndex forwards here; a
/// Linux server, which keeps no such index, counts with it directly.
enum TranscriptTokenSniff {
    /// How full the conversation's context is, as the agent last logged it:
    /// the LATEST model call's prompt (fresh input + cache writes + cache
    /// reads) plus its reply — not a running sum. Summing per-message usage
    /// counted the cached prefix again on every call, so a one-line turn
    /// could add 180k "tokens".
    ///   - Claude: the last `usage` with `input_tokens`
    ///   - Codex: `last_token_usage` (its `input_tokens` include the cached)
    ///   - Kimi: the last `usage` with `inputOther` / `inputCacheRead`
    ///   - omp (pi): the last `usage` with `cacheRead`
    ///   - Grok: the last `turn_completed` usage (`inputTokens`, which
    ///     include `cachedReadTokens`). It sums the turn's model calls, so
    ///     it's divided by `modelCalls`: an estimate of one call's prompt.
    static func tokens(in data: Data) -> SessionTokens {
        let raw = String(decoding: data.suffix(4_000_000), as: UTF8.self)
        func int(_ key: String, in s: Substring) -> Int {
            guard let r = s.range(of: "\"\(key)\"") else { return 0 }
            var rest = s[r.upperBound...].drop(while: { $0 == " " || $0 == ":" })
            rest = rest.prefix(while: \.isNumber)
            return Int(rest) ?? 0
        }
        /// The text after the last `anchor` in `line` up to the end of the
        /// object holding it (braces balanced, so a nested object inside —
        /// Claude's `cache_creation` — doesn't cut it short).
        func object(after anchor: String, in line: Substring) -> Substring? {
            guard let r = line.range(of: anchor, options: .backwards) else { return nil }
            let tail = line[r.upperBound...]
            // The anchor is either a key whose value is the object
            // (`"usage":{…}`) or a key inside it (`"inputOther":1,…}`): stop
            // where that object closes.
            var depth = 0
            for i in tail.indices {
                switch tail[i] {
                case "{": depth += 1
                case "}":
                    if depth == 0 { return tail[..<i] }
                    depth -= 1
                    if depth == 0 { return tail[...i] }
                default: break
                }
            }
            return tail
        }
        for line in raw.split(whereSeparator: \.isNewline).reversed() {
            if line.contains("\"turn_completed\""), line.contains("\"cachedReadTokens\""),
               let u = object(after: "\"usage\"", in: line), u.contains("\"inputTokens\"") {
                // Only the usage's own fields, not its per-model breakdown.
                let own = u.range(of: "\"modelUsage\"").map { u[..<$0.lowerBound] } ?? u
                let calls = max(1, int("modelCalls", in: own))
                let input = int("inputTokens", in: own), cached = int("cachedReadTokens", in: own)
                return SessionTokens(input: max(0, input - cached) / calls, cached: cached / calls,
                                     output: int("outputTokens", in: own) / calls)
            }
            if line.contains("\"last_token_usage\""),
               let u = object(after: "\"last_token_usage\"", in: line) {
                let input = int("input_tokens", in: u), cached = int("cached_input_tokens", in: u)
                return SessionTokens(input: max(0, input - cached), cached: cached, output: int("output_tokens", in: u))
            }
            if line.contains("\"inputOther\""), let u = object(after: "\"inputOther\"", in: line) {
                let full = "\"inputOther\"" + u
                return SessionTokens(input: int("inputOther", in: Substring(full)) + int("inputCacheCreation", in: Substring(full)),
                                     cached: int("inputCacheRead", in: Substring(full)),
                                     output: int("output", in: Substring(full)))
            }
            // An assistant message's own usage — a Task tool's result (a
            // user line) carries its subagent's.
            if line.contains("\"input_tokens\""), line.contains("\"usage\""),
               !line.contains("\"type\":\"user\""),
               let u = object(after: "\"usage\"", in: line), u.contains("\"input_tokens\"") {
                return SessionTokens(input: int("input_tokens", in: u) + int("cache_creation_input_tokens", in: u),
                                     cached: int("cache_read_input_tokens", in: u),
                                     output: int("output_tokens", in: u))
            }
            if line.contains("\"cacheRead\""), line.contains("\"usage\""),
               let u = object(after: "\"usage\"", in: line), u.contains("\"cacheRead\"") {
                return SessionTokens(input: int("input", in: u) + int("cacheWrite", in: u),
                                     cached: int("cacheRead", in: u), output: int("output", in: u))
            }
        }
        return SessionTokens()
    }

    /// Codex's conversation id, from the copy's `session_meta` record (the
    /// rollout's first line; a copy keeps it when it holds the whole file).
    static func conversationID(in data: Data) -> String? {
        let head = data.prefix(262_144)
        for line in head.split(separator: 0x0A, maxSplits: 64) {
            guard line.count < 200_000,
                  let obj = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  obj["type"] as? String == "session_meta",
                  let p = obj["payload"] as? [String: Any],
                  let id = (p["id"] as? String) ?? (p["session_id"] as? String),
                  UUID(uuidString: id) != nil else { continue }
            return id.lowercased()
        }
        return nil
    }

    /// Whether a copy naming the conversation `held` is of the session's own
    /// one, or can't tell (no id on either side).
    static func holds(_ held: String?, conversationOf s: AgentSession) -> Bool {
        guard let own = s.agentTranscriptID?.lowercased(), UUID(uuidString: own) != nil,
              let held else { return true }
        return held == own
    }
}

/// What a conversation is called: the agent's own title for it, and which of
/// its messages are the user's (the first one names a session the agent never
/// titled). TranscriptSearchIndex forwards here, and so does a Linux server's
/// reading of its transcript copies.
enum TranscriptTitleSniff {
    /// The title and whether it's a rename (`custom-title`) or generated.
    static func agentTitleRecord(in data: Data) -> (title: String, custom: Bool)? {
        // In the bytes: the title is one line, and a string of the whole file
        // to find it cost more than parsing the transcript did.
        func last(_ type: String, _ key: String) -> String? {
            guard let r = data.range(of: Data("\"type\":\"\(type)\"".utf8), options: .backwards) else { return nil }
            let start = data[..<r.lowerBound].lastIndex(of: 0x0A).map { $0 + 1 } ?? data.startIndex
            let end = data[r.upperBound...].firstIndex(of: 0x0A) ?? data.endIndex
            guard let obj = try? JSONSerialization.jsonObject(with: data[start..<end]) as? [String: Any],
                  let t = (obj[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty
            else { return nil }
            return String(t.prefix(60))
        }
        if let t = last("custom-title", "customTitle") { return (t, true) }
        return last("ai-title", "aiTitle").map { ($0, false) }
    }

    /// A user message that is the user's own words — not a notice typed in
    /// by the host, a relayed delegation, or a tool/system tag.
    static func isOwnWords(_ t: String) -> Bool {
        let s = t.trimmingCharacters(in: .whitespacesAndNewlines)
        return !s.isEmpty && !s.hasPrefix("<") && !s.hasPrefix("[")
            && !DelegationNotice.isHostAside(s) && DelegationNotice.strip(s) == nil
    }
}
