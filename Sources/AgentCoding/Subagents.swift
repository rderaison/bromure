import Foundation

// What the agents a session started are doing: every coding agent keeps its
// subagents' own records on disk, each in its own way. A small reader on the
// machine turns any of them into one shape; the chat shows it (SubagentsPanel).

/// One agent another one started.
struct Subagent: Identifiable, Equatable {
    enum State: String { case running, done, failed, cancelled, stopped }

    struct Step: Equatable {
        var tool: String
        var detail: String
        /// `detail` is the agent's own words for the step, not its input.
        var worded = false
        var running = false
        var failed = false
    }

    var id: String
    /// The subagent that started it; empty: the session's own agent.
    var parent = ""
    var title: String
    var kind = ""
    var model = ""
    var state: State = .running
    var start: Date?
    var end: Date?
    var tokens = 0
    var calls = 0
    /// The last thing it said: once done, its answer.
    var text = ""
    var error = ""
    /// The latest steps, oldest first.
    var steps: [Step] = []
    /// The reader's checksum of all this.
    var sum = ""

    init(id: String, title: String) { self.id = id; self.title = title }

    init?(_ o: [String: Any]) {
        guard let id = o["id"] as? String, !id.isEmpty else { return nil }
        func text(_ k: String) -> String { o[k] as? String ?? "" }
        func date(_ k: String) -> Date? {
            guard let ms = (o[k] as? NSNumber)?.doubleValue, ms > 0, ms < 1e14 else { return nil }
            return Date(timeIntervalSince1970: ms / 1000)
        }
        func count(_ k: String) -> Int {
            guard let n = (o[k] as? NSNumber)?.doubleValue, n > 0 else { return 0 }
            return Int(min(n, 1e12))
        }
        self.id = id
        parent = text("parent"); title = text("title"); kind = text("kind"); model = text("model")
        state = State(rawValue: text("state")) ?? .stopped
        start = date("start"); end = date("end")
        tokens = count("tokens"); calls = count("calls")
        self.text = text("text"); error = text("error"); sum = text("sum")
        steps = (o["steps"] as? [[String: Any]] ?? []).map {
            Step(tool: $0["n"] as? String ?? "", detail: $0["d"] as? String ?? "",
                 worded: $0["h"] != nil, running: $0["r"] != nil, failed: $0["e"] != nil)
        }
    }

    func elapsed(at now: Date) -> TimeInterval {
        guard let start else { return 0 }
        return max(0, (end ?? now).timeIntervalSince(start))
    }

    /// In the order they're drawn, each under the one that started it.
    static func tree(_ agents: [Subagent]) -> [(agent: Subagent, depth: Int)] {
        let ids = Set(agents.map(\.id))
        let under = Dictionary(grouping: agents) { ids.contains($0.parent) && $0.parent != $0.id ? $0.parent : "" }
        var out: [(Subagent, Int)] = [], seen = Set<String>()
        func add(_ id: String, _ depth: Int) {
            for a in under[id] ?? [] where seen.insert(a.id).inserted {
                out.append((a, depth))
                add(a.id, min(depth + 1, 3))
            }
        }
        add("", 0)
        // A ring of parents (records nobody should trust) still shows.
        for a in agents where seen.insert(a.id).inserted { out.append((a, 0)) }
        return out
    }

    /// When the user last spoke, by the conversation's own record.
    static func lastPrompt(_ items: [TranscriptItem]) -> Date? {
        items.last {
            guard case .userText(let t) = $0.kind else { return false }
            return $0.timestamp != nil && !DelegationNotice.isHostAside(t)
        }?.timestamp
    }

    /// The ones worth a place above the composer: at work, or started or
    /// finished since the user last spoke.
    static func current(_ agents: [Subagent], since: Date?) -> [Subagent] {
        guard let since else { return agents.filter { $0.state == .running } }
        return agents.filter { $0.state == .running || ($0.end ?? $0.start ?? .distantPast) >= since }
    }
}

enum SubagentReader {
    struct Answer { var agents: [Subagent]; var now: Date }
    enum Reply { case agents(Answer), sendScript, nothing }

    static let agents: Set<String> = ["claude", "codex", "grok", "kimi", "omp", "hermes", "muse"]

    /// The tools that start a subagent, or wake one, whichever agent's.
    static func starts(_ tool: String) -> Bool {
        switch tool.lowercased() {
        case "task", "agent", "subagent", "workflow", "agentswarm", "sendmessage", "spawn_agent", "followup_task",
             "send_input", "resume_agent", "spawn_subagent", "subagent_spawn", "delegate_task": return true
        default: return false
        }
    }

    /// The script's name on the machine: a new version is a new file.
    static let name: String = {
        var h: UInt64 = 0xcbf29ce484222325
        for b in python.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return "bromure-subagents-" + String(h, radix: 16) + ".py"
    }()

    /// Asks the machine. The script itself (28 KB) travels only when the
    /// machine says it hasn't got it: this is asked every couple of seconds.
    static func command(agent: String, transcript: String, started: Int, held: [Subagent], script: Bool) -> String? {
        guard agents.contains(agent), !transcript.isEmpty else { return nil }
        let quote = CodingTaskEngine.shellQuote
        // A Mac without developer tools has a python3 that only offers to
        // install them, in a window.
        var cmd = "if [ \"$(uname)\" = Darwin ] && [ \"$(command -v python3)\" = /usr/bin/python3 ] "
            + "&& ! xcode-select -p >/dev/null 2>&1; then exit 0; fi; "
            + "s=\"$HOME/.bromure/\(name)\"; "
        if script {
            cmd += "mkdir -p \"$HOME/.bromure\" && cat > \"$s.$$\" <<'BROMURE_PY' && mv -f \"$s.$$\" \"$s\"\n"
                + python + "\nBROMURE_PY\n"
        } else {
            cmd += "[ -s \"$s\" ] || { echo send; exit 0; }; "
        }
        let sums = held.filter { !$0.sum.isEmpty && !$0.id.contains(",") }.map { "\($0.id)=\($0.sum)" }
        return cmd + "python3 -I \"$s\" \(agent) \(quote(transcript)) \(started) \(quote(sums.joined(separator: ",")))"
    }

    static func parse(_ out: String, held: [Subagent]) -> Reply {
        let line = out.trimmingCharacters(in: .whitespacesAndNewlines)
        if line == "send" { return .sendScript }
        guard let o = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
              let list = o["agents"] as? [[String: Any]] else { return .nothing }
        let have = Dictionary(held.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let ms = (o["now"] as? NSNumber)?.doubleValue ?? 0
        return .agents(Answer(
            agents: list.compactMap { $0["same"] != nil ? have[$0["id"] as? String ?? ""] : Subagent($0) },
            now: ms > 0 && ms < 1e14 ? Date(timeIntervalSince1970: ms / 1000) : Date()))
    }

    static let python = #"""
    # Bromure Agentic Coding: what an agent's subagents are doing (def bromure_subagents).
    # argv: agent, the session's transcript, the agent process's start (epoch, 0: unknown),
    # the "id=sum" pairs the caller holds (sent back as {"id","same"} while they stand),
    # and for tests the time to call now (ms).
    # Prints one line of JSON: {"v":1,"now":ms,"agents":[...]}. Reads only.
    import glob, json, os, re, sys, time, zlib

    TAIL, MAX_TAIL, STEPS, AGENTS = 1 << 19, 1 << 23, 12, 48
    AGENT, MAIN, STARTED = sys.argv[1], sys.argv[2], int(float(sys.argv[3] or 0)) * 1000
    HELD = set(sys.argv[4].split(",")) if len(sys.argv) > 4 else set()
    HOME = os.path.expanduser("~")


    def ms(t):
        if isinstance(t, (int, float)):
            t = float(t)
            return int(t * 1000 if t < 1e11 else t if t < 1e14 else t / 1000)
        m = re.match(r"(\d{4})-(\d\d)-(\d\d)[T ](\d\d):(\d\d):(\d\d)(\.\d+)?(Z|[+-]\d\d:?\d\d)?", str(t or ""))
        if not m:
            return 0
        import calendar
        at = calendar.timegm(tuple(int(x) for x in m.groups()[:6]) + (0, 0, 0)) * 1000 + int(float(m.group(7) or 0) * 1000)
        z = m.group(8)
        if z and z != "Z":
            off = (int(z[1:3]) * 60 + int(z[-2:])) * 60000
            at += -off if z[0] == "+" else off
        return at


    def mtime(p):
        try:
            return int(os.stat(p).st_mtime * 1000)
        except OSError:
            return 0


    def load(line):
        try:
            o = json.loads(line)
            return o if isinstance(o, dict) else {}
        except ValueError:
            return {}


    def head(path, n=65536):
        """The file's first whole records."""
        try:
            with open(path, "rb") as f:
                b = f.read(n)
                if b"\n" not in b:
                    b += f.read(MAX_TAIL)
        except OSError:
            return []
        cut = b.rfind(b"\n")
        return [load(l) for l in (b if cut < 0 else b[:cut]).split(b"\n") if l.strip()]


    def tail(path, need=(), n=TAIL):
        """The file's last records (those holding one of `need`), read further
        back while none was found."""
        try:
            size = os.path.getsize(path)
            with open(path, "rb") as f:
                while True:
                    at = max(0, size - n)
                    f.seek(at)
                    b = f.read(size - at)
                    if at:
                        b = b[b.find(b"\n") + 1:]
                    lines = [l for l in b.split(b"\n") if l.strip() and (not need or any(k in l for k in need))]
                    if len(lines) > 1 or not at or n >= MAX_TAIL:
                        return [o for o in map(load, lines) if o]
                    n *= 4
        except OSError:
            return []


    def flat(v):
        if isinstance(v, str):
            return v
        if isinstance(v, list):
            return "\n".join(t for t in map(flat, v) if t)
        if isinstance(v, dict):
            for k in ("text", "content", "output", "result", "message"):
                if v.get(k):
                    return flat(v[k])
        return ""


    def cut(s, n):
        s = str(s or "").strip()
        return s if len(s) <= n else s[:n - 1] + "…"


    KEYS = ("file_path", "target_file", "path", "notebook_path", "command", "cmd", "pattern", "query", "url",
            "target_directory", "objective", "goal", "task_name", "prompt", "message", "name")


    def step(name, args):
        """One tool call: its name, what it's on, and whether that's the agent's own words."""
        if isinstance(args, str):
            args = load(args) or {"command": args}
        if not isinstance(args, dict):
            args = {}
        said = args.get("description")
        if isinstance(said, str) and said.strip():
            return {"n": str(name), "d": cut(" ".join(said.split()), 160), "h": 1}
        for k in KEYS:
            v = args.get(k)
            if isinstance(v, list):
                v = " ".join(str(x) for x in v)
            if isinstance(v, str) and v.strip():
                return {"n": str(name), "d": cut(" ".join(v.split()), 160)}
        return {"n": str(name), "d": ""}


    class Run:
        """One subagent, as its records are read."""

        def __init__(self, id, title="", kind="", model="", start=0, parent=""):
            self.id, self.title, self.kind, self.model, self.start, self.parent = id, title, kind, model, start, parent
            self.end = self.tokens = self.wrote = self.calls = 0
            self.state, self.text, self.error = "running", "", ""
            self.steps, self.open = [], {}

        def call(self, id, name, args, t=0):
            s = step(name, args)
            s["r"] = 1
            self.calls += 1
            self.steps.append(s)
            self.open[id] = s
            self.at(t)

        def result(self, id, failed=False, t=0):
            s = self.open.pop(id, None)
            if s:
                s.pop("r", None)
                if failed:
                    s["e"] = 1
            self.at(t)

        def at(self, t):
            self.wrote = max(self.wrote, t or 0)

        def finish(self, state, t=0):
            self.state, self.end = state, t or self.wrote

        def out(self):
            if self.state != "running":
                for s in self.steps:
                    s.pop("r", None)
            # Left behind by an agent that quit, or silent for hours.
            elif self.wrote and (self.wrote < STARTED or NOW - self.wrote > 7200000):
                self.finish("stopped", self.wrote)
                for s in self.steps:
                    s.pop("r", None)
            return {"id": self.id, "parent": self.parent, "title": cut(" ".join(str(self.title or "").split()), 200),
                    "kind": cut(self.kind, 60), "model": cut(self.model, 80), "state": self.state,
                    "start": self.start, "end": self.end if self.state != "running" else 0, "tokens": self.tokens, "calls": self.calls,
                    "text": cut(self.text, 1500), "error": cut(self.error, 400), "steps": self.steps[-STEPS:]}


    NOW = int(sys.argv[5]) if len(sys.argv) > 5 else int(time.time() * 1000)


    # Claude Code: <session>/subagents/**/agent-<id>.jsonl and its .meta.json.
    def claude():
        runs, call_of = [], {}
        files = glob.glob(glob.escape(MAIN[:-6]) + "/subagents/**/agent-*.jsonl", recursive=True)
        for p in sorted(files, key=mtime)[-AGENTS:]:
            meta = {}
            try:
                with open(p[:-6] + ".meta.json") as f:
                    meta = load(f.read())
            except OSError:
                pass
            first = next((ms(o.get("timestamp")) for o in head(p) if o.get("timestamp")), 0)
            r = Run(os.path.basename(p)[6:-6], meta.get("description") or "", meta.get("agentType") or "", "", first)
            mine = meta.get("toolUseId")
            call_of[r.id] = mine
            ended = None
            for o in tail(p, (b'"message"',)):
                m, t = o.get("message"), ms(o.get("timestamp"))
                if not isinstance(m, dict) or o.get("type") not in ("assistant", "user"):
                    continue
                r.at(t)
                parts = m.get("content")
                parts = parts if isinstance(parts, list) else [{"type": "text", "text": parts}]
                if o["type"] == "assistant":
                    r.model = m.get("model") or r.model
                    u = m.get("usage") or {}
                    n = sum(u.get(k) or 0 for k in ("input_tokens", "cache_creation_input_tokens",
                                                    "cache_read_input_tokens", "output_tokens"))
                    r.tokens = n or r.tokens
                    for c in parts:
                        if not isinstance(c, dict):
                            continue
                        if c.get("type") == "tool_use" and c.get("id") != mine:
                            r.call(c.get("id"), c.get("name"), c.get("input"), t)
                        elif c.get("type") == "text" and str(c.get("text") or "").strip():
                            r.text = c["text"]
                    ended = ("failed" if o.get("isApiErrorMessage") else "done",) if m.get("stop_reason") in (
                        "end_turn", "stop_sequence", "max_tokens", "refusal") else None
                else:
                    ended = None
                    for c in parts:
                        if isinstance(c, dict) and c.get("type") == "tool_result":
                            r.result(c.get("tool_use_id"), bool(c.get("is_error")), t)
                        elif isinstance(c, dict) and str(c.get("text") or "").startswith("[Request interrupted"):
                            ended = ("cancelled",)
            if ended:
                r.finish(ended[0])
            if not r.title:
                r.title = r.kind
            runs.append(r)
        # What the parent was told: a task stopped or failed, or a call that did.
        said = {}
        for o in tail(MAIN, (b"<task-notification>", b'"tool_result"'), 1 << 22):
            t, m = ms(o.get("timestamp")), o.get("message")
            body = m.get("content") if isinstance(m, dict) else o.get("content")
            if o.get("type") == "user" and isinstance(body, list):
                for c in body:
                    if isinstance(c, dict) and c.get("type") == "tool_result":
                        res = o.get("toolUseResult")
                        if isinstance(res, dict) and res.get("status") == "async_launched":
                            continue
                        said[c.get("tool_use_id")] = ("failed" if c.get("is_error") else "done", t, "")
            text = flat(body)
            if text.lstrip().startswith("<task-notification>"):
                for n in text.split("<task-notification>")[1:]:
                    got = {k: (re.search("<%s>(.*?)</%s>" % (k, k), n, re.S) or [None, ""])[1]
                           for k in ("task-id", "status", "summary")}
                    s = {"completed": "done", "failed": "failed"}.get(got["status"].strip(), "cancelled")
                    said[got["task-id"].strip()] = (s, t, got["summary"])
        for r in runs:
            s = said.get(r.id) or said.get(call_of.get(r.id))
            # Written to since: it was started again.
            if s and s[0] != "done" and r.wrote <= s[1] + 1500:
                r.finish(s[0], s[1])
                r.error = s[2] if s[0] == "failed" else ""
            elif s and r.state == "running" and r.wrote <= s[1] + 1500:
                r.finish("done", s[1])
        return runs


    # Codex: each thread has a rollout of its own in the same tree.
    def codex():
        first = next((o.get("payload") or {} for o in head(MAIN) if o.get("type") == "session_meta"), {})
        me = first.get("id")
        root = re.sub(r"/\d{4}/\d\d/\d\d/[^/]*$", "", MAIN)
        since = os.path.basename(MAIN)[:27]
        if not me or root == MAIN:
            return []
        later = [p for p in glob.glob(glob.escape(root) + "/*/*/*/rollout-*.jsonl")
                 if os.path.basename(p)[:27] >= since and p != MAIN]
        metas = {}
        for p in sorted(later, key=mtime)[-300:]:
            try:
                with open(p, "rb") as f:
                    line = f.readline(1 << 22)
            except OSError:
                continue
            if b"parent_thread_id" not in line:
                continue
            m = load(line).get("payload") or {}
            spawn = m.get("source") if isinstance(m.get("source"), dict) else {}
            spawn = (spawn.get("subagent") or {}) if isinstance(spawn.get("subagent"), dict) else {}
            spawn = spawn.get("thread_spawn") or {}
            up = m.get("parent_thread_id") or spawn.get("parent_thread_id")
            if m.get("id") and up:
                metas[m["id"]] = (p, m, spawn, up)
        runs = []
        for id, (p, m, spawn, up) in metas.items():
            top, seen = up, {id}
            while top != me and top in metas and top not in seen:
                seen.add(top)
                top = metas[top][3]
            if top != me:
                continue
            path = str(m.get("agent_path") or spawn.get("agent_path") or "")
            name = path.rsplit("/", 1)[-1].replace("_", " ") or m.get("agent_nickname") or spawn.get("agent_nickname") or ""
            r = Run(id, name[:1].upper() + name[1:], m.get("agent_role") or spawn.get("agent_role") or "", "",
                    ms(m.get("timestamp")), "" if up == me else up)
            skip = m.get("subagent_history_start_ordinal") or 0
            for o in tail(p):
                if skip and (o.get("ordinal") or skip) < skip:
                    continue
                t, k, b = ms(o.get("timestamp")), o.get("type"), o.get("payload") or {}
                r.at(t)
                kind = b.get("type")
                if k == "turn_context":
                    r.model = b.get("model") or r.model
                elif k == "response_item":
                    if kind in ("function_call", "custom_tool_call"):
                        r.call(b.get("call_id"), b.get("name"), b.get("arguments") or b.get("input"), t)
                    elif kind == "local_shell_call":
                        r.call(b.get("call_id"), "shell", b.get("action"), t)
                    elif kind == "web_search_call":
                        s = step("web_search", b.get("action"))
                        r.calls += 1
                        r.steps.append(s)
                    elif kind in ("function_call_output", "custom_tool_call_output"):
                        out = b.get("output")
                        r.result(b.get("call_id"), isinstance(out, dict) and out.get("success") is False, t)
                    elif kind == "message" and b.get("role") == "assistant":
                        r.text = flat(b.get("content")) or r.text
                elif k == "event_msg":
                    if kind in ("task_started", "turn_started"):
                        r.state, r.end, r.error = "running", 0, ""
                    elif kind in ("task_complete", "turn_complete"):
                        r.text = b.get("last_agent_message") or r.text
                        r.finish("failed" if b.get("error") else "done", t)
                        r.error = flat(b.get("error"))
                    elif kind == "turn_aborted":
                        r.finish("cancelled", t)
                    elif kind == "token_count":
                        u = ((b.get("info") or {}).get("total_token_usage") or {})
                        r.tokens = u.get("total_tokens") or r.tokens
                    elif kind == "user_message" and not r.title:
                        r.title = b.get("message") or ""
            runs.append(r)
        return runs


    # Grok: <session>/subagents/<id>/meta.json; the child's own session elsewhere.
    def grok():
        runs, base = [], os.path.dirname(MAIN)
        root = os.path.dirname(os.path.dirname(base))
        metas = glob.glob(glob.escape(base) + "/subagents/*/meta.json")
        for p in sorted(metas, key=mtime)[-AGENTS:]:
            try:
                with open(p) as f:
                    m = load(f.read())
            except OSError:
                continue
            id = str(m.get("child_session_id") or m.get("subagent_id") or os.path.basename(os.path.dirname(p)))
            up = m.get("parent_session_id")
            r = Run(id, m.get("description") or m.get("prompt"), m.get("subagent_type") or "",
                    m.get("effective_model_id") or "", ms(m.get("started_at")),
                    up if up and up != os.path.basename(base) else "")
            r.at(r.start)
            where = glob.glob("%s/*/%s/updates.jsonl" % (glob.escape(root), glob.escape(id)))
            chunk = False
            for o in tail(where[0]) if where else []:
                u, t = (o.get("params") or {}).get("update") or {}, ms(o.get("timestamp"))
                k = u.get("sessionUpdate")
                r.at(t)
                if k == "agent_message_chunk":
                    r.text = (r.text if chunk else "") + flat(u.get("content"))
                elif k == "tool_call":
                    r.call(u.get("toolCallId"), u.get("title") or u.get("kind"), u.get("rawInput"), t)
                elif k == "tool_call_update" and u.get("status") in ("completed", "failed"):
                    r.result(u.get("toolCallId"), u["status"] == "failed", t)
                chunk = k == "agent_message_chunk"
            if where:
                try:
                    with open(os.path.join(os.path.dirname(where[0]), "signals.json")) as f:
                        r.tokens = load(f.read()).get("context_tokens_used") or 0
                except OSError:
                    pass
            s = {"completed": "done", "failed": "failed", "cancelled": "cancelled"}.get(m.get("status"))
            if s:
                r.finish(s, ms(m.get("completed_at")))
                r.error = flat(m.get("error"))
            runs.append(r)
        return runs


    # Kimi Code: agents/agent-N/wire.jsonl; the caller's journal says when and how each ran.
    def kimi():
        base = os.path.dirname(os.path.dirname(MAIN))
        if os.path.basename(base) != "agents":
            return []
        runs = {}
        wires = [MAIN] + sorted(glob.glob(glob.escape(base) + "/agent-*/wire.jsonl"), key=mtime)[-AGENTS:]
        ends = {}
        for w in wires:
            by = os.path.basename(os.path.dirname(w))
            for o in tail(w, (b'"subagent.',), MAX_TAIL):
                k, id, t = o.get("type") or "", o.get("subagentId"), ms(o.get("time"))
                if not id or not k.startswith("subagent."):
                    continue
                if k == "subagent.spawned":
                    runs[id] = Run(id, o.get("description") or o.get("subagentName"), o.get("subagentName") or "",
                                   o.get("model") or "", t, "" if by == "main" else by)
                    ends.pop(id, None)
                elif id in runs and k == "subagent.started":
                    runs[id].start = t or runs[id].start
                elif id in runs and k in ("subagent.completed", "subagent.failed", "subagent.cancelled"):
                    ends[id] = (k[9:].replace("completed", "done"), t, o)
        for w in wires[1:]:
            r = runs.get(os.path.basename(os.path.dirname(w)))
            if not r:
                continue
            r.at(r.start)
            for o in tail(w):
                e, t = o.get("event") or {}, ms(o.get("time"))
                r.at(t)
                if o.get("type") == "context.append_loop_event":
                    if e.get("type") == "tool.call":
                        r.call(e.get("toolCallId"), e.get("name"), e.get("args"), t)
                    elif e.get("type") == "tool.result":
                        r.result(e.get("toolCallId"), bool((e.get("result") or {}).get("isError")), t)
                    elif e.get("type") == "content.part" and (e.get("part") or {}).get("type") == "text":
                        r.text = e["part"].get("text") or r.text
                elif o.get("type") == "usage.record":
                    u = o.get("usage") or {}
                    r.tokens = sum(v for v in u.values() if isinstance(v, int)) or r.tokens
        for id, (s, t, o) in ends.items():
            r = runs[id]
            r.finish(s, t)
            r.text = o.get("resultSummary") or r.text
            r.error = flat(o.get("error")) if s == "failed" else ""
        return list(runs.values())


    # omp: <session file, no extension>/<AgentId>.jsonl, a child's own in a folder of its name.
    def omp():
        base, runs = MAIN[:-6], []
        said, title = {}, {}
        for o in tail(MAIN, (b'"async-result"', b'"task"', b'"toolResult"'), 1 << 22):
            d = o.get("details") or (o.get("message") or {}).get("details") or {}
            if not isinstance(d, dict):
                continue
            for j in (d.get("jobs") or []) + (d.get("results") or []) + (d.get("progress") or []):
                if not isinstance(j, dict):
                    continue
                id = str(j.get("agentId") or j.get("id") or j.get("jobId") or "")
                if j.get("description") or j.get("label"):
                    title[id] = j.get("description") or j.get("label")
                st = str(j.get("status") or ("failed" if j.get("exitCode") or j.get("error") else "")).lower()
                st = {"completed": "done", "success": "done", "failed": "failed", "error": "failed",
                      "aborted": "cancelled", "cancelled": "cancelled", "killed": "cancelled"}.get(st)
                if st:
                    said[id] = (st, ms(o.get("timestamp")), flat(j.get("error")))
        files = [p for p in glob.glob(glob.escape(base) + "/**/*.jsonl", recursive=True)
                 if not os.path.basename(p).startswith("__") and os.path.basename(p) != "changes.jsonl"]
        for p in sorted(files, key=mtime)[-AGENTS:]:
            id, up = os.path.basename(p)[:-6], os.path.dirname(p)
            r = Run(id, "", "", "", 0, "" if up == base else os.path.basename(up))
            task = ""
            for o in head(p, 1 << 18)[:6]:
                if o.get("type") == "session":
                    r.start = ms(o.get("timestamp"))
                elif o.get("type") == "session_init":
                    r.kind, r.model, task = o.get("agent") or "", o.get("resolvedModel") or "", o.get("task") or ""
            r.title = title.get(id) or (task if 0 < len(task) <= 120 else id)
            r.at(r.start)
            for o in tail(p, (b'"message"',)):
                m, t = o.get("message"), ms(o.get("timestamp"))
                if o.get("type") != "message" or not isinstance(m, dict):
                    continue
                r.at(t)
                if m.get("role") == "assistant":
                    r.tokens = (m.get("usage") or {}).get("totalTokens") or r.tokens
                    for c in m.get("content") if isinstance(m.get("content"), list) else []:
                        if c.get("type") == "toolCall":
                            r.call(c.get("id"), c.get("name"), c.get("arguments"), t)
                        elif c.get("type") == "text" and str(c.get("text") or "").strip():
                            r.text = c["text"]
                elif m.get("role") == "toolResult":
                    r.result(m.get("toolCallId"), bool(m.get("isError")), t)
            s, final = said.get(id), mtime(p[:-6] + ".md")
            if s and r.wrote <= s[1] + 1500:
                r.finish(s[0], s[1])
                r.error = s[2]
            elif os.path.exists(p + ".tombstone"):
                r.finish("cancelled", mtime(p + ".tombstone"))
            elif final and final + 1500 >= r.wrote:
                r.finish("done", final)
            runs.append(r)
        return runs


    # Hermes: rows of its state.db marked with who delegated them.
    def hermes():
        import sqlite3
        import urllib.parse
        h = os.environ.get("HERMES_HOME") or ""
        db = os.path.join(h if os.path.isabs(h) else os.path.join(HOME, ".hermes"), "state.db")
        if not os.path.exists(db):
            return []
        con = sqlite3.connect("file:%s?mode=ro" % urllib.parse.quote(db), uri=True, timeout=2)
        con.row_factory = sqlite3.Row
        have = {r[1] for r in con.execute("PRAGMA table_info(sessions)")}
        if "model_config" not in have:
            return []
        said, runs = {}, {}
        told = {r[1] for r in con.execute("PRAGMA table_info(async_delegations)")}

        def hear(sid):
            """What a delegator's own messages say of the ones it started."""
            rows = con.execute("SELECT role, content, timestamp FROM messages WHERE session_id = ? AND "
                               "content LIKE '%subagent_id%' ORDER BY id DESC LIMIT 60", (sid,)).fetchall()
            for m in reversed(rows):
                o = load(m["content"]) if m["role"] == "tool" else {}
                for e in o.get("results") or []:
                    if isinstance(e, dict) and e.get("subagent_id"):
                        said[str(e["subagent_id"])] = e
            # Those left in the background report here.
            if {"parent_session_id", "event_json", "result_json"} <= told:
                for d in con.execute("SELECT coalesce(result_json, event_json) FROM async_delegations WHERE parent_session_id = ? "
                                     "ORDER BY rowid DESC LIMIT 60", (sid,)).fetchall():
                    for e in load(d[0] or "").get("results") or []:
                        if isinstance(e, dict) and e.get("subagent_id"):
                            said.setdefault(str(e["subagent_id"]), e)

        def walk(sid, up, depth):
            if depth > 4 or len(runs) >= AGENTS:
                return
            hear(sid)
            for s in con.execute("SELECT * FROM sessions WHERE model_config LIKE '%\"_delegate_from\"%' "
                                 "AND model_config LIKE ? ORDER BY started_at DESC LIMIT ?",
                                 ("%" + sid + "%", AGENTS)).fetchall():
                c = load(s["model_config"])
                if c.get("_delegate_from") != sid:
                    continue
                id = str(c.get("_subagent_id") or s["id"])
                r = runs.get(id)
                if not r:
                    r = runs[id] = Run(id, "", str(c.get("_delegate_role") or ""), s["model"] or "", ms(s["started_at"]), up)
                r.start = min(r.start or ms(s["started_at"]), ms(s["started_at"]))
                r.at(ms(s["started_at"]))
                r.tokens += sum(s[k] or 0 for k in ("input_tokens", "output_tokens", "cache_read_tokens",
                                                    "cache_write_tokens") if k in have)
                goal = con.execute("SELECT content FROM messages WHERE session_id = ? AND role = 'user' "
                                   "ORDER BY id LIMIT 1", (s["id"],)).fetchone()
                r.title = r.title or next((l for l in flat(goal and goal[0]).splitlines() if l.strip()), "")
                gave_up = ""
                for m in reversed(con.execute("SELECT * FROM messages WHERE session_id = ? ORDER BY id DESC LIMIT 60",
                                              (s["id"],)).fetchall()):
                    t = ms(m["timestamp"])
                    r.at(t)
                    if m["role"] == "assistant":
                        try:
                            calls = json.loads(m["tool_calls"] or "[]")
                        except (TypeError, ValueError):
                            calls = []
                        for k in calls if isinstance(calls, list) else []:
                            fn = k.get("function") or k
                            r.call(k.get("id"), fn.get("name"), fn.get("arguments"), t)
                        # The turn's own error, where its answer would be.
                        gave_up = m["display_metadata"] if "display_kind" in m.keys() \
                            and m["display_kind"] == "failed_turn" else None
                        if not gave_up:
                            r.text = m["content"] if str(m["content"] or "").strip() else r.text
                    elif m["role"] == "tool":
                        r.result(m["tool_call_id"], False, t)
                if s["ended_at"]:
                    r.finish("failed" if gave_up else "done", ms(s["ended_at"]))
                    r.error = flat(load(gave_up).get("error")) if gave_up else ""
                elif r.state != "running" and ms(s["started_at"]) >= r.end:
                    r.state = "running"
                walk(s["id"], id, depth + 1)

        walk(os.path.basename(MAIN)[:-6], "", 0)
        con.close()
        for id, e in said.items():
            r = runs.get(id)
            if r and r.state != "running" or r and e.get("status") not in (None, "completed"):
                st = {"completed": "done", "interrupted": "cancelled"}.get(e.get("status"), "failed")
                r.finish(st, r.end)
                r.text = e.get("summary") or r.text
                r.error = flat(e.get("error"))
        return list(runs.values())


    # Muse Code: <root session>/subagent/<id>/session.jsonl, an event log like the root's.
    def muse():
        data = os.environ.get("XDG_DATA_HOME") or os.path.join(HOME, ".local", "share")
        sid = os.path.basename(MAIN)[:-6]
        roots = glob.glob("%s/muse/sessions/*/*/*/%s" % (glob.escape(data), glob.escape(sid)))
        if not roots:
            return []

        def events(path, need=(), n=TAIL):
            for o in tail(path, need, n):
                for r in [o] + [load(c.get("record_json") or "") for c in o.get("children") or [] if isinstance(c, dict)]:
                    if isinstance(r.get("payload"), dict):
                        yield r

        runs, known, asked = {}, {}, {}
        logs = sorted(glob.glob(glob.escape(roots[0]) + "/subagent/*/session.jsonl"), key=mtime)[-AGENTS:]
        for log in [roots[0] + "/session.jsonl"] + logs:
            by = os.path.basename(os.path.dirname(log))
            for o in events(log, (b"subagent.control", b"subagent_control"), MAX_TAIL):
                rec = o["payload"].get("record")
                rec = dict(o["payload"], **rec) if isinstance(rec, dict) else o["payload"]
                id = str(rec.get("subagent_id") or "")
                if not id:
                    continue
                k = known.setdefault(id, {"by": by})
                for f in ("description", "objective", "role", "task_name", "definition_name", "agent_path", "model"):
                    if rec.get(f):
                        k[f] = rec[f]
                k["start"] = k.get("start") or ms(o.get("recorded_at"))
                child = rec.get("child_session_id") or rec.get("subagent_session_id")
                if child:
                    k["child"] = str(child)
                t = str(o.get("payload_type") or "")
                if t.endswith("cancel_requested"):
                    k["cancel"] = ms(o.get("recorded_at"))
        who = {k["child"]: k for k in known.values() if k.get("child")}
        for log in logs:
            id = os.path.basename(os.path.dirname(log))
            k = who.get(id, {})
            # "main/count-files/1": the name it was given, unless that's only its role.
            name = ([p for p in str(k.get("agent_path") or "").split("/") if not p.isdigit()] or [""])[-1]
            name = "" if name in ("main", k.get("role")) else name.replace("-", " ").replace("_", " ")
            r = runs[id] = Run(id, k.get("description") or k.get("task_name") or name[:1].upper() + name[1:]
                               or k.get("objective") or "",
                               k.get("definition_name") or k.get("role") or "", k.get("model") or "", k.get("start") or 0,
                               k.get("by") if k.get("by") in {os.path.basename(os.path.dirname(l)) for l in logs} else "")
            if not r.start:
                r.start = next((ms(o.get("recorded_at")) for o in head(log) if o.get("recorded_at")), mtime(log))
            for o in events(log):
                e, t = o["payload"].get("event") or {}, ms(o.get("recorded_at"))
                r.at(t)
                what = e.get("kind")
                if what == "started":
                    r.state, r.end = "running", 0
                    r.title = r.title or flat(e.get("prompt"))
                elif what == "assistant_message_committed":
                    r.text = e.get("text") or r.text
                elif what == "assistant_tool_calls_committed":
                    for c in e.get("tool_calls") or []:
                        r.call(c.get("call_id") or c.get("id"), c.get("name"), c.get("args"), t)
                elif what == "tool_result_batch_committed":
                    for c in e.get("results") or []:
                        r.result(c.get("tool_call_id") or c.get("call_id"), bool(c.get("is_error") or c.get("error")), t)
                elif what == "model_completed":
                    u = e.get("usage") or {}
                    r.tokens = sum(u.get(x) or 0 for x in ("input_tokens", "output_tokens")) or r.tokens
                    r.model = r.model or e.get("model") or ""
                elif what == "terminal":
                    s = str(e.get("terminal") or "")
                    r.finish("done" if s == "completed" else "cancelled" if "cancel" in s or "interrupt" in s else "failed", t)
                    r.error = flat(e.get("reason")) if r.state == "failed" else ""
            if r.state == "running" and k.get("cancel", 0) > r.wrote:
                r.finish("cancelled", k["cancel"])
        return list(runs.values())


    def bromure_subagents():
        try:
            runs = {"claude": claude, "codex": codex, "grok": grok, "kimi": kimi, "omp": omp,
                    "hermes": hermes, "muse": muse}[AGENT]()
        except Exception as e:
            return {"v": 1, "now": NOW, "agents": [], "why": cut(repr(e), 200)}
        out = [r.out() for r in runs]
        for a in out:
            a["sum"] = "%08x" % zlib.crc32(json.dumps(a, sort_keys=True).encode())
        # The running ones, then the newest.
        out.sort(key=lambda a: (a["state"] != "running", -a["start"], a["id"]))
        out = sorted(out[:AGENTS], key=lambda a: (a["start"], a["id"]))
        return {"v": 1, "now": NOW, "agents": [
            {"id": a["id"], "same": 1} if "%s=%s" % (a["id"], a["sum"]) in HELD else a for a in out]}


    print(json.dumps(bromure_subagents(), ensure_ascii=False, separators=(",", ":")))
    """#
}

/// A chat's subagents, read again as often as they can have changed.
@MainActor
final class SubagentsModel: ObservableObject {
    @Published private(set) var agents: [Subagent] = []
    /// The machine's clock less this one's: elapsed times count on its clock.
    private(set) var clockOffset: TimeInterval = 0

    private var path: String?
    private var asking = false
    private var nextAsk = Date.distantPast
    private var expectingUntil = Date.distantPast
    private var starts = 0
    private var counted = (items: -1, last: -1)

    typealias Exec = (_ command: String, _ timeout: Int) async -> String?

    /// Called with every poll of the chat; asks the machine only when due.
    func poll(agent: String?, path: String?, started: Int, items: [TranscriptItem], working: Bool,
              now: Date = Date(), exec: @escaping Exec) async {
        guard let agent, SubagentReader.agents.contains(agent), let path else { return }
        if path != self.path {
            self.path = path
            if !agents.isEmpty { agents = [] }
            (nextAsk, expectingUntil, starts, counted) = (.distantPast, .distantPast, 0, (-1, -1))
        }
        if counted != (items.count, items.last?.id ?? -1) {
            counted = (items.count, items.last?.id ?? -1)
            let n = items.reduce(0) { n, i in
                if case .toolUse(let name, _, _) = i.kind, SubagentReader.starts(name) { return n + 1 }
                return n
            }
            if n != starts {
                starts = n
                nextAsk = .distantPast
                // Its record can take a moment to appear.
                expectingUntil = now.addingTimeInterval(20)
            }
        }
        guard !asking, now >= nextAsk else { return }
        asking = true
        defer { asking = false }
        let began = Date()
        guard let answer = await ask(agent, path, started, exec), path == self.path else {
            nextAsk = Date().addingTimeInterval(15)
            return
        }
        clockOffset = answer.now.timeIntervalSinceNow
        if answer.agents != agents { agents = answer.agents }
        let busy = agents.contains { $0.state == .running } || Date() < expectingUntil
        // A slow link is asked less often.
        let pause = busy ? max(1.5, Date().timeIntervalSince(began) * 4)
            : working && !agents.isEmpty ? 6 : agents.isEmpty && starts == 0 ? .infinity : 30
        nextAsk = pause.isFinite ? Date().addingTimeInterval(pause) : .distantFuture
    }

    private func ask(_ agent: String, _ path: String, _ started: Int, _ exec: Exec) async -> SubagentReader.Answer? {
        let held = agents
        for script in [false, true] {
            guard let cmd = SubagentReader.command(agent: agent, transcript: path, started: started, held: held, script: script),
                  let out = await exec(cmd, 20) else { return nil }
            switch SubagentReader.parse(out, held: held) {
            case .agents(let a): return a
            case .sendScript: continue
            case .nothing: return nil
            }
        }
        return nil
    }

    /// For previews.
    func show(_ list: [Subagent]) { agents = list }
}
