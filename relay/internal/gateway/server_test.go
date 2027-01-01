package gateway

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/hpke"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/evanmroche/agent-sign/relay/internal/apns"
	"github.com/evanmroche/agent-sign/relay/internal/pushwire"
)

// Apple gets an alert with fixed words, and only the blob comes from the relay.
func TestPush(t *testing.T) {
	t.Parallel()
	e := newEnv(t)
	r := newRelay(e, token(1))
	want(t, "push", r.call(t, e, nil), 200, "")
	got := e.sent()
	if len(got) != 1 {
		t.Fatalf("%d pushes", len(got))
	}
	p := got[0]
	wantBody := `{"aps":{"alert":{"title":"Agent Sign","body":"A request is waiting. Open Agent Sign."},"sound":"default","mutable-content":1,` +
		`"interruption-level":"time-sensitive","category":"SIGN_REQUEST","thread-id":"agent-sign"},"b":"` +
		base64.StdEncoding.EncodeToString(bytes.Repeat([]byte("b"), 156)) + `"}`
	if p.body != wantBody || p.path != "/3/device/"+token(1) {
		t.Errorf("%s\n%s", p.path, p.body)
	}
	for name, v := range map[string]string{"apns-push-type": "alert", "apns-priority": "10", "apns-topic": "com.example.agentsign", "apns-expiration": "1797465660"} {
		if p.header.Get(name) != v {
			t.Errorf("%s: %q", name, p.header.Get(name))
		}
	}
	if len(p.header.Get("apns-collapse-id")) != 32 {
		t.Errorf("collapse ID %q", p.header.Get("apns-collapse-id"))
	}
}

func TestExpiresIsCut(t *testing.T) {
	t.Parallel()
	e := newEnv(t)
	now := e.clock.now().Unix()
	r := newRelay(e, token(1))
	for expires, sent := range map[int64]int64{now + 10: now + 10, now + 75: now + 75, now + 76: now + 75, 1 << 62: now + 75, now - 120: now - 120} {
		n := len(e.sent())
		want(t, fmt.Sprint(expires), r.call(t, e, func(c *pushwire.PushCall) { c.Expires = expires }), 200, "")
		if got := e.sent()[n].header.Get("apns-expiration"); got != fmt.Sprint(sent) {
			t.Errorf("%d: Apple gets %s", expires, got)
		}
	}
	for _, expires := range []int64{0, -1, -1 << 63, now - 121} {
		want(t, fmt.Sprint(expires), r.call(t, e, func(c *pushwire.PushCall) { c.Expires = expires }), 400, "bad_request")
	}
}

// Each row of the table that a call itself can cause. Nothing of it reaches Apple.
func TestRefusals(t *testing.T) {
	t.Parallel()
	e := newEnv(t)
	now := e.clock.now()
	good := func() *relay { return newRelay(e, token(1)) }
	ticket := func(change func(*pushwire.Ticket)) func() *http.Request {
		return func() *http.Request {
			r := good()
			change(&r.ticket)
			return r.request(r.body(t, e, nil), testHost, now)
		}
	}
	call := func(change func(*pushwire.PushCall)) func() *http.Request {
		return func() *http.Request { r := good(); return r.request(r.body(t, e, change), testHost, now) }
	}
	raw := func(change func(string) string) func() *http.Request {
		return func() *http.Request {
			r := good()
			return r.request([]byte(change(string(r.body(t, e, nil)))), testHost, now)
		}
	}
	at := func(d time.Duration) func() *http.Request {
		return func() *http.Request { r := good(); return r.request(r.body(t, e, nil), testHost, now.Add(d)) }
	}
	tok := func(change func(string) string) func() *http.Request {
		return ticket(func(x *pushwire.Ticket) { x.Token = change(x.Token) })
	}
	// inTicket seals any text, as a stranger can.
	inTicket := func(change func(string) string) func() *http.Request {
		return func() *http.Request {
			r := good()
			r.ticket.V = 1
			b, _ := json.Marshal(r.ticket)
			text := change(string(b))
			pk, _ := hpke.NewDHKEMPublicKey(e.key.PublicKey())
			sealed, err := hpke.Seal(pk, hpke.HKDFSHA256(), hpke.ChaCha20Poly1305(), []byte("agent-sign-push-ticket-v1\n"+testHost),
				[]byte(text+strings.Repeat(" ", 512-len(text))))
			if err != nil {
				t.Fatal(err)
			}
			return r.request(r.body(t, e, func(c *pushwire.PushCall) { c.Ticket = append([]byte{7}, sealed...) }), testHost, now)
		}
	}
	for _, c := range []struct {
		name   string
		req    func() *http.Request
		status int
		err    string
	}{
		{"too long", raw(func(s string) string { return s + strings.Repeat(" ", 2049-len(s)) }), 400, "bad_request"},
		{"too long, chunked", func() *http.Request {
			r := good()
			req := r.request(append(r.body(t, e, nil), bytes.Repeat([]byte(" "), 2048)...), testHost, now)
			req.ContentLength = -1
			return req
		}, 400, "bad_request"},
		{"empty", raw(func(string) string { return "" }), 400, "bad_request"},
		{"null", raw(func(string) string { return "null" }), 400, "bad_request"},
		{"list", raw(func(string) string { return "[]" }), 400, "bad_request"},
		{"unknown field", raw(func(s string) string { return strings.Replace(s, "{", `{"title":"x",`, 1) }), 400, "bad_request"},
		{"two objects", raw(func(s string) string { return s + "{}" }), 400, "bad_request"},
		{"short blob", call(func(c *pushwire.PushCall) { c.Blob = c.Blob[1:] }), 400, "bad_request"},
		{"long blob", call(func(c *pushwire.PushCall) { c.Blob = append(c.Blob, 0) }), 400, "bad_request"},
		{"short ticket", call(func(c *pushwire.PushCall) { c.Ticket = c.Ticket[:560] }), 400, "bad_request"},
		{"changed ticket", call(func(c *pushwire.PushCall) { c.Ticket[200] ^= 1 }), 410, "unknown_key"},
		{"token slash", tok(func(s string) string { return s[:63] + "/" }), 400, "bad_request"},
		{"token dots", tok(func(s string) string { return "../" + s }), 400, "bad_request"},
		{"token question", tok(func(s string) string { return s + "?" }), 400, "bad_request"},
		{"token newline", tok(func(s string) string { return s + "\n" }), 400, "bad_request"},
		{"token capitals", tok(strings.ToUpper), 400, "bad_request"},
		{"token empty", tok(func(string) string { return "" }), 400, "bad_request"},
		{"token long", tok(func(s string) string { return strings.Repeat("a", 201) }), 400, "bad_request"},
		{"short key", ticket(func(x *pushwire.Ticket) { x.Key = x.Key[1:] }), 400, "bad_request"},
		{"short rev", ticket(func(x *pushwire.Ticket) { x.Revoke = x.Revoke[1:] }), 400, "bad_request"},
		{"id with a line break", ticket(func(x *pushwire.Ticket) { x.ID += "\n" }), 400, "bad_request"},
		{"bad id", ticket(func(x *pushwire.Ticket) { x.ID = "x" }), 400, "bad_request"},
		{"in 10 years", ticket(func(x *pushwire.Ticket) { x.Exp = now.AddDate(10, 0, 0).Unix() }), 400, "bad_request"},
		{"in 92 days", ticket(func(x *pushwire.Ticket) { x.Exp = now.Add(92 * day).Unix() }), 400, "bad_request"},
		{"ticket field", inTicket(func(s string) string { return strings.Replace(s, "{", `{"env":"development",`, 1) }), 400, "bad_request"},
		{"ticket version", inTicket(func(s string) string { return strings.Replace(s, `"v":1`, `"v":2`, 1) }), 400, "bad_request"},
		{"ticket objects", inTicket(func(s string) string { return s + "{}" }), 400, "bad_request"},
		{"other key", call(func(c *pushwire.PushCall) { c.Ticket[0] = 8 }), 410, "unknown_key"},
		{"ended", ticket(func(x *pushwire.Ticket) { x.Exp = now.Unix() }), 410, "ticket_ended"},
		{"other host", func() *http.Request {
			r := good()
			return r.request(r.body(t, e, nil), "other.example.com", now)
		}, 401, "bad_auth"},
		{"ticket of another relay", func() *http.Request {
			r, other := good(), good()
			return r.request(other.body(t, e, nil), testHost, now)
		}, 401, "bad_auth"},
		{"no signature", func() *http.Request { r := at(0)(); r.Header.Del(pushwire.HeaderAuth); return r }, 401, "bad_auth"},
		{"121 seconds old", at(-121 * time.Second), 401, "clock"},
		{"121 seconds ahead", at(121 * time.Second), 401, "clock"},
		{"200 years old", at(-200 * 365 * day), 401, "clock"},
		{"GET", func() *http.Request { return httptest.NewRequest("GET", "/v1/push", nil) }, 405, "bad_request"},
		{"revoke", func() *http.Request { return httptest.NewRequest("POST", "/v1/revoke", strings.NewReader("{}")) }, 404, "bad_request"},
	} {
		e.limits.networks = map[key]address{} // this test is not about the limits
		want(t, c.name, do(e, c.req()), c.status, c.err)
	}
	if n := len(e.sent()); n != 0 {
		t.Errorf("%d pushes reached Apple", n)
	}
	e.limits.networks = map[key]address{}
	for _, d := range []time.Duration{-120 * time.Second, 120 * time.Second} {
		want(t, d.String(), do(e, at(d)()), 200, "")
	}
	want(t, "2048 bytes", do(e, raw(func(s string) string { return s + strings.Repeat(" ", 2048-len(s)) })()), 200, "")
	if w := do(e, httptest.NewRequest("GET", "/healthz", nil)); w.Code != 200 || w.Body.String() != "ok\n" {
		t.Errorf("healthz: %d %q", w.Code, w.Body)
	}
}

func TestClockAnswer(t *testing.T) {
	t.Parallel()
	e := newEnv(t)
	r := newRelay(e, token(1))
	w := do(e, r.request(r.body(t, e, nil), testHost, e.clock.now().Add(-time.Hour)))
	if w.Body.String() != `{"ok":false,"error":"clock","time":1797465600}`+"\n" {
		t.Error(w.Body)
	}
}

// The expiry comes from the clock of the relay too. So a slow relay must hear about its clock, and not that its
// call is bad. Some of these calls are no failure either.
func TestSlowClockIsNoBadRequest(t *testing.T) {
	t.Parallel()
	for _, slow := range []time.Duration{5 * time.Minute, day} {
		e := newEnv(t)
		r := newRelay(e, token(1))
		at := e.clock.now().Add(-slow)
		body := r.body(t, e, func(c *pushwire.PushCall) { c.Expires = at.Add(time.Minute).Unix() })
		for range addressClocks + addressFails {
			want(t, slow.String(), do(e, r.request(body, testHost, at)), 401, "clock")
		}
		// A caller that does not listen waits in the end.
		want(t, slow.String(), do(e, r.request(body, testHost, at)), 429, "slow_down")
	}
}

func TestOldTicketKeyStays(t *testing.T) {
	t.Parallel()
	e := newEnv(t, func(c *Config) { c.TicketKeys[8] = c.TicketKeys[7] })
	r := newRelay(e, token(1))
	want(t, "old key", r.call(t, e, nil), 200, "")
	want(t, "new key", r.call(t, e, func(c *pushwire.PushCall) { c.Ticket[0] = 8 }), 200, "")
}

func TestOff(t *testing.T) {
	t.Parallel()
	e := newEnv(t, func(c *Config) { c.Off = true })
	want(t, "off", newRelay(e, token(1)).call(t, e, nil), 503, "off")
	if w := do(e, httptest.NewRequest("GET", "/healthz", nil)); w.Code != 200 {
		t.Errorf("healthz: %d", w.Code)
	}
}

func TestReplay(t *testing.T) {
	t.Parallel()
	e := newEnv(t)
	r := newRelay(e, token(1))
	// The time of the call is as far ahead as it can be, so the call is good for 4 minutes.
	long := func(c *pushwire.PushCall) { c.Expires += 3600 }
	req := r.request(r.body(t, e, long), testHost, e.clock.now().Add(pushwire.MaxSkew))
	body, _ := io.ReadAll(req.Body)
	again := func() *httptest.ResponseRecorder {
		c := req.Clone(context.Background())
		c.Body = io.NopCloser(bytes.NewReader(body))
		return do(e, c)
	}
	want(t, "first", again(), 200, "")
	for range 4 {
		want(t, "copy", again(), 401, "bad_auth")
		e.clock.add(time.Minute)
		e.tick()
	}
	want(t, "copy after 4 minutes", again(), 401, "bad_auth")
	e.clock.add(2 * time.Minute)
	e.tick()
	if len(e.limits.nonces) != 0 {
		t.Errorf("%d nonces stay", len(e.limits.nonces))
	}
	want(t, "old copy", again(), 401, "clock")
	if n := len(e.sent()); n != 1 {
		t.Errorf("%d pushes", n)
	}
}

func TestApple(t *testing.T) {
	t.Parallel()
	for _, c := range []struct {
		name   string
		reply  http.HandlerFunc
		status int
		err    string
	}{
		{"unregistered", says(410, "Unregistered"), 410, "token_dead"},
		{"bad token", says(400, "BadDeviceToken"), 410, "token_dead"},
		{"other topic", says(400, "DeviceTokenNotForTopic"), 502, "apple"},
		{"too many", says(429, "TooManyRequests"), 429, "slow_down"},
		{"too many JWTs", says(429, "TooManyProviderTokenUpdates"), 502, "apple"},
		{"bad key", says(403, "InvalidProviderToken"), 502, "apple"},
		{"down", says(503, "ServiceUnavailable"), 502, "apple"},
		{"not JSON", func(w http.ResponseWriter, r *http.Request) { http.Error(w, "x", 500) }, 502, "apple"},
	} {
		t.Run(c.name, func(t *testing.T) {
			t.Parallel()
			e := newEnv(t)
			e.apple(c.reply)
			r := newRelay(e, token(1))
			want(t, c.name, r.call(t, e, nil), c.status, c.err)
			e.apple(nil)
			want(t, "after "+c.name, r.call(t, e, nil), 200, "")
		})
	}
}

// Apple does not answer in time. The relay gets its answer before its own try ends.
func TestAppleSlow(t *testing.T) {
	t.Parallel()
	e := newEnv(t)
	stop := make(chan struct{})
	defer close(stop)
	e.apple(func(w http.ResponseWriter, r *http.Request) {
		select {
		case <-stop:
		case <-r.Context().Done():
		}
	})
	start := time.Now()
	want(t, "slow", newRelay(e, token(1)).call(t, e, nil), 502, "apple")
	if d := time.Since(start); d > appleTime+3*time.Second {
		t.Errorf("it took %v", d)
	}
}

func TestAppleGetsRetryAfter(t *testing.T) {
	t.Parallel()
	e := newEnv(t)
	e.apple(says(429, "TooManyRequests", "Retry-After", "600"))
	w := newRelay(e, token(1)).call(t, e, nil)
	want(t, "too many", w, 429, "slow_down")
	if w.Header().Get("Retry-After") != "600" {
		t.Errorf("Retry-After %q", w.Header().Get("Retry-After"))
	}
}

// pushFunc is a Pusher.
type pushFunc func(ctx context.Context, env, token string) error

func (f pushFunc) Send(ctx context.Context, env, token string, _ apns.Notification) error {
	return f(ctx, env, token)
}

// A caller that hangs up does not stop the push, or else it could hide a dead token.
func TestHangUp(t *testing.T) {
	t.Parallel()
	e := newEnv(t)
	e.push = pushFunc(func(ctx context.Context, env, _ string) error {
		if env != "production" {
			t.Errorf("env %q", env)
		}
		return ctx.Err()
	})
	r := newRelay(e, token(1))
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	want(t, "hang up", do(e, r.request(r.body(t, e, nil), testHost, e.clock.now()).WithContext(ctx)), 200, "")
}

func TestManyCalls(t *testing.T) {
	t.Parallel()
	e := newEnv(t)
	const relays, calls = 10, 100
	var ok, slow, busy atomic.Int32
	var wg sync.WaitGroup
	for i := range relays {
		r := newRelay(e, token(i))
		r.addr = fmt.Sprintf("192.0.2.%d:1", i)
		for range calls {
			wg.Go(func() {
				switch w := r.call(t, e, nil); w.Code {
				case 200:
					ok.Add(1)
				case 429:
					slow.Add(1)
				case 503:
					busy.Add(1)
				default:
					t.Errorf("%d %s", w.Code, w.Body)
				}
			})
		}
	}
	done := make(chan struct{})
	go func() {
		defer close(done)
		for range 20 {
			e.tick()
		}
	}()
	wg.Wait()
	<-done
	if ok.Load() > relays*ticketShort || int(ok.Load()) != len(e.sent()) || ok.Load()+slow.Load()+busy.Load() != relays*calls {
		t.Errorf("%d ok, %d slow, %d busy, %d at Apple", ok.Load(), slow.Load(), busy.Load(), len(e.sent()))
	}
	if e.limits.open != 0 {
		t.Errorf("%d calls stay open", e.limits.open)
	}
}

// All open calls can be at Apple. The checks before Apple come first, so a copy is no "off".
func TestOpenCallsAtApple(t *testing.T) {
	t.Parallel()
	e := newEnv(t)
	stop := make(chan struct{})
	var there atomic.Int32
	e.push = pushFunc(func(context.Context, string, string) error { there.Add(1); <-stop; return nil })
	var wg sync.WaitGroup
	send := func(i int) *relay {
		r := newRelay(e, token(i))
		r.addr = fmt.Sprintf("192.0.2.%d:1", i/addressOpen)
		return r
	}
	copied := send(0)
	copied.addr = "192.0.2.250:1"
	body := copied.body(t, e, nil)
	first := copied.request(body, testHost, e.clock.now())
	again := copied.request(body, testHost, e.clock.now())
	again.Header = first.Header.Clone()
	wg.Go(func() { want(t, "first", do(e, first), 200, "") })
	for i := range allOpen - 2 {
		wg.Go(func() { want(t, "open", send(i).call(t, e, nil), 200, "") })
	}
	for end := time.Now().Add(10 * time.Second); there.Load() < allOpen-1; time.Sleep(time.Millisecond) {
		if time.Now().After(end) {
			t.Errorf("%d pushes at Apple", there.Load())
			break
		}
	}
	want(t, "copy", do(e, again), 401, "bad_auth")
	wg.Go(func() { want(t, "last", send(allOpen).call(t, e, nil), 200, "") })
	for end := time.Now().Add(10 * time.Second); there.Load() < allOpen && time.Now().Before(end); time.Sleep(time.Millisecond) {
	}
	want(t, "one more", send(allOpen+addressOpen).call(t, e, nil), 503, "off")
	close(stop)
	wg.Wait()
}

// Apple is down. That uses up no limit of the day, but one address cannot send to Apple without end.
func TestAppleDown(t *testing.T) {
	t.Parallel()
	e := newEnv(t, func(c *Config) { c.DailyCap = 3 })
	for _, answer := range []http.HandlerFunc{says(503, "ServiceUnavailable"), says(500, "InternalServerError"), says(403, "InvalidProviderToken")} {
		e.apple(answer)
		for i := range 20 {
			want(t, "down", newRelay(e, token(i)).call(t, e, nil), 502, "apple")
		}
	}
	want(t, "the brake", newRelay(e, token(100)).call(t, e, nil), 429, "slow_down")
	if n := len(e.limits.tickets) + len(e.limits.phones); n != 0 || e.limits.total.n != 0 || e.limits.dead.n != 0 {
		t.Errorf("%d entries, %d of the day, %d dead", n, e.limits.total.n, e.limits.dead.n)
	}
	e.apple(nil)
	r := newRelay(e, token(1))
	r.addr = "192.0.2.77:1"
	r.pushes(t, e, 3, 200)
	r.pushes(t, e, 1, 429)
	e.clock.add(day)
	newRelay(e, token(100)).pushes(t, e, 1, 200)
}

// The relay tries again itself, so the service makes one try. Only a refused JWT gets a second one.
func TestOneTryAtApple(t *testing.T) {
	t.Parallel()
	for reason, c := range map[string]struct{ status, tries int }{"ServiceUnavailable": {503, 1}, "TooManyRequests": {429, 1}, "ExpiredProviderToken": {403, 2}} {
		e := newEnv(t)
		e.apple(says(c.status, reason))
		newRelay(e, token(1)).call(t, e, nil)
		if n := len(e.sent()); n != c.tries {
			t.Errorf("%s: %d tries, want %d", reason, n, c.tries)
		}
	}
}

// Marked values go through each path, over real connections. No output holds one of them.
func TestLogHoldsNoSecret(t *testing.T) {
	dir := t.TempDir()
	std, err := os.Create(dir + "/out")
	if err != nil {
		t.Fatal(err)
	}
	oldOut, oldErr, oldLog := os.Stdout, os.Stderr, log.Writer()
	os.Stdout, os.Stderr = std, std
	log.SetOutput(std)
	restore := func() { os.Stdout, os.Stderr = oldOut, oldErr; log.SetOutput(oldLog) }
	defer restore()

	e := newEnv(t, func(c *Config) { c.ClientHeader = "Fly-Client-Ip" })
	srv := e.HTTP()
	l, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	go srv.Serve(l)
	defer srv.Close()

	const address, marked = "203.0.113.77", "feedfacefeedfacefeedfacefeedfacefeedfacefeedfacefeedfacefeedface"
	r := newRelay(e, marked)
	blob := bytes.Repeat([]byte("MARKEDBLOB!!"), 13)
	secrets := []string{address, marked, marked[:16], "MARKEDBLOB", base64.StdEncoding.EncodeToString(blob)[:40], r.ticket.ID,
		base64.StdEncoding.EncodeToString(r.ticket.Key), "MARKEDPATH", "MARKEDHEADER"}
	codes := map[int]int{}
	send := func(change func(*http.Request), edit func(*pushwire.PushCall)) {
		body := r.body(t, e, func(c *pushwire.PushCall) {
			c.Blob = blob
			if edit != nil {
				edit(c)
			}
			secrets = append(secrets, base64.StdEncoding.EncodeToString(c.Ticket)[:60])
		})
		req, _ := http.NewRequest("POST", "http://"+l.Addr().String()+"/v1/push", bytes.NewReader(body))
		pushwire.SignCall(req.Header, r.key, testHost, e.clock.now(), body)
		req.Header.Set("Fly-Client-IP", address)
		req.Header.Set("X-Other", "MARKEDHEADER")
		if change != nil {
			change(req)
		}
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		answer, _ := io.ReadAll(resp.Body)
		resp.Body.Close()
		codes[resp.StatusCode]++
		for _, s := range secrets {
			if strings.Contains(string(answer), s) {
				t.Errorf("the answer holds %q", s)
			}
		}
	}
	send(nil, nil)
	send(func(r *http.Request) { r.URL.Path = "/MARKEDPATH" }, nil)
	send(func(r *http.Request) { r.Header.Set("Fly-Client-IP", "MARKEDHEADER") }, nil)
	send(func(r *http.Request) { r.Header.Set(pushwire.HeaderAuth, "MARKEDHEADER") }, nil)
	send(func(r *http.Request) { r.Header.Set(pushwire.HeaderTime, "1") }, nil)
	send(nil, func(c *pushwire.PushCall) { c.Ticket[0]++ })
	send(nil, func(c *pushwire.PushCall) { c.Ticket[9]++ })
	// Apple repeats the token in each part of its answer.
	echo := func(status int) http.HandlerFunc {
		return func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Location", r.URL.String())
			w.WriteHeader(status)
			fmt.Fprintf(w, `{"reason":"%s %s"}`, r.URL.Path, address)
		}
	}
	for _, status := range []int{302, 400, 403, 410, 429} {
		e.apple(echo(status))
		send(nil, nil)
	}
	realPush := e.push
	for _, f := range []pushFunc{
		func(_ context.Context, _, token string) error { panic(token + address) },
		func(_ context.Context, _, token string) error { return fmt.Errorf("dial %s %s", token, address) },
	} {
		e.push = f
		send(nil, nil)
	}
	e.push = realPush
	e.apple(nil)
	for range addressFails {
		send(func(r *http.Request) { r.Header.Del(pushwire.HeaderAuth) }, nil)
	}
	// A broken request makes net/http itself write a log line or an answer.
	conn, err := net.Dial("tcp4", l.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	io.WriteString(conn, "POST /MARKEDPATH HTTP/1.1\r\nMARKEDHEADER\r\n\r\n")
	io.Copy(io.Discard, conn)
	conn.Close()
	e.LogTotals()
	for _, code := range []int{200, 400, 401, 404, 410, 429, 502, 503} {
		if codes[code] == 0 {
			t.Errorf("no call got %d: %v", code, codes)
		}
	}

	restore()
	std.Close()
	printed, err := os.ReadFile(dir + "/out")
	if err != nil {
		t.Fatal(err)
	}
	all := e.logs.String() + string(printed)
	for _, s := range secrets {
		if strings.Contains(all, s) {
			t.Errorf("the output holds %q:\n%s", s, all)
		}
	}
	if !strings.Contains(all, "alarm: a call crashed") || !strings.Contains(all, "totals: ") {
		t.Errorf("the log is\n%s", all)
	}
	if n := strings.Count(all, "\n"); n > 12 {
		t.Errorf("%d lines for %v:\n%s", n, codes, all)
	}
}

// checkAnswer is what must hold after any call.
func checkAnswer(t *testing.T, e *env, w *httptest.ResponseRecorder, sent *int) {
	t.Helper()
	var a pushwire.Answer
	if err := pushwire.StrictJSON(w.Body.Bytes(), &a); err != nil || a.OK != (w.Code == 200) || w.Code == 503 {
		t.Fatalf("%d %q", w.Code, w.Body)
	}
	if a.OK != (*sent == 1) {
		t.Fatalf("%d pushes for %q", *sent, w.Body)
	}
	*sent = 0
	e.limits = newLimits(defaultCap)
}

// fuzzEnv gives each fuzz worker the same relay, so an input means the same in all of them.
func fuzzEnv(f *testing.F) (e *env, r *relay, sent *int) {
	e, sent = newEnv(f), new(int)
	r = newRelay(e, token(1))
	r.key = ed25519.NewKeyFromSeed(make([]byte, 32))
	r.ticket.Key, r.ticket.V = r.key.Public().(ed25519.PublicKey), 1
	e.push = pushFunc(func(_ context.Context, _, token string) error {
		*sent++
		if len(token) < 64 || strings.Trim(token, "0123456789abcdef") != "" {
			panic("bad token")
		}
		return nil
	})
	return e, r, sent
}

func FuzzBody(f *testing.F) {
	e, r, sent := fuzzEnv(f)
	f.Add(r.body(f, e, nil))
	f.Add([]byte(`{"ticket":"","blob":"","expires":1e99}`))
	f.Fuzz(func(t *testing.T, body []byte) {
		checkAnswer(t, e, do(e, r.request(body, testHost, e.clock.now())), sent)
	})
}

// FuzzTicket seals any text, as a stranger can.
func FuzzTicket(f *testing.F) {
	e, r, sent := fuzzEnv(f)
	text, _ := json.Marshal(r.ticket)
	f.Add(byte(7), text)
	f.Add(byte(8), []byte(`{"v":1}`))
	pk, err := hpke.NewDHKEMPublicKey(e.key.PublicKey())
	if err != nil {
		f.Fatal(err)
	}
	f.Fuzz(func(t *testing.T, id byte, text []byte) {
		if len(text) < 512 {
			text = append(bytes.Clone(text), bytes.Repeat([]byte(" "), 512-len(text))...)
		}
		sealed, err := hpke.Seal(pk, hpke.HKDFSHA256(), hpke.ChaCha20Poly1305(), []byte("agent-sign-push-ticket-v1\n"+testHost), text[:512])
		if err != nil {
			t.Fatal(err)
		}
		body := r.body(t, e, func(c *pushwire.PushCall) { c.Ticket = append([]byte{id}, sealed...) })
		checkAnswer(t, e, do(e, r.request(body, testHost, e.clock.now())), sent)
	})
}

// FuzzHeaders changes the headers of a good call. An empty value keeps the good one.
func FuzzHeaders(f *testing.F) {
	e, r, sent := fuzzEnv(f)
	e.cfg.ClientHeader = "Fly-Client-Ip"
	body := r.body(f, e, nil)
	f.Add("", "", "", "192.0.2.1")
	f.Add("1797465600", "AAAAAAAAAAAAAAAAAAAAAA", "AAAA", "2001:db8::1")
	f.Add("-9223372036854775808", "=", "=", "fe80::1%eth0")
	f.Fuzz(func(t *testing.T, at, nonce, auth, addr string) {
		req := r.request(body, testHost, e.clock.now())
		for name, v := range map[string]string{pushwire.HeaderTime: at, pushwire.HeaderNonce: nonce, pushwire.HeaderAuth: auth} {
			if v != "" {
				req.Header.Set(name, v)
			}
		}
		req.Header.Set("Fly-Client-IP", addr)
		w := do(e, req)
		if w.Code == 200 && (at != "" && at != "1797465600" || nonce != "" || auth != "") {
			t.Fatalf("a changed call passes: %q %q %q", at, nonce, auth)
		}
		checkAnswer(t, e, w, sent)
	})
}
