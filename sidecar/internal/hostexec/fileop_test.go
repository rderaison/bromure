package hostexec

import (
	"encoding/base64"
	"os"
	"path/filepath"
	"runtime"
	"testing"
	"time"
)

func TestWriteRefusesWhatItCantDecode(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("paths")
	}
	p := filepath.Join(t.TempDir(), "f")
	write := func(data string, more bool) map[string]any {
		return FileOp(map[string]any{"op": "write", "path": p, "data": data, "append": more})
	}
	b64 := base64.StdEncoding.EncodeToString
	if r := write(b64([]byte("ab")), true); r["error"] != nil {
		t.Fatal(r)
	}
	write(b64([]byte("cd")), true)
	if r := write("%%%", false); r["error"] == nil {
		t.Fatal("wrote data it couldn't decode")
	}
	if b, _ := os.ReadFile(p); string(b) != "abcd" {
		t.Fatalf("file holds %q", b)
	}
	os.Chmod(p, 0o400)
	if r := write(b64([]byte("ef")), true); r["error"] == nil && os.Getuid() != 0 {
		t.Fatal("an append that couldn't open the file said ok")
	}
}

// A grandchild that left our group keeps the pipe: the result still comes,
// and nothing races on what was read (-race).
func TestTimeoutWithTheOutputHeldOpen(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("bash")
	}
	start := time.Now()
	r := RunProc(ProcSpec{Path: "/bin/bash", Args: []string{"-c",
		"echo first; set -m; (for i in 1 2 3 4 5 6 7 8 9 10 11 12; do echo x; sleep 0.5; done) & wait"},
		Env: []string{"PATH=/usr/bin:/bin"}, Timeout: time.Second})
	if !r.TimedOut || time.Since(start) > 5*time.Second || len(r.Stdout) < 6 || r.Stdout[:6] != "first\n" {
		t.Fatalf("%v after %v", r, time.Since(start))
	}
}
