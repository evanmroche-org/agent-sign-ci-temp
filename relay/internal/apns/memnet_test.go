package apns

import (
	"context"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"sync"
	"testing"
	"testing/synctest"
)

// waits runs f with a clock that jumps to the next timer when everything waits. So the real times of the client, as
// attemptTimeout and backoff, cost no time. In f, all connections must be in memory: use fakeAPNs and memNet.
func waits(t *testing.T, f func(t *testing.T)) {
	t.Helper()
	t.Parallel()
	synctest.Test(t, func(t *testing.T) {
		inMemory.Store(t, &memNet{listeners: map[string]*memListener{}})
		t.Cleanup(func() { inMemory.Delete(t) })
		f(t)
	})
}

// inMemory has the memNet of each test that waits runs.
var inMemory sync.Map

func netOf(t *testing.T) *memNet {
	if n, ok := inMemory.Load(t); ok {
		return n.(*memNet)
	}
	return nil
}

// memNet is a network in memory.
type memNet struct {
	mu        sync.Mutex
	listeners map[string]*memListener
}

type memAddr string

func (memAddr) Network() string  { return "tcp" }
func (a memAddr) String() string { return string(a) }

type memListener struct {
	addr  memAddr
	conns chan net.Conn
	done  chan struct{}
	once  sync.Once
}

func (l *memListener) Accept() (net.Conn, error) {
	select {
	case c := <-l.conns:
		return c, nil
	case <-l.done:
		return nil, net.ErrClosed
	}
}

func (l *memListener) Close() error   { l.once.Do(func() { close(l.done) }); return nil }
func (l *memListener) Addr() net.Addr { return l.addr }

func (n *memNet) listen(addr string) net.Listener {
	n.mu.Lock()
	defer n.mu.Unlock()
	l := &memListener{addr: memAddr(addr), conns: make(chan net.Conn), done: make(chan struct{})}
	n.listeners[addr] = l
	return l
}

func (n *memNet) dial(ctx context.Context, _, addr string) (net.Conn, error) {
	n.mu.Lock()
	l := n.listeners[addr]
	n.mu.Unlock()
	if l == nil {
		return nil, errors.New("connection refused: " + addr)
	}
	a, b := net.Pipe()
	client, server := newMemConn(a), newMemConn(b)
	err := errors.New("connection refused: " + addr)
	select {
	case l.conns <- server:
		return client, nil
	case <-l.done:
	case <-ctx.Done():
		err = ctx.Err()
	}
	client.Close()
	server.Close()
	return nil, err
}

// memConn is one end of a net.Pipe with a send buffer, as TCP has. Without it, TLS 1.3 stops: both ends write first.
type memConn struct {
	net.Conn
	out  chan []byte
	done chan struct{}
	once sync.Once
}

func newMemConn(c net.Conn) *memConn {
	m := &memConn{Conn: c, out: make(chan []byte, 1024), done: make(chan struct{})}
	go func() {
		defer c.Close()
		for {
			select {
			case b := <-m.out:
				if _, err := c.Write(b); err != nil {
					return
				}
			case <-m.done:
				if len(m.out) == 0 {
					return
				}
			}
		}
	}()
	return m
}

func (m *memConn) Write(b []byte) (int, error) {
	select {
	case <-m.done:
		return 0, net.ErrClosed
	default:
	}
	select {
	case m.out <- append([]byte(nil), b...):
		return len(b), nil
	case <-m.done:
		return 0, net.ErrClosed
	}
}

// Close sends what is in the buffer, for as long as the other end reads.
func (m *memConn) Close() error { m.once.Do(func() { close(m.done) }); return nil }

// startTLS starts srv and returns the client for it. In waits, the network is in memory.
func startTLS(t *testing.T, srv *httptest.Server) *http.Client {
	t.Helper()
	n := netOf(t)
	if n == nil {
		srv.StartTLS()
		return srv.Client()
	}
	addr := srv.Listener.Addr().String() // a free one
	srv.Listener.Close()
	srv.Listener = n.listen(addr)
	srv.StartTLS()
	c := srv.Client()
	c.Transport.(*http.Transport).DialContext = n.dial
	return c
}
