package gateway

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"maps"
	"net/http"
	"net/netip"
	"slices"
	"strconv"
	"sync"
	"time"

	"github.com/evanmroche/agent-sign/relay/internal/apns"
	"github.com/evanmroche/agent-sign/relay/internal/pushwire"
)

const (
	// atApple is the most pushes on their way to Apple at one time.
	atApple = 100
	// appleTime is shorter than one try of a relay, so the relay still gets an answer.
	appleTime = 4 * time.Second
	// keepTime is the longest time that Apple keeps a banner for a phone that is off.
	keepTime = 75 * time.Second
	// throttleWait is the shortest wait after Apple says that a phone gets too many pushes.
	throttleWait = time.Minute
)

// Pusher is apns.Client.
type Pusher interface {
	Send(ctx context.Context, env, deviceToken string, n apns.Notification) error
}

// Server answers the relays. Nothing that it logs comes from a call: only fixed words and numbers.
type Server struct {
	cfg    *Config
	push   Pusher
	now    func() time.Time
	log    *log.Logger
	limits *limits
	slots  chan struct{}

	mu     sync.Mutex
	totals map[string]int
	since  time.Time
	warned map[string]time.Time
}

// New returns a server with empty limits.
func New(cfg *Config, push Pusher, now func() time.Time, logger *log.Logger) *Server {
	return &Server{cfg: cfg, push: push, now: now, log: logger, limits: newLimits(cfg.DailyCap),
		slots: make(chan struct{}, atApple), totals: map[string]int{}, since: now(), warned: map[string]time.Time{}}
}

// HTTP returns the web server around s. Its own log is off, because its lines hold addresses.
func (s *Server) HTTP() *http.Server {
	return &http.Server{Handler: s, ErrorLog: log.New(io.Discard, "", 0), MaxHeaderBytes: 16 << 10,
		ReadHeaderTimeout: 5 * time.Second, ReadTimeout: 10 * time.Second, WriteTimeout: 20 * time.Second, IdleTimeout: time.Minute}
}

// Run cleans the memory each minute and logs the totals each day, until ctx ends.
func (s *Server) Run(ctx context.Context) {
	t := time.NewTicker(time.Minute)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			s.tick()
		}
	}
}

func (s *Server) tick() {
	now := s.now()
	s.limits.sweep(now)
	s.mu.Lock()
	due := now.Sub(s.since) >= day
	s.mu.Unlock()
	if due {
		s.LogTotals()
	}
}

// LogTotals logs the number of answers of each kind since the last time.
func (s *Server) LogTotals() {
	s.mu.Lock()
	defer s.mu.Unlock()
	line := "totals:"
	for _, name := range slices.Sorted(maps.Keys(s.totals)) {
		line += fmt.Sprintf(" %s=%d", name, s.totals[name])
	}
	s.log.Print(line)
	clear(s.totals)
	s.since = s.now()
}

// warn logs one kind of trouble, at most once an hour. kind is a fixed text.
func (s *Server) warn(kind string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	now := s.now()
	if at, ok := s.warned[kind]; ok && now.Sub(at) < time.Hour {
		return
	}
	s.warned[kind] = now
	s.log.Print("alarm: " + kind)
}

// result is one answer. err is "" after a success.
type result struct {
	status int
	err    string
	wait   time.Duration
}

func slowDown(wait time.Duration) result {
	return result{http.StatusTooManyRequests, pushwire.ErrorSlowDown, wait}
}

var (
	badRequest = result{status: http.StatusBadRequest, err: pushwire.ErrorBadRequest}
	badAuth    = result{status: http.StatusUnauthorized, err: pushwire.ErrorBadAuth}
	badClock   = result{status: http.StatusUnauthorized, err: pushwire.ErrorClock}
	unknownKey = result{status: http.StatusGone, err: pushwire.ErrorUnknownKey}
	ended      = result{status: http.StatusGone, err: pushwire.ErrorTicketEnded}
	off        = result{status: http.StatusServiceUnavailable, err: pushwire.ErrorOff}
	apple      = result{status: http.StatusBadGateway, err: pushwire.ErrorApple}
	tokenDead  = result{status: http.StatusGone, err: pushwire.ErrorTokenDead}
)

func (s *Server) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	res := off
	defer func() {
		if recover() != nil { // the value can hold parts of the call
			s.warn("a call crashed")
			res = off
		}
		s.answer(w, res)
	}()
	switch {
	case r.URL.Path == "/healthz" && (r.Method == http.MethodGet || r.Method == http.MethodHead):
		res = result{status: http.StatusOK, err: "healthz"}
	case r.URL.Path != pushwire.PushPath:
		res = result{status: http.StatusNotFound, err: pushwire.ErrorBadRequest}
	case r.Method != http.MethodPost:
		w.Header().Set("Allow", http.MethodPost)
		res = result{status: http.StatusMethodNotAllowed, err: pushwire.ErrorBadRequest}
	case s.cfg.Off:
	default:
		res = s.handle(w, r)
	}
}

func (s *Server) answer(w http.ResponseWriter, res result) {
	h := w.Header()
	h.Set("Cache-Control", "no-store")
	if res.err == "healthz" {
		h.Set("Content-Type", "text/plain; charset=utf-8")
		io.WriteString(w, "ok\n")
		return
	}
	a := pushwire.Answer{OK: res.err == "", Error: res.err}
	if res.err == pushwire.ErrorClock {
		a.Time = s.now().Unix()
	}
	if res.wait > 0 {
		h.Set("Retry-After", strconv.FormatInt(int64((res.wait+time.Second-1)/time.Second), 10))
	}
	h.Set("Content-Type", "application/json")
	w.WriteHeader(res.status)
	json.NewEncoder(w).Encode(a)
	name := res.err
	if a.OK {
		name = "ok"
	}
	s.mu.Lock()
	s.totals[name]++
	s.mu.Unlock()
}

// client returns the address that the limits count.
func (s *Server) client(r *http.Request) (netip.Addr, bool) {
	if s.cfg.ClientHeader == "" {
		a, err := netip.ParseAddrPort(r.RemoteAddr)
		return a.Addr(), err == nil
	}
	v := r.Header.Values(s.cfg.ClientHeader)
	if len(v) != 1 {
		return netip.Addr{}, false
	}
	a, err := netip.ParseAddr(v[0])
	return a, err == nil
}

// handle does the checks up to the address, and counts a failure against the address.
func (s *Server) handle(w http.ResponseWriter, r *http.Request) result {
	if r.ContentLength > pushwire.MaxBody {
		return badRequest
	}
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, pushwire.MaxBody))
	if err != nil {
		return badRequest
	}
	addr, ok := s.client(r)
	if !ok {
		s.warn("a call has no client address: look at GATEWAY_CLIENT_HEADER and the proxy")
		return badRequest
	}
	from := s.limits.addressKey(addr)
	if wait := s.limits.call(from, s.now()); wait > 0 {
		return slowDown(wait)
	}
	res := s.checked(r, body, from)
	switch res {
	case badRequest, badAuth, tokenDead, ended, unknownKey:
		s.limits.failed(from, s.now())
	}
	return res
}

// checked does the other checks, in the order of the design, and sends the push.
func (s *Server) checked(r *http.Request, body []byte, from key) result {
	now := s.now()
	var c pushwire.PushCall
	if pushwire.StrictJSON(body, &c) != nil || len(c.Blob) != pushwire.BlobSize {
		return badRequest
	}
	// A relay with a slow clock can name a time that is just over. An older one is a mistake.
	if c.Expires < now.Add(-pushwire.MaxSkew).Unix() {
		return badRequest
	}
	t, err := pushwire.OpenTicket(s.cfg.TicketKeys, s.cfg.Host, c.Ticket, now)
	switch {
	case errors.Is(err, pushwire.ErrUnknownKey):
		return unknownKey
	case errors.Is(err, pushwire.ErrTicketEnded):
		return ended
	case err != nil:
		return badRequest
	}
	at, nonce, ok := pushwire.CheckCall(r.Header, t.Key, s.cfg.Host, body)
	if !ok {
		return badAuth
	}
	if now.Sub(at).Abs() > pushwire.MaxSkew {
		return badClock
	}
	select {
	case s.slots <- struct{}{}:
		defer func() { <-s.slots }()
	default:
		s.warn("too many pushes at one time")
		return off
	}
	v := s.limits.take(from, s.limits.key("nonce", string(t.Key)+nonce), s.limits.key("ticket", t.ID), s.limits.key("phone", t.Token), now)
	switch {
	case v.replay:
		return badAuth
	case v.wait > 0:
		if v.capped {
			s.warn("the daily cap is reached")
		}
		return slowDown(v.wait)
	}
	n := apns.Notification{Blob: c.Blob, Expires: min(c.Expires, now.Add(keepTime).Unix())}
	// The push goes on when the caller hangs up. If not, a caller could hide that its token is dead.
	ctx, cancel := context.WithTimeout(context.WithoutCancel(r.Context()), appleTime)
	defer cancel()
	return s.sent(s.push.Send(ctx, "production", t.Token, n), from)
}

// sent turns the answer of Apple into ours.
func (s *Server) sent(err error, from key) result {
	status, reason, retryAfter := apns.Refusal(err)
	switch {
	case err == nil:
		s.limits.passed(from, s.now())
		return result{status: http.StatusOK}
	case errors.Is(err, apns.ErrUnregistered):
		if s.limits.deadToken(s.now()) {
			s.warn("many dead push addresses: new callers wait")
		}
		return tokenDead
	case status == http.StatusTooManyRequests && reason == "TooManyRequests":
		return slowDown(max(retryAfter, throttleWait))
	case status == 0:
		s.warn("Apple gives no answer")
	default:
		s.warn(fmt.Sprintf("Apple refuses a push: status %d, %s", status, knownReason(reason)))
	}
	return apple
}

// knownReason keeps any other text of the answer out of the log.
func knownReason(reason string) string {
	switch reason {
	case "BadTopic", "TopicDisallowed", "MissingTopic", "BadCertificateEnvironment", "ExpiredProviderToken", "InvalidProviderToken",
		"MissingProviderToken", "TooManyProviderTokenUpdates", "Forbidden", "PayloadTooLarge", "InternalServerError",
		"ServiceUnavailable", "Shutdown", "BadExpirationDate", "BadCollapseId", "InvalidPushType":
		return reason
	}
	return "another reason"
}
