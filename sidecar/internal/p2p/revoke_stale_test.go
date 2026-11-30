package p2p

import (
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/rderaison/bromure/sidecar/internal/p2p/cptest"
	"github.com/rderaison/bromure/sidecar/internal/p2p/identity"
)

// Finding: "Stale device revocation shuts down a newly re-enrolled
// Sidecar". The channel queues its revocation callback; one that ran after
// a re-enroll (old channel stopped, new record stored and served) stopped
// the NEW channel, its server mode and key sync. A revocation now counts
// only while its channel is still the broker's.
func TestStaleRevocationLeavesTheReEnrolledDeviceServing(t *testing.T) {
	cp := cptest.New()
	defer cp.Close()
	cp.AddDevice(&cptest.Device{ID: "dev-old", Token: "tok-old", Name: "Mac", Capability: "server"})
	cp.AddDevice(&cptest.Device{ID: "dev-new", Token: "tok-new", Name: "Mac", Capability: "server"})

	var mu sync.Mutex
	cur := identity.Identity{APIBase: cp.URL, Bearer: "tok-old", InstallID: "dev-old", OrgKind: "organization"}
	b := NewBroker()
	b.Identity = func() (identity.Identity, bool) { mu.Lock(); defer mu.Unlock(); return cur, true }
	b.Admit = func(string) bool { return true }
	var revoked atomic.Int32
	b.OnRevoked = func() { revoked.Add(1) }
	defer b.Close()

	online := func(id string) bool {
		deadline := time.Now().Add(5 * time.Second)
		for time.Now().Before(deadline) {
			if cp.Online(id) && b.ChannelConnected() {
				return true
			}
			time.Sleep(20 * time.Millisecond)
		}
		return false
	}

	b.StartServing(echo(t))
	if !online("dev-old") {
		t.Fatal("the first device never came online")
	}
	stale := b.currentChannel().OnRevoked

	// Re-enroll, as account.redeem does: stop, new record, serve again.
	b.StopServing()
	mu.Lock()
	cur = identity.Identity{APIBase: cp.URL, Bearer: "tok-new", InstallID: "dev-new", OrgKind: "organization"}
	mu.Unlock()
	b.StartServing(echo(t))
	if !online("dev-new") {
		t.Fatal("the re-enrolled device never came online")
	}

	// The old channel's revocation, run late.
	stale()
	if !b.Serving() || !b.ChannelConnected() {
		t.Fatalf("a stale revocation stopped the new device (serving=%v connected=%v)", b.Serving(), b.ChannelConnected())
	}
	if n := revoked.Load(); n != 0 {
		t.Fatalf("the account was told it was revoked %d time(s)", n)
	}

	// The current channel's revocation still counts.
	live := b.currentChannel().OnRevoked
	live()
	if b.Serving() || b.ChannelConnected() {
		t.Fatal("the current device's revocation didn't stop serving")
	}
	if n := revoked.Load(); n != 1 {
		t.Fatalf("OnRevoked ran %d time(s), want 1", n)
	}
	// Only once, however often it's reported.
	live()
	if n := revoked.Load(); n != 1 {
		t.Fatalf("OnRevoked ran %d time(s), want 1", n)
	}
}
