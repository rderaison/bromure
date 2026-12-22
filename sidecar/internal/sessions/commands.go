package sessions

import (
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/rderaison/bromure/sidecar/internal/agents"
	"github.com/rderaison/bromure/sidecar/internal/logx"
	"github.com/rderaison/bromure/sidecar/internal/paths"
	"github.com/rderaison/bromure/sidecar/internal/settings"
	"github.com/rderaison/bromure/sidecar/internal/vpath"
	"github.com/rderaison/bromure/sidecar/internal/worktrees"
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

// branchCommand is the branch-* verbs, on a branch's session.
func (e *Engine) branchCommand(s Session, action string, body map[string]any) (map[string]any, error) {
	id := s.ID
	ok200 := map[string]any{"ok": true}
	switch action {
	case "branch-keep":
		return ok200, nil
	case "branch-decline":
		m := s.BranchMerge
		if m == nil || m.Phase != "requested" {
			return ok200, nil
		}
		e.update(id, func(s *Session) { s.BranchMerge = nil })
		asker := id
		if m.AskedBy != nil {
			if a, ok := e.Session(*m.AskedBy); ok {
				asker = a.ID
			}
		}
		go e.tell(asker, "The user declined merging '"+str(s.WorktreeBranch)+"' into '"+m.Target+"' for now. Don't ask again unless they bring it up.")
		return ok200, nil
	}
	if s.WorktreeBranch == nil {
		return nil, bad("not a branch session")
	}
	branch := *s.WorktreeBranch
	if action == "branch-discard" {
		e.closeTab(id)
		if s.BranchRoot != nil {
			go worktrees.Remove(*s.BranchRoot, branch)
		}
		e.update(id, func(s *Session) { s.DeletedAt = Now() })
		return ok200, nil
	}
	into := strOf(body["into"])
	if into == "" && action == "branch-merge" && s.BranchMerge != nil {
		into = s.BranchMerge.Target
	}
	if into == "" {
		into = str(s.BranchParent)
	}
	if into == "" {
		into = "main"
	}
	if b := worktrees.UnsafeBranch(branch, into); b != "" {
		return nil, bad("%s", unsafeBranchWhy(b))
	}
	if action == "branch-pr" {
		return e.resumeCommand(id, map[string]any{"message": worktrees.PullRequestPrompt(branch, into)})
	}
	squash, _ := body["squash"].(bool)
	m := BranchMerge{Target: into, Squash: squash, RemoveAfter: true, StartedAt: *Now(), Phase: "requested"}
	if action == "branch-request" {
		if a := ParseUUID(strOf(body["askedBy"])); a != "" {
			m.AskedBy = &a
		}
	} else {
		m.Phase = "merging"
		if v, ok := body["removeAfter"].(bool); ok {
			m.RemoveAfter = v
		}
	}
	busy := false
	e.update(id, func(s *Session) {
		if was := s.BranchMerge; was != nil {
			if was.Phase == "merging" || action == "branch-request" && was.Phase == "conflicts" {
				busy = true
				return
			}
			if action == "branch-merge" {
				m.AskedBy = was.AskedBy
			}
		}
		s.BranchMerge = &m
	})
	if busy {
		return nil, bad("a merge is already under way")
	}
	if action == "branch-merge" {
		if snap, ok := e.Session(id); ok {
			go e.merge(clone(snap))
		}
	}
	return ok200, nil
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

func unsafeBranchWhy(name string) string {
	return "“" + name + "” isn't a plain branch name — git would read it as an option. Rename the branch, then retry."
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

// Transcript is the session's transcript (Claude's JSONL tail, 24 MB):
// the path its hook reported, else its conversation or the newest in the
// folder's project directory.
func (e *Engine) Transcript(id string) ([]byte, bool) { return e.transcript(id, false) }

// TranscriptExact is Transcript for an automation run's archive: only the
// conversation the session's own hooks named -- its reported path (a
// .jsonl under ~/.claude/projects, symlinks resolved) or its Claude
// session id's file -- never the folder's newest, which may be another
// conversation (CWE-200).
func (e *Engine) TranscriptExact(id string) ([]byte, bool) { return e.transcript(id, true) }

func (e *Engine) transcript(id string, exact bool) ([]byte, bool) {
	s, ok := e.Session(id)
	if !ok {
		return nil, false
	}
	hook := ""
	if s.TranscriptPath != nil {
		if r, err := vpath.Default().ToReal(*s.TranscriptPath); err == nil {
			hook = r
		}
	}
	agentID := ""
	if s.AgentTranscriptID != nil {
		agentID = *s.AgentTranscriptID
	}
	real, _ := vpath.Default().ToReal(s.Cwd)
	p := PickTranscript(hook, agentID, real, paths.Home(), exact)
	if p == "" {
		return nil, false
	}
	f, err := os.Open(p)
	if err != nil {
		return nil, false
	}
	defer f.Close()
	st, _ := f.Stat()
	const capBytes = 24 << 20
	if st.Size() > capBytes {
		_, _ = f.Seek(st.Size()-capBytes, 0)
	}
	data := make([]byte, 0, min64(st.Size(), capBytes))
	buf := make([]byte, 1<<20)
	for {
		n, err := f.Read(buf)
		data = append(data, buf[:n]...)
		if err != nil {
			break
		}
	}
	return data, true
}

// PickTranscript chooses a session's conversation file: the hook's path,
// else its session id's file in the folder's Claude project directory,
// else -- not exact -- the newest there. exact also requires the hook's path
// to resolve (symlinks too) inside ~/.claude/projects as a .jsonl.
func PickTranscript(hook, agentID, cwd, home string, exact bool) string {
	projects := filepath.Join(home, ".claude", "projects")
	if hook != "" {
		if _, err := os.Stat(hook); err == nil && (!exact || insideJSONL(hook, projects)) {
			return hook
		}
	}
	dir := filepath.Join(projects, ClaudeProjectDir(cwd))
	if IsClaudeSessionID(agentID) {
		c := filepath.Join(dir, agentID+".jsonl")
		if _, err := os.Stat(c); err == nil && (!exact || insideJSONL(c, projects)) {
			return c
		}
	}
	if exact {
		return ""
	}
	return newest(dir, ".jsonl")
}

// insideJSONL: p, symlinks resolved, is a .jsonl file under root.
func insideJSONL(p, root string) bool {
	rp, err := filepath.EvalSymlinks(p)
	if err != nil {
		return false
	}
	rr, err := filepath.EvalSymlinks(root)
	if err != nil {
		return false
	}
	rel, err := filepath.Rel(rr, rp)
	if err != nil || rel == "." || strings.HasPrefix(rel, "..") || filepath.IsAbs(rel) {
		return false
	}
	st, err := os.Stat(rp)
	return err == nil && st.Mode().IsRegular() && strings.EqualFold(filepath.Ext(rp), ".jsonl")
}

// IsClaudeSessionID: a Claude session id usable as a file name (no path).
func IsClaudeSessionID(id string) bool {
	if id == "" || len(id) > 128 || id[0] == '.' {
		return false
	}
	for _, r := range id {
		if !(r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z' || r >= '0' && r <= '9' || r == '-' || r == '_') {
			return false
		}
	}
	return true
}

func min64(a, b int64) int64 {
	if a < b {
		return a
	}
	return b
}

// ClaudeProjectDir is how Claude Code names a folder's project directory:
// every character outside [a-zA-Z0-9] becomes '-' (per UTF-16 unit, as its
// JavaScript does) — C:\Users\me\src\x → C--Users-me-src-x.
func ClaudeProjectDir(real string) string {
	var b strings.Builder
	for _, r := range real {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') {
			b.WriteRune(r)
		} else if r > 0xffff {
			b.WriteString("--")
		} else {
			b.WriteByte('-')
		}
	}
	return b.String()
}

// newest is the most recently modified file with ext in dir.
func newest(dir, ext string) string {
	items, err := os.ReadDir(dir)
	if err != nil {
		return ""
	}
	best, bestT := "", time.Time{}
	for _, it := range items {
		if it.IsDir() || !strings.HasSuffix(it.Name(), ext) {
			continue
		}
		info, err := it.Info()
		if err != nil {
			continue
		}
		if best == "" || info.ModTime().After(bestT) {
			best, bestT = filepath.Join(dir, it.Name()), info.ModTime()
		}
	}
	return best
}

// --- branches --------------------------------------------------------------

// StartWorktree starts a session on a new branch of parent's folder.
func (e *Engine) StartWorktree(parent Session, name, tool, message string, initGit bool, base string) (string, int, error) {
	if !validTool(tool) {
		return "", 0, bad("unknown agent %s", tool)
	}
	made, err := e.makeWorktree(parent.Cwd, name, "", initGit, base, tool)
	if err != nil {
		return "", 0, err
	}
	return e.launchBranch(made, name, tool, message, ptr(parent.ID), "“"+parent.Title+"”")
}

func (e *Engine) makeWorktree(dir, name, slug string, initGit bool, base, tool string) (worktrees.Made, error) {
	made, err := worktrees.Make(dir, name, slug, initGit, base, tool)
	if we, ok := err.(*worktrees.Error); ok {
		return made, &Error{we.Status, we.Message}
	} else if err != nil {
		return made, failed("%v", err)
	}
	return made, nil
}

// StartRun is an automation's run (`POST /agent-sessions/run`): the agent
// on a new branch wt/<slug> of the folder when it's a git repository, else
// in the folder itself. The branch, when one was made, comes back too.
func (e *Engine) StartRun(cwd, slug, name, tool, message, base string) (id string, window int, branch string, err error) {
	dir, err := e.startFolder(tool, cwd, false)
	if err != nil {
		return "", 0, "", err
	}
	if !worktrees.IsRepo(dir) {
		id, window, err = e.Start(StartRequest{Tool: tool, Cwd: dir, Message: message})
		return id, window, "", err
	}
	made, err := e.makeWorktree(dir, name, slug, false, base, tool)
	if err != nil {
		return "", 0, "", err
	}
	id, window, err = e.launchBranch(made, name, tool, message, nil, "an automation")
	return id, window, made.Branch, err
}

// launchBranch starts the agent in a checkout worktrees.Make just made,
// known as its branch.
func (e *Engine) launchBranch(made worktrees.Made, name, tool, message string, of *string, from string) (string, int, error) {
	id := NewUUID()
	var msg *string
	if message != "" {
		msg = &message
	}
	ls, err := Launch(tool, msg, nil, "", nil)
	if err != nil {
		return "", 0, err
	}
	idx, err := e.newWindow(made.Dir, tool, ls, map[string]string{
		OptDisplay: name, OptSession: id, OptWorktree: made.Branch, OptParentBranch: made.Parent, OptRootRepo: made.Root,
	})
	if err != nil {
		return "", 0, failed("Couldn't open a window: %v", err)
	}
	s := Session{ID: id, ProfileID: e.HostID, Tool: tool, Title: name, Cwd: made.Dir, CreatedAt: *Now()}
	s.OpeningMessage = msg
	s.WindowIndex = ptr(idx)
	s.LaunchingSince = Now()
	s.LaunchDisplay = ptr(name)
	s.UserTitled = ptr(true)
	s.WorktreeOf = of
	s.WorktreeBranch = ptr(made.Branch)
	s.BranchParent = ptr(made.Parent)
	s.BranchRoot = ptr(made.Root)
	e.put(s)
	logx.Printf("sessions: branch %s of %s → window %d", made.Branch, from, idx)
	return id, idx, nil
}

// OpenBranch is the Branches window's "Open in a session".
func (e *Engine) OpenBranch(dir, branch, parent, root, display, tool string) (string, int, error) {
	if !worktrees.IsWorktreeDir(dir) {
		return "", 0, bad("Not a Bromure worktree")
	}
	id, idx, err := e.Start(StartRequest{Tool: tool, Cwd: dir})
	if err != nil {
		return "", 0, err
	}
	name := display
	if name == "" {
		name = branch
	}
	for _, kv := range [][2]string{{OptWorktree, branch}, {OptParentBranch, parent}, {OptRootRepo, root}, {OptDisplay, name}} {
		if kv[1] != "" {
			e.setOption(idx, kv[0], kv[1])
		}
	}
	e.update(id, func(s *Session) {
		s.Title = name
		s.LaunchDisplay = ptr(name)
		s.UserTitled = ptr(true)
		s.WorktreeBranch = ptr(branch)
		s.BranchParent = nil
		if parent != "" {
			s.BranchParent = ptr(parent)
		}
		s.BranchRoot = nil
		if root != "" {
			s.BranchRoot = ptr(root)
		}
	})
	return id, idx, nil
}

// DiscardWorktree is the Branches window's "Discard".
func (e *Engine) DiscardWorktree(root, branch, session string) {
	if session != "" {
		if s, ok := e.Session(session); ok && str(s.WorktreeBranch) == branch {
			_, _ = e.Command(session, "branch-discard", map[string]any{})
			return
		}
	}
	if root == "" || !strings.HasPrefix(branch, "wt/") {
		return
	}
	worktrees.Remove(root, branch)
	logx.Printf("sessions: discarded left-behind %s", branch)
}

// merge is the merge the user asked for: on its own when the branch is
// clean, else the session's agent finishes it.
func (e *Engine) merge(s Session) {
	if s.WorktreeBranch == nil || s.BranchRoot == nil || s.BranchMerge == nil {
		return
	}
	m := s.BranchMerge
	tip := worktrees.Tip(*s.BranchRoot, *s.WorktreeBranch)
	e.update(s.ID, func(x *Session) {
		if x.BranchMerge != nil && tip != "" {
			x.BranchMerge.StartTip = &tip
		}
	})
	outcome := worktrees.TryMerge(*s.BranchRoot, *s.WorktreeBranch, m.Target, s.Cwd, m.Squash)
	logx.Printf("sessions: merge %s → %s: %s", *s.WorktreeBranch, m.Target, outcome)
	if outcome == worktrees.Merged {
		e.landed(s.ID)
		return
	}
	e.update(s.ID, func(x *Session) {
		if x.BranchMerge != nil {
			x.BranchMerge.Phase = "conflicts"
		}
	})
	if err := e.tell(s.ID, worktrees.MergePrompt(*s.WorktreeBranch, m.Target, m.Squash, outcome)); err != nil {
		// Its agent never heard of it: say so, rather than wait for it.
		e.update(s.ID, func(x *Session) {
			if x.BranchMerge != nil && x.BranchMerge.Phase == "conflicts" {
				x.BranchMerge.Phase = "failed"
				x.BranchMerge.Detail = ptr("The agent couldn't be asked to finish the merge. " + err.Error())
			}
		})
	}
}

// landed: tell whoever asked, and tidy up as asked.
func (e *Engine) landed(id string) {
	s, ok := e.Session(id)
	if !ok || s.BranchMerge == nil {
		return
	}
	m := *s.BranchMerge
	e.update(id, func(x *Session) {
		if x.BranchMerge != nil {
			x.BranchMerge.Phase = "merged"
		}
		x.BranchInfo = nil
	})
	if m.AskedBy != nil && *m.AskedBy != id {
		if _, ok := e.Session(*m.AskedBy); ok {
			go e.tell(*m.AskedBy, "'"+str(s.WorktreeBranch)+"' (session “"+s.Title+"”) is merged into '"+m.Target+"'.")
		}
	}
	if !m.RemoveAfter || s.WorktreeBranch == nil || s.BranchRoot == nil {
		return
	}
	// Work left uncommitted in the checkout stays, and its agent with it.
	if !worktrees.IsClean(s.Cwd) {
		logx.Printf("sessions: %s merged; its checkout has uncommitted work, kept", *s.WorktreeBranch)
		return
	}
	e.closeTab(id)
	worktrees.Remove(*s.BranchRoot, *s.WorktreeBranch)
	e.update(id, func(x *Session) {
		x.FolderMissing = ptr(true)
		x.ArchivedAt = Now()
	})
}

// BranchLoop: every 5 s merges finishing; every 20 s each open branch's
// ahead / behind / uncommitted counts.
func (e *Engine) BranchLoop(stop <-chan struct{}) {
	tick := 0
	t := time.NewTicker(5 * time.Second)
	defer t.Stop()
	for {
		select {
		case <-stop:
			return
		case <-t.C:
		}
		tick++
		e.mu.Lock()
		all := append([]Session{}, e.sessions...)
		e.mu.Unlock()
		for _, s := range all {
			if s.WorktreeBranch == nil || s.BranchRoot == nil || s.DeletedAt != nil {
				continue
			}
			if m := s.BranchMerge; m != nil && (m.Phase == "merging" || m.Phase == "conflicts") {
				if worktrees.Landed(*s.BranchRoot, *s.WorktreeBranch, m.Target, m.Squash, s.Cwd, str(m.StartTip)) {
					e.landed(s.ID)
				} else if time.Since(m.StartedAt.Time) > 30*time.Minute {
					e.update(s.ID, func(x *Session) {
						if x.BranchMerge != nil {
							x.BranchMerge.Phase = "failed"
							x.BranchMerge.Detail = ptr("The merge hasn't landed after 30 minutes — ask the agent where it stands.")
						}
					})
				}
				continue
			}
			if tick%4 != 0 || (s.BranchMerge != nil && s.BranchMerge.Phase == "merged") || (s.FolderMissing != nil && *s.FolderMissing) {
				continue
			}
			if p := worktrees.ProbeBranch(s.Cwd, str(s.BranchParent)); p != nil {
				info := &BranchInfo{Ahead: p.Ahead, Behind: p.Behind, Changed: p.Changed, CheckedAt: *Now()}
				e.update(s.ID, func(x *Session) {
					o := x.BranchInfo
					if o == nil || o.Ahead != info.Ahead || o.Behind != info.Behind || o.Changed != info.Changed {
						x.BranchInfo = info
					}
					if x.BranchRoot == nil {
						x.BranchRoot = ptr(p.Root)
					}
					if x.BranchParent == nil {
						x.BranchParent = ptr(p.Parent)
					}
				})
			} else if real, err := vpath.Default().ToReal(s.Cwd); err == nil {
				if _, err := os.Stat(real); os.IsNotExist(err) {
					e.update(s.ID, func(x *Session) { x.FolderMissing = ptr(true) })
				}
			}
		}
	}
}

// --- approvals -------------------------------------------------------------

func approvalsLevel(tool string) string {
	v := settings.String(settings.ApprovalPrefix+tool, "")
	switch v {
	case "ask", "auto", "full":
		return v
	}
	return "ask"
}

// SetApprovals saves a level for a tool.
func SetApprovals(tool, level string) error {
	switch level {
	case "ask", "auto", "full":
	default:
		return bad("level must be ask, auto or full")
	}
	if tool == "omp" && level == "auto" {
		return bad("Oh My Pi has no middle mode")
	}
	return settings.Set(settings.ApprovalPrefix+tool, level)
}

// ApprovalFlags are the flags after the agent's command.
func ApprovalFlags(tool string) []string {
	switch level := approvalsLevel(tool); {
	case level == "ask":
		return nil
	case tool == "claude" && level == "auto":
		return []string{"--permission-mode", "auto"}
	case tool == "claude" && level == "full":
		return []string{"--dangerously-skip-permissions"}
	case tool == "grok" && level == "auto":
		return []string{"--permission-mode", "auto"}
	case tool == "grok" && level == "full":
		return []string{"--always-approve"}
	case tool == "kimi" && level == "auto":
		return []string{"--yolo"}
	case tool == "kimi" && level == "full":
		return []string{"--auto"}
	case tool == "omp" && level == "full":
		return []string{"--auto-approve"}
	}
	return nil
}

// CodexOverrides are Codex's approval settings as -c overrides.
func CodexOverrides() [][2]string {
	switch approvalsLevel("codex") {
	case "auto":
		return [][2]string{{"approval_policy", "never"}, {"sandbox_mode", "workspace-write"}}
	case "full":
		return [][2]string{{"approval_policy", "never"}, {"sandbox_mode", "danger-full-access"}}
	}
	return nil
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
