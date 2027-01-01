package setup

import (
	"os/exec"
	"testing"
	"time"
)

// A program that stops itself must not hold setup.
func TestAStoppedProgramEnds(t *testing.T) {
	start := time.Now()
	if err := runFor(exec.Command("sh", "-c", "kill -STOP $$"), 200*time.Millisecond); err == nil {
		t.Error("no error")
	}
	if d := time.Since(start); d > 10*time.Second {
		t.Errorf("it took %s", d)
	}
}
