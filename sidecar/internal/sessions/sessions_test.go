package sessions

import (
	"encoding/json"
	"strings"
	"testing"
	"time"

	"github.com/rderaison/bromure/sidecar/internal/panes"
)

func TestAgentTool(t *testing.T) {
	cases := map[string]string{
		`C:\Users\you\.local\bin\claude.exe --settings x`:                                                                                  "claude",
		`"C:\Program Files\nodejs\node.exe" C:\Users\you\AppData\Roaming\npm\node_modules\@openai\codex\bin\codex.js -c x`:                 "codex",
		`C:\Users\you\AppData\Roaming\npm\node_modules\@openai\codex\vendor\x86_64-pc-windows-msvc\codex\codex-x86_64-pc-windows-msvc.exe`: "codex",
		`/Users/you/.local/share/claude/versions/2.1.3 --resume x`:                                                                         "claude",
		`node /usr/lib/node_modules/@anthropic-ai/claude-code/cli.js`:                                                                      "claude",
		`bun /home/x/.bun/bin/omp`: "omp",
		`kimi --yolo`:              "kimi",
		`C:\Program Files\Git\usr\bin\bash.exe --login -i`: "",
		`node server.js`: "",
		`grep claude`:    "",
	}
	for in, want := range cases {
		if got := AgentTool(in); got != want {
			t.Errorf("AgentTool(%q) = %q, want %q", in, got, want)
		}
	}
}

func TestTimeAndUUIDWire(t *testing.T) {
	s := Session{ID: NewUUID(), ProfileID: NewUUID(), Tool: "claude", Title: "t", Cwd: "/home/ubuntu",
		CreatedAt: Time{time.Date(2026, 10, 24, 12, 0, 0, 123456789, time.UTC)}}
	data, _ := json.Marshal(s)
	js := string(data)
	if !strings.Contains(js, `"createdAt":"2026-10-24T12:00:00Z"`) {
		t.Errorf("date: %s", js)
	}
	if strings.Contains(js, "windowIndex") || strings.Contains(js, "endedAt") {
		t.Errorf("nil optionals must be omitted: %s", js)
	}
	if s.ID != strings.ToUpper(s.ID) || ParseUUID(strings.ToLower(s.ID)) != s.ID {
		t.Errorf("uuid case: %s", s.ID)
	}
	var back Session
	if err := json.Unmarshal(data, &back); err != nil || !back.CreatedAt.Equal(s.CreatedAt.Truncate(time.Second)) {
		t.Errorf("round trip: %v %v", err, back.CreatedAt)
	}
}

func TestTitles(t *testing.T) {
	if DefaultTitle("claude", "/home/ubuntu/src/app") != "Claude in app" {
		t.Error(DefaultTitle("claude", "/home/ubuntu/src/app"))
	}
	long := strings.Repeat("x", 80)
	if got := Title(long+"\nmore", "claude", "/x"); len([]rune(got)) != 58 || !strings.HasSuffix(got, "…") {
		t.Error(got)
	}
}

func TestMenuOpen(t *testing.T) {
	if !MenuOpen("foo\n❯ 1. Yes\n  2. No\nEnter to confirm · Esc to cancel", "claude") {
		t.Error("picker")
	}
	if MenuOpen("> hello world\n1. a list item", "claude") {
		t.Error("plain text")
	}
}

func TestCompletionSafe(t *testing.T) {
	if CompletionSafe("run ls /tmp") != "run ls /tmp " {
		t.Error("path")
	}
	if CompletionSafe("/model") != "/model" {
		t.Error("single slash command keeps its popup")
	}
	if CompletionSafe("hello there") != "hello there" {
		t.Error("plain")
	}
}

func TestReviewMessage(t *testing.T) {
	f, l := "a.go", 3
	m := ReviewMessage([]ReviewComment{{Text: "fix", File: &f, Line: &l}, {Text: "also"}})
	want := "Review comments on your changes — address each one, then reply briefly with what you changed:\n\n1. `a.go` line 3: fix\n2. also"
	if m != want {
		t.Errorf("got %q", m)
	}
}

func TestParsePaneTarget(t *testing.T) {
	raw := map[string]any{}
	_ = json.Unmarshal([]byte(`{"ref":{"windowID":{"_0":"@3"}},"expectWindowID":"@3","expectDisplay":"Fix bug","foreground":{"agent":{}}}`), &raw)
	tg, ok := ParsePaneTarget(raw)
	if !ok || tg.ExpectWindowID == nil || *tg.ExpectWindowID != "@3" || tg.wantsShell() {
		t.Fatalf("%+v %v", tg, ok)
	}
}

func TestNaturalLess(t *testing.T) {
	if !naturalLess("file2", "file10") || naturalLess("B", "a") {
		t.Error("natural order")
	}
}

// Finding (CWE-863): "Machine typing can submit chat text to a foreground
// shell". The type guard took an agent anywhere in the window's tree when
// none was in front; a backgrounded or suspended agent let chat text and
// its Enter reach the shell. Only the foreground group counts.
func TestForegroundAgentOnlyInFront(t *testing.T) {
	shellFront := []panes.Proc{
		{PID: 10, Window: 2, Args: "bash --login", Foreground: true},
		{PID: 11, PPID: 10, Window: 2, Args: `C:\Users\u\.local\bin\claude.exe`},
	}
	if got := ForegroundAgent(shellFront, 2); got != "" {
		t.Errorf("an agent behind the shell let typing in: %q", got)
	}
	vimFront := []panes.Proc{
		{PID: 10, Window: 2, Args: "bash --login"},
		{PID: 11, PPID: 10, Window: 2, Args: "node /x/claude-code/cli.js"},
		{PID: 12, PPID: 10, Window: 2, Args: "vim notes.txt", Foreground: true},
	}
	if got := ForegroundAgent(vimFront, 2); got != "" {
		t.Errorf("an agent behind another program let typing in: %q", got)
	}
	agentFront := []panes.Proc{
		{PID: 10, Window: 2, Args: "bash --login"},
		{PID: 11, PPID: 10, Window: 2, Args: `C:\Users\u\.local\bin\claude.exe`, Foreground: true},
		{PID: 12, PPID: 11, Window: 2, Args: "git status", Foreground: true},
	}
	if got := ForegroundAgent(agentFront, 2); got != "claude" {
		t.Errorf("the agent in front was not found: %q", got)
	}
	if got := ForegroundAgent(agentFront, 3); got != "" {
		t.Errorf("another window's agent counted: %q", got)
	}
}

// A Windows Claude Code pane (plain capture through the Sidecar's tmux):
// the empty prompt is "❯" and a NO-BREAK SPACE between two rules; a sent
// notice above it is "❯ " and the text.
func TestInputBoxEmpty(t *testing.T) {
	rule := strings.Repeat("─", 200)
	screen := strings.Join([]string{
		"❯ [Delegation notice] @x says (request 70c0b406): Request closed (accepted).",
		"",
		"✻ Hullaballooing… (18s · ↓ 735 tokens)",
		rule,
		"❯ ",
		rule,
		"  ⏵⏵ auto mode on (shift+tab to cycle) · esc to interrupt",
		"",
	}, "\n")
	if known, empty := InputBoxEmpty(screen); !known || !empty {
		t.Fatalf("empty box: known=%v empty=%v", known, empty)
	}
	draft := strings.Replace(screen, "❯ ", "❯ hello", 1)
	if known, empty := InputBoxEmpty(draft); !known || empty {
		t.Fatalf("draft: known=%v empty=%v", known, empty)
	}
	// The echoed message alone, no box hugging it: not taken for the box.
	if known, _ := InputBoxEmpty("❯ hello\n\nsome output\n"); known {
		t.Fatal("an echoed message read as the box")
	}
	// Boxed (codex-style edges) and ASCII prompt.
	boxed := "╭" + strings.Repeat("─", 20) + "╮\n│ >   │\n╰" + strings.Repeat("─", 20) + "╯\n"
	if known, empty := InputBoxEmpty(boxed); !known || !empty {
		t.Fatalf("boxed: known=%v empty=%v", known, empty)
	}
	// A draft on the row under an empty prompt row, inside the same rules
	// (boxed composer; multi-line Claude): text, never empty.
	boxedDraft := "╭" + strings.Repeat("─", 20) + "╮\n│ >   │\n│ hello │\n╰" + strings.Repeat("─", 20) + "╯\n"
	if known, empty := InputBoxEmpty(boxedDraft); !known || empty {
		t.Fatalf("boxed draft: known=%v empty=%v", known, empty)
	}
	twoRows := "╭" + strings.Repeat("─", 20) + "╮\n│ >   │\n│ hello │\n│ world │\n╰" + strings.Repeat("─", 20) + "╯\n"
	if known, empty := InputBoxEmpty(twoRows); !known || empty {
		t.Fatalf("two-row boxed draft: known=%v empty=%v", known, empty)
	}
	multi := rule + "\n❯\u00a0\n  second line of a draft\n" + rule + "\n"
	if known, empty := InputBoxEmpty(multi); !known || empty {
		t.Fatalf("multi-line draft: known=%v empty=%v", known, empty)
	}
}

// What the conversation says above a live input box is never a menu; a
// dialog that took the box's place is.
func TestMenuOpenIgnoresTheConversation(t *testing.T) {
	rule := strings.Repeat("─", 40)
	box := "\n" + rule + "\n❯\u00a0\n" + rule + "\n  ? for shortcuts\n"
	for _, said := range []string{"❯ 1. fix the parser\n● Done.", "● Press Esc to cancel, or use ↑/↓."} {
		if MenuOpen(said+box, "claude") {
			t.Errorf("held on %q", said)
		}
		if !MenuOpen(said+box, "grok") {
			t.Errorf("grok's dialogs may sit above its box: %q", said)
		}
	}
	dialog := "❯ hello\n" + rule + "\n Do you want to proceed?\n ❯ 1. Yes\n   2. No\n"
	if !MenuOpen(dialog, "claude") {
		t.Error("missed an approval dialog")
	}
	if MenuOpen("• Enter to confirm\n\n› Ask Codex to do anything\n\n  gpt-5 · 90% left", "codex") {
		t.Error("held on Codex's own answer")
	}
	if !MenuOpen("› run it\n\n  Would you like to run it?\n› 1. Yes\n  2. No\n  Press enter to confirm or esc to cancel", "codex") {
		t.Error("missed Codex's approval")
	}
}
