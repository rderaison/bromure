// Package ownership is one live owner of a socket's pathname, across
// processes (SocketOwnership.swift). An instance holds an exclusive lock for
// its whole life, taken before it looks and kept while it serves; a socket
// path is only removed when nothing answers on it. The kernel drops the lock
// when the process ends, crash or not.
package ownership

import (
	"fmt"
	"net"
	"os"
	"time"
)

var claimed []func()

// Claim takes the lock at path for the rest of this process's life. While
// another process holds it, it is tried again until wait is over or live
// says that process is serving; false then. (A Sidecar that is quitting
// closes its socket a moment before it lets go of the lock.)
func Claim(path string, wait time.Duration, live func() bool) bool {
	for deadline := time.Now().Add(wait); ; time.Sleep(50 * time.Millisecond) {
		if unlock, err := Lock(path); err == nil {
			// Never called: it keeps the file reachable, which would close
			// itself (and unlock) once collected.
			claimed = append(claimed, unlock)
			return true
		}
		if live() || !time.Now().Before(deadline) {
			return false
		}
	}
}

// IsLive: something accepts connections at path now.
func IsLive(path string) bool {
	c, err := net.DialTimeout("unix", path, 3*time.Second)
	if err != nil {
		return false
	}
	c.Close()
	return true
}

// ClearStale clears path for a new listener: it removes a socket nobody
// answers on (a previous run's), never a live one, which is an error.
func ClearStale(path string) error {
	if IsLive(path) {
		return fmt.Errorf("another instance is listening on %s", path)
	}
	_ = os.Remove(path)
	return nil
}
