//go:build !windows

package sshserver

import (
	"bytes"
	"crypto/ed25519"
	"crypto/rand"
	"os"
	"testing"

	"golang.org/x/crypto/ssh"

	"github.com/rderaison/bromure/sidecar/internal/paths"
)

func testLine(t *testing.T, comment string) string {
	t.Helper()
	pub, _, _ := ed25519.GenerateKey(rand.Reader)
	k, err := ssh.NewPublicKey(pub)
	if err != nil {
		t.Fatal(err)
	}
	return publicLine(k, comment)
}

// A key file that can't be read (out of file descriptors) isn't a missing
// one: the host key every client pinned, and the enrolled keys, stay.
func TestUnreadableKeyFilesAreKept(t *testing.T) {
	if os.Getuid() == 0 {
		t.Skip("root reads any file")
	}
	paths.SetDataDirForTest(t.TempDir())
	if _, err := loadOrCreateHostKey(); err != nil {
		t.Fatal(err)
	}
	manual, managed := testLine(t, "laptop"), testLine(t, AccountKeyMarker+"a")
	if err := AddAuthorizedKey(manual); err != nil {
		t.Fatal(err)
	}
	files := []string{paths.HostKey(), paths.AuthorizedKeys()}
	var before [][]byte
	for _, f := range files {
		b, _ := os.ReadFile(f)
		before = append(before, b)
		if err := os.Chmod(f, 0); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := loadOrCreateHostKey(); err == nil {
		t.Error("made a host key over one it couldn't read")
	}
	if err := AddAuthorizedKey(testLine(t, "other")); err == nil {
		t.Error("added a key to a file it couldn't read")
	}
	if err := RemoveAuthorizedKey("1"); err == nil {
		t.Error("removed a key from a file it couldn't read")
	}
	SetManagedKeys(AccountKeyMarker, []string{managed})
	for i, f := range files {
		if err := os.Chmod(f, 0o600); err != nil {
			t.Fatal(err)
		}
		if b, _ := os.ReadFile(f); !bytes.Equal(b, before[i]) {
			t.Errorf("%s was replaced", f)
		}
	}
	SetManagedKeys(AccountKeyMarker, []string{managed})
	if n := len(ListAuthorizedKeys()); n != 2 {
		t.Errorf("%d keys after the next sync, want 2", n)
	}
}

// A file that can't be read any more turns key sign-in off: the running
// server mustn't keep the keys of devices taken off the account meanwhile.
func TestUnreadableKeysTurnKeySignInOff(t *testing.T) {
	if os.Getuid() == 0 {
		t.Skip("root reads any file")
	}
	e := setup(t, nil)
	key, line := newKey(t, AccountKeyMarker+"phone")
	SetManagedKeys(AccountKeyMarker, []string{line})
	signsIn := func() bool {
		c, err := e.dial(t, "tester", key)
		if err == nil {
			c.Close()
		}
		return err == nil
	}
	if !signsIn() {
		t.Fatal("the account's device can't sign in")
	}
	if err := os.Chmod(paths.AuthorizedKeys(), 0); err != nil {
		t.Fatal(err)
	}
	SetManagedKeys(AccountKeyMarker, nil) // the device left the account
	if signsIn() {
		t.Error("a key the server can't check still signs in")
	}
	if err := os.Chmod(paths.AuthorizedKeys(), 0o600); err != nil {
		t.Fatal(err)
	}
	// Back, though the account's keys are the ones already in the file.
	SetManagedKeys(AccountKeyMarker, []string{line})
	if !signsIn() {
		t.Error("the key isn't taken back once the file reads again")
	}
}
