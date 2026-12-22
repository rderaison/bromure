package sessions

import (
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"testing"
	"time"

	"github.com/rderaison/bromure/sidecar/internal/vpath"
	"github.com/rderaison/bromure/sidecar/internal/worktrees"
)

func TestRestamp(t *testing.T) {
	now := time.Now()
	at := func(d time.Duration) *Time { return &Time{now.Add(d)} }
	for _, c := range []struct {
		stamp *Time
		since time.Time
		want  bool
	}{
		{nil, time.Time{}, true},
		{at(-time.Second), time.Time{}, false},
		{at(-31 * time.Second), time.Time{}, true},
		{at(-2 * time.Second), now.Add(-time.Second), true}, // from before a resume
	} {
		if got := restamp(c.stamp, now, c.since); got != c.want {
			t.Errorf("%v since %v: %v", c.stamp, c.since, got)
		}
	}
}

// A list that changed on every pass was written, and rebuilt by every
// client, each time anyone polled.
func TestQuietRefreshChangesNothing(t *testing.T) {
	e, _, _ := rig(t)
	e.Snapshot()
	first := e.Snapshot().Sessions[0]
	time.Sleep(600 * time.Millisecond)
	if again := e.Snapshot().Sessions[0]; !equal(first, again) {
		t.Fatalf("%+v became %+v", first, again)
	}
}

func TestAutomationRunGetsItsBranch(t *testing.T) {
	for slug, want := range map[string]bool{"nightly-1": true, "": false, "a--b": false, "-a": false, "a/b": false, "É": false} {
		if worktrees.IsBranchSlug(slug) != want {
			t.Errorf("slug %q: %v", slug, !want)
		}
	}
	if _, err := exec.LookPath("git"); err != nil || runtime.GOOS == "windows" {
		t.Skip("needs git and a home of its own")
	}
	home, _ := filepath.EvalSymlinks(t.TempDir())
	t.Setenv("HOME", home)
	was := vpath.Default()
	vpath.SetDefaultForTest(&vpath.Mapper{Home: home, Temp: os.TempDir()})
	t.Cleanup(func() { vpath.SetDefaultForTest(was) })
	git := func(args ...string) string {
		out, err := exec.Command("git", append([]string{"-C", home + "/repo", "-c", "user.name=t", "-c", "user.email=t@t"}, args...)...).CombinedOutput()
		if err != nil {
			t.Fatalf("git %v: %s", args, out)
		}
		return string(out)
	}
	os.MkdirAll(home+"/repo", 0o755)
	os.MkdirAll(home+"/plain", 0o755)
	git("init", "-q")
	git("commit", "-q", "--allow-empty", "-m", "one")

	e, p, _ := rig(t)
	for _, want := range []string{"wt/nightly-1", "wt/nightly-1-2"} {
		id, _, branch, err := e.StartRun("~/repo", "nightly-1", "Nightly", "claude", "check it", "")
		if err != nil || branch != want {
			t.Fatalf("branch %q, %v", branch, err)
		}
		s, _ := e.Session(id)
		if s.Title != "Nightly" || str(s.WorktreeBranch) != want || s.WorktreeOf != nil || str(s.OpeningMessage) != "check it" {
			t.Fatalf("%+v", s)
		}
		if git("branch", "--list", want) == "" {
			t.Fatal("no such branch in the repository")
		}
	}
	if _, _, branch, err := e.StartRun("~/plain", "nightly-1", "Nightly", "claude", "", ""); err != nil || branch != "" {
		t.Fatalf("a plain folder: %q, %v", branch, err)
	}
	if len(p.opened) != 3 {
		t.Fatalf("%d tabs", len(p.opened))
	}
}
