package server

import (
	"bytes"
	"context"
	"log"
	"strings"
	"testing"

	"github.com/evanmroche/agent-sign/relay/internal/apns"
)

type fakePusher struct{ ch chan string }

func (*fakePusher) HasKey(string) bool { return true }

func (f *fakePusher) Send(ctx context.Context, env, token string, n apns.Notification) error {
	f.ch <- env + " " + token + " " + n.ID + " " + n.RK
	return nil
}

func (f *fakePusher) Clear(ctx context.Context, env, token string, n apns.Notification) error {
	f.ch <- "clear " + env + " " + token + " " + n.ID + " " + n.RK
	return nil
}

// The ntfy URL can be a secret, and the text of a url.Error holds it.
func TestNtfyURLIsNotLogged(t *testing.T) {
	var logs bytes.Buffer
	postNtfy("http://user:pw@127.0.0.1:1/my-secret-topic", "x", log.New(&logs, "", 0))
	if got := logs.String(); !strings.HasPrefix(got, "ntfy: dial tcp") || strings.Contains(got, "secret") || strings.Contains(got, "user") {
		t.Errorf("log: %q", got)
	}
}
