package sessions

import (
	"encoding/json"
	"os"
	"path"
	"runtime"
	"strings"

	"github.com/rderaison/bromure/sidecar/internal/agents"
	"github.com/rderaison/bromure/sidecar/internal/hostexec"
	"github.com/rderaison/bromure/sidecar/internal/logx"
	"github.com/rderaison/bromure/sidecar/internal/panes"
	"github.com/rderaison/bromure/sidecar/internal/paths"
	"github.com/rderaison/bromure/sidecar/internal/vpath"
)

// --- launching -------------------------------------------------------------

// Approvals is how each agent asks before acting (AgentApprovals).
func Approvals(tool string) string {
	return approvalsLevel(tool)
}

// LaunchSpec is how a window starts its agent.
type LaunchSpec struct {
	Argv    []string
	Cmdline string
}

// Launch is the agent's command (Sessions.launchCommand). resume nil: a
// fresh start; "" continue the folder's last; else that conversation.
func Launch(tool string, message *string, resume *string, cloneURL string, extraArgs []string) (LaunchSpec, error) {
	prog := agents.Command(tool)
	if prog == nil {
		name := tool
		if s, ok := agents.Get(tool); ok {
			name = s.Name
		}
		return LaunchSpec{}, bad("%s isn't installed on this machine. Install it from Agents in the Bromure Sidecar menu.", name)
	}
	argv := append([]string{}, prog...)
	if tool == "muse" || tool == "hermes" {
		// Through `__run`, which adds our hooks and MCP servers.
		argv = []string{hostexec.StableExecutable(), "__run", tool}
	}
	switch tool {
	case "claude":
		argv = append(argv, "--settings", paths.ClaudeSettings(),
			// `=` form: the flag takes several values and would swallow the
			// prompt that follows as another config file.
			"--mcp-config="+paths.ClaudeMCPConfig())
		if resume != nil {
			if *resume == "" {
				argv = append(argv, "--continue")
			} else {
				argv = append(argv, "--resume", *resume)
			}
		}
	case "codex":
		argv = append(argv, CodexMCPFlags()...)
		if resume != nil {
			if *resume == "" {
				argv = append(argv, "resume", "--last")
			} else {
				argv = append(argv, "resume", *resume)
			}
		}
	case "muse":
		if resume != nil {
			if *resume == "" {
				argv = append(argv, "resume", "--last")
			} else {
				argv = append(argv, "resume", *resume)
			}
		}
	case "hermes":
		argv = append(argv, "chat")
		if resume != nil {
			// Not `--continue`: that reopens the chat this terminal had last,
			// and terminals' names are used again.
			if *resume == "" {
				argv = append(argv, "--in", ".", "--resume", "latest")
			} else {
				argv = append(argv, "--resume", *resume)
			}
		}
	}
	argv = append(argv, ApprovalFlags(tool)...)
	argv = append(argv, extraArgs...)
	if message != nil {
		msg, err := launchMessage(vpath.Default().MapTextToReal(*message), runtime.GOOS == "windows",
			strings.EqualFold(baseName(prog[0]), "cmd"), saveMessage)
		if err != nil {
			return LaunchSpec{}, err
		}
		if tool == "hermes" {
			msg = "--query=" + msg
		}
		argv = append(argv, msg)
	}
	if cloneURL == "" {
		if runtime.GOOS != "windows" {
			// Under the user's login shell (their PATH, nvm…), leaving a
			// shell in the tab when the agent exits.
			return LaunchSpec{Argv: wrapUnix(argv)}, nil
		}
		return LaunchSpec{Argv: argv}, nil
	}
	// A clone first: through bash, then the agent in the clone.
	sh := hostexec.FindShell()
	if sh == nil {
		return LaunchSpec{}, bad("%s", hostexec.MissingShell)
	}
	folder := strings.TrimSuffix(path.Base(strings.ReplaceAll(cloneURL, `\`, "/")), ".git")
	quoted := make([]string, len(argv))
	for i, a := range argv {
		quoted[i] = shQuote(a)
	}
	inner := "git clone -- " + shQuote(cloneURL) + " && cd " + shQuote(folder) + " && exec " + strings.Join(quoted, " ")
	return LaunchSpec{Argv: []string{sh.Bash, "--noprofile", "--norc", "-c", inner}}, nil
}

func wrapUnix(argv []string) []string {
	sh := os.Getenv("SHELL")
	if sh == "" {
		sh = "/bin/bash"
	}
	q := make([]string, len(argv))
	for i, a := range argv {
		q[i] = shQuote(a)
	}
	return []string{sh, "-l", "-i", "-c", strings.Join(q, " ") + "; exec " + shQuote(sh) + " -l"}
}

func shQuote(s string) string { return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'" }

// CodexMCPFlags is Codex's delegation, display and browser MCPs as per-launch `-c` overrides
// (~/.codex/config.toml is never touched). Codex hands MCP servers a
// filtered environment: the window variables must be allow-listed.
func CodexMCPFlags() []string {
	js := func(v any) string {
		var b strings.Builder
		enc := json.NewEncoder(&b)
		enc.SetEscapeHTML(false)
		_ = enc.Encode(v)
		return strings.TrimSpace(b.String())
	}
	prefix, display, browser := "mcp_servers.delegation.", "mcp_servers.display.", "mcp_servers.browser."
	kv := []string{
		prefix + "command=" + js(hostexec.StableExecutable()),
		prefix + "args=" + js([]string{"__mcp-delegation"}),
		prefix + "env_vars=" + js([]string{"TMUX", "TMUX_PANE", "BROMURE_WINDOW", "BROMURE_CONTROL"}),
		// Agent-to-agent traffic never waits on an approval prompt.
		prefix + "default_tools_approval_mode=" + js("approve"),
		display + "command=" + js(hostexec.StableExecutable()),
		display + "args=" + js([]string{"__mcp-display"}),
		display + "default_tools_approval_mode=" + js("approve"),
		browser + "command=" + js(hostexec.StableExecutable()),
		browser + "args=" + js([]string{"__mcp-browser"}),
	}
	for _, o := range CodexOverrides() {
		kv = append(kv, o[0]+"="+js(o[1]))
	}
	out := []string{}
	for _, s := range kv {
		out = append(out, "-c", s)
	}
	return out
}

// newWindow opens a window for a session's agent.
func (e *Engine) newWindow(cwdV, name string, ls LaunchSpec, options map[string]string) (int, error) {
	cwd, err := vpath.Default().ToReal(cwdV)
	if err != nil {
		return 0, err
	}
	var w panes.Window
	err = e.withPanes(func(c panes.Client) error {
		var err error
		w, err = c.NewWindow(panes.NewWindowRequest{Name: name, Argv: ls.Argv, Cmdline: ls.Cmdline,
			Cwd: cwd, Env: hostexec.AgentEnv(), Options: options})
		return err
	})
	if err != nil {
		logx.Printf("panes: new-window failed: %v", err)
		return 0, err
	}
	return w.Index, nil
}

func (e *Engine) setOption(idx int, k, v string) {
	_ = e.withPanes(func(c panes.Client) error { return c.SetOption(idx, k, v) })
}

func (e *Engine) killWindow(idx int) {
	_ = e.withPanes(func(c panes.Client) error { return c.KillWindow(idx) })
}

// SelectWindow / KillWindow / NewShell are the `/sessions/:id/tab` actions.
func (e *Engine) SelectWindow(idx int) {
	_ = e.withPanes(func(c panes.Client) error { return c.SelectWindow(idx) })
}
func (e *Engine) KillWindow(idx int) { e.killWindow(idx) }

// NewShell opens a plain shell tab (Git Bash on Windows).
func (e *Engine) NewShell() error {
	var argv []string
	if sh := hostexec.FindShell(); sh != nil {
		argv = []string{sh.Bash, "--login", "-i"}
		if runtime.GOOS != "windows" {
			if s := os.Getenv("SHELL"); s != "" {
				argv = []string{s, "-l"}
			}
		}
	} else if runtime.GOOS == "windows" {
		argv = []string{"powershell.exe", "-NoLogo"}
	} else {
		return failed("no shell")
	}
	return e.withPanes(func(c panes.Client) error {
		// The user's own shell: their environment (with bin/ for tmux and
		// ps), normal MSYS path conversion.
		env := hostexec.EnvSet(hostexec.AgentEnv(), "PATH", hostexec.EnvGet(hostexec.CommandEnv(), "PATH"))
		_, err := c.NewWindow(panes.NewWindowRequest{Name: "shell", Argv: argv, Cwd: paths.Home(), Env: env})
		return err
	})
}
