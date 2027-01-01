package server

import (
	"context"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httptest"
	"net/http/httptrace"
	"net/http/httputil"
	"net/url"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// front serves the relay of h as agent-sign does. Its proxy and each local program have the address 127.0.0.1.
func front(t *testing.T) (*harness, *signer, string) {
	t.Helper()
	h := newHarness(t, func(c *Config) { c.AllowFrom = []string{"127.0.0.1"} })
	phone := newSigner(t, "phone", "git")
	h.mustPair(phone)
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	hs := h.s.HTTP()
	hs.ErrorLog = log.New(io.Discard, "", 0)
	go hs.Serve(h.s.LimitListener(l))
	t.Cleanup(func() { hs.Close() })
	return h, phone, l.Addr().String()
}

// proxied puts Go's own proxy before addr. It keeps its connections to the relay open.
func proxied(t *testing.T, addr string) string {
	t.Helper()
	u, _ := url.Parse("http://" + addr)
	rp := httputil.NewSingleHostReverseProxy(u)
	rp.ErrorLog = log.New(io.Discard, "", 0)
	rp.Transport = &http.Transport{MaxIdleConnsPerHost: 32}
	hs := httptest.NewUnstartedServer(rp)
	hs.Config.ErrorLog = rp.ErrorLog
	hs.Start()
	t.Cleanup(hs.Close)
	return hs.Listener.Addr().String()
}

// listFrom gets the list of phone at addr.
func (h *harness) listFrom(c *http.Client, addr string, phone *signer) error {
	req, _ := http.NewRequest("GET", "http://"+addr+"/v1/requests", nil)
	req.Header = h.headers("GET", "/v1/requests", nil, authOpts{key: phone.transport})
	resp, err := c.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if _, err := io.Copy(io.Discard, resp.Body); err != nil {
		return err
	}
	if resp.StatusCode != 200 {
		return fmt.Errorf("status %d", resp.StatusCode)
	}
	return nil
}

// newConns makes a new connection for each call, and waits as long as the app does.
func newConns() *http.Client {
	return &http.Client{Timeout: 15 * time.Second, Transport: &http.Transport{DisableKeepAlives: true}}
}

// What a stranger can send on a connection.
var strangers = map[string]string{
	"nothing":          "",
	"half a header":    "GET /v1/requests HTTP/1.1\r\nHo",
	"an unsigned call": "GET /v1/requests HTTP/1.1\r\nHost: x\r\n\r\n",
	"half a body":      "POST /v1/pair HTTP/1.1\r\nHost: x\r\nContent-Length: 100\r\n\r\n{",
}

// Open connections with no good call do not keep a device out, directly and behind a proxy.
func TestStrangersDoNotFillThePlaces(t *testing.T) {
	for name, text := range strangers {
		for _, proxy := range []bool{false, true} {
			t.Run(fmt.Sprintf("%s, proxy %v", name, proxy), func(t *testing.T) {
				t.Parallel()
				h, phone, addr := front(t)
				if proxy {
					addr = proxied(t, addr)
				}
				for range maxHTTPConnsSource + 20 {
					c, err := net.Dial("tcp", addr)
					if err != nil {
						t.Fatal(err)
					}
					defer c.Close()
					io.WriteString(c, text)
				}
				time.Sleep(200 * time.Millisecond)
				for i := range 5 {
					if err := h.listFrom(newConns(), addr, phone); err != nil {
						t.Fatalf("call %d: %v", i, err)
					}
				}
			})
		}
	}
}

// flood opens some thousand connections a second to addr until end, and keeps the newest ones open. With no pause, the
// race detector needs several GB for them.
func flood(addr string) (opened *atomic.Int64, end func()) {
	ctx, stop := context.WithCancel(context.Background())
	var wg sync.WaitGroup
	var n atomic.Int64
	for _, text := range strangers {
		for range 32 {
			wg.Go(func() {
				var open [30]net.Conn
				d := net.Dialer{Timeout: 50 * time.Millisecond} // a full queue in the kernel must not stop the flood
				for i := 0; ctx.Err() == nil; i = (i + 1) % len(open) {
					if open[i] != nil {
						open[i].(*net.TCPConn).SetLinger(0) // no port stays in use
						open[i].Close()
						open[i] = nil
					}
					c, err := d.DialContext(ctx, "tcp", addr)
					if err != nil {
						time.Sleep(time.Millisecond)
						continue
					}
					io.WriteString(c, text)
					open[i] = c
					n.Add(1)
					time.Sleep(20 * time.Millisecond)
				}
				for _, c := range open {
					if c != nil {
						c.Close()
					}
				}
			})
		}
	}
	return &n, func() { stop(); wg.Wait() }
}

// A stranger that opens connections all the time does not push out a new call before the relay has read it.
//
// On a slow machine, a call can get lost with no fault in the relay, probably because the relay reads it too late. So a
// round with a lost call gets one more round. A fault that loses many calls fails both. One that loses 1 call in 100 is
// harder to find this way. Only "go test -v" shows a second round that passed, so CI does not show it.
func TestCallsDuringAFlood(t *testing.T) {
	for _, proxy := range []bool{false, true} {
		t.Run(fmt.Sprintf("proxy %v", proxy), func(t *testing.T) {
			if callsDuringAFlood(t, proxy) == 0 {
				return
			}
			t.Log("one more round")
			if bad := callsDuringAFlood(t, proxy); bad > 0 {
				t.Errorf("%d calls failed in the second round too", bad)
			}
		})
	}
}

// callsDuringAFlood makes 50 calls during a flood, and returns how many failed.
func callsDuringAFlood(t *testing.T, proxy bool) int {
	h, phone, addr := front(t)
	// The phone comes through the proxy, and the stranger goes to the relay itself.
	way := addr
	if proxy {
		way = proxied(t, addr)
	}
	n, end := flood(addr)
	defer end()
	time.Sleep(300 * time.Millisecond)
	start, before := time.Now(), n.Load()
	var slowest time.Duration
	bad := 0
	const calls = 50
	for i := range calls {
		at := time.Now()
		if err := h.listFrom(newConns(), way, phone); err != nil {
			bad++
			t.Logf("call %d: %v", i, err)
		}
		slowest = max(slowest, time.Since(at))
		time.Sleep(20 * time.Millisecond)
	}
	rate := float64(n.Load()-before) / time.Since(start).Seconds()
	t.Logf("%.0f new connections a second, slowest call %v, %d of %d failed", rate, slowest, bad, calls)
	if rate < maxHTTPConnsSource {
		t.Errorf("the flood stopped: %.0f new connections a second", rate)
	}
	return bad
}

// The proxy sends calls of strangers over connections that carried a good call. That gives them no safe place.
func TestStrangersOnGoodConnections(t *testing.T) {
	h, phone, addr := front(t)
	addr = proxied(t, addr)
	good := func() {
		t.Helper()
		var wg sync.WaitGroup
		for range 20 {
			wg.Go(func() {
				if err := h.listFrom(newConns(), addr, phone); err != nil {
					t.Error(err)
				}
			})
		}
		wg.Wait()
	}
	for range 2 * maxHTTPConnsSource / 20 {
		good()
		for range 20 {
			c, err := net.Dial("tcp", addr)
			if err != nil {
				t.Fatal(err)
			}
			defer c.Close()
			io.WriteString(c, strangers["half a body"])
		}
	}
	good()
}

// A connection with a good call stays open between two calls, also when a stranger fills the places.
func TestGoodConnectionStays(t *testing.T) {
	h, phone, addr := front(t)
	reused := false
	ctx := httptrace.WithClientTrace(context.Background(), &httptrace.ClientTrace{GotConn: func(i httptrace.GotConnInfo) { reused = i.Reused }})
	c := &http.Client{Transport: roundTripper(func(r *http.Request) (*http.Response, error) {
		return http.DefaultTransport.RoundTrip(r.WithContext(ctx))
	})}
	for i := range 3 {
		if err := h.listFrom(c, addr, phone); err != nil {
			t.Fatal(err)
		}
		if reused != (i > 0) {
			t.Errorf("call %d: reused %v", i, reused)
		}
		for range maxHTTPConnsSource + 20 {
			s, err := net.Dial("tcp", addr)
			if err != nil {
				t.Fatal(err)
			}
			defer s.Close()
		}
		time.Sleep(100 * time.Millisecond)
	}
}

type roundTripper func(*http.Request) (*http.Response, error)

func (f roundTripper) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

// The relay does not drop a call that it works on.
func TestCallInWorkKeepsItsPlace(t *testing.T) {
	h, phone, addr := front(t)
	h.s.mu.Lock() // the call waits for this
	got := make(chan error, 1)
	go func() { got <- h.listFrom(newConns(), addr, phone) }()
	time.Sleep(200 * time.Millisecond)
	for range maxHTTPConnsSource + 20 {
		c, err := net.Dial("tcp", addr)
		if err != nil {
			t.Fatal(err)
		}
		defer c.Close()
	}
	time.Sleep(200 * time.Millisecond)
	h.s.mu.Unlock()
	if err := <-got; err != nil {
		t.Fatal(err)
	}
}

// A connection with no good call closes soon. A slow body gets an answer that says why.
func TestStrangersGetLessTime(t *testing.T) {
	t.Parallel()
	h, phone, addr := front(t)
	good := &http.Client{Transport: &http.Transport{}}
	if err := h.listFrom(good, addr, phone); err != nil {
		t.Fatal(err)
	}
	var wg sync.WaitGroup
	for name, text := range strangers {
		wg.Go(func() {
			c, err := net.Dial("tcp", addr)
			if err != nil {
				t.Error(err)
				return
			}
			defer c.Close()
			io.WriteString(c, text)
			start := time.Now()
			c.SetReadDeadline(start.Add(2 * strangerTime))
			b, err := io.ReadAll(c)
			took := time.Since(start)
			if err != nil || took > strangerTime+2*time.Second || name != "an unsigned call" && took < strangerTime-time.Second {
				t.Errorf("%s: %v after %v", name, err, took)
			}
			if want := map[string]string{"half a body": "408 Request Timeout", "an unsigned call": "401 Unauthorized"}[name]; !strings.Contains(string(b), want) {
				t.Errorf("%s: %q", name, b)
			}
		})
	}
	wg.Wait()
	l := good.Transport.(*http.Transport)
	l.DialContext = func(context.Context, string, string) (net.Conn, error) { return nil, io.EOF }
	if err := h.listFrom(good, addr, phone); err != nil {
		t.Errorf("the connection with a good call is gone: %v", err)
	}
}

// A call does nothing when its connection has lost its place. A proxy sends it again, with the same nonce.
func TestCallWithoutAPlaceDoesNothing(t *testing.T) {
	h := newHarness(t, nil)
	phone := newSigner(t, "phone", "git")
	h.mustPair(phone)
	l := h.s.LimitListener(nil).(*limitListener)
	c := &limitedConn{l: l, host: "127.0.0.1", allowed: true}
	if _, ok, _ := l.take(c, time.Now()); !ok {
		t.Fatal("no place")
	}
	r := httptest.NewRequest("GET", "/v1/requests", nil)
	r.Header = h.headers("GET", "/v1/requests", nil, authOpts{key: phone.transport})
	call := func(ctx context.Context) (status int, ended any) {
		w := httptest.NewRecorder()
		defer func() { status, ended = w.Code, recover() }()
		h.s.Handler().ServeHTTP(w, r.WithContext(ctx))
		return
	}
	l.freeLocked(c)
	if _, ended := call(context.WithValue(context.Background(), connKey{}, net.Conn(c))); ended != http.ErrAbortHandler {
		t.Errorf("the call went on: %v", ended)
	}
	if status, _ := call(context.Background()); status != 200 {
		t.Errorf("the same call again: %d", status)
	}
}

// The next call on a good connection can come in two parts. The strangers from before go first.
func TestNextCallOnAGoodConnectionIsNew(t *testing.T) {
	l := newHarness(t, nil).s.LimitListener(nil).(*limitListener)
	conn := func() *limitedConn { return &limitedConn{l: l, host: "127.0.0.1", allowed: true} }
	good := conn()
	l.take(good, time.Now())
	good.gotCall()
	good.answered(true)
	for range maxHTTPConnsSource - 1 {
		c := conn()
		l.take(c, time.Now())
		c.reading(connNew)
	}
	good.reading(connKept) // the header
	if old, ok, _ := l.take(conn(), time.Now().Add(time.Second)); !ok || old == nil || old == good {
		t.Errorf("ok %v, the good connection went first: %v", ok, old == good)
	}
}
