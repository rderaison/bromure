// Package browser gives this machine's agents the browser in the user's
// Bromure window (BrowserCallHub.swift). The stdio shim an agent runs
// (`bromure-sidecar __mcp-browser`) answers the tool list itself and sends
// each call here; a connected Bromure keeps one `browser-calls` stream
// parked, takes a call down it, answers, and has already parked the next.
//
// A call goes to the window the user used last. The wire, once parked:
//
//	hub → window   the JSON-RPC call, one line
//	window → hub   `bromure-ack`, at once; then the JSON-RPC reply, one line
package browser

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"net"
	"sync"
	"time"

	"github.com/rderaison/bromure/sidecar/internal/logx"
)

const (
	// WindowWait is how long a call waits for a window (a link redialling).
	WindowWait = 15 * time.Second
	// AckWait: a live window acknowledges at once; past this the link is dead.
	AckWait = 15 * time.Second
	// ReplyWait: the browser may boot first, then wait for the user's click.
	ReplyWait = 200 * time.Second
	// reparkGrace keeps the place of a window that just took a call: it parks
	// again within a round trip.
	reparkGrace = 5 * time.Second
	maxReply    = 64 << 20
	maxParked   = 32
	ack         = "bromure-ack"
)

const (
	noWindowText = "No Bromure window is connected to this computer right now, and the browser is in it. Tell your user to open this machine in Bromure Agentic Coding on their Mac, then try again. Don't install another browser instead."
	lostText     = "The link to the Bromure window dropped during this call: it may or may not have been done. Take a browser_screenshot to see where things are before you repeat it."
)

var (
	errNoWindow = errors.New("no window")
	errLost     = errors.New("lost")
)

// slot is one parked stream. Its reader runs from the start: a window says
// nothing until it is called, so a read that returns early means it hung up.
type slot struct {
	conn   net.Conn
	client string
	lines  chan []byte   // acks and replies
	gone   chan struct{} // the reader ended
}

type client struct{ lastActive, lastSeen time.Time }

// Hub holds the parked streams.
type Hub struct {
	mu      sync.Mutex
	slots   []*slot
	clients map[string]*client
	changed chan struct{} // closed and replaced at every park

	windowWait, ackWait, replyWait time.Duration
}

// NewHub is a hub with the waits above.
func NewHub() *Hub {
	return &Hub{clients: map[string]*client{}, changed: make(chan struct{}),
		windowWait: WindowWait, ackWait: AckWait, replyWait: ReplyWait}
}

// Park keeps conn for a call; the hub owns it from here. idle is how long
// ago the user last used that window.
func (h *Hub) Park(conn net.Conn, name string, idle time.Duration) {
	s := &slot{conn: conn, client: name, lines: make(chan []byte, 4), gone: make(chan struct{})}
	go s.read()
	if idle < 0 {
		idle = 0
	}
	now := time.Now()
	h.mu.Lock()
	h.slots = append(h.slots, s)
	h.clients[name] = &client{lastActive: now.Add(-idle), lastSeen: now}
	h.prune(now)
	for len(h.slots) > maxParked {
		_ = h.slots[0].conn.Close()
		h.slots = h.slots[1:]
	}
	close(h.changed)
	h.changed = make(chan struct{})
	h.mu.Unlock()
}

func (s *slot) read() {
	defer close(s.gone)
	r := bufio.NewReaderSize(s.conn, 64<<10)
	var line []byte
	for {
		part, err := r.ReadSlice('\n')
		line = append(line, part...)
		if err == bufio.ErrBufferFull && len(line) < maxReply {
			continue
		}
		if err != nil {
			return
		}
		select {
		case s.lines <- bytes.TrimRight(line, "\r\n"):
		default:
			return // more than a call's two lines
		}
		line = nil
	}
}

func (s *slot) hungUp() bool {
	select {
	case <-s.gone:
		return true
	default:
		return len(s.lines) > 0
	}
}

// prune drops the streams whose window hung up, and clients long gone.
func (h *Hub) prune(now time.Time) {
	kept := h.slots[:0]
	parked := map[string]bool{}
	for _, s := range h.slots {
		if s.hungUp() {
			_ = s.conn.Close()
			continue
		}
		kept = append(kept, s)
		parked[s.client] = true
	}
	h.slots = kept
	for name, c := range h.clients {
		if !parked[name] && now.Sub(c.lastSeen) >= reparkGrace {
			delete(h.clients, name)
		}
	}
}

// take is the stream of the window used last, waiting for one.
func (h *Hub) take() *slot {
	deadline := time.Now().Add(h.windowWait)
	for {
		h.mu.Lock()
		now := time.Now()
		h.prune(now)
		best := ""
		for name, c := range h.clients {
			if best == "" || c.lastActive.After(h.clients[best].lastActive) {
				best = name
			}
		}
		for i := len(h.slots) - 1; i >= 0; i-- {
			if s := h.slots[i]; s.client == best {
				h.slots = append(h.slots[:i], h.slots[i+1:]...)
				h.clients[best].lastSeen = now
				h.mu.Unlock()
				return s
			}
		}
		changed := h.changed
		h.mu.Unlock()
		if !now.Before(deadline) {
			return nil
		}
		select {
		case <-changed:
		case <-time.After(250 * time.Millisecond): // a grace may have run out
		}
	}
}

func (s *slot) line(within time.Duration) ([]byte, bool) {
	t := time.NewTimer(within)
	defer t.Stop()
	select {
	case l := <-s.lines:
		return l, true
	case <-s.gone:
		select { // read just before it ended
		case l := <-s.lines:
			return l, true
		default:
			return nil, false
		}
	case <-t.C:
		return nil, false
	}
}

// Call hands one JSON-RPC line to a window and returns its reply.
func (h *Hub) Call(request []byte) ([]byte, error) {
	s := h.take()
	if s == nil {
		return nil, errNoWindow
	}
	defer s.conn.Close()
	_ = s.conn.SetWriteDeadline(time.Now().Add(h.ackWait))
	if _, err := s.conn.Write(append(bytes.Clone(request), '\n')); err != nil {
		return nil, errLost
	}
	if l, ok := s.line(h.ackWait); !ok || string(l) != ack {
		return nil, errLost
	}
	reply, ok := s.line(h.replyWait)
	if !ok {
		return nil, errLost
	}
	return reply, nil
}

// Answer is `POST /browser/call`: a shim's tools/call, answered by a window
// or refused in words the agent can act on.
func (h *Hub) Answer(raw []byte) json.RawMessage {
	var msg struct {
		ID json.RawMessage `json:"id"`
	}
	var line bytes.Buffer
	if json.Unmarshal(raw, &msg) != nil || json.Compact(&line, raw) != nil {
		return refusal(nil, "Bad request")
	}
	reply, err := h.Call(line.Bytes())
	switch {
	case errors.Is(err, errNoWindow):
		logx.Printf("browser: a call, and no Bromure window took it")
		return refusal(msg.ID, noWindowText)
	case err != nil:
		logx.Printf("browser: the window's link dropped during a call")
		return refusal(msg.ID, lostText)
	}
	var r struct {
		Result json.RawMessage `json:"result"`
		Error  json.RawMessage `json:"error"`
	}
	if json.Unmarshal(reply, &r) != nil || (r.Result == nil && r.Error == nil) {
		return refusal(msg.ID, lostText)
	}
	out := map[string]any{"jsonrpc": "2.0", "id": id(msg.ID)}
	if r.Error != nil {
		out["error"] = r.Error
	} else {
		out["result"] = r.Result
	}
	return encode(out)
}

func id(raw json.RawMessage) any {
	if raw == nil {
		return nil
	}
	return raw
}

func refusal(rawID json.RawMessage, text string) json.RawMessage {
	return encode(map[string]any{"jsonrpc": "2.0", "id": id(rawID), "result": map[string]any{
		"content": []any{map[string]any{"type": "text", "text": text}}, "isError": true}})
}

func encode(v any) json.RawMessage {
	var b bytes.Buffer
	enc := json.NewEncoder(&b)
	enc.SetEscapeHTML(false)
	_ = enc.Encode(v)
	return bytes.TrimSpace(b.Bytes())
}

// DialLoopback connects to a port on this machine's localhost: IPv4 first,
// then IPv6 (a dev server may have only one).
func DialLoopback(port int) (net.Conn, error) {
	if port < 1 || port > 65535 {
		return nil, errors.New("bad port")
	}
	c, err := net.DialTCP("tcp4", nil, &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1), Port: port})
	if err == nil {
		return c, nil
	}
	return net.DialTCP("tcp6", nil, &net.TCPAddr{IP: net.IPv6loopback, Port: port})
}

// Splice copies both ways, each end closed for writing when the other's
// stream ends, and closes both once they are done.
func Splice(a, b net.Conn) {
	var wg sync.WaitGroup
	copyTo := func(dst, src net.Conn) {
		defer wg.Done()
		if _, err := io.Copy(dst, src); err != nil {
			_ = src.Close() // a dead end: stop both ways
			_ = dst.Close()
			return
		}
		if c, ok := dst.(interface{ CloseWrite() error }); ok {
			_ = c.CloseWrite()
		} else {
			_ = dst.Close()
		}
	}
	wg.Add(2)
	go copyTo(a, b)
	go copyTo(b, a)
	wg.Wait()
	_ = a.Close()
	_ = b.Close()
}
