import Foundation

// MARK: - Muse Code: status hooks + transcript mirror (guest side)
//
// Muse Code runs hooks only from a trusted source. Hooks in a project's
// .muse/hooks.json are skipped in an untrusted workspace, and a plugin's
// hooks run once its capabilities are approved. Bromure ships its hooks as a
// small user-scope plugin (`~/.bromure/muse-plugin`), which the bashrc's
// `muse` wrapper installs and approves with Muse's own
// `muse plugins install --scope user` / `muse plugins approve` (the documented,
// non-interactive way to trust a plugin's capabilities).
//
// Muse requires each hook id to have a source file of its own, so every
// event gets a one-line script under the plugin's `hooks/`. Each one runs
// `muse-hook.py <signal>`.

extension Profile {
    /// Guest path of the hook script (`museHookScript`).
    static let museHookGuestPath = "/home/ubuntu/.bromure/muse-hook.py"
    /// Where the plugin is staged (installed into Muse's cache from here).
    static let musePluginGuestDir = "/home/ubuntu/.bromure/muse-plugin"
    /// The plugin's id in Muse (`muse plugins approve <id>`; the bashrc
    /// spells it out too).
    static let musePluginName = "bromure"

    /// Muse hook event → the signal agent-status.sh takes ("" = mirror only).
    /// Muse's events follow Claude Code's names and payloads.
    static let museHookEvents: [(event: String, signal: String)] = [
        ("SessionStart", "start"),
        ("UserPromptSubmit", "working"),
        ("PreToolUse", "working"),
        ("PostToolUse", ""),
        ("PermissionRequest", "needsInput"),
        ("Notification", "needsInput"),
        ("Stop", "done"),
        // A turn the API refused (auth, quota): the user's to fix.
        ("StopFailure", "needsInput"),
    ]

    /// The plugin's files, by path relative to the plugin root.
    static var musePluginFiles: [String: String] {
        var files: [String: String] = [:]
        var hooks: [[String: Any]] = []
        for (event, _) in museHookEvents {
            let id = museHookID(event)
            let path = "hooks/\(id).sh"
            files[path] = "#!/bin/sh\n# Bromure Agentic Coding — Muse Code \(event) hook (managed; do not edit).\n"
                + "exec /usr/bin/python3 -I \(museHookGuestPath) \(event)\n"
            hooks.append(["id": id, "event": event, "command": ["sh", path],
                          "timeoutMs": 15000])
        }
        let manifest: [String: Any] = [
            "schemaVersion": 1,
            "name": musePluginName,
            "displayName": "Bromure",
            "version": "1.0.0",
            "description": "Reports this session's status to Bromure and mirrors its conversation for Bromure's chat view.",
            "compat": ["source": "native", "manifestDir": ".muse-plugin"],
            "capabilities": ["skills": [], "commands": [], "hooks": hooks,
                             "mcpServers": [], "reminders": []] as [String: Any],
        ]
        if let data = try? JSONSerialization.data(withJSONObject: manifest,
                                                  options: [.prettyPrinted, .sortedKeys]),
           let text = String(data: data, encoding: .utf8) {
            files[".muse-plugin/plugin.json"] = text + "\n"
        }
        return files
    }

    /// A hook id Muse accepts (letters, digits, `-`): `session-start`, …
    static func museHookID(_ event: String) -> String {
        var out = ""
        for (i, c) in event.enumerated() {
            if c.isUppercase && i > 0 { out += "-" }
            out += c.lowercased()
        }
        return out
    }

    /// Muse Code's hook for every event in `museHookEvents`. Two jobs:
    ///   1. Status: the event's signal to agent-status.sh, with a
    ///      Claude-hook-shaped payload on stdin whose `transcript_path` is the
    ///      mirror below (a PreToolUse's call itself for the tool-call
    ///      lineage).
    ///   2. Transcript: each event's part of the conversation (the prompt,
    ///      every tool call with its result, the final answer), appended in
    ///      Claude Code's JSONL shape to
    ///      `~/.bromure/muse-transcripts/<cwd, non-alphanumerics as '-'>/<session>.jsonl`.
    ///      Append-only, so the chat view's byte offsets stay valid; an
    ///      flock keeps two hooks of one session from interleaving lines.
    ///      Muse's own session.jsonl is an internal event log Bromure doesn't
    ///      parse.
    /// With `~/.bromure/muse-hook-debug` present, every raw event is also
    /// appended to `~/.bromure/muse-hook-events.jsonl` (diagnostics).
    /// A subagent's events carry its parent's session id: they're left out
    /// (chat and status), except the ones that wait on the user.
    /// Always prints `{}` and exits 0: a status reporter never blocks a tool
    /// call or a turn.
    static let museHookScript = #"""
    #!/usr/bin/python3 -I
    # Bromure Agentic Coding — Muse Code status hook + transcript mirror (managed; do not edit).
    import datetime, fcntl, json, os, pwd, re, subprocess, sys

    HOME = pwd.getpwuid(os.getuid()).pw_dir
    STATUS = os.path.join(HOME, ".bromure", "agent-status.sh")
    MIRROR = os.path.join(HOME, ".bromure", "muse-transcripts")
    DEBUG = os.path.join(HOME, ".bromure", "muse-hook-debug")
    SIGNAL = {
        "SessionStart": "start", "UserPromptSubmit": "working", "PreToolUse": "working",
        "PermissionRequest": "needsInput", "Notification": "needsInput",
        "Stop": "done", "StopFailure": "needsInput",
    }
    MAX_TEXT = 200000
    SID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}$")


    def now():
        return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z"


    def cap(s):
        return s if len(s) <= MAX_TEXT else s[:MAX_TEXT] + "\n… (truncated)"


    def text_of(v):
        if v is None:
            return ""
        if isinstance(v, str):
            return v
        if isinstance(v, list):
            out = []
            for p in v:
                if isinstance(p, str):
                    out.append(p)
                elif isinstance(p, dict) and isinstance(p.get("text"), str):
                    out.append(p["text"])
            if out:
                return "\n".join(out)
        if isinstance(v, dict):
            for k in ("text", "content", "output", "stdout", "result", "message"):
                if isinstance(v.get(k), (str, list)):
                    t = text_of(v[k])
                    if t:
                        return t
        try:
            return json.dumps(v, ensure_ascii=False)
        except (TypeError, ValueError):
            return str(v)


    def pick(e, *keys):
        for k in keys:
            if e.get(k) not in (None, ""):
                return e[k]
        return None


    def from_subagent(e):
        """A subagent's hooks come with its parent's session id. Its own calls
        name it (`agent_id`), and its thread isn't the session."""
        thread = os.environ.get("MUSE_THREAD_ID") or ""
        return bool(pick(e, "agent_id", "agentId")) or bool(thread) and thread != (os.environ.get("MUSE_SESSION_ID") or thread)


    def lines_for(name, e, sid, cwd, n):
        base = {"timestamp": now(), "sessionId": sid, "cwd": cwd}
        def line(kind, content, part):
            return dict(base, type=kind, uuid="muse-%s-%d-%s" % (sid, n, part),
                        message={"role": kind, "content": content})
        tid = str(pick(e, "tool_use_id", "toolUseId", "tool_call_id", "call_id") or "muse-%d" % n)
        if name == "UserPromptSubmit":
            text = cap(text_of(pick(e, "prompt", "user_prompt", "message")).strip())
            return [line("user", text, "u")] if text else []
        if name == "PostToolUse":
            inp = pick(e, "tool_input", "toolInput")
            if not isinstance(inp, dict):
                inp = {"input": inp} if inp is not None else {}
            out = cap(text_of(pick(e, "tool_response", "tool_output", "toolResponse")).strip())
            return [line("assistant", [{"type": "tool_use", "id": tid,
                                        "name": str(pick(e, "tool_name", "toolName") or "tool"),
                                        "input": inp}], "t"),
                    line("user", [{"type": "tool_result", "tool_use_id": tid, "content": out}], "r")]
        if name == "Stop":
            text = cap(text_of(pick(e, "last_assistant_message", "assistant_message", "response")).strip())
            return [line("assistant", [{"type": "text", "text": text}], "a")] if text else []
        return []


    def tmux_of_ancestors():
        """Muse runs hooks with a scrubbed environment (no TMUX_PANE). The
        Muse process the user started in the tab still has it in its own
        environ: walk up to the first ancestor that does. Returns
        (pid, TMUX, TMUX_PANE), or None."""
        pid = os.getppid()
        for _ in range(12):
            if pid <= 1:
                return None
            try:
                with open("/proc/%d/environ" % pid, "rb") as f:
                    env = dict(kv.split(b"=", 1) for kv in f.read().split(b"\0") if b"=" in kv)
                pane = env.get(b"TMUX_PANE", b"").decode("utf-8", "replace")
                if pane:
                    return pid, env.get(b"TMUX", b"").decode("utf-8", "replace"), pane
                with open("/proc/%d/stat" % pid, "rb") as f:
                    pid = int(f.read().rsplit(b")", 1)[1].split()[1])
            except (OSError, ValueError, IndexError):
                return None
        return None


    def mirror(name, e, sid, cwd):
        """Append this event's lines; returns the transcript's path."""
        path = os.path.join(MIRROR, re.sub(r"[^A-Za-z0-9]", "-", cwd), sid + ".jsonl")
        os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
        fd = os.open(path + ".pos", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
        with os.fdopen(fd, "r+") as pos:
            fcntl.flock(pos, fcntl.LOCK_EX)
            pos.seek(0)
            try:
                n = int(pos.read().strip() or 0) + 1
            except ValueError:
                n = 1
            lines = lines_for(name, e, sid, cwd, n)
            out = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW, 0o600)
            with os.fdopen(out, "a", encoding="utf-8") as f:
                f.write("".join(json.dumps(l, ensure_ascii=False) + "\n" for l in lines))
            pos.seek(0)
            pos.truncate()
            pos.write(str(n))
        return path


    def main():
        name = sys.argv[1] if len(sys.argv) > 1 else ""
        raw = sys.stdin.read()
        if os.path.exists(DEBUG):
            try:
                with open(os.path.join(HOME, ".bromure", "muse-hook-events.jsonl"), "a") as f:
                    found = tmux_of_ancestors()
                    f.write(json.dumps({"argv": name, "pane": os.environ.get("TMUX_PANE", "") or (found[2] if found else ""),
                                        "raw": raw[:20000]}) + "\n")
            except OSError:
                pass
        try:
            e = json.loads(raw or "{}")
        except ValueError:
            return
        if not isinstance(e, dict):
            return
        name = str(e.get("hook_event_name") or name)
        sid = str(pick(e, "session_id", "sessionId") or "")
        if not SID_RE.match(sid):
            return
        # Not the parent's chat, and not its status, unless it waits on the user.
        if from_subagent(e) and name not in ("PermissionRequest", "Notification"):
            return
        cwd = str(e.get("cwd") or os.getcwd())
        path = None
        if cwd.startswith("/"):
            try:
                path = mirror(name, e, sid, cwd)
            except Exception:
                path = None
        signal = SIGNAL.get(name)
        if not signal:
            return
        env = dict(os.environ)
        pane = env.get("TMUX_PANE", "")
        agent = os.getppid()
        if not pane:
            found = tmux_of_ancestors()
            if not found:
                return
            agent, tmux, pane = found
            env["TMUX_PANE"] = pane
            if tmux:
                env["TMUX"] = tmux
        payload = {"hook_event_name": name, "session_id": sid}
        if path:
            payload["transcript_path"] = path
        for k in ("tool_name", "tool_input", "tool_use_id", "notification_type"):
            if k in e:
                payload[k] = e[k]
        # The tool-call lineage's agent: the Muse process in the tab.
        env["BROMURE_HOOK_AGENT_PID"] = str(agent)
        subprocess.run(["sh", STATUS, signal, pane], input=json.dumps(payload).encode(), env=env,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15)


    try:
        main()
    except Exception:
        pass
    print("{}")
    """#
}
