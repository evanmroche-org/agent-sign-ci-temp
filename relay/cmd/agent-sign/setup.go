package main

import (
	"context"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"

	"github.com/evanmroche/agent-sign/relay/internal/server"
	"github.com/evanmroche/agent-sign/relay/internal/setup"
)

// world is the real world for setup and pair, with the control socket in this runtime directory.
func world(runDir string) *setup.World {
	cfg, _, _ := defaultPaths()
	return setup.System(version, cfg, func(line string) (server.ControlReply, error) {
		return ask(filepath.Join(runDir, "control.sock"), line)
	})
}

// interruptible ends at Ctrl-C, and also when the terminal goes away, so that an install can come to its end.
func interruptible() (context.Context, context.CancelFunc) {
	return signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM, syscall.SIGHUP)
}

func runSetup(args []string) int {
	_, _, run := defaultPaths()
	w := world(run) // it keeps the PATH from before the next line
	// The root shell of "su" can lack these folders, and usermod and runuser are there.
	os.Setenv("PATH", os.Getenv("PATH")+":/usr/local/sbin:/usr/sbin:/sbin")
	ctx, stop := interruptible()
	defer stop()
	return setup.Run(ctx, w, args)
}

func runPair(runDir string) int {
	ctx, stop := interruptible()
	defer stop()
	return setup.Pair(ctx, world(runDir))
}
