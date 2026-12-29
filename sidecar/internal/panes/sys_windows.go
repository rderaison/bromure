//go:build windows

package panes

import (
	"errors"
	"os/exec"
	"syscall"

	"golang.org/x/sys/windows"
)

// spawnHost starts `exe panehost` with no console, in its own process
// group, out of the caller's job when the job allows it (so closing the
// daemon's terminal or job never takes the agents with it).
func spawnHost(exe string) error {
	base := uint32(windows.DETACHED_PROCESS | windows.CREATE_NEW_PROCESS_GROUP)
	for _, flags := range []uint32{base | windows.CREATE_BREAKAWAY_FROM_JOB, base} {
		cmd := exec.Command(exe, "panehost")
		cmd.SysProcAttr = &syscall.SysProcAttr{CreationFlags: flags, HideWindow: true}
		err := cmd.Start()
		if err == nil {
			return cmd.Process.Release()
		}
		// A job without JOB_OBJECT_LIMIT_BREAKAWAY_OK refuses breakaway.
		if !errors.Is(err, windows.ERROR_ACCESS_DENIED) {
			return err
		}
	}
	return errors.New("access denied")
}
