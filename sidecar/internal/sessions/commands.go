package sessions

import (
	"os"
	"strconv"
	"strings"

	"github.com/rderaison/bromure/sidecar/internal/agents"
	"github.com/rderaison/bromure/sidecar/internal/logx"
	"github.com/rderaison/bromure/sidecar/internal/vpath"
)

// StartRequest starts an agent in a new window.
type StartRequest struct {
	Tool        string
	Cwd         string // virtual (or "~")
	CloneURL    string
	Message     string
	Attachments []map[string]any
	ExtraArgs   []string
}

func validTool(t string) bool {
	for _, x := range agents.Tools {
		if x == t {
			return true
		}
	}
	return false
}

// Start starts an agent; its session id and window index.
func (e *Engine) Start(req StartRequest) (string, int, error) {
	dir, err := e.startFolder(req.Tool, req.Cwd, req.CloneURL != "")
	if err != nil {
		return "", 0, err
	}
	staged, err := Stage(req.Attachments)
	if err != nil {
		return "", 0, err
	}
	message := withFiles(req.Message, staged)
	id := NewUUID()
	title := Title(message, req.Tool, dir)
	var msg *string
	if message != "" {
		msg = &message
	}
	ls, err := Launch(req.Tool, msg, nil, req.CloneURL, req.ExtraArgs)
	if err != nil {
		return "", 0, err
	}
	idx, err := e.newWindow(dir, req.Tool, ls, map[string]string{OptDisplay: title, OptSession: id})
	if err != nil {
		return "", 0, failed("Couldn't open a window: %v", err)
	}
	s := Session{ID: id, ProfileID: e.HostID, Tool: req.Tool, Title: title, Cwd: dir, CreatedAt: *Now()}
	if req.CloneURL != "" {
		s.CloneURL = ptr(req.CloneURL)
	}
	if req.Message != "" {
		s.OpeningMessage = ptr(req.Message)
	}
	s.WindowIndex = ptr(idx)
	s.LaunchingSince = Now()
	s.LaunchDisplay = ptr(title)
	e.put(s)
	logx.Printf("sessions: started %s %s in window %d (%s)", req.Tool, id, idx, dir)
	return id, idx, nil
}

// startFolder is the folder to start tool in (virtual), when both are
// here; create makes the folder (a clone goes into it).
func (e *Engine) startFolder(tool, cwd string, create bool) (string, error) {
	if !validTool(tool) {
		return "", bad("unknown agent %s", tool)
	}
	if spec, ok := agents.Get(tool); ok && agents.IsKnownMissing(tool) {
		if spec.Unavailable != "" {
			return "", bad("%s: %s.", spec.Name, spec.Unavailable)
		}
		return "", bad("%s isn't installed on this machine. Install it from Agents in the Bromure Sidecar menu.", spec.Name)
	}
	m := vpath.Default()
	real, err := m.ToReal(cwd)
	if err != nil {
		return "", bad("%s", err.Error())
	}
	dir, err := m.ToVirtual(real)
	if err != nil {
		return "", bad("%s", err.Error())
	}
	if err := vpath.CheckCwd(dir); err != nil {
		return "", bad("%s: %s", dir, err.Error())
	}
	if create {
		_ = os.MkdirAll(real, 0o755)
	}
	if st, err := os.Stat(real); err != nil || !st.IsDir() {
		return "", bad("No folder %s on this machine", dir)
	}
	return dir, nil
}

// Command runs one verb on a session (`POST /agent-sessions/:id/<verb>`).
// Each verb changes its own fields of the stored record (update): what a
// refresh or another verb wrote meanwhile stays.
func (e *Engine) Command(id, action string, body map[string]any) (map[string]any, error) {
	s, ok := e.Session(id)
	if !ok {
		return nil, notFound("unknown session")
	}
	id = s.ID
	ok200 := map[string]any{"ok": true}
	switch action {
	case "resume":
		return e.resumeCommand(id, body)
	case "send":
		return e.sendCommand(id, strOf(body["text"]))
	case "send-status":
		return e.sendStatus(id, strOf(body["op"]))
	case "keys":
		keys := strList(body["keys"])
		if s.WindowIndex == nil || len(keys) == 0 || len(keys) > 12 {
			return nil, bad("keys required on a live session")
		}
		w, why := e.sessionWindow(id)
		if why == "" && e.sendKeys(w.Index, keys) != nil {
			why = whyHost
		}
		if why != "" {
			return nil, bad("%s", strings.ReplaceAll(why, "the message wasn't typed", "the keys weren't sent"))
		}
	case "close":
		e.closeTab(id)
	case "archive":
		e.closeTab(id)
		e.update(id, func(s *Session) { s.ArchivedAt = Now() })
	case "unarchive":
		e.update(id, func(s *Session) { s.ArchivedAt = nil })
	case "delete":
		e.closeTab(id)
		e.update(id, func(s *Session) { s.DeletedAt = Now() })
	case "forget":
		e.closeTab(id)
		e.mu.Lock()
		kept := []Session{}
		for _, x := range e.sessions {
			if x.ID != id {
				kept = append(kept, x)
			}
		}
		e.sessions = kept
		e.saveLocked()
		e.mu.Unlock()
		e.notify()
	case "rename":
		t := strings.TrimSpace(strOf(body["title"]))
		if t == "" {
			return nil, bad("title required")
		}
		e.update(id, func(s *Session) {
			s.Title = t
			s.UserTitled = ptr(true)
			// The tab is known by this name from now on: a client checks
			// launchDisplay against the tab's @display before it types.
			s.LaunchDisplay = ptr(t)
		})
		if w, why := e.sessionWindow(id); why == "" {
			e.setOption(w.Index, OptDisplay, t)
		}
	case "worktree":
		name := strings.TrimSpace(strOf(body["name"]))
		if name == "" {
			words := strings.Fields(strOf(body["message"]))
			if len(words) > 6 {
				words = words[:6]
			}
			name = "branch"
			if len(words) > 0 {
				name = strings.Join(words, " ")
			}
		}
		tool := strOf(body["tool"])
		if tool == "" {
			tool = s.Tool
		}
		initGit, _ := body["initGit"].(bool)
		nid, idx, err := e.StartWorktree(s, name, tool, strOf(body["message"]), initGit, strOf(body["base"]))
		if err != nil {
			return nil, err
		}
		return map[string]any{"ok": true, "id": nid, "window": idx}, nil
	case "branch-request", "branch-merge", "branch-decline", "branch-pr", "branch-discard", "branch-keep":
		return e.branchCommand(s, action, body)
	case "review":
		return e.reviewCommand(id, body)
	case "signin":
		st, err := agents.StartLogin(s.Tool)
		return st, loginErr(err)
	case "signin-state":
		return agents.LoginState(s.Tool), nil
	case "signin-code":
		st, err := agents.SubmitCode(s.Tool, strOf(body["code"]))
		return st, loginErr(err)
	case "signin-cancel":
		agents.Cancel(s.Tool, "")
		return agents.LoginState(s.Tool), nil
	case "restart":
		e.launchMu.Lock()
		defer e.launchMu.Unlock()
		// {ifIdle}: only an agent whose hooks say it's at rest, on the
		// conversation they name (an agent update).
		if idle, _ := body["ifIdle"].(bool); idle {
			w, why := e.sessionWindow(id)
			if why != "" || w.Options[OptStatus] != "done" || str(s.AgentTranscriptID) == "" {
				return nil, conflict("The agent isn't idle.")
			}
		}
		e.closeTab(id)
		var msg, resume *string
		if t := str(s.AgentTranscriptID); t != "" {
			resume = &t
		} else {
			msg = s.OpeningMessage
		}
		if err := e.openTab(s, msg, resume); err != nil {
			return nil, err
		}
	case "delegation-link":
		uuid := func(key string) *string {
			if u := ParseUUID(strOf(body[key])); u != "" {
				return &u
			}
			return nil
		}
		e.update(id, func(s *Session) {
			s.ParentSessionID = uuid("parentSessionID")
			s.DelegationID = uuid("delegationID")
		})
	case "nickname":
		var nick *string
		if n := strings.Trim(strings.TrimSpace(strOf(body["nickname"])), "@"); n != "" {
			nick = &n
		}
		e.update(id, func(s *Session) { s.Nickname = nick })
	default:
		return nil, notSupported("%s isn't available on a native machine", action)
	}
	return ok200, nil
}

// closeTab closes session id's tab, if it still is the session's.
func (e *Engine) closeTab(id string) {
	if w, why := e.sessionWindow(id); why == "" {
		e.killWindow(w.Index)
	}
	e.change(id, func(s *Session) {
		s.WindowIndex = nil
		s.LaunchingSince = nil
		s.AgentAlive = ptr(false)
		if s.EndedAt == nil {
			s.EndedAt = Now()
		}
	})
}

// reviewCommand is `POST …/review {op}`.
func (e *Engine) reviewCommand(id string, body map[string]any) (map[string]any, error) {
	switch strOf(body["op"]) {
	case "add":
		text := strings.TrimSpace(strOf(body["text"]))
		if text == "" {
			return nil, bad("text required")
		}
		c := ReviewComment{ID: NewUUID(), Text: text, CreatedAt: *Now()}
		if f, ok := body["file"].(string); ok {
			c.File = &f
		}
		if l, ok := body["line"].(float64); ok {
			c.Line = ptr(int(l))
		}
		e.update(id, func(s *Session) {
			// Copied, never appended in place: snapshots share the array.
			s.ReviewComments = append(append([]ReviewComment{}, s.ReviewComments...), c)
		})
	case "remove":
		cid := ParseUUID(strOf(body["comment"]))
		if cid == "" {
			return nil, bad("comment required")
		}
		e.update(id, func(s *Session) {
			var kept []ReviewComment
			for _, c := range s.ReviewComments {
				if c.ID != cid {
					kept = append(kept, c)
				}
			}
			s.ReviewComments = kept
		})
	case "viewed":
		p, ok := body["path"].(string)
		if !ok {
			return nil, bad("path required")
		}
		fp, set := body["fingerprint"].(string)
		e.update(id, func(s *Session) {
			var v map[string]string
			for k, x := range s.ReviewViewed {
				if k != p {
					if v == nil {
						v = map[string]string{}
					}
					v[k] = x
				}
			}
			if set {
				if v == nil {
					v = map[string]string{}
				}
				v[p] = fp
			}
			s.ReviewViewed = v
		})
	case "send":
		return e.reviewSend(id)
	default:
		return nil, bad("op must be add, remove, viewed or send")
	}
	return map[string]any{"ok": true}, nil
}

func loginErr(err error) error {
	if err == nil {
		return nil
	}
	if le, ok := err.(*agents.LoginError); ok {
		return &Error{le.Status, le.Message}
	}
	return failed("%v", err)
}

// ReviewMessage is Bromure AC's AgentSessionEngine.reviewMessage, word for word.
func ReviewMessage(comments []ReviewComment) string {
	lines := []string{"Review comments on your changes — address each one, then reply briefly with what you changed:"}
	if len(comments) == 1 {
		lines[0] = "A review comment on your changes — address it, then reply briefly with what you changed:"
	}
	lines = append(lines, "")
	for i, c := range comments {
		at := ""
		switch {
		case c.File != nil && c.Line != nil:
			at = "`" + *c.File + "` line " + strconv.Itoa(*c.Line) + ": "
		case c.File != nil:
			at = "`" + *c.File + "`: "
		}
		lines = append(lines, strconv.Itoa(i+1)+". "+at+c.Text)
	}
	return strings.Join(lines, "\n")
}

// --- helpers ---------------------------------------------------------------

func strOf(v any) string {
	s, _ := v.(string)
	return s
}

func strList(v any) []string {
	arr, _ := v.([]any)
	out := []string{}
	for _, x := range arr {
		if s, ok := x.(string); ok {
			out = append(out, s)
		}
	}
	return out
}
