package ctlclient

import (
	"bufio"
	"bytes"
	"compress/flate"
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"
	"maps"
	"net"
	"net/http"
	"slices"
	"sync/atomic"
	"time"
)

type state = map[string]any

// StateMirror shares one subscription between the tray and its web views.
// A nil snapshot tells both callers to use their ordinary GET /state.
type StateMirror struct{ snapshot atomic.Pointer[state] }

// Load returns an immutable view. Updates copy only containers on edited paths.
func (m *StateMirror) Load() map[string]any {
	if p := m.snapshot.Load(); p != nil {
		return *p
	}
	return nil
}

// Watch runs for the lifetime of the tray. Reconnects always use a new baseline.
func (m *StateMirror) Watch(changed chan<- struct{}) {
	for {
		if c, err := Dial(3 * time.Second); err == nil {
			m.Subscribe(c, changed)
			c.Close()
			m.snapshot.Store(nil)
		}
		time.Sleep(10 * time.Second)
	}
}

// Subscribe reads until an invalid frame or disconnect. The caller owns c.
func (m *StateMirror) Subscribe(c net.Conn, changed chan<- struct{}) {
	c.SetDeadline(time.Now().Add(10 * time.Second))
	if _, err := io.WriteString(c, "GET /state/subscribe HTTP/1.1\r\nHost: localhost\r\nX-Bromure-State-Delta: 1\r\nX-Bromure-Sync: 2\r\nConnection: close\r\n\r\n"); err != nil {
		return
	}
	resp, err := http.ReadResponse(bufio.NewReader(c), nil)
	if err != nil || resp.StatusCode != 200 || resp.Header.Get("Content-Type") != "application/octet-stream" {
		return
	}
	var base state
	for {
		next, err := readFrame(resp.Body, base)
		if err != nil {
			return
		}
		base = next
		m.snapshot.Store(&next)
		select {
		case changed <- struct{}{}:
		default:
		}
		c.SetReadDeadline(time.Now().Add(40 * time.Second))
	}
}

var invalid = errors.New("invalid state frame")

func readFrame(r io.Reader, base state) (state, error) {
	var h [5]byte
	if _, err := io.ReadFull(r, h[:]); err != nil {
		return nil, err
	}
	n := binary.BigEndian.Uint32(h[:4])
	if n < 2 || n > 32<<20 || h[4] > 3 {
		return nil, invalid
	}
	b := make([]byte, n-1)
	if _, err := io.ReadFull(r, b); err != nil {
		return nil, err
	}
	if h[4]&1 != 0 {
		z := flate.NewReader(bytes.NewReader(b))
		defer z.Close()
		var err error
		b, err = io.ReadAll(io.LimitReader(z, (64<<20)+1))
		if err != nil || len(b) > 64<<20 {
			return nil, invalid
		}
	}
	var packet state
	if json.Unmarshal(b, &packet) != nil || packet == nil {
		return nil, invalid
	}
	if h[4]&2 == 0 {
		return packet, nil
	}
	if base == nil {
		return nil, invalid
	}
	if v, ok := packet["v"]; ok {
		ops, ok := packet["ops"].([]any)
		if v != float64(2) || !ok || len(ops) > 256 {
			return nil, invalid
		}
		result := maps.Clone(base)
		for _, raw := range ops {
			op, _ := raw.([]any)
			if len(op) != 1 && len(op) != 2 && len(op) != 5 {
				return nil, invalid
			}
			path, _ := op[0].([]any)
			if len(path) == 0 || len(path) > 12 {
				return nil, invalid
			}
			key, ok := path[0].(string)
			if !ok || !editField(result, key, path[1:], op) {
				return nil, invalid
			}
		}
		for _, key := range []string{"epoch", "generation"} {
			if value, ok := packet[key]; ok {
				result[key] = value
			}
		}
		return result, nil
	}
	set, ok := packet["set"].(state)
	unset, valid := packet["unset"].([]any)
	if !ok || !valid {
		return nil, invalid
	}
	result := maps.Clone(base)
	maps.Copy(result, set)
	for _, key := range unset {
		s, ok := key.(string)
		if !ok {
			return nil, invalid
		}
		delete(result, s)
	}
	return result, nil
}

func index(raw any, limit int) (int, bool) {
	n, ok := raw.(float64)
	return int(n), ok && n >= 0 && n <= float64(limit) && float64(int(n)) == n
}

func editField(dst state, key string, path, op []any) bool {
	if len(path) == 0 && len(op) == 1 {
		if _, ok := dst[key]; !ok {
			return false
		}
		delete(dst, key)
		return true
	}
	v, ok := edit(dst[key], path, op)
	if ok {
		dst[key] = v
	}
	return ok
}

func edit(node any, path, op []any) (any, bool) {
	if len(path) == 0 {
		if len(op) == 2 {
			return op[1], true
		}
		a, ok := node.([]any)
		if !ok || len(op) != 5 || op[1] != float64(len(a)) {
			return nil, false
		}
		at, ok := index(op[2], len(a))
		if !ok {
			return nil, false
		}
		count, ok := index(op[3], len(a)-at)
		items, valid := op[4].([]any)
		if !ok || !valid {
			return nil, false
		}
		return slices.Replace(slices.Clone(a), at, at+count, items...), true
	}
	switch value := node.(type) {
	case state:
		key, ok := path[0].(string)
		if !ok {
			return nil, false
		}
		out := maps.Clone(value)
		return out, editField(out, key, path[1:], op)
	case []any:
		i, ok := index(path[0], len(value)-1)
		if !ok {
			return nil, false
		}
		v, ok := edit(value[i], path[1:], op)
		if !ok {
			return nil, false
		}
		out := slices.Clone(value)
		out[i] = v
		return out, true
	}
	return nil, false
}
