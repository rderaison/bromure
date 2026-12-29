//go:build !windows

package sessions

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/rderaison/bromure/sidecar/internal/hooks"
	"github.com/rderaison/bromure/sidecar/internal/panes"
	"github.com/rderaison/bromure/sidecar/internal/vpath"
)

// launchPanes records the windows opened.
type launchPanes struct {
	panes.Client
	reqs []panes.NewWindowRequest
}

func (p *launchPanes) NewWindow(r panes.NewWindowRequest) (panes.Window, error) {
	p.reqs = append(p.reqs, r)
	return panes.Window{Index: len(p.reqs)}, nil
}

// runHome is a home with a claude in it, and an engine that opens no real window.
func runHome(t *testing.T) (string, *Engine, *launchPanes) {
	t.Helper()
	home, _ := filepath.EvalSymlinks(t.TempDir())
	t.Setenv("HOME", home)
	t.Setenv("GIT_CONFIG_GLOBAL", "/dev/null")
	old := vpath.Default()
	vpath.SetDefaultForTest(&vpath.Mapper{Home: home})
	t.Cleanup(func() { vpath.SetDefaultForTest(old) })
	bin := filepath.Join(home, ".local", "bin")
	os.MkdirAll(bin, 0o755)
	os.WriteFile(filepath.Join(bin, "claude"), []byte("#!/bin/sh\n"), 0o755)
	p := &launchPanes{}
	return home, &Engine{saveDisabled: true, connect: func() (panes.Client, error) { return p, nil }}, p
}

func git(t *testing.T, dir string, args ...string) {
	t.Helper()
	c := exec.Command("git", append([]string{"-C", dir, "-c", "user.name=t", "-c", "user.email=t@localhost"}, args...)...)
	if out, err := c.CombinedOutput(); err != nil {
		t.Fatalf("git %v: %v\n%s", args, err, out)
	}
}

func TestAutomationRunTakesABranchOfARepository(t *testing.T) {
	home, e, p := runHome(t)
	repo := filepath.Join(home, "src", "app")
	os.MkdirAll(repo, 0o755)
	git(t, repo, "init", "-q", "-b", "main")
	git(t, repo, "commit", "-q", "--allow-empty", "-m", "first")
	req := RunRequest{Tool: "claude", Cwd: "~/src/app", Slug: "nightly-2026-12-29", Name: "Nightly", Message: "go"}
	id, _, branch, err := e.StartRun(req)
	if err != nil || branch != "wt/nightly-2026-12-29" {
		t.Fatalf("branch %q, %v", branch, err)
	}
	s, _ := e.Session(id)
	if s.Title != "Nightly" || str(s.WorktreeBranch) != branch || str(s.BranchParent) != "main" || s.WorktreeOf != nil ||
		str(s.BranchRoot) != "/home/ubuntu/src/app" || s.Cwd != "/home/ubuntu/.bromure/worktrees/app/nightly-2026-12-29" {
		t.Errorf("%+v", s)
	}
	if len(p.reqs) != 1 || p.reqs[0].Options[OptWorktree] != branch || p.reqs[0].Cwd != filepath.Join(home, ".bromure/worktrees/app/nightly-2026-12-29") {
		t.Errorf("%+v", p.reqs)
	}
	// The name taken: made unique, and the reply says which.
	if _, _, b, err := e.StartRun(req); err != nil || b != "wt/nightly-2026-12-29-2" {
		t.Errorf("second run: %q, %v", b, err)
	}
}

func TestAutomationRunInAPlainFolder(t *testing.T) {
	home, e, p := runHome(t)
	os.MkdirAll(filepath.Join(home, "notes"), 0o755)
	id, _, branch, err := e.StartRun(RunRequest{Tool: "claude", Cwd: "~/notes", Slug: "s", Name: "S", Message: "go"})
	if err != nil || branch != "" {
		t.Fatalf("branch %q, %v", branch, err)
	}
	if s, _ := e.Session(id); s.Cwd != "/home/ubuntu/notes" || s.WorktreeBranch != nil || len(p.reqs) != 1 {
		t.Errorf("%+v", s)
	}
	_, _, _, err = e.StartRun(RunRequest{Tool: "claude", Cwd: "~/gone", Slug: "s", Name: "S"})
	if se, ok := err.(*Error); !ok || se.Status != 400 {
		t.Errorf("a missing folder: %v", err)
	}
}

func TestCloneURLIsNeverAnOption(t *testing.T) {
	runHome(t)
	ls, err := Launch("claude", nil, nil, "--upload-pack=evil", nil)
	if err != nil {
		t.Fatal(err)
	}
	if got := strings.Join(ls.Argv, " "); !strings.Contains(got, "git clone -- '--upload-pack=evil'") {
		t.Error(got)
	}
}

// A session's card counts from its last turn: stamped when a turn ends or
// the agent asks, once per change; an agent's start isn't a turn.
func TestHookStampsTheLastTurn(t *testing.T) {
	p := &statusPanes{opts: map[int]map[string]string{1: {}}}
	e := &Engine{saveDisabled: true, connect: func() (panes.Client, error) { return p, nil }}
	e.Hook(hooks.Report{Window: 1, State: hooks.StateStart})
	if o := p.opts[1]; o[OptStatus] != "done" || o[OptActiveAt] != "" || e.hookReplies[1] != 0 {
		t.Fatalf("after a start: %v, %d replies", o, e.hookReplies[1])
	}
	e.Hook(hooks.Report{Window: 1, State: "working"})
	if p.opts[1][OptActiveAt] != "" {
		t.Fatal("working stamped")
	}
	e.Hook(hooks.Report{Window: 1, State: "done"})
	if activeStamp(p.opts[1][OptActiveAt]) == nil || e.hookReplies[1] != 1 {
		t.Fatalf("after a turn: %v, %d replies", p.opts[1], e.hookReplies[1])
	}
	p.opts[1][OptActiveAt] = "1000"
	e.Hook(hooks.Report{Window: 1, State: "done"}) // an idle prompt
	if got := p.opts[1][OptActiveAt]; got != "1000" {
		t.Errorf("a repeat moved the stamp to %s", got)
	}
}

func TestReconcileTakesTheStampAndIsQuiet(t *testing.T) {
	id := NewUUID()
	e := &Engine{saveDisabled: true, sessions: []Session{{ID: id, Tool: "claude", Title: "t"}}}
	agentsIn := map[int]AgentProc{1: {Tool: "claude"}}
	w := Window{Index: 1, SessionID: id, Status: "done", ActiveAt: activeStamp("1000")}
	if !e.reconcileLocked([]Window{w}, agentsIn) || e.sessions[0].ActiveAt.Unix() != 1000 {
		t.Fatalf("%+v", e.sessions[0])
	}
	// A pass a few seconds later that changes nothing writes nothing.
	ago := func(d time.Duration) *Time { return &Time{Now().Add(-d)} }
	e.sessions[0].LastSeenAt, e.sessions[0].AgentSeenAt = ago(5*time.Second), ago(5*time.Second)
	if e.reconcileLocked([]Window{w}, agentsIn) {
		t.Error("a pass that saw nothing new changed the list")
	}
	// A new tab without a stamp (a resume) keeps the time.
	w.ActiveAt = nil
	e.reconcileLocked([]Window{w}, agentsIn)
	if e.sessions[0].ActiveAt == nil {
		t.Error("the stamp was dropped")
	}
	// Due after 30 s; the agent's at once after a resume.
	e.sessions[0].LastSeenAt = ago(31 * time.Second)
	if !e.reconcileLocked([]Window{w}, agentsIn) {
		t.Error("the seen stamp never moves")
	}
	e.sessions[0].AgentSeenAt, e.sessions[0].ResumedAt = ago(5*time.Second), ago(2*time.Second)
	if !e.reconcileLocked([]Window{w}, agentsIn) || e.sessions[0].AgentSeenAt.Before(e.sessions[0].ResumedAt.Time) {
		t.Error("not seen since the resume")
	}
}
