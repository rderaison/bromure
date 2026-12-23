package sessions

import (
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/rderaison/bromure/sidecar/internal/transcripts"
)

// Finding (CWE-200): "Sidecar run archive can attach a different Claude
// conversation to a run". The transcript fell back to the folder's newest
// conversation; an automation run's archive (exact) never does.
func TestPickTranscriptExact(t *testing.T) {
	home := t.TempDir()
	cwd := filepath.Join(home, "src", "app")
	dir := filepath.Join(home, ".claude", "projects", transcripts.ClaudeDir(cwd))
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	write := func(p string, age time.Duration) {
		if err := os.WriteFile(p, []byte("{}\n"), 0o644); err != nil {
			t.Fatal(err)
		}
		at := time.Now().Add(-age)
		_ = os.Chtimes(p, at, at)
	}
	mine, other, secret := filepath.Join(dir, "mine.jsonl"), filepath.Join(dir, "other.jsonl"), filepath.Join(home, "secret.txt")
	write(mine, time.Hour)
	write(other, time.Minute)
	write(secret, time.Minute)

	cases := []struct {
		name, hook, id string
		exact          bool
		want           string
	}{
		{"exact by session id", "", "mine", true, mine},
		{"exact without an id", "", "", true, ""},
		{"exact, id file missing", "", "gone", true, ""},
		{"loose falls back to the newest", "", "", false, other},
		{"exact hook path", mine, "", true, mine},
		{"exact hook outside projects", secret, "", true, ""},
		{"exact hook with ..", filepath.Join(dir, "..", "..", "..", "secret.txt"), "", true, ""},
		{"exact id with a path", "", "../other", true, ""},
	}
	for _, c := range cases {
		if got := PickTranscript(c.hook, c.id, cwd, home, "claude", c.exact); got != c.want {
			t.Errorf("%s: got %q, want %q", c.name, got, c.want)
		}
	}

	// A .jsonl in the project directory that links outside it.
	link := filepath.Join(dir, "link.jsonl")
	if err := os.Symlink(secret, link); err != nil {
		t.Skipf("no symlinks here: %v", err)
	}
	if got := PickTranscript(link, "", cwd, home, "claude", true); got != "" {
		t.Errorf("exact took a hook path linking outside: %q", got)
	}
	if got := PickTranscript("", "link", cwd, home, "claude", true); got != "" {
		t.Errorf("exact took a session file linking outside: %q", got)
	}
}
