//go:build !windows

package settings

import (
	"os"
	"testing"
	"time"

	"github.com/rderaison/bromure/sidecar/internal/paths"
)

// A settings file that can't be read (out of file descriptors) isn't an
// empty one: a change made then must not save itself over all the others.
func TestUnreadableFileIsNotOverwritten(t *testing.T) {
	if os.Getuid() == 0 {
		t.Skip("root reads any file")
	}
	paths.SetDataDirForTest(t.TempDir())
	mu.Lock()
	values, mtime = nil, time.Time{}
	mu.Unlock()
	if err := Set(MachineName, "studio"); err != nil {
		t.Fatal(err)
	}
	p := paths.SettingsFile()
	// Another process rewrote it, so the next access reads it again.
	if err := os.Chtimes(p, time.Now(), time.Now().Add(time.Hour)); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(p, 0); err != nil {
		t.Fatal(err)
	}
	if String(MachineName, "") != "studio" {
		t.Error("what was known was forgotten")
	}
	if err := Set(SSHPort, 2300); err == nil {
		t.Error("saved over a file it couldn't read")
	}
	if err := os.Chmod(p, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := Set(SSHPort, 2300); err != nil {
		t.Fatal(err)
	}
	if String(MachineName, "") != "studio" || Has(SSHPort) == false {
		t.Error("a setting was lost")
	}
}
