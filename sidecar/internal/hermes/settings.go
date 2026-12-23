// Package hermes is Bromure's entries in the user's Hermes settings
// (HermesSettings.swift, HermesSetup.swift), its status hook, and its MCP
// servers (HermesMCP.swift). Hermes runs every chat in one background
// gateway, which takes hooks and MCP servers only from its config.yaml: no
// launch flag reaches it. So they go in there, set with Hermes's own `hermes
// config`, one key each: the user's own stay as they are, and
// `bromure-sidecar hermes-cleanup` takes ours out again.
package hermes

import (
	"bytes"
	"encoding/json"
	"path/filepath"
	"reflect"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"
)

// Servers are our MCP servers.
var Servers = []string{"delegation", "display", "browser"}

// Events are the hooks we take, as Profile.hermesHookEvents.
var Events = []string{
	"on_session_open", "on_session_start", "pre_llm_call", "post_llm_call",
	"pre_tool_call", "post_tool_call", "pre_approval_request", "post_approval_response",
	"on_human_input_request", "on_human_input_resolved", "on_session_end",
	"on_session_finalize",
}

func encode(v any) string {
	var b bytes.Buffer
	enc := json.NewEncoder(&b)
	enc.SetEscapeHTML(false)
	_ = enc.Encode(v)
	return strings.TrimSpace(b.String())
}

// Change is one `hermes config` change: Value nil unsets Key.
type Change struct {
	Key   string
	Value *string
}

// hookCommand: forward slashes in double quotes survive both ways Hermes
// splits a command line (POSIX's, and its own on Windows).
func hookCommand(exe string) string { return `"` + filepath.ToSlash(exe) + `" __hook-hermes` }

func isOurHook(h any) bool {
	d, _ := h.(map[string]any)
	c, _ := d["command"].(string)
	return strings.HasSuffix(c, " __hook-hermes")
}

func isOurServer(s any) bool {
	d, _ := s.(map[string]any)
	a, _ := d["args"].([]any)
	return len(a) > 0 && a[0] == "__mcp-hermes"
}

// same: equal as JSON (a number is one whatever its Go type).
func same(a, b any) bool {
	var x, y any
	_ = json.Unmarshal([]byte(encode(a)), &x)
	_ = json.Unmarshal([]byte(encode(b)), &y)
	return reflect.DeepEqual(x, y)
}

// Plan is what brings Hermes's settings to having our entries -- or, exe
// "", to having none -- and the servers that are ours. A server of the
// user's that has our name stays.
func Plan(have, hooks map[string]any, exe string) (changes []Change, ours []string) {
	set := func(key string, v any) {
		s := encode(v)
		changes = append(changes, Change{key, &s})
	}
	for _, name := range Servers {
		now := have[name]
		if exe == "" {
			if isOurServer(now) {
				changes = append(changes, Change{Key: "mcp_servers." + name})
			}
			continue
		}
		if now != nil && !isOurServer(now) {
			continue
		}
		ours = append(ours, name)
		want := map[string]any{"command": exe, "args": []any{"__mcp-hermes", name}}
		if !same(now, want) {
			set("mcp_servers."+name, want)
		}
	}
	events := map[string]bool{}
	all := []string{}
	for _, e := range Events {
		events[e] = true
		all = append(all, e)
	}
	for e := range hooks {
		if !events[e] {
			all = append(all, e)
		}
	}
	sort.Strings(all)
	for _, event := range all {
		list, ok := hooks[event].([]any)
		if !ok && hooks[event] != nil {
			continue
		}
		want := []any{}
		for _, h := range list {
			if !isOurHook(h) {
				want = append(want, h)
			}
		}
		if exe != "" && events[event] {
			want = append(want, map[string]any{"command": hookCommand(exe), "timeout": 20})
		}
		switch {
		case len(list) == len(want) && (len(want) == 0 || same(list, want)):
		case len(want) == 0:
			changes = append(changes, Change{Key: "hooks." + event})
		default:
			set("hooks."+event, want)
		}
	}
	return changes, ours
}

// Approvals is Hermes's list of the hooks the user approved, with ours in
// it (exe "": without); nil when it is so already. Only ours:
// `--accept-hooks` would approve all of them.
func Approvals(list map[string]any, exe string, now time.Time) map[string]any {
	had, _ := list["approvals"].([]any)
	command := hookCommand(exe)
	rows := []any{}
	have := map[string]bool{}
	for _, h := range had {
		d, _ := h.(map[string]any)
		if isOurHook(h) {
			if exe == "" || d["command"] != command {
				continue
			}
			if e, ok := d["event"].(string); ok {
				have[e] = true
			}
		}
		rows = append(rows, h)
	}
	changed := len(rows) != len(had)
	if exe != "" {
		for _, e := range Events {
			if !have[e] {
				rows = append(rows, map[string]any{"event": e, "command": command, "approved_at": now.UTC().Format(time.RFC3339)})
				changed = true
			}
		}
	}
	if !changed {
		return nil
	}
	out := map[string]any{}
	for k, v := range list {
		out[k] = v
	}
	out["approvals"] = rows
	return out
}

// --- tabs --------------------------------------------------------------------

// Tab is the window a chat is in, and the process Hermes was started by
// there: window numbers are used again.
type Tab struct{ Window, PID int }

func (t Tab) String() string { return strconv.Itoa(t.Window) + " " + strconv.Itoa(t.PID) }

var tabRe = regexp.MustCompile(`^(\d{1,9}) (\d{1,9})$`)

func parseTab(s string) (Tab, bool) {
	m := tabRe.FindStringSubmatch(s)
	if m == nil {
		return Tab{}, false
	}
	w, _ := strconv.Atoi(m[1])
	p, _ := strconv.Atoi(m[2])
	return Tab{w, p}, true
}

// tabKey carries a call's tab from our hook to our MCP server.
const tabKey = "_bromure_tab"

// Tagged is the arguments of a call to one of our servers, with its tab;
// nil for any other tool. A tab the agent wrote itself is always replaced.
func Tagged(tool string, args any, tab string, servers []string) map[string]any {
	for _, s := range servers {
		if !strings.HasPrefix(tool, "mcp__"+s+"__") {
			continue
		}
		out := map[string]any{}
		if a, ok := args.(map[string]any); ok {
			for k, v := range a {
				out[k] = v
			}
		}
		out[tabKey] = tab
		return out
	}
	return nil
}

func decode(data []byte) map[string]any {
	d := json.NewDecoder(bytes.NewReader(data))
	d.UseNumber()
	var out map[string]any
	if d.Decode(&out) != nil {
		return nil
	}
	return out
}

// Untagged is the tab a line is for (ok false: none), and the line without it.
func Untagged(line []byte) (tab Tab, ok bool, out []byte) {
	msg := decode(line)
	params, _ := msg["params"].(map[string]any)
	args, _ := params["arguments"].(map[string]any)
	v, tagged := args[tabKey]
	if msg["method"] != "tools/call" || !tagged {
		return Tab{}, false, line
	}
	delete(args, tabKey)
	s, _ := v.(string)
	tab, ok = parseTab(s)
	return tab, ok, []byte(encode(msg))
}
