package apns

import (
	"context"
	"testing"
	"time"
)

func TestRefusal(t *testing.T) {
	c, _ := fakeAPNs(t, answer{status: 403, reason: "TopicDisallowed", retryAfter: "7"})
	err := push(c, 10*time.Second)
	if status, reason, after := Refusal(err); status != 403 || reason != "TopicDisallowed" || after != 7*time.Second {
		t.Error(status, reason, after)
	}
	if status, _, _ := Refusal(context.DeadlineExceeded); status != 0 {
		t.Error(status)
	}
}
