package gateway

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"encoding/pem"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

const ticketKey = "a2tra2tra2tra2tra2tra2tra2tra2tra2tra2tra2s=" // 32 times "k"

func goodEnv(t *testing.T) map[string]string {
	k, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	der, _ := x509.MarshalPKCS8PrivateKey(k)
	return map[string]string{
		"GATEWAY_HOST": "push.example.com", "GATEWAY_APNS_KEY_ID": "ABCDEFGHIJ", "GATEWAY_APNS_TEAM_ID": "0123456789",
		"GATEWAY_APNS_TOPIC":  "com.example.agentsign",
		"GATEWAY_APNS_KEY":    string(pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der})),
		"GATEWAY_TICKET_KEYS": "# old\n1 " + ticketKey + "\n\n2 " + ticketKey,
	}
}

func load(m map[string]string) (*Config, error) { return Load(func(k string) string { return m[k] }) }

func TestLoad(t *testing.T) {
	m := goodEnv(t)
	c, err := load(m)
	if err != nil {
		t.Fatal(err)
	}
	if c.DailyCap != defaultCap || c.Listen.String() != "127.0.0.1:8080" || c.ClientHeader != "" || c.Off || len(c.TicketKeys) != 2 {
		t.Errorf("%+v", c)
	}
	// The secrets can also be files.
	file := filepath.Join(t.TempDir(), "keys")
	if err := os.WriteFile(file, []byte("9 "+ticketKey+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	delete(m, "GATEWAY_TICKET_KEYS")
	m["GATEWAY_TICKET_KEYS_FILE"], m["GATEWAY_CLIENT_HEADER"], m["GATEWAY_OFF"] = file, "Fly-Client-IP", "1"
	if c, err = load(m); err != nil || c.TicketKeys[9] == nil || c.ClientHeader != "Fly-Client-Ip" || !c.Off {
		t.Errorf("%+v %v", c, err)
	}
}

func TestLoadRefuses(t *testing.T) {
	for _, c := range []struct{ name, value string }{
		{"GATEWAY_HOST", ""}, {"GATEWAY_HOST", "Push.example.com"}, {"GATEWAY_HOST", "push.example.com:443"},
		{"GATEWAY_HOST", "https://push.example.com"}, {"GATEWAY_HOST", "push.example.com\n"},
		{"GATEWAY_HOST", strings.Repeat("a", 64) + ".example.com"}, {"GATEWAY_HOST", strings.Repeat("a.", 126) + "ab"},
		{"GATEWAY_APNS_KEY_ID", "short"}, {"GATEWAY_APNS_TEAM_ID", ""}, {"GATEWAY_APNS_TOPIC", "a b"},
		{"GATEWAY_LISTEN", "localhost:1"}, {"GATEWAY_CLIENT_HEADER", "X-Forwarded-For"}, {"GATEWAY_CLIENT_HEADER", "a b"},
		{"GATEWAY_DAILY_CAP", "0"}, {"GATEWAY_DAILY_CAP", "100001"}, {"GATEWAY_DAILY_CAP", "x"}, {"GATEWAY_OFF", "yes"},
		{"GATEWAY_APNS_KEY", ""}, {"GATEWAY_APNS_KEY", "MARKED"}, {"GATEWAY_APNS_KEY_FILE", "/both"},
		{"GATEWAY_TICKET_KEYS", "# none"}, {"GATEWAY_TICKET_KEYS", "256 " + ticketKey}, {"GATEWAY_TICKET_KEYS", "1 MARKED"},
		{"GATEWAY_TICKET_KEYS", "MARKED"}, {"GATEWAY_TICKET_KEYS", "1 " + ticketKey + "\n1 " + ticketKey},
		{"GATEWAY_TICKET_KEYS", "1 " + ticketKey + " MARKED"}, {"GATEWAY_TICKET_KEYS", strings.Repeat("MARKED", 20000)},
	} {
		m := goodEnv(t)
		m[c.name] = c.value
		_, err := load(m)
		if err == nil || !strings.Contains(err.Error(), strings.TrimSuffix(c.name, "_FILE")) {
			t.Errorf("%s=%.40q: %v", c.name, c.value, err)
		} else if strings.Contains(err.Error(), "MARKED") || strings.Contains(err.Error(), ticketKey) {
			t.Errorf("the error holds a secret: %.200s", err)
		}
	}
}

// A secret in the variable for its file must not get into the log.
func TestLoadHidesASecretInTheWrongVariable(t *testing.T) {
	for _, name := range []string{"GATEWAY_APNS_KEY", "GATEWAY_TICKET_KEYS"} {
		m := goodEnv(t)
		delete(m, name)
		m[name+"_FILE"] = "1 MARKED"
		if _, err := load(m); err == nil || !strings.Contains(err.Error(), name+"_FILE") || strings.Contains(err.Error(), "MARKED") {
			t.Errorf("%s: %v", name, err)
		}
	}
}

// 0.0.0.0 takes no IPv6, so a private IPv6 network does not go around the proxy.
func TestOpenTakesOnlyIPv4(t *testing.T) {
	m := goodEnv(t)
	m["GATEWAY_LISTEN"] = "0.0.0.0:0"
	c, err := load(m)
	if err != nil {
		t.Fatal(err)
	}
	l, err := c.Open()
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	_, port, _ := net.SplitHostPort(l.Addr().String())
	if conn, err := net.Dial("tcp4", "127.0.0.1:"+port); err != nil {
		t.Error(err)
	} else {
		conn.Close()
	}
	if conn, err := net.Dial("tcp6", "[::1]:"+port); err == nil {
		conn.Close()
		t.Error("it takes IPv6")
	}
}
