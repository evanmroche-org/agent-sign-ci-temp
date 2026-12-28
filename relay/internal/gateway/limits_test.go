package gateway

import (
	"fmt"
	"net/http"
	"net/netip"
	"strings"
	"testing"
	"time"

	"github.com/evanmroche/agent-sign/relay/internal/pushwire"
)

func (r *relay) pushes(t *testing.T, e *env, n int, status int) {
	t.Helper()
	text := map[int]string{200: "", 429: "slow_down", 410: "token_dead"}[status]
	for range n {
		want(t, "push", r.call(t, e, nil), status, text)
	}
}

// renew gives the relay a ticket that is good for the time of a long test.
func (r *relay) renew(e *env) { r.ticket.Exp = e.clock.now().Add(pushwire.TicketLife).Unix() }

func TestTicketLimits(t *testing.T) {
	e := newEnv(t)
	r := newRelay(e, token(1))
	for range ticketDay / ticketShort {
		r.pushes(t, e, ticketShort, 200)
		r.pushes(t, e, 1, 429)
		e.clock.add(shortTime)
	}
	w := r.call(t, e, nil)
	want(t, "day", w, 429, "slow_down")
	if left := day - 10*shortTime; w.Header().Get("Retry-After") != fmt.Sprint(int(left.Seconds())) {
		t.Errorf("Retry-After %s", w.Header().Get("Retry-After"))
	}
	// Another relay of the same phone has a ticket of its own.
	newRelay(e, token(1)).pushes(t, e, 1, 200)
	// A renewed ticket has the same ID, so it does not start again.
	r.renew(e)
	r.pushes(t, e, 1, 429)
	e.clock.add(day)
	e.tick()
	r.pushes(t, e, 1, 200)
}

func TestPhoneLimits(t *testing.T) {
	e := newEnv(t)
	for i := range phoneDay / phoneShort {
		a, b, c := newRelay(e, token(1)), newRelay(e, token(1)), newRelay(e, token(1))
		addr := fmt.Sprintf("192.0.2.%d:1", i)
		a.addr, b.addr, c.addr = addr, addr, addr
		a.pushes(t, e, ticketShort, 200)
		b.pushes(t, e, ticketShort, 200)
		c.pushes(t, e, 1, 429)
		e.clock.add(shortTime)
	}
	r := newRelay(e, token(1))
	r.pushes(t, e, 1, 429)
	newRelay(e, token(2)).pushes(t, e, 1, 200)
	e.clock.add(day)
	r.pushes(t, e, 1, 200)
}

func TestAddressLimits(t *testing.T) {
	e := newEnv(t)
	bad := func(addr string, status int) {
		t.Helper()
		r := newRelay(e, token(1))
		r.addr = addr
		w := do(e, r.request([]byte("{}"), testHost, e.clock.now()))
		want(t, addr, w, status, map[int]string{400: "bad_request", 429: "slow_down"}[status])
	}
	for i := range addressFails {
		bad(fmt.Sprintf("[2001:db8:1:%x::1]:1", i), 400)
	}
	bad("[2001:db8:1:ffff::1]:1", 429) // the same /48
	bad("[2001:db8:2::1]:1", 400)
	for range addressFails {
		bad("192.0.2.9:1", 400)
	}
	bad("[::ffff:192.0.2.9]:1", 429)
	bad("192.0.2.10:1", 400)
	e.clock.add(time.Hour)
	bad("192.0.2.9:1", 400)

	// Refused by a limit is not a failure, so only the number of calls stops these.
	r := newRelay(e, token(1))
	r.addr = "192.0.2.20:1"
	r.pushes(t, e, ticketShort, 200)
	r.pushes(t, e, addressCalls-ticketShort, 429)
	other := newRelay(e, token(2))
	other.addr = r.addr
	other.pushes(t, e, 1, 429)
	e.clock.add(time.Hour)
	other.pushes(t, e, 1, 200)
}

func TestDailyCap(t *testing.T) {
	e := newEnv(t, func(c *Config) { c.DailyCap = 3 })
	for i := range 3 {
		newRelay(e, token(i)).pushes(t, e, 1, 200)
	}
	newRelay(e, token(4)).pushes(t, e, 2, 429)
	if n := strings.Count(e.logs.String(), "alarm: the daily cap is reached"); n != 1 {
		t.Errorf("%d alarms", n)
	}
	e.clock.add(day)
	newRelay(e, token(4)).pushes(t, e, 1, 200)
}

func TestDeadTokens(t *testing.T) {
	e := newEnv(t)
	old := newRelay(e, token(1))
	old.addr = "192.0.2.200:1"
	old.pushes(t, e, 1, 200)
	e.apple(says(410, "Unregistered"))
	for i := range deadTokens {
		r := newRelay(e, token(100+i))
		r.addr = fmt.Sprintf("192.0.2.%d:1", i/addressFails)
		r.pushes(t, e, 1, 410)
	}
	e.apple(nil)
	fresh := newRelay(e, token(2))
	fresh.addr = "192.0.2.201:1"
	fresh.pushes(t, e, 1, 429)
	old.pushes(t, e, 1, 200)
	if !strings.Contains(e.logs.String(), "alarm: many dead push addresses") {
		t.Error("no alarm")
	}
	e.clock.add(time.Hour)
	fresh.pushes(t, e, 1, 200)
}

// The address comes from the configured header, and from no other.
func TestClientAddress(t *testing.T) {
	for _, c := range []struct {
		name, config string
		header       http.Header
		want         string
	}{
		{"socket", "", http.Header{"Fly-Client-Ip": {"198.51.100.1"}, "X-Forwarded-For": {"198.51.100.2"}}, "192.0.2.1"},
		{"header", "Fly-Client-Ip", http.Header{"Fly-Client-Ip": {"198.51.100.1"}, "X-Forwarded-For": {"198.51.100.2"}}, "198.51.100.1"},
		{"missing", "Fly-Client-Ip", http.Header{"X-Forwarded-For": {"198.51.100.2"}}, ""},
		{"two", "Fly-Client-Ip", http.Header{"Fly-Client-Ip": {"198.51.100.1", "198.51.100.2"}}, ""},
		{"list", "Fly-Client-Ip", http.Header{"Fly-Client-Ip": {"198.51.100.1, 198.51.100.2"}}, ""},
	} {
		e := newEnv(t, func(cfg *Config) { cfg.ClientHeader = c.config })
		got, ok := e.client(&http.Request{RemoteAddr: "192.0.2.1:9", Header: c.header})
		if ok != (c.want != "") || ok && got.String() != c.want {
			t.Errorf("%s: %v %v", c.name, got, ok)
		}
		if !ok {
			r := newRelay(e, token(1))
			req := r.request(r.body(t, e, nil), testHost, e.clock.now())
			for k, v := range c.header {
				req.Header[k] = v
			}
			want(t, c.name, do(e, req), 400, "bad_request")
		}
	}
}

// An attacker with many addresses, tickets, and phones cannot make the memory grow without end.
func TestTablesAreBounded(t *testing.T) {
	now := time.Unix(1797465600, 0)
	l := newLimits(maxCap)
	name := func(i int) (k key) { copy(k[:], fmt.Sprintf("%016d", i)); return k }
	known := l.addressKey(netip.MustParseAddr("192.0.2.1"))
	l.call(known, now)
	for i := range maxAddresses + 10 {
		l.call(name(i), now)
	}
	if len(l.addresses) != maxAddresses {
		t.Errorf("%d addresses", len(l.addresses))
	}
	if l.call(name(maxAddresses+20), now) != fullWait || l.call(known, now) != 0 {
		t.Error("a new address must wait, and a known one must not")
	}
	// The worst case: two caps in 24 hours.
	start := now
	for i := range 2*maxCap + 10 {
		if i == maxCap {
			now = now.Add(day - time.Second)
			l.total = window{}
		}
		l.take(known, name(i), name(i), name(i), now)
	}
	if len(l.nonces) > maxPushes || len(l.tickets) > maxPushes || len(l.phones) > maxPushes {
		t.Error(len(l.nonces), len(l.tickets), len(l.phones))
	}
	// Refused calls add nothing.
	n := len(l.nonces)
	for i := range 1000 {
		if v := l.take(known, name(-1-i), name(-1-i), name(-1-i), now); v.wait == 0 {
			t.Fatal("it passes")
		}
	}
	if len(l.nonces) != n || len(l.tickets) != n {
		t.Error("a refused call takes memory")
	}
	l.sweep(start.Add(day))
	if len(l.tickets) != maxCap || len(l.addresses) != 0 {
		t.Errorf("%d tickets, %d addresses", len(l.tickets), len(l.addresses))
	}
	l.sweep(start.Add(2 * day))
	if len(l.nonces)+len(l.tickets)+len(l.phones) != 0 {
		t.Error("entries stay")
	}
}

func TestTotals(t *testing.T) {
	e := newEnv(t)
	newRelay(e, token(1)).pushes(t, e, 2, 200)
	e.tick()
	if e.logs.String() != "" {
		t.Errorf("log: %s", e.logs)
	}
	e.clock.add(day)
	e.tick()
	e.tick()
	if e.logs.String() != "totals: ok=2\n" {
		t.Errorf("log: %s", e.logs)
	}
}
