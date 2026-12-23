package hermes

import (
	_ "embed"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/rderaison/bromure/sidecar/internal/agents"
	"github.com/rderaison/bromure/sidecar/internal/hooks"
	"github.com/rderaison/bromure/sidecar/internal/hostexec"
	"github.com/rderaison/bromure/sidecar/internal/panes"
	"github.com/rderaison/bromure/sidecar/internal/paths"
	"github.com/rderaison/bromure/sidecar/internal/store"
	"github.com/rderaison/bromure/sidecar/internal/transcripts"
)

// script is Profile.hermesHookScript (HermesHook.swift): the same file, as
// a Mac test checks.
//
//go:embed hermes-hook.py
var script string

var sessionID = regexp.MustCompile(`^[A-Za-z0-9_-][A-Za-z0-9_-]{0,127}$`)

// Home is Hermes's, as it finds it: HERMES_HOME, else the profile the user
// switched to.
func Home() string {
	if h := os.Getenv("HERMES_HOME"); filepath.IsAbs(h) {
		return h
	}
	root := filepath.Join(paths.Home(), ".hermes")
	if runtime.GOOS == "windows" {
		local := os.Getenv("LOCALAPPDATA")
		if local == "" {
			local = filepath.Join(paths.Home(), "AppData", "Local")
		}
		root = filepath.Join(local, "hermes")
	}
	data, _ := os.ReadFile(filepath.Join(root, "active_profile"))
	if p := strings.TrimSpace(string(data)); p != "default" && sessionID.MatchString(p) {
		return filepath.Join(root, "profiles", p)
	}
	return root
}

// python is the one Hermes's installer put in its home.
func python(home string) string {
	root := home
	if p := filepath.Dir(home); filepath.Base(p) == "profiles" {
		root = filepath.Dir(p)
	}
	exe := filepath.Join("bin", "python3")
	if runtime.GOOS == "windows" {
		exe = "python.exe"
	}
	found, _ := filepath.Glob(filepath.Join(root, "tools", "python-*", exe))
	sort.Strings(found)
	if len(found) == 0 {
		return ""
	}
	return found[len(found)-1]
}

// --- which tab a chat is in --------------------------------------------------

// Hermes notes each terminal's chat (for `hermes -c`) in
// terminal-sessions/<variable>-<its value>. Windows has no tty to name one
// by, so a window's Hermes is told this one, and nothing else reads it.
const terminalVar = "ZELLIJ_PANE_ID"

func terminalID(t Tab) string { return fmt.Sprintf("bromure-%d-%d", t.Window, t.PID) }

var noteRe = regexp.MustCompile(`^zellij_pane_id-bromure-(\d{1,9})-(\d{1,9})$`)

// tabOf: the newest note naming the session, in a window whose Hermes is
// still the one that wrote it.
func tabOf(session, home string, procs []panes.Proc) (Tab, bool) {
	dir := filepath.Join(home, "terminal-sessions")
	files, _ := os.ReadDir(dir)
	var best Tab
	at := -1.0
	for _, f := range files {
		m := noteRe.FindStringSubmatch(f.Name())
		if m == nil {
			continue
		}
		t, _ := parseTab(m[1] + " " + m[2])
		if !alive(t, procs) {
			continue
		}
		data, err := os.ReadFile(filepath.Join(dir, f.Name()))
		var note struct {
			Session string  `json:"session_id"`
			TS      float64 `json:"ts"`
		}
		if err != nil || json.Unmarshal(data, &note) != nil || note.Session != session || note.TS <= at {
			continue
		}
		best, at = t, note.TS
	}
	return best, at >= 0
}

func alive(t Tab, procs []panes.Proc) bool {
	for _, p := range procs {
		if p.Window == t.Window && p.PID == t.PID {
			return true
		}
	}
	return false
}

func procTable() []panes.Proc {
	c, err := panes.Connect()
	if err != nil {
		return nil
	}
	defer c.Close()
	procs, _ := c.ProcTable()
	return procs
}

// --- the hook ----------------------------------------------------------------

// RunHook is `bromure-sidecar __hook-hermes`, run by the gateway for all its
// chats: only those in our windows are followed. Never fails Hermes.
func RunHook(input []byte) int {
	answer := map[string]any{}
	defer func() { fmt.Println(encode(answer)) }()
	event := decode(input)
	sid, _ := event["session_id"].(string)
	if !sessionID.MatchString(sid) {
		return 0
	}
	home := Home()
	tab, ok := tabOf(sid, home, procTable())
	// Our MCP servers run in the gateway as well: the call itself says which
	// tab it comes from (MCP takes it out again).
	if event["hook_event_name"] == "pre_tool_call" {
		key := ""
		if ok {
			key = tab.String()
		}
		tool, _ := event["tool_name"].(string)
		if args := Tagged(tool, event["tool_input"], key, readRecord(home).Servers); args != nil {
			answer = map[string]any{"action": "modify", "args": args}
		}
	}
	py := python(home)
	if !ok || py == "" {
		return 0
	}
	env := hostexec.EnvSet(os.Environ(), "BROMURE_HERMES_MIRROR", transcripts.HermesRoot(paths.Home()))
	env = hostexec.EnvSet(env, "HERMES_HOME", home)
	r := hostexec.RunProc(hostexec.ProcSpec{Path: py, Args: []string{"-I", "-X", "utf8", "-c", script}, Env: env,
		Stdin: input, Timeout: 15 * time.Second})
	lines := strings.Split(strings.TrimSpace(r.Stdout), "\n")
	var said struct {
		Signal  string `json:"signal"`
		Payload struct {
			Transcript string `json:"transcript_path"`
		} `json:"payload"`
	}
	if json.Unmarshal([]byte(lines[len(lines)-1]), &said) == nil && said.Signal != "" {
		hooks.Send(tab.Window, said.Signal, "", said.Payload.Transcript, sid)
	}
	return 0
}

// --- applying ----------------------------------------------------------------

// record is what was applied, and to which config.yaml.
type record struct {
	Exe     string   `json:"exe"`
	Servers []string `json:"servers"`
	Wants   string   `json:"wants"`
	Config  string   `json:"config"`
}

func recordFile(home string) string { return filepath.Join(home, ".bromure-sidecar.json") }

func readRecord(home string) (r record) {
	if data, err := os.ReadFile(recordFile(home)); err == nil {
		_ = json.Unmarshal(data, &r)
	}
	return r
}

// mark is the config.yaml, as far as telling whether it changed.
func mark(home string) string {
	st, err := os.Stat(filepath.Join(home, "config.yaml"))
	if err != nil {
		return "none"
	}
	return strconv.FormatInt(st.ModTime().UnixNano(), 10) + "-" + strconv.FormatInt(st.Size(), 10)
}

// wants is all we'd write into empty settings: a newer Sidecar may want more.
func wants(exe string) string {
	changes, _ := Plan(nil, nil, exe)
	return encode(changes)
}

// Apply runs before a Hermes session starts: a look at one file, unless
// Hermes's settings changed since. Best effort: Hermes starts either way.
func Apply() {
	home, exe := Home(), hostexec.StableExecutable()
	r := readRecord(home)
	if r.Exe == exe && r.Wants == wants(exe) && r.Config == mark(home) {
		return
	}
	if r.Exe == "" {
		fmt.Fprintln(os.Stderr, "Adding Bromure's tools to Hermes (once)…")
	}
	change(home, exe)
}

// Cleanup is `bromure-sidecar hermes-cleanup`: Hermes as it was, without the
// copies of its conversations kept for the chat view.
func Cleanup() int {
	home := Home()
	if !change(home, "") {
		fmt.Fprintln(os.Stderr, "Couldn't change Hermes's settings. Is `hermes` on your PATH?")
		return 1
	}
	_ = os.Remove(recordFile(home))
	_ = os.RemoveAll(transcripts.HermesRoot(paths.Home()))
	fmt.Println("Bromure's hooks and tools are out of Hermes's settings.")
	return 0
}

func change(home, exe string) bool {
	argv := agents.Command("hermes")
	if argv == nil {
		return false
	}
	config := func(args ...string) hostexec.Result {
		return hostexec.RunProc(hostexec.ProcSpec{Path: argv[0], Args: append(append(append([]string{}, argv[1:]...), "config"), args...),
			Env: os.Environ(), Timeout: time.Minute})
	}
	// false: Hermes didn't answer, or not with what it should: hands off.
	get := func(key string) (map[string]any, bool) {
		r := config("get", key, "--json", "--raw")
		if r.Status != 0 {
			return nil, strings.Contains(strings.ToLower(r.Stdout+r.Stderr), "not set")
		}
		var v map[string]any
		return v, json.Unmarshal([]byte(r.Stdout), &v) == nil
	}
	have, ok := get("mcp_servers")
	if !ok {
		return false
	}
	theirs, ok := get("hooks")
	if !ok {
		return false
	}
	changes, ours := Plan(have, theirs, exe)
	for _, c := range changes {
		args := []string{"unset", c.Key}
		if c.Value != nil {
			args = []string{"set", c.Key, *c.Value}
		}
		if config(args...).Status != 0 {
			return false
		}
	}
	file := filepath.Join(home, "shell-hooks-allowlist.json")
	list := map[string]any{}
	data, err := os.ReadFile(file)
	if err == nil {
		if list = decode(data); list == nil {
			return false // unreadable: not ours to replace
		}
	} else if !os.IsNotExist(err) {
		return false
	}
	if l := Approvals(list, exe, time.Now()); l != nil {
		data, _ := json.MarshalIndent(l, "", "  ")
		if store.WriteFile(file, data, 0o600) != nil {
			return false
		}
	}
	if exe != "" {
		data, _ := json.Marshal(record{exe, ours, wants(exe), mark(home)})
		_ = store.WriteFile(recordFile(home), data, 0o600)
	}
	return true
}

// Run is `bromure-sidecar __run hermes …`: Hermes in this window, our
// entries in its settings.
func Run(argv, rest []string) int {
	Apply()
	env := os.Environ()
	if w, err := strconv.Atoi(os.Getenv("BROMURE_WINDOW")); err == nil {
		env = hostexec.EnvSet(env, terminalVar, terminalID(Tab{w, os.Getpid()}))
	}
	return hostexec.Become(append(append([]string{}, argv...), rest...), env)
}
