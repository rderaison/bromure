package control

import (
	"bytes"
	"compress/flate"
	"encoding/binary"
	"encoding/json"
	"io"
	"net"
	"reflect"
	"sync"
	"time"
)

// One producer per API, only while subscribed. Each writer takes the newest
// revision. Missing even one predecessor requires a fresh whole frame.
type stateFeed struct {
	mu      sync.Mutex
	readers int
	wake    chan struct{}
	changed chan struct{}
	latest  *revision
}

type object = map[string]any
type revision struct {
	seq               uint64
	whole             func() []byte
	sections, compact []byte
	tick              []byte
}

func (f *stateFeed) notify() {
	f.mu.Lock()
	defer f.mu.Unlock()
	select {
	case f.wake <- struct{}{}:
	default:
	}
}

func (f *stateFeed) serve(c net.Conn, delta, compact bool, build func() object) {
	defer c.Close()
	c.SetWriteDeadline(time.Now().Add(10 * time.Second))
	if _, err := io.WriteString(c, "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nConnection: close\r\n\r\n"); err != nil {
		return
	}
	done := make(chan struct{})
	go func() { var b [1]byte; c.Read(b[:]); close(done) }()
	f.mu.Lock()
	f.readers++
	if f.wake == nil {
		f.wake = make(chan struct{}, 1)
		f.changed = make(chan struct{})
		go f.produce(build, f.wake)
	}
	f.mu.Unlock()
	defer func() { f.mu.Lock(); f.readers--; f.mu.Unlock(); f.notify() }()
	var seen uint64
	for {
		f.mu.Lock()
		next, changed := f.latest, f.changed
		f.mu.Unlock()
		if next == nil || seen == next.seq {
			select {
			case <-done:
				return
			case <-changed:
				continue
			case <-time.After(15 * time.Second):
				f.mu.Lock()
				next = f.latest
				f.mu.Unlock()
				if next == nil {
					return
				}
			}
		}
		var frame []byte
		switch {
		case compact && seen == next.seq:
			frame = next.tick
		case delta && seen != 0 && seen+1 == next.seq:
			frame = next.sections
			if compact && next.compact != nil {
				frame = next.compact
			}
		}
		if frame == nil {
			frame = next.whole()
		}
		c.SetWriteDeadline(time.Now().Add(30 * time.Second))
		if n, err := c.Write(frame); err != nil || n != len(frame) {
			return
		}
		seen = next.seq
	}
}

func (f *stateFeed) produce(build func() object, wake <-chan struct{}) {
	var previous object
	var seq uint64
	for {
		f.mu.Lock()
		if f.readers == 0 {
			f.latest = nil
			f.wake = nil
			f.changed = nil
			f.mu.Unlock()
			return
		}
		f.mu.Unlock()
		raw, err := json.Marshal(build())
		// Normalize typed slices and structs once, preserving large integers.
		var current object
		decoder := json.NewDecoder(bytes.NewReader(raw))
		decoder.UseNumber()
		if err == nil && decoder.Decode(&current) == nil {
			sections, patch, changed := stateDiff(previous, current)
			if changed {
				seq++
				previous = current
			}
			tick := uptimeFrame(current)
			f.mu.Lock()
			if changed {
				f.latest = &revision{seq: seq, whole: sync.OnceValue(func() []byte { return stateFrame(raw, false) }), sections: sections, compact: patch, tick: tick}
				close(f.changed)
				f.changed = make(chan struct{})
			} else if f.latest != nil {
				// Keep the current uptime for joins and heartbeats, with the same delta base.
				r := *f.latest
				r.tick = tick
				r.whole = sync.OnceValue(func() []byte { return stateFrame(raw, false) })
				f.latest = &r
			}
			f.mu.Unlock()
		}
		select {
		case <-wake:
		case <-time.After(450 * time.Millisecond):
		}
		time.Sleep(50 * time.Millisecond)
	}
}

func stateFrame(raw []byte, delta bool) []byte {
	var flags byte
	if delta {
		flags = 2
	}
	if len(raw) >= 1024 {
		var buf bytes.Buffer
		w, _ := flate.NewWriter(&buf, flate.BestSpeed)
		w.Write(raw)
		w.Close()
		if buf.Len() < len(raw) {
			raw = buf.Bytes()
			flags |= 1
		}
	}
	out := make([]byte, len(raw)+5)
	binary.BigEndian.PutUint32(out, uint32(len(raw)+1))
	out[4] = flags
	copy(out[5:], raw)
	return out
}

func deltaFrame(packet object) []byte {
	raw, err := json.Marshal(packet)
	if err != nil {
		return nil
	}
	return stateFrame(raw, true)
}

func uptimeFrame(current object) []byte {
	ops := []any{}
	vms, _ := current["vms"].([]any)
	for i, item := range vms {
		vm, _ := item.(object)
		if uptime, ok := vm["uptimeSeconds"]; ok {
			ops = append(ops, []any{[]any{"vms", i, "uptimeSeconds"}, uptime})
		}
	}
	return deltaFrame(object{"v": 2, "ops": ops})
}

func stateDiff(old, current object) (sections, compact []byte, changed bool) {
	if old == nil {
		return nil, nil, true
	}
	set := object{}
	unset := []string{}
	ops := []any{}
	for key := range old {
		if _, ok := current[key]; !ok {
			unset = append(unset, key)
			ops = append(ops, []any{[]any{key}})
		}
	}
	for key, v := range current {
		prev, ok := old[key]
		if ok && reflect.DeepEqual(prev, v) {
			continue
		}
		if key == "vms" && reflect.DeepEqual(withoutUptime(prev), withoutUptime(v)) {
			continue
		}
		set[key] = v
		diffValue(prev, v, []any{key}, &ops)
	}
	if len(set)+len(unset) == 0 {
		return nil, nil, false
	}
	sections = deltaFrame(object{"set": set, "unset": unset})
	if len(ops) <= 256 {
		compact = deltaFrame(object{"v": 2, "ops": ops})
		if len(compact) > 256 && len(compact) >= len(sections) {
			compact = nil
		}
	}
	return sections, compact, true
}

func withoutUptime(value any) any {
	rows, ok := value.([]any)
	if !ok {
		return value
	}
	result := make([]object, len(rows))
	for i, item := range rows {
		row, ok := item.(object)
		if !ok {
			return value
		}
		result[i] = object{}
		for k, v := range row {
			if k != "uptimeSeconds" {
				result[i][k] = v
			}
		}
	}
	return result
}

// Paths are immutable once emitted. Limit recursion and fall back to a
// section frame if a large change exceeds the shared decoder's op budget.
func diffValue(old, newValue any, path []any, ops *[]any) {
	if len(*ops) > 256 {
		return
	}
	if len(path) < 12 {
		child := func(k any) []any { return append(path[:len(path):len(path)], k) }
		switch a := old.(type) {
		case object:
			if b, ok := newValue.(object); ok {
				for k := range a {
					if _, ok := b[k]; !ok {
						*ops = append(*ops, []any{child(k)})
						if len(*ops) > 256 {
							return
						}
					}
				}
				for k, v := range b {
					if x, ok := a[k]; !ok || !reflect.DeepEqual(x, v) {
						diffValue(x, v, child(k), ops)
					}
					if len(*ops) > 256 {
						return
					}
				}
				return
			}
		case []any:
			if b, ok := newValue.([]any); ok {
				if len(a) == len(b) {
					for i, v := range b {
						if !reflect.DeepEqual(a[i], v) {
							diffValue(a[i], v, child(i), ops)
						}
						if len(*ops) > 256 {
							return
						}
					}
				} else {
					n := min(len(a), len(b))
					start, tail := 0, 0
					for start < n && reflect.DeepEqual(a[start], b[start]) {
						start++
					}
					for tail < n-start && reflect.DeepEqual(a[len(a)-tail-1], b[len(b)-tail-1]) {
						tail++
					}
					*ops = append(*ops, []any{path, len(a), start, len(a) - start - tail, b[start : len(b)-tail]})
				}
				return
			}
		}
	}
	*ops = append(*ops, []any{path, newValue})
}
