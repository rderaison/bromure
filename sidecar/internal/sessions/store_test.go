package sessions

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/rderaison/bromure/sidecar/internal/panes"
	"github.com/rderaison/bromure/sidecar/internal/paths"
)

func noPanes() (panes.Client, error) { return nil, os.ErrNotExist }

func TestOneBadRecordKeepsTheOthers(t *testing.T) {
	was := paths.DataDir()
	paths.SetDataDirForTest(t.TempDir())
	t.Cleanup(func() { paths.SetDataDirForTest(was) })
	a, b := NewUUID(), NewUUID()
	rec := func(id string) string {
		return `{"id":"` + id + `","tool":"claude","title":"t","cwd":"/x","createdAt":"2026-01-02T03:04:05Z"}`
	}
	for name, body := range map[string]string{
		"a bad record": `[` + rec(a) + `,{"id":"` + NewUUID() + `","title":7},` + rec(b) + `]`,
		"cut short":    `[` + rec(a) + `,` + rec(b) + `,{"id":"12`,
	} {
		if err := os.WriteFile(paths.SessionsFile(), []byte(body), 0o600); err != nil {
			t.Fatal(err)
		}
		e := New(noPanes)
		if _, ok := e.Session(a); !ok || len(e.sessions) != 2 {
			t.Fatalf("%s: %d sessions left", name, len(e.sessions))
		}
		e.update(a, func(s *Session) { s.Title = "renamed" })
		kept, _ := filepath.Glob(paths.SessionsFile() + ".unreadable-*")
		if len(kept) != 1 {
			t.Fatalf("%s: kept %v", name, kept)
		}
		if was, _ := os.ReadFile(kept[0]); string(was) != body {
			t.Fatalf("%s: kept %q", name, was)
		}
		if now, _ := os.ReadFile(paths.SessionsFile()); !strings.Contains(string(now), "renamed") {
			t.Fatalf("%s: saved %q", name, now)
		}
		os.Remove(kept[0])
	}
}
