package sessions

import (
	"errors"
	"regexp"
	"strconv"
	"strings"
	"time"

	"github.com/rderaison/bromure/sidecar/internal/logx"
	"github.com/rderaison/bromure/sidecar/internal/panes"
	"github.com/rderaison/bromure/sidecar/internal/vpath"
)

// The footer phrases of every agent's menus (AgentPhrases.table .footer,
// shared and per agent).
var footerPhrases = []string{
	"↑/↓", "↑↓", "enter to select", "enter to confirm", "esc to cancel", "esc to close",
	"esc to exit", "esc close", "press enter to continue", "press enter to confirm",
	"enter to submit", "esc to go back", "↵ confirm", "enter select", "enter confirm",
	"up/down navigate", "ctrl+c:cancel",
	"enter or y to trust", // grok's trust gate
}

var menuRow = regexp.MustCompile(`(❯|▶) *[0-9]+[.)]|[0-9] \((●|○)\)`)

var (
	glyphRow    = regexp.MustCompile(`^\s*[│┃|]?\s*([❯›▶➤►→])(?:[ \x{00a0}\t]+(.*))?$`)
	numberedRow = regexp.MustCompile(`^\[?[0-9]+(\]|[.)]| \()`)
	ruleRow     = regexp.MustCompile(`^\s*([─━═╭╮╰╯┌┐└┘╌┄]+\s*$|───)`)
)

// dialogLines: the lines a dialog's wording may be read from — under the
// input box while it shows, else all of them (AgentScreen.dialogLines).
// Only for the agents whose dialogs replace their input box.
func dialogLines(lines []string, agent string) []string {
	if agent != "claude" && agent != "codex" {
		return lines
	}
	for i := len(lines) - 1; i >= 0; i-- {
		m := glyphRow.FindStringSubmatch(strings.TrimRight(lines[i], " \r"))
		if m == nil {
			continue
		}
		if numberedRow.MatchString(m[2]) {
			// Alone between Claude's two rules: a message being typed
			// that starts "1.", not a dialog's option.
			if agent == "claude" && i > 0 && ruleRow.MatchString(lines[i-1]) {
				for _, l := range lines[i+1 : min(len(lines), i+9)] {
					if numberedRow.MatchString(strings.TrimLeft(l, " \t")) {
						break
					}
					if ruleRow.MatchString(l) {
						return lines[i+1:]
					}
				}
			}
			return lines
		}
		if i > 0 && ruleRow.MatchString(lines[i-1]) || agent == "codex" && m[1] == "›" {
			return lines[i+1:]
		}
		return lines
	}
	return lines
}

// MenuOpen: a menu, picker or approval dialog on a captured screen (its
// bottom 30 rows) — AgentPhrases.menuOpen. agent: who holds the pane.
func MenuOpen(screen, agent string) bool {
	// A tall window that is still mostly blank (an agent's first dialog,
	// drawn at the top) has its bottom rows empty: count from the last
	// row with something on it.
	lines := strings.Split(strings.TrimRight(screen, " \r\n"), "\n")
	if len(lines) > 30 {
		lines = lines[len(lines)-30:]
	}
	tail := strings.ToLower(strings.Join(dialogLines(lines, agent), "\n"))
	for _, p := range footerPhrases {
		if strings.Contains(tail, p) {
			return true
		}
	}
	return menuRow.MatchString(tail)
}

func (e *Engine) capture(idx int) (string, error) {
	var s string
	err := e.withPanes(func(c panes.Client) error {
		var err error
		s, err = c.Capture(idx, panes.CaptureOptions{})
		return err
	})
	return s, err
}

func (e *Engine) menuOpen(idx int) bool {
	s, err := e.capture(idx)
	return err == nil && MenuOpen(s, e.foregroundAgent(idx))
}

// menuOver is menuOpen once body was pasted: body itself isn't one.
func (e *Engine) menuOver(idx int, body string) bool {
	s, err := e.capture(idx)
	agent := e.foregroundAgent(idx)
	return err == nil && MenuOpen(s, agent) && !readsAsOurs(s, agent, body)
}

// d is a pause or a limit of the typing below, shortened in tests.
func (e *Engine) d(t time.Duration) time.Duration {
	if e.hurry > 1 {
		return t / e.hurry
	}
	return t
}

func (e *Engine) pause(t time.Duration) { time.Sleep(e.d(t)) }

// lane is the turn to type into one window: two messages pasted into the
// same input box would go in as one. Keyed by the window's id, which is
// never reused (its index is).
func (e *Engine) lane(w panes.Window) chan struct{} {
	key := w.ID
	if key == "" {
		key = "index " + strconv.Itoa(w.Index)
	}
	e.laneMu.Lock()
	defer e.laneMu.Unlock()
	if e.lanes == nil {
		e.lanes = map[string]chan struct{}{}
	}
	l := e.lanes[key]
	if l == nil {
		l = make(chan struct{}, 1)
		e.lanes[key] = l
	}
	return l
}

// take waits for the lane until deadline; false when it stayed busy.
func take(l chan struct{}, deadline time.Time) bool {
	select {
	case l <- struct{}{}:
		return true
	default:
	}
	t := time.NewTimer(time.Until(deadline))
	defer t.Stop()
	select {
	case l <- struct{}{}:
		return true
	case <-t.C:
		return false
	}
}

func release(l chan struct{}) { <-l }

// typing is what typing one message came to.
type typing struct {
	typed bool
	// pasted: the text is in the agent's input box, sent or not.
	pasted bool
	reason string
}

func notTyped(reason string) typing { return typing{reason: reason} }
func leftInBox(reason string) typing {
	return typing{pasted: true, reason: reason}
}

const (
	whyDialog   = "The agent is waiting for an answer to a question or approval, so the message wasn't typed. Answer it, then send again."
	whyNoAgent  = "The agent isn't in front in its tab (it exited, or another program is running there), so the message wasn't typed."
	whyTabGone  = "The session's tab is gone, so the message wasn't typed."
	whyHost     = "The terminal host isn't answering, so the message wasn't typed."
	whyBusyLane = "Another message is still being typed into this session, so this one wasn't."
	whyPaste    = "The message couldn't be pasted into the agent's terminal."
	inBox       = " The message is in its input box, not sent."
)

// sessionWindow is session id's window as the pane host has it now: its
// index may have been taken by another tab since the last refresh.
func (e *Engine) sessionWindow(id string) (panes.Window, string) {
	s, ok := e.Session(id)
	if !ok || s.WindowIndex == nil {
		return panes.Window{}, whyTabGone
	}
	var w panes.Window
	err := e.withPanes(func(c panes.Client) error {
		var err error
		w, err = c.Get(*s.WindowIndex)
		return err
	})
	switch {
	case errors.Is(err, panes.ErrNoWindow):
		return w, whyTabGone
	case err != nil:
		return w, whyHost
	case ParseUUID(w.Options[OptSession]) != s.ID:
		return w, whyTabGone
	}
	return w, ""
}

// front is the agent in front in a window ("" when none is).
func (e *Engine) front(idx int) (string, error) {
	var procs []panes.Proc
	err := e.withPanes(func(c panes.Client) error {
		var err error
		procs, err = c.ProcTable()
		return err
	})
	return ForegroundAgent(procs, idx), err
}

// startupGrace is how long an agent that was just started may take to show
// up and draw its input box.
const startupGrace = 30 * time.Second

// typeMessage types a session's message into its agent, then Enter: a
// paste followed by a key. Never while the agent has a menu or approval
// dialog up (a digit or Return would answer it): the text waits, up to
// patience, and waiting is told why. Only into the session's own agent:
// checked before the paste and again before the Enter, which a shell would
// run (CWE-863).
func (e *Engine) typeMessage(id, text string, patience time.Duration, waiting func(string)) typing {
	start := time.Now()
	deadline := start.Add(e.d(patience))
	fail := func(t typing) typing {
		logx.Printf("sessions: message to %s: %s", id, t.reason)
		return t
	}
	// Whether it may be typed now: "" and the window, else why not, and
	// whether waiting may help until when.
	ready := func() (w panes.Window, why string, until time.Time) {
		w, why = e.sessionWindow(id)
		if why == whyHost {
			return w, why, start.Add(e.d(10 * time.Second))
		}
		if why != "" {
			return w, why, time.Time{}
		}
		s, _ := e.Session(id)
		starting := s.LaunchingSince != nil && Since(s.LaunchingSince) < 2*startupGrace
		grace := start.Add(e.d(startupGrace))
		agent, err := e.front(w.Index)
		if err != nil {
			return w, whyHost, start.Add(e.d(10 * time.Second))
		}
		if agent == "" {
			if starting {
				return w, whyNoAgent, grace
			}
			return w, whyNoAgent, time.Time{}
		}
		screen, err := e.capture(w.Index)
		if err != nil {
			return w, whyHost, start.Add(e.d(10 * time.Second))
		}
		if MenuOpen(screen, agent) {
			return w, whyDialog, deadline
		}
		// A TUI that hasn't drawn its input box yet loses what is typed.
		// One whose box we can't read goes ahead once it holds still.
		if fresh := s.LaunchingSince != nil || Since(s.ResumedAt) < startupGrace && s.ResumedAt != nil ||
			time.Since(s.CreatedAt.Time) < startupGrace; fresh && time.Now().Before(grace) {
			if known, _ := inputBox(screen); !known {
				e.pause(2 * time.Second)
				if again, _ := e.capture(w.Index); strings.TrimSpace(screen) == "" || again != screen {
					return w, "The agent is still starting, so the message wasn't typed.", grace
				}
			}
		}
		return w, "", time.Time{}
	}

	var w panes.Window
	var lane chan struct{}
	for {
		var why string
		var until time.Time
		if w, why, until = ready(); why == "" {
			lane = e.lane(w)
			if !take(lane, deadline) {
				return fail(notTyped(whyBusyLane))
			}
			// The one before us may have left a dialog up.
			if w, why, until = ready(); why == "" {
				break
			}
			release(lane)
		}
		if !time.Now().Before(until) {
			return fail(notTyped(why))
		}
		if waiting != nil {
			waiting(why)
		}
		e.pause(2 * time.Second)
	}
	defer release(lane)

	idx := w.Index
	// Paths a client names for a Linux guest (drops, inbox) are under
	// /home/ubuntu; here they're real paths. One paste (bracketed when the
	// agent asked for it, LF kept), not keystrokes.
	body := vpath.Default().MapTextToReal(text)
	body = CompletionSafe(strings.ReplaceAll(strings.ReplaceAll(body, "\r\n", "\n"), "\r", "\n"))
	before, _ := e.capture(idx)
	if err := e.withPanes(func(c panes.Client) error { return c.Paste(idx, body, true, true) }); err != nil {
		logx.Printf("panes: paste into window %d: %v", idx, err)
		return fail(notTyped(whyPaste))
	}
	// Enter only once the paste is on screen (a TUI that is still busy
	// reading it would take the Return as part of it).
	e.pause(600 * time.Millisecond)
	for i := 0; i < 12; i++ {
		if after, err := e.capture(idx); err != nil || after != before {
			break
		}
		e.pause(250 * time.Millisecond)
	}
	// The text is in: from here only the Enter may be tried again.
	mayEnter := func() string {
		if now, why := e.sessionWindow(id); why != "" || now.ID != w.ID {
			return "The session's tab closed before the message was sent."
		}
		agent, err := e.front(idx)
		if err != nil {
			return "The terminal host stopped answering." + inBox
		}
		if agent == "" {
			return "The agent left its tab before the message was sent."
		}
		if s, err := e.capture(idx); err == nil && MenuOpen(s, agent) && !readsAsOurs(s, agent, body) {
			return whyDialog
		}
		return ""
	}
	for {
		why := mayEnter()
		if why == "" {
			break
		}
		if why != whyDialog || !time.Now().Before(deadline) {
			if why == whyDialog {
				why = "The agent opened a question or approval while the message was going in." + inBox
			}
			return fail(leftInBox(why))
		}
		if waiting != nil {
			waiting("The message is in the agent's input box; it goes once the open question or approval is answered.")
		}
		e.pause(2 * time.Second)
	}
	for try := 0; try < 2; try++ {
		if try > 0 && mayEnter() != "" {
			break
		}
		b0, _ := e.capture(idx)
		if err := e.enter(idx); err != nil {
			return fail(leftInBox("The terminal host stopped answering." + inBox))
		}
		for i := 0; i < 8; i++ {
			e.pause(300 * time.Millisecond)
			// A working agent's screen moves by itself: the text must be
			// out of the box too, when the box can be read.
			if cur, err := e.capture(idx); err == nil && cur != b0 && !boxHolds(cur, body) {
				return typing{typed: true, pasted: true}
			}
		}
	}
	return fail(leftInBox("The agent didn't react to Enter." + inBox))
}

// readsAsOurs: what looks like a menu is the message itself in the input
// box: "1. Fix the login" reads as a menu's first row.
func readsAsOurs(screen, agent, text string) bool {
	_, content := inputBox(screen)
	return !strings.HasPrefix(content, "[Pasted") && boxHolds(screen, text) && MenuOpen("❯ "+text, agent)
}

// boxHolds: the agent's input box still shows text (or a paste folded
// into a "[Pasted text …]" note).
func boxHolds(screen, text string) bool {
	known, content := inputBox(screen)
	if !known || content == "" {
		return false
	}
	if strings.HasPrefix(content, "[Pasted") {
		return true
	}
	first := strings.Join(strings.Fields(strings.SplitN(strings.TrimSpace(text), "\n", 2)[0]), " ")
	if r := []rune(first); len(r) > 24 {
		first = string(r[:24])
	}
	return first != "" && strings.HasPrefix(strings.Join(strings.Fields(content), " "), first)
}

// sendKeys sends tmux key names one at a time.
func (e *Engine) sendKeys(idx int, keys []string) error {
	for _, k := range keys {
		if err := e.withPanes(func(c panes.Client) error { return c.SendKeys(idx, []string{k}, false) }); err != nil {
			return err
		}
		e.pause(300 * time.Millisecond)
	}
	return nil
}
