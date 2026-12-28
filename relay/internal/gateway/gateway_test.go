package gateway

import (
	"bytes"
	"crypto/ecdh"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"io"
	"log"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/evanmroche/agent-sign/relay/internal/apns"
	"github.com/evanmroche/agent-sign/relay/internal/pushwire"
)

const testHost = "push.example.com"

// clock is a clock that only a test moves.
type clock struct {
	mu sync.Mutex
	t  time.Time
}

func (c *clock) now() time.Time { c.mu.Lock(); defer c.mu.Unlock(); return c.t }

func (c *clock) add(d time.Duration) { c.mu.Lock(); defer c.mu.Unlock(); c.t = c.t.Add(d) }

// syncBuffer is a log that many goroutines can write.
type syncBuffer struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (s *syncBuffer) Write(p []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.Write(p)
}

func (s *syncBuffer) String() string { s.mu.Lock(); defer s.mu.Unlock(); return s.b.String() }

type applePush struct {
	path   string
	header http.Header
	body   string
}

// env is a gateway in front of a fake Apple.
type env struct {
	*Server
	clock *clock
	logs  *syncBuffer
	key   *ecdh.PrivateKey

	mu     sync.Mutex
	pushes []applePush
	reply  http.HandlerFunc // nil: 200
}

func (e *env) apple(f http.HandlerFunc) { e.mu.Lock(); defer e.mu.Unlock(); e.reply = f }

func (e *env) sent() []applePush {
	e.mu.Lock()
	defer e.mu.Unlock()
	return append([]applePush(nil), e.pushes...)
}

func says(status int, reason string, header ...string) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		for i := 0; i+1 < len(header); i += 2 {
			w.Header().Set(header[i], header[i+1])
		}
		w.WriteHeader(status)
		io.WriteString(w, `{"reason":"`+reason+`"}`)
	}
}

func newEnv(t testing.TB, change ...func(*Config)) *env {
	t.Helper()
	k, err := ecdh.X25519().NewPrivateKey(bytes.Repeat([]byte("k"), 32))
	if err != nil {
		t.Fatal(err)
	}
	e := &env{clock: &clock{t: time.Unix(1797465600, 0)}, logs: &syncBuffer{}, key: k}
	srv := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		b, _ := io.ReadAll(r.Body)
		e.mu.Lock()
		e.pushes = append(e.pushes, applePush{r.URL.Path, r.Header.Clone(), string(b)})
		reply := e.reply
		e.mu.Unlock()
		if reply != nil {
			reply(w, r)
		}
	}))
	srv.EnableHTTP2 = true
	srv.StartTLS()
	t.Cleanup(srv.Close)
	apnsKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	c := apns.New(apnsKey, "KEYKEYKEY1", "TEAMTEAM01", "com.example.agentsign")
	c.ProdURL, c.DevURL, c.HTTP = srv.URL, "https://development.invalid", srv.Client()
	cfg := &Config{Host: testHost, DailyCap: defaultCap, TicketKeys: map[byte]*ecdh.PrivateKey{7: k}}
	for _, f := range change {
		f(cfg)
	}
	e.Server = New(cfg, c, e.clock.now, log.New(e.logs, "", 0))
	return e
}

// relay is one relay with a ticket for one phone.
type relay struct {
	key    ed25519.PrivateKey
	ticket pushwire.Ticket
	addr   string
}

func newRelay(e *env, token string) *relay {
	_, key, _ := ed25519.GenerateKey(rand.Reader)
	id := make([]byte, 16)
	rand.Read(id)
	sum := sha256.Sum256(id)
	return &relay{key: key, addr: "192.0.2.1:5000", ticket: pushwire.Ticket{Token: token, Key: key.Public().(ed25519.PublicKey),
		ID: base64.RawURLEncoding.EncodeToString(id), Exp: e.clock.now().Add(pushwire.TicketLife).Unix(), Revoke: sum[:]}}
}

// token returns a push address that differs for each n.
func token(n int) string {
	sum := sha256.Sum256([]byte(strconv.Itoa(n)))
	const hexDigits = "0123456789abcdef"
	var b strings.Builder
	for _, x := range sum {
		b.WriteByte(hexDigits[x>>4])
		b.WriteByte(hexDigits[x&15])
	}
	return b.String()
}

func (r *relay) seal(t testing.TB, e *env) []byte {
	t.Helper()
	raw, err := pushwire.SealTicket(7, e.key.PublicKey(), testHost, r.ticket)
	if err != nil {
		t.Fatal(err)
	}
	return raw
}

func (r *relay) body(t testing.TB, e *env, change func(*pushwire.PushCall)) []byte {
	t.Helper()
	c := pushwire.PushCall{Ticket: r.seal(t, e), Blob: bytes.Repeat([]byte("b"), pushwire.BlobSize), Expires: e.clock.now().Add(time.Minute).Unix()}
	if change != nil {
		change(&c)
	}
	b, err := json.Marshal(c)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func (r *relay) request(body []byte, host string, at time.Time) *http.Request {
	req := httptest.NewRequest(http.MethodPost, pushwire.PushPath, bytes.NewReader(body))
	req.RemoteAddr = r.addr
	pushwire.SignCall(req.Header, r.key, host, at, body)
	return req
}

// call sends a good push, as change leaves it.
func (r *relay) call(t testing.TB, e *env, change func(*pushwire.PushCall)) *httptest.ResponseRecorder {
	t.Helper()
	return do(e, r.request(r.body(t, e, change), testHost, e.clock.now()))
}

func do(e *env, req *http.Request) *httptest.ResponseRecorder {
	w := httptest.NewRecorder()
	e.ServeHTTP(w, req)
	return w
}

// want checks one answer, and that its form is strict.
func want(t testing.TB, what string, w *httptest.ResponseRecorder, status int, errText string) {
	t.Helper()
	var a pushwire.Answer
	if err := pushwire.StrictJSON(w.Body.Bytes(), &a); err != nil {
		t.Errorf("%s: %q: %v", what, w.Body, err)
	}
	if w.Code != status || a.Error != errText || a.OK != (status == 200) {
		t.Errorf("%s: %d %+v, want %d %q", what, w.Code, a, status, errText)
	}
	if after := w.Header().Get("Retry-After"); (after != "") != (status == 429) || after == "0" {
		t.Errorf("%s: Retry-After %q", what, after)
	}
	if (a.Time != 0) != (errText == pushwire.ErrorClock) {
		t.Errorf("%s: time %d", what, a.Time)
	}
}
