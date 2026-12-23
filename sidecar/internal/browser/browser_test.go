package browser

import (
	"bufio"
	"bytes"
	"encoding/json"
	"io"
	"net"
	"strings"
	"testing"
	"time"
)

func window(t *testing.T, h *Hub, name string, idle time.Duration, serve func(line string, c net.Conn)) {
	t.Helper()
	mine, theirs := net.Pipe()
	t.Cleanup(func() { mine.Close() })
	h.Park(theirs, name, idle)
	go func() {
		line, err := bufio.NewReader(mine).ReadString('\n')
		if err == nil {
			serve(strings.TrimSpace(line), mine)
		}
		mine.Close()
	}()
}

func by(name string) func(string, net.Conn) {
	return func(_ string, c net.Conn) {
		io.WriteString(c, ack+"\n"+`{"id":0,"result":{"by":"`+name+`"}}`+"\n")
	}
}

func TestLastUsedWindow(t *testing.T) {
	h := NewHub()
	window(t, h, "laptop", 5*time.Second, by("laptop"))
	window(t, h, "office", 10*time.Minute, by("office"))
	want := func(id, name string) {
		t.Helper()
		got := string(h.Answer([]byte(`{"id":` + id + `,"method":"tools/call"}`)))
		if !strings.Contains(got, `"by":"`+name+`"`) || !strings.Contains(got, `"id":`+id) {
			t.Fatalf("want %s for %s, got %s", name, id, got)
		}
	}
	want("1", "laptop")
	// It parks again in a moment: the other doesn't get the next call.
	time.AfterFunc(500*time.Millisecond, func() { window(t, h, "laptop", 5*time.Second, by("laptop")) })
	want(`"two"`, "laptop")
	want("3", "office") // gone for good
}

func TestDropped(t *testing.T) {
	h := NewHub()
	h.windowWait, h.ackWait = 100*time.Millisecond, 200*time.Millisecond
	lost := func(serve func(string, net.Conn)) {
		t.Helper()
		window(t, h, "w", 0, serve)
		if got := string(h.Answer([]byte(`{"id":1}`))); !strings.Contains(got, "may or may not have been done") {
			t.Fatalf("got %s", got)
		}
	}
	lost(func(string, net.Conn) {})                                            // before the ack
	lost(func(_ string, c net.Conn) { io.WriteString(c, ack+"\n") })           // before the reply
	lost(func(_ string, c net.Conn) { time.Sleep(time.Second) })               // a dead link
	lost(func(_ string, c net.Conn) { io.WriteString(c, ack+"\nnot json\n") }) // nonsense
	if got := string(h.Answer([]byte(`{"id":1}`))); !strings.Contains(got, "No Bromure window") {
		t.Fatalf("got %s", got)
	}
	mine, theirs := net.Pipe()
	h.Park(theirs, "gone", 0)
	mine.Close()
	time.Sleep(50 * time.Millisecond)
	if _, err := h.Call([]byte("{}")); err != errNoWindow {
		t.Fatalf("a window that hung up was called: %v", err)
	}
}

func TestBigReply(t *testing.T) {
	h := NewHub()
	big := strings.Repeat("x", 3<<20)
	window(t, h, "w", 0, func(_ string, c net.Conn) {
		io.WriteString(c, ack+"\n"+`{"result":{"data":"`+big+`"}}`+"\n")
	})
	if got := h.Answer([]byte(`{"id":1}`)); !bytes.Contains(got, []byte(big)) {
		t.Fatalf("%d bytes", len(got))
	}
}

func TestShim(t *testing.T) {
	var called []string
	var out bytes.Buffer
	serve(strings.NewReader(`{"id":1,"method":"initialize"}
{"method":"notifications/initialized"}
{"id":2,"method":"tools/list"}
{"id":3,"method":"tools/call","params":{"name":"browser_back"}}
{"id":4,"method":"nope"}
`), &out, func(b []byte) json.RawMessage {
		called = append(called, string(b))
		return refusal(json.RawMessage("3"), "x")
	})
	lines := strings.Split(strings.TrimSpace(out.String()), "\n")
	if len(lines) != 4 || len(called) != 1 {
		t.Fatalf("%d replies, %d calls: %s", len(lines), len(called), out.String())
	}
	if !strings.Contains(lines[0], "http://localhost:PORT") || !strings.Contains(lines[1], `"browser_navigate"`) || !strings.Contains(lines[3], "-32601") {
		t.Fatal(out.String())
	}
}

func TestLoopback(t *testing.T) {
	for _, network := range []string{"tcp4", "tcp6"} {
		l, err := net.Listen(network, map[string]string{"tcp4": "127.0.0.1:0", "tcp6": "[::1]:0"}[network])
		if err != nil {
			t.Skip(err)
		}
		go func() {
			c, err := l.Accept()
			if err != nil {
				return
			}
			b, _ := io.ReadAll(c) // the other end's half-close
			c.Write(append([]byte("got "), b...))
			c.Close()
		}()
		to, err := DialLoopback(l.Addr().(*net.TCPAddr).Port)
		if err != nil {
			t.Fatal(network, err)
		}
		cl, _ := net.Listen("tcp4", "127.0.0.1:0")
		page, _ := net.Dial("tcp4", cl.Addr().String())
		inner, _ := cl.Accept()
		go Splice(inner, to)
		io.WriteString(page, "hi")
		page.(*net.TCPConn).CloseWrite()
		page.SetReadDeadline(time.Now().Add(5 * time.Second))
		if b, err := io.ReadAll(page); err != nil || string(b) != "got hi" {
			t.Fatalf("%s: %q %v", network, b, err)
		}
		l.Close()
		cl.Close()
		if _, err := DialLoopback(l.Addr().(*net.TCPAddr).Port); err == nil {
			t.Fatal("dialed a closed port")
		}
	}
	if _, err := DialLoopback(70000); err == nil {
		t.Fatal("bad port")
	}
}
