package gateway

import (
	"fmt"
	"net/netip"
	"testing"
	"time"
)

// strangers are two tickets of a phone that send as much as they can.
func strangers(e *env, phone int) (send func(*testing.T)) {
	a, b := newRelay(e, token(phone)), newRelay(e, token(phone))
	a.addr, b.addr = "192.0.2.77:1", "192.0.2.78:1"
	return func(t *testing.T) {
		t.Helper()
		for _, r := range []*relay{a, b} {
			for r.call(t, e, nil).Code == 200 {
			}
		}
	}
}

// useUp sends pushes with two tickets of the phone until its day is over. It takes 90 minutes.
func useUp(t *testing.T, e *env, phone int) {
	t.Helper()
	send := strangers(e, phone)
	for range phoneDay/phoneShort - 1 {
		send(t)
		e.clock.add(shortTime)
	}
	send(t)
	newRelay(e, token(phone)).pushes(t, e, 1, 429)
}

// Two other tickets of a phone do not silence a relay that the phone uses.
func TestReserveOfAKnownTicket(t *testing.T) {
	e := newEnv(t)
	honest, send := newRelay(e, token(1)), strangers(e, 1)
	for i := range int(3 * day / shortTime) {
		if i%36 == 0 { // each 6 hours, before and after the strangers use up the day
			honest.pushes(t, e, 1, 200)
		}
		send(t)
		e.clock.add(shortTime)
		e.tick()
	}
	// Its places come back in each short time, and end for the day.
	n := 0
	for range day / shortTime {
		send(t)
		got := 0
		for honest.call(t, e, nil).Code == 200 {
			got++
		}
		if got > reserveShort {
			t.Fatalf("%d pushes at one time", got)
		}
		n += got
		e.clock.add(shortTime)
	}
	if n < reserveDay || n > 2*reserveDay {
		t.Errorf("%d pushes in a day", n)
	}
	// It ends when the phone does not use the relay for a day.
	e.clock.add(knownLife)
	e.tick()
	useUp(t, e, 1)
	honest.pushes(t, e, 1, 429)
	// The limit of the ticket itself still counts.
	e.clock.add(day)
	honest.pushes(t, e, ticketShort, 200)
	honest.pushes(t, e, 1, 429)
}

// A push that no phone got gives its place in the reserve back.
func TestReserveComesBack(t *testing.T) {
	e := newEnv(t)
	honest := newRelay(e, token(1))
	honest.pushes(t, e, 1, 200)
	e.clock.add(shortTime)
	useUp(t, e, 1)
	e.apple(says(500, "InternalServerError"))
	for range 2 * reserveShort {
		want(t, "Apple has a problem", honest.call(t, e, nil), 502, "apple")
	}
	e.apple(nil)
	honest.pushes(t, e, reserveShort, 200)
	honest.pushes(t, e, 1, 429)
}

// The reserve has few places for each phone, and few in all. Nobody can take the place of a ticket that has one.
func TestReserveIsBounded(t *testing.T) {
	e := newEnv(t)
	honest := newRelay(e, token(1))
	honest.pushes(t, e, 1, 200)
	for range 3 * maxKnown {
		newRelay(e, token(1)).pushes(t, e, 1, 200)
	}
	if n := e.limits.knownTotal; n != maxKnown {
		t.Errorf("%d known tickets of one phone", n)
	}
	e.clock.add(shortTime)
	useUp(t, e, 1)
	honest.pushes(t, e, 1, 200)

	l := newLimits(maxCap)
	now := time.Unix(1797465600, 0)
	from, _ := l.begin(netip.MustParseAddr("192.0.2.1"), now)
	for i := range maxKnownTotal + 10 {
		var k key
		copy(k[:], fmt.Sprintf("%016d", i))
		p := &push{ticket: k, phone: k}
		l.pushed(from, p, goodPush, now)
	}
	if l.knownTotal != maxKnownTotal || len(l.known) != maxKnownTotal {
		t.Errorf("%d known tickets, %d phones", l.knownTotal, len(l.known))
	}
	l.sweep(now.Add(knownLife))
	if l.knownTotal != 0 || len(l.known) != 0 {
		t.Errorf("%d known tickets stay, %d phones", l.knownTotal, len(l.known))
	}
}
