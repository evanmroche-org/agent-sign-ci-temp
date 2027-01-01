package server

import (
	"net"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/crypto/ssh/agent"

	"github.com/evanmroche/agent-sign/relay/internal/caller"
	"github.com/evanmroche/agent-sign/relay/internal/pushwire"
)

// One uid uses at most its share of what the push service takes for the ticket, in each window and each day.
// The others still get their banners, and its own requests go on without one.
func TestPushShareOfOneUID(t *testing.T) {
	h, phone, g, _ := gatewayPhone(t)
	g.call = make(chan struct{}, 1000)
	h.s.rateMax, h.s.rateWindow = 1000, 10*time.Minute
	h.s.gateway.now = time.Now // the fake service has the real time
	var uid atomic.Uint32
	h.s.agent.lookup = func(*net.UnixConn) (caller.Info, error) { return caller.Info{UID: uid.Load()}, nil }
	off := movableClock(h)
	clients := map[uint32]agent.ExtendedAgent{}
	for _, u := range []uint32{1, 2} {
		uid.Store(u)
		clients[u] = h.client()
		if _, err := clients[u].List(); err != nil { // now the relay knows its uid
			t.Fatal(err)
		}
	}

	// request makes one request, and says if the phone got a push for it.
	request := func(as uint32) bool {
		t.Helper()
		before := len(g.tries())
		ch := asyncSign(clients[as], phone.pub("login"), []byte("data"))
		var id string
		eventually(t, "the request", func() bool {
			h.s.mu.Lock()
			defer h.s.mu.Unlock()
			for _, r := range h.s.reqs {
				if r.State == StatePending {
					id = r.ID
				}
			}
			return id != ""
		})
		eventually(t, "a push, or the line that there is none", func() bool {
			return len(g.tries()) > before || strings.Contains(h.logs.String(), "no push id="+id)
		})
		if st, b := h.at(phone, h.s.Now().Unix(), "POST", "/v1/requests/"+id+"/answer", `{"approve":false}`); st != 200 {
			t.Fatalf("answer: %d %s", st, b)
		}
		waitResult(t, ch)
		return len(g.tries()) > before
	}

	// All at the end of one window, and then all at the start of the next one.
	var sent []time.Time
	for step := range 60 {
		for range userShort + 2 {
			if request(1) {
				sent = append(sent, h.s.Now())
			}
		}
		if step == 0 && !request(2) {
			t.Error("the other uid gets no push in the first window")
		}
		off.Add(int64(pushwire.ShortTime / 2))
	}
	most := func(per time.Duration) (n int) {
		for i := range sent {
			k := 0
			for _, x := range sent[i:] {
				if x.Sub(sent[i]) <= per {
					k++
				}
			}
			n = max(n, k)
		}
		return n
	}
	if n := most(pushwire.ShortTime); n != userShort {
		t.Errorf("%d pushes in one window", n)
	}
	if n := most(pushwire.Day); n != userDay {
		t.Errorf("%d pushes in one day", n)
	}
	if !request(2) {
		t.Error("the other uid gets no push at the end of the day")
	}
	off.Add(int64(sent[0].Add(pushwire.Day + 2*time.Minute).Sub(h.s.Now())))
	if !request(1) {
		t.Error("no push on the next day")
	}
	// Nothing stays in memory.
	off.Add(int64(2 * pushwire.Day))
	h.s.Sweep()
	h.s.mu.Lock()
	defer h.s.mu.Unlock()
	if n := len(h.s.pushLog); n != 0 {
		t.Errorf("%d entries stay", n)
	}
}
