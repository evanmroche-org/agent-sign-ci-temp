package gateway

import (
	"bufio"
	"bytes"
	"crypto/ecdh"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/evanmroche/agent-sign/relay/internal/pushwire"
)

// listen starts the real web server of e. Each call names its address in a header.
func listen(t *testing.T, change ...func(*Config)) (*env, string) {
	t.Helper()
	e := newEnv(t, append(change, func(c *Config) { c.ClientHeader = "Fly-Client-Ip" })...)
	l, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	srv := e.HTTP()
	go srv.Serve(l)
	t.Cleanup(func() { srv.Close() })
	return e, l.Addr().String()
}

// slowCall sends the headers of a call and one byte of its body. It returns the status, or 0 when
// no answer comes in 4 seconds.
func slowCall(t *testing.T, server, line, addr string) (status int, took time.Duration) {
	conn, err := net.Dial("tcp4", server)
	if err != nil {
		t.Error(err)
		return 0, 0
	}
	defer conn.Close()
	start := time.Now()
	conn.SetDeadline(start.Add(4 * time.Second))
	fmt.Fprintf(conn, "%s HTTP/1.1\r\nHost: x\r\nFly-Client-IP: %s\r\nContent-Length: 1000\r\n\r\n{", line, addr)
	resp, err := http.ReadResponse(bufio.NewReader(conn), nil)
	if err != nil {
		return 0, time.Since(start)
	}
	resp.Body.Close()
	return resp.StatusCode, time.Since(start)
}

// Not parallel, as the next one: they have a limit of one second, so no other test may use the processors.
func TestSlowBodiesOfOneAddress(t *testing.T) {
	e, server := listen(t)
	var mu sync.Mutex
	got := map[int]int{}
	var wg sync.WaitGroup
	for range 12 {
		wg.Go(func() {
			status, took := slowCall(t, server, "POST /v1/push", "192.0.2.1")
			mu.Lock()
			defer mu.Unlock()
			got[status]++
			if status == 503 && took > time.Second {
				t.Errorf("a refused call stays open for %v", took)
			}
		})
	}
	wg.Wait()
	// 5 calls are open at one time, and each ends after 2 seconds.
	if got[400] != 5 || got[503] != 7 {
		t.Errorf("answers: %v", got)
	}
	for _, line := range []string{"POST /healthz", "GET /healthz", "POST /x", "GET /v1/push"} {
		if status, took := slowCall(t, server, line, "192.0.2.1"); status == 0 || took > time.Second {
			t.Errorf("%s: status %d after %v", line, status, took)
		}
	}
	// The slow calls count as failures, and nothing stays reserved.
	e.clock.add(time.Hour)
	r := newRelay(e, token(1))
	if status := r.post(t, e, server, "192.0.2.1"); status != 200 {
		t.Errorf("a good call after them: %d", status)
	}
}

func TestSlowBodiesOfManyAddresses(t *testing.T) {
	e, server := listen(t)
	var mu sync.Mutex
	got := map[int]int{}
	var wg sync.WaitGroup
	for i := range 250 {
		wg.Go(func() {
			status, _ := slowCall(t, server, "POST /v1/push", fmt.Sprintf("192.0.2.%d", i/5))
			mu.Lock()
			defer mu.Unlock()
			got[status]++
		})
	}
	time.Sleep(time.Second) // the open calls now fill the limit
	start := time.Now()
	resp, err := (&http.Client{Timeout: time.Second}).Get("http://" + server + "/healthz")
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != 200 || time.Since(start) > time.Second {
		t.Errorf("healthz: %d after %v", resp.StatusCode, time.Since(start))
	}
	wg.Wait()
	if got[0] != 0 || got[400]+got[503] != 250 || got[503] == 0 {
		t.Errorf("answers: %v", got)
	}
	if !strings.Contains(e.logs.String(), "alarm: too many open calls") {
		t.Errorf("log: %s", e.logs)
	}
}

// post sends a good push over a new connection.
func (r *relay) post(t *testing.T, e *env, server, addr string) int {
	body := r.body(t, e, nil)
	req, _ := http.NewRequest("POST", "http://"+server+"/v1/push", bytes.NewReader(body))
	pushwire.SignCall(req.Header, r.key, testHost, e.clock.now(), body)
	req.Header.Set("Fly-Client-IP", addr)
	tr := &http.Transport{DisableKeepAlives: true}
	resp, err := (&http.Client{Transport: tr, Timeout: 20 * time.Second}).Do(req)
	if err != nil {
		t.Error(err)
		return 0
	}
	io.Copy(io.Discard, resp.Body)
	resp.Body.Close()
	return resp.StatusCode
}

// The limit of failures holds when the answers of Apple come late and all at one time.
func TestDeadTokensAtOneTime(t *testing.T) {
	t.Parallel()
	e, server := listen(t)
	e.apple(says(410, "Unregistered"))
	for i := range 58 {
		if status := newRelay(e, token(i)).post(t, e, server, "192.0.2.1"); status != 410 {
			t.Fatalf("call %d: %d", i, status)
		}
	}
	e.apple(func(w http.ResponseWriter, r *http.Request) {
		time.Sleep(500 * time.Millisecond)
		says(410, "Unregistered")(w, r)
	})
	var wg sync.WaitGroup
	for i := range 40 {
		wg.Go(func() { newRelay(e, token(100+i)).post(t, e, server, "192.0.2.1") })
	}
	wg.Wait()
	if n := len(e.sent()); n != 60 {
		t.Errorf("%d dead push addresses reached Apple, want 60", n)
	}
	e.apple(nil)
	if status := newRelay(e, token(200)).post(t, e, server, "192.0.2.1"); status != 429 {
		t.Errorf("after the limit: %d", status)
	}
	if status := newRelay(e, token(201)).post(t, e, server, "192.0.2.2"); status != 200 {
		t.Errorf("another address: %d", status)
	}
}

// Good pushes at one time give the reserved failures back.
func TestGoodPushesAtOneTime(t *testing.T) {
	t.Parallel()
	e, server := listen(t)
	for round := range 30 {
		var wg sync.WaitGroup
		for i := range 5 {
			wg.Go(func() {
				if status := newRelay(e, token(round*5+i)).post(t, e, server, "192.0.2.1"); status != 200 {
					t.Errorf("round %d: %d", round, status)
				}
			})
		}
		wg.Wait()
	}
}

func TestDeadTokensGiveTheCapBack(t *testing.T) {
	t.Parallel()
	for _, answer := range []http.HandlerFunc{says(410, "Unregistered"), says(400, "DeviceTokenNotForTopic")} {
		e := newEnv(t, func(c *Config) { c.DailyCap = 3 })
		e.apple(answer)
		for i := range 10 {
			newRelay(e, token(i)).call(t, e, nil)
		}
		if n := len(e.sent()); n != 10 {
			t.Errorf("%d pushes reached Apple", n)
		}
		if n := len(e.limits.tickets) + len(e.limits.phones); n != 0 {
			t.Errorf("%d entries stay", n)
		}
		e.apple(nil)
		r := newRelay(e, token(20))
		r.pushes(t, e, 3, 200)
		r.pushes(t, e, 1, 429)
	}
}

// Each network in a /48 has its own limits, and the /48 has higher ones.
func TestNeighbours(t *testing.T) {
	t.Parallel()
	e := newEnv(t)
	bad := func(network int) int {
		r := newRelay(e, token(1))
		r.addr = fmt.Sprintf("[2001:db8:1:%x::%x]:1", network, network+1)
		return do(e, r.request([]byte("{}"), testHost, e.clock.now())).Code
	}
	for range 60 {
		bad(1)
	}
	if bad(1) != 429 {
		t.Error("the /64 has no limit")
	}
	good := newRelay(e, token(2))
	good.addr = "[2001:db8:1:ffff::1]:1"
	good.pushes(t, e, 1, 200)
	for i := range 540 {
		if status := bad(2 + i/60); status != 400 {
			t.Fatalf("failure %d: %d", i, status)
		}
	}
	good.pushes(t, e, 1, 429)
	good.addr = "[2001:db8:2::1]:1"
	good.pushes(t, e, 1, 200)
}

// Many dead push addresses stop the callers that sent them, and not a relay that is new after a restart.
func TestManyDeadTokens(t *testing.T) {
	t.Parallel()
	e := newEnv(t)
	send := func(n int, addr string, status int) {
		t.Helper()
		r := newRelay(e, token(n))
		r.addr = addr
		r.pushes(t, e, 1, status)
	}
	const good, sender, fresh = "192.0.2.1:1", "192.0.2.2:1", "192.0.2.3:1"
	e.limits.dead = window{start: e.clock.now(), n: 1999}
	send(1, good, 200)
	send(2, sender, 200)
	e.apple(says(410, "Unregistered"))
	send(3, sender, 410)
	e.apple(nil)
	if !strings.Contains(e.logs.String(), "alarm: many dead push addresses") {
		t.Error("no alarm")
	}
	send(4, sender, 429) // it had a good push, and still waits
	send(5, good, 200)
	send(6, fresh, 200)
	e.limits.dead.n = 5000
	send(7, "192.0.2.4:1", 429)
	send(8, good, 200)
	send(9, fresh, 200)
	e.clock.add(time.Hour)
	send(10, sender, 200)
	send(11, "192.0.2.4:1", 200)
}

// A push address of another app counts against the caller, but no relay drops its ticket.
func TestWrongTopicCounts(t *testing.T) {
	t.Parallel()
	e := newEnv(t)
	e.apple(says(400, "DeviceTokenNotForTopic"))
	for i := range 60 {
		want(t, "wrong topic", newRelay(e, token(i)).call(t, e, nil), 502, "apple")
	}
	newRelay(e, token(100)).pushes(t, e, 1, 429)
	if n := strings.Count(e.logs.String(), "alarm: Apple says that a push address is for another app"); n != 1 {
		t.Errorf("%d alarms:\n%s", n, e.logs)
	}
}

// A new key with an old ID gives the relays unknown_key, so their phones make new tickets.
func TestReusedKeyID(t *testing.T) {
	t.Parallel()
	e := newEnv(t)
	old := newRelay(e, token(1)).seal(t, e)
	k, err := ecdh.X25519().NewPrivateKey(bytes.Repeat([]byte("n"), 32))
	if err != nil {
		t.Fatal(err)
	}
	e.cfg.TicketKeys[7] = k
	want(t, "old ticket", newRelay(e, token(1)).call(t, e, func(c *pushwire.PushCall) { c.Ticket = old }), 410, "unknown_key")
	e.key = k
	want(t, "new ticket", newRelay(e, token(1)).call(t, e, nil), 200, "")
}

// Any web page can make a browser call the service. That must not stop a relay behind the same address.
func TestBrowserUsesNoLimit(t *testing.T) {
	t.Parallel()
	e := newEnv(t)
	r := newRelay(e, token(1))
	for range 2 * addressFails {
		req := httptest.NewRequest(http.MethodPost, pushwire.PushPath, strings.NewReader("x"))
		req.RemoteAddr = r.addr
		req.Header.Set("Origin", "null")
		want(t, "a web page", do(e, req), 400, pushwire.ErrorBadRequest)
	}
	want(t, "the relay", r.call(t, e, nil), 200, "")
}
