package transcripts

import (
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"
)

// The Python reader's answers to the same recorded sessions
// (SubagentsTests.swift checks it against these files too).
func TestSubagentsAnswerAsThePythonDoes(t *testing.T) {
	fixtures := filepath.Join("..", "..", "..", "Tests", "Fixtures", "subagents")
	var paths map[string]string
	b, err := os.ReadFile(filepath.Join(fixtures, "transcripts.json"))
	if err != nil {
		t.Fatal(err)
	}
	json.Unmarshal(b, &paths)
	const at = 1797760800
	when := time.Unix(at+50, 0)
	// Hermes keeps a database: its own Python answers (shims.RunPython).
	for _, agent := range []string{"claude", "codex", "grok", "kimi", "omp", "muse"} {
		t.Run(agent, func(t *testing.T) {
			home := t.TempDir()
			if err := os.CopyFS(home, os.DirFS(filepath.Join(fixtures, agent))); err != nil {
				t.Fatal(err)
			}
			filepath.WalkDir(home, func(p string, d os.DirEntry, err error) error {
				if err == nil && !d.IsDir() {
					os.Chtimes(p, when, when)
				}
				return nil
			})
			t.Setenv("HOME", home)
			t.Setenv("USERPROFILE", home)
			t.Setenv("XDG_DATA_HOME", "")
			q := SubagentQuery{Agent: agent, Transcript: filepath.Join(home, filepath.FromSlash(paths[agent])),
				Started: at, Now: (at + 110) * 1000}
			var got, want map[string]any
			json.Unmarshal(Subagents(q), &got)
			b, _ := os.ReadFile(filepath.Join(fixtures, agent, "expected.json"))
			json.Unmarshal(b, &want)
			if why := got["why"]; why != nil {
				t.Fatal(why)
			}
			for _, a := range got["agents"].([]any) {
				a := a.(map[string]any)
				q.Held = append(q.Held, a["id"].(string)+"="+a["sum"].(string))
				delete(a, "sum")
			}
			if !reflect.DeepEqual(got, want) {
				g, _ := json.MarshalIndent(got, "", " ")
				t.Fatalf("got %s\nwant %s", g, b)
			}
			if again := string(Subagents(q)); strings.Contains(again, `"title"`) || !strings.Contains(again, `"same"`) {
				t.Fatalf("sent again: %s", again)
			}
			q.Started, q.Now = at+500, (at+600)*1000
			if later := string(Subagents(q)); strings.Contains(later, `"running"`) || !strings.Contains(later, `"stopped"`) {
				t.Fatalf("left at work: %s", later)
			}
		})
	}
}

// A crowd of subagents, all newer, doesn't hide the chat's own file.
func TestLocatePassesOverSubagents(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("USERPROFILE", home)
	put := func(p, body string, at int64) string {
		p = filepath.Join(home, p)
		os.MkdirAll(filepath.Dir(p), 0o755)
		os.WriteFile(p, []byte(body), 0o644)
		os.Chtimes(p, time.Unix(at, 0), time.Unix(at, 0))
		return p
	}
	day, dir := ".codex/sessions/2026/12/20/", ".grok/sessions/"+GrokEncode("/w")+"/"
	codexMain := put(day+"rollout-a.jsonl", `{"type":"session_meta","payload":{"id":"a","cwd":"/w","source":"cli"}}`+"\n", 1000)
	grokMain := put(dir+"a/updates.jsonl", "{}\n", 1000)
	for i := range 40 {
		n := string(rune('0'+i/10)) + string(rune('0'+i%10))
		put(day+"rollout-k"+n+".jsonl", `{"type":"session_meta","payload":{"id":"k","cwd":"/w","source":{"subagent":{}}}}`+"\n", 2000)
		put(dir+"k"+n+"/updates.jsonl", "{}\n", 2000)
		put(dir+"k"+n+"/summary.json", `{"session_kind": "subagent"}`, 2000)
	}
	if got := codex(Where{Cwd: "/w"}); got != codexMain {
		t.Errorf("codex: %s", got)
	}
	if got := grok(Where{Cwd: "/w"}); got != grokMain {
		t.Errorf("grok: %s", got)
	}
}
