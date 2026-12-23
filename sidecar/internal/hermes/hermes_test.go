package hermes

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/rderaison/bromure/sidecar/internal/panes"
)

func apply(t *testing.T, changes []Change, servers, hooks map[string]any) {
	t.Helper()
	for _, c := range changes {
		at := servers
		group, key, _ := strings.Cut(c.Key, ".")
		if group == "hooks" {
			at = hooks
		}
		if c.Value == nil {
			delete(at, key)
			continue
		}
		var v any
		if err := json.Unmarshal([]byte(*c.Value), &v); err != nil {
			t.Fatal(err)
		}
		at[key] = v
	}
}

func parse(t *testing.T, s string) map[string]any {
	t.Helper()
	var v map[string]any
	if err := json.Unmarshal([]byte(s), &v); err != nil {
		t.Fatal(err)
	}
	return v
}

// Our entries go in once, follow the program when it moves, and only they
// come out again.
func TestPlan(t *testing.T) {
	const theirServers = `{"display":{"command":"mine"},"github":{"command":"gh-mcp"}}`
	const theirHooks = `{"on_session_end":[{"command":"say hi","timeout":5}],"on_session_reset":[{"command":"say hi"}]}`
	servers, hooks := parse(t, theirServers), parse(t, theirHooks)
	changes, ours := Plan(servers, hooks, "/a b/bromure-sidecar")
	if !reflect.DeepEqual(ours, []string{"delegation", "browser"}) {
		t.Fatalf("ours: %v", ours)
	}
	apply(t, changes, servers, hooks)
	if again, _ := Plan(servers, hooks, "/a b/bromure-sidecar"); len(again) != 0 {
		t.Errorf("again: %v", again)
	}
	if l, _ := hooks["on_session_end"].([]any); len(l) != 2 || encode(l[1]) != `{"command":"\"/a b/bromure-sidecar\" __hook-hermes","timeout":20}` {
		t.Errorf("on_session_end: %s", encode(l))
	}
	changes, _ = Plan(servers, hooks, "/new/bromure-sidecar")
	apply(t, changes, servers, hooks)
	if l, _ := hooks["on_session_end"].([]any); len(l) != 2 {
		t.Errorf("moved: %s", encode(l))
	}
	changes, _ = Plan(servers, hooks, "")
	apply(t, changes, servers, hooks)
	if !same(servers, parse(t, theirServers)) || !same(hooks, parse(t, theirHooks)) {
		t.Errorf("after: %s %s", encode(servers), encode(hooks))
	}
	if changes, _ = Plan(servers, hooks, ""); len(changes) != 0 {
		t.Errorf("nothing of ours: %v", changes)
	}
}

func TestApprovals(t *testing.T) {
	list := parse(t, `{"approvals":[{"event":"on_session_end","command":"say hi"}],"v":1}`)
	on := Approvals(list, "/x", time.Now())
	if n := len(on["approvals"].([]any)); n != 1+len(Events) || on["v"] == nil {
		t.Fatalf("%d rows", n)
	}
	if Approvals(on, "/x", time.Now()) != nil {
		t.Error("changed twice")
	}
	moved := Approvals(on, "/new", time.Now())
	if n := len(moved["approvals"].([]any)); n != 1+len(Events) {
		t.Errorf("moved: %d rows", n)
	}
	if off := Approvals(moved, "", time.Now()); !same(off, list) {
		t.Errorf("off: %s", encode(off))
	}
	if Approvals(list, "", time.Now()) != nil {
		t.Error("nothing of ours to take out")
	}
}

func TestTabOf(t *testing.T) {
	home := t.TempDir()
	dir := filepath.Join(home, "terminal-sessions")
	_ = os.MkdirAll(dir, 0o700)
	note := func(name, session string, ts float64) {
		_ = os.WriteFile(filepath.Join(dir, name), []byte(fmt.Sprintf(`{"session_id":%q,"ts":%f}`, session, ts)), 0o600)
	}
	file := func(t Tab) string { return "zellij_pane_id-" + terminalID(t) }
	note(file(Tab{1, 100}), "local-a", 10)
	note(file(Tab{2, 200}), "local-a", 20)
	note(file(Tab{3, 299}), "local-b", 30) // window 3's Hermes ended; another runs there
	note("wt_session-abc", "local-c", 30)  // the user's own terminal
	procs := []panes.Proc{{PID: 100, Window: 1}, {PID: 200, Window: 2}, {PID: 300, Window: 3}}
	for sid, want := range map[string]Tab{"local-a": {2, 200}, "local-b": {}, "local-c": {}, "sub": {}} {
		if got, ok := tabOf(sid, home, procs); got != want || ok != (want != Tab{}) {
			t.Errorf("%s: %v %v", sid, got, ok)
		}
	}
}

func TestTagging(t *testing.T) {
	servers := []string{"display"}
	a := Tagged("mcp__display__show_media", map[string]any{"path": "/x", tabKey: "9 1"}, "2 88", servers)
	if !same(a, map[string]any{"path": "/x", tabKey: "2 88"}) {
		t.Errorf("%v", a)
	}
	if Tagged("mcp__browser__open", nil, "2 88", servers) != nil || Tagged("terminal", nil, "2 88", servers) != nil {
		t.Error("not our server's tool")
	}
	line := func(tab string) []byte {
		return []byte(`{"id":12345678901234567,"jsonrpc":"2.0","method":"tools/call","params":{"arguments":{"_bromure_tab":"` + tab + `","path":"/x"},"name":"show_media"}}`)
	}
	tab, ok, out := Untagged(line("2 88"))
	if tab != (Tab{2, 88}) || !ok || string(out) != `{"id":12345678901234567,"jsonrpc":"2.0","method":"tools/call","params":{"arguments":{"path":"/x"},"name":"show_media"}}` {
		t.Errorf("%v %v %s", tab, ok, out)
	}
	for _, bad := range []string{"", "2", "2 88 1", "; 88", "-1 88"} {
		if _, ok, out := Untagged(line(bad)); ok || strings.Contains(string(out), tabKey) {
			t.Errorf("%q: %v %s", bad, ok, out)
		}
	}
}

type fake struct {
	got     []string
	stopped bool
}

func (f *fake) send(l []byte) { f.got = append(f.got, string(l)) }
func (f *fake) running() bool { return !f.stopped }
func (f *fake) stop()         { f.stopped = true }

// Each tab's calls go to its own server, started when it first calls.
func TestMux(t *testing.T) {
	var out bytes.Buffer
	children := map[Tab]*fake{}
	base := &fake{}
	says := map[Tab]func([]byte){}
	closed := map[Tab]bool{}
	m := &mux{out: &out, live: func(t Tab) bool { return !closed[t] }, start: func(tab *Tab, line func([]byte)) child {
		if tab == nil {
			return base
		}
		children[*tab], says[*tab] = &fake{}, line
		return children[*tab]
	}}
	in, w := io.Pipe()
	done := make(chan int)
	go func() { done <- m.run(in) }()
	say := func(s string) { _, _ = io.WriteString(w, s+"\n") }
	call := func(id int, tab string) {
		say(fmt.Sprintf(`{"id":%d,"method":"tools/call","params":{"name":"x","arguments":{"_bromure_tab":%q}}}`, id, tab))
	}
	say(`{"id":1,"method":"initialize","params":{}}`)
	call(2, "1 10")
	call(3, "2 20")
	call(4, "1 10")
	call(5, "")
	say(`{"method":"notifications/cancelled"}`)
	closed[Tab{1, 10}] = true
	call(6, "3 30")
	_ = w.Close()
	if <-done != 0 {
		t.Fatal("run failed")
	}
	one := children[Tab{1, 10}].got
	if len(one) != 5 || !strings.Contains(one[0], helloID) || !strings.Contains(one[2], `"id":2`) || !strings.Contains(one[3], `"id":4`) || !strings.Contains(one[4], "cancelled") {
		t.Errorf("tab 1: %q", one)
	}
	if two := children[Tab{2, 20}].got; len(two) != 4 || !strings.Contains(two[2], `"id":3`) {
		t.Errorf("tab 2: %q", two)
	}
	if len(base.got) != 3 || !strings.Contains(base.got[1], `"id":5`) {
		t.Errorf("no tab's: %q", base.got)
	}
	says[Tab{1, 10}]([]byte(`{"id":"bromure-hello","result":{}}`))
	says[Tab{1, 10}]([]byte(`{"id":2,"result":{}}`))
	if out.String() != "{\"id\":2,\"result\":{}}\n" {
		t.Errorf("answers: %q", out.String())
	}
}
