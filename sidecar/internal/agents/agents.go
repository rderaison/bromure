// Package agents is the coding agents the Sidecar can run: what each is,
// where it is installed (AgentDetection.swift, with exec.LookPath-style
// lookup and `--version` instead of a POSIX script), how its maker's own
// installer runs (AgentInstaller.swift), and its headless device-code
// sign-in (AgentLogin.swift). Bromure never ships or hosts an agent.
package agents

import (
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"
	"sync"
	"time"

	"github.com/rderaison/bromure/sidecar/internal/hostexec"
	"github.com/rderaison/bromure/sidecar/internal/logx"
	"github.com/rderaison/bromure/sidecar/internal/paths"
)

// Spec is one agent.
type Spec struct {
	ID    string `json:"id"` // the command: claude, codex, grok, kimi, omp, hermes, muse
	Name  string `json:"name"`
	Maker string `json:"maker"`
	Blurb string `json:"blurb"`
	// Install is the maker's documented installer for this OS ("" when
	// there is none here yet).
	Install string `json:"install,omitempty"`
	// FullyIntegrated: live status, chat and delegation (hooks + MCP).
	FullyIntegrated bool `json:"fullyIntegrated"`
	// Unavailable explains why it can't run on this OS (greyed out).
	Unavailable string `json:"unavailable,omitempty"`
}

// NotOnWindows is the tray's label for an agent not verified on Windows.
const NotOnWindows = "Not available on Windows yet"

// windowsInstallers are the makers' own PowerShell installers (checked
// 2026-10-24), each per-user, no admin, adding its folder to the user PATH:
//
//	claude  %USERPROFILE%\.local\bin\claude.exe
//	codex   %LOCALAPPDATA%\Programs\OpenAI\Codex\bin (CODEX_NON_INTERACTIVE)
//	grok    %USERPROFILE%\.grok\bin\grok.exe
//	kimi    %USERPROFILE%\.kimi-code\bin\kimi.exe (kimi.ai: the global region)
//	omp     %LOCALAPPDATA%\omp\omp.exe (through bun when bun is installed)
//	hermes  %LOCALAPPDATA%\hermes\bin\hermes.exe, its Python and Node beside it (2026-12-23)
//	muse    %LOCALAPPDATA%\Programs\muse\muse.cmd, which runs muse-bin-<version>.exe (2026-12-23)
var windowsInstallers = map[string]string{
	"claude": "https://claude.ai/install.ps1",
	"codex":  "https://chatgpt.com/codex/install.ps1",
	"grok":   "https://x.ai/cli/install.ps1",
	"kimi":   "https://code.kimi.ai/kimi-code/install.ps1",
	"omp":    "https://omp.sh/install.ps1",
	"hermes": "https://hermes-agent.nousresearch.com/install.ps1",
	"muse":   "https://dev.meta.ai/install.ps1",
}

// windowsInstallerFlags: Hermes without its browser, desktop control and
// login-time gateway, none of which its chats need.
var windowsInstallerFlags = map[string]string{
	"hermes": " -NonInteractive -SkipBrowser -SkipComputerUse -NoGatewayService",
}

// InstallScript is the PowerShell an agent's Windows install runs.
func InstallScript(id string) string {
	u, ok := windowsInstallers[id]
	if !ok {
		return ""
	}
	if flags := windowsInstallerFlags[id]; flags != "" {
		return "& ([scriptblock]::Create((irm " + u + ")))" + flags
	}
	return "irm " + u + " | iex"
}

// All is every agent, in menu order. Install commands are each maker's
// own (the same ones the macOS Sidecar runs; their PowerShell twins on
// Windows).
func All() []Spec {
	win := runtime.GOOS == "windows"
	specs := []Spec{
		{ID: "claude", Name: "Claude Code", Maker: "Anthropic",
			Blurb:           "Anthropic's coding agent. Fully integrated: live status, chat, rooms and delegation.",
			Install:         "curl -fsSL https://claude.ai/install.sh | bash",
			FullyIntegrated: true},
		{ID: "codex", Name: "Codex", Maker: "OpenAI",
			Blurb:   "OpenAI's coding agent for the terminal.",
			Install: "curl -fsSL https://chatgpt.com/codex/install.sh | sh"},
		{ID: "grok", Name: "Grok Build", Maker: "xAI",
			Blurb:   "xAI's coding agent harness, a full-screen terminal UI.",
			Install: "curl -fsSL https://x.ai/cli/install.sh | bash"},
		{ID: "kimi", Name: "Kimi Code", Maker: "Moonshot AI",
			Blurb:   "Moonshot's coding agent, a single binary (international edition).",
			Install: "curl -fsSL https://code.kimi.ai/kimi-code/install.sh | bash"},
		{ID: "omp", Name: "Oh My Pi", Maker: "Open source",
			Blurb:   "A terminal coding agent with an IDE's tools wired in.",
			Install: "curl -fsSL https://omp.sh/install | sh"},
		{ID: "hermes", Name: "Hermes Agent", Maker: "Nous Research",
			Blurb:           "Nous Research's open-source agent, with memory and skills. Its first start asks for a model.",
			Install:         "curl -fsSL https://hermes-agent.nousresearch.com/install.sh | bash -s -- --non-interactive --skip-browser --skip-computer-use --no-gateway-service",
			FullyIntegrated: true},
		{ID: "muse", Name: "Muse Code", Maker: "Meta",
			Blurb:           "Meta's coding agent for the terminal.",
			Install:         "curl -fsSL https://dev.meta.ai/install.sh | MUSE_LOGIN=0 bash",
			FullyIntegrated: true},
	}
	if win {
		for i := range specs {
			specs[i].Install = InstallScript(specs[i].ID)
			if specs[i].Install == "" {
				specs[i].Unavailable = NotOnWindows
			}
		}
	}
	return specs
}

// Get is one agent's spec.
func Get(id string) (Spec, bool) {
	for _, s := range All() {
		if s.ID == id {
			return s, true
		}
	}
	return Spec{}, false
}

// Tools are the agent commands, in order.
var Tools = []string{"claude", "codex", "grok", "kimi", "omp", "hermes", "muse"}

// ExtraDirs is where installers put their binaries beyond the PATH (a
// fresh install isn't on the daemon's PATH until the next login).
func ExtraDirs() []string {
	home := paths.Home()
	if runtime.GOOS == "windows" {
		local := os.Getenv("LOCALAPPDATA")
		return []string{
			filepath.Join(home, ".local", "bin"),
			filepath.Join(local, "Programs", "OpenAI", "Codex", "bin"),
			filepath.Join(home, ".grok", "bin"),
			filepath.Join(home, ".kimi-code", "bin"),
			filepath.Join(local, "omp"),
			filepath.Join(local, "hermes", "bin"),
			filepath.Join(local, "Programs", "muse"),
			filepath.Join(home, ".bun", "bin"),
			filepath.Join(os.Getenv("APPDATA"), "npm"),
			filepath.Join(home, ".codex", "bin"),
		}
	}
	return []string{filepath.Join(home, ".local", "bin"), filepath.Join(home, ".grok", "bin"),
		filepath.Join(home, ".bun", "bin"), filepath.Join(home, ".omp", "bin"),
		filepath.Join(home, ".kimi-code", "bin"), filepath.Join(home, ".kimi", "bin"),
		filepath.Join(home, ".codex", "bin"), "/opt/homebrew/bin", "/usr/local/bin"}
}

// searchPath is the agent environment's PATH plus the installers' folders.
func searchPath() string {
	parts := []string{hostexec.EnvGet(hostexec.AgentEnv(), "PATH")}
	parts = append(parts, ExtraDirs()...)
	return strings.Join(parts, string(os.PathListSeparator))
}

// Find is the agent's executable, "" when it isn't installed.
func Find(tool string) string {
	p, err := hostexec.LookPath(tool, []string{"PATH=" + searchPath()})
	if err != nil {
		return ""
	}
	return p
}

var npmShim = regexp.MustCompile(`"%dp0%\\([^"]+)"\s+%\*`)

var museVersion = regexp.MustCompile(`^[0-9A-Za-z][0-9A-Za-z.+_-]*$`)

// museBinary is the program Muse's muse.cmd runs (through PowerShell, which
// breaks quotes in arguments): the version its folder names.
func museBinary(dir string) string {
	data, err := os.ReadFile(filepath.Join(dir, ".muse-version"))
	v := strings.TrimSpace(string(data))
	if err != nil || !museVersion.MatchString(v) {
		return ""
	}
	p := filepath.Join(dir, "muse-bin-"+v+".exe")
	if st, err := os.Stat(p); err != nil || st.IsDir() {
		return ""
	}
	return p
}

// Command is how the agent starts without a shell: its own binary, or —
// for an npm .cmd shim on Windows — node and the package's script (no
// `cmd /c`: a batch file can't sit in a pseudoconsole cleanly, and its
// argument quoting is cmd's). nil when it isn't installed.
func Command(tool string) []string {
	p := Find(tool)
	if p == "" {
		return nil
	}
	if b := museBinary(filepath.Dir(p)); tool == "muse" && b != "" {
		return []string{b}
	}
	ext := strings.ToLower(filepath.Ext(p))
	if runtime.GOOS != "windows" || (ext != ".cmd" && ext != ".bat") {
		return []string{p}
	}
	data, err := os.ReadFile(p)
	if err == nil {
		if m := npmShim.FindSubmatch(data); m != nil {
			dir := filepath.Dir(p)
			script := filepath.Join(dir, string(m[1]))
			if _, err := os.Stat(script); err == nil {
				node := filepath.Join(dir, "node.exe")
				if _, err := os.Stat(node); err != nil {
					node, _ = hostexec.LookPath("node", []string{"PATH=" + searchPath()})
				}
				if node != "" {
					return []string{node, script}
				}
			}
		}
	}
	// Some other batch file: cmd it is.
	comspec := os.Getenv("ComSpec")
	if comspec == "" {
		comspec = `C:\Windows\System32\cmd.exe`
	}
	return []string{comspec, "/d", "/c", p}
}

// --- detection -------------------------------------------------------------

// Phase is an agent's install state (the Manage Agents model).
type Phase struct {
	State   string `json:"state"` // unknown · missing · installed · queued · installing · failed · unavailable
	Version string `json:"version,omitempty"`
	Path    string `json:"path,omitempty"`
	Line    string `json:"line,omitempty"` // installing: the last output line; failed: why
	// Error is why the last installer failed though an older copy is there.
	Error string `json:"error,omitempty"`
}

var (
	mu      sync.Mutex
	phases  = map[string]Phase{}
	logs    = map[string]string{}
	busy    bool
	scanned bool
	scans   int // running now
)

var versionRe = regexp.MustCompile(`\d+\.\d+(\.\d+)?([-.+][0-9A-Za-z.]+)?`)

// VersionNumber: "2.1.284 (Claude Code)" / "codex-cli 0.9.1" → the first
// version-looking token, else the line.
func VersionNumber(s string) string {
	t := strings.TrimSpace(s)
	if v := versionRe.FindString(t); v != "" {
		return v
	}
	if t == "" {
		return "installed"
	}
	if len(t) > 24 {
		t = t[:24]
	}
	return t
}

// detect finds one agent and asks its version (bounded: a hung --version
// still reports the agent installed).
func detect(tool string) Phase {
	if s, ok := Get(tool); ok && s.Unavailable != "" {
		if p := Find(tool); p == "" {
			return Phase{State: "unavailable", Line: s.Unavailable}
		}
	}
	argv := Command(tool)
	if argv == nil {
		return Phase{State: "missing"}
	}
	out := hostexec.RunProc(hostexec.ProcSpec{Path: argv[0], Args: append(argv[1:], "--version"),
		Env: hostexec.EnvSet(hostexec.AgentEnv(), "PATH", searchPath()), Timeout: 15 * time.Second}).Stdout
	first := strings.SplitN(strings.ReplaceAll(out, "\r", ""), "\n", 2)[0]
	return Phase{State: "installed", Version: VersionNumber(first), Path: Find(tool)}
}

// Scan looks for every agent (in the background when async).
func Scan() map[string]Phase {
	mu.Lock()
	scans++
	mu.Unlock()
	defer func() { mu.Lock(); scans--; mu.Unlock() }()
	hostexec.RefreshPath()
	out := map[string]Phase{}
	var wg sync.WaitGroup
	var omu sync.Mutex
	for _, t := range Tools {
		wg.Add(1)
		go func(t string) {
			defer wg.Done()
			p := detect(t)
			omu.Lock()
			out[t] = p
			omu.Unlock()
		}(t)
	}
	wg.Wait()
	mu.Lock()
	for t, p := range out {
		cur := phases[t]
		if cur.State == "installing" || cur.State == "queued" {
			continue
		}
		if cur.State == "failed" && p.State == "missing" {
			continue // keep the error visible
		}
		if p.State == "installed" {
			p.Error = cur.Error
		}
		phases[t] = p
	}
	scanned = true
	mu.Unlock()
	return out
}

// Phases is the current model (a first call scans).
func Phases() map[string]Phase {
	mu.Lock()
	first := !scanned
	mu.Unlock()
	if first {
		Scan()
	}
	mu.Lock()
	defer mu.Unlock()
	out := map[string]Phase{}
	for _, t := range Tools {
		p, ok := phases[t]
		if !ok {
			p = Phase{State: "unknown"}
		}
		out[t] = p
	}
	return out
}

// IsKnownMissing: a scan didn't find it, and it still isn't on disk (a
// stale verdict never refuses a start).
func IsKnownMissing(tool string) bool {
	mu.Lock()
	p, ok := phases[tool]
	mu.Unlock()
	if !ok || (p.State != "missing" && p.State != "unavailable") {
		return false
	}
	if Find(tool) != "" {
		logx.Printf("agents: %s found on disk after a scan missed it; rescanning", tool)
		go Scan()
		return false
	}
	return true
}

// Log is an agent's installer output.
func Log(tool string) string {
	mu.Lock()
	defer mu.Unlock()
	return logs[tool]
}

// InstallState is the whole model for the tray / ctl.
func InstallState() map[string]any {
	ph := Phases()
	mu.Lock()
	defer mu.Unlock()
	list := []map[string]any{}
	for _, s := range All() {
		list = append(list, map[string]any{"spec": s, "phase": ph[s.ID]})
	}
	return map[string]any{"agents": list, "busy": busy}
}

// Listing is GET /agents, as the Mac Sidecar answers it: what a server's
// Manage Agents window and its agent update read. approvals is each tool's
// level and the levels it has.
func Listing(machine string, approvals func(tool string) (string, []string)) map[string]any {
	ph := Phases()
	mu.Lock()
	defer mu.Unlock()
	list := []map[string]any{}
	for _, s := range All() {
		p := ph[s.ID]
		level, levels := approvals(s.ID)
		d := map[string]any{"id": s.ID, "name": s.Name, "maker": s.Maker, "blurb": s.Blurb,
			"installCommand": s.Install, "fullyIntegrated": s.FullyIntegrated,
			"approvals": level, "approvalLevels": levels, "phase": p.State}
		switch p.State {
		case "installed":
			d["version"], d["path"] = p.Version, p.Path
			if p.Error != "" {
				d["error"] = p.Error
			}
		case "installing":
			d["line"] = p.Line
		case "failed", "unavailable":
			d["error"] = p.Line
		}
		if l := logs[s.ID]; l != "" {
			if len(l) > 8000 {
				l = strings.ToValidUTF8(l[len(l)-8000:], "")
			}
			d["log"] = l
		}
		list = append(list, d)
	}
	return map[string]any{"agents": list, "busy": busy, "scanning": scans > 0, "machine": machine}
}
