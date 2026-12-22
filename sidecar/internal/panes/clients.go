package panes

import (
	"fmt"
	"io"
	"sort"
	"sync"
	"time"
)

// --- clients ---

type client struct {
	id       int
	w        *window
	cols     int
	rows     int
	passive  bool
	session  string
	activity time.Time
	q        *outQueue
	closed   bool
}

// Attach attaches a client to a window.
func (h *Host) Attach(index int, cols, rows int, passive bool) (Attachment, error) {
	return h.AttachWith(AttachRequest{Index: index, Cols: cols, Rows: rows, Passive: passive})
}

// AttachWith attaches a client: it gets a full repaint, then live output.
func (h *Host) AttachWith(req AttachRequest) (Attachment, error) {
	h.mu.Lock()
	w := h.windows[req.Index]
	if w == nil {
		h.mu.Unlock()
		return nil, fmt.Errorf("%w: %d", ErrNoWindow, req.Index)
	}
	id := h.nextCli
	h.nextCli++
	h.mu.Unlock()
	c := &client{id: id, w: w, cols: req.Cols, rows: req.Rows, passive: req.Passive,
		session: req.Session, activity: time.Now(), q: newOutQueue()}
	if c.cols <= 0 || c.rows <= 0 {
		c.passive = c.passive || c.cols <= 0 || c.rows <= 0
	}
	w.mu.Lock()
	c.q.push(w.t.repaint())
	if !w.alive {
		w.mu.Unlock()
		c.q.close()
		return &localAttachment{c: c}, nil
	}
	w.clients = append(w.clients, c)
	w.mu.Unlock()
	w.recomputeSize()
	return &localAttachment{c: c}, nil
}

func (c *client) info() ClientInfo {
	flags := "attached,focused,UTF-8"
	if c.passive {
		flags = "attached,focused,ignore-size,UTF-8"
	}
	return ClientInfo{
		ID: fmt.Sprintf("client-%d", c.id), TTY: fmt.Sprintf("/dev/pty/bromure-client-%d", c.id),
		Window: c.w.index, Cols: c.cols, Rows: c.rows, Passive: c.passive, Activity: c.activity,
		Flags: flags, Session: c.session,
	}
}

// ListClients lists attached clients by window, then age.
func (h *Host) ListClients() ([]ClientInfo, error) {
	h.mu.Lock()
	ws := make([]*window, 0, len(h.windows))
	for _, w := range h.windows {
		ws = append(ws, w)
	}
	h.mu.Unlock()
	var out []ClientInfo
	for _, w := range ws {
		w.mu.Lock()
		for _, c := range w.clients {
			out = append(out, c.info())
		}
		w.mu.Unlock()
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].Window != out[j].Window {
			return out[i].Window < out[j].Window
		}
		return out[i].ID < out[j].ID
	})
	return out, nil
}

func (h *Host) findClient(id string) *client {
	h.mu.Lock()
	ws := make([]*window, 0, len(h.windows))
	for _, w := range h.windows {
		ws = append(ws, w)
	}
	h.mu.Unlock()
	for _, w := range ws {
		w.mu.Lock()
		for _, c := range w.clients {
			ci := c.info()
			if ci.ID == id || ci.TTY == id {
				w.mu.Unlock()
				return c
			}
		}
		w.mu.Unlock()
	}
	return nil
}

// RefreshClient changes a client's ignore-size flag and/or size.
func (h *Host) RefreshClient(id string, passive *bool, cols, rows int) error {
	c := h.findClient(id)
	if c == nil {
		return fmt.Errorf("%w: %s", ErrNoClient, id)
	}
	w := c.w
	w.mu.Lock()
	if passive != nil {
		c.passive = *passive
	}
	if cols > 0 && rows > 0 {
		c.cols, c.rows = cols, rows
	}
	w.mu.Unlock()
	w.recomputeSize()
	return nil
}

// DetachSession detaches the clients attached for a grouped session.
func (h *Host) DetachSession(session string) (int, error) {
	h.mu.Lock()
	ws := make([]*window, 0, len(h.windows))
	for _, w := range h.windows {
		ws = append(ws, w)
	}
	h.mu.Unlock()
	n := 0
	for _, w := range ws {
		w.mu.Lock()
		var gone []*client
		keep := w.clients[:0]
		for _, c := range w.clients {
			if c.session == session && session != "" {
				gone = append(gone, c)
				c.closed = true
			} else {
				keep = append(keep, c)
			}
		}
		w.clients = keep
		w.mu.Unlock()
		for _, c := range gone {
			c.q.close()
			n++
		}
		if len(gone) > 0 {
			w.recomputeSize()
		}
	}
	return n, nil
}

type localAttachment struct {
	c    *client
	once sync.Once
}

func (a *localAttachment) Read(p []byte) (int, error) { return a.c.q.read(p) }

func (a *localAttachment) Write(p []byte) (int, error) {
	w := a.c.w
	w.mu.Lock()
	if a.c.closed || !w.alive {
		w.mu.Unlock()
		return 0, ErrExited
	}
	a.c.activity = time.Now()
	w.mu.Unlock()
	w.recomputeSize()
	if err := w.in.push(p); err != nil {
		return 0, err
	}
	return len(p), nil
}

func (a *localAttachment) Resize(cols, rows int) error {
	w := a.c.w
	w.mu.Lock()
	if cols > 0 && rows > 0 {
		a.c.cols, a.c.rows = cols, rows
	}
	a.c.activity = time.Now()
	w.mu.Unlock()
	w.recomputeSize()
	return nil
}

func (a *localAttachment) Exited() <-chan struct{} { return a.c.w.exited }

func (a *localAttachment) ExitCode() int {
	w := a.c.w
	w.mu.Lock()
	defer w.mu.Unlock()
	return w.exitCode
}

func (a *localAttachment) Close() error {
	a.once.Do(func() {
		w := a.c.w
		w.mu.Lock()
		a.c.closed = true
		for i, c := range w.clients {
			if c == a.c {
				w.clients = append(w.clients[:i], w.clients[i+1:]...)
				break
			}
		}
		w.mu.Unlock()
		a.c.q.close()
		w.recomputeSize()
	})
	return nil
}

// outQueue is one client's pending output.
type outQueue struct {
	mu     sync.Mutex
	cond   *sync.Cond
	buf    []byte
	closed bool
}

func newOutQueue() *outQueue {
	q := &outQueue{}
	q.cond = sync.NewCond(&q.mu)
	return q
}

// push queues b; false when the client is too far behind (the caller then
// resets it with a repaint).
func (q *outQueue) push(b []byte) bool {
	q.mu.Lock()
	defer q.mu.Unlock()
	if q.closed {
		return true
	}
	if len(q.buf)+len(b) > maxClientQueue {
		return false
	}
	q.buf = append(q.buf, b...)
	q.cond.Broadcast()
	return true
}

func (q *outQueue) reset(b []byte) {
	q.mu.Lock()
	defer q.mu.Unlock()
	q.buf = append([]byte("\x1bc"), b...)
	q.cond.Broadcast()
}

func (q *outQueue) close() {
	q.mu.Lock()
	q.closed = true
	q.cond.Broadcast()
	q.mu.Unlock()
}

func (q *outQueue) read(p []byte) (int, error) {
	q.mu.Lock()
	defer q.mu.Unlock()
	for len(q.buf) == 0 && !q.closed {
		q.cond.Wait()
	}
	if len(q.buf) == 0 {
		return 0, io.EOF
	}
	n := copy(p, q.buf)
	q.buf = q.buf[n:]
	if len(q.buf) == 0 {
		q.buf = nil
	}
	return n, nil
}

// inputQueue serialises everything written to a window's program (keys,
// pastes, clients, terminal replies) on one goroutine, so no caller blocks
// on a program that isn't reading its input.
type inputQueue struct {
	mu     sync.Mutex
	cond   *sync.Cond
	buf    []byte
	closed bool
	w      io.Writer
}

func newInputQueue(w io.Writer) *inputQueue {
	q := &inputQueue{w: w}
	q.cond = sync.NewCond(&q.mu)
	go q.run()
	return q
}

func (q *inputQueue) push(b []byte) error {
	if len(b) == 0 {
		return nil
	}
	q.mu.Lock()
	defer q.mu.Unlock()
	if q.closed {
		return ErrExited
	}
	if len(q.buf)+len(b) > maxInputQueue {
		return fmt.Errorf("panes: the program isn't reading its input")
	}
	q.buf = append(q.buf, b...)
	q.cond.Broadcast()
	return nil
}

func (q *inputQueue) close() {
	q.mu.Lock()
	q.closed = true
	q.buf = nil
	q.cond.Broadcast()
	q.mu.Unlock()
}

func (q *inputQueue) run() {
	for {
		q.mu.Lock()
		for len(q.buf) == 0 && !q.closed {
			q.cond.Wait()
		}
		if q.closed {
			q.mu.Unlock()
			return
		}
		b := q.buf
		q.buf = nil
		q.mu.Unlock()
		// Large writes in chunks: a ConPTY input pipe takes 4 KB at a time
		// and conhost parses as it reads.
		for len(b) > 0 {
			n := len(b)
			if n > 16*1024 {
				n = 16 * 1024
			}
			if _, err := q.w.Write(b[:n]); err != nil {
				q.close()
				return
			}
			b = b[n:]
		}
	}
}
