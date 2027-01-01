package server

import (
	"container/list"
	"context"
	"net"
	"net/http"
	"sync"
	"time"
)

// Limits on open HTTP connections. A reverse proxy gives every device one
// source address, so the limit per source is generous.
const (
	maxHTTPConns       = 4096
	maxHTTPConnsSource = 256
	// A source that allow_from refuses still gets the signed 403, but only a few
	// connections, so it cannot use up the places of the others.
	maxHTTPConnsRefused = 32
)

const (
	// connChance is how long a connection keeps its place at least, for a call that has not come in whole. A proxy on
	// this machine sends the call at once. A longer time makes the new connections wait in the kernel, and when its
	// queue is full too, a good one waits for a second or more.
	connChance = 5 * time.Millisecond
	// connWait is the longest wait for a place. The other connections wait in the kernel in that time.
	connWait = time.Second
	// strangerTime is the longest wait for data on a connection with no good call yet.
	strangerTime = 5 * time.Second
)

// HTTP returns the web server for the phone's API. Serve it on a LimitListener.
func (s *Server) HTTP() *http.Server {
	return &http.Server{
		Handler:           s.Handler(),
		ConnContext:       func(ctx context.Context, c net.Conn) context.Context { return context.WithValue(ctx, connKey{}, c) },
		ReadHeaderTimeout: 10 * time.Second,
		ReadTimeout:       30 * time.Second,
		WriteTimeout:      30 * time.Second,
		IdleTimeout:       120 * time.Second,
		MaxHeaderBytes:    16 << 10,
	}
}

// LimitListener keeps the number of open connections under the limits. When a source, or the relay, has too
// many, the oldest one that had its chance to make a good call makes room for the new one. Without the limits,
// idle connections could use up the file descriptors.
func (s *Server) LimitListener(l net.Listener) net.Listener {
	return &limitListener{Listener: l, s: s, open: map[string]int{}, conns: list.New()}
}

type limitListener struct {
	net.Listener
	s *Server

	mu      sync.Mutex
	open    map[string]int // open connections per source address
	total   int
	refused int        // open connections from sources that allow_from refuses
	conns   *list.List // the *limitedConn of the allowed sources, the oldest first
}

func (l *limitListener) Accept() (net.Conn, error) {
	for {
		nc, err := l.Listener.Accept()
		if err != nil {
			return nil, err
		}
		addr := nc.RemoteAddr().String()
		host, _, err := net.SplitHostPort(addr)
		if err != nil {
			host = addr
		}
		c := &limitedConn{Conn: nc, l: l, host: host, allowed: l.s.allowed(addr)}
		if l.admit(c) {
			return c, nil
		}
		nc.Close()
		l.logFull("http refused: too many connections", addr)
	}
}

func (l *limitListener) logFull(what, addr string) {
	if ok, n := l.s.refusals.allow(what, l.s.Now()); ok {
		l.s.Log.Printf("%s from=%s (%d more since the last line)", what, addr, n)
	}
}

// admit gives c a place. It waits a short time when each connection in the way still has its chance.
func (l *limitListener) admit(c *limitedConn) bool {
	for end := time.Now().Add(connWait); ; time.Sleep(time.Millisecond) {
		old, ok, wait := l.take(c, time.Now())
		if old != nil {
			old.Conn.Close()
			l.logFull("http closed: too many connections, so the oldest one with no good call went", old.RemoteAddr().String())
		}
		if ok || !wait || time.Now().After(end) {
			return ok
		}
	}
}

// take gives c a place when there is one. old is the connection that lost its place to c: close it. wait says
// that another try can help.
func (l *limitListener) take(c *limitedConn, now time.Time) (old *limitedConn, ok, wait bool) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if !c.allowed {
		if l.refused >= maxHTTPConnsRefused {
			return nil, false, false
		}
		l.refused++
		return nil, true, false
	}
	if sourceFull := l.open[c.host] >= maxHTTPConnsSource; sourceFull || l.total >= maxHTTPConns {
		for e := l.conns.Front(); e != nil && old == nil; e = e.Next() {
			o := e.Value.(*limitedConn)
			switch {
			case sourceFull && o.host != c.host, o.state == connKept:
			case o.state == connReading && !now.Before(o.due):
				old = o
			default:
				wait = true
			}
		}
		if old == nil {
			return nil, false, wait
		}
		l.freeLocked(old)
	}
	l.total++
	l.open[c.host]++
	c.place = l.conns.PushBack(c)
	return old, true, false
}

func (l *limitListener) freeLocked(c *limitedConn) {
	if c.freed {
		return
	}
	c.freed = true
	if !c.allowed {
		l.refused--
		return
	}
	l.conns.Remove(c.place)
	l.total--
	if l.open[c.host]--; l.open[c.host] <= 0 {
		delete(l.open, c.host)
	}
}

type connState int

const (
	connNew     connState = iota // the relay does not read from it yet
	connReading                  // a call is due, or an answer to a bad call is on its way out
	connBusy                     // the relay has the whole call, and works on the answer
	connKept                     // the last call was good, and no other one has started
)

// limitedConn is one connection with a place. The proxy sends calls of strangers over a connection that carried a
// good call, so a good call makes it safe only until the next one starts.
type limitedConn struct {
	net.Conn
	l       *limitListener
	host    string
	allowed bool

	// Guard these with l.mu.
	place *list.Element
	freed bool
	state connState
	due   time.Time // in connReading: when its chance is over
	good  bool      // it carried a good call
}

type connKey struct{}

// connOf returns the connection of a call, or nil without a LimitListener.
func connOf(r *http.Request) *limitedConn {
	c, _ := r.Context().Value(connKey{}).(*limitedConn)
	return c
}

// reading starts the chance of c, if it is in the state from.
func (c *limitedConn) reading(from connState) {
	c.l.mu.Lock()
	defer c.l.mu.Unlock()
	if c.state == from {
		c.state, c.due = connReading, time.Now().Add(connChance)
		if from == connKept && !c.freed && c.place != nil {
			// The body can come later than the header. So this one is not the oldest one after a good call.
			c.l.conns.MoveToBack(c.place)
		}
	}
}

// gotCall says that the whole call is here. The connection keeps its place until the answer. It returns false when
// the connection has lost its place already.
func (c *limitedConn) gotCall() bool {
	if c == nil {
		return true
	}
	c.l.mu.Lock()
	defer c.l.mu.Unlock()
	c.state = connBusy
	return !c.freed
}

// answered says that the relay has the answer. good: a paired device made the call.
func (c *limitedConn) answered(good bool) {
	if c == nil {
		return
	}
	c.l.mu.Lock()
	defer c.l.mu.Unlock()
	if good {
		c.state, c.good = connKept, true
	} else {
		c.state, c.due = connReading, time.Now().Add(connChance)
	}
}

func (c *limitedConn) Read(b []byte) (int, error) {
	// The chance starts here and not in Accept, so it also holds when the relay is slow to get here.
	c.reading(connNew)
	n, err := c.Conn.Read(b)
	if n > 0 {
		c.reading(connKept)
	}
	return n, err
}

// SetReadDeadline gives a connection with no good call less time than net/http asks for: for the header, and for the body.
func (c *limitedConn) SetReadDeadline(t time.Time) error {
	c.l.mu.Lock()
	good := c.good
	c.l.mu.Unlock()
	if most := time.Now().Add(strangerTime); !good && (t.IsZero() || t.After(most)) {
		t = most
	}
	return c.Conn.SetReadDeadline(t)
}

func (c *limitedConn) Close() error {
	c.l.mu.Lock()
	c.l.freeLocked(c)
	c.l.mu.Unlock()
	return c.Conn.Close()
}
