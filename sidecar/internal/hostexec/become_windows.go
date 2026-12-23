//go:build windows

package hostexec

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"os/signal"
)

// Become runs argv on this console in our place: Windows has no exec, so
// we stay behind it, deaf to its Ctrl-C, and end as it does.
func Become(argv, env []string) int {
	signal.Ignore(os.Interrupt)
	cmd := exec.Command(argv[0], argv[1:]...)
	cmd.Env = env
	cmd.Stdin, cmd.Stdout, cmd.Stderr = os.Stdin, os.Stdout, os.Stderr
	err := cmd.Run()
	var exit *exec.ExitError
	switch {
	case errors.As(err, &exit):
		return exit.ExitCode()
	case err != nil:
		fmt.Fprintf(os.Stderr, "%s: %v\n", argv[0], err)
		return 127
	}
	return 0
}
