package worktrees

import (
	"os/exec"
	"runtime"
	"strings"
	"testing"
)

// A branch whose work is all uncommitted must not read as merged: its
// checkout was force-removed with the work in it.
func TestLandedCheck(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("needs a POSIX shell")
	}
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
		tip := run(TipCommand(root, "wt/x"))
		landed := func(into, tip string) bool {
			return run(LandedCheck(root, "wt/x", into, squash, wt, tip)) == "merged"
		}
		run("echo work > " + Q(wt+"/new"))
		if landed("main", tip) || landed("main", "") {
			t.Errorf("squash=%v: uncommitted work reads as merged", squash)
		}
		run("cd " + Q(wt) + " && git add new && git commit -qm work")
		if landed("main", tip) {
			t.Errorf("squash=%v: a committed, unmerged branch reads as merged", squash)
		}
		if landed("no-such-branch", tip) {
			t.Errorf("squash=%v: a missing target reads as merged", squash)
		}
		if squash {
			run("cd " + Q(root) + " && git merge -q --squash wt/x && git commit -qm squashed")
		} else {
			run("cd " + Q(root) + " && git merge -q wt/x")
		}
		if !landed("main", tip) || !landed("main", "") {
			t.Errorf("squash=%v: a landed branch doesn't read as merged", squash)
		}
		// Landed, with something left over: in, and the checkout isn't clean.
		run("echo note > " + Q(wt+"/note"))
		if !landed("main", tip) {
			t.Errorf("squash=%v: a leftover file hides the landing", squash)
		}
		if run(Uncommitted(wt)) == "" || run(Uncommitted(home+"/gone")) != "" {
			t.Error("Uncommitted: wrong verdict")
		}
	}
}
