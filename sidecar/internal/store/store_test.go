package store

import (
	"os"
	"path/filepath"
	"testing"
)

func TestDamagedFileIsKeptAside(t *testing.T) {
	p := filepath.Join(t.TempDir(), "s.json")
	f := &File{Path: p}
	if data, err := f.Read(); data != nil || err != nil {
		t.Fatalf("no file: %v %v", data, err)
	}
	os.WriteFile(p, []byte("[broken"), 0o600)
	f.Read()
	f.Damaged()
	for _, s := range []string{"[1]", "[2]"} {
		if err := f.Write([]byte(s)); err != nil {
			t.Fatal(err)
		}
	}
	kept, _ := filepath.Glob(p + ".unreadable-*")
	if len(kept) != 1 {
		t.Fatalf("kept %v", kept)
	}
	if b, _ := os.ReadFile(kept[0]); string(b) != "[broken" {
		t.Fatalf("aside holds %q", b)
	}
	if b, _ := os.ReadFile(p); string(b) != "[2]" {
		t.Fatalf("file holds %q", b)
	}
}

func TestFailedWriteKeepsTheFile(t *testing.T) {
	dir := t.TempDir()
	p := filepath.Join(dir, "s.json")
	os.WriteFile(p, []byte("good"), 0o600)
	// The rename can't happen onto a folder that isn't empty.
	busy := filepath.Join(dir, "busy")
	os.MkdirAll(filepath.Join(busy, "x"), 0o700)
	if WriteFile(busy, []byte("new"), 0o600) == nil {
		t.Fatal("wrote over a folder")
	}
	if WriteFile(filepath.Join(dir, "none", "s.json"), []byte("new"), 0o600) == nil {
		t.Fatal("wrote into no folder")
	}
	left, _ := filepath.Glob(filepath.Join(dir, "*.tmp"))
	if b, _ := os.ReadFile(p); string(b) != "good" || len(left) != 0 {
		t.Fatalf("file %q, left behind %v", b, left)
	}
}
