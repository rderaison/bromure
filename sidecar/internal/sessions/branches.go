package sessions

import (
	"os"
	"strings"
	"time"

	"github.com/rderaison/bromure/sidecar/internal/logx"
	"github.com/rderaison/bromure/sidecar/internal/vpath"
	"github.com/rderaison/bromure/sidecar/internal/worktrees"
)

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

func unsafeBranchWhy(name string) string {
	return "“" + name + "” isn't a plain branch name — git would read it as an option. Rename the branch, then retry."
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
