package sessions

import (
	"bytes"
	"encoding/json"
	"errors"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/rderaison/bromure/sidecar/internal/logx"
	"github.com/rderaison/bromure/sidecar/internal/panes"
	"github.com/rderaison/bromure/sidecar/internal/paths"
	"github.com/rderaison/bromure/sidecar/internal/store"
	"github.com/rderaison/bromure/sidecar/internal/vpath"
)

// Window options the engine reads and writes (Tmux.swift's fields).
const (
	OptDisplay      = "@display"
	OptSession      = "@bromure_session"
	OptStatus       = "@bromure_status"
	OptTranscript   = "@bromure_transcript"
	OptAgentSession = "@bromure_agent_session"
	OptWorktree     = "@worktree"
	OptParentBranch = "@parent_branch"
	OptRootRepo     = "@root_repo"
)

// Window is one pane host window as the engine sees it (paths virtual).
type Window struct {
	Index          int
	Name           string
	Display        string
	Cwd            string
	PaneID         string
	PID            int
	StartedAt      time.Time
	Alive          bool
	ExitCode       *int
	Active         bool
	Status         string
	SessionID      string
	TranscriptPath string
	AgentSessionID string
	Worktree       string
	ParentBranch   string
	RootRepo       string
}

// Title is the display name when set by us, else the window name.
func (w Window) Title() string {
	if w.Display != "" {
		return w.Display
	}
	return w.Name
}

// AgentProc is the agent running in a window.
type AgentProc struct {
	Tool      string
	PID       int
	StartedAt time.Time
}

// Snapshot is the sessions reconciled against the live windows.
type Snapshot struct {
	Sessions []Session
	Windows  []Window
	Agents   map[int]AgentProc
	// Agents on a screen that waits for the user before any hook ran
	// (Claude's folder-trust dialog runs before its hooks exist).
	Prompting map[int]bool
	PanesUp   bool
}

// Engine owns the sessions.
type Engine struct {
	HostID  string
	connect func() (panes.Client, error)

	mu           sync.Mutex
	client       panes.Client
	sessions     []Session
	lastWindows  []Window
	lastAgents   map[int]AgentProc
	lastPrompt   map[int]bool
	lastRefresh  time.Time
	panesUp      bool
	onChange     []func()
	saveDisabled bool
	file         *store.File // sessions.json
	// Each session's agent status at the last refresh ("" = no agent):
	// what CountsReply compares against. In memory only: a session seen
	// for the first time since launch is a baseline, never a reply.
	replyBaseline map[string]string
	// Replies a hook reported per window since the last refresh (a turn
	// that ended, a question), and the status it moved to: a turn whose
	// working and done hooks both land between two refreshes reads
	// done → done to them, and was lost.
	hookReplies map[int]int
	hookStatus  map[int]string
	// refreshMu runs one refresh at a time, from listing the windows to
	// reconciling them: a second poll that listed before the first one's
	// reconcile counted a hook's reply would put the status it listed back
	// as the baseline, and the next refresh counted the same turn again.
	refreshMu sync.Mutex
	// hookMu runs one hook's status report at a time: the status read, its
	// reply count and the option write. The control server handles
	// connections concurrently, and two reports that both read the old
	// status counted one move twice. Not mu: withPanes takes it.
	hookMu sync.Mutex

	// Typing (typing.go): each window's turn, and the `/type` sends seen.
	// hurry divides its pauses and limits (tests).
	laneMu sync.Mutex
	lanes  map[string]chan struct{}
	sends  typeLedger
	hurry  time.Duration
	// Deliveries under way and the last ones done (delivery.go).
	opsMu     sync.Mutex
	ops       map[string]*sendOp
	opOrder   []string
	reviewMu  sync.Mutex
	reviewOps map[string]*sendOp
	// launchMu opens one session's tab at a time.
	launchMu sync.Mutex
	// touched is when a session's tab was last opened or closed here, and
	// listedAt when the windows being reconciled were listed: a listing
	// from before that knows nothing of it.
	touched  map[string]time.Time
	listedAt time.Time
}

// New loads sessions.json and the host id.
func New(connect func() (panes.Client, error)) *Engine {
	e := &Engine{connect: connect, lastAgents: map[int]AgentProc{}, lastPrompt: map[int]bool{}}
	id, err := os.ReadFile(paths.HostIDFile())
	if e.HostID = ParseUUID(string(id)); e.HostID == "" {
		// A new id is a new machine to every client: a file that only
		// couldn't be read this time is left for the next start.
		e.HostID = NewUUID()
		if err == nil || errors.Is(err, fs.ErrNotExist) {
			if err := store.WriteFile(paths.HostIDFile(), []byte(e.HostID), 0o600); err != nil {
				logx.Printf("sessions: host id: %v", err)
			}
		}
	}
	e.file = &store.File{Path: paths.SessionsFile()}
	data, err := e.file.Read()
	if err != nil {
		logx.Printf("sessions: %v", err)
	}
	list, bad := decodeSessions(data)
	if bad > 0 {
		logx.Printf("sessions: %d record(s) in %s couldn't be read", bad, paths.SessionsFile())
		e.file.Damaged()
	}
	e.sessions = list
	return e
}

// decodeSessions reads sessions.json record by record: one that can't be
// read doesn't take the others with it. bad counts what was lost.
func decodeSessions(data []byte) (list []Session, bad int) {
	if len(bytes.TrimSpace(data)) == 0 {
		return nil, 0
	}
	d := json.NewDecoder(bytes.NewReader(data))
	if t, err := d.Token(); err != nil || t != json.Delim('[') {
		return nil, 1
	}
	for d.More() {
		var raw json.RawMessage
		if d.Decode(&raw) != nil {
			return list, bad + 1 // cut short: what comes after is lost
		}
		var s Session
		if json.Unmarshal(raw, &s) != nil || ParseUUID(s.ID) == "" {
			bad++
			continue
		}
		list = append(list, s)
	}
	if _, err := d.Token(); err != nil {
		bad++
	}
	return list, bad
}

// OnChange registers a callback for session list changes.
func (e *Engine) OnChange(f func()) {
	e.mu.Lock()
	e.onChange = append(e.onChange, f)
	e.mu.Unlock()
}

func (e *Engine) notify() {
	e.mu.Lock()
	fs := append([]func(){}, e.onChange...)
	e.mu.Unlock()
	for _, f := range fs {
		go f()
	}
}

// Panes is a live pane host client (reconnected when it dropped).
func (e *Engine) Panes() (panes.Client, error) {
	e.mu.Lock()
	defer e.mu.Unlock()
	return e.panesLocked()
}

func (e *Engine) panesLocked() (panes.Client, error) {
	if e.client != nil {
		return e.client, nil
	}
	c, err := e.connect()
	if err != nil {
		return nil, err
	}
	e.client = c
	return c, nil
}

// withPanes runs f with a client; a transport error drops the client so
// the next call reconnects.
func (e *Engine) withPanes(f func(panes.Client) error) error {
	c, err := e.Panes()
	if err != nil {
		return err
	}
	err = f(c)
	if err != nil && isTransport(err) {
		e.mu.Lock()
		if e.client == c {
			e.client.Close()
			e.client = nil
		}
		e.mu.Unlock()
	}
	return err
}

func isTransport(err error) bool {
	s := err.Error()
	for _, w := range []string{"broken pipe", "connection", "EOF", "closed", "forcibly", "reset"} {
		if strings.Contains(s, w) {
			return true
		}
	}
	return false
}

// --- snapshot --------------------------------------------------------------

// Snapshot reconciles at most every half second, however many clients poll.
func (e *Engine) Snapshot() Snapshot {
	e.mu.Lock()
	stale := time.Since(e.lastRefresh) > 500*time.Millisecond
	e.mu.Unlock()
	if stale {
		e.refreshIfStale()
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	return Snapshot{
		Sessions:  append([]Session{}, e.sessions...),
		Windows:   append([]Window{}, e.lastWindows...),
		Agents:    copyMap(e.lastAgents),
		Prompting: copyMap(e.lastPrompt),
		PanesUp:   e.panesUp,
	}
}

// refreshIfStale refreshes unless another poll did while this one waited
// its turn (Finding: "Overlapping sidecar refreshes can count one
// completed turn twice").
func (e *Engine) refreshIfStale() {
	e.refreshMu.Lock()
	defer e.refreshMu.Unlock()
	e.mu.Lock()
	stale := time.Since(e.lastRefresh) > 500*time.Millisecond
	e.mu.Unlock()
	if stale {
		e.refresh()
	}
}

func copyMap[K comparable, V any](m map[K]V) map[K]V {
	out := make(map[K]V, len(m))
	for k, v := range m {
		out[k] = v
	}
	return out
}

// Session is one session by id.
func (e *Engine) Session(id string) (Session, bool) {
	id = ParseUUID(id)
	e.mu.Lock()
	defer e.mu.Unlock()
	for _, s := range e.sessions {
		if s.ID == id {
			return s, true
		}
	}
	return Session{}, false
}

// ListWindows is the pane host's visible windows, mapped.
func (e *Engine) ListWindows() ([]Window, error) {
	var ws []panes.Window
	err := e.withPanes(func(c panes.Client) error {
		var err error
		ws, err = c.List(false)
		return err
	})
	if err != nil {
		return nil, err
	}
	m := vpath.Default()
	out := make([]Window, 0, len(ws))
	for _, w := range ws {
		o := w.Options
		out = append(out, Window{
			Index: w.Index, Name: w.Name, Display: o[OptDisplay], Cwd: m.MustVirtual(w.Cwd),
			PaneID: w.PaneID, PID: w.PID, StartedAt: w.StartedAt, Alive: w.Alive, ExitCode: w.ExitCode,
			Active: w.Active, Status: o[OptStatus], SessionID: ParseUUID(o[OptSession]),
			TranscriptPath: o[OptTranscript], AgentSessionID: o[OptAgentSession],
			Worktree: o[OptWorktree], ParentBranch: o[OptParentBranch], RootRepo: o[OptRootRepo],
		})
	}
	return out, nil
}

func (e *Engine) refresh() {
	listedAt := time.Now()
	windows, err := e.ListWindows()
	e.mu.Lock()
	e.lastRefresh = time.Now()
	if err != nil {
		e.panesUp = false
		e.lastWindows = nil
		e.lastAgents = map[int]AgentProc{}
		e.lastPrompt = map[int]bool{}
		e.mu.Unlock()
		return
	}
	e.mu.Unlock()
	agentsIn := e.runningAgents(windows)
	prompting := map[int]bool{}
	for _, w := range windows {
		if _, ok := agentsIn[w.Index]; ok && w.Status == "" && e.waitsOnUser(w.Index) {
			prompting[w.Index] = true
		}
	}
	e.mu.Lock()
	if agentsIn == nil {
		agentsIn = e.lastAgents
	}
	e.panesUp = true
	e.lastWindows = windows
	e.lastAgents = agentsIn
	e.lastPrompt = prompting
	e.listedAt = listedAt
	changed := e.reconcileLocked(windows, agentsIn)
	e.mu.Unlock()
	if changed {
		e.notify()
	}
}

// AgentStatus is the status a client is told for window w (the tab's
// agentStatus): needsInput on a picker, else the hook's last word — done
// for an agent that just started and has none yet. "" when no agent runs.
func AgentStatus(w Window, agentsIn map[int]AgentProc, prompting map[int]bool) string {
	if _, ok := agentsIn[w.Index]; !ok {
		return ""
	}
	switch {
	case prompting[w.Index]:
		return "needsInput"
	case w.Status == "working" || w.Status == "done" || w.Status == "needsInput":
		return w.Status
	}
	return "done"
}

// IsReply is Bromure AC's isReply(from:to:) on status strings ("" = no
// agent): a turn that ended, or a question that is new.
func IsReply(before, now string) bool {
	switch now {
	case "done":
		return before == "working"
	case "needsInput":
		return before != "needsInput"
	}
	return false
}

// CountsReply is whether a refresh counts a reply for a session — at most
// one. seen is false the first time the session is looked at (since
// launch, or a new session): a baseline, never a reply. A whole turn
// between two refreshes is counted by its hooks instead (Engine.noteHook).
func CountsReply(previous string, seen bool, now string) bool {
	return seen && IsReply(previous, now)
}

// ReadUpTo is how far a session is read after `POST …/read {seen}`: never
// back, never past what it has.
func ReadUpTo(read, seen, replies int) int {
	return max(read, min(seen, replies))
}

// reconcileLocked binds sessions to windows; true when anything changed.
func (e *Engine) reconcileLocked(windows []Window, agentsIn map[int]AgentProc) bool {
	before, _ := json.Marshal(e.sessions)
	now := Now()
	byID := map[string]Window{}
	for _, w := range windows {
		if w.SessionID != "" {
			if _, dup := byID[w.SessionID]; !dup {
				byID[w.SessionID] = w
			}
		}
	}
	baseline := map[string]string{}
	for i := range e.sessions {
		s := &e.sessions[i]
		if t, ok := e.touched[s.ID]; ok {
			// Not Before: Windows' clock moves in ~0.5 ms steps, so a tab opened
			// just after the listing began can carry the listing's own time.
			if !t.Before(e.listedAt) {
				// Its new tab isn't in this list, or its closed one still is.
				if previous, seen := e.replyBaseline[s.ID]; seen {
					baseline[s.ID] = previous
				}
				continue
			}
			delete(e.touched, s.ID)
		}
		status := ""
		if w, ok := byID[s.ID]; ok {
			_, hasAgent := agentsIn[w.Index]
			status = AgentStatus(w, agentsIn, e.lastPrompt)
			previous, seen := e.replyBaseline[s.ID]
			if n := e.hookReplies[w.Index]; n > 0 {
				// Counted when the hook came; the status it left is the
				// baseline, so the same move isn't counted again when a
				// refresh listed before the hook sees it next time.
				if seen {
					s.Replies += n
				}
				status = e.hookStatus[w.Index]
				s.ActiveAt = now
			} else if CountsReply(previous, seen, status) {
				s.Replies++
			}
			s.WindowIndex = ptr(w.Index)
			s.EndedAt = nil
			// Restamped every 30 s, not every pass: a list that changed on
			// every pass was saved, and rebuilt by each client, once a second.
			opened := s.CreatedAt.Time
			if s.ResumedAt != nil && s.ResumedAt.After(opened) {
				opened = s.ResumedAt.Time
			}
			if restamp(s.LastSeenAt, now.Time, time.Time{}) {
				s.LastSeenAt = now
			}
			s.AgentAlive = ptr(hasAgent)
			if hasAgent {
				if restamp(s.AgentSeenAt, now.Time, opened) {
					s.AgentSeenAt = now
				}
				s.LaunchingSince = nil
			}
			if w.AgentSessionID != "" {
				s.AgentTranscriptID = ptr(w.AgentSessionID)
			}
			if w.TranscriptPath != "" {
				s.TranscriptPath = ptr(w.TranscriptPath)
			}
			if s.LaunchDisplay == nil {
				s.LaunchDisplay = ptr(w.Title())
			} else if w.Display != "" && w.Display == s.Title && str(s.LaunchDisplay) != w.Display {
				s.LaunchDisplay = ptr(w.Display)
			}
			// Give up on "starting" after a minute: the tab is a shell.
			if s.LaunchingSince != nil && Since(s.LaunchingSince) > time.Minute {
				s.LaunchingSince = nil
			}
		} else if s.WindowIndex != nil || s.LaunchingSince != nil {
			s.WindowIndex = nil
			s.LaunchingSince = nil
			s.AgentAlive = ptr(false)
			if s.EndedAt == nil {
				s.EndedAt = now
			}
		}
		baseline[s.ID] = status
	}
	e.replyBaseline = baseline
	e.hookReplies, e.hookStatus = nil, nil
	// A deleted session goes once its tab is gone.
	kept := e.sessions[:0]
	for _, s := range e.sessions {
		if s.DeletedAt != nil && s.WindowIndex == nil {
			continue
		}
		kept = append(kept, s)
	}
	e.sessions = kept
	// Adopt agents running in windows nobody claims.
	for _, w := range windows {
		if w.SessionID != "" {
			continue
		}
		a, ok := agentsIn[w.Index]
		if !ok {
			continue
		}
		s := Session{ID: NewUUID(), ProfileID: e.HostID, Tool: a.Tool,
			Title: DefaultTitle(a.Tool, w.Cwd), Cwd: w.Cwd, CreatedAt: *now}
		s.WindowIndex = ptr(w.Index)
		s.AgentAlive = ptr(true)
		s.AgentSeenAt = now
		s.LastSeenAt = now
		s.LaunchDisplay = ptr(w.Title())
		if c, err := e.panesLocked(); err == nil {
			_ = c.SetOption(w.Index, OptSession, s.ID)
		}
		e.sessions = append(e.sessions, s)
		logx.Printf("sessions: adopted %s in window %d (%s)", a.Tool, w.Index, w.Cwd)
	}
	after, _ := json.Marshal(e.sessions)
	if string(before) != string(after) {
		e.saveLocked()
		return true
	}
	return false
}

const seenStride = 30 * time.Second

// restamp: a "seen" time is due again, or is from before since.
func restamp(stamp *Time, now, since time.Time) bool {
	return stamp == nil || stamp.Before(since) || now.Sub(stamp.Time) >= seenStride
}

// DefaultTitle is "Claude in <folder>".
func DefaultTitle(tool, cwd string) string {
	name := tool
	if name != "" {
		name = strings.ToUpper(name[:1]) + name[1:]
	}
	// The folder's real name: the home is "renaud", not the guest's "ubuntu".
	folder := path.Base(cwd)
	if real, err := vpath.Default().ToReal(cwd); err == nil {
		folder = filepath.Base(real)
	}
	if folder == "." || folder == "/" || folder == `\` || folder == "" {
		return name
	}
	return name + " in " + folder
}

// Title is a session's name from its opening message.
func Title(message, tool, cwd string) string {
	first := strings.TrimSpace(strings.SplitN(message, "\n", 2)[0])
	if first == "" {
		return DefaultTitle(tool, cwd)
	}
	if r := []rune(first); len(r) > 60 {
		return string(r[:57]) + "…"
	}
	return first
}

// --- persistence -----------------------------------------------------------

func (e *Engine) saveLocked() {
	if e.saveDisabled {
		return
	}
	data, err := json.MarshalIndent(e.sessions, "", "  ")
	if err != nil {
		logx.Printf("sessions: couldn't save the sessions: %v", err)
		return
	}
	if err := e.file.Write(data); err != nil {
		logx.Printf("sessions: couldn't save the sessions: %v", err)
	}
}

func (e *Engine) update(id string, change func(*Session)) {
	e.mu.Lock()
	changed := false
	for i := range e.sessions {
		if e.sessions[i].ID == id {
			// On a copy: snapshots share what a record points to.
			next := clone(e.sessions[i])
			change(&next)
			if !equal(next, e.sessions[i]) {
				e.sessions[i] = next
				e.saveLocked()
				changed = true
			}
			break
		}
	}
	e.mu.Unlock()
	if changed {
		e.notify()
	}
}

// change is update for a session's tab: a refresh that listed the windows
// before it leaves the session alone, and the next one is due now.
func (e *Engine) change(id string, f func(*Session)) {
	e.update(id, func(s *Session) {
		if e.touched == nil {
			e.touched = map[string]time.Time{}
		}
		e.touched[id] = time.Now()
		e.lastRefresh = time.Time{}
		f(s)
	})
}

// MarkRead is a client having read session id up to seen replies
// (`POST /agent-sessions/:id/read`).
func (e *Engine) MarkRead(id string, seen int) (map[string]any, error) {
	id = ParseUUID(id)
	e.mu.Lock()
	found, changed := false, false
	for i := range e.sessions {
		if e.sessions[i].ID == id {
			found = true
			s := &e.sessions[i]
			if upTo := ReadUpTo(s.ReadReplies, seen, s.Replies); upTo != s.ReadReplies {
				s.ReadReplies = upTo
				e.saveLocked()
				changed = true
			}
			break
		}
	}
	e.mu.Unlock()
	if !found {
		return nil, notFound("unknown session")
	}
	if changed {
		e.notify()
	}
	return map[string]any{"ok": true}, nil
}

// put stores s. Over a stored record, that record's reply counts stay: s
// was copied before the lock was taken, and a refresh may have counted a
// reply (or a client read one) since.
func (e *Engine) put(s Session) {
	e.mu.Lock()
	found := false
	for i := range e.sessions {
		if e.sessions[i].ID == s.ID {
			s.Replies, s.ReadReplies = e.sessions[i].Replies, e.sessions[i].ReadReplies
			e.sessions[i] = s
			found = true
		}
	}
	if !found {
		e.sessions = append(e.sessions, s)
	}
	if e.touched == nil {
		e.touched = map[string]time.Time{}
	}
	e.touched[s.ID] = time.Now()
	e.saveLocked()
	e.lastRefresh = time.Time{}
	e.mu.Unlock()
	e.notify()
}
