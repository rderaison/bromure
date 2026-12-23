import Foundation

/// A Muse Code conversation kept in Claude Code's JSONL shape, one hook
/// event at a time: museHookScript's transcript half (Shared/MuseHook.swift)
/// without Python, which a plain Mac may not have. The three (Swift, Python,
/// the Windows Sidecar's Go) read Tests/Fixtures/protocol/muse-hook.json.
enum MuseMirror {
    static let maxText = 200_000

    static func pick(_ e: [String: Any], _ keys: String...) -> Any? {
        for k in keys {
            guard let v = e[k], !(v is NSNull), v as? String != "" else { continue }
            return v
        }
        return nil
    }

    /// A subagent's hooks come with its parent's session id. Its own calls
    /// name it (`agent_id`), and its thread isn't the session.
    static func fromSubagent(_ e: [String: Any], env: [String: String]) -> Bool {
        if pick(e, "agent_id", "agentId") != nil { return true }
        guard let thread = env["MUSE_THREAD_ID"], !thread.isEmpty,
              let session = env["MUSE_SESSION_ID"], !session.isEmpty else { return false }
        return thread != session
    }

    /// Not the parent's chat, and not its status, unless it waits on the user.
    static func follows(_ name: String, _ e: [String: Any], env: [String: String]) -> Bool {
        !fromSubagent(e, env: env) || name == "PermissionRequest" || name == "Notification"
    }

    static func text(_ v: Any?) -> String {
        switch v {
        case nil, is NSNull: return ""
        case let s as String: return s
        case let list as [Any]:
            let parts = list.compactMap { $0 as? String ?? ($0 as? [String: Any])?["text"] as? String }
            if !parts.isEmpty { return parts.joined(separator: "\n") }
        case let d as [String: Any]:
            for k in ["text", "content", "output", "stdout", "result", "message"] where d[k] is String || d[k] is [Any] {
                let t = text(d[k])
                if !t.isEmpty { return t }
            }
        default: break
        }
        let d = (try? JSONSerialization.data(withJSONObject: v!, options: [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: d, as: UTF8.self)
    }

    private static func capped(_ v: Any?) -> String {
        let s = text(v).trimmingCharacters(in: .whitespacesAndNewlines)
        return s.count <= maxText ? s : s.prefix(maxText) + "\n… (truncated)"
    }

    /// The lines event number `n` of a session adds (none for most).
    static func lines(event name: String, _ e: [String: Any], session: String, cwd: String, n: Int,
                      now: Date = Date()) -> [[String: Any]] {
        let stamp = ISO8601DateFormatter()
        stamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func line(_ kind: String, _ content: Any, _ part: String) -> [String: Any] {
            ["timestamp": stamp.string(from: now), "sessionId": session, "cwd": cwd, "type": kind,
             "uuid": "muse-\(session)-\(n)-\(part)", "message": ["role": kind, "content": content]]
        }
        switch name {
        case "UserPromptSubmit":
            let t = capped(pick(e, "prompt", "user_prompt", "message"))
            return t.isEmpty ? [] : [line("user", t, "u")]
        case "PostToolUse":
            let id = pick(e, "tool_use_id", "toolUseId", "tool_call_id", "call_id").map { "\($0)" } ?? "muse-\(n)"
            let raw = pick(e, "tool_input", "toolInput")
            let input = raw as? [String: Any] ?? raw.map { ["input": $0] } ?? [:]
            return [line("assistant", [["type": "tool_use", "id": id,
                                        "name": pick(e, "tool_name", "toolName").map { "\($0)" } ?? "tool", "input": input]], "t"),
                    line("user", [["type": "tool_result", "tool_use_id": id,
                                   "content": capped(pick(e, "tool_response", "tool_output", "toolResponse"))]], "r")]
        case "Stop":
            let t = capped(pick(e, "last_assistant_message", "assistant_message", "response"))
            return t.isEmpty ? [] : [line("assistant", [["type": "text", "text": t]], "a")]
        default:
            return []
        }
    }

    /// Append the event to its session's file; the file, or nil. The count
    /// of events is kept beside it, locked: two hooks can run at once.
    static func append(event name: String, _ e: [String: Any], session: String, cwd: String, root: URL) -> String? {
        guard cwd.hasPrefix("/") else { return nil }
        let dir = root.appendingPathComponent(TranscriptFile.folder(cwd))
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let path = dir.appendingPathComponent(session + ".jsonl").path
        let pos = open(path + ".pos", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard pos >= 0 else { return nil }
        defer { close(pos) }
        flock(pos, LOCK_EX)
        var buf = [UInt8](repeating: 0, count: 32)
        let got = read(pos, &buf, buf.count)
        let n = (Int(String(decoding: buf.prefix(max(0, got)), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0) + 1
        var data = Data()
        for l in lines(event: name, e, session: session, cwd: cwd, n: n) {
            guard let d = try? JSONSerialization.data(withJSONObject: l, options: [.withoutEscapingSlashes]) else { continue }
            data += d + Data([0x0A])
        }
        let out = open(path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard out >= 0 else { return nil }
        let h = FileHandle(fileDescriptor: out, closeOnDealloc: true)
        guard (try? h.write(contentsOf: data)) != nil else { return nil }
        let count = Array(String(n).utf8)
        ftruncate(pos, 0)
        pwrite(pos, count, count.count, 0)
        return path
    }
}
