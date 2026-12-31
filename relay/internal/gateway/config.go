// Package gateway is the push service (design: "The push service"). It passes on the banners of
// relays that have no APNs key. It keeps no file, and all its limits live in memory.
package gateway

import (
	"bufio"
	"bytes"
	"crypto/ecdh"
	"crypto/ecdsa"
	"encoding/base64"
	"errors"
	"fmt"
	"io/fs"
	"net"
	"net/http"
	"net/netip"
	"os"
	"regexp"
	"strconv"
	"strings"

	"github.com/evanmroche/agent-sign/relay/internal/apns"
	"github.com/evanmroche/agent-sign/relay/internal/pushwire"
)

// Config is the whole setup. It comes from the environment.
type Config struct {
	Host         string // the name in each ticket and each signature
	Listen       netip.AddrPort
	ClientHeader string // the header with the address of the client, or "": the socket address
	DailyCap     int
	Off          bool // answer every push with "off"

	KeyID, TeamID, Topic string
	APNsKey              *ecdsa.PrivateKey
	TicketKeys           map[byte]*ecdh.PrivateKey
}

const (
	defaultCap = 20000
	// maxCap also bounds the memory: each push that passes the limits adds a few entries.
	maxCap = 100000
)

var (
	headerRE = regexp.MustCompile(`^[A-Za-z0-9-]+$`)
	appleRE  = regexp.MustCompile(`^[A-Z0-9]{10}$`)
	topicRE  = regexp.MustCompile(`^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$`)
)

// Load reads the config with getenv. No error holds a secret value.
func Load(getenv func(string) string) (*Config, error) {
	c := &Config{Host: getenv("GATEWAY_HOST"), DailyCap: defaultCap, KeyID: getenv("GATEWAY_APNS_KEY_ID"),
		TeamID: getenv("GATEWAY_APNS_TEAM_ID"), Topic: getenv("GATEWAY_APNS_TOPIC")}
	var errs []error
	bad := func(name, want string) { errs = append(errs, fmt.Errorf("%s must be %s", name, want)) }

	for _, f := range []struct {
		name, value string
		re          *regexp.Regexp
		want        string
	}{
		{"GATEWAY_APNS_KEY_ID", c.KeyID, appleRE, "the 10 characters of the key ID"},
		{"GATEWAY_APNS_TEAM_ID", c.TeamID, appleRE, "the 10 characters of the team ID"},
		{"GATEWAY_APNS_TOPIC", c.Topic, topicRE, "the bundle ID of the app"},
	} {
		if len(f.value) > 200 || !f.re.MatchString(f.value) {
			bad(f.name, f.want)
		}
	}
	if !pushwire.IsHost(c.Host) {
		bad("GATEWAY_HOST", "a host name in lower case, with no port")
	}
	listen := getenv("GATEWAY_LISTEN")
	if listen == "" {
		listen = "127.0.0.1:8080"
	}
	var err error
	if c.Listen, err = netip.ParseAddrPort(listen); err != nil {
		bad("GATEWAY_LISTEN", "an IP address and a port")
	}
	if h := getenv("GATEWAY_CLIENT_HEADER"); h != "" {
		c.ClientHeader = http.CanonicalHeaderKey(h)
		if !headerRE.MatchString(h) || c.ClientHeader == "X-Forwarded-For" || c.ClientHeader == "Forwarded" {
			bad("GATEWAY_CLIENT_HEADER", "a header with one address that the proxy always sets, never X-Forwarded-For")
		}
	}
	if v := getenv("GATEWAY_DAILY_CAP"); v != "" {
		if c.DailyCap, err = strconv.Atoi(v); err != nil || c.DailyCap < 1 || c.DailyCap > maxCap {
			bad("GATEWAY_DAILY_CAP", fmt.Sprintf("a number from 1 to %d", maxCap))
		}
	}
	switch v := getenv("GATEWAY_OFF"); v {
	case "", "0", "1":
		c.Off = v == "1"
	default:
		bad("GATEWAY_OFF", "0 or 1")
	}
	if b, err := secret(getenv, "GATEWAY_APNS_KEY"); err != nil {
		errs = append(errs, err)
	} else if c.APNsKey, err = apns.ParseKey(b); err != nil {
		bad("GATEWAY_APNS_KEY", "the text of a .p8 file with a P-256 key")
	}
	if b, err := secret(getenv, "GATEWAY_TICKET_KEYS"); err != nil {
		errs = append(errs, err)
	} else if c.TicketKeys, err = ParseTicketKeys(b); err != nil {
		errs = append(errs, fmt.Errorf("GATEWAY_TICKET_KEYS: %w", err))
	} else if len(c.TicketKeys) == 0 {
		bad("GATEWAY_TICKET_KEYS", "at least one key from keygen")
	}
	return c, errors.Join(errs...)
}

// secret returns the value of name, or the content of the file that name_FILE names.
func secret(getenv func(string) string, name string) ([]byte, error) {
	value, file := getenv(name), getenv(name+"_FILE")
	if (value == "") == (file == "") {
		return nil, fmt.Errorf("set %s or %s_FILE, and only one of them", name, name)
	}
	if file != "" {
		b, err := os.ReadFile(file)
		var pe *fs.PathError
		if errors.As(err, &pe) {
			err = pe.Err // the path can be the secret itself, in the wrong variable
		}
		if err != nil {
			return nil, fmt.Errorf("cannot read the file that %s_FILE names: %w", name, err)
		}
		return b, nil
	}
	return []byte(value), nil
}

// ParseTicketKeys reads lines of `<key ID> <b64 of the 32 bytes>`. No error holds a part of a line.
func ParseTicketKeys(b []byte) (map[byte]*ecdh.PrivateKey, error) {
	keys := map[byte]*ecdh.PrivateKey{}
	sc := bufio.NewScanner(bytes.NewReader(b))
	for n := 1; sc.Scan(); n++ {
		f := strings.Fields(sc.Text())
		if len(f) == 0 || strings.HasPrefix(f[0], "#") {
			continue
		}
		var k *ecdh.PrivateKey
		id, err := strconv.ParseUint(f[0], 10, 8)
		if err == nil && len(f) == 2 {
			raw, _ := base64.StdEncoding.Strict().DecodeString(f[1])
			k, _ = ecdh.X25519().NewPrivateKey(raw)
		}
		if k == nil {
			return nil, fmt.Errorf("line %d is not a key ID from 0 to 255 and a key of 32 bytes", n)
		}
		if keys[byte(id)] != nil {
			return nil, fmt.Errorf("line %d: key ID %d is there twice", n, id)
		}
		keys[byte(id)] = k
	}
	if sc.Err() != nil {
		return nil, errors.New("a line is too long")
	}
	return keys, nil
}

// Open listens on c.Listen. For an IPv4 address it takes only IPv4: with "tcp", 0.0.0.0 also takes
// IPv6, and other apps on a private IPv6 network could then go around the proxy.
func (c *Config) Open() (net.Listener, error) {
	network := "tcp6"
	if c.Listen.Addr().Is4() {
		network = "tcp4"
	}
	return net.Listen(network, c.Listen.String())
}
