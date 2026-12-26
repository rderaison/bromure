package sessions

import (
	"errors"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/rderaison/bromure/sidecar/internal/panes"
)

// tui is a pane host with one window running a Claude-like agent: an
// input box between rules, a dialog that can be up, an Enter it may miss.
type tui struct {
	panes.Client
	mu       sync.Mutex
	session  string
	dialog   bool
	onPaste  func(*tui) // runs with mu held
	noAgent  bool
	deaf     int // Enters it doesn't react to
	pasteErr error
	box      string
	ticks    int
	busy     bool // a spinner moves the screen by itself
	pastes   int
	enters   int
	got      []string
	opened   []panes.NewWindowRequest
	inside   bool // a paste is waiting for its Enter
	overlap  bool
	status   string // what the hooks last said
	killed   int
}

const claudeArgs = "/home/u/.local/share/claude/versions/2.0.0/claude"

func (p *tui) window() panes.Window {
	return panes.Window{Index: 1, ID: "@1", Alive: true, Options: map[string]string{OptSession: p.session, OptStatus: p.status}}
}
func (p *tui) KillWindow(int) error { p.with(func() { p.killed++ }); return nil }
func (p *tui) List(bool) ([]panes.Window, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	return []panes.Window{p.window()}, nil
}
func (p *tui) Get(i int) (panes.Window, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if i != 1 {
		return panes.Window{}, panes.ErrNoWindow
	}
	return p.window(), nil
}
func (p *tui) ProcTable() ([]panes.Proc, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.noAgent {
		return []panes.Proc{{PID: 9, Window: 1, Args: "/bin/zsh", Foreground: true}}, nil
	}
	return []panes.Proc{{PID: 10, Window: 1, Args: claudeArgs, Foreground: true}}, nil
}
func (p *tui) Capture(int, panes.CaptureOptions) (string, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	s := strings.Join(p.got, "\n") + "\n"
	if p.busy {
		p.ticks++
		s += strings.Repeat("*", p.ticks%7) + " Working\n"
	}
	if p.dialog {
		return s + "Do you want to proceed?\n❯ 1. Yes\n  2. No\n Esc to cancel\n", nil
	}
	first := strings.SplitN(p.box, "\n", 2)[0]
	return s + "────────────\n❯ " + first + "\n────────────\n  ? for shortcuts\n", nil
}
func (p *tui) Paste(_ int, text string, _, _ bool) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.pasteErr != nil {
		return p.pasteErr
	}
	if p.inside {
		p.overlap = true
	}
	p.inside = true
	p.pastes++
	p.box += text
	if p.onPaste != nil {
		p.onPaste(p)
	}
	return nil
}
func (p *tui) SendKeys(_ int, keys []string, _ bool) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	if keys[0] != "Enter" {
		return nil
	}
	p.enters++
	if p.deaf > 0 {
		p.deaf--
		return nil
	}
	p.got = append(p.got, p.box)
	p.box, p.inside = "", false
	return nil
}
func (p *tui) SetOption(i int, k, v string) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	if i == 1 && k == OptSession {
		p.session = v
	}
	return nil
}
func (p *tui) NewWindow(r panes.NewWindowRequest) (panes.Window, error) {
	time.Sleep(20 * time.Millisecond)
	p.mu.Lock()
	defer p.mu.Unlock()
	p.opened = append(p.opened, r)
	return panes.Window{Index: 1 + len(p.opened)}, nil
}
func (p *tui) with(f func()) {
	p.mu.Lock()
	defer p.mu.Unlock()
	f()
}

func rig(t *testing.T) (*Engine, *tui, string) {
	t.Helper()
	id := NewUUID()
	p := &tui{session: id}
	e := &Engine{saveDisabled: true, hurry: 100, connect: func() (panes.Client, error) { return p, nil },
		sessions: []Session{{ID: id, Tool: "claude", Title: "t", WindowIndex: ptr(1)}}}
	return e, p, id
}

func send(e *Engine, id, text string) (map[string]any, error) {
	return e.Command(id, "send", map[string]any{"text": text})
}

func settled(t *testing.T, e *Engine, id string, r map[string]any) (map[string]any, error) {
	t.Helper()
	op, _ := r["op"].(string)
	if r["delivery"] != "pending" || r["ok"] == true && r["sent"] == nil && op == "" {
		t.Fatalf("not pending: %v", r)
	}
	for end := time.Now().Add(10 * time.Second); time.Now().Before(end); time.Sleep(5 * time.Millisecond) {
		r, err := e.Command(id, "send-status", map[string]any{"op": op})
		if err != nil || r["delivery"] != "pending" {
			return r, err
		}
	}
	t.Fatal("never settled")
	return nil, nil
}

// Every send used to answer ok at once, whatever became of the message.
func TestSendSaysTyped(t *testing.T) {
	e, p, id := rig(t)
	r, err := send(e, id, "hello")
	if err != nil || r["ok"] != true || r["delivery"] != "typed" {
		t.Fatalf("%v %v", r, err)
	}
	if len(p.got) != 1 || p.got[0] != "hello" {
		t.Fatalf("got %q", p.got)
	}
}

func TestSendFailsWithAReason(t *testing.T) {
	for name, set := range map[string]func(*tui){
		"no agent in front": func(p *tui) { p.noAgent = true },
		"paste refused":     func(p *tui) { p.pasteErr = errors.New("no") },
		"tab reused":        func(p *tui) { p.session = NewUUID() },
		"agent left":        func(p *tui) { p.onPaste = func(p *tui) { p.noAgent = true } },
		"Enter ignored":     func(p *tui) { p.deaf = 9 },
		// A working agent's screen moves by itself: that isn't the Enter.
		"Enter ignored, busy": func(p *tui) { p.deaf, p.busy = 9, true },
	} {
		e, p, id := rig(t)
		set(p)
		r, err := send(e, id, "hello there")
		if err == nil || err.Error() == "" {
			t.Errorf("%s: %v", name, r)
		}
		if len(p.got) != 0 {
			t.Errorf("%s: got %q", name, p.got)
		}
	}
}

func TestMissedEnterIsPressedAgain(t *testing.T) {
	e, p, id := rig(t)
	p.deaf, p.busy = 1, true
	if r, err := send(e, id, "hello"); err != nil || r["delivery"] != "typed" {
		t.Fatalf("%v %v", r, err)
	}
	if p.pastes != 1 || p.enters != 2 {
		t.Errorf("pastes %d, enters %d", p.pastes, p.enters)
	}
}

func TestSendWaitsForADialog(t *testing.T) {
	e, p, id := rig(t)
	p.dialog = true
	r, err := send(e, id, "hello")
	if err != nil || r["ok"] != false || r["delivery"] != "pending" || r["reason"] == nil {
		t.Fatalf("%v %v", r, err)
	}
	p.with(func() { p.dialog = false })
	if r, err = settled(t, e, id, r); err != nil || r["delivery"] != "typed" {
		t.Fatalf("%v %v", r, err)
	}
	// Never answered: failed, and nothing typed later.
	p.with(func() { p.dialog = true })
	r, _ = send(e, id, "again")
	if _, err = settled(t, e, id, r); err == nil {
		t.Fatal("a message nobody could type reported as sent")
	}
	if p.pastes != 1 {
		t.Errorf("pastes = %d", p.pastes)
	}
	if _, err := e.Command(id, "send-status", map[string]any{"op": NewUUID()}); err == nil || err.Error() != "unknown send" {
		t.Errorf("unknown op: %v", err)
	}
}

// A dialog that comes up between the paste and the Enter: the text is in
// the box already, so only the Enter waits for it.
func TestDialogAfterThePaste(t *testing.T) {
	e, p, id := rig(t)
	p.onPaste = func(p *tui) { p.dialog = true }
	r, err := send(e, id, "hello")
	if err != nil || r["delivery"] != "pending" {
		t.Fatalf("%v %v", r, err)
	}
	p.with(func() { p.dialog = false })
	if r, err = settled(t, e, id, r); err != nil || r["delivery"] != "typed" || p.pastes != 1 {
		t.Fatalf("%v %v, pastes %d", r, err, p.pastes)
	}
}

func TestMessagesTakeTurns(t *testing.T) {
	e, p, id := rig(t)
	var wg sync.WaitGroup
	for _, m := range []string{"one", "two", "three", "four"} {
		wg.Add(2)
		go func() { defer wg.Done(); send(e, id, m) }()
		go func() { defer wg.Done(); e.TypeRoute(at(1), "route "+m) }()
	}
	wg.Wait()
	for end := time.Now().Add(5 * time.Second); time.Now().Before(end); time.Sleep(5 * time.Millisecond) {
		p.mu.Lock()
		n := len(p.got)
		p.mu.Unlock()
		if n == 8 {
			break
		}
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.overlap || len(p.got) != 8 {
		t.Errorf("overlap %v, got %q", p.overlap, p.got)
	}
}

func TestResumeWithAMessage(t *testing.T) {
	e, p, id := rig(t)
	r, err := e.Command(id, "resume", map[string]any{"message": "go on"})
	if err != nil || r["ok"] != true || r["delivery"] != "typed" {
		t.Fatalf("%v %v", r, err)
	}
	// Still waiting: ok stays true for the clients that read only that.
	p.with(func() { p.dialog = true })
	r, err = e.Command(id, "resume", map[string]any{"message": "go on"})
	if err != nil || r["ok"] != true || r["delivery"] != "pending" || r["op"] == nil {
		t.Fatalf("%v %v", r, err)
	}
	e, p, id = rig(t)
	p.noAgent = true
	if r, err := e.Command(id, "resume", map[string]any{"message": "go on"}); err == nil {
		t.Fatalf("typed into a shell: %v", r)
	}
	if _, err := e.Command(id, "resume", map[string]any{"message": "x", "attachments": []any{map[string]any{"name": "a", "data": "%%"}}}); err == nil {
		t.Fatal("a message sent without its file")
	}
}

// Finding: review comments were marked sent before they were.
func TestReviewCommentsSentOnlyWhenDelivered(t *testing.T) {
	e, p, id := rig(t)
	if _, err := e.Command(id, "review", map[string]any{"op": "add", "text": "fix this"}); err != nil {
		t.Fatal(err)
	}
	marked := func() bool { s, _ := e.Session(id); return s.ReviewComments[0].SentAt != nil }
	p.noAgent = true
	if r, err := e.Command(id, "review", map[string]any{"op": "send"}); err == nil || marked() {
		t.Fatalf("%v, marked %v", r, marked())
	}
	p.noAgent, p.dialog = false, true
	r, err := e.Command(id, "review", map[string]any{"op": "send"})
	if err != nil || r["delivery"] != "pending" || marked() {
		t.Fatalf("%v %v, marked %v", r, err, marked())
	}
	// Asked again meanwhile: the same send.
	if again, _ := e.Command(id, "review", map[string]any{"op": "send"}); again["op"] != r["op"] {
		t.Errorf("a second send: %v", again)
	}
	p.with(func() { p.dialog = false })
	if _, err := settled(t, e, id, r); err != nil || !marked() || p.pastes != 1 {
		t.Fatalf("%v, marked %v, pastes %d", err, marked(), p.pastes)
	}
}

func at(i int) PaneTarget {
	return PaneTarget{Ref: map[string]map[string]any{"index": {"_0": float64(i)}}}
}

func TestSendIDTypesOnce(t *testing.T) {
	e, p, _ := rig(t)
	one := at(1)
	one.SendID = ptr("abc-1")
	// Two at once: the second waits for the first's verdict.
	var wg sync.WaitGroup
	for range 3 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if out, ok := e.TypeRoute(one, "hello"); out != markOK || !ok {
				t.Errorf("%q %v", out, ok)
			}
		}()
	}
	wg.Wait()
	if out, _ := e.TypeRoute(one, "hello"); out != markOK || p.pastes != 1 {
		t.Errorf("%q, pastes %d", out, p.pastes)
	}
	// Without an id, or with a bad one, as before.
	bad := at(1)
	bad.SendID = ptr("no spaces")
	e.TypeRoute(bad, "a")
	e.TypeRoute(bad, "a")
	e.TypeRoute(at(1), "a")
	if p.pastes != 4 {
		t.Errorf("pastes %d", p.pastes)
	}
}

func TestSendIDRecordsOnlyWhatWasPasted(t *testing.T) {
	e, p, _ := rig(t)
	id := at(1)
	id.SendID = ptr("x")
	try := func(want string, pastes int) {
		t.Helper()
		if out, _ := e.TypeRoute(id, "hello"); out != want || p.pastes != pastes {
			t.Errorf("%q, want %q; pastes %d, want %d", out, want, p.pastes, pastes)
		}
	}
	p.dialog = true
	try(markHeld, 0)
	p.dialog, p.noAgent = false, true
	try(markRefused+" shell", 0)
	p.noAgent, p.pasteErr = false, errors.New("no")
	try("", 0)
	// Held after the paste: told so once, then "look at the box".
	p.pasteErr = nil
	p.onPaste = func(p *tui) { p.dialog = true }
	try(markHeld, 1)
	try(markUnconfirmed, 1)
	p.dialog = false
	try(markUnconfirmed, 1)
}

func TestLedgerForgets(t *testing.T) {
	now := time.Now()
	l := typeLedger{now: func() time.Time { return now }}
	n := 0
	run := func() typed { n++; return typed{out: markOK, pasted: true} }
	l.once(ptr("a"), run)
	now = now.Add(47 * time.Hour)
	l.once(ptr("b"), run)
	l.once(ptr("a"), run)
	if n != 2 {
		t.Fatalf("typed %d times", n)
	}
	now = now.Add(2 * time.Hour)
	l.once(ptr("c"), run)
	if _, kept := l.records["a"]; kept || l.records["b"] == nil {
		t.Errorf("records: %v", l.order)
	}
	for i := 0; i < ledgerCap+10; i++ {
		l.once(ptr("n-"+strconv.Itoa(i)), run)
	}
	if len(l.records) != ledgerCap || len(l.order) != len(l.records) {
		t.Errorf("%d records, %d in order", len(l.records), len(l.order))
	}
}

func TestLaunchMessage(t *testing.T) {
	saved := ""
	save := func(m string) (string, error) { saved = m; return `C:\m.md`, nil }
	for _, c := range []struct {
		m        string
		win, cmd bool
		file     bool
	}{
		{"short\nmessage", true, false, false},
		{"short message", true, true, false},
		{"100% of\nit", true, true, true},
		{strings.Repeat("x", 30000), true, false, true},
		{strings.Repeat("x", 30000), false, false, false},
	} {
		saved = ""
		got, err := launchMessage(c.m, c.win, c.cmd, save)
		if err != nil || (saved == c.m) != c.file || (got == c.m) == c.file {
			t.Errorf("%.20q: %.60q, saved %d", c.m, got, len(saved))
		}
	}
	if _, err := launchMessage("a\nb", true, true, func(string) (string, error) { return "", errors.New("full") }); err == nil {
		t.Error("a message lost without a word")
	}
}

// A verb stored the whole record it had read before slow work, over what
// was written meanwhile.
func TestVerbsKeepEachOthersChanges(t *testing.T) {
	e, _, id := rig(t)
	before, _ := e.Session(id)
	var wg sync.WaitGroup
	for range 20 {
		wg.Add(2)
		go func() {
			defer wg.Done()
			e.Command(id, "review", map[string]any{"op": "add", "text": "c"})
		}()
		go func() { defer wg.Done(); e.Command(id, "nickname", map[string]any{"nickname": "n"}) }()
	}
	wg.Wait()
	s, _ := e.Session(id)
	if len(s.ReviewComments) != 20 || str(s.Nickname) != "n" || len(before.ReviewComments) != 0 {
		t.Errorf("%d comments, nickname %q", len(s.ReviewComments), str(s.Nickname))
	}
}

// A listing from before a tab was opened ended its session; one from
// before a tab was closed brought it back.
func TestOldListingLeavesANewTabAlone(t *testing.T) {
	e, _, id := rig(t)
	e.sessions[0].WindowIndex = nil
	listed := time.Now()
	e.change(id, func(s *Session) { s.WindowIndex, s.LaunchingSince = ptr(4), Now() })
	e.listedAt = listed
	e.reconcileLocked(nil, nil)
	if s := e.sessions[0]; s.WindowIndex == nil || s.EndedAt != nil {
		t.Fatalf("ended by an old listing: %+v", s)
	}
	e.listedAt = time.Now().Add(time.Millisecond) // past the change, on a coarse clock too
	e.reconcileLocked(nil, nil)
	if s := e.sessions[0]; s.WindowIndex != nil || s.EndedAt == nil {
		t.Fatalf("still live: %+v", s)
	}
}

// A change in the very tick a listing began (Windows' clock moves in ~0.5 ms
// steps) is left for the next listing: a tab opened in that tick isn't ended,
// and one closed in it isn't brought back by a listing that still shows it.
func TestChangeInTheListingsTick(t *testing.T) {
	e, _, id := rig(t)
	e.sessions[0].WindowIndex = nil
	e.change(id, func(s *Session) { s.WindowIndex, s.LaunchingSince = ptr(4), Now() })
	e.listedAt = e.touched[id]
	e.reconcileLocked(nil, nil)
	if s := e.sessions[0]; s.WindowIndex == nil || s.EndedAt != nil {
		t.Fatalf("opened in the listing's tick, ended: %+v", s)
	}

	e, _, id = rig(t)
	old := []Window{{Index: 1, SessionID: id, Alive: true}}
	e.change(id, func(s *Session) { s.WindowIndex, s.EndedAt = nil, Now() }) // as closeTab
	e.listedAt = e.touched[id]
	e.reconcileLocked(old, nil)
	if s := e.sessions[0]; s.WindowIndex != nil || s.EndedAt == nil {
		t.Fatalf("closed in the listing's tick, brought back: %+v", s)
	}
	e.listedAt = e.listedAt.Add(time.Millisecond)
	e.reconcileLocked(nil, nil)
	if s := e.sessions[0]; s.WindowIndex != nil || s.EndedAt == nil {
		t.Fatalf("closed, not ended after the next listing: %+v", s)
	}
	if _, left := e.touched[id]; left {
		t.Fatal("the change is still waiting after a later listing")
	}
}

// Resume, or a message, to a session whose agent ended and left its shell
// in the tab did nothing; two clicks opened two tabs.
func TestResumeWhenTheAgentLeft(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("a POSIX stand-in for claude")
	}
	bin := t.TempDir()
	if err := os.WriteFile(filepath.Join(bin, "claude"), []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", bin)
	e, p, id := rig(t)
	e.sessions[0].Cwd = "/home/ubuntu"
	e.sessions[0].AgentSeenAt = Now()
	p.noAgent = true
	var wg sync.WaitGroup
	for range 3 {
		wg.Add(1)
		go func() { defer wg.Done(); e.Command(id, "resume", nil) }()
	}
	wg.Wait()
	s, _ := e.Session(id)
	if len(p.opened) != 1 || s.WindowIndex == nil || *s.WindowIndex != 2 || p.session != "" {
		t.Fatalf("opened %d, window %v, old tab still bound to %q", len(p.opened), s.WindowIndex, p.session)
	}

	e, p, id = rig(t)
	e.sessions[0].Cwd = "/home/ubuntu"
	e.sessions[0].WindowIndex = nil
	r, err := send(e, id, "wake up")
	if err != nil || r["delivery"] != "resumed" || len(p.opened) != 1 || !strings.Contains(strings.Join(p.opened[0].Argv, " "), "wake up") {
		t.Fatalf("%v %v %v", r, err, p.opened)
	}
}

func TestNumberedMessageIsNotAMenu(t *testing.T) {
	e, p, id := rig(t)
	r, err := e.sendCommand(id, "1. Fix the login\n2. Add a test")
	if err != nil || r["delivery"] != "typed" || p.enters != 1 {
		t.Fatalf("reply %v, %v; %d enters", r, err, p.enters)
	}
	if out, _ := e.TypeRoute(at(1), "1. Fix the login\n2. Add a test"); out != markOK {
		t.Fatalf("/type says %q", out)
	}
}

// {ifIdle} never cuts off an agent at work, nor one whose conversation
// nobody knows: a restart would send its first message again.
func TestRestartIfIdle(t *testing.T) {
	e, p, id := rig(t)
	restart := func() int {
		_, err := e.Command(id, "restart", map[string]any{"ifIdle": true})
		var se *Error
		if errors.As(err, &se) {
			return se.Status
		}
		if err != nil {
			t.Fatal(err)
		}
		return 200
	}
	p.with(func() { p.status = "done" })
	if s := restart(); s != 409 {
		t.Fatalf("no conversation: %d", s)
	}
	e.update(id, func(s *Session) { s.AgentTranscriptID = ptr("abc") })
	for _, st := range []string{"", "working", "needsInput"} {
		p.with(func() { p.status = st })
		if s := restart(); s != 409 {
			t.Fatalf("%q: %d", st, s)
		}
	}
	if p.killed != 0 {
		t.Fatal("cut off")
	}
	// At rest: past the check (whether claude can start here isn't asked).
	p.with(func() { p.status = "done" })
	_, _ = e.Command(id, "restart", map[string]any{"ifIdle": true})
	if p.killed != 1 {
		t.Fatal("an idle agent wasn't restarted")
	}
}
