package sessions

import (
	"sync"
	"time"
)

// typeLedger remembers what each `/type` send (PaneTarget.SendID) came to,
// so a client that lost the reply and asks again never gets the message
// typed twice. In memory: a send isn't repeated across days or restarts.
type typeLedger struct {
	mu      sync.Mutex
	records map[string]*typeRecord
	order   []string // oldest first
	now     func() time.Time
}

type typeRecord struct {
	done    chan struct{} // closed once verdict is set
	verdict typed         // what the first request was answered
	replay  typed         // what a later one is
	at      time.Time
}

const (
	ledgerAge = 48 * time.Hour
	ledgerCap = 4096
)

// validSendID: letters, digits and "-", at most 80 of them.
func validSendID(id *string) bool {
	if id == nil || *id == "" || len(*id) > 80 {
		return false
	}
	for _, c := range *id {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '-') {
			return false
		}
	}
	return true
}

// once runs a send, or answers for the one with the same id: with its
// verdict when it is still running, else with what was recorded. A send
// that pasted nothing isn't recorded: asked again, it types for real.
// One that pasted but whose Enter wasn't confirmed is recorded as
// UNCONFIRMED, whatever its own request was told: the client then looks at
// the box and presses Enter only.
func (l *typeLedger) once(id *string, run func() typed) typed {
	if !validSendID(id) {
		return run()
	}
	l.mu.Lock()
	if r := l.records[*id]; r != nil {
		select {
		case <-r.done:
			l.mu.Unlock()
			return r.replay
		default:
		}
		l.mu.Unlock()
		<-r.done
		return r.verdict
	}
	now := time.Now
	if l.now != nil {
		now = l.now
	}
	if l.records == nil {
		l.records = map[string]*typeRecord{}
	}
	for len(l.order) > 0 {
		oldest := l.records[l.order[0]]
		if oldest != nil && len(l.order) < ledgerCap && now().Sub(oldest.at) < ledgerAge {
			break
		}
		delete(l.records, l.order[0])
		l.order = l.order[1:]
	}
	r := &typeRecord{done: make(chan struct{}), at: now()}
	l.records[*id] = r
	l.order = append(l.order, *id)
	l.mu.Unlock()

	v := run()
	l.mu.Lock()
	r.verdict, r.replay = v, v
	if v.pasted && v.out != markOK {
		r.replay = typed{out: markUnconfirmed, pasted: true}
	}
	if !v.pasted && l.records[*id] == r {
		delete(l.records, *id)
		for i, x := range l.order {
			if x == *id {
				l.order = append(l.order[:i:i], l.order[i+1:]...)
				break
			}
		}
	}
	close(r.done)
	l.mu.Unlock()
	return v
}
