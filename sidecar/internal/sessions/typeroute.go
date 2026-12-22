package sessions

import (
	"encoding/json"
	"strings"
	"time"
	"unicode"

	"github.com/rderaison/bromure/sidecar/internal/logx"
	"github.com/rderaison/bromure/sidecar/internal/panes"
	"github.com/rderaison/bromure/sidecar/internal/vpath"
)

// PaneTarget is Bromure AC's PaneTarget (CodingTasks.swift) as Swift's
// Codable writes it: enums with associated values as {"case":{"_0":v}}.
type PaneTarget struct {
	Ref              map[string]map[string]any `json:"ref"`
	ExpectWorktree   *string                   `json:"expectWorktree,omitempty"`
	ExpectDisplay    *string                   `json:"expectDisplay,omitempty"`
	ExpectDisplayAlt *string                   `json:"expectDisplayAlt,omitempty"`
	ExpectWindowID   *string                   `json:"expectWindowID,omitempty"`
	Foreground       map[string]any            `json:"foreground,omitempty"`
	// SendID names one send: a request repeating it is the same message
	// again (typeledger.go).
	SendID *string `json:"sendID,omitempty"`
}

// ParsePaneTarget decodes the request's `target`.
func ParsePaneTarget(raw any) (PaneTarget, bool) {
	data, err := json.Marshal(raw)
	if err != nil {
		return PaneTarget{}, false
	}
	var t PaneTarget
	if json.Unmarshal(data, &t) != nil || len(t.Ref) != 1 {
		return PaneTarget{}, false
	}
	return t, true
}

func (t PaneTarget) wantsShell() bool {
	_, shell := t.Foreground["shell"]
	return shell
}

// Markers the client reads (PaneTypeGuard).
const (
	markRefused     = "BROMURE_TYPE_REFUSED"
	markHeld        = "BROMURE_TYPE_HELD"
	markOK          = "BROMURE_TYPE_OK"
	markUnconfirmed = "BROMURE_TYPE_UNCONFIRMED"
)

// resolve is the target's window (-1 when it can't be found).
func (e *Engine) resolveTarget(t PaneTarget, ws []panes.Window) int {
	for kind, v := range t.Ref {
		switch kind {
		case "index":
			n, _ := v["_0"].(float64)
			for _, w := range ws {
				if w.Index == int(n) {
					return w.Index
				}
			}
		case "windowID":
			id, _ := v["_0"].(string)
			for _, w := range ws {
				if w.ID == id {
					return w.Index
				}
			}
		case "worktree":
			b, _ := v["_0"].(string)
			found := -1
			for _, w := range ws {
				if w.Options[OptWorktree] == b {
					found = w.Index // the newest (last) carrying it
				}
			}
			return found
		}
	}
	return -1
}

// guardTarget is PaneTypeGuard.guardFunction: "" when the window is still
// the intended one with the wanted foreground, else the refusal line.
func (e *Engine) guardTarget(t PaneTarget) (panes.Window, string) {
	var ws []panes.Window
	if err := e.withPanes(func(c panes.Client) error {
		var err error
		ws, err = c.List(false)
		return err
	}); err != nil {
		return panes.Window{}, markRefused + " gone"
	}
	idx := e.resolveTarget(t, ws)
	if idx < 0 {
		return panes.Window{}, markRefused + " gone"
	}
	var w panes.Window
	for _, x := range ws {
		if x.Index == idx {
			w = x
		}
	}
	if t.ExpectWindowID != nil && w.ID != *t.ExpectWindowID {
		return w, markRefused + " identity"
	}
	if t.ExpectWorktree != nil && w.Options[OptWorktree] != *t.ExpectWorktree {
		return w, markRefused + " identity"
	}
	if t.ExpectDisplay != nil {
		d := w.Options[OptDisplay]
		alt := t.ExpectDisplayAlt != nil && d == *t.ExpectDisplayAlt
		if d != "" && d != *t.ExpectDisplay && !alt {
			return w, markRefused + " identity"
		}
	}
	hasAgent := e.foregroundAgent(idx) != ""
	if t.wantsShell() {
		if hasAgent {
			return w, markRefused + " agent"
		}
	} else if !hasAgent {
		return w, markRefused + " shell"
	}
	return w, ""
}

// foregroundAgent is the agent among the window's foreground processes
// (Proc.Foreground: the pane host's foreground group), "" when none is.
// Only those: an agent elsewhere in the window's tree (backgrounded,
// suspended, or under a program now in front) leaves the shell or that
// program to read what is typed, and chat text with an Enter would run
// as a command there (CWE-863).
func (e *Engine) foregroundAgent(idx int) string {
	t, _ := e.front(idx)
	return t
}

// ForegroundAgent is foregroundAgent over a process table.
func ForegroundAgent(procs []panes.Proc, idx int) string {
	for _, p := range procs {
		if p.Window == idx && p.Foreground {
			if t := AgentTool(p.Args); t != "" {
				return t
			}
		}
	}
	return ""
}

// CompletionSafe appends a space when the text ends in a token an agent's
// composer would complete (a path, a slash command, an @-mention, a
// $skill) — PaneTypeGuard.completionSafe.
func CompletionSafe(text string) string {
	t := strings.ReplaceAll(strings.ReplaceAll(text, "\r\n", "\n"), "\r", "\n")
	if t == "" {
		return text
	}
	r := []rune(t)
	if unicode.IsSpace(r[len(r)-1]) {
		return text
	}
	tokens := strings.Fields(t)
	if len(tokens) < 2 {
		return text
	}
	last := tokens[len(tokens)-1]
	if strings.ContainsRune("/@$", rune(last[0])) || strings.Contains(last, "/") {
		return text + " "
	}
	return text
}

// confirmTaken: the agent's input box itself was seen empty after the
// Enter, not just the screen moving. Confirmed, the client takes the answer
// as is; otherwise it reads the box over exec itself
// (PaneTypeGuard.confirmTaken), and on Windows that read came a beat too
// early or after an Enter the screen check missed: notices that went in
// were reported unconfirmed, and typed again.
func (e *Engine) confirmTaken(idx int) bool {
	// Up to ~3 s for a slow redraw to clear the box; empty on two reads in
	// a row, so a frame caught mid-redraw doesn't count.
	seen := 0
	for i := 0; i < 10; i++ {
		screen, err := e.capture(idx)
		known, empty := InputBoxEmpty(screen)
		if err == nil && known && empty {
			if seen++; seen >= 2 {
				return true
			}
		} else {
			seen = 0
		}
		e.pause(300 * time.Millisecond)
	}
	return false
}

// promptGlyphs are the glyphs agents draw at the start of their input row
// (AgentInputBox.promptGlyphs).
const promptGlyphs = "❯›>▌"

// isRule: a horizontal rule or box edge row (AgentScreen.isRule).
func isRule(line string) bool {
	t := strings.TrimSpace(line)
	if t == "" {
		return false
	}
	for _, r := range t {
		if !strings.ContainsRune("─━═╭╮╰╯┌┐└┘╌┄", r) {
			return false
		}
	}
	return true
}

// InputBoxEmpty reads whether the agent's input box is empty (inputBox).
func InputBoxEmpty(screen string) (known, empty bool) {
	known, content := inputBox(screen)
	return known, known && content == ""
}

// inputBox reads the agent's input box from a plain capture: a prompt
// glyph row hugged by a rule, near the bottom (AgentInputBox.content, without
// its colours). known is false when no such row is found. A plain capture
// can't tell a grey placeholder from a draft, so a placeholder reads as
// text: never "empty" by mistake, only not confirmed here.
func inputBox(screen string) (known bool, content string) {
	rows := strings.Split(strings.ReplaceAll(screen, "\r", ""), "\n")
	for len(rows) > 0 && strings.TrimSpace(strings.ReplaceAll(rows[len(rows)-1], "\u00a0", " ")) == "" {
		rows = rows[:len(rows)-1]
	}
	rule := func(i int) bool { return i >= 0 && i < len(rows) && isRule(rows[i]) }
	low := len(rows) - 20
	if low < 0 {
		low = 0
	}
	for i := len(rows) - 1; i >= low; i-- {
		r := []rune(rows[i])
		k := 0
		for k < len(r) && (r[k] == ' ' || strings.ContainsRune("│┃|", r[k])) {
			k++
		}
		if k >= len(r) || !strings.ContainsRune(promptGlyphs, r[k]) {
			continue
		}
		if k+1 < len(r) && r[k+1] != ' ' && r[k+1] != '\u00a0' {
			continue
		}
		if !(rule(i-1) || rule(i+1) || rule(i-2) || rule(i+2)) {
			continue
		}
		rest := strings.Map(func(c rune) rune {
			if c == '\u00a0' || strings.ContainsRune("│┃|", c) {
				return ' '
			}
			return c
		}, string(r[k+1:]))
		if rest = strings.TrimSpace(rest); rest != "" {
			return true, rest
		}
		// A multi-line or boxed composer: the draft on the row(s) under an
		// empty prompt row (AgentInputBox.content's continuation row, but
		// stricter: anything but a rule there, a status line included,
		// reads as text — never "empty" by mistake, only not confirmed).
		if i+1 < len(rows) && !rule(i+1) {
			next := strings.TrimSpace(strings.Map(func(c rune) rune {
				if c == '\u00a0' || strings.ContainsRune("│┃|", c) {
					return ' '
				}
				return c
			}, rows[i+1]))
			if next != "" {
				return true, next
			}
		}
		return true, ""
	}
	return false, ""
}

// typed is a `/type` request's verdict: its marker line, whether the text
// was pasted (sent or not), and confirmTaken.
type typed struct {
	out       string
	pasted    bool
	confirmed bool
}

// TypeRoute is `POST /vms/:id/type {target, text}`: the guarded type the
// client would otherwise run step by step over exec, done here. Its output
// carries the same markers PaneTypeGuard prints. A target's sendID makes a
// repeated request answer for the first one instead of typing again.
func (e *Engine) TypeRoute(t PaneTarget, text string) (out string, confirmed bool) {
	r := e.sends.once(t.SendID, func() typed { return e.typeInto(t, text) })
	return r.out, r.confirmed
}

func (e *Engine) typeInto(t PaneTarget, text string) typed {
	w, refusal := e.guardTarget(t)
	if refusal != "" {
		return typed{out: refusal}
	}
	lane := e.lane(w)
	if !take(lane, time.Now().Add(e.d(15*time.Second))) {
		// Another message waits in this window's input box.
		return typed{out: markHeld}
	}
	defer release(lane)
	// Again: the wait may have outlived the agent.
	if w, refusal = e.guardTarget(t); refusal != "" {
		return typed{out: refusal}
	}
	idx := w.Index
	if e.menuOpen(idx) {
		return typed{out: markHeld}
	}
	body := vpath.Default().MapTextToReal(text)
	if !t.wantsShell() {
		body = CompletionSafe(body)
	}
	body = strings.ReplaceAll(strings.ReplaceAll(body, "\r\n", "\n"), "\r", "\n")
	if err := e.withPanes(func(c panes.Client) error { return c.Paste(idx, body, true, true) }); err != nil {
		logx.Printf("panes: paste into window %d: %v", idx, err)
		return typed{}
	}
	if t.wantsShell() {
		e.pause(time.Second)
	} else {
		e.settle(idx)
	}
	if now, ref := e.guardTarget(t); ref != "" {
		return typed{out: ref, pasted: true}
	} else if now.Index != idx || now.ID != w.ID {
		return typed{out: markRefused + " identity", pasted: true}
	}
	if t.wantsShell() {
		if e.enter(idx) != nil {
			return typed{pasted: true}
		}
		return typed{out: markOK, pasted: true}
	}
	if e.menuOver(idx, body) {
		return typed{out: markHeld, pasted: true}
	}
	out := e.confirmedEnter(t, idx, body)
	return typed{out: out, pasted: true, confirmed: out == markOK && e.confirmTaken(idx)}
}

func (e *Engine) enter(idx int) error {
	return e.withPanes(func(c panes.Client) error { return c.SendKeys(idx, []string{"Enter"}, false) })
}

// settle waits for the screen to hold still after a paste (at least
// 0.9 s, at most ~6.5 s).
func (e *Engine) settle(idx int) {
	e.pause(500 * time.Millisecond)
	prev, _ := e.capture(idx)
	for i := 0; i < 15; i++ {
		e.pause(400 * time.Millisecond)
		cur, _ := e.capture(idx)
		if cur == prev {
			return
		}
		prev = cur
	}
}

// confirmedEnter: Enter, confirmed by the screen moving; once more if it
// didn't (and no menu came up meanwhile).
func (e *Engine) confirmedEnter(t PaneTarget, idx int, body string) string {
	moved := func(b0 string) bool {
		for i := 0; i < 8; i++ {
			e.pause(300 * time.Millisecond)
			if cur, _ := e.capture(idx); cur != b0 {
				return true
			}
		}
		return false
	}
	b0, _ := e.capture(idx)
	if e.enter(idx) != nil {
		return ""
	}
	if moved(b0) {
		return markOK
	}
	if _, ref := e.guardTarget(t); ref == "" && !e.menuOver(idx, body) {
		b0, _ = e.capture(idx)
		if e.enter(idx) == nil && moved(b0) {
			return markOK
		}
	}
	return markUnconfirmed
}
