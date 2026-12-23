package transcripts

import (
	"bytes"
	"encoding/json"
	"fmt"
	"hash/crc32"
	"io"
	"math"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"time"
	"unicode/utf8"
)

// What the agents a session started are doing: SubagentReader.python
// (Sources/AgentCoding/Subagents.swift) in Go, for a machine with no Python
// that can read Git Bash's paths. Both are held to the same recorded
// sessions (Tests/Fixtures/subagents).

const (
	subTail    = 1 << 19
	subMaxTail = 1 << 23
	subSteps   = 12
	subAgents  = 48
)

type rec = map[string]any

type subStep struct {
	N string `json:"n"`
	D string `json:"d"`
	H int    `json:"h,omitempty"`
	R int    `json:"r,omitempty"`
	E int    `json:"e,omitempty"`
}

type subRun struct {
	ID     string     `json:"id"`
	Parent string     `json:"parent"`
	Title  string     `json:"title"`
	Kind   string     `json:"kind"`
	Model  string     `json:"model"`
	State  string     `json:"state"`
	Start  int64      `json:"start"`
	End    int64      `json:"end"`
	Tokens int64      `json:"tokens"`
	Calls  int        `json:"calls"`
	Text   string     `json:"text"`
	Error  string     `json:"error"`
	Steps  []*subStep `json:"steps"`
	Sum    string     `json:"sum,omitempty"`

	wrote int64
	open  map[string]*subStep
}

// SubagentQuery is one question: the agent, its transcript (a real path),
// when its process started (epoch seconds, 0: unknown), the "id=sum" pairs
// the client holds, and the time (ms).
type SubagentQuery struct {
	Agent, Transcript string
	Started           int64
	Held              []string
	Now               int64
}

type subReader struct {
	q    SubagentQuery
	main string
}

// Subagents answers as the Python does: one line of JSON.
func Subagents(q SubagentQuery) (out []byte) {
	fail := func(why string) []byte {
		b, _ := json.Marshal(rec{"v": 1, "now": q.Now, "agents": []any{}, "why": subCut(why, 200)})
		return b
	}
	defer func() {
		if r := recover(); r != nil {
			out = fail(fmt.Sprint(r))
		}
	}()
	s := &subReader{q: q, main: q.Transcript}
	var runs []*subRun
	switch q.Agent {
	case "claude":
		runs = s.claude()
	case "codex":
		runs = s.codex()
	case "grok":
		runs = s.grok()
	case "kimi":
		runs = s.kimi()
	case "omp":
		runs = s.omp()
	case "muse":
		runs = s.muse()
	default:
		return fail("unknown agent")
	}
	for _, r := range runs {
		s.settle(r)
	}
	// The running ones, then the newest.
	sort.Slice(runs, func(i, j int) bool {
		a, b := runs[i], runs[j]
		if (a.State == "running") != (b.State == "running") {
			return a.State == "running"
		}
		if a.Start != b.Start {
			return a.Start > b.Start
		}
		return a.ID < b.ID
	})
	if len(runs) > subAgents {
		runs = runs[:subAgents]
	}
	sort.Slice(runs, func(i, j int) bool {
		if runs[i].Start != runs[j].Start {
			return runs[i].Start < runs[j].Start
		}
		return runs[i].ID < runs[j].ID
	})
	held := map[string]bool{}
	for _, h := range q.Held {
		held[h] = true
	}
	list := []any{}
	for _, r := range runs {
		b, _ := json.Marshal(r)
		r.Sum = fmt.Sprintf("%08x", crc32.ChecksumIEEE(b))
		if held[r.ID+"="+r.Sum] {
			list = append(list, rec{"id": r.ID, "same": 1})
		} else {
			list = append(list, r)
		}
	}
	b, err := json.Marshal(rec{"v": 1, "now": q.Now, "agents": list})
	if err != nil {
		return fail(err.Error())
	}
	return b
}

// settle is Run.out: the limits, and the ones left behind.
func (s *subReader) settle(r *subRun) {
	if r.State == "running" && r.wrote > 0 && (r.wrote < s.q.Started*1000 || s.q.Now-r.wrote > 7200000) {
		r.finish("stopped", r.wrote)
	}
	if r.State != "running" {
		for _, st := range r.Steps {
			st.R = 0
		}
	} else {
		r.End = 0
	}
	r.Title = subCut(strings.Join(strings.Fields(r.Title), " "), 200)
	r.Kind, r.Model = subCut(r.Kind, 60), subCut(r.Model, 80)
	r.Text, r.Error = subCut(r.Text, 1500), subCut(r.Error, 400)
	if len(r.Steps) > subSteps {
		r.Steps = r.Steps[len(r.Steps)-subSteps:]
	}
	if r.Steps == nil {
		r.Steps = []*subStep{}
	}
}

func newRun(id, title, kind, model string, start int64, parent string) *subRun {
	return &subRun{ID: id, Title: title, Kind: kind, Model: model, Start: start, Parent: parent,
		State: "running", open: map[string]*subStep{}}
}

func (r *subRun) at(t int64) { r.wrote = max(r.wrote, t) }

func (r *subRun) call(id, name string, args any, t int64) {
	st := subStepOf(name, args)
	st.R = 1
	r.Calls++
	r.Steps = append(r.Steps, st)
	r.open[id] = st
	r.at(t)
}

func (r *subRun) result(id string, failed bool, t int64) {
	if st := r.open[id]; st != nil {
		delete(r.open, id)
		st.R = 0
		if failed {
			st.E = 1
		}
	}
	r.at(t)
}

func (r *subRun) finish(state string, t int64) {
	r.State, r.End = state, t
	if t == 0 {
		r.End = r.wrote
	}
}

// --- Values ----------------------------------------------------------------

func str(v any) string {
	switch x := v.(type) {
	case string:
		return x
	case float64:
		if x == math.Trunc(x) && math.Abs(x) < 1e15 {
			return fmt.Sprint(int64(x))
		}
		return fmt.Sprint(x)
	}
	return ""
}

func obj(v any) rec {
	m, _ := v.(map[string]any)
	return m
}

func arr(v any) []any {
	a, _ := v.([]any)
	return a
}

func num(v any) int64 {
	f, _ := v.(float64)
	if math.IsNaN(f) || math.Abs(f) > 1e15 {
		return 0
	}
	return int64(f)
}

func truthy(v any) bool {
	switch x := v.(type) {
	case nil:
		return false
	case bool:
		return x
	case string:
		return x != ""
	case float64:
		return x != 0
	case []any:
		return len(x) > 0
	case map[string]any:
		return len(x) > 0
	}
	return true
}

func first(v ...string) string {
	for _, s := range v {
		if s != "" {
			return s
		}
	}
	return ""
}

var isoRe = regexp.MustCompile(`^(\d{4}-\d\d-\d\d)[T ](\d\d:\d\d:\d\d)(\.\d+)?(Z|[+-]\d\d:?\d\d)?`)

func msOf(v any) int64 {
	if t, ok := v.(float64); ok {
		switch {
		case math.IsNaN(t) || math.Abs(t) > 1e18:
			return 0
		case t < 1e11:
			return int64(t * 1000)
		case t < 1e14:
			return int64(t)
		default:
			return int64(t / 1000)
		}
	}
	m := isoRe.FindStringSubmatch(str(v))
	if m == nil {
		return 0
	}
	zone := m[4]
	if zone == "" {
		zone = "Z"
	} else if len(zone) == 5 {
		zone = zone[:3] + ":" + zone[3:]
	}
	t, err := time.Parse(time.RFC3339Nano, m[1]+"T"+m[2]+m[3]+zone)
	if err != nil {
		return 0
	}
	return t.UnixMilli()
}

func flat(v any) string {
	switch x := v.(type) {
	case string:
		return x
	case []any:
		var out []string
		for _, e := range x {
			if t := flat(e); t != "" {
				out = append(out, t)
			}
		}
		return strings.Join(out, "\n")
	case map[string]any:
		for _, k := range []string{"text", "content", "output", "result", "message"} {
			if truthy(x[k]) {
				return flat(x[k])
			}
		}
	}
	return ""
}

func subCut(s string, n int) string {
	s = strings.TrimSpace(s)
	if utf8.RuneCountInString(s) <= n {
		return s
	}
	return string([]rune(s)[:n-1]) + "…"
}

var subKeys = []string{"file_path", "target_file", "path", "notebook_path", "command", "cmd", "pattern", "query", "url",
	"target_directory", "objective", "goal", "task_name", "prompt", "message", "name"}

func subStepOf(name string, args any) *subStep {
	if a, ok := args.(string); ok {
		o := parseRec([]byte(a))
		if len(o) == 0 {
			o = rec{"command": a}
		}
		args = o
	}
	m := obj(args)
	oneLine := func(s string) string { return subCut(strings.Join(strings.Fields(s), " "), 160) }
	if said, _ := m["description"].(string); strings.TrimSpace(said) != "" {
		return &subStep{N: name, D: oneLine(said), H: 1}
	}
	for _, k := range subKeys {
		v := m[k]
		if a, ok := v.([]any); ok {
			var parts []string
			for _, e := range a {
				parts = append(parts, str(e))
			}
			v = strings.Join(parts, " ")
		}
		if t, _ := v.(string); strings.TrimSpace(t) != "" {
			return &subStep{N: name, D: oneLine(t)}
		}
	}
	return &subStep{N: name}
}

// --- Files -----------------------------------------------------------------

func parseRec(line []byte) rec {
	var o map[string]any
	if json.Unmarshal(line, &o) != nil {
		return nil
	}
	return o
}

func fileMs(p string) int64 {
	st, err := os.Stat(p)
	if err != nil {
		return 0
	}
	return st.ModTime().UnixMilli()
}

func readJSON(p string) rec {
	b, err := os.ReadFile(p)
	if err != nil {
		return nil
	}
	return parseRec(b)
}

// headRecs is the file's first whole records.
func headRecs(p string, n int64) []rec {
	f, err := os.Open(p)
	if err != nil {
		return nil
	}
	defer f.Close()
	b, _ := io.ReadAll(io.LimitReader(f, n))
	if !bytes.Contains(b, []byte("\n")) {
		more, _ := io.ReadAll(io.LimitReader(f, subMaxTail))
		b = append(b, more...)
	}
	if cut := bytes.LastIndexByte(b, '\n'); cut >= 0 {
		b = b[:cut]
	}
	var out []rec
	for _, l := range bytes.Split(b, []byte("\n")) {
		if len(bytes.TrimSpace(l)) > 0 {
			out = append(out, parseRec(l))
		}
	}
	return out
}

// tailRecs is the file's last records (those holding one of need), read
// further back while none was found.
func tailRecs(p string, n int64, need ...string) []rec {
	f, err := os.Open(p)
	if err != nil {
		return nil
	}
	defer f.Close()
	st, err := f.Stat()
	if err != nil {
		return nil
	}
	size := st.Size()
	for {
		at := max(0, size-n)
		b := make([]byte, size-at)
		k, err := f.ReadAt(b, at)
		if err != nil && err != io.EOF {
			return nil
		}
		b = b[:k]
		if at > 0 {
			b = b[bytes.IndexByte(b, '\n')+1:]
		}
		var lines [][]byte
		for _, l := range bytes.Split(b, []byte("\n")) {
			ok := len(need) == 0
			for _, w := range need {
				ok = ok || bytes.Contains(l, []byte(w))
			}
			if ok && len(bytes.TrimSpace(l)) > 0 {
				lines = append(lines, l)
			}
		}
		if len(lines) > 1 || at == 0 || n >= subMaxTail {
			var out []rec
			for _, l := range lines {
				if o := parseRec(l); len(o) > 0 {
					out = append(out, o)
				}
			}
			return out
		}
		n *= 4
	}
}

// byAge sorts oldest first and keeps the newest n.
func byAge(files []string, n int) []string {
	at := map[string]int64{}
	for _, f := range files {
		at[f] = fileMs(f)
	}
	sort.SliceStable(files, func(i, j int) bool { return at[files[i]] < at[files[j]] })
	if len(files) > n {
		files = files[len(files)-n:]
	}
	return files
}

// under lists the files below dir whose names fit.
func under(dir string, fits func(string) bool) []string {
	var out []string
	_ = filepath.WalkDir(dir, func(p string, d os.DirEntry, err error) error {
		if err == nil && !d.IsDir() && fits(d.Name()) {
			out = append(out, p)
		}
		return nil
	})
	return out
}

// inEach is dir/*/name, no pattern characters read into dir.
func inEach(dir, name string) []string {
	items, _ := os.ReadDir(dir)
	var out []string
	for _, it := range items {
		p := filepath.Join(dir, it.Name(), name)
		if _, err := os.Stat(p); err == nil {
			out = append(out, p)
		}
	}
	return out
}

func parentName(p string) string { return filepath.Base(filepath.Dir(p)) }

// --- Claude Code -----------------------------------------------------------

func tagged(s, tag string) string {
	_, rest, ok := strings.Cut(s, "<"+tag+">")
	if !ok {
		return ""
	}
	in, _, ok := strings.Cut(rest, "</"+tag+">")
	if !ok {
		return ""
	}
	return in
}

type verdict struct {
	state string
	at    int64
	why   string
}

func (s *subReader) claude() []*subRun {
	var runs []*subRun
	callOf := map[string]string{}
	files := under(filepath.Join(strings.TrimSuffix(s.main, ".jsonl"), "subagents"), func(n string) bool {
		return strings.HasPrefix(n, "agent-") && strings.HasSuffix(n, ".jsonl")
	})
	for _, p := range byAge(files, subAgents) {
		meta := readJSON(strings.TrimSuffix(p, ".jsonl") + ".meta.json")
		var began int64
		for _, o := range headRecs(p, 65536) {
			if truthy(o["timestamp"]) {
				began = msOf(o["timestamp"])
				break
			}
		}
		id := strings.TrimSuffix(strings.TrimPrefix(filepath.Base(p), "agent-"), ".jsonl")
		r := newRun(id, str(meta["description"]), str(meta["agentType"]), "", began, "")
		mine := str(meta["toolUseId"])
		callOf[id] = mine
		ended := ""
		for _, o := range tailRecs(p, subTail, `"message"`) {
			m, t, kind := obj(o["message"]), msOf(o["timestamp"]), str(o["type"])
			if m == nil || (kind != "assistant" && kind != "user") {
				continue
			}
			r.at(t)
			parts, ok := m["content"].([]any)
			if !ok {
				parts = []any{rec{"type": "text", "text": m["content"]}}
			}
			ended = ""
			if kind == "assistant" {
				r.Model = first(str(m["model"]), r.Model)
				u := obj(m["usage"])
				if n := num(u["input_tokens"]) + num(u["cache_creation_input_tokens"]) +
					num(u["cache_read_input_tokens"]) + num(u["output_tokens"]); n > 0 {
					r.Tokens = n
				}
				for _, c := range parts {
					c := obj(c)
					if str(c["type"]) == "tool_use" && (mine == "" || str(c["id"]) != mine) {
						r.call(str(c["id"]), str(c["name"]), c["input"], t)
					} else if str(c["type"]) == "text" && strings.TrimSpace(str(c["text"])) != "" {
						r.Text = str(c["text"])
					}
				}
				switch str(m["stop_reason"]) {
				case "end_turn", "stop_sequence", "max_tokens", "refusal":
					ended = "done"
					if truthy(o["isApiErrorMessage"]) {
						ended = "failed"
					}
				}
				continue
			}
			for _, c := range parts {
				c := obj(c)
				if str(c["type"]) == "tool_result" {
					r.result(str(c["tool_use_id"]), truthy(c["is_error"]), t)
				} else if strings.HasPrefix(str(c["text"]), "[Request interrupted") {
					ended = "cancelled"
				}
			}
		}
		if ended != "" {
			r.finish(ended, 0)
		}
		r.Title = first(r.Title, r.Kind)
		runs = append(runs, r)
	}
	// What the parent was told: a task stopped or failed, or a call that did.
	said := map[string]verdict{}
	for _, o := range tailRecs(s.main, 1<<22, "<task-notification>", `"tool_result"`) {
		t := msOf(o["timestamp"])
		body := o["content"]
		if m := obj(o["message"]); m != nil {
			body = m["content"]
		}
		if str(o["type"]) == "user" && str(obj(o["toolUseResult"])["status"]) != "async_launched" {
			for _, c := range arr(body) {
				if c := obj(c); str(c["type"]) == "tool_result" {
					st := "done"
					if truthy(c["is_error"]) {
						st = "failed"
					}
					said[str(c["tool_use_id"])] = verdict{st, t, ""}
				}
			}
		}
		text := flat(body)
		if !strings.HasPrefix(strings.TrimLeft(text, " \t\r\n"), "<task-notification>") {
			continue
		}
		for _, n := range strings.Split(text, "<task-notification>")[1:] {
			st := "cancelled"
			switch strings.TrimSpace(tagged(n, "status")) {
			case "completed":
				st = "done"
			case "failed":
				st = "failed"
			}
			said[strings.TrimSpace(tagged(n, "task-id"))] = verdict{st, t, tagged(n, "summary")}
		}
	}
	for _, r := range runs {
		v, ok := said[r.ID]
		if !ok && callOf[r.ID] != "" {
			v, ok = said[callOf[r.ID]]
		}
		// Written to since: it was started again.
		if !ok || r.wrote > v.at+1500 {
			continue
		}
		if v.state != "done" {
			r.finish(v.state, v.at)
			if v.state == "failed" {
				r.Error = v.why
			}
		} else if r.State == "running" {
			r.finish("done", v.at)
		}
	}
	return runs
}

// --- Codex -----------------------------------------------------------------

func spawnOf(m rec) rec { return obj(obj(obj(m["source"])["subagent"])["thread_spawn"]) }

func stamp(p string) string {
	n := filepath.Base(p)
	if len(n) > 27 {
		n = n[:27]
	}
	return n
}

func (s *subReader) codex() []*subRun {
	me := ""
	for _, o := range headRecs(s.main, 65536) {
		if str(o["type"]) == "session_meta" {
			me = str(obj(o["payload"])["id"])
			break
		}
	}
	root := filepath.Dir(filepath.Dir(filepath.Dir(filepath.Dir(s.main))))
	if me == "" || root == s.main {
		return nil
	}
	since := stamp(s.main)
	files := under(root, func(n string) bool {
		return strings.HasPrefix(n, "rollout-") && strings.HasSuffix(n, ".jsonl") && stamp(n) >= since
	})
	type thread struct {
		p, up string
		m     rec
	}
	threads, order := map[string]thread{}, []string{}
	for _, p := range byAge(files, 300) {
		if p == s.main {
			continue
		}
		h := headRecs(p, 65536)
		if len(h) == 0 {
			continue
		}
		m := obj(h[0]["payload"])
		up := first(str(m["parent_thread_id"]), str(spawnOf(m)["parent_thread_id"]))
		if id := str(m["id"]); id != "" && up != "" {
			threads[id] = thread{p, up, m}
			order = append(order, id)
		}
	}
	var runs []*subRun
	for _, id := range order {
		th := threads[id]
		top, seen := th.up, map[string]bool{id: true}
		for top != me && threads[top].p != "" && !seen[top] {
			seen[top] = true
			top = threads[top].up
		}
		if top != me {
			continue
		}
		spawn := spawnOf(th.m)
		path := first(str(th.m["agent_path"]), str(spawn["agent_path"]))
		name := strings.ReplaceAll(path[strings.LastIndex(path, "/")+1:], "_", " ")
		name = capital(first(name, str(th.m["agent_nickname"]), str(spawn["agent_nickname"])))
		up := th.up
		if up == me {
			up = ""
		}
		r := newRun(id, name, first(str(th.m["agent_role"]), str(spawn["agent_role"])), "", msOf(th.m["timestamp"]), up)
		skip := num(th.m["subagent_history_start_ordinal"])
		for _, o := range tailRecs(th.p, subTail) {
			if n := num(o["ordinal"]); skip > 0 && n > 0 && n < skip {
				continue
			}
			t, b := msOf(o["timestamp"]), obj(o["payload"])
			r.at(t)
			kind, call := str(b["type"]), str(b["call_id"])
			switch str(o["type"]) {
			case "turn_context":
				r.Model = first(str(b["model"]), r.Model)
			case "response_item":
				switch kind {
				case "function_call", "custom_tool_call":
					args := b["arguments"]
					if !truthy(args) {
						args = b["input"]
					}
					r.call(call, str(b["name"]), args, t)
				case "local_shell_call":
					r.call(call, "shell", b["action"], t)
				case "web_search_call":
					r.Calls++
					r.Steps = append(r.Steps, subStepOf("web_search", b["action"]))
				case "function_call_output", "custom_tool_call_output":
					ok, isBool := obj(b["output"])["success"].(bool)
					r.result(call, isBool && !ok, t)
				case "message":
					if str(b["role"]) == "assistant" {
						r.Text = first(flat(b["content"]), r.Text)
					}
				}
			case "event_msg":
				switch kind {
				case "task_started", "turn_started":
					r.State, r.End, r.Error = "running", 0, ""
				case "task_complete", "turn_complete":
					r.Text = first(str(b["last_agent_message"]), r.Text)
					st := "done"
					if truthy(b["error"]) {
						st = "failed"
					}
					r.finish(st, t)
					r.Error = flat(b["error"])
				case "turn_aborted":
					r.finish("cancelled", t)
				case "token_count":
					if n := num(obj(obj(b["info"])["total_token_usage"])["total_tokens"]); n > 0 {
						r.Tokens = n
					}
				case "user_message":
					r.Title = first(r.Title, str(b["message"]))
				}
			}
		}
		runs = append(runs, r)
	}
	return runs
}

// --- Grok ------------------------------------------------------------------

func (s *subReader) grok() []*subRun {
	base := filepath.Dir(s.main)
	root := filepath.Dir(filepath.Dir(base))
	var runs []*subRun
	for _, p := range byAge(inEach(filepath.Join(base, "subagents"), "meta.json"), subAgents) {
		m := readJSON(p)
		if m == nil {
			continue
		}
		id := first(str(m["child_session_id"]), str(m["subagent_id"]), parentName(p))
		up := str(m["parent_session_id"])
		if up == filepath.Base(base) {
			up = ""
		}
		r := newRun(id, first(str(m["description"]), str(m["prompt"])), str(m["subagent_type"]),
			str(m["effective_model_id"]), msOf(m["started_at"]), up)
		r.at(r.Start)
		if id == filepath.Base(id) {
			if where := inEach(root, filepath.Join(id, "updates.jsonl")); len(where) > 0 {
				chunk := false
				for _, o := range tailRecs(where[0], subTail) {
					u, t := obj(obj(o["params"])["update"]), msOf(o["timestamp"])
					k, call := str(u["sessionUpdate"]), str(u["toolCallId"])
					r.at(t)
					switch k {
					case "agent_message_chunk":
						if !chunk {
							r.Text = ""
						}
						r.Text += flat(u["content"])
					case "tool_call":
						r.call(call, first(str(u["title"]), str(u["kind"])), u["rawInput"], t)
					case "tool_call_update":
						if st := str(u["status"]); st == "completed" || st == "failed" {
							r.result(call, st == "failed", t)
						}
					}
					chunk = k == "agent_message_chunk"
				}
				r.Tokens = num(readJSON(filepath.Join(filepath.Dir(where[0]), "signals.json"))["context_tokens_used"])
			}
		}
		switch st := str(m["status"]); st {
		case "completed", "failed", "cancelled":
			if st == "completed" {
				st = "done"
			}
			r.finish(st, msOf(m["completed_at"]))
			r.Error = flat(m["error"])
		}
		runs = append(runs, r)
	}
	return runs
}

// --- Kimi Code -------------------------------------------------------------

func (s *subReader) kimi() []*subRun {
	base := filepath.Dir(filepath.Dir(s.main))
	if filepath.Base(base) != "agents" {
		return nil
	}
	var own []string
	for _, p := range inEach(base, "wire.jsonl") {
		if strings.HasPrefix(parentName(p), "agent-") {
			own = append(own, p)
		}
	}
	own = byAge(own, subAgents)
	type end struct {
		state string
		at    int64
		o     rec
	}
	runs, ends, order := map[string]*subRun{}, map[string]end{}, []string{}
	for _, w := range append([]string{s.main}, own...) {
		by := parentName(w)
		if by == "main" {
			by = ""
		}
		for _, o := range tailRecs(w, subMaxTail, `"subagent.`) {
			k, id, t := str(o["type"]), str(o["subagentId"]), msOf(o["time"])
			if id == "" {
				continue
			}
			if k == "subagent.spawned" {
				if runs[id] == nil {
					order = append(order, id)
				}
				runs[id] = newRun(id, first(str(o["description"]), str(o["subagentName"])), str(o["subagentName"]), str(o["model"]), t, by)
				delete(ends, id)
				continue
			}
			r := runs[id]
			if r == nil {
				continue
			}
			switch k {
			case "subagent.started":
				if t > 0 {
					r.Start = t
				}
			case "subagent.completed":
				ends[id] = end{"done", t, o}
			case "subagent.failed", "subagent.cancelled":
				ends[id] = end{k[len("subagent."):], t, o}
			}
		}
	}
	for _, w := range own {
		r := runs[parentName(w)]
		if r == nil {
			continue
		}
		r.at(r.Start)
		for _, o := range tailRecs(w, subTail) {
			e, t := obj(o["event"]), msOf(o["time"])
			r.at(t)
			switch str(o["type"]) {
			case "context.append_loop_event":
				switch str(e["type"]) {
				case "tool.call":
					r.call(str(e["toolCallId"]), str(e["name"]), e["args"], t)
				case "tool.result":
					r.result(str(e["toolCallId"]), truthy(obj(e["result"])["isError"]), t)
				case "content.part":
					if part := obj(e["part"]); str(part["type"]) == "text" {
						r.Text = first(str(part["text"]), r.Text)
					}
				}
			case "usage.record":
				var n int64
				for _, v := range obj(o["usage"]) {
					n += num(v)
				}
				if n > 0 {
					r.Tokens = n
				}
			}
		}
	}
	var out []*subRun
	for _, id := range order {
		r := runs[id]
		if e, ok := ends[id]; ok {
			r.finish(e.state, e.at)
			r.Text = first(str(e.o["resultSummary"]), r.Text)
			if e.state == "failed" {
				r.Error = flat(e.o["error"])
			}
		}
		out = append(out, r)
	}
	return out
}

// --- omp -------------------------------------------------------------------

func (s *subReader) omp() []*subRun {
	base := strings.TrimSuffix(s.main, ".jsonl")
	said, title := map[string]verdict{}, map[string]string{}
	for _, o := range tailRecs(s.main, 1<<22, `"async-result"`, `"task"`, `"toolResult"`) {
		d := obj(o["details"])
		if len(d) == 0 {
			d = obj(obj(o["message"])["details"])
		}
		for _, j := range append(append(append([]any{}, arr(d["jobs"])...), arr(d["results"])...), arr(d["progress"])...) {
			j := obj(j)
			if j == nil {
				continue
			}
			id := first(str(j["agentId"]), str(j["id"]), str(j["jobId"]))
			if t := first(str(j["description"]), str(j["label"])); t != "" {
				title[id] = t
			}
			st := strings.ToLower(str(j["status"]))
			if st == "" && (truthy(j["exitCode"]) || truthy(j["error"])) {
				st = "failed"
			}
			switch st {
			case "completed", "success":
				st = "done"
			case "failed", "error":
				st = "failed"
			case "aborted", "cancelled", "killed":
				st = "cancelled"
			default:
				continue
			}
			said[id] = verdict{st, msOf(o["timestamp"]), flat(j["error"])}
		}
	}
	files := under(base, func(n string) bool {
		return strings.HasSuffix(n, ".jsonl") && !strings.HasPrefix(n, "__") && n != "changes.jsonl"
	})
	var runs []*subRun
	for _, p := range byAge(files, subAgents) {
		id, up := strings.TrimSuffix(filepath.Base(p), ".jsonl"), filepath.Dir(p)
		if up == base {
			up = ""
		} else {
			up = filepath.Base(up)
		}
		r, task := newRun(id, "", "", "", 0, up), ""
		for i, o := range headRecs(p, 1<<18) {
			if i == 6 {
				break
			}
			switch str(o["type"]) {
			case "session":
				r.Start = msOf(o["timestamp"])
			case "session_init":
				r.Kind, r.Model, task = str(o["agent"]), str(o["resolvedModel"]), str(o["task"])
			}
		}
		if utf8.RuneCountInString(task) > 120 {
			task = ""
		}
		r.Title = first(title[id], task, id)
		r.at(r.Start)
		for _, o := range tailRecs(p, subTail, `"message"`) {
			m, t := obj(o["message"]), msOf(o["timestamp"])
			if str(o["type"]) != "message" || m == nil {
				continue
			}
			r.at(t)
			switch str(m["role"]) {
			case "assistant":
				if n := num(obj(m["usage"])["totalTokens"]); n > 0 {
					r.Tokens = n
				}
				for _, c := range arr(m["content"]) {
					c := obj(c)
					if str(c["type"]) == "toolCall" {
						r.call(str(c["id"]), str(c["name"]), c["arguments"], t)
					} else if str(c["type"]) == "text" && strings.TrimSpace(str(c["text"])) != "" {
						r.Text = str(c["text"])
					}
				}
			case "toolResult":
				r.result(str(m["toolCallId"]), truthy(m["isError"]), t)
			}
		}
		v, ok := said[id]
		final, gone := fileMs(strings.TrimSuffix(p, ".jsonl")+".md"), fileMs(p+".tombstone")
		if ok && r.wrote <= v.at+1500 {
			r.finish(v.state, v.at)
			r.Error = v.why
		} else if gone > 0 {
			r.finish("cancelled", gone)
		} else if final > 0 && final+1500 >= r.wrote {
			r.finish("done", final)
		}
		runs = append(runs, r)
	}
	return runs
}

// --- Muse Code -------------------------------------------------------------

func museEvents(p string, n int64, need ...string) []rec {
	var out []rec
	for _, o := range tailRecs(p, n, need...) {
		all := []rec{o}
		for _, c := range arr(o["children"]) {
			all = append(all, parseRec([]byte(str(obj(c)["record_json"]))))
		}
		for _, r := range all {
			if obj(r["payload"]) != nil {
				out = append(out, r)
			}
		}
	}
	return out
}

// museName is the name in "main/count-files/1", unless it's only its role.
func museName(k map[string]string) string {
	parts := strings.Split(k["agent_path"], "/")
	for i := len(parts) - 1; i >= 0; i-- {
		if p := parts[i]; strings.Trim(p, "0123456789") != "" || p == "" && len(parts) == 1 {
			if p == "main" || p == k["role"] {
				return ""
			}
			return capital(strings.NewReplacer("-", " ", "_", " ").Replace(p))
		}
	}
	return ""
}

func capital(s string) string {
	c := []rune(s)
	if len(c) == 0 {
		return ""
	}
	return strings.ToUpper(string(c[:1])) + string(c[1:])
}

func (s *subReader) muse() []*subRun {
	home, _ := os.UserHomeDir()
	data := first(os.Getenv("XDG_DATA_HOME"), filepath.Join(home, ".local", "share"))
	sid := strings.TrimSuffix(filepath.Base(s.main), ".jsonl")
	root := ""
	for _, y := range dirs(filepath.Join(data, "muse", "sessions")) {
		for _, m := range dirs(y) {
			for _, d := range dirs(m) {
				if st, err := os.Stat(filepath.Join(d, sid)); err == nil && st.IsDir() && root == "" {
					root = filepath.Join(d, sid)
				}
			}
		}
	}
	if root == "" {
		return nil
	}
	logs := byAge(inEach(filepath.Join(root, "subagent"), "session.jsonl"), subAgents)
	ids := map[string]bool{}
	for _, l := range logs {
		ids[parentName(l)] = true
	}
	known := map[string]map[string]string{}
	when := map[string][2]int64{} // start, cancel asked
	for _, log := range append([]string{filepath.Join(root, "session.jsonl")}, logs...) {
		for _, o := range museEvents(log, subMaxTail, "subagent.control", "subagent_control") {
			p := obj(o["payload"])
			inner := obj(p["record"])
			get := func(k string) string {
				if v, ok := inner[k]; ok {
					return str(v)
				}
				return str(p[k])
			}
			id := get("subagent_id")
			if id == "" {
				continue
			}
			k := known[id]
			if k == nil {
				k = map[string]string{"by": parentName(log)}
				known[id] = k
			}
			for _, f := range []string{"description", "objective", "role", "task_name", "definition_name", "agent_path", "model"} {
				if v := get(f); v != "" {
					k[f] = v
				}
			}
			w := when[id]
			if w[0] == 0 {
				w[0] = msOf(o["recorded_at"])
			}
			if child := first(get("child_session_id"), get("subagent_session_id")); child != "" {
				k["child"] = child
			}
			if strings.HasSuffix(str(o["payload_type"]), "cancel_requested") {
				w[1] = msOf(o["recorded_at"])
			}
			when[id] = w
		}
	}
	who, at := map[string]map[string]string{}, map[string][2]int64{}
	for id, k := range known {
		if k["child"] != "" {
			who[k["child"]], at[k["child"]] = k, when[id]
		}
	}
	var runs []*subRun
	for _, log := range logs {
		id := parentName(log)
		k := who[id]
		by := k["by"]
		if !ids[by] {
			by = ""
		}
		r := newRun(id, first(k["description"], k["task_name"], museName(k), k["objective"]), first(k["definition_name"], k["role"]),
			k["model"], at[id][0], by)
		if r.Start == 0 {
			r.Start = fileMs(log)
			for _, o := range headRecs(log, 65536) {
				if truthy(o["recorded_at"]) {
					r.Start = msOf(o["recorded_at"])
					break
				}
			}
		}
		for _, o := range museEvents(log, subTail) {
			e, t := obj(obj(o["payload"])["event"]), msOf(o["recorded_at"])
			r.at(t)
			switch str(e["kind"]) {
			case "started":
				r.State, r.End = "running", 0
				r.Title = first(r.Title, flat(e["prompt"]))
			case "assistant_message_committed":
				r.Text = first(str(e["text"]), r.Text)
			case "assistant_tool_calls_committed":
				for _, c := range arr(e["tool_calls"]) {
					c := obj(c)
					r.call(first(str(c["call_id"]), str(c["id"])), str(c["name"]), c["args"], t)
				}
			case "tool_result_batch_committed":
				for _, c := range arr(e["results"]) {
					c := obj(c)
					r.result(first(str(c["tool_call_id"]), str(c["call_id"])), truthy(c["is_error"]) || truthy(c["error"]), t)
				}
			case "model_completed":
				u := obj(e["usage"])
				if n := num(u["input_tokens"]) + num(u["output_tokens"]); n > 0 {
					r.Tokens = n
				}
				r.Model = first(r.Model, str(e["model"]))
			case "terminal":
				st, how := "failed", str(e["terminal"])
				if how == "completed" {
					st = "done"
				} else if strings.Contains(how, "cancel") || strings.Contains(how, "interrupt") {
					st = "cancelled"
				}
				r.finish(st, t)
				r.Error = ""
				if st == "failed" {
					r.Error = flat(e["reason"])
				}
			}
		}
		if r.State == "running" && at[id][1] > r.wrote {
			r.finish("cancelled", at[id][1])
		}
		runs = append(runs, r)
	}
	return runs
}

func dirs(d string) []string {
	items, _ := os.ReadDir(d)
	var out []string
	for _, it := range items {
		if it.IsDir() {
			out = append(out, filepath.Join(d, it.Name()))
		}
	}
	return out
}
