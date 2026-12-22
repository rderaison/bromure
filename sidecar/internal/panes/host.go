package panes

import (
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/rderaison/bromure/sidecar/internal/logx"
	"github.com/rderaison/bromure/sidecar/internal/paths"
	"github.com/rderaison/bromure/sidecar/internal/pty"
)

// DefaultHistory is each window's scrollback, in lines.
const DefaultHistory = 10000

const (
	defaultCols = 200
	defaultRows = 50
	// maxClientQueue: a client this far behind is resynchronised with a
	// fresh repaint instead of buffering more.
	maxClientQueue = 8 << 20
	maxInputQueue  = 32 << 20
)

// Host is the in-process pane host (what `bromure-sidecar panehost`
// serves). The zero value is not usable; use NewHost.
type Host struct {
	mu       sync.Mutex
	windows  map[int]*window
	nextWin  int
	nextPane int
	nextCli  int
	active   int
	buffers  map[string][]byte
	bufOrder []string
	histMax  int
	closed   bool
}

var _ Client = (*Host)(nil)

// NewHost makes an empty pane host.
func NewHost() *Host {
	return &Host{windows: map[int]*window{}, active: -1, buffers: map[string][]byte{}, histMax: DefaultHistory}
}

type window struct {
	h          *Host
	index      int
	id, pane   int
	name       string
	launchCwd  string
	argv0      string
	hidden     bool
	keepOnExit bool
	proc       *pty.Process
	pumpDone   chan struct{}
	exited     chan struct{}

	in *inputQueue

	mu       sync.Mutex // everything below (lock order: Host.mu, then this)
	t        *term
	options  map[string]string
	clients  []*client
	cols     int
	rows     int
	manual   bool // resize-window: clients no longer size it
	alive    bool
	exitCode int
	killed   bool
}

func (h *Host) lookup(index int) (*window, error) {
	h.mu.Lock()
	defer h.mu.Unlock()
	w := h.windows[index]
	if w == nil {
		return nil, fmt.Errorf("%w: %d", ErrNoWindow, index)
	}
	return w, nil
}

// NewWindow starts a program in a new window at the lowest free index.
func (h *Host) NewWindow(req NewWindowRequest) (Window, error) {
	cols, rows := req.Cols, req.Rows
	if cols <= 0 {
		cols = defaultCols
	}
	if rows <= 0 {
		rows = defaultRows
	}
	h.mu.Lock()
	if h.closed {
		h.mu.Unlock()
		return Window{}, fmt.Errorf("pane host is shutting down")
	}
	idx := 0
	for h.windows[idx] != nil {
		idx++
	}
	pane := h.nextPane
	env := windowEnv(req.Env, idx, pane)
	proc, err := pty.Start(pty.Spec{Argv: req.Argv, Cmdline: req.Cmdline, Env: env, Dir: req.Cwd, Cols: cols, Rows: rows})
	if err != nil {
		h.mu.Unlock()
		return Window{}, err
	}
	w := &window{
		h: h, index: idx, id: h.nextWin, pane: pane, name: req.Name, launchCwd: req.Cwd,
		hidden: req.Hidden, keepOnExit: req.KeepOnExit, proc: proc,
		pumpDone: make(chan struct{}), exited: make(chan struct{}),
		t: newTerm(cols, rows, h.histMax), options: map[string]string{},
		cols: cols, rows: rows, alive: true,
	}
	if len(req.Argv) > 0 {
		w.argv0 = req.Argv[0]
	} else {
		w.argv0 = firstWord(req.Cmdline)
	}
	if w.name == "" {
		w.name = exeBase(w.argv0)
	}
	for k, v := range req.Options {
		w.options[k] = v
	}
	w.in = newInputQueue(proc)
	h.nextWin++
	h.nextPane++
	h.windows[idx] = w
	if h.active < 0 || h.windows[h.active] == nil {
		h.active = idx
	}
	go w.pump()
	go w.waiter()
	desc := h.describeLocked(w, nil)
	h.mu.Unlock()
	logx.Printf("panes: window %d (@%d %%%d) started pid %d: %s", idx, w.id, w.pane, proc.Pid(), w.name)
	return desc, nil
}

// windowEnv is req.Env plus what every window gets.
func windowEnv(env []string, idx, pane int) []string {
	if env == nil {
		env = os.Environ()
	}
	fold := runtime.GOOS == "windows"
	sidecar := ""
	hasTerm := false
	out := make([]string, 0, len(env)+5)
	for _, kv := range env {
		k, v, ok := strings.Cut(kv, "=")
		if !ok {
			continue
		}
		key := k
		if fold {
			key = strings.ToUpper(k)
		}
		switch key {
		case "BROMURE_WINDOW", "TMUX_PANE", "BROMURE_CONTROL", "TMUX":
			continue
		case "BROMURE_SIDECAR":
			sidecar = v
			continue
		case "TERM":
			hasTerm = true
		}
		out = append(out, kv)
	}
	if sidecar == "" {
		sidecar = paths.Executable()
	}
	out = append(out,
		fmt.Sprintf("BROMURE_WINDOW=%d", idx),
		fmt.Sprintf("TMUX_PANE=%%%d", pane),
		"BROMURE_CONTROL="+paths.ControlSocket(),
		"BROMURE_SIDECAR="+sidecar,
	)
	if !hasTerm && runtime.GOOS != "windows" {
		out = append(out, "TERM=xterm-256color")
	}
	return out
}

func (w *window) pump() {
	defer close(w.pumpDone)
	buf := make([]byte, 64*1024)
	for {
		n, err := w.proc.Read(buf)
		if n > 0 {
			w.mu.Lock()
			w.t.write(buf[:n])
			out := w.t.takeOutput()
			rep := w.t.takeReplies()
			if len(out) > 0 {
				for _, c := range w.clients {
					if !c.q.push(out) {
						c.q.reset(w.t.repaint())
					}
				}
			}
			w.mu.Unlock()
			if len(rep) > 0 {
				w.in.push(rep)
			}
		}
		if err != nil {
			return
		}
	}
}

// exitGrace is how long output may keep draining after the program exits
// before the console is shut (a ConPTY never reaches EOF on its own).
var exitGrace = func() time.Duration {
	if runtime.GOOS == "windows" {
		return 150 * time.Millisecond
	}
	return 300 * time.Millisecond
}()

func (w *window) waiter() {
	code := w.proc.Wait()
	select {
	case <-w.pumpDone:
	case <-time.After(exitGrace):
	}
	w.proc.Close()
	select {
	case <-w.pumpDone:
	case <-time.After(5 * time.Second):
	}
	w.in.close()
	h := w.h
	h.mu.Lock()
	w.mu.Lock()
	w.alive = false
	w.exitCode = code
	clients := w.clients
	w.clients = nil
	remove := !w.keepOnExit || w.killed
	if remove && h.windows[w.index] == w {
		delete(h.windows, w.index)
		h.fixActiveLocked()
	}
	w.mu.Unlock()
	close(w.exited)
	h.mu.Unlock()
	for _, c := range clients {
		c.q.close()
	}
	logx.Printf("panes: window %d (@%d) exited with %d", w.index, w.id, code)
}

func (h *Host) fixActiveLocked() {
	if h.windows[h.active] != nil {
		return
	}
	h.active = -1
	best := -1
	for i := range h.windows {
		if best < 0 || i < best {
			best = i
		}
	}
	h.active = best
}

// KillWindow kills a window's whole process tree and removes it.
func (h *Host) KillWindow(index int) error {
	h.mu.Lock()
	w := h.windows[index]
	if w == nil {
		h.mu.Unlock()
		return fmt.Errorf("%w: %d", ErrNoWindow, index)
	}
	delete(h.windows, index)
	h.fixActiveLocked()
	h.mu.Unlock()
	w.mu.Lock()
	w.killed = true
	w.mu.Unlock()
	w.proc.Kill()
	w.proc.Close()
	logx.Printf("panes: window %d (@%d) killed", index, w.id)
	return nil
}

// SelectWindow makes a window the active one.
func (h *Host) SelectWindow(index int) error {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.windows[index] == nil {
		return fmt.Errorf("%w: %d", ErrNoWindow, index)
	}
	h.active = index
	return nil
}

// List returns the windows by index.
func (h *Host) List(includeHidden bool) ([]Window, error) {
	procs := h.procTableFor(nil)
	h.mu.Lock()
	defer h.mu.Unlock()
	idx := make([]int, 0, len(h.windows))
	for i, w := range h.windows {
		if w.hidden && !includeHidden {
			continue
		}
		idx = append(idx, i)
	}
	sort.Ints(idx)
	out := make([]Window, 0, len(idx))
	for _, i := range idx {
		out = append(out, h.describeLocked(h.windows[i], procs))
	}
	return out, nil
}

// Get returns one window (hidden or not).
func (h *Host) Get(index int) (Window, error) {
	w, err := h.lookup(index)
	if err != nil {
		return Window{}, err
	}
	procs := h.procTableFor([]*window{w})
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.windows[index] != w {
		return Window{}, fmt.Errorf("%w: %d", ErrNoWindow, index)
	}
	return h.describeLocked(w, procs), nil
}

func (h *Host) describeLocked(w *window, procs []Proc) Window {
	w.mu.Lock()
	defer w.mu.Unlock()
	d := Window{
		Index: w.index, ID: fmt.Sprintf("@%d", w.id), PaneID: fmt.Sprintf("%%%d", w.pane),
		Name: w.name, Cwd: w.launchCwd, TTY: w.tty(), PID: w.proc.Pid(), StartedAt: w.proc.StartedAt(),
		Alive: w.alive, Title: w.t.title, Active: h.active == w.index,
		Width: w.cols, Height: w.rows, Hidden: w.hidden, Clients: len(w.clients),
		Options: make(map[string]string, len(w.options)),
	}
	if w.t.cwd != "" {
		d.Cwd = w.t.cwd
	}
	if !w.alive {
		c := w.exitCode
		d.ExitCode = &c
	}
	for k, v := range w.options {
		d.Options[k] = v
	}
	d.Command = exeBase(w.argv0)
	for _, p := range procs {
		if p.Window == w.index && p.Foreground && p.TTY == d.TTY {
			d.Command = p.Exe
			break
		}
	}
	return d
}

func (w *window) tty() string { return fmt.Sprintf("/dev/pty/bromure-%d", w.pane) }

// SetOption sets a window option. "window-size" is tmux's: "manual" pins
// the size, anything else hands it back to the clients.
func (h *Host) SetOption(index int, key, value string) error {
	w, err := h.lookup(index)
	if err != nil {
		return err
	}
	if key == "window-size" {
		w.mu.Lock()
		w.manual = value == "manual"
		w.mu.Unlock()
		w.recomputeSize()
		return nil
	}
	w.mu.Lock()
	w.options[key] = value
	w.mu.Unlock()
	return nil
}

// UnsetOption removes an option (unsetting "window-size" ends a manual size).
func (h *Host) UnsetOption(index int, key string) error {
	w, err := h.lookup(index)
	if err != nil {
		return err
	}
	if key == "window-size" {
		w.mu.Lock()
		w.manual = false
		w.mu.Unlock()
		w.recomputeSize()
		return nil
	}
	w.mu.Lock()
	delete(w.options, key)
	w.mu.Unlock()
	return nil
}

// ShowOption reads an option.
func (h *Host) ShowOption(index int, key string) (string, bool, error) {
	w, err := h.lookup(index)
	if err != nil {
		return "", false, err
	}
	w.mu.Lock()
	defer w.mu.Unlock()
	if key == "window-size" {
		if w.manual {
			return "manual", true, nil
		}
		return "", false, nil
	}
	v, ok := w.options[key]
	return v, ok, nil
}

// Capture is capture-pane.
func (h *Host) Capture(index int, opts CaptureOptions) (string, error) {
	w, err := h.lookup(index)
	if err != nil {
		return "", err
	}
	w.mu.Lock()
	defer w.mu.Unlock()
	return w.t.capture(opts), nil
}

// Screen is the visible screen and its modes.
func (h *Host) Screen(index int) (Screen, error) {
	w, err := h.lookup(index)
	if err != nil {
		return Screen{}, err
	}
	w.mu.Lock()
	defer w.mu.Unlock()
	t := w.t
	return Screen{
		Text: t.screenText(), Width: t.cols, Height: t.rows, CursorX: t.cx, CursorY: t.cy,
		CursorVisible: t.cursorVisible, AltScreen: t.alt, BracketedPaste: t.bracketed,
	}, nil
}

// SendKeys is send-keys.
func (h *Host) SendKeys(index int, keys []string, literal bool) error {
	w, err := h.lookup(index)
	if err != nil {
		return err
	}
	w.mu.Lock()
	ck := w.t.cursorKeys
	alive := w.alive
	w.mu.Unlock()
	if !alive {
		return ErrExited
	}
	var b strings.Builder
	for _, k := range keys {
		if literal {
			b.WriteString(k)
		} else {
			b.WriteString(translateKey(k, ck))
		}
	}
	return w.in.push([]byte(b.String()))
}

// Paste is paste-buffer: LF becomes CR unless raw; wrapped in bracketed
// paste markers only when asked and the program turned mode 2004 on.
func (h *Host) Paste(index int, text string, bracketed, raw bool) error {
	w, err := h.lookup(index)
	if err != nil {
		return err
	}
	w.mu.Lock()
	on := w.t.bracketed
	alive := w.alive
	w.mu.Unlock()
	if !alive {
		return ErrExited
	}
	if !raw {
		text = strings.ReplaceAll(text, "\n", "\r")
	}
	if bracketed && on {
		text = "\x1b[200~" + text + "\x1b[201~"
	}
	return w.in.push([]byte(text))
}

// ResizeWindow is resize-window -x -y: the size is then manual (clients
// stop sizing it) until the window-size option is unset.
func (h *Host) ResizeWindow(index int, cols, rows int) error {
	w, err := h.lookup(index)
	if err != nil {
		return err
	}
	w.mu.Lock()
	w.manual = true
	if cols <= 0 {
		cols = w.cols
	}
	if rows <= 0 {
		rows = w.rows
	}
	w.setSizeLocked(cols, rows)
	w.mu.Unlock()
	return nil
}

func (w *window) setSizeLocked(cols, rows int) {
	if cols < 1 {
		cols = 1
	}
	if rows < 1 {
		rows = 1
	}
	if cols > 10000 {
		cols = 10000
	}
	if rows > 10000 {
		rows = 10000
	}
	if cols == w.cols && rows == w.rows {
		return
	}
	w.cols, w.rows = cols, rows
	w.t.resize(cols, rows)
	if w.alive {
		w.proc.Resize(cols, rows)
	}
}

// recomputeSize applies tmux 3.4's window-size "latest": the non-passive
// client with the latest activity sizes the window. A passive client
// (ignore-size) doesn't — unless every client is passive: tmux then ignores
// the flag (resize.c, ignore_client_size) and so does this, or a window
// shown only by fat-client views, which all attach passive, would never
// take any of their sizes. With no client, the window keeps its size.
func (w *window) recomputeSize() {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.manual {
		return
	}
	var best, bestPassive *client
	for _, c := range w.clients {
		if c.cols <= 0 || c.rows <= 0 {
			continue
		}
		if c.passive {
			if bestPassive == nil || !c.activity.Before(bestPassive.activity) {
				bestPassive = c
			}
			continue
		}
		if best == nil || !c.activity.Before(best.activity) {
			best = c
		}
	}
	if best == nil {
		best = bestPassive
	}
	if best != nil {
		w.setSizeLocked(best.cols, best.rows)
	}
}

// --- buffers ---

// SetBuffer is load-buffer -b name.
func (h *Host) SetBuffer(name string, data []byte) error {
	h.mu.Lock()
	defer h.mu.Unlock()
	if name == "" {
		name = fmt.Sprintf("buffer%d", len(h.bufOrder))
	}
	h.buffers[name] = append([]byte(nil), data...)
	h.touchBufferLocked(name)
	return nil
}

func (h *Host) touchBufferLocked(name string) {
	for i, n := range h.bufOrder {
		if n == name {
			h.bufOrder = append(h.bufOrder[:i], h.bufOrder[i+1:]...)
			break
		}
	}
	h.bufOrder = append(h.bufOrder, name)
}

// PasteBuffer is paste-buffer [-b name] (the most recent buffer when name
// is ""), -d deleting it after.
func (h *Host) PasteBuffer(name string, index int, bracketed, raw, del bool) error {
	h.mu.Lock()
	if name == "" && len(h.bufOrder) > 0 {
		name = h.bufOrder[len(h.bufOrder)-1]
	}
	data, ok := h.buffers[name]
	h.mu.Unlock()
	if !ok {
		return fmt.Errorf("%w %s", ErrNoBuffer, name)
	}
	if err := h.Paste(index, string(data), bracketed, raw); err != nil {
		return err
	}
	if del {
		return h.DeleteBuffer(name)
	}
	return nil
}

// DeleteBuffer is delete-buffer -b name.
func (h *Host) DeleteBuffer(name string) error {
	h.mu.Lock()
	defer h.mu.Unlock()
	if name == "" && len(h.bufOrder) > 0 {
		name = h.bufOrder[len(h.bufOrder)-1]
	}
	if _, ok := h.buffers[name]; !ok {
		return fmt.Errorf("%w %s", ErrNoBuffer, name)
	}
	delete(h.buffers, name)
	for i, n := range h.bufOrder {
		if n == name {
			h.bufOrder = append(h.bufOrder[:i], h.bufOrder[i+1:]...)
			break
		}
	}
	return nil
}

// WindowCount is how many windows exist (hidden and dead-kept included).
func (h *Host) WindowCount() int {
	h.mu.Lock()
	defer h.mu.Unlock()
	return len(h.windows)
}

// Close kills every window.
func (h *Host) Close() error {
	h.mu.Lock()
	h.closed = true
	var idx []int
	for i := range h.windows {
		idx = append(idx, i)
	}
	h.mu.Unlock()
	for _, i := range idx {
		h.KillWindow(i)
	}
	return nil
}

// exeBase is a program's base name without directory or extension.
func exeBase(p string) string {
	p = strings.Trim(p, `"`)
	if i := strings.LastIndexAny(p, `/\`); i >= 0 {
		p = p[i+1:]
	}
	if ext := filepath.Ext(p); ext != "" {
		switch strings.ToLower(ext) {
		case ".exe", ".cmd", ".bat", ".com":
			p = p[:len(p)-len(ext)]
		}
	}
	return strings.TrimPrefix(p, "-")
}

// firstWord is a command line's program (Windows quoting).
func firstWord(cmdline string) string {
	s := strings.TrimLeft(cmdline, " \t")
	if strings.HasPrefix(s, `"`) {
		if i := strings.IndexByte(s[1:], '"'); i >= 0 {
			return s[1 : i+1]
		}
		return s[1:]
	}
	if i := strings.IndexAny(s, " \t"); i >= 0 {
		return s[:i]
	}
	return s
}
