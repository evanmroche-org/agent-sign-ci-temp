package apns

import (
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
	"time"
)

// A redirect must not take the JWT and the push to another place.
func TestNoRedirect(t *testing.T) {
	var elsewhere atomic.Int32
	other := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) { elsewhere.Add(1) }))
	defer other.Close()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, other.URL, http.StatusTemporaryRedirect)
	}))
	defer srv.Close()
	c := New(testKey(t), "KID", "TEAM", "com.example.agentsign")
	c.DevURL = srv.URL
	if status, _, _ := Refusal(push(c, 5*time.Second)); status != http.StatusTemporaryRedirect || elsewhere.Load() != 0 {
		t.Errorf("status %d, %d calls to another place", status, elsewhere.Load())
	}
}

func TestOnce(t *testing.T) {
	for _, tc := range []struct {
		a     answer
		tries int
	}{
		{answer{status: 503, reason: "ServiceUnavailable"}, 1},
		{answer{status: 429, reason: "TooManyRequests"}, 1},
		{answer{status: 403, reason: "ExpiredProviderToken"}, 2},
	} {
		c, tokens := fakeAPNs(t, tc.a)
		c.Once = true
		err := push(c, 10*time.Second)
		if n := len(tokens()); n != tc.tries || (err == nil) != (tc.tries == 2) {
			t.Errorf("%s: %d tries, %v", tc.a.reason, n, err)
		}
	}
}
