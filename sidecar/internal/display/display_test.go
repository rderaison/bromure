package display

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	"github.com/rderaison/bromure/sidecar/internal/vpath"
)

func testServer(t *testing.T) (*server, string) {
	home := t.TempDir()
	return &server{&vpath.Mapper{Home: home, Temp: os.TempDir(), Windows: runtime.GOOS == "windows"}}, home
}

// chat is a real path as the chat names it: POSIX (on Windows, Git Bash's).
func (s *server) chat(p string) string {
	if !s.m.Windows {
		return p
	}
	return s.m.MustVirtual(p)
}

func write(t *testing.T, p string, n int) string {
	t.Helper()
	if err := os.WriteFile(p, make([]byte, n), 0o644); err != nil {
		t.Fatal(err)
	}
	return p
}

func TestHandshake(t *testing.T) {
	s, _ := testServer(t)
	in := `{"jsonrpc":"2.0","id":1,"method":"initialize"}` + "\n" +
		`{"jsonrpc":"2.0","method":"notifications/initialized"}` + "\n" +
		`{"jsonrpc":"2.0","id":"b","method":"tools/list"}` + "\n" +
		`{"jsonrpc":"2.0","id":3,"method":"nope"}` + "\n"
	var out bytes.Buffer
	s.serve(strings.NewReader(in), &out)
	lines := strings.Split(strings.TrimSpace(out.String()), "\n")
	if len(lines) != 3 {
		t.Fatalf("%d replies: %s", len(lines), out.String())
	}
	var list struct {
		ID     string
		Result struct{ Tools []struct{ Name string } }
	}
	if err := json.Unmarshal([]byte(lines[1]), &list); err != nil || list.ID != "b" || len(list.Result.Tools) != 4 {
		t.Fatalf("tools/list: %v %s", err, lines[1])
	}
	if !strings.Contains(lines[2], "-32601") {
		t.Fatal(lines[2])
	}
}

func TestMediaAndFiles(t *testing.T) {
	s, home := testServer(t)
	png := s.chat(write(t, filepath.Join(home, "shot.png"), 2048))
	txt := s.chat(write(t, filepath.Join(home, "a.txt"), 10))
	dir := s.chat(home)
	for _, c := range []struct {
		tool, path string
		ok         bool
	}{
		{"show_media", png, true}, {"show_media", "/home/ubuntu/shot.png", true},
		{"show_media", txt, false}, {"show_media", "shot.png", false}, {"show_media", "", false},
		{"show_media", dir, false}, {"show_media", dir + "/gone.png", false},
		{"send_file", txt, true}, {"send_file", dir, false},
	} {
		if text, err := s.call(c.tool, map[string]any{"path": c.path}); (err == nil) != c.ok {
			t.Errorf("%s %q: %q %v", c.tool, c.path, text, err)
		}
	}
	if _, err := os.Stat(s.keptPath(png)); err != nil {
		t.Error("no kept copy:", err)
	}
}

func TestBudget(t *testing.T) {
	s, home := testServer(t)
	a, b := s.chat(write(t, home+"/a.png", 2048)), s.chat(write(t, home+"/b.png", 2048))
	s.keep(a, 3000)
	s.keep(b, 3000)
	if _, err := os.Stat(s.keptPath(a)); err == nil {
		t.Error("the oldest stayed past the budget")
	}
	if _, err := os.Stat(s.keptPath(b)); err != nil {
		t.Error("the one just shown went")
	}
}

// The chat takes POSIX paths only: a Windows one is refused, saying how to write it.
func TestWindowsPath(t *testing.T) {
	s := &server{&vpath.Mapper{Home: `C:\Users\me`, Temp: `C:\Temp`, Windows: true}}
	_, err := s.call("show_media", map[string]any{"path": `C:\Users\me\shot.png`})
	if err == nil || !strings.Contains(err.Error(), "/c/Users/me/shot.png") {
		t.Fatal(err)
	}
	if r := s.answer([]byte(`{"id":1,"method":"initialize"}`)); !strings.Contains(r["result"].(map[string]any)["instructions"].(string), "Git Bash") {
		t.Fatal("no word on paths")
	}
}

func TestChart(t *testing.T) {
	for spec, ok := range map[string]bool{
		`{"mark":"bar","data":{"values":[{"a":1}]}}`:    true,
		`{"mark":"bar","data":{"url":"x"}}`:             false,
		`{"layer":[{"mark":"bar","data":{"url":"x"}}]}`: false,
		`{"encoding":{}}`:                               false,
		`[]`:                                            false,
	} {
		var v any
		_ = json.Unmarshal([]byte(spec), &v)
		for _, form := range []any{v, spec} {
			if err := checkChart(map[string]any{"spec": form}); (err == nil) != ok {
				t.Errorf("%v: %v", form, err)
			}
		}
	}
}

func TestMod(t *testing.T) {
	for body, ok := range map[string]bool{
		`"note":"hi"`:          true,
		`"rows":[]`:            false,
		`"note":"hi","nope":1`: false,
		`"charts":[{"title":"C","kind":"donut","labels":["a","b"],"series":[{"name":"s","values":[1,2]}]}]`:                              true,
		`"charts":[{"title":"C","kind":"donut","labels":["a","b"],"series":[{"name":"s","values":[-1,2]}]}]`:                             false,
		`"charts":[{"title":"C","kind":"bar","labels":["a","b"],"series":[{"name":"s","values":[1]}]}]`:                                  false,
		`"charts":[{"title":"C","kind":"bar","labels":["a","a"],"series":[{"name":"s","values":[1,2]}]}]`:                                false,
		`"charts":[{"title":"C","kind":"sankey","links":[{"source":"a","target":"b","value":1}]}]`:                                       true,
		`"charts":[{"title":"C","kind":"sankey","links":[{"source":"a","target":"b","value":1},{"source":"b","target":"a","value":1}]}]`: false,
		`"charts":[{"title":"C","kind":"gantt","tasks":[{"name":"a","start":"2026-01-01","end":"2026-01-02"}]}]`:                         true,
		`"charts":[{"title":"C","kind":"gantt","tasks":[{"name":"a","start":"2026-02-30","end":"2026-03-02"}]}]`:                         false,
		`"charts":[{"title":"C","kind":"gantt","tasks":[{"name":"a","start":"2026-01-01","end":"2026-01-02","dependsOn":["z"]}]}]`:       false,
		`"widgets":[{"kind":"box","id":"b"},{"kind":"text","parent":"b","text":"x"}]`:                                                    true,
		`"widgets":[{"kind":"text","parent":"b","text":"x"}]`:                                                                            false,
		`"widgets":[{"kind":"heatmap","columns":["a"],"labels":["r"],"values":[1,2]}]`:                                                   false,
		`"files":[{"path":"/a/../b"}]`: false,
	} {
		var v map[string]any
		if err := json.Unmarshal([]byte(`{"id":"m","title":"T",`+body+`}`), &v); err != nil {
			t.Fatal(err)
		}
		if err := checkMod(v); (err == nil) != ok {
			t.Errorf("%s: %v", body, err)
		}
	}
}
