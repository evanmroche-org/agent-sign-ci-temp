package pushwire

import (
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"net/http"
	"strconv"
	"strings"
	"time"
)

// The calls to the push service.
const (
	PushPath   = "/v1/push"
	RevokePath = "/v1/revoke"
	// MaxBody is the longest body that the service reads.
	MaxBody = 2048
	// BlobSize is the length of every blob.
	BlobSize = 12 + plainSize + 16
	// MaxSkew is the longest time between the clocks of the relay and the service.
	MaxSkew = 120 * time.Second
	// NonceSize is the length of the nonce of a call.
	NonceSize = 16

	HeaderTime  = "Agent-Sign-Time"
	HeaderNonce = "Agent-Sign-Nonce"
	HeaderAuth  = "Agent-Sign-Auth"
)

// The most pushes that the service takes for one ticket. A relay shares them out between its users.
const (
	ShortTime = 10 * time.Minute
	Day       = 24 * time.Hour

	TicketShort = 20  // in ShortTime
	TicketDay   = 200 // in Day
)

// The values of "error" in an answer of the push service.
const (
	ErrorBadRequest  = "bad_request"  // 400
	ErrorBadAuth     = "bad_auth"     // 401
	ErrorClock       = "clock"        // 401, with the time of the service
	ErrorRevoked     = "revoked"      // 403
	ErrorTokenDead   = "token_dead"   // 410
	ErrorTicketEnded = "ticket_ended" // 410
	ErrorUnknownKey  = "unknown_key"  // 410
	ErrorSlowDown    = "slow_down"    // 429, with Retry-After
	ErrorApple       = "apple"        // 502
	ErrorOff         = "off"          // 503
)

// PushCall is the body of a push. Blob is what Seal returns.
type PushCall struct {
	Ticket  []byte `json:"ticket"`
	Blob    []byte `json:"blob"`
	Expires int64  `json:"expires"`
}

// RevokeCall is the body of a revoke. The phone sends it, with no signature: the secret is the proof.
type RevokeCall struct {
	Ticket []byte `json:"ticket"`
	Secret []byte `json:"secret"`
}

// Answer is the body of each answer. Error is "" after a success.
type Answer struct {
	OK    bool   `json:"ok"`
	Error string `json:"error,omitempty"`
	Time  int64  `json:"time,omitempty"` // only with ErrorClock
}

// callText is what the relay signs for a push.
func callText(host, unix, nonce string, body []byte) []byte {
	sum := sha256.Sum256(body)
	return []byte(strings.Join([]string{"agent-sign-push-v1", host, http.MethodPost, PushPath, unix, nonce, hex.EncodeToString(sum[:])}, "\n"))
}

// SignCall puts the time, a new nonce, and the signature of a push into h.
func SignCall(h http.Header, key ed25519.PrivateKey, host string, now time.Time, body []byte) {
	nonce := make([]byte, NonceSize)
	rand.Read(nonce)
	signCall(h, key, host, strconv.FormatInt(now.Unix(), 10), base64.RawURLEncoding.EncodeToString(nonce), body)
}

func signCall(h http.Header, key ed25519.PrivateKey, host, unix, nonce string, body []byte) {
	h.Set(HeaderTime, unix)
	h.Set(HeaderNonce, nonce)
	h.Set(HeaderAuth, base64.StdEncoding.EncodeToString(ed25519.Sign(key, callText(host, unix, nonce, body))))
}

// CheckCall checks the signature of a push, and returns its time and nonce. The caller checks both:
// a good signature can be old, or a copy.
func CheckCall(h http.Header, key ed25519.PublicKey, host string, body []byte) (at time.Time, nonce string, ok bool) {
	for _, name := range []string{HeaderTime, HeaderNonce, HeaderAuth} {
		if len(h.Values(name)) != 1 {
			return at, "", false
		}
	}
	unix, nonce := h.Get(HeaderTime), h.Get(HeaderNonce)
	n, err := strconv.ParseInt(unix, 10, 64)
	if err != nil || strconv.FormatInt(n, 10) != unix {
		return at, "", false
	}
	if !is16Bytes(nonce) {
		return at, "", false
	}
	sig, err := base64.StdEncoding.Strict().DecodeString(h.Get(HeaderAuth))
	if err != nil || len(key) != ed25519.PublicKeySize || !ed25519.Verify(key, callText(host, unix, nonce, body), sig) {
		return at, "", false
	}
	return time.Unix(n, 0), nonce, true
}
