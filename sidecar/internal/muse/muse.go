// Package muse is Bromure's hooks and MCP servers in Muse Code: its
// launch flags (MuseSettings.swift) and the copy of its conversations the
// chat view reads (MuseMirror.swift).
package muse

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"strconv"
	"strings"
	"time"

	"github.com/rderaison/bromure/sidecar/internal/hooks"
	"github.com/rderaison/bromure/sidecar/internal/hostexec"
	"github.com/rderaison/bromure/sidecar/internal/logx"
	"github.com/rderaison/bromure/sidecar/internal/paths"
	"github.com/rderaison/bromure/sidecar/internal/store"
	"github.com/rderaison/bromure/sidecar/internal/transcripts"
)

// Events are the hooks we take and the status each is ("": none), as
// Profile.museHookEvents.
var Events = [][2]string{
	{"SessionStart", "start"},
	{"UserPromptSubmit", "working"},
	{"PreToolUse", "working"},
	{"PostToolUse", ""},
	{"PermissionRequest", "needsInput"},
	{"Notification", "needsInput"},
	{"Stop", "done"},
	{"StopFailure", "needsInput"},
}

func signal(event string) string {
	for _, e := range Events {
		if e[0] == event {
			return e[1]
		}
	}
	return ""
}

func encode(v any) string {
	var b bytes.Buffer
	enc := json.NewEncoder(&b)
	enc.SetEscapeHTML(false)
	_ = enc.Encode(v)
	return strings.TrimSpace(b.String())
}

// --- launching ---------------------------------------------------------------

// Settings are the user's own Muse settings (its hooks and mcpServers).
func Settings() map[string]any {
	config := os.Getenv("XDG_CONFIG_HOME")
	if !filepath.IsAbs(config) {
		config = filepath.Join(paths.Home(), ".config")
	}
	var out map[string]any
	if data, err := os.ReadFile(filepath.Join(config, "muse", "settings.json")); err == nil {
		_ = json.Unmarshal(data, &out)
	}
	return out
}

// Flags are our hooks and MCP servers as settings for one run (`-c`): the
// user's files are never touched. A run's hooks for an event replace the
// saved ones, so the user's go in with ours; a server of theirs with one of
// our names is kept instead.
func Flags(settings map[string]any, exe, window string) []string {
	theirs, _ := settings["hooks"].(map[string]any)
	servers, _ := settings["mcpServers"].(map[string]any)
	out := []string{}
	for _, e := range Events {
		list, _ := theirs[e[0]].([]any)
		// Muse hands hooks a scrubbed environment: the window goes along.
		// Quoted with forward slashes, it reads alike in cmd and Git Bash.
		ours := map[string]any{"hooks": []any{map[string]any{"type": "command",
			"command": `"` + filepath.ToSlash(exe) + `" __hook-muse ` + e[0] + " " + window}}}
		out = append(out, "-c", "hooks."+e[0]+"="+encode(append(append([]any{}, list...), ours)))
	}
	env := map[string]string{}
	if window != "" {
		// Muse takes a value only as a reference to a variable that's set.
		env["BROMURE_WINDOW"] = "${BROMURE_WINDOW}"
	}
	for _, name := range []string{"delegation", "display", "browser"} {
		if servers[name] != nil {
			continue
		}
		out = append(out, "-c", "mcpServers."+name+"="+encode(map[string]any{
			"command": exe, "args": []string{"__mcp-" + name}, "env": env}))
	}
	return out
}

// ReleaseInfo is what Muse's launcher tells the binary it starts, which we
// start ourselves on Windows: the release's description, when it is that
// binary's.
func ReleaseInfo(binary string) string {
	dir := filepath.Dir(binary)
	data, err := os.ReadFile(filepath.Join(dir, ".muse-release-info.json"))
	if err != nil {
		return ""
	}
	var d map[string]any
	version := strings.TrimSuffix(strings.TrimPrefix(filepath.Base(binary), "muse-bin-"), ".exe")
	if json.Unmarshal(data, &d) != nil || d["version"] != version {
		return ""
	}
	return string(data)
}

// --- the hook ----------------------------------------------------------------

var sessionID = regexp.MustCompile(`^[A-Za-z0-9_-][A-Za-z0-9_-]{0,127}$`)

// RunHook is `bromure-sidecar __hook-muse <event> <window>`. Never fails Muse.
func RunHook(args []string, input []byte) int {
	defer fmt.Println("{}")
	e := decode(input)
	if e == nil {
		return 0
	}
	name, _ := e["hook_event_name"].(string)
	if name == "" && len(args) > 0 {
		name = args[0]
	}
	sid, _ := pick(e, "session_id", "sessionId").(string)
	if !sessionID.MatchString(sid) || !Follows(name, e, os.Getenv) {
		return 0
	}
	cwd, _ := e["cwd"].(string)
	if cwd == "" {
		cwd, _ = os.Getwd()
	}
	path := Append(name, e, sid, cwd, transcripts.MuseRoot(paths.Home()))
	state := signal(name)
	if state == "" || len(args) < 2 {
		return 0
	}
	win, err := strconv.Atoi(args[1])
	if err != nil {
		return 0
	}
	kind, _ := e["notification_type"].(string)
	hooks.Send(win, state, kind, path, sid)
	return 0
}

func decode(data []byte) map[string]any {
	d := json.NewDecoder(bytes.NewReader(data))
	d.UseNumber()
	var out map[string]any
	if d.Decode(&out) != nil {
		return nil
	}
	return out
}

// --- the mirror --------------------------------------------------------------

func pick(e map[string]any, keys ...string) any {
	for _, k := range keys {
		if v := e[k]; v != nil && v != "" {
			return v
		}
	}
	return nil
}

// Follows: not a subagent's event, which is neither the parent's chat nor
// its status, unless it waits on the user. A subagent's hooks come with its
// parent's session id: its own calls name it, and its thread isn't the
// session.
func Follows(name string, e map[string]any, getenv func(string) string) bool {
	if name == "PermissionRequest" || name == "Notification" {
		return true
	}
	thread, session := getenv("MUSE_THREAD_ID"), getenv("MUSE_SESSION_ID")
	return pick(e, "agent_id", "agentId") == nil && (thread == "" || session == "" || thread == session)
}

const maxText = 200_000

func text(v any) string {
	switch v := v.(type) {
	case nil:
		return ""
	case string:
		return v
	case []any:
		var parts []string
		for _, p := range v {
			if s, ok := p.(string); ok {
				parts = append(parts, s)
			} else if d, ok := p.(map[string]any); ok {
				if s, ok := d["text"].(string); ok {
					parts = append(parts, s)
				}
			}
		}
		if len(parts) > 0 {
			return strings.Join(parts, "\n")
		}
	case map[string]any:
		for _, k := range []string{"text", "content", "output", "stdout", "result", "message"} {
			switch v[k].(type) {
			case string, []any:
				if t := text(v[k]); t != "" {
					return t
				}
			}
		}
	}
	return encode(v)
}

func capped(v any) string {
	s := strings.TrimSpace(text(v))
	if r := []rune(s); len(r) > maxText {
		return string(r[:maxText]) + "\n… (truncated)"
	}
	return s
}

func str(v any, other string) string {
	if v == nil {
		return other
	}
	return fmt.Sprint(v)
}

// Lines are what event number n of a session adds, in Claude Code's JSONL
// shape (none for most events).
func Lines(name string, e map[string]any, session, cwd string, n int, now time.Time) []map[string]any {
	line := func(kind string, content any, part string) map[string]any {
		return map[string]any{"timestamp": now.UTC().Format("2006-01-02T15:04:05.000Z"), "sessionId": session, "cwd": cwd,
			"type": kind, "uuid": fmt.Sprintf("muse-%s-%d-%s", session, n, part),
			"message": map[string]any{"role": kind, "content": content}}
	}
	switch name {
	case "UserPromptSubmit":
		if t := capped(pick(e, "prompt", "user_prompt", "message")); t != "" {
			return []map[string]any{line("user", t, "u")}
		}
	case "PostToolUse":
		id := str(pick(e, "tool_use_id", "toolUseId", "tool_call_id", "call_id"), fmt.Sprintf("muse-%d", n))
		input := pick(e, "tool_input", "toolInput")
		if _, ok := input.(map[string]any); !ok {
			if input == nil {
				input = map[string]any{}
			} else {
				input = map[string]any{"input": input}
			}
		}
		return []map[string]any{
			line("assistant", []any{map[string]any{"type": "tool_use", "id": id,
				"name": str(pick(e, "tool_name", "toolName"), "tool"), "input": input}}, "t"),
			line("user", []any{map[string]any{"type": "tool_result", "tool_use_id": id,
				"content": capped(pick(e, "tool_response", "tool_output", "toolResponse"))}}, "r")}
	case "Stop":
		if t := capped(pick(e, "last_assistant_message", "assistant_message", "response")); t != "" {
			return []map[string]any{line("assistant", []any{map[string]any{"type": "text", "text": t}}, "a")}
		}
	}
	return nil
}

// Append adds the event to its session's file: the file, or "". The count
// of events is kept beside it, locked: two hooks can run at once.
func Append(name string, e map[string]any, session, cwd, root string) string {
	if !filepath.IsAbs(cwd) && !(runtime.GOOS == "windows" && strings.HasPrefix(cwd, "/")) {
		return ""
	}
	dir := filepath.Join(root, transcripts.ClaudeDir(cwd))
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return ""
	}
	path := filepath.Join(dir, session+".jsonl")
	err := store.WithLock(path+".pos", func(pos *os.File) error {
		buf := make([]byte, 32)
		got, _ := pos.ReadAt(buf, 0)
		n, _ := strconv.Atoi(strings.TrimSpace(string(buf[:got])))
		n++
		var data strings.Builder
		for _, l := range Lines(name, e, session, cwd, n, time.Now()) {
			data.WriteString(encode(l) + "\n")
		}
		out, err := os.OpenFile(path, os.O_WRONLY|os.O_APPEND|os.O_CREATE, 0o600)
		if err != nil {
			return err
		}
		_, err = out.WriteString(data.String())
		if cerr := out.Close(); err == nil {
			err = cerr
		}
		if err != nil {
			return err
		}
		if err := pos.Truncate(0); err != nil {
			return err
		}
		_, err = pos.WriteAt([]byte(strconv.Itoa(n)), 0)
		return err
	})
	if err != nil {
		logx.Printf("muse: %s: %v", path, err)
		return ""
	}
	return path
}

// Run is `bromure-sidecar __run muse …`: Muse in this window, ours added.
func Run(argv []string, rest []string) int {
	env := os.Environ()
	if info := ReleaseInfo(argv[0]); info != "" {
		env = hostexec.EnvSet(env, "MUSE_RELEASE_INFO", info)
	}
	argv = append(append(append([]string{}, argv...), Flags(Settings(), hostexec.StableExecutable(), os.Getenv("BROMURE_WINDOW"))...), rest...)
	return hostexec.Become(argv, env)
}
