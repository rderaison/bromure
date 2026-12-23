package agents

import (
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"unicode/utf8"
)

func TestEveryAgentInstallsHere(t *testing.T) {
	for _, s := range All() {
		if s.Install == "" || s.Unavailable != "" {
			t.Errorf("%s has no installer on %s", s.ID, runtime.GOOS)
		}
		if runtime.GOOS == "windows" && InstallScript(s.ID) != s.Install {
			t.Errorf("%s: %q", s.ID, s.Install)
		}
	}
}

func TestVersionNumber(t *testing.T) {
	for in, want := range map[string]string{
		"2.1.284 (Claude Code)": "2.1.284", "codex-cli 0.9.1": "0.9.1", "kimi, version 1.2.0-beta.3": "1.2.0-beta.3", "": "installed",
	} {
		if got := VersionNumber(in); got != want {
			t.Errorf("VersionNumber(%q) = %q, want %q", in, got, want)
		}
	}
}

func TestNpmShimResolvesToNode(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("npm .cmd shims are Windows-only")
	}
	dir := t.TempDir()
	script := filepath.Join(dir, "node_modules", "@x", "tool", "bin", "tool.js")
	os.MkdirAll(filepath.Dir(script), 0o755)
	os.WriteFile(script, []byte("//"), 0o644)
	os.WriteFile(filepath.Join(dir, "node.exe"), []byte{}, 0o755)
	shim := "@ECHO off\r\nendLocal & goto #_undefined_# 2>NUL || title %COMSPEC% & \"%_prog%\"  " +
		`"%dp0%\node_modules\@x\tool\bin\tool.js" %*` + "\r\n"
	os.WriteFile(filepath.Join(dir, "faketool.cmd"), []byte(shim), 0o644)
	t.Setenv("PATH", dir)
	got := Command("faketool")
	if len(got) != 2 || got[0] != filepath.Join(dir, "node.exe") || got[1] != script {
		t.Fatalf("Command = %v", got)
	}
}

func TestInstallerOutputByLine(t *testing.T) {
	var got []string
	w := &lineWriter{onLine: func(l string) { got = append(got, l) }}
	for _, chunk := range []string{"one\ntw", "o\r\n\x1b[1m50%\x1b[0m\r100%\r", "failed: no net", "work"} {
		w.Write([]byte(chunk))
	}
	w.flush()
	w.Write([]byte("late\n"))
	if strings.Join(got, "|") != "one|two|50%|100%|failed: no network" {
		t.Fatalf("%q", got)
	}
}

// A failed installer that left the older copy used to read as a success.
func TestFailedInstallIsSaid(t *testing.T) {
	old := Phase{State: "installed", Version: "1.0.0"}
	if p := afterInstall("claude", old, false, "no network"); p.State != "installed" || p.Error != "no network" {
		t.Fatalf("%+v", p)
	}
	if p := afterInstall("claude", old, true, "bye"); p != old {
		t.Fatalf("%+v", p)
	}
	if p := afterInstall("claude", Phase{State: "missing"}, false, ""); p.State != "failed" || p.Line != "The installer failed." {
		t.Fatalf("%+v", p)
	}
	if p := afterInstall("claude", Phase{State: "missing"}, true, "x"); p.State != "failed" || p.Line == "x" {
		t.Fatalf("%+v", p)
	}
}

// What a server reads: the Mac Sidecar's keys, the failure beside the version.
func TestListing(t *testing.T) {
	mu.Lock()
	oldPhases, oldLogs, oldScanned := phases, logs, scanned
	phases = map[string]Phase{"claude": {State: "installed", Version: "2.1.0", Error: "no network"}, "codex": {State: "missing"}}
	logs, scanned = map[string]string{"claude": strings.Repeat("é", 5000)}, true
	mu.Unlock()
	defer func() { mu.Lock(); phases, logs, scanned = oldPhases, oldLogs, oldScanned; mu.Unlock() }()
	l := Listing("pc", func(string) (string, []string) { return "ask", []string{"ask"} })
	list := l["agents"].([]map[string]any)
	if l["busy"] != false || l["scanning"] != false || l["machine"] != "pc" || len(list) != len(Tools) {
		t.Fatalf("%v", l)
	}
	c := list[0]
	if c["id"] != "claude" || c["phase"] != "installed" || c["version"] != "2.1.0" || c["error"] != "no network" {
		t.Fatalf("%v", c)
	}
	if s := c["log"].(string); len(s) > 8000 || !utf8.ValidString(s) {
		t.Fatal("log")
	}
	if list[1]["phase"] != "missing" {
		t.Fatalf("%v", list[1])
	}
}

// Muse's muse.cmd goes through PowerShell, which breaks the quotes in our
// settings: the program it runs is started instead.
func TestMuseBinary(t *testing.T) {
	dir := t.TempDir()
	write := func(name, s string) {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(s), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	if museBinary(dir) != "" {
		t.Error("nothing there")
	}
	write(".muse-version", "1.5.4-R11531.1\r\n")
	if museBinary(dir) != "" {
		t.Error("its program is missing")
	}
	exe := "muse-bin-1.5.4-R11531.1.exe"
	write(exe, "")
	if got := museBinary(dir); got != filepath.Join(dir, exe) {
		t.Errorf("%q", got)
	}
	write(".muse-version", `..\..\x`)
	if museBinary(dir) != "" {
		t.Error("a version that is a path")
	}
}

func TestWindowsInstallScripts(t *testing.T) {
	for id, want := range map[string]string{
		"muse":   "irm https://dev.meta.ai/install.ps1 | iex",
		"hermes": "& ([scriptblock]::Create((irm https://hermes-agent.nousresearch.com/install.ps1))) -NonInteractive -SkipBrowser -SkipComputerUse -NoGatewayService",
		"none":   "",
	} {
		if got := InstallScript(id); got != want {
			t.Errorf("%s: %q", id, got)
		}
	}
}

// What the two sign-ins print. Hermes shows its portal's home page first.
func TestSignInLinks(t *testing.T) {
	for _, c := range []struct{ out, url, code string }{
		{"Portal: https://portal.nousresearch.com\n\n1. Open: https://portal.nousresearch.com/manage-subscription?user_code=ABCD-EFGH\n",
			"https://portal.nousresearch.com/manage-subscription?user_code=ABCD-EFGH", "ABCD-EFGH"},
		{"Open https://auth.meta.com/oauth/device/?code=ABCD-EFGH\nconfirm this code in your browser:\n  ABCD-EFGH\n",
			"https://auth.meta.com/oauth/device/?code=ABCD-EFGH", "ABCD-EFGH"},
	} {
		if got := Link(c.out); got != c.url {
			t.Errorf("link %q", got)
		}
		if got := UserCode(c.out, c.url); got != c.code {
			t.Errorf("code %q", got)
		}
	}
}
