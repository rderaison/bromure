package ownership

import (
	"net"
	"path/filepath"
	"testing"
	"time"
)

func TestClearStaleNeverTakesALiveSocket(t *testing.T) {
	p := filepath.Join(t.TempDir(), "s.sock")
	l, err := net.Listen("unix", p)
	if err != nil {
		t.Fatal(err)
	}
	if ClearStale(p) == nil {
		t.Fatal("a live socket was cleared")
	}
	if !IsLive(p) {
		t.Fatal("the live socket is gone")
	}
	// A previous run's: the file stays, nobody answers.
	if u, ok := l.(*net.UnixListener); ok {
		u.SetUnlinkOnClose(false)
	}
	l.Close()
	if err := ClearStale(p); err != nil {
		t.Fatal(err)
	}
	l, err = net.Listen("unix", p)
	if err != nil {
		t.Fatalf("the stale socket stayed: %v", err)
	}
	l.Close()
}

func TestClaim(t *testing.T) {
	p := filepath.Join(t.TempDir(), "instance.lock")
	unlock, err := Lock(p)
	if err != nil {
		t.Fatal(err)
	}
	if Claim(p, time.Minute, func() bool { return true }) {
		t.Fatal("claimed over a serving instance")
	}
	if Claim(p, 100*time.Millisecond, func() bool { return false }) {
		t.Fatal("claimed a held lock")
	}
	// One that is quitting: its socket is closed, the lock follows.
	time.AfterFunc(200*time.Millisecond, unlock)
	if !Claim(p, 10*time.Second, func() bool { return false }) {
		t.Fatal("not claimed once let go")
	}
	if _, err := Lock(p); err == nil {
		t.Fatal("a claimed lock was given again")
	}
}
