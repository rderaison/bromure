// bromure-sidecar is Bromure Sidecar's console program: the daemon, the
// pane host, and the helpers agents and shells call.
//
//	serve                 the daemon (control.sock, SSH, P2P, machine links)
//	panehost              the long-lived pane host agents run in
//	attach <idx>          a terminal on a window (C-b d detaches)
//	ctl <verb> [json]     one control request, its JSON printed
//	claude [args…]        start Claude here as a hosted session and attach
//	__hook <state>        Claude Code's status hook
//	__run <muse|hermes> … start that agent here, our hooks and MCP servers added
//	__hook-muse, __hook-hermes  their status and transcript hooks
//	__mcp-hermes <name>   one of our MCP servers for all of Hermes's chats
//	hermes-cleanup        take our entries out of Hermes's settings
//	__mcp-delegation      the agents' delegation MCP server
//	__mcp-display         the agents' display MCP server
//	__tmux / __ps         the tmux and ps shims (also as tmux[.exe] / ps[.exe])
//	version
package main

import (
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"strings"

	"github.com/rderaison/bromure/sidecar/internal/agents"
	"github.com/rderaison/bromure/sidecar/internal/browser"
	"github.com/rderaison/bromure/sidecar/internal/delegation"
	"github.com/rderaison/bromure/sidecar/internal/display"
	"github.com/rderaison/bromure/sidecar/internal/hermes"
	"github.com/rderaison/bromure/sidecar/internal/hooks"
	"github.com/rderaison/bromure/sidecar/internal/logx"
	"github.com/rderaison/bromure/sidecar/internal/muse"
	"github.com/rderaison/bromure/sidecar/internal/panes"
	"github.com/rderaison/bromure/sidecar/internal/paths"
	"github.com/rderaison/bromure/sidecar/internal/shims"
)

// version is set by the build (-X main.version=…).
var version = "dev"

func main() { os.Exit(run(os.Args)) }

func run(args []string) int {
	invokedAs := strings.ToLower(strings.TrimSuffix(filepath.Base(args[0]), filepath.Ext(args[0])))
	switch invokedAs {
	case "tmux":
		return runTmux(args[1:])
	case "ps":
		return runPs(args[1:])
	case "python3", "python":
		logx.Quiet()
		return shims.RunPython(args[1:], os.Stdin, os.Stdout, os.Stderr)
	case "bromure-claude":
		return runClaude(args[1:])
	}
	if len(args) < 2 {
		usage()
		return 2
	}
	switch args[1] {
	case "serve":
		return serve(args[2:])
	case "panehost":
		return panes.RunHost()
	case "attach":
		if len(args) < 3 {
			fmt.Fprintln(os.Stderr, "usage: bromure-sidecar attach <window>")
			return 2
		}
		idx, err := strconv.Atoi(args[2])
		if err != nil {
			fmt.Fprintln(os.Stderr, "attach: window must be a number")
			return 2
		}
		passive := len(args) > 3 && args[3] == "--passive"
		return panes.RunAttach(idx, passive)
	case "ctl":
		return ctl(args[2:])
	case "claude":
		return runClaude(args[2:])
	case "__hook":
		state := "done"
		if len(args) > 2 {
			state = args[2]
		}
		return hooks.Run(state, os.Stdin)
	case "__run":
		return runAgent(args[2:])
	case "__hook-muse":
		ours(args[0])
		return muse.RunHook(args[2:], readAll())
	case "__hook-hermes":
		ours(args[0])
		return hermes.RunHook(readAll())
	case "__mcp-hermes":
		ours(args[0])
		if len(args) < 3 {
			return 2
		}
		return hermes.RunMCP(args[2])
	case "hermes-cleanup":
		return hermes.Cleanup()
	case "__mcp-delegation":
		ours(args[0])
		return delegation.RunShim()
	case "__mcp-browser":
		ours(args[0])
		return browser.RunShim()
	case "__mcp-display":
		ours(args[0])
		return display.Run()
	case "__tmux":
		return runTmux(args[2:])
	case "__ps":
		return runPs(args[2:])
	case "__login":
		if len(args) < 3 {
			return 2
		}
		return loginCheck(args[2])
	case "version", "--version", "-v":
		fmt.Println("bromure-sidecar " + version)
		return 0
	case "help", "--help", "-h":
		usage()
		return 0
	}
	usage()
	return 2
}

func usage() {
	fmt.Fprint(os.Stderr, `usage: bromure-sidecar <command>
  serve               run the daemon
  panehost            run the pane host
  attach <window>     a terminal on a window (C-b d detaches)
  ctl <verb> [json]   one control request (status, signin, servers, …)
  claude [args…]      start Claude here as a hosted session and attach
  hermes-cleanup      take Bromure's hooks and tools out of Hermes's settings
  version
`)
}

// ours: a helper that an agent starts may get a filtered environment.
// The program is in the data folder it belongs to (hostexec.StableExecutable).
func ours(program string) {
	logx.Quiet()
	if bin := filepath.Dir(program); filepath.IsAbs(program) && filepath.Base(bin) == filepath.Base(paths.BinDir()) && os.Getenv("BROMURE_SIDECAR_DATA") == "" {
		paths.UseDataDir(filepath.Dir(bin))
	}
}

func readAll() []byte {
	data, _ := io.ReadAll(io.LimitReader(os.Stdin, 8<<20))
	return data
}

func runAgent(args []string) int {
	if len(args) == 0 {
		return 2
	}
	argv := agents.Command(args[0])
	if argv == nil {
		fmt.Fprintln(os.Stderr, args[0]+": not installed")
		return 127
	}
	switch args[0] {
	case "muse":
		return muse.Run(argv, args[1:])
	case "hermes":
		return hermes.Run(argv, args[1:])
	}
	return 2
}

func runTmux(args []string) int {
	logx.Quiet()
	c, err := panes.Connect()
	if err != nil {
		// tmux's own words when there is no server.
		fmt.Fprintf(os.Stderr, "no server running on %s\n", "bromure")
		return 1
	}
	defer c.Close()
	return shims.RunTmux(c, args, os.Stdin, os.Stdout, os.Stderr)
}

func runPs(args []string) int {
	logx.Quiet()
	c, err := panes.Connect()
	if err != nil {
		return shims.RunPs(nil, args, os.Stdout, os.Stderr)
	}
	defer c.Close()
	return shims.RunPs(c, args, os.Stdout, os.Stderr)
}
