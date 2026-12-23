package hermes

import (
	"bufio"
	"io"
	"os"
	"os/exec"
	"strconv"
	"sync"

	"github.com/rderaison/bromure/sidecar/internal/hostexec"
	"github.com/rderaison/bromure/sidecar/internal/logx"
	"github.com/rderaison/bromure/sidecar/internal/paths"
)

// helloID is our `initialize` to a server started later: its answer is ours
// alone.
const helloID = "bromure-hello"

// child is one of our servers, for one tab.
type child interface {
	send(line []byte)
	running() bool
	stop()
}

// RunMCP is `bromure-sidecar __mcp-hermes <delegation|display|browser>`: one
// of our MCP servers for Hermes, whose gateway starts it once for every
// chat. Our servers know their session from their window, so this runs one
// of them per tab and hands each call to the right one, by the tab our hook
// wrote into it (Tagged). A call with none goes to one that belongs to no
// tab.
func RunMCP(name string) int {
	known := false
	for _, s := range Servers {
		known = known || s == name
	}
	if !known {
		return 2
	}
	logx.Quiet()
	m := &mux{out: os.Stdout, start: func(tab *Tab, line func([]byte)) child { return startChild(name, tab, line) },
		live: func(t Tab) bool { return alive(t, procTable()) }}
	return m.run(os.Stdin)
}

type mux struct {
	mu    sync.Mutex
	out   io.Writer
	start func(tab *Tab, line func([]byte)) child
	live  func(Tab) bool
	hello map[string]any
}

func (m *mux) write(line []byte) {
	m.mu.Lock()
	defer m.mu.Unlock()
	_, _ = m.out.Write(append(append([]byte{}, line...), '\n'))
}

func (m *mux) open(tab *Tab) child {
	c := m.start(tab, func(line []byte) {
		if tab != nil && decode(line)["id"] == helloID {
			return
		}
		m.write(line)
	})
	if c != nil && tab != nil && m.hello != nil {
		h := map[string]any{}
		for k, v := range m.hello {
			h[k] = v
		}
		h["id"] = helloID
		c.send([]byte(encode(h)))
		c.send([]byte(`{"jsonrpc":"2.0","method":"notifications/initialized"}`))
	}
	return c
}

func (m *mux) run(in io.Reader) int {
	base := m.open(nil)
	if base == nil {
		return 1
	}
	defer base.stop()
	servers := map[Tab]child{}
	defer func() {
		for _, s := range servers {
			s.stop()
		}
	}()
	r := bufio.NewReader(in)
	for {
		raw, err := r.ReadBytes('\n')
		if len(raw) > 0 {
			tab, ok, line := Untagged(trimEOL(raw))
			if !ok {
				base.send(line)
				switch msg := decode(line); msg["method"] {
				case "initialize":
					m.hello = msg
				case "notifications/cancelled": // may be any tab's
					for _, s := range servers {
						s.send(line)
					}
				}
			} else {
				if s := servers[tab]; s == nil || !s.running() {
					for t, s := range servers { // the tabs that closed since
						if !m.live(t) {
							s.stop()
							delete(servers, t)
						}
					}
					delete(servers, tab)
					if s := m.open(&tab); s != nil {
						servers[tab] = s
					}
				}
				if s := servers[tab]; s != nil {
					s.send(line)
				} else if id := decode(line)["id"]; id != nil {
					m.write([]byte(encode(map[string]any{"jsonrpc": "2.0", "id": id, "error": map[string]any{
						"code": -32000, "message": "Bromure Sidecar couldn't start this tool. Try again."}})))
				}
			}
		}
		if err != nil {
			return 0
		}
	}
}

func trimEOL(b []byte) []byte {
	for len(b) > 0 && (b[len(b)-1] == '\n' || b[len(b)-1] == '\r') {
		b = b[:len(b)-1]
	}
	return b
}

type process struct {
	in   io.WriteCloser
	done chan struct{}
}

func (p *process) send(line []byte) { _, _ = p.in.Write(append(append([]byte{}, line...), '\n')) }
func (p *process) stop()            { _ = p.in.Close() }
func (p *process) running() bool {
	select {
	case <-p.done:
		return false
	default:
		return true
	}
}

func startChild(name string, tab *Tab, line func([]byte)) child {
	cmd := hostexec.Hidden(exec.Command(paths.Executable(), "__mcp-"+name))
	// The gateway's own are the tab that happened to start it.
	env := hostexec.EnvDel(hostexec.EnvDel(os.Environ(), "BROMURE_WINDOW"), "TMUX_PANE")
	if tab != nil {
		env = hostexec.EnvSet(env, "BROMURE_WINDOW", strconv.Itoa(tab.Window))
	}
	cmd.Env = env
	in, err := cmd.StdinPipe()
	if err != nil {
		return nil
	}
	out, err := cmd.StdoutPipe()
	if err != nil || cmd.Start() != nil {
		return nil
	}
	p := &process{in: in, done: make(chan struct{})}
	go func() {
		r := bufio.NewReader(out)
		for {
			l, err := r.ReadBytes('\n')
			if l = trimEOL(l); len(l) > 0 {
				line(l)
			}
			if err != nil {
				break
			}
		}
		_ = cmd.Wait()
		close(p.done)
	}()
	return p
}
