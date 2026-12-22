package worktrees

import "testing"

// Discarding wt/login took wt/login-2's checkout, listed first.
func TestCheckoutOfTheBranchItself(t *testing.T) {
	list := "worktree /r\nHEAD 1\nbranch refs/heads/main\n\n" +
		"worktree /w/login-2\nHEAD 2\nbranch refs/heads/wt/login-2\n\n" +
		"worktree /w/login\nHEAD 3\nbranch refs/heads/wt/login\n\n" +
		"worktree /w/loose\nHEAD 4\ndetached\n"
	for branch, want := range map[string]string{"wt/login": "/w/login", "wt/login-2": "/w/login-2", "wt/log": "", "main": "/r"} {
		if got := checkoutOf(list, branch); got != want {
			t.Errorf("%s: %q, want %q", branch, got, want)
		}
	}
}
