//go:build !windows

package panes

import (
	"os/exec"
	"syscall"
)

// spawnHost starts `exe panehost` in its own session (setsid), stdio on
// /dev/null, so it outlives the daemon and its terminal.
func spawnHost(exe string) error {
	cmd := exec.Command(exe, "panehost")
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	if err := cmd.Start(); err != nil {
		return err
	}
	return cmd.Process.Release()
}
