//go:build !windows

package hostexec

import (
	"bytes"
	"encoding/base64"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"

	"golang.org/x/sys/unix"
)

func op(t *testing.T, spec map[string]any) string {
	t.Helper()
	r := FileOp(spec)
	msg, _ := r["error"].(string)
	return msg
}

func b64(s string) string { return base64.StdEncoding.EncodeToString([]byte(s)) }

// upload is a client's: a staged first piece, an append, the rename.
func upload(t *testing.T, dest, a, b string) string {
	t.Helper()
	tmp := filepath.Join(filepath.Dir(dest), ".bromure-test.part")
	if e := op(t, map[string]any{"op": "write", "path": tmp, "data": b64(a), "append": false, "staged": true}); e != "" {
		return e
	}
	if st, _ := os.Stat(tmp); st.Mode().Perm() != 0o600 {
		t.Errorf("the staging file is %v while it fills", st.Mode())
	}
	if e := op(t, map[string]any{"op": "write", "path": tmp, "data": b64(b), "append": true}); e != "" {
		return e
	}
	return op(t, map[string]any{"op": "rename", "path": tmp, "dest": dest})
}

func want(t *testing.T, p, data string, mode os.FileMode) {
	t.Helper()
	got, err := os.ReadFile(p)
	if err != nil || string(got) != data {
		t.Fatalf("%s holds %q (%v), want %q", p, got, err, data)
	}
	if st, _ := os.Stat(p); st.Mode().Perm() != mode {
		t.Errorf("%s: mode %v, want %v", p, st.Mode().Perm(), mode)
	}
}

func noLeftovers(t *testing.T, dir string) {
	t.Helper()
	items, _ := os.ReadDir(dir)
	for _, it := range items {
		if strings.HasPrefix(it.Name(), ".bromure-") {
			t.Errorf("left behind: %s", it.Name())
		}
	}
}

func TestUploadNewFileHasAPlainWritesMode(t *testing.T) {
	old := syscall.Umask(0o027)
	defer syscall.Umask(old)
	dir := t.TempDir()
	p := filepath.Join(dir, "new.txt")
	if e := upload(t, p, "one ", "two"); e != "" {
		t.Fatal(e)
	}
	want(t, p, "one two", 0o640)
	noLeftovers(t, dir)
}

func TestUploadKeepsAnExistingFilesMetadata(t *testing.T) {
	dir := t.TempDir()
	p := filepath.Join(dir, "run.sh")
	os.WriteFile(p, []byte("a much longer old body"), 0o600)
	os.Chmod(p, 0o751)
	xattrs := unix.Setxattr(p, "user.bromure", []byte("kept"), 0) == nil
	if e := upload(t, p, "new ", "body"); e != "" {
		t.Fatal(e)
	}
	want(t, p, "new body", 0o751)
	if xattrs {
		if v, err := xattr(p, "user.bromure"); err != nil || string(v) != "kept" {
			t.Errorf("extended attribute: %q %v", v, err)
		}
	}
	noLeftovers(t, dir)
}

func TestUploadKeepsHardLinksAndSetID(t *testing.T) {
	dir := t.TempDir()
	p, other := filepath.Join(dir, "a"), filepath.Join(dir, "b")
	os.WriteFile(p, []byte("a much longer old body"), 0o755)
	if err := os.Link(p, other); err != nil {
		t.Skip(err)
	}
	if err := unix.Chmod(p, 0o4755); err != nil {
		t.Skip(err)
	}
	if e := upload(t, p, "new ", "body"); e != "" {
		t.Fatal(e)
	}
	want(t, other, "new body", 0o755)
	if st, _ := os.Stat(p); st.Mode()&os.ModeSetuid == 0 {
		t.Error("the set-user-ID bit was lost")
	}
	noLeftovers(t, dir)
	// A plain write keeps it too.
	if e := op(t, map[string]any{"op": "write", "path": p, "data": b64("x")}); e != "" {
		t.Fatal(e)
	}
	if st, _ := os.Stat(p); st.Mode()&os.ModeSetuid == 0 || st.Size() != 1 {
		t.Errorf("after a plain write: %v, %d bytes", st.Mode(), st.Size())
	}
}

func TestUploadThroughASymlink(t *testing.T) {
	dir, there := t.TempDir(), t.TempDir()
	for _, exists := range []bool{true, false} {
		target := filepath.Join(there, map[bool]string{true: "old", false: "dangling"}[exists])
		if exists {
			os.WriteFile(target, []byte("old"), 0o644)
		}
		link := filepath.Join(dir, filepath.Base(target))
		os.Symlink(target, link)
		if e := upload(t, link, "through", ""); e != "" {
			t.Fatal(e)
		}
		if got, _ := os.ReadFile(target); string(got) != "through" {
			t.Errorf("target holds %q", got)
		}
		if st, _ := os.Lstat(link); st.Mode()&os.ModeSymlink == 0 {
			t.Error("the link was replaced")
		}
	}
	noLeftovers(t, dir)
	noLeftovers(t, there)
}

// A symlink's target on another filesystem: staged again over there.
func TestUploadAcrossFilesystems(t *testing.T) {
	dir := t.TempDir()
	there, err := os.MkdirTemp("/dev/shm", "bromure-test")
	if err != nil {
		t.Skip(err)
	}
	defer os.RemoveAll(there)
	var a, b unix.Stat_t
	if unix.Stat(dir, &a) != nil || unix.Stat(there, &b) != nil || a.Dev == b.Dev {
		t.Skip("one filesystem")
	}
	target := filepath.Join(there, "f")
	os.WriteFile(target, []byte("old"), 0o600)
	os.Chmod(target, 0o640)
	link := filepath.Join(dir, "f")
	os.Symlink(target, link)
	if e := upload(t, link, "across", ""); e != "" {
		t.Fatal(e)
	}
	want(t, target, "across", 0o640)
	noLeftovers(t, dir)
	noLeftovers(t, there)
}

// The client writes a file directly only when told, in strerror's own words,
// that none can be made beside it (FolderUpload.refusedByFilesystem).
func TestRefusalIsStrerrorsText(t *testing.T) {
	if os.Getuid() == 0 {
		t.Skip("root is never refused")
	}
	dir := t.TempDir()
	p := filepath.Join(dir, "shared.txt")
	os.WriteFile(p, []byte("old"), 0o644)
	os.Chmod(dir, 0o500)
	defer os.Chmod(dir, 0o700)
	if e := upload(t, p, "new", ""); !strings.EqualFold(e, "permission denied") {
		t.Fatalf("refusal reads %q", e)
	}
	if e := op(t, map[string]any{"op": "write", "path": p, "data": b64("new")}); e != "" {
		t.Fatal(e)
	}
	want(t, p, "new", 0o644)
}

func TestStagedWriteIsNeverThroughALink(t *testing.T) {
	dir := t.TempDir()
	victim, link := filepath.Join(dir, "victim"), filepath.Join(dir, "l")
	os.WriteFile(victim, []byte("safe"), 0o644)
	os.Symlink(victim, link)
	if e := op(t, map[string]any{"op": "write", "path": link, "data": b64("x"), "staged": true}); e == "" {
		t.Error("written through a planted link")
	}
	want(t, victim, "safe", 0o644)
	// Nor onto one that appears where a new file is created.
	staged := filepath.Join(dir, "staged")
	os.WriteFile(staged, []byte("new"), 0o600)
	if err := writeInPlace(staged, link, false, true); err == nil || !strings.Contains(err.Error(), "not written through") {
		t.Errorf("planted link: %v", err)
	}
	want(t, victim, "safe", 0o644)
}

func TestRenameNoReplace(t *testing.T) {
	dir := t.TempDir()
	a, b := filepath.Join(dir, "a"), filepath.Join(dir, "b")
	os.WriteFile(a, []byte("a"), 0o600)
	os.WriteFile(b, []byte("b"), 0o600)
	if err := renameNoReplace(a, b); !os.IsExist(err) {
		t.Fatalf("over an existing file: %v", err)
	}
	if got, _ := os.ReadFile(b); !bytes.Equal(got, []byte("b")) {
		t.Error("replaced")
	}
	if err := renameNoReplace(a, filepath.Join(dir, "c")); err != nil {
		t.Fatal(err)
	}
}

func TestRenameRefusals(t *testing.T) {
	dir := t.TempDir()
	p := filepath.Join(dir, "s")
	os.WriteFile(p, []byte("x"), 0o600)
	if e := op(t, map[string]any{"op": "rename", "path": p, "dest": dir}); !strings.HasSuffix(e, "is a folder") {
		t.Errorf("onto a folder: %q", e)
	}
	if e := op(t, map[string]any{"op": "rename", "path": p, "dest": "rel"}); e != "dest must be absolute" {
		t.Errorf("relative: %q", e)
	}
}
