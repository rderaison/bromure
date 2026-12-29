package worktrees

import (
	"strings"
	"testing"
)

func TestIsBranchSlug(t *testing.T) {
	for _, s := range []string{"a", "nightly-2026-12-29", "0", strings.Repeat("a", 128)} {
		if !IsBranchSlug(s) {
			t.Errorf("%q refused", s)
		}
	}
	for _, s := range []string{"", "-a", "a-", "a--b", "A", "a/b", "../x", "é", "a b", "a.lock", strings.Repeat("a", 129)} {
		if IsBranchSlug(s) {
			t.Errorf("%q taken", s)
		}
	}
}
