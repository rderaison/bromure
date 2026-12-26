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

// An upload: pieces at their place (one sent again lands on itself), then
// the finished file takes the destination's name.
func TestUploadPieces(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("paths")
	}
	d := t.TempDir()
	tmp, dest := filepath.Join(d, ".part"), filepath.Join(d, "f")
	write := func(data string, extra map[string]any) map[string]any {
		op := map[string]any{"op": "write", "path": tmp, "data": base64.StdEncoding.EncodeToString([]byte(data))}
		for k, v := range extra {
			op[k] = v
		}
		return FileOp(op)
	}
	if r := write("late", map[string]any{"append": true, "offset": 0.0}); r["error"] == nil {
		t.Fatal("a late piece made the file")
	}
	if r := write("abc", map[string]any{"append": false, "staged": true}); r["size"] != 3 {
		t.Fatal(r)
	}
	for range 2 {
		if r := write("def", map[string]any{"append": true, "offset": 3.0}); r["size"] != int64(6) {
			t.Fatal(r)
		}
	}
	if r := write("x", map[string]any{"append": true, "offset": 9.0}); r["error"] == nil {
		t.Fatal("a hole was written")
	}
	os.WriteFile(dest, []byte("old"), 0o600)
	if r := FileOp(map[string]any{"op": "rename", "path": tmp, "dest": dest}); r["error"] != nil {
		t.Fatal(r)
	}
	if b, _ := os.ReadFile(dest); string(b) != "abcdef" {
		t.Fatalf("%q", b)
	}
	if r := FileOp(map[string]any{"op": "rename", "path": tmp, "dest": dest}); r["error"] == nil {
		t.Fatal("renamed nothing")
	}
	if r := FileOp(map[string]any{"op": "space", "path": d}); r["free"].(int64) <= 0 {
		t.Fatal(r)
	}
}
