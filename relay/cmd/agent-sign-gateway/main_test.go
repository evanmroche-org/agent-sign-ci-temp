package main

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"encoding/pem"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// The gateway holds the push key, so it has only the standard library and the few packages of this
// module that it needs.
func TestDependencies(t *testing.T) {
	out, err := exec.Command("go", "list", "-deps", "-f", "{{if not .Standard}}{{.ImportPath}}{{end}}", ".").CombinedOutput()
	if err != nil {
		t.Fatalf("%v: %s", err, out)
	}
	const module = "github.com/evanmroche/agent-sign/relay/"
	allowed := map[string]bool{module + "cmd/agent-sign-gateway": true, module + "internal/gateway": true,
		module + "internal/apns": true, module + "internal/pushwire": true}
	found := strings.Fields(string(out))
	for _, p := range found {
		if !allowed[p] {
			t.Errorf("it depends on %s", p)
		}
	}
	if len(found) != len(allowed) {
		t.Errorf("found %v", found)
	}
}

func call(getenv map[string]string, args ...string) (string, error) {
	var out bytes.Buffer
	ctx, cancel := context.WithCancel(context.Background())
	cancel() // serve stops at once
	err := run(ctx, args, func(k string) string { return getenv[k] }, &out, &out)
	return out.String(), err
}

func TestCommands(t *testing.T) {
	dir := t.TempDir()
	keys, p8 := filepath.Join(dir, "ticket-keys"), filepath.Join(dir, "key.p8")
	first, err := call(nil, "keygen", keys)
	if err != nil {
		t.Fatal(err)
	}
	second, err := call(nil, "keygen", keys)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.HasPrefix(first, "ticket key 1: ") || !strings.HasPrefix(second, "ticket key 2: ") {
		t.Errorf("%q %q", first, second)
	}
	if info, err := os.Stat(keys); err != nil || info.Mode().Perm() != 0o600 {
		t.Errorf("%v %v", info, err)
	}

	// It adds no secret to a file that others can read.
	open := filepath.Join(dir, "open")
	if err := os.WriteFile(open, []byte("# keys\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(open, 0o640); err != nil {
		t.Fatal(err)
	}
	if out, err := call(nil, "keygen", open); err == nil || !strings.Contains(err.Error(), "chmod 600") {
		t.Errorf("%v %s", err, out)
	}
	if b, err := os.ReadFile(open); err != nil || string(b) != "# keys\n" {
		t.Errorf("%v %q", err, b)
	}

	k, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	der, _ := x509.MarshalPKCS8PrivateKey(k)
	if err := os.WriteFile(p8, pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der}), 0o600); err != nil {
		t.Fatal(err)
	}
	env := map[string]string{"GATEWAY_HOST": "push.example.com", "GATEWAY_LISTEN": "127.0.0.1:0", "GATEWAY_APNS_KEY_ID": "ABCDEFGHIJ",
		"GATEWAY_APNS_TEAM_ID": "0123456789", "GATEWAY_APNS_TOPIC": "com.example.agentsign",
		"GATEWAY_APNS_KEY_FILE": p8, "GATEWAY_TICKET_KEYS_FILE": keys}
	checked, err := call(env, "check")
	if err != nil || !strings.Contains(checked, first+second) || !strings.Contains(checked, "from the socket") {
		t.Errorf("%v\n%s", err, checked)
	}
	served, err := call(env, "serve")
	if err != nil || !strings.Contains(served, "start: host push.example.com, 2 ticket keys") || !strings.HasSuffix(served, "stop\n") {
		t.Errorf("%v\n%s", err, served)
	}
	private, _ := os.ReadFile(keys)
	for _, secret := range strings.Fields(string(private)) {
		if len(secret) > 3 && strings.Contains(first+second+checked+served, secret) {
			t.Error("the output holds a private key")
		}
	}

	if err := os.WriteFile(keys, []byte("1 x\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	for _, args := range [][]string{{}, {"serve", "x"}, {"keygen"}, {"keygen", keys}, {"keygen", dir}, {"check"}, {"serve"}} {
		if out, err := call(env, args...); err == nil {
			t.Errorf("%v: %s", args, out)
		}
	}
}
