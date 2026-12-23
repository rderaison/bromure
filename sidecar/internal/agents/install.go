package agents

import (
	"errors"
	"fmt"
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

var ansi = regexp.MustCompile(`\x1b\[[0-9;?]*[A-Za-z]`)

// ErrBusy: one install at a time.
var ErrBusy = errors.New("an install is already under way")

// Install runs the chosen agents' installers one after another, in the
// background. Each is the maker's own command; nothing is fetched by us.
func Install(ids []string) error {
	var specs []Spec
	for _, id := range ids {
		s, ok := Get(id)
		if !ok {
			return fmt.Errorf("unknown agent %s", id)
		}
		if s.Install == "" {
			return fmt.Errorf("%s: %s", s.Name, NotOnWindows)
		}
		specs = append(specs, s)
	}
	if len(specs) == 0 {
		return fmt.Errorf("nothing to install")
	}
	mu.Lock()
	if busy {
		mu.Unlock()
		return ErrBusy
	}
	busy = true
	for _, s := range specs {
		phases[s.ID] = Phase{State: "queued"}
		logs[s.ID] = ""
	}
	mu.Unlock()
	go func() {
		for _, s := range specs {
			setPhase(s.ID, Phase{State: "installing", Line: "Starting…"})
			ok := runInstaller(s, func(line string) {
				mu.Lock()
				logs[s.ID] += line + "\n"
				if phases[s.ID].State == "installing" {
					phases[s.ID] = Phase{State: "installing", Line: line}
				}
				mu.Unlock()
			})
			logx.Printf("agents: %s installer %s", s.ID, map[bool]string{true: "finished", false: "failed"}[ok])
			// Installers add their folder to the user PATH: sessions started
			// from now on get it.
			hostexec.RefreshPath()
			setPhase(s.ID, afterInstall(s.ID, detect(s.ID), ok, lastLine(Log(s.ID))))
		}
		mu.Lock()
		busy = false
		mu.Unlock()
	}()
	return nil
}

// afterInstall is an agent's phase once its installer ended: what's there
// now, and why the installer failed (said also when an older copy is left).
func afterInstall(id string, p Phase, ok bool, tail string) Phase {
	why := "The installer failed."
	if tail != "" {
		why = tail
	}
	switch {
	case p.State == "installed" && !ok:
		p.Error = why
	case p.State != "installed" && ok:
		return Phase{State: "failed", Line: "Installed, but `" + id + "` isn't found on your PATH yet."}
	case p.State != "installed":
		return Phase{State: "failed", Line: why}
	}
	return p
}

func setPhase(id string, p Phase) {
	mu.Lock()
	phases[id] = p
	mu.Unlock()
}

func lastLine(s string) string {
	lines := strings.Split(strings.TrimSpace(s), "\n")
	return strings.TrimSpace(lines[len(lines)-1])
}

// runInstaller runs one installer, its output streamed line by line (ANSI
// stripped, \r as a line end: progress bars).
func runInstaller(s Spec, onLine func(string)) bool {
	var argv []string
	env := hostexec.AgentEnv()
	env = hostexec.EnvSet(env, "PATH", searchPath())
	env = hostexec.EnvSet(env, "NO_COLOR", "1")
	env = hostexec.EnvSet(env, "CI", "1")
	env = hostexec.EnvSet(env, "TERM", "dumb")
	// Muse's opens a sign-in at the end unless told not to.
	env = hostexec.EnvSet(env, "MUSE_LOGIN", "0")
	if runtime.GOOS == "windows" {
		// The maker's PowerShell installer, as its docs say (`irm … | iex`),
		// with nothing to answer: Codex asks before replacing an older
		// install unless told it's non-interactive.
		env = hostexec.EnvSet(env, "CODEX_NON_INTERACTIVE", "1")
		argv = []string{powershell(), "-NoLogo", "-NoProfile", "-NonInteractive",
			"-ExecutionPolicy", "Bypass", "-Command",
			"$ProgressPreference = 'SilentlyContinue'; " + s.Install}
	} else {
		argv = []string{"/bin/bash", "-c", "set -o pipefail; " + s.Install}
		env = hostexec.EnvSet(env, "PATH", "/usr/bin:/bin:/usr/sbin:/sbin:"+hostexec.EnvGet(env, "PATH"))
	}
	lines := &lineWriter{onLine: onLine}
	r := hostexec.RunProc(hostexec.ProcSpec{Path: argv[0], Args: argv[1:], Env: env, Dir: paths.Home(),
		Timeout: 15 * time.Minute, Output: lines})
	lines.flush()
	switch {
	case r.TimedOut:
		onLine("The installer didn't finish in 15 minutes.")
	case r.Status == 127 && r.Stderr != "":
		onLine("Couldn't start the installer: " + r.Stderr)
	}
	return r.Status == 0 && !r.TimedOut
}

// lineWriter hands output on a line at a time.
type lineWriter struct {
	mu     sync.Mutex
	buf    []byte
	done   bool
	onLine func(string)
}

// maxLine is where a line that never ends is cut.
const maxLine = 64 << 10

func (w *lineWriter) Write(p []byte) (int, error) {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.done {
		return len(p), nil // left running by an installer given up on
	}
	for _, b := range p {
		if b == '\n' || b == '\r' || len(w.buf) >= maxLine {
			w.emit()
		}
		if b != '\n' && b != '\r' {
			w.buf = append(w.buf, b)
		}
	}
	return len(p), nil
}

func (w *lineWriter) emit() {
	if l := strings.TrimSpace(ansi.ReplaceAllString(string(w.buf), "")); l != "" {
		w.onLine(l)
	}
	w.buf = w.buf[:0]
}

// flush hands on the last line, which needn't end in a newline.
func (w *lineWriter) flush() {
	w.mu.Lock()
	defer w.mu.Unlock()
	w.emit()
	w.done = true
}

// powershell is Windows PowerShell (always there), by full path.
func powershell() string {
	root := os.Getenv("SystemRoot")
	if root == "" {
		root = `C:\Windows`
	}
	p := filepath.Join(root, "System32", "WindowsPowerShell", "v1.0", "powershell.exe")
	if _, err := os.Stat(p); err == nil {
		return p
	}
	return "powershell.exe"
}
