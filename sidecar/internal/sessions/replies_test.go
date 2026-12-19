package sessions

import (
	"encoding/json"
	"strings"
	"testing"
)

// The app tells a host that counts replies by the key: both are on the
// wire even at 0, and a sessions.json from before them reads as 0.
func TestRepliesAlwaysOnTheWire(t *testing.T) {
	data, _ := json.Marshal(Session{ID: NewUUID(), Tool: "claude"})
	js := string(data)
	if !strings.Contains(js, `"replies":0`) || !strings.Contains(js, `"readReplies":0`) {
		t.Errorf("reply counts missing at 0: %s", js)
	}
	var old Session
	if err := json.Unmarshal([]byte(`{"id":"X","tool":"claude","createdAt":"2026-10-24T12:00:00Z"}`), &old); err != nil {
		t.Fatal(err)
	}
	if old.Replies != 0 || old.ReadReplies != 0 {
		t.Errorf("old record: %+v", old)
	}
}

func TestCountsReply(t *testing.T) {
	cases := []struct {
		previous string
		seen     bool
		now      string
		want     bool
	}{
		{"working", true, "done", true},
		{"working", true, "needsInput", true},
		{"done", true, "needsInput", true},
		{"", true, "needsInput", true},
		{"done", true, "done", false},
		{"needsInput", true, "needsInput", false},
		{"done", true, "working", false},
		{"", true, "done", false}, // an agent that started
		{"working", false, "done", false},
		{"", false, "needsInput", false}, // first sight: a baseline
	}
	for _, c := range cases {
		if got := CountsReply(c.previous, c.seen, c.now); got != c.want {
			t.Errorf("CountsReply(%q, %v, %q) = %v, want %v", c.previous, c.seen, c.now, got, c.want)
		}
	}
}

func TestReconcileCountsReplies(t *testing.T) {
	id := NewUUID()
	e := &Engine{saveDisabled: true, sessions: []Session{{ID: id, Tool: "claude", Title: "t"}}}
	agentsIn := map[int]AgentProc{1: {Tool: "claude"}}
	step := func(status string, want int) {
		t.Helper()
		e.reconcileLocked([]Window{{Index: 1, SessionID: id, Status: status}}, agentsIn)
		if got := e.sessions[0].Replies; got != want {
			t.Fatalf("after %q: replies = %d, want %d", status, got, want)
		}
	}
	step("working", 0) // first sight: a baseline
	step("done", 1)
	step("done", 1)
	step("needsInput", 2)
	step("working", 2)
	step("needsInput", 3)
	// The tab gone, then back with its agent asking.
	e.reconcileLocked(nil, agentsIn)
	step("needsInput", 4)
}

func TestMarkRead(t *testing.T) {
	id := NewUUID()
	e := &Engine{saveDisabled: true, sessions: []Session{{ID: id, Tool: "claude", Replies: 3}}}
	if _, err := e.MarkRead(strings.ToLower(id), 5); err != nil {
		t.Fatal(err)
	}
	if got := e.sessions[0].ReadReplies; got != 3 {
		t.Errorf("read past the replies: %d", got)
	}
	if _, err := e.MarkRead(id, 1); err != nil || e.sessions[0].ReadReplies != 3 {
		t.Errorf("read went back: %d %v", e.sessions[0].ReadReplies, err)
	}
	_, err := e.MarkRead(NewUUID(), 1)
	if se, ok := err.(*Error); !ok || se.Status != 404 {
		t.Errorf("unknown session: %v", err)
	}
}

// A command's copy, taken before a refresh counted a reply, doesn't undo it.
func TestPutKeepsReplyCounts(t *testing.T) {
	id := NewUUID()
	e := &Engine{saveDisabled: true, sessions: []Session{{ID: id, Tool: "claude", Replies: 2, ReadReplies: 1}}}
	stale := Session{ID: id, Tool: "claude", Title: "renamed"}
	e.put(stale)
	if s := e.sessions[0]; s.Title != "renamed" || s.Replies != 2 || s.ReadReplies != 1 {
		t.Errorf("%+v", s)
	}
}
