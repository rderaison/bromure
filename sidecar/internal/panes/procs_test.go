package panes

import (
	"testing"
	"time"
)

// Windows gives an ended process's id to a new one quickly: a child kept
// naming it as its parent, and the two could be each other's.
func TestProcessTableWithReusedIDs(t *testing.T) {
	at := func(s int) time.Time { return time.Unix(1_700_000_000+int64(s), 0) }
	done := make(chan []Proc, 1)
	go func() {
		done <- buildTable(2, "/dev/pts/2", 10, []*procInfo{
			{pid: 10, ppid: 1, exe: "bash", args: "bash", start: at(0)},
			{pid: 20, ppid: 30, exe: "bash", args: "bash", start: at(5)}, // its parent 30 ended
			{pid: 30, ppid: 20, exe: "bash", args: "bash", start: at(9)}, // this one took the id
			{pid: 40, ppid: 30, exe: "claude", args: "claude", start: at(12)},
		})
	}()
	select {
	case out := <-done:
		if len(out) != 4 {
			t.Fatalf("%d of 4 processes", len(out))
		}
		for _, p := range out {
			if p.Foreground != (p.PID == 40) {
				t.Errorf("%d: foreground %v", p.PID, p.Foreground)
			}
		}
	case <-time.After(5 * time.Second):
		t.Fatal("never ended")
	}
}
