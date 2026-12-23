//go:build !windows

package hostexec

import (
	"fmt"
	"os"
	"syscall"
)

// Become replaces this process with argv.
func Become(argv, env []string) int {
	err := syscall.Exec(argv[0], argv, env)
	fmt.Fprintf(os.Stderr, "%s: %v\n", argv[0], err)
	return 127
}
