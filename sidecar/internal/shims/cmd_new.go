package shims

import (
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"

	"github.com/rderaison/bromure/sidecar/internal/panes"
	"github.com/rderaison/bromure/sidecar/internal/vpath"
)

// --- new windows ----------------------------------------------------------------

// shellPath is Git Bash on Windows (the daemon sets BROMURE_GIT_BASH), the
// user's shell elsewhere.
func (r *tmuxRun) shellPath() string {
	if p := r.getenv("BROMURE_GIT_BASH"); p != "" {
		return p
	}
	if runtime.GOOS == "windows" {
		for _, p := range []string{`C:\Program Files\Git\bin\bash.exe`, `C:\Program Files\Git\usr\bin\bash.exe`} {
			if _, err := os.Stat(p); err == nil {
				return p
			}
		}
		return "bash.exe"
	}
	if s := r.getenv("SHELL"); s != "" {
		return s
	}
	return "/bin/bash"
}

func (r *tmuxRun) newWindowRequest(a *cmdArgs, name string) panes.NewWindowRequest {
	sh := r.shellPath()
	req := panes.NewWindowRequest{Name: name}
	switch len(a.args) {
	case 0:
		req.Argv = []string{sh, "-l"}
		if runtime.GOOS == "windows" {
			req.Argv = []string{sh, "--login", "-i"}
		}
		if req.Name == "" {
			req.Name = strings.TrimSuffix(filepath.Base(sh), filepath.Ext(sh))
		}
	case 1:
		req.Argv = []string{sh, "-c", a.args[0]}
		if req.Name == "" {
			req.Name = firstWord(a.args[0])
		}
	default:
		req.Argv = append([]string(nil), a.args...)
		if req.Name == "" {
			req.Name = firstWord(a.args[0])
		}
	}
	cwd := homeDir()
	if c, ok := a.get('c'); ok && c != "" {
		if real, err := vpath.Default().ToReal(c); err == nil {
			cwd = real
		} else {
			cwd = c
		}
	}
	req.Cwd = cwd
	env := []string{}
	for _, kv := range os.Environ() {
		k, _, _ := strings.Cut(kv, "=")
		switch strings.ToUpper(k) {
		case "BROMURE_WINDOW", "TMUX_PANE", "TMUX":
			continue
		}
		env = append(env, kv)
	}
	req.Env = append(env, a.flags['e']...)
	return req
}

func firstWord(s string) string {
	f := strings.Fields(s)
	if len(f) == 0 {
		return "bash"
	}
	b := filepath.Base(strings.ReplaceAll(f[0], `\`, "/"))
	return strings.TrimSuffix(b, filepath.Ext(b))
}

func cmdNewWindow(r *tmuxRun, a *cmdArgs) error {
	if r.c == nil {
		return r.noServer()
	}
	if t, ok := a.get('t'); ok {
		sess, _, _ := strings.Cut(t, ":")
		if sess != "" && !strings.HasPrefix(sess, "@") && !strings.HasPrefix(sess, "%") && !isSessionName(strings.TrimPrefix(sess, "="), false) && strings.Contains(t, ":") {
			return errf("can't find session: %s", sess)
		}
	}
	name, _ := a.get('n')
	w, err := r.c.NewWindow(r.newWindowRequest(a, name))
	if err != nil {
		return errf("create window failed: %s", err.Error())
	}
	if !a.has('d') {
		_ = r.c.SelectWindow(w.Index)
	}
	r.invalidate()
	if a.has('P') {
		f, ok := a.get('F')
		if !ok {
			f = "#{session_name}:#{window_index}.#{pane_index}"
		}
		r.println(r.expand(f, &fmtCtx{r: r, win: r.view(&w)}))
	}
	return nil
}

// new-session: the one session exists whenever the pane host runs, so
// `new-session -s bromure` makes sure it has a window; another name (a
// scratch terminal) is a window carrying @bromure_scratch=<name>, reused
// by -A. Without -d the caller's terminal attaches once the command list
// has run.
func cmdNewSession(r *tmuxRun, a *cmdArgs) error {
	ws, err := r.all()
	if err != nil {
		return err
	}
	name, _ := a.get('s')
	var target *panes.Window
	if name == "" || name == panes.SessionName {
		if len(ws) > 0 {
			if !a.has('A') && name != "" {
				return errf("duplicate session: %s", name)
			}
			target = r.sessionCurrent()
		}
	} else {
		for k := range ws {
			if ws[k].Options["@bromure_scratch"] == name {
				if !a.has('A') {
					return errf("duplicate session: %s", name)
				}
				target = &ws[k]
			}
		}
	}
	if target == nil {
		wname, _ := a.get('n')
		req := r.newWindowRequest(a, wname)
		if name != "" && name != panes.SessionName {
			req.Options = map[string]string{"@bromure_scratch": name}
		}
		if x, ok := a.get('x'); ok {
			req.Cols, _ = strconv.Atoi(x)
		}
		if y, ok := a.get('y'); ok {
			req.Rows, _ = strconv.Atoi(y)
		}
		w, err := r.c.NewWindow(req)
		if err != nil {
			return errf("create session failed: %s", err.Error())
		}
		r.invalidate()
		target = &w
	}
	if a.has('P') {
		f, ok := a.get('F')
		if !ok {
			f = "#{session_name}:"
		}
		r.println(r.expand(f, &fmtCtx{r: r, win: r.view(target)}))
	}
	if !a.has('d') {
		idx := target.Index
		r.attachTo = &idx
	}
	return nil
}
