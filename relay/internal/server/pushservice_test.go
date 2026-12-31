package server

import (
	"bytes"
	"crypto/ecdh"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"io"
	"log"
	"maps"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	pushservice "github.com/evanmroche/agent-sign/relay/internal/gateway"
	"github.com/evanmroche/agent-sign/relay/internal/pushwire"
)

// fakeApple stands in for APNs.
type fakeApple struct {
	hs *httptest.Server

	mu     sync.Mutex
	pushes []applePush
	status int // 0: 200
	reason string
}

type applePush struct {
	path   string
	header http.Header
	body   []byte
}

func newFakeApple(t *testing.T) *fakeApple {
	a := &fakeApple{}
	a.hs = httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		b, _ := io.ReadAll(r.Body)
		a.mu.Lock()
		defer a.mu.Unlock()
		a.pushes = append(a.pushes, applePush{r.URL.Path, r.Header.Clone(), b})
		if a.status != 0 {
			w.WriteHeader(a.status)
			io.WriteString(w, `{"reason":"`+a.reason+`"}`)
		}
	}))
	a.hs.EnableHTTP2 = true
	a.hs.StartTLS()
	t.Cleanup(a.hs.Close)
	return a
}

func (a *fakeApple) says(status int, reason string) {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.status, a.reason = status, reason
}

// took returns the pushes since the last call.
func (a *fakeApple) took() []applePush {
	a.mu.Lock()
	defer a.mu.Unlock()
	out := a.pushes
	a.pushes = nil
	return out
}

// TestPushService runs the real push service between the relay and a fake Apple. Only TLS, the proxy in front of
// the service, and Apple are stand-ins.
func TestPushService(t *testing.T) {
	h := newHarness(t, withGateway)
	apple := newFakeApple(t)
	logs := &syncBuf{}

	apnsKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	der, err := x509.MarshalPKCS8PrivateKey(apnsKey)
	if err != nil {
		t.Fatal(err)
	}
	newKey := func() *ecdh.PrivateKey {
		k, err := ecdh.X25519().GenerateKey(rand.Reader)
		if err != nil {
			t.Fatal(err)
		}
		return k
	}
	// start makes a service as a deployment does: from its environment, and with empty limits.
	start := func(key *ecdh.PrivateKey, change map[string]string) *pushservice.Server {
		t.Helper()
		env := map[string]string{"GATEWAY_HOST": pushHost, "GATEWAY_CLIENT_HEADER": "Fly-Client-IP",
			"GATEWAY_APNS_KEY_ID": "ABCDEFGHIJ", "GATEWAY_APNS_TEAM_ID": "0123456789", "GATEWAY_APNS_TOPIC": "com.example.agentsign",
			"GATEWAY_APNS_KEY":    string(pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der})),
			"GATEWAY_TICKET_KEYS": "1 " + base64.StdEncoding.EncodeToString(key.Bytes())}
		maps.Copy(env, change)
		cfg, err := pushservice.Load(func(k string) string { return env[k] })
		if err != nil {
			t.Fatal(err)
		}
		c := pushservice.NewPusher(cfg)
		c.ProdURL, c.DevURL, c.HTTP = apple.hs.URL, "https://development.invalid", apple.hs.Client()
		return pushservice.New(cfg, c, time.Now, log.New(logs, "", 0))
	}

	key := newKey()
	first := start(key, nil)
	var service atomic.Pointer[pushservice.Server]
	service.Store(first)
	g := &fakeGateway{t: t, key: key}
	g.hs = httptest.NewUnstartedServer(nil)
	g.hs.Config = first.HTTP()
	g.hs.Config.Handler = http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		r.Header.Set("Fly-Client-IP", "192.0.2.1") // as the proxy does
		service.Load().ServeHTTP(w, r)
	})
	g.hs.StartTLS()
	t.Cleanup(g.hs.Close)
	g.use(h)

	phone := newSigner(t, "iphone", "login")
	phone.token, phone.env = "", "production"
	h.mustPair(phone)
	info, _ := h.pushAs(phone)
	ends := time.Now().Add(pushwire.TicketLife).Unix()
	var secrets []string
	give := func() {
		t.Helper()
		ticket := g.ticket(info.PushKey)
		secrets = append(secrets, ticket[:40])
		h.postToken(phone, 200, ticketJSON(ticket, ends))
	}
	// push makes one request, and checks the state of the banners and the number of pushes that reached Apple.
	push := func(what, state, reason string, atApple int) (Request, []applePush) {
		t.Helper()
		r := g.push(h, phone)
		p, raw := h.pushAs(phone)
		got := apple.took()
		if p.State != state || !strings.Contains(p.Error, reason) || (reason == "") != (p.Error == "") || len(got) != atApple {
			t.Fatalf("%s: %d pushes at Apple, status %s", what, len(got), raw)
		}
		if (h.s.devices[0].Ticket != nil) != (state != pushNoAddress) {
			t.Fatalf("%s: the relay has a ticket: %v", what, h.s.devices[0].Ticket != nil)
		}
		return r, got
	}

	give()
	r, got := push("a good push", pushOK, "", 1)
	var body struct {
		APS struct{ Alert struct{ Title, Body string } }
		B   []byte
	}
	if err := json.Unmarshal(got[0].body, &body); err != nil {
		t.Fatal(err)
	}
	if got[0].path != "/3/device/"+secretToken || got[0].header.Get("Apns-Topic") != "com.example.agentsign" ||
		got[0].header.Get("Apns-Push-Type") != "alert" || got[0].header.Get("Apns-Expiration") != strconv.FormatInt(r.Expires, 10) ||
		body.APS.Alert.Title != "Agent Sign" || body.APS.Alert.Body != "A request is waiting. Open Agent Sign." || bytes.Contains(got[0].body, []byte(r.ID)) {
		t.Fatalf("Apple got %+v %s", got[0], got[0].body)
	}
	if m := openBlob(t, body.B); m != (pushwire.Message{V: 1, Op: "new", RID: r.ID, RK: h.s.rk, Exp: r.Expires}) {
		t.Fatalf("blob %+v", m)
	}

	service.Store(start(key, map[string]string{"GATEWAY_OFF": "1"}))
	push("off", pushFailing, "it sends no pushes now", 0)
	service.Store(first)
	push("on again, with the same ticket", pushOK, "", 1)

	// Only the relay tries again.
	apple.says(503, "ServiceUnavailable")
	push("Apple is down", pushFailing, "Apple did not take the push", gatewayTries)

	apple.says(410, "Unregistered")
	push("a dead address", pushNoAddress, "Apple does not take the push address", 1)
	apple.says(0, "")
	give()
	push("a new ticket", pushOK, "", 1)

	g.key = newKey()
	service.Store(start(g.key, nil))
	push("a service with another key", pushNoAddress, "an old key of the push service", 0)
	give()
	push("a ticket for the new key", pushOK, "", 1)

	out := logs.String() + h.logs.String()
	for _, secret := range append(secrets, secretToken, info.PushKey, notifyB64, "192.0.2.1") {
		if strings.Contains(out, secret) {
			t.Errorf("a log holds %q:\n%s", secret, out)
		}
	}
}
