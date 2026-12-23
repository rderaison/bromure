package sessions

import (
	"regexp"
	"slices"
	"sort"
	"strings"

	"github.com/rderaison/bromure/sidecar/internal/agents"
	"github.com/rderaison/bromure/sidecar/internal/panes"
)

// runningAgents: which agent runs in each window — the window's process
// tree searched for a known agent program. nil when the pane host didn't say.
func (e *Engine) runningAgents(windows []Window) map[int]AgentProc {
	out := map[int]AgentProc{}
	var procs []panes.Proc
	if err := e.withPanes(func(c panes.Client) error {
		var err error
		procs, err = c.ProcTable()
		return err
	}); err != nil {
		return nil // no look: what ran a moment ago still does
	}
	byWindow := map[int][]panes.Proc{}
	for _, p := range procs {
		byWindow[p.Window] = append(byWindow[p.Window], p)
	}
	for _, w := range windows {
		ps := byWindow[w.Index]
		// Oldest first: the agent, not a tool it spawned.
		sort.Slice(ps, func(i, j int) bool {
			if ps[i].StartedAt.Equal(ps[j].StartedAt) {
				return ps[i].PID < ps[j].PID
			}
			return ps[i].StartedAt.Before(ps[j].StartedAt)
		})
		for _, p := range ps {
			if tool := AgentTool(p.Args); tool != "" {
				out[w.Index] = AgentProc{Tool: tool, PID: p.PID, StartedAt: p.StartedAt}
				break
			}
		}
	}
	return out
}

var exeSuffix = regexp.MustCompile(`(?i)\.(exe|cmd|bat|ps1|js|mjs|cjs)$`)

// baseName is a program's name without folder or extension, either
// separator.
func baseName(p string) string {
	p = strings.Trim(p, `"`)
	if i := strings.LastIndexAny(p, `/\`); i >= 0 {
		p = p[i+1:]
	}
	return exeSuffix.ReplaceAllString(p, "")
}

// AgentTool is the agent a command line runs, if any: its program (first
// word, or the script an interpreter runs) named after a known agent, or
// Claude's versioned native binary / npm package, or a packaged binary
// named for its agent (codex-x86_64-pc-windows-msvc.exe).
func AgentTool(args string) string {
	words := splitArgs(args)
	if len(words) == 0 {
		return ""
	}
	first := strings.ReplaceAll(words[0], `\`, "/")
	if strings.Contains(first, "/claude/versions/") {
		return "claude"
	}
	cands := []string{words[0]}
	b := strings.ToLower(baseName(words[0]))
	// Muse's versioned binary, which its launcher runs.
	if strings.HasPrefix(b, "muse-bin-") {
		return "muse"
	}
	if strings.HasPrefix(b, "python") || b == "hermes" {
		if runsHermes(b, args, words) {
			return "hermes"
		}
		return ""
	}
	if b == "node" || b == "bun" {
		for _, w := range words[1:] {
			if strings.HasPrefix(w, "-") {
				continue
			}
			cands = append(cands, w)
			break
		}
	}
	for _, c := range cands {
		b := strings.ToLower(baseName(c))
		for _, t := range agents.Tools {
			if b == t || strings.HasPrefix(b, t+"-x86_64-") || strings.HasPrefix(b, t+"-aarch64-") {
				return t
			}
		}
		cs := strings.ReplaceAll(c, `\`, "/")
		if strings.Contains(cs, "/claude-code/") {
			return "claude"
		}
		if strings.Contains(cs, "/@openai/codex/") {
			return "codex"
		}
	}
	return ""
}

// runsHermes: Hermes is Python. Its launcher runs inline code (`python -I -c
// "…hermes_cli.main…" chat`) or a script named hermes (on Windows, its
// hermes.exe). Its background gateway (`-m hermes_cli.main … gateway run`),
// which every chat shares, is not an agent in a window.
func runsHermes(program, args string, words []string) bool {
	rest := words[1:]
	if program != "hermes" {
		script := ""
		for _, w := range rest {
			if !strings.HasPrefix(w, "-") {
				script = strings.ToLower(baseName(w))
				break
			}
		}
		if script != "hermes" {
			i := strings.LastIndex(args, "hermes_cli.main")
			if i < 0 || !slices.Contains(words[:min(4, len(words))], "-c") {
				return false
			}
			rest = strings.Fields(args[i:])
		}
	}
	return !slices.Contains(rest, "gateway")
}

// splitArgs splits a command line on spaces, honouring double quotes
// (Windows command lines quote paths with spaces).
func splitArgs(s string) []string {
	var out []string
	var b strings.Builder
	inQ := false
	for _, r := range s {
		switch {
		case r == '"':
			inQ = !inQ
		case r == ' ' && !inQ:
			if b.Len() > 0 {
				out = append(out, b.String())
				b.Reset()
			}
		default:
			b.WriteRune(r)
		}
	}
	if b.Len() > 0 {
		out = append(out, b.String())
	}
	return out
}

// waitsOnUser: a picker on screen ("Enter to confirm", Claude's trust dialog).
func (e *Engine) waitsOnUser(idx int) bool {
	var screen string
	_ = e.withPanes(func(c panes.Client) error {
		var err error
		screen, err = c.Capture(idx, panes.CaptureOptions{Join: true})
		return err
	})
	return strings.Contains(screen, "Enter to confirm") || strings.Contains(screen, "trust this folder") ||
		strings.Contains(screen, "trust this workspace")
}
