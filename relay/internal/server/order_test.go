package server

import (
	"encoding/json"
	"os"
	"regexp"
	"strings"
	"testing"
	"time"
)

// at makes a call of d that names the time t.
func (h *harness) at(d *signer, t int64, method, path, body string) (int, string) {
	h.t.Helper()
	st, b := h.raw(method, path, []byte(body), h.headers(method, path, []byte(body), authOpts{key: d.transport, time: t}))
	return st, string(b)
}

func keysJSON(d *signer, names ...string) string {
	m := map[string]string{}
	for _, n := range names {
		m[n] = authorizedLine(d.pub(n), d.comment(n))
	}
	b, _ := json.Marshal(map[string]any{"keys": m})
	return string(b)
}

const (
	tokenOn  = `{"apns_token":"beef","apns_env":"production"}`
	tokenOff = `{"apns_token":"","apns_env":"production"}`
)

func isLate(st int, body string) bool { return st == 409 && strings.Contains(body, "4 minutes") }

// A call that comes late does not undo a newer one of the same device, also after a restart.
func TestLateCallUndoesNothing(t *testing.T) {
	h := newHarness(t, withAPNs)
	phone := newSigner(t, "phone", "git", "login")
	h.mustPair(phone)
	h.s.devices[0].Paired -= 1000
	now := time.Now().Unix()
	if st, b := h.at(phone, now, "POST", "/v1/keys", keysJSON(phone, "git")); st != 200 {
		t.Fatal(st, b)
	}
	if st, b := h.at(phone, now, "POST", "/v1/token", tokenOff); st != 200 {
		t.Fatal(st, b)
	}
	check := func(h *harness) {
		t.Helper()
		if st, b := h.at(phone, now-60, "POST", "/v1/keys", keysJSON(phone, "git", "login")); !isLate(st, b) {
			t.Errorf("late keys: %d %s", st, b)
		}
		if st, b := h.at(phone, now-1, "POST", "/v1/token", tokenOn); !isLate(st, b) {
			t.Errorf("late token: %d %s", st, b)
		}
		if got := listNames(t, h); len(got) != 1 {
			t.Errorf("the deleted key is back: %v", got)
		}
		if h.s.Devices()[0].Push {
			t.Error("the push address is back")
		}
	}
	check(h)
	h = newHarnessDir(t, withAPNs, h.s.stateDir)
	check(h)
	// Two calls in one second have no order.
	if st, b := h.at(phone, now, "POST", "/v1/keys", keysJSON(phone, "login")); st != 200 {
		t.Errorf("the same second: %d %s", st, b)
	}
}

// The keys and the push address are two things. A call about one says nothing about the other.
func TestLateCallAboutAnotherThing(t *testing.T) {
	h := newHarness(t, withAPNs)
	phone := newSigner(t, "phone", "git", "login")
	h.mustPair(phone)
	h.s.devices[0].Paired -= 1000
	now := time.Now().Unix()
	if st, b := h.at(phone, now+1, "POST", "/v1/token", tokenOn); st != 200 {
		t.Fatal(st, b)
	}
	if st, b := h.at(phone, now, "POST", "/v1/keys", keysJSON(phone, "git")); st != 200 {
		t.Errorf("keys: %d %s", st, b)
	}
}

// A call from before the pairing does not change the new pairing.
func TestLateCallFromBeforeThePairing(t *testing.T) {
	h := newHarness(t, nil)
	phone := newSigner(t, "phone", "git")
	h.mustPair(phone)
	if err := h.s.UnpairDevice("phone"); err != nil {
		t.Fatal(err)
	}
	h.mustPair(phone)
	paired := h.s.Devices()[0].Paired
	if st, b := h.at(phone, paired-1, "DELETE", "/v1/device", ""); !isLate(st, b) {
		t.Errorf("late removal: %d %s", st, b)
	}
	if st, b := h.at(phone, paired-1, "POST", "/v1/keys", keysJSON(phone, "git")); !isLate(st, b) {
		t.Errorf("late keys: %d %s", st, b)
	}
	// The app sends its push address right after the pairing, also when its clock is a little behind.
	if st, b := h.at(phone, paired-5, "POST", "/v1/token", tokenOff); st != 200 {
		t.Errorf("token: %d %s", st, b)
	}
	if st, b := h.at(phone, paired, "DELETE", "/v1/device", ""); st != 200 || len(h.s.Devices()) != 0 {
		t.Errorf("removal: %d %s", st, b)
	}
}

// A device whose clock was set back can change its keys again after at most 4 minutes.
func TestClockSetBack(t *testing.T) {
	h := newHarness(t, nil)
	phone := newSigner(t, "phone", "git")
	h.mustPair(phone)
	base := time.Now()
	now := base
	h.s.Now = func() time.Time { return now }
	body := keysJSON(phone, "git")
	send := func(ahead int64) (int, string) { return h.at(phone, now.Unix()+ahead, "POST", "/v1/keys", body) }
	// The worst case: from 2 minutes ahead to 2 minutes behind.
	if st, b := send(120); st != 200 {
		t.Fatal(st, b)
	}
	if st, b := send(-120); !isLate(st, b) {
		t.Errorf("at once: %d %s", st, b)
	}
	now = base.Add(4 * time.Minute)
	if st, b := send(-120); st != 200 {
		t.Errorf("after 4 minutes: %d %s", st, b)
	}
	// The clock of the relay was wrong by a day, and is good now. No call of that day can come again.
	now = base.Add(24 * time.Hour)
	if st, b := send(0); st != 200 {
		t.Fatal(st, b)
	}
	h.s.devices[0].Paired = now.Unix()
	now = base.Add(5 * time.Minute)
	if st, b := send(0); st != 200 {
		t.Errorf("after the clock of the relay went back: %d %s", st, b)
	}
	if st, b := h.at(phone, now.Unix(), "DELETE", "/v1/device", ""); st != 200 {
		t.Errorf("removal: %d %s", st, b)
	}
}

// A file from an older relay does not say what each call was about. It loads, and holds nothing back.
func TestCallsOfAnOlderRelay(t *testing.T) {
	h := newHarness(t, nil)
	phone := newSigner(t, "phone", "git")
	h.mustPair(phone)
	now := time.Now().Unix()
	if st, b := h.at(phone, now+5, "POST", "/v1/keys", keysJSON(phone, "git")); st != 200 {
		t.Fatal(st, b)
	}
	file, err := os.ReadFile(h.s.pairingPath())
	if err != nil || !strings.Contains(string(file), `"path": "/v1/keys"`) {
		t.Fatalf("%v\n%s", err, file)
	}
	old := regexp.MustCompile(`,\s*"path": "/v1/keys"`).ReplaceAllString(string(file), "")
	if err := os.WriteFile(h.s.pairingPath(), []byte(old), 0o600); err != nil {
		t.Fatal(err)
	}
	h = newHarnessDir(t, nil, h.s.stateDir)
	if st, b := h.at(phone, now+1, "POST", "/v1/keys", keysJSON(phone, "git")); st != 200 {
		t.Errorf("%d %s", st, b)
	}
}
