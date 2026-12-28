package gateway

import (
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"net/netip"
	"sync"
	"time"
)

// The limits (design: "The push service").
const (
	shortTime = 10 * time.Minute
	day       = 24 * time.Hour

	ticketShort, ticketDay = 20, 200
	phoneShort, phoneDay   = 40, 400
	addressCalls           = 600 // an hour
	addressFails           = 60  // an hour
	deadTokens             = 200 // an hour, for all callers

	// nonceLife is longer than a call can stay good: its time can be 2 minutes ahead, and then it
	// is good for 4 minutes.
	nonceLife = 5 * time.Minute
	// fullWait is what a caller waits when a table has no room.
	fullWait = time.Minute
)

// The most entries of each table. A push that passes adds one entry to each table but addresses.
// The daily cap can pass twice in 24 hours, so it alone never fills them.
const (
	maxAddresses = 100000
	maxPushes    = 2 * maxCap
)

// window counts in a fixed time that starts with the first use.
type window struct {
	start time.Time
	n     int
}

// wait returns 0 when there is room for one more, or the time until there is.
func (w *window) wait(now time.Time, most int, per time.Duration) time.Duration {
	if w.over(now, per) {
		*w = window{start: now}
	}
	if w.n < most {
		return 0
	}
	return per - now.Sub(w.start)
}

func (w *window) over(now time.Time, per time.Duration) bool {
	age := now.Sub(w.start)
	return age < 0 || age >= per
}

// key stands for an address, a ticket, a phone, or a nonce. It is a keyed hash, so the memory holds
// none of them in the clear.
type key [16]byte

type address struct {
	calls, fails window
	// good is when Apple last took a push from here.
	good time.Time
}

type pushes struct{ short, day window }

type limits struct {
	secret []byte
	cap    int

	mu        sync.Mutex
	addresses map[key]address
	tickets   map[key]pushes
	phones    map[key]pushes
	nonces    map[key]time.Time
	total     window
	dead      window
}

func newLimits(dailyCap int) *limits {
	secret := make([]byte, 32)
	rand.Read(secret)
	return &limits{secret: secret, cap: dailyCap, addresses: map[key]address{}, tickets: map[key]pushes{},
		phones: map[key]pushes{}, nonces: map[key]time.Time{}}
}

func (l *limits) key(kind, value string) (k key) {
	m := hmac.New(sha256.New, l.secret)
	m.Write([]byte(kind + "\n" + value))
	copy(k[:], m.Sum(nil))
	return k
}

// addressKey makes one key of an IPv6 /48, because one customer often has a whole /48.
func (l *limits) addressKey(a netip.Addr) key {
	a = a.Unmap().WithZone("")
	if a.Is6() {
		p, _ := a.Prefix(48)
		a = p.Addr()
	}
	return l.key("address", a.String())
}

// call counts a call from an address, and returns how long the caller must wait.
func (l *limits) call(from key, now time.Time) time.Duration {
	l.mu.Lock()
	defer l.mu.Unlock()
	a, known := l.addresses[from]
	if !known && len(l.addresses) >= maxAddresses {
		return fullWait
	}
	wait := max(a.calls.wait(now, addressCalls, time.Hour), a.fails.wait(now, addressFails, time.Hour))
	if wait == 0 {
		a.calls.n++
	}
	l.addresses[from] = a
	return wait
}

// change updates the entry of an address that call has made.
func (l *limits) change(from key, f func(*address)) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if a, ok := l.addresses[from]; ok {
		f(&a)
		l.addresses[from] = a
	}
}

func (l *limits) failed(from key, now time.Time) {
	l.change(from, func(a *address) {
		a.fails.wait(now, addressFails, time.Hour)
		a.fails.n++
	})
}

func (l *limits) passed(from key, now time.Time) {
	l.change(from, func(a *address) { a.good = now })
}

// deadToken counts a token that Apple does not know. It is true when new addresses must wait now.
func (l *limits) deadToken(now time.Time) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.dead.wait(now, deadTokens, time.Hour)
	l.dead.n++
	return l.dead.n >= deadTokens
}

// verdict is what take says about a push.
type verdict struct {
	replay bool
	wait   time.Duration
	capped bool // the daily cap is the cause of wait
}

// take looks at the nonce and then at each limit. It keeps the nonce and counts the push only when
// all of them pass. So a refused call takes no memory, and its copy can do no more than the call.
func (l *limits) take(from, nonce, ticket, phone key, now time.Time) verdict {
	l.mu.Lock()
	defer l.mu.Unlock()
	if _, seen := l.nonces[nonce]; seen {
		return verdict{replay: true}
	}
	t, p := l.tickets[ticket], l.phones[phone]
	wait := max(t.short.wait(now, ticketShort, shortTime), t.day.wait(now, ticketDay, day),
		p.short.wait(now, phoneShort, shortTime), p.day.wait(now, phoneDay, day))
	if w := l.dead.wait(now, deadTokens, time.Hour); w > 0 {
		if good := l.addresses[from].good; good.IsZero() || now.Sub(good) >= day {
			wait = max(wait, w)
		}
	}
	if len(l.nonces) >= maxPushes || len(l.tickets) >= maxPushes || len(l.phones) >= maxPushes {
		wait = max(wait, fullWait)
	}
	if wait > 0 {
		return verdict{wait: wait}
	}
	if w := l.total.wait(now, l.cap, day); w > 0 {
		return verdict{wait: w, capped: true}
	}
	for _, w := range []*window{&t.short, &t.day, &p.short, &p.day, &l.total} {
		w.n++
	}
	l.tickets[ticket], l.phones[phone], l.nonces[nonce] = t, p, now
	return verdict{}
}

// sweep forgets what no longer counts. It runs each minute.
func (l *limits) sweep(now time.Time) {
	l.mu.Lock()
	defer l.mu.Unlock()
	for k, a := range l.addresses {
		if a.calls.over(now, time.Hour) && a.fails.over(now, time.Hour) && now.Sub(a.good) >= day {
			delete(l.addresses, k)
		}
	}
	for _, m := range []map[key]pushes{l.tickets, l.phones} {
		for k, p := range m {
			if p.day.over(now, day) {
				delete(m, k)
			}
		}
	}
	for k, at := range l.nonces {
		if now.Sub(at) >= nonceLife {
			delete(l.nonces, k)
		}
	}
}
