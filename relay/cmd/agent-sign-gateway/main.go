// Command agent-sign-gateway is the push service of the publisher of the app (design: "The push
// service"). relay/deploy/gateway/README.md says how to run it.
package main

import (
	"context"
	"crypto/ecdh"
	"crypto/rand"
	"encoding/base64"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"log"
	"maps"
	"net/http"
	"os"
	"os/signal"
	"slices"
	"syscall"
	"time"

	"github.com/evanmroche/agent-sign/relay/internal/apns"
	"github.com/evanmroche/agent-sign/relay/internal/gateway"
)

const usage = `usage:
  agent-sign-gateway serve          answer the relays
  agent-sign-gateway check          read the config, and send nothing
  agent-sign-gateway keygen <file>  add a new ticket key to the file
the config comes from GATEWAY_ variables: see relay/deploy/gateway/README.md`

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	if err := run(ctx, os.Args[1:], os.Getenv, os.Stdout, os.Stderr); err != nil {
		fmt.Fprintln(os.Stderr, "agent-sign-gateway:", err)
		os.Exit(1)
	}
}

func run(ctx context.Context, args []string, getenv func(string) string, out, logs io.Writer) error {
	switch {
	case len(args) == 1 && args[0] == "serve":
		return serve(ctx, getenv, log.New(logs, "", log.LstdFlags|log.LUTC))
	case len(args) == 1 && args[0] == "check":
		return check(getenv, out)
	case len(args) == 2 && args[0] == "keygen":
		return keygen(args[1], out)
	}
	return errors.New(usage)
}

func serve(ctx context.Context, getenv func(string) string, logger *log.Logger) error {
	cfg, err := gateway.Load(getenv)
	if err != nil {
		return err
	}
	l, err := cfg.Open()
	if err != nil {
		return err
	}
	s := gateway.New(cfg, apns.New(cfg.APNsKey, cfg.KeyID, cfg.TeamID, cfg.Topic), time.Now, logger)
	go s.Run(ctx)
	srv := s.HTTP()
	failed := make(chan error, 1)
	go func() { failed <- srv.Serve(l) }()
	logger.Printf("start: host %s, %d ticket keys, daily cap %d, off %v", cfg.Host, len(cfg.TicketKeys), cfg.DailyCap, cfg.Off)
	select {
	case err := <-failed:
		return err
	case <-ctx.Done():
	}
	// The pushes on their way get time to end.
	end, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	err = srv.Shutdown(end)
	s.LogTotals()
	logger.Print("stop")
	if errors.Is(err, http.ErrServerClosed) {
		return nil
	}
	return err
}

func check(getenv func(string) string, out io.Writer) error {
	cfg, err := gateway.Load(getenv)
	if err != nil {
		return err
	}
	from := "the socket"
	if cfg.ClientHeader != "" {
		from = "the header " + cfg.ClientHeader
	}
	fmt.Fprintf(out, "host: %s\nlisten: %s\nclient address: from %s\ndaily cap: %d\noff: %v\ntopic: %s\n",
		cfg.Host, cfg.Listen, from, cfg.DailyCap, cfg.Off, cfg.Topic)
	for _, id := range slices.Sorted(maps.Keys(cfg.TicketKeys)) {
		printKey(out, id, cfg.TicketKeys[id])
	}
	fmt.Fprintln(out, "The config is good. This cannot see if the APNs key works, or if it is limited to the topic.")
	return nil
}

func printKey(out io.Writer, id byte, k *ecdh.PrivateKey) {
	fmt.Fprintf(out, "ticket key %d: public key %s\n", id, base64.StdEncoding.EncodeToString(k.PublicKey().Bytes()))
}

// keygen adds a key with the next free ID. The old keys stay, because their tickets still count. It adds
// nothing to a file that other users can open.
func keygen(file string, out io.Writer) error {
	old, err := os.ReadFile(file)
	if err != nil && !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	if info, err := os.Stat(file); err == nil && info.Mode().Perm()&0o077 != 0 {
		return fmt.Errorf("%s: other users can open this file. Run chmod 600 on it first", file)
	}
	keys, err := gateway.ParseTicketKeys(old)
	if err != nil {
		return fmt.Errorf("%s: %w", file, err)
	}
	id := 1
	for used := range keys {
		id = max(id, int(used)+1)
	}
	if id > 255 {
		return errors.New("there is no key ID left")
	}
	k, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		return err
	}
	line := fmt.Sprintf("%d %s\n", id, base64.StdEncoding.EncodeToString(k.Bytes()))
	if len(old) > 0 && old[len(old)-1] != '\n' {
		line = "\n" + line
	}
	f, err := os.OpenFile(file, os.O_WRONLY|os.O_APPEND|os.O_CREATE, 0o600)
	if err != nil {
		return err
	}
	_, err = f.WriteString(line)
	if err = errors.Join(err, f.Close()); err != nil {
		return err
	}
	printKey(out, byte(id), k)
	return nil
}
