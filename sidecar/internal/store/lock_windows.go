//go:build windows

package store

import (
	"os"

	"golang.org/x/sys/windows"
)

// One byte far past the contents: a locked range can't be read by others.
func lock(f *os.File) error {
	return windows.LockFileEx(windows.Handle(f.Fd()), windows.LOCKFILE_EXCLUSIVE_LOCK, 0, 1, 0, &windows.Overlapped{Offset: 1 << 20})
}
