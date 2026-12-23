package settings

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/rderaison/bromure/sidecar/internal/logx"
	"github.com/rderaison/bromure/sidecar/internal/paths"
)

func TestBrokenFileIsKeptAside(t *testing.T) {
	was := paths.DataDir()
	paths.SetDataDirForTest(t.TempDir())
	ResetForTest()
	t.Cleanup(func() { logx.ResetForTest(); paths.SetDataDirForTest(was); ResetForTest() })
	p := paths.SettingsFile()
	os.WriteFile(p, []byte(`{"sshPort": 2224,`), 0o600)
	if err := Set(MachineName, "pc"); err != nil {
		t.Fatal(err)
	}
	kept, _ := filepath.Glob(p + ".unreadable-*")
	if len(kept) != 1 {
		t.Fatalf("kept %v", kept)
	}
	if String(MachineName, "") != "pc" {
		t.Fatal("not saved")
	}
}

func TestUnreadableFileIsNotReplaced(t *testing.T) {
	was := paths.DataDir()
	paths.SetDataDirForTest(t.TempDir())
	ResetForTest()
	t.Cleanup(func() { paths.SetDataDirForTest(was); ResetForTest() })
	// A folder in its place can't be read as a file.
	os.MkdirAll(paths.SettingsFile(), 0o700)
	if Set(MachineName, "pc") == nil {
		t.Fatal("settings that couldn't be read were overwritten")
	}
}
