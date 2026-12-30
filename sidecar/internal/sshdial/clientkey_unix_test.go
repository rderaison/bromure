//go:build !windows

package sshdial

import (
	"bytes"
	"os"
	"testing"

	"github.com/rderaison/bromure/sidecar/internal/paths"
)

func forgetClientKey() {
	keyMu.Lock()
	cachedKey, cachedAt = nil, ""
	keyMu.Unlock()
}

// A client key that can't be read (out of file descriptors) dials with no
// key; it isn't replaced with one no server has authorized.
func TestUnreadableClientKeyIsKept(t *testing.T) {
	if os.Getuid() == 0 {
		t.Skip("root reads any file")
	}
	setup(t)
	k, err := ClientKey()
	if err != nil {
		t.Fatal(err)
	}
	p := paths.ClientKey()
	if err := os.Chmod(p, 0); err != nil {
		t.Fatal(err)
	}
	if again, err := ClientKey(); err != nil || !again.Equal(k) {
		t.Errorf("a key already loaded was read again: %v", err)
	}
	forgetClientKey()
	if _, err := ClientKey(); err == nil {
		t.Error("made a key over one it couldn't read")
	}
	if err := os.Chmod(p, 0o600); err != nil {
		t.Fatal(err)
	}
	if b, _ := os.ReadFile(p); !bytes.Equal(b, k.Seed()) {
		t.Error("the key file was replaced")
	}
	if again, err := ClientKey(); err != nil || !again.Equal(k) {
		t.Errorf("not the same key once readable: %v", err)
	}
}
