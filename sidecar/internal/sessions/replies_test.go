package sessions

import (
	"encoding/json"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/rderaison/bromure/sidecar/internal/hooks"
	"github.com/rderaison/bromure/sidecar/internal/panes"
)

// The app tells a host that counts replies by the key: both are on the
// wire even at 0, and a sessions.json from before them reads as 0.
func TestRepliesAlwaysOnTheWire(t *testing.T) {
	data, _ := json.Marshal(Session{ID: NewUUID(), Tool: "claude"})
	js := string(data)
	if !strings.Contains(js, `"replies":0`) || !strings.Contains(js, `"readReplies":0`) {
		t.Errorf("reply counts missing at 0: %s", js)
	}
	var old Session
	if err := json.Unmarshal([]byte(`{"id":"X","tool":"claude","createdAt":"2026-10-24T12:00:00Z"}`), &old); err != nil {
		t.Fatal(err)
	}
	if old.Replies != 0 || old.ReadReplies != 0 {
		t.Errorf("old record: %+v", old)
	}
}

func TestCountsReply(t *testing.T) {
	cases := []struct {
		previous string
		seen     bool
		now      string
		want     bool
	}{
		{"working", true, "done", true},
		{"working", true, "needsInput", true},
		{"done", true, "needsInput", true},
		{"", true, "needsInput", true},
		{"done", true, "done", false},
		{"needsInput", true, "needsInput", false},
		{"done", true, "working", false},
		{"", true, "done", false}, // an agent that started
		{"working", false, "done", false},
		{"", false, "needsInput", false}, // first sight: a baseline
	}
	for _, c := range cases {
		if got := CountsReply(c.previous, c.seen, c.now); got != c.want {
			t.Errorf("CountsReply(%q, %v, %q) = %v, want %v", c.previous, c.seen, c.now, got, c.want)
		}
	}
}

func TestReconcileCountsReplies(t *testing.T) {
	id := NewUUID()
	e := &Engine{saveDisabled: true, sessions: []Session{{ID: id, Tool: "claude", Title: "t"}}}
	agentsIn := map[int]AgentProc{1: {Tool: "claude"}}
	step := func(status string, want int) {
		t.Helper()
		e.reconcileLocked([]Window{{Index: 1, SessionID: id, Status: status}}, agentsIn)
		if got := e.sessions[0].Replies; got != want {
			t.Fatalf("after %q: replies = %d, want %d", status, got, want)
		}
	}
	step("working", 0) // first sight: a baseline
	step("done", 1)
	step("done", 1)
	step("needsInput", 2)
	step("working", 2)
	step("needsInput", 3)
	// The tab gone, then back with its agent asking.
	e.reconcileLocked(nil, agentsIn)
	step("needsInput", 4)
}

// Finding: "Go Sidecar loses completed turns between snapshots". With no
// client polling, a turn whose working and done hooks both came between
// two refreshes read done → done, and was never counted.
func TestHookCountsTurnBetweenRefreshes(t *testing.T) {
	id := NewUUID()
	e := &Engine{saveDisabled: true, sessions: []Session{{ID: id, Tool: "claude", Title: "t"}}}
	agentsIn := map[int]AgentProc{1: {Tool: "claude"}}
	refresh := func(status string, want int) {
		t.Helper()
		e.reconcileLocked([]Window{{Index: 1, SessionID: id, Status: status}}, agentsIn)
		if got := e.sessions[0].Replies; got != want {
			t.Fatalf("after %q: replies = %d, want %d", status, got, want)
		}
	}
	refresh("done", 0) // first sight: a baseline
	// A whole turn between two refreshes.
	e.noteHook(1, "done", "working")
	e.noteHook(1, "working", "done")
	refresh("done", 1)
	refresh("done", 1)
	// A refresh that listed the window before the done hook, reconciled
	// after it: counted once, by the hook, not again by the next refresh.
	refresh("working", 1)
	e.noteHook(1, "working", "done")
	refresh("working", 2)
	refresh("done", 2)
	// Two turns and a question between refreshes.
	e.noteHook(1, "done", "working")
	e.noteHook(1, "working", "done")
	e.noteHook(1, "done", "working")
	e.noteHook(1, "working", "needsInput")
	refresh("needsInput", 4)
	// A repeat (idle_prompt read as done) isn't a reply.
	e.noteHook(1, "needsInput", "done")
	e.noteHook(1, "done", "done")
	refresh("done", 4)
	// A picker with no hook still counts by the refresh.
	refresh("working", 4)
	e.lastPrompt = map[int]bool{1: true}
	refresh("", 5)
}

func TestHookBeforeFirstSightIsABaseline(t *testing.T) {
	id := NewUUID()
	e := &Engine{saveDisabled: true, sessions: []Session{{ID: id, Tool: "claude", Title: "t"}}}
	e.noteHook(1, "working", "done")
	e.reconcileLocked([]Window{{Index: 1, SessionID: id, Status: "done"}}, map[int]AgentProc{1: {Tool: "claude"}})
	if got := e.sessions[0].Replies; got != 0 {
		t.Fatalf("replies = %d, want 0", got)
	}
	// A hook for a window no session holds is dropped at the refresh.
	e.noteHook(7, "working", "done")
	e.reconcileLocked([]Window{{Index: 1, SessionID: id, Status: "done"}}, map[int]AgentProc{1: {Tool: "claude"}})
	if e.hookReplies != nil {
		t.Fatalf("pending hooks kept: %v", e.hookReplies)
	}
}

func TestMarkRead(t *testing.T) {
	id := NewUUID()
	e := &Engine{saveDisabled: true, sessions: []Session{{ID: id, Tool: "claude", Replies: 3}}}
	if _, err := e.MarkRead(strings.ToLower(id), 5); err != nil {
		t.Fatal(err)
	}
	if got := e.sessions[0].ReadReplies; got != 3 {
		t.Errorf("read past the replies: %d", got)
	}
	if _, err := e.MarkRead(id, 1); err != nil || e.sessions[0].ReadReplies != 3 {
		t.Errorf("read went back: %d %v", e.sessions[0].ReadReplies, err)
	}
	_, err := e.MarkRead(NewUUID(), 1)
	if se, ok := err.(*Error); !ok || se.Status != 404 {
		t.Errorf("unknown session: %v", err)
	}
}

// A command's copy, taken before a refresh counted a reply, doesn't undo it.
func TestPutKeepsReplyCounts(t *testing.T) {
	id := NewUUID()
	e := &Engine{saveDisabled: true, sessions: []Session{{ID: id, Tool: "claude", Replies: 2, ReadReplies: 1}}}
	stale := Session{ID: id, Tool: "claude", Title: "renamed"}
	e.put(stale)
	if s := e.sessions[0]; s.Title != "renamed" || s.Replies != 2 || s.ReadReplies != 1 {
		t.Errorf("%+v", s)
	}
}

// pollPanes is a panes.Client with one agent window. List reads the
// window's options when called; while gate is set, it then waits on it.
type pollPanes struct {
	panes.Client
	mu      sync.Mutex
	opts    map[string]string
	gate    chan struct{}
	listing chan struct{}
}

func (p *pollPanes) List(bool) ([]panes.Window, error) {
	p.mu.Lock()
	o := map[string]string{}
	for k, v := range p.opts {
		o[k] = v
	}
	gate := p.gate
	p.mu.Unlock()
	if gate != nil {
		p.listing <- struct{}{}
		<-gate
	}
	return []panes.Window{{Index: 1, Alive: true, Options: o}}, nil
}

func (p *pollPanes) ProcTable() ([]panes.Proc, error) {
	return []panes.Proc{{PID: 10, Window: 1, Args: "/home/u/.local/share/claude/versions/2.0.0/claude"}}, nil
}

func (p *pollPanes) Capture(int, panes.CaptureOptions) (string, error) { return "", nil }

func (p *pollPanes) Get(int) (panes.Window, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	o := map[string]string{}
	for k, v := range p.opts {
		o[k] = v
	}
	return panes.Window{Index: 1, Alive: true, Options: o}, nil
}

func (p *pollPanes) SetOption(_ int, k, v string) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.opts[k] = v
	return nil
}

// Finding: "Overlapping sidecar refreshes can count one completed turn
// twice". Two polls both listed `working`; a Stop hook came; the first
// reconcile counted it and left `done` as the baseline, the second put
// its `working` back, and the next refresh counted the turn again.
func TestOverlappingPollsCountOneTurn(t *testing.T) {
	id := NewUUID()
	p := &pollPanes{opts: map[string]string{OptSession: id, OptStatus: "working"}, listing: make(chan struct{}, 2)}
	e := &Engine{saveDisabled: true, sessions: []Session{{ID: id, Tool: "claude", Title: "t"}},
		connect: func() (panes.Client, error) { return p, nil }}
	e.Snapshot() // first sight: a working baseline
	if got := e.sessions[0].Replies; got != 0 {
		t.Fatalf("baseline: replies = %d", got)
	}

	gate := make(chan struct{})
	p.mu.Lock()
	p.gate = gate
	p.mu.Unlock()
	e.mu.Lock()
	e.lastRefresh = time.Time{}
	e.mu.Unlock()
	var wg sync.WaitGroup
	for i := 0; i < 2; i++ {
		wg.Add(1)
		go func() { defer wg.Done(); e.Snapshot() }()
	}
	<-p.listing // a poll has listed `working`; give the other time to try
	time.Sleep(50 * time.Millisecond)
	e.Hook(hooks.Report{Window: 1, State: "done"})
	p.mu.Lock()
	p.gate = nil
	p.mu.Unlock()
	close(gate)
	wg.Wait()

	e.mu.Lock()
	e.lastRefresh = time.Time{}
	e.mu.Unlock()
	e.Snapshot() // lists `done`
	e.mu.Lock()
	got := e.sessions[0].Replies
	e.mu.Unlock()
	if got != 1 {
		t.Fatalf("one turn counted %d times", got)
	}
}

// statusPanes is a panes.Client holding windows' options, whose Get takes
// a while: overlapping reports both read before either writes.
type statusPanes struct {
	panes.Client
	mu   sync.Mutex
	opts map[int]map[string]string
}

func (p *statusPanes) Get(index int) (panes.Window, error) {
	p.mu.Lock()
	o := map[string]string{}
	for k, v := range p.opts[index] {
		o[k] = v
	}
	p.mu.Unlock()
	time.Sleep(20 * time.Millisecond)
	return panes.Window{Index: index, Options: o}, nil
}

func (p *statusPanes) SetOption(index int, key, value string) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.opts[index] == nil {
		p.opts[index] = map[string]string{}
	}
	p.opts[index][key] = value
	return nil
}

// Finding: "Concurrent hook reports can both count the same window
// transition". Reports come on concurrent connections; each read
// `working` before any wrote the new status, and each counted a reply.
func TestConcurrentHooksCountOneMove(t *testing.T) {
	p := &statusPanes{opts: map[int]map[string]string{1: {OptStatus: "working"}}}
	e := &Engine{saveDisabled: true, connect: func() (panes.Client, error) { return p, nil }}
	var wg sync.WaitGroup
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			e.Hook(hooks.Report{Window: 1, State: "needsInput"})
		}()
	}
	wg.Wait()
	if got := e.hookReplies[1]; got != 1 {
		t.Fatalf("one working → needsInput move counted %d times", got)
	}
	// The next turn: its working report, then its done reported several times at
	// once (a Stop hook and an idle prompt): one more reply, not two.
	e.Hook(hooks.Report{Window: 1, State: "working"})
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			e.Hook(hooks.Report{Window: 1, State: "done"})
		}()
	}
	wg.Wait()
	if got := e.hookReplies[1]; got != 2 {
		t.Fatalf("after one more turn: replies = %d, want 2", got)
	}
}
