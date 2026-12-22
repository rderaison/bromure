package worktrees

import (
	"encoding/json"
	"os"
	"os/exec"
	"runtime"
	"strings"
	"testing"
)

// The cases every host answers alike (Tests/Fixtures/protocol).
func fixture(t *testing.T, name string, into any) {
	t.Helper()
	data, err := os.ReadFile("../../../Tests/Fixtures/protocol/" + name)
	if err == nil {
		err = json.Unmarshal(data, into)
	}
	if err != nil {
		t.Fatal(err)
	}
}

func TestBranchNameFixtures(t *testing.T) {
	var f struct {
		Safe, Unsafe []string
		Slugs        []struct{ Name, Slug string }
		RunSlugs     struct{ Valid, Invalid []string }
	}
	fixture(t, "branch-names.json", &f)
	check := func(names []string, is func(string) bool, want bool) {
		for _, n := range names {
			if is(n) != want {
				t.Errorf("%q: %v", n, !want)
			}
		}
	}
	check(f.Safe, IsSafeBranchName, true)
	check(f.Unsafe, IsSafeBranchName, false)
	check(f.RunSlugs.Valid, IsBranchSlug, true)
	check(f.RunSlugs.Invalid, IsBranchSlug, false)
	for _, c := range f.Slugs {
		if got := Slug(c.Name); got != c.Slug {
			t.Errorf("slug of %q: %q, want %q", c.Name, got, c.Slug)
		}
	}
}

func TestMergeLandedFixtures(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("needs a POSIX shell")
	}
	var cases []struct {
		Name, Target                                     string
		Landed, Committed, Merged, Uncommitted, TipKnown bool
	}
	fixture(t, "merge-landed.json", &cases)
	for _, c := range cases {
		for _, squash := range []bool{false, true} {
			home := t.TempDir()
			root, wt := home+"/repo", home+"/wt"
			run := func(script string) string {
				out, err := exec.Command("/bin/sh", "-c", "export GIT_CONFIG_GLOBAL=/dev/null GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t; "+script).CombinedOutput()
				if err != nil {
					t.Fatalf("%s: %v %s", script, err, out)
				}
				return strings.TrimSpace(string(out))
			}
			run("set -e; mkdir " + Q(root) + "; cd " + Q(root) + "; git init -q -b main; echo a > a; git add a; git commit -qm a; git worktree add -q -b wt/x " + Q(wt))
			tip := ""
			if c.TipKnown {
				tip = run(TipCommand(root, "wt/x"))
			}
			if c.Committed {
				run("cd " + Q(wt) + " && echo work > new && git add new && git commit -qm work")
			}
			if c.Merged && squash {
				run("cd " + Q(root) + " && git merge -q --squash wt/x && git commit -qm squashed")
			} else if c.Merged {
				run("cd " + Q(root) + " && git merge -q wt/x")
			}
			if c.Uncommitted {
				run("echo note > " + Q(wt+"/note"))
			}
			if got := run(LandedCheck(root, "wt/x", c.Target, squash, wt, tip)) == "merged"; got != c.Landed {
				t.Errorf("%s (squash %v): landed = %v", c.Name, squash, got)
			}
		}
	}
}
