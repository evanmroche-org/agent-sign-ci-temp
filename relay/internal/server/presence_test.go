package server

import (
	"encoding/binary"
	"io"
	"net"
	"strings"
	"testing"
	"time"

	"github.com/evanmroche/agent-sign/relay/internal/sshwire"
)

// rawAgent sends one agent message on a new connection and returns the reply.
func (h *harness) rawAgent(msg []byte) []byte {
	h.t.Helper()
	return h.rawAgentWait(msg, 5*time.Second)
}

// rawAgentWait is rawAgent with its own deadline. It may run outside the test goroutine.
func (h *harness) rawAgentWait(msg []byte, wait time.Duration) []byte {
	c, err := net.Dial("unix", h.sock)
	if err != nil {
		h.t.Fatal(err)
	}
	defer c.Close()
	c.SetDeadline(time.Now().Add(wait))
	if _, err := c.Write(append(sshwire.AppendUint32(nil, uint32(len(msg))), msg...)); err != nil {
		h.t.Fatal(err)
	}
	var lb [4]byte
	if _, err := io.ReadFull(c, lb[:]); err != nil {
		h.t.Fatal(err)
	}
	b := make([]byte, binary.BigEndian.Uint32(lb[:]))
	if _, err := io.ReadFull(c, b); err != nil {
		h.t.Fatal(err)
	}
	return b
}

// active reports whether a device holds key and says that its owner is there and can use it.
func (h *harness) active(key string) bool {
	h.s.mu.Lock()
	defer h.s.mu.Unlock()
	for _, d := range h.s.devices {
		if d.findName(key) != nil && h.s.activeLocked(d, key, h.s.Now()) {
			return true
		}
	}
	return false
}

func (h *harness) presenceAs(d *signer, body string) (int, []byte) {
	h.t.Helper()
	return h.doAs(d, "POST", "/v1/presence", []byte(body))
}

// pairTwo pairs the phone (git, login) and the desk (yk-git, yk-login, mac-git).
func pairTwo(t *testing.T) (*harness, *signer, *signer) {
	h := newHarness(t, nil)
	phone := newSigner(t, "iphone", "git", "login")
	desk := newSigner(t, "desk", "yk-git", "yk-login", "mac-git")
	h.mustPair(phone)
	h.mustPair(desk)
	return h, phone, desk
}

func TestPresenceValidation(t *testing.T) {
	h, phone, desk := pairTwo(t)
	cases := map[string]string{
		"not JSON":       `{`,
		"missing active": `{"keys":[]}`,
		"missing keys":   `{"active":true}`,
		"unknown field":  `{"active":true,"keys":[],"x":1}`,
		"trailing":       `{"active":true,"keys":[]} {}`,
		"duplicate":      `{"active":true,"keys":["yk-git","yk-git"]}`,
		"too many":       `{"active":true,"keys":["a","b","c","d","e","f","g","h","i","j","k","l","m","n","o","p","q"]}`,
	}
	for name, body := range cases {
		if st, b := h.presenceAs(desk, body); st != 400 {
			t.Errorf("%s: %d %s", name, st, b)
		}
	}
	if st, b := h.presenceAs(desk, `{"active":true,"keys":["yk-git","mac-git"]}`); st != 200 || string(b) != `{"ok":true}` {
		t.Fatalf("good report: %d %s", st, b)
	}
	if st, _ := h.presenceAs(phone, `{"active":false,"keys":[]}`); st != 200 {
		t.Fatalf("phone report: %d", st)
	}
	// No auth, a wrong key, and GET are refused.
	if st, _ := h.raw("POST", "/v1/presence", []byte(`{"active":true,"keys":[]}`), nil); st != 401 {
		t.Fatalf("no auth: %d", st)
	}
	stranger := newSigner(t, "stranger", "yk-git")
	if st, _ := h.presenceAs(stranger, `{"active":true,"keys":["yk-git"]}`); st != 401 {
		t.Fatalf("unpaired device: %d", st)
	}
	if st, _ := h.doAs(desk, "GET", "/v1/presence", nil); st != 405 {
		t.Fatalf("GET: %d", st)
	}
}

func TestActiveByPresence(t *testing.T) {
	h, _, desk := pairTwo(t)
	base := time.Now()
	now := base
	h.s.Now = func() time.Time { return now }
	report := func(body string) {
		t.Helper()
		if st, b := h.presenceAs(desk, body); st != 200 {
			t.Fatalf("report: %d %s", st, b)
		}
	}
	check := func(what string, want bool) {
		t.Helper()
		if h.active("yk-git") != want {
			t.Errorf("%s: want active %v", what, want)
		}
	}
	check("no report", false)
	report(`{"active":true,"keys":["yk-git","yk-login"]}`)
	check("active", true)
	if h.active("mac-git") {
		t.Error("a key that the report does not list is active")
	}
	// Exactly 20 seconds old is still fresh. Older is inactive.
	now = base.Add(20 * time.Second)
	check("20s", true)
	now = base.Add(21 * time.Second)
	check("stale", false)
	report(`{"active":false,"keys":["yk-git"]}`)
	check("idle", false)
	report(`{"active":true,"keys":["mac-git"]}`)
	check("the YubiKey is out", false)
}

func TestPresenceDroppedOnPairChange(t *testing.T) {
	h, _, desk := pairTwo(t)
	report := func() {
		t.Helper()
		if st, _ := h.presenceAs(desk, `{"active":true,"keys":["yk-git"]}`); st != 200 {
			t.Fatal("report")
		}
		if !h.active("yk-git") {
			t.Fatal("after report: not active")
		}
	}
	report()
	// A token update keeps the report.
	if st, b := h.doAs(desk, "POST", "/v1/token", []byte(`{"apns_token":"beef","apns_env":"production"}`)); st != 200 {
		t.Fatalf("token: %d %s", st, b)
	}
	if !h.active("yk-git") {
		t.Fatal("after token: not active")
	}
	// A re-pair drops it.
	h.mustPair(desk)
	if h.active("yk-git") {
		t.Fatal("after re-pair: active")
	}
	report()
	// Unpairing the desk drops it.
	if err := h.s.UnpairDevice("desk"); err != nil {
		t.Fatal(err)
	}
	h.s.mu.Lock()
	left := len(h.s.presence)
	h.s.mu.Unlock()
	if left != 0 {
		t.Fatalf("%d reports left after unpair", left)
	}
}

func TestPayloadAndPresenceAgeByWallClock(t *testing.T) {
	h, _, desk := pairTwo(t)
	st := &agentConn{}
	h.s.storePayload(st, sshwire.AppendString(nil, []byte("p")))
	h.presenceAs(desk, `{"active":true,"keys":["yk-git"]}`)
	for _, e := range h.s.payloads[0] {
		if e.expires != e.expires.Round(0) {
			t.Error("the payload expiry has a monotonic reading")
		}
	}
	for _, p := range h.s.presence {
		if p.at != p.at.Round(0) {
			t.Error("the presence time has a monotonic reading")
		}
	}
	if len(h.s.payloads[0]) != 1 || len(h.s.presence) != 1 {
		t.Fatal("nothing stored")
	}
}

func TestPresenceIgnoresUnknownNames(t *testing.T) {
	h, _, desk := pairTwo(t)
	// "new" is a key this relay does not have yet. "git" is a key of the phone.
	if st, b := h.presenceAs(desk, `{"active":true,"keys":["new","git","yk-git"]}`); st != 200 {
		t.Fatalf("report: %d %s", st, b)
	}
	if !h.active("yk-git") {
		t.Fatal("the known name did not count")
	}
	for _, p := range h.s.presence {
		if len(p.keys) != 1 || p.keys[0] != "yk-git" {
			t.Fatalf("stored %v", p.keys)
		}
	}
}

// checkOrder compares the whole list, so every key is there exactly once. The comment of a key
// is "<device>-<key name>", and the devices of these tests have no "-" in their names.
func (h *harness) checkOrder(what, want string) {
	h.t.Helper()
	names := listNames(h.t, h)
	for i, c := range names {
		_, names[i], _ = strings.Cut(c, "-")
	}
	if got := strings.Join(names, " "); got != want {
		h.t.Errorf("%s:\n got %s\nwant %s", what, got, want)
	}
}

func (h *harness) mustReport(d *signer, body string) {
	h.t.Helper()
	if st, b := h.presenceAs(d, body); st != 200 {
		h.t.Fatalf("report: %d %s", st, b)
	}
}

// ssh offers the keys in the order of the list. So the login keys at an active device come first, then the
// other login keys, then the keys that cannot sign a login.
func TestIdentitiesOrderByPresence(t *testing.T) {
	h := newHarness(t, nil)
	phone := newSigner(t, "iphone", "git", "login", "ssh-ca")
	mac := newSigner(t, "mac", "mac-git", "mac-login", "yk-ca", "yk-git", "yk-login")
	h.mustPair(phone)
	h.mustPair(mac)
	base := time.Now()
	now := base
	h.s.Now = func() time.Time { return now }
	const all = `"keys":["yk-login","yk-git","yk-ca","mac-login","mac-git"]}`
	const loginFirst = "login mac-login yk-git yk-login git mac-git ssh-ca yk-ca"
	const macFirst = "mac-login yk-git yk-login login git mac-git ssh-ca yk-ca"
	h.checkOrder("no report", loginFirst)

	h.mustReport(mac, `{"active":true,`+all)
	h.checkOrder("active", macFirst)
	now = base.Add(20 * time.Second)
	h.checkOrder("20s", macFirst)
	now = base.Add(21 * time.Second)
	h.checkOrder("stale", loginFirst)

	h.mustReport(mac, `{"active":false,`+all)
	h.checkOrder("not active", loginFirst)

	h.mustReport(mac, `{"active":true,"keys":["mac-git","mac-login"]}`)
	h.checkOrder("the YubiKey is out", "mac-login login yk-git yk-login git mac-git ssh-ca yk-ca")

	// Two active devices make one group, sorted by name.
	other := newSigner(t, "other", "mac-git-2", "mac-login-2")
	h.mustPair(other)
	h.mustReport(mac, `{"active":true,`+all)
	h.mustReport(other, `{"active":true,"keys":["mac-git-2","mac-login-2"]}`)
	h.checkOrder("two active", "mac-login mac-login-2 yk-git yk-login login git mac-git mac-git-2 ssh-ca yk-ca")
}

// A label does not change what a key signs. A name that the design does not have stays in the rest.
func TestIdentitiesOrderByKeyName(t *testing.T) {
	h := newHarness(t, nil)
	phone := newSigner(t, "iphone", "git-oss", "login", "login-work")
	h.mustPair(phone)
	mac := newSigner(t, "mac", "mac-git-login", "mac-git-oss", "mac-login-home-2", "mac-login-work", "mac-login-", "mac-login--x", "mac-logins", "yk-login-2")
	h.mustPair(mac)
	h.mustReport(mac, `{"active":true,"keys":["mac-git-login","mac-git-oss","mac-login-home-2","mac-login-work","mac-login-","mac-login--x","mac-logins","yk-login-2"]}`)
	h.checkOrder("labels", "mac-login-home-2 mac-login-work login login-work git-oss mac-git-login mac-git-oss mac-login- mac-login--x mac-logins yk-login-2")

	// The rule is the same for the names of the iPhone keys.
	h.mustReport(phone, `{"active":true,"keys":["git-oss","login","login-work"]}`)
	h.checkOrder("iPhone names", "login login-work mac-login-home-2 mac-login-work git-oss mac-git-login mac-git-oss mac-login- mac-login--x mac-logins yk-login-2")
}
