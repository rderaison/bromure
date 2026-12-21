package control

import (
	"bufio"
	"bytes"
	"compress/flate"
	"encoding/binary"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func readState(t *testing.T, r io.Reader) (byte, object) {
	t.Helper()
	var header [5]byte
	if _, err := io.ReadFull(r, header[:]); err != nil {
		t.Fatal(err)
	}
	n := binary.BigEndian.Uint32(header[:])
	if n < 2 || n > 32<<20 {
		t.Fatal(n)
	}
	payload := make([]byte, n-1)
	if _, err := io.ReadFull(r, payload); err != nil {
		t.Fatal(err)
	}
	var reader io.Reader = bytes.NewReader(payload)
	if header[4]&1 != 0 {
		z := flate.NewReader(reader)
		defer z.Close()
		reader = z
	}
	var state object
	if err := json.NewDecoder(reader).Decode(&state); err != nil {
		t.Fatal(err)
	}
	return header[4], state
}

func TestStateNegotiation(t *testing.T) {
	var f stateFeed
	var title atomic.Value
	title.Store("old")
	build := func() object {
		return object{"workspaces": []any{object{"name": strings.Repeat("test", 500)}}, "agentSessions": []any{object{"title": title.Load()}}, "vms": []any{}}
	}
	server := Server{Route: func(r *Request) Response {
		f.serve(r.Conn(), r.Delta, r.Delta && r.Sync == "2", build)
		return Response{}
	}}
	var readers []io.Reader
	var clients []net.Conn
	for _, headers := range []string{"", "X-Bromure-State-Delta: 1\r\n", "x-Bromure-sync:\t2\r\nX-Bromure-State-Delta: 1\r\n", "X-Bromure-Sync: 2\r\nX-Bromure-State-Delta: 10\r\n"} {
		c, s := net.Pipe()
		clients = append(clients, c)
		c.SetDeadline(time.Now().Add(4 * time.Second))
		go server.ServeConn(s)
		io.WriteString(c, "GET /state/subscribe HTTP/1.1\r\n"+headers+"\r\n")
		resp, err := http.ReadResponse(bufio.NewReader(c), nil)
		if err != nil {
			t.Fatal(err)
		}
		flag, whole := readState(t, resp.Body)
		if flag != 1 || whole["workspaces"] == nil {
			t.Fatal(flag)
		}
		readers = append(readers, resp.Body)
	}
	title.Store("new")
	f.notify()
	for i, r := range readers {
		flag, m := readState(t, r)
		switch i {
		case 1:
			if flag != 2 || m["set"] == nil {
				t.Fatal(m)
			}
		case 2:
			ops, _ := json.Marshal(m["ops"])
			if flag != 2 || string(ops) != `[[["agentSessions",0,"title"],"new"]]` {
				t.Fatal(m)
			}
		default:
			if flag != 1 || m["agentSessions"] == nil {
				t.Fatal(flag)
			}
		}
	}
	for _, c := range clients {
		c.Close()
	}
	for range 100 {
		time.Sleep(10 * time.Millisecond)
		f.mu.Lock()
		stopped := f.readers == 0 && f.latest == nil && f.wake == nil
		f.mu.Unlock()
		if stopped {
			return
		}
	}
	t.Fatal("producer still running")
}

func TestStatePatchLimits(t *testing.T) {
	snapshot := func(up int, items ...any) object {
		return object{"vms": []any{object{"uptimeSeconds": up}}, "items": items}
	}
	a := snapshot(1, "a", "b")
	if _, _, changed := stateDiff(a, snapshot(2, "a", "b")); changed {
		t.Fatal("uptime caused a broadcast")
	}
	_, patch, _ := stateDiff(a, snapshot(2, "a", "c", "b"))
	_, m := readState(t, bytes.NewReader(patch))
	ops, _ := json.Marshal(m["ops"])
	if string(ops) != `[[["items"],2,1,0,["c"]]]` {
		t.Fatal(m)
	}
	before, after := make([]any, 257), make([]any, 257)
	for i := range after {
		after[i] = i
	}
	sections, patch, _ := stateDiff(snapshot(1, before...), snapshot(1, after...))
	if patch != nil || sections == nil {
		t.Fatal("operation limit")
	}
	api := API{}
	if r := api.Route(&Request{Method: "GET", Path: "/state", Sync: "presence"}); r.Body.(object)["presence"] != true {
		t.Fatal(r)
	}
}
