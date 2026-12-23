package sessions

import (
	"os"
	"path/filepath"
	"reflect"
	"runtime"
	"strings"
	"testing"

	"github.com/rderaison/bromure/sidecar/internal/hostexec"
	"github.com/rderaison/bromure/sidecar/internal/paths"
	"github.com/rderaison/bromure/sidecar/internal/settings"
)

// Muse and Hermes start through `__run`, resume by id, and take their
// approvals and first message their own way.
func TestLaunchMuseAndHermes(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("stand-in agents are shell scripts")
	}
	dir := t.TempDir()
	t.Setenv("PATH", dir)
	t.Setenv("HOME", dir)
	paths.SetDataDirForTest(filepath.Join(dir, "data"))
	_ = os.MkdirAll(paths.DataDir(), 0o700)
	for _, n := range []string{"muse", "hermes"} {
		if err := os.WriteFile(filepath.Join(dir, n), []byte("#!/bin/sh\n"), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	last, id, msg := "", "abc-1", "-v is odd"
	for _, c := range []struct {
		tool, level     string
		message, resume *string
		want            string
	}{
		{"muse", "ask", nil, nil, "muse"},
		{"muse", "auto", &msg, nil, "muse --disable-approval '-v is odd'"},
		{"muse", "full", nil, &id, "muse resume abc-1 --yolo"},
		{"muse", "ask", nil, &last, "muse resume --last"},
		{"hermes", "ask", &msg, nil, "hermes chat '--query=-v is odd'"},
		{"hermes", "full", &msg, &id, "hermes chat --resume abc-1 --yolo '--query=-v is odd'"},
		{"hermes", "ask", nil, &last, "hermes chat --in . --resume latest"},
	} {
		if err := settings.Set(settings.ApprovalPrefix+c.tool, c.level); err != nil {
			t.Fatal(err)
		}
		ls, err := Launch(c.tool, c.message, c.resume, "", nil)
		if err != nil {
			t.Fatal(err)
		}
		var words []string
		for _, w := range append([]string{hostexec.StableExecutable(), "__run"}, splitQuoted(c.want)...) {
			words = append(words, shQuote(w))
		}
		if got := ls.Argv[len(ls.Argv)-1]; !strings.HasPrefix(got, strings.Join(words, " ")+"; exec ") {
			t.Errorf("%s: %s", c.want, got)
		}
	}
	if !reflect.DeepEqual(ApprovalLevels("hermes"), []string{"ask", "full"}) || SetApprovals("hermes", "auto") == nil {
		t.Error("Hermes has no middle mode")
	}
}

func splitQuoted(s string) (out []string) {
	for i, part := range strings.Split(s, "'") {
		if i%2 == 1 {
			out = append(out, part)
		} else {
			out = append(out, strings.Fields(part)...)
		}
	}
	return out
}
