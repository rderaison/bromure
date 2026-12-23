package sessions

import (
	"bytes"
	"encoding/base64"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode/utf16"

	"github.com/rderaison/bromure/sidecar/internal/hostexec"
	"github.com/rderaison/bromure/sidecar/internal/logx"
	"github.com/rderaison/bromure/sidecar/internal/panes"
	"github.com/rderaison/bromure/sidecar/internal/paths"
	"github.com/rderaison/bromure/sidecar/internal/vpath"
)

// A message for a session is delivered in the background, and its request
// answered with what came of it: typed or resumed, or why not. Still under
// way after sendBudget, it is answered "pending" with an op, whose outcome
// `send-status` gives (Bromure AC's own /agent-sessions/<id>/send).

const (
	// sendBudget is how long a request waits for the outcome: clients give
	// up on the reply at 12 s.
	sendBudget = 8 * time.Second
	// sendPatience is how long a user's message waits for a dialog to be
	// answered: clients stop asking for the outcome at 120 s and keep the
	// draft, so it must be settled by then, never typed later.
	sendPatience = 90 * time.Second
	// noticePatience is for messages nobody watches (a merge to finish).
	noticePatience = 10 * time.Minute
	// opsKept is how many sends' outcomes are remembered.
	opsKept = 200
)

// outcome is what delivering a message came to: err, or how it went in.
type outcome struct {
	delivery string // "typed", "resumed"
	err      error
}

// sendOp is one delivery.
type sendOp struct {
	id      string
	session string
	done    chan struct{}
	out     outcome // set before done is closed

	mu      sync.Mutex
	waiting string // why it hasn't gone in yet
}

func (o *sendOp) setWaiting(why string) {
	o.mu.Lock()
	o.waiting = why
	o.mu.Unlock()
}

// startOp delivers in the background; after sees the outcome before any
// reply tells it.
func (e *Engine) startOp(session string, deliver func(waiting func(string)) outcome, after func(outcome)) *sendOp {
	o := &sendOp{id: NewUUID(), session: session, done: make(chan struct{})}
	e.opsMu.Lock()
	if e.ops == nil {
		e.ops = map[string]*sendOp{}
	}
	e.ops[o.id] = o
	e.opOrder = append(e.opOrder, o.id)
	for len(e.opOrder) > opsKept {
		delete(e.ops, e.opOrder[0])
		e.opOrder = e.opOrder[1:]
	}
	e.opsMu.Unlock()
	go func() {
		o.out = deliver(o.setWaiting)
		if after != nil {
			after(o.out)
		}
		close(o.done)
	}()
	return o
}

// reply is o's outcome once it is known, or after budget "pending".
func (o *sendOp) reply(budget time.Duration) (map[string]any, error) {
	t := time.NewTimer(budget)
	defer t.Stop()
	select {
	case <-o.done:
		if o.out.err != nil {
			return nil, o.out.err
		}
		return map[string]any{"ok": true, "delivery": o.out.delivery}, nil
	case <-t.C:
	}
	r := map[string]any{"ok": false, "delivery": "pending", "op": o.id}
	o.mu.Lock()
	if o.waiting != "" {
		r["reason"] = o.waiting
	}
	o.mu.Unlock()
	return r, nil
}

// sendStatus is a pending send's outcome so far (`POST …/send-status {op}`).
func (e *Engine) sendStatus(session, op string) (map[string]any, error) {
	e.opsMu.Lock()
	o := e.ops[ParseUUID(op)]
	e.opsMu.Unlock()
	if o == nil || o.session != session {
		return nil, bad("unknown send")
	}
	return o.reply(0)
}

// deliver gets text to session id's agent: typed when it runs, else as
// the opening message of a resumed one.
func (e *Engine) deliver(id, text string, patience time.Duration, waiting func(string)) outcome {
	// Muse's `resume` takes no message: typed once it's up.
	first := &text
	if s, ok := e.Session(id); ok && s.Tool == "muse" {
		first = nil
	}
	if opened, err := e.ensureOpen(id, first); err != nil {
		return outcome{err: err}
	} else if opened && first != nil {
		return outcome{delivery: "resumed"}
	}
	if t := e.typeMessage(id, text, patience, waiting); !t.typed {
		return outcome{err: bad("%s", t.reason)}
	}
	return outcome{delivery: "typed"}
}

// tell is deliver for a message of ours that nobody waits for.
func (e *Engine) tell(id, text string) error {
	return e.deliver(id, text, noticePatience, nil).err
}

// ensureOpen opens a tab for a session that has none, or whose agent
// ended and left its shell there (that tab stays, no longer the
// session's); opened false when it runs already. One at a time: two clicks
// on Resume opened two tabs.
func (e *Engine) ensureOpen(id string, message *string) (opened bool, err error) {
	e.launchMu.Lock()
	defer e.launchMu.Unlock()
	s, ok := e.Session(id)
	if !ok {
		return false, notFound("unknown session")
	}
	if w := s.WindowIndex; w != nil {
		if !e.agentLeft(s) {
			return false, nil
		}
		if now, why := e.sessionWindow(id); why == "" {
			e.setOption(now.Index, OptSession, "")
		}
	}
	resume := str(s.AgentTranscriptID)
	return true, e.openTab(s, message, &resume)
}

// agentLeft: session s's agent ran in its tab and isn't there any more
// (not behind another program, not starting). Only when the pane host
// says so: a failed look isn't an agent gone.
func (e *Engine) agentLeft(s Session) bool {
	if s.AgentSeenAt == nil || s.LaunchingSince != nil {
		return false
	}
	var procs []panes.Proc
	if e.withPanes(func(c panes.Client) error {
		var err error
		procs, err = c.ProcTable()
		return err
	}) != nil {
		return false
	}
	seen := false
	for _, p := range procs {
		if p.Window != *s.WindowIndex {
			continue
		}
		seen = true
		if AgentTool(p.Args) != "" {
			return false
		}
	}
	return seen
}

// openTab starts session s's agent in a new tab and binds it.
func (e *Engine) openTab(s Session, message, resume *string) error {
	ls, err := Launch(s.Tool, message, resume, "", nil)
	if err != nil {
		return err
	}
	idx, err := e.newWindow(s.Cwd, s.Tool, ls, map[string]string{OptDisplay: s.Title, OptSession: s.ID})
	if err != nil {
		return failed("Couldn't open a window: %v", err)
	}
	e.change(s.ID, func(x *Session) {
		x.WindowIndex = ptr(idx)
		x.LaunchDisplay = ptr(x.Title)
		x.LaunchingSince = Now()
		x.ResumedAt = Now()
		x.EndedAt = nil
		x.ArchivedAt = nil
	})
	return nil
}

// --- the verbs -------------------------------------------------------------

// sendCommand is `POST …/send {text}`.
func (e *Engine) sendCommand(id, text string) (map[string]any, error) {
	if text == "" {
		return nil, bad("text required")
	}
	return e.startOp(id, func(waiting func(string)) outcome {
		return e.deliver(id, text, sendPatience, waiting)
	}, nil).reply(e.d(sendBudget))
}

// resumeCommand is `POST …/resume {message?, attachments?}`. ok is true
// while the message still waits (delivery "pending", with its op): a client
// from before that reads anything else as a session that didn't resume.
func (e *Engine) resumeCommand(id string, body map[string]any) (map[string]any, error) {
	files := attachmentList(body["attachments"])
	staged, err := Stage(files)
	if err != nil {
		return nil, err
	}
	message := withFiles(strOf(body["message"]), staged)
	if message == "" {
		if _, err := e.ensureOpen(id, nil); err != nil {
			return nil, err
		}
		e.update(id, func(s *Session) { s.ArchivedAt = nil })
		return map[string]any{"ok": true}, nil
	}
	e.update(id, func(s *Session) { s.ArchivedAt = nil })
	r, err := e.startOp(id, func(waiting func(string)) outcome {
		return e.deliver(id, message, noticePatience, waiting)
	}, nil).reply(e.d(sendBudget))
	if err != nil {
		return nil, err
	}
	r["ok"] = true
	if len(files) > 0 {
		r["attachments"] = len(staged)
	}
	return r, nil
}

// reviewSend sends the draft review comments; each is marked sent only
// once they went in. While one send of them is under way, asking again
// answers for that one.
func (e *Engine) reviewSend(id string) (map[string]any, error) {
	e.reviewMu.Lock()
	o := e.reviewOps[id]
	n := 0
	if o == nil {
		s, ok := e.Session(id)
		if !ok {
			e.reviewMu.Unlock()
			return nil, notFound("unknown session")
		}
		var drafts []ReviewComment
		ids := map[string]bool{}
		for _, c := range s.ReviewComments {
			if c.SentAt == nil {
				drafts = append(drafts, c)
				ids[c.ID] = true
			}
		}
		if len(drafts) == 0 {
			e.reviewMu.Unlock()
			return map[string]any{"ok": true, "sent": 0}, nil
		}
		n = len(drafts)
		message := ReviewMessage(drafts)
		o = e.startOp(id, func(waiting func(string)) outcome {
			return e.deliver(id, message, sendPatience, waiting)
		}, func(out outcome) {
			if out.err == nil {
				e.update(id, func(s *Session) {
					kept := append([]ReviewComment{}, s.ReviewComments...)
					for i := range kept {
						if ids[kept[i].ID] {
							kept[i].SentAt = Now()
						}
					}
					s.ReviewComments = kept
				})
			}
			e.reviewMu.Lock()
			delete(e.reviewOps, id)
			e.reviewMu.Unlock()
		})
		if e.reviewOps == nil {
			e.reviewOps = map[string]*sendOp{}
		}
		e.reviewOps[id] = o
	}
	e.reviewMu.Unlock()
	r, err := o.reply(e.d(sendBudget))
	if err != nil {
		return nil, err
	}
	if r["delivery"] == "pending" {
		n = 0
	}
	r["ok"], r["sent"] = true, n
	return r, nil
}

// --- files and long messages -----------------------------------------------

func attachmentList(v any) []map[string]any {
	l, _ := v.([]any)
	var out []map[string]any
	for _, x := range l {
		if m, ok := x.(map[string]any); ok {
			out = append(out, m)
		}
	}
	return out
}

// withFiles is a message naming the files staged for it.
func withFiles(message string, staged []string) string {
	if len(staged) == 0 {
		return message
	}
	if message != "" {
		message += "\n\n"
	}
	return message + strings.Join(staged, "\n")
}

// Stage writes files dropped on a client's composer ({name, data,
// folder?}) to ~/.bromure/drops; their virtual paths. All or an error: a
// message mustn't go without the file it talks about.
func Stage(attachments []map[string]any) ([]string, error) {
	if len(attachments) == 0 {
		return nil, nil
	}
	if err := os.MkdirAll(paths.DropsDir(), 0o755); err != nil {
		return nil, failed("Couldn't save the attached files: %v", err)
	}
	stamp := strconv.FormatInt(time.Now().UnixMilli(), 10)
	var out []string
	for i, a := range attachments {
		name := filepath.Base(strings.ReplaceAll(strOf(a["name"]), `\`, "/"))
		data, err := base64.StdEncoding.DecodeString(strOf(a["data"]))
		if err != nil || name == "" || name == "." || name == ".." || name == string(filepath.Separator) {
			return nil, bad("Couldn't read the attached file “%s”.", name)
		}
		fname := stamp + "_" + strconv.Itoa(i) + "_" + name
		dest := filepath.Join(paths.DropsDir(), fname)
		folder, _ := a["folder"].(bool)
		if err := stageOne(dest, data, folder); err != nil {
			return nil, failed("Couldn't save the attached file “%s”: %v", name, err)
		}
		out = append(out, vpath.GuestHome+"/.bromure/drops/"+fname)
	}
	return out, nil
}

func stageOne(dest string, data []byte, folder bool) error {
	if !folder {
		return os.WriteFile(dest, data, 0o644)
	}
	if err := os.MkdirAll(dest, 0o755); err != nil {
		return err
	}
	return hostexec.UntarReader(bytes.NewReader(data), dest)
}

// maxLaunchMessage is the longest opening message (UTF-16 units) passed on
// the agent's command line: CreateProcess takes 32,767 in all, cmd.exe
// 8,191, and one argument on Linux 128 KB.
func maxLaunchMessage(windows, throughCmd bool) int {
	switch {
	case throughCmd:
		return 4000
	case windows:
		return 24000
	}
	return 100000
}

// launchMessage is the message as the agent's command line can carry it:
// itself, or a pointer to the file save put it in when it is too long, or
// goes through cmd.exe, which would read its line breaks, quotes and
// percent signs as its own.
func launchMessage(m string, windows, throughCmd bool, save func(string) (string, error)) (string, error) {
	if len(utf16.Encode([]rune(m))) <= maxLaunchMessage(windows, throughCmd) &&
		!(throughCmd && strings.ContainsAny(m, "\r\n\"%&|<>^!")) {
		return m, nil
	}
	p, err := save(m)
	if err != nil {
		return "", failed("Couldn't save the message for the agent: %v", err)
	}
	return "Read the file " + p + " and do what it says: it is my message, saved there because it is long.", nil
}

func saveMessage(m string) (string, error) {
	if err := os.MkdirAll(paths.DropsDir(), 0o755); err != nil {
		return "", err
	}
	p := filepath.Join(paths.DropsDir(), "message-"+NewUUID()+".md")
	if err := os.WriteFile(p, []byte(m), 0o600); err != nil {
		return "", err
	}
	logx.Printf("sessions: a long opening message went to %s", p)
	return p, nil
}
