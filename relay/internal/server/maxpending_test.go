package server

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/evanmroche/agent-sign/relay/internal/caller"
)

func TestMaxPendingConfig(t *testing.T) {
	load := func(more string) (Config, error) {
		p := filepath.Join(t.TempDir(), "config.json")
		os.WriteFile(p, []byte(`{"name":"vm","url":"https://s.example.com","listen":"127.0.0.1:1"`+more+`}`), 0o600)
		return LoadConfig(p)
	}
	for more, want := range map[string]int{"": 3, `,"max_pending":0`: 3, `,"max_pending":1`: 1, `,"max_pending":10`: 10, `,"max_pending":11`: 11} {
		if c, err := load(more); err != nil || c.MaxPending != want {
			t.Errorf("%q: %d %v, want %d", more, c.MaxPending, err, want)
		}
	}
	for _, bad := range []int{-1, 12, 9300000000} {
		want := fmt.Sprintf("max_pending is %d. It must be from 1 to 11", bad)
		if _, err := load(fmt.Sprintf(`,"max_pending":%d`, bad)); err == nil || !strings.Contains(err.Error(), want) {
			t.Errorf("%d: %v, want %q", bad, err, want)
		}
	}
}

// Each relay admits max_pending requests of one uid, and refuses the next one.
func TestMaxPending(t *testing.T) {
	for _, c := range []struct{ set, want int }{{0, 3}, {1, 1}, {10, 10}, {maxPending, maxPending}} {
		t.Run(fmt.Sprint(c.set), func(t *testing.T) {
			h := newHarness(t, func(cfg *Config) {
				cfg.MaxPending = c.set
				cfg.Rate.Max = 100 // so that only max_pending refuses
				cfg.TimeoutSeconds = 30
			})
			h.pair()
			var chs []chan signResult
			for i := range c.want {
				chs = append(chs, asyncSign(h.client(), h.loginPub, []byte{byte(i)}))
			}
			rs := h.waitPending(c.want)
			start := time.Now()
			if _, err := h.client().Sign(h.loginPub, []byte("one more")); err == nil || time.Since(start) > 2*time.Second {
				t.Fatalf("request %d was not refused at once: %v", c.want+1, err)
			}
			if !strings.Contains(h.logs.String(), "result=refused(too many pending for uid)") {
				t.Fatalf("log:\n%s", h.logs.String())
			}
			if n := len(h.pending()); n != c.want {
				t.Fatalf("%d pending, want %d", n, c.want)
			}
			for _, r := range rs {
				h.answer(r.ID, false, "")
			}
			for _, ch := range chs {
				waitResult(t, ch)
			}
		})
	}
}

// uids makes the relay see each new connection as one of the uid that the result holds. All of them
// have the same real uid, so the connection cap per uid is off. Call it before the first connection.
func uids(h *harness) *atomic.Uint32 {
	var uid atomic.Uint32
	h.s.mu.Lock()
	defer h.s.mu.Unlock()
	h.s.agentMaxUID = maxAgentConns
	h.s.agent.lookup = func(*net.UnixConn) (caller.Info, error) { return caller.Info{UID: uid.Load()}, nil }
	return &uid
}

// All uids together have at most maxPendingTotal open requests.
func TestPendingTotal(t *testing.T) {
	for name, c := range map[string]struct {
		set  int
		open []int // the open requests of uid 1, 2, and so on
	}{
		"the most for one uid": {maxPending, []int{11, 3}},
		"the default":          {0, []int{3, 3, 3, 3, 2}},
	} {
		t.Run(name, func(t *testing.T) {
			h := newHarness(t, func(cfg *Config) {
				cfg.MaxPending = c.set
				cfg.Rate.Max = 100 // so that only the pending limits refuse
				cfg.TimeoutSeconds = 30
			})
			uid := uids(h)
			h.pair()
			refused := func(as int, why string) {
				t.Helper()
				uid.Store(uint32(as))
				line := fmt.Sprintf(" uid=%d pid=0 exe=\"\" result=refused(%s) ", as, why)
				before := strings.Count(h.logs.String(), line)
				if _, err := h.client().Sign(h.loginPub, []byte("one more")); err == nil {
					t.Fatalf("uid %d: one more was admitted", as)
				}
				if strings.Count(h.logs.String(), line) != before+1 {
					t.Fatalf("no %q in:\n%s", line, h.logs.String())
				}
			}
			n := 0
			for i, open := range c.open {
				uid.Store(uint32(i + 1))
				for range open {
					n++
					asyncSign(h.client(), h.loginPub, []byte{byte(n)})
					h.waitPending(n)
				}
				if i == 0 {
					refused(1, "too many pending for uid")
				}
			}
			if n != maxPendingTotal {
				t.Fatalf("the test opens %d requests, want %d", n, maxPendingTotal)
			}
			// The limit of the uid comes first. A uid under its own limit gets the other reason.
			refused(1, "too many pending for uid")
			refused(9, "too many pending")

			// One place is free again after a request ends.
			h.answer(h.pending()[0].ID, false, "")
			asyncSign(h.client(), h.loginPub, []byte("after"))
			h.waitPending(n)
			refused(8, "too many pending")
			for _, r := range h.pending() {
				h.answer(r.ID, false, "")
			}
		})
	}
}

// A sign-any request goes to two devices here, and counts once in the total.
func TestPendingTotalCountsSignAnyOnce(t *testing.T) {
	h, phone, desk := pairTwo(t)
	h.s.mu.Lock()
	h.s.rateMax = 100
	h.s.mu.Unlock()
	uid := uids(h)
	data := sshsigData([]byte("w"))
	for i := range maxPendingTotal {
		uid.Store(uint32(i/defaultPending + 1))
		h.asyncSignAny("yk-git,git", data)
		eventually(t, "the request is on both devices", func() bool {
			return len(h.pendingAs(phone)) == i+1 && len(h.pendingAs(desk)) == i+1
		})
	}
	uid.Store(9)
	if b := h.rawAgent(signAnyMsg("yk-git,git", data)); !bytes.Equal(b, failure) || !strings.Contains(h.logs.String(), "result=refused(too many pending) ") {
		t.Fatalf("one more: %x\n%s", b, h.logs.String())
	}
	for _, r := range h.pendingAs(phone) {
		h.answerAs(phone, r.ID, false, "")
	}
}

func TestAgentConnsFollowMaxPending(t *testing.T) {
	for set, want := range map[int]int{0: 8, 1: 8, 3: 8, 4: 9, 10: 15, maxPending: 16} {
		h := newHarness(t, func(c *Config) { c.MaxPending = set })
		n := 0
		for n < maxAgentConns && h.s.addConn(1) == "" {
			n++
		}
		if n != want {
			t.Errorf("max_pending %d: %d connections for one uid, want %d", set, n, want)
		}
		// Another uid still gets a connection.
		if why := h.s.addConn(2); why != "" {
			t.Errorf("max_pending %d: other uid: %s", set, why)
		}
	}
}

// The devices take a list of at most 32 MiB (maxList in RelayClient.swift). The largest
// requests must fit in it, as many as all uids together can have open.
func TestLargestListFitsTheDevices(t *testing.T) {
	const maxList = 32 << 20
	b64 := func(n int) string { return base64.StdEncoding.EncodeToString(make([]byte, n)) }
	// JSON writes this character as 6 bytes.
	text := func(n int) string { return strings.Repeat("\x01", n) }
	payload, objects, remote := b64(maxPayload), b64(maxObjects), text(maxRemote)
	var chain []string
	for range 9 {
		chain = append(chain, text(64))
	}
	r := Request{ID: newID(), Relay: text(64), RK: text(64), State: StatePending, Key: text(64), Device: text(64),
		PublicKey: b64(maxKeyBlob), Data: b64(maxSignData), Payload: &payload, Objects: &objects, Remote: &remote,
		Caller: caller.Info{User: text(256), Exe: text(4096), Cmdline: text(4096), Cwd: text(4096), Chain: chain},
	}
	for range maxBinds {
		r.Binds = append(r.Binds, Bind{HostKey: b64(maxBindBytes / maxBinds), SessionID: b64(maxSessID), Signature: b64(64)})
	}
	rs := make([]Request, maxPendingTotal)
	for i := range rs {
		rs[i] = r
	}
	b, err := json.Marshal(map[string][]Request{"requests": rs})
	if err != nil {
		t.Fatal(err)
	}
	if len(b) > maxList {
		t.Errorf("%d requests are %d bytes, over %d", maxPendingTotal, len(b), maxList)
	}
}
