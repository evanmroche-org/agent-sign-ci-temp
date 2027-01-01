package setup

import (
	"context"
	"crypto/tls"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"strconv"
	"strings"
	"syscall"
	"time"
)

// tailscale is what setup needs of `tailscale status --json`.
type tailscale struct {
	BackendState string
	Self         struct {
		DNSName      string
		TailscaleIPs []string
	}
}

func (t *tailscale) host() string { return strings.TrimSuffix(t.Self.DNSName, ".") }

func (t *tailscale) ip() string {
	if len(t.Self.TailscaleIPs) == 0 {
		return ""
	}
	return t.Self.TailscaleIPs[0]
}

// serveConfig is what setup needs of `tailscale serve status --json`.
type serveConfig struct {
	TCP map[int]struct{ HTTPS bool }
	Web map[string]struct {
		Handlers map[string]struct{ Proxy string }
	}
	AllowFunnel map[string]bool
	Foreground  map[string]serveConfig
}

type portUse int

const (
	free portUse = iota
	ours
	taken
)

// at says who has a port. A port with Funnel is open to the internet, so it is never ours.
func (c serveConfig) at(host string, port int, target string) portUse {
	at := net.JoinHostPort(host, strconv.Itoa(port))
	for _, f := range c.Foreground {
		// It ends with the command that made it.
		if _, ok := f.TCP[port]; ok {
			return taken
		}
	}
	h, used := c.TCP[port]
	switch {
	case !used && !c.AllowFunnel[at]:
		return free
	case h.HTTPS && !c.AllowFunnel[at] && sameTarget(c.Web[at].Handlers["/"].Proxy, target):
		return ours
	}
	return taken
}

func sameTarget(proxy, target string) bool {
	proxy = strings.TrimSuffix(proxy, "/")
	return strings.Replace(proxy, "://localhost:", "://127.0.0.1:", 1) == target
}

func (s *setup) serveStatus(ctx context.Context) (serveConfig, error) {
	var c serveConfig
	out, err := s.Output(ctx, "tailscale", "serve", "status", "--json")
	if err == nil {
		err = json.Unmarshal(out, &c)
	}
	if err != nil {
		return c, say("Cannot read the settings of tailscale serve: %v", err)
	}
	return c, nil
}

// use says who has a port of Tailscale. Another program on that port, such as Caddy, counts too.
func (s *setup) use(c serveConfig, port int) portUse {
	u := c.at(s.tail.host(), port, s.target())
	if u != free {
		return u
	}
	for _, ip := range s.tail.Self.TailscaleIPs {
		if s.Busy(net.JoinHostPort(ip, strconv.Itoa(port))) {
			return taken
		}
	}
	return free
}

// findTailscale returns the state of Tailscale, or an error that says what to do.
func (s *setup) findTailscale(ctx context.Context) (*tailscale, error) {
	if !s.Has("tailscale") {
		return nil, say("Tailscale is not installed.")
	}
	out, err := s.Output(ctx, "tailscale", "status", "--json", "--peers=false")
	var t tailscale
	if err != nil || json.Unmarshal(out, &t) != nil {
		return nil, say("Tailscale does not answer. Start it: sudo systemctl start tailscaled")
	}
	switch {
	case t.BackendState != "Running":
		return nil, say("Tailscale is not connected (%s). Connect it: sudo tailscale up", t.BackendState)
	case t.host() == "":
		return nil, say("Tailscale has no name for this server. Turn on MagicDNS: https://login.tailscale.com/admin/dns")
	}
	return &t, nil
}

// findAddress sets the address, and the port of Tailscale that serves it, if one does.
func (s *setup) findAddress(ctx context.Context) error {
	t, err := s.findTailscale(ctx)
	if s.url != "" {
		// An address of the person or of the config. When it is the name of this server in Tailscale, and
		// that port is free, then setup opens it. Else the check of the address decides.
		host, port := hostOf(s.url)
		if err != nil || !strings.EqualFold(host, t.host()) {
			return nil
		}
		s.tail, s.tailPort = t, port
		c, err := s.serveStatus(ctx)
		if err != nil {
			return err
		}
		// Another program on the port can be the proxy of the person. A relay that is there can have a chain of proxies.
		if !s.installed && c.at(t.host(), port, s.target()) == taken {
			return say("Port %d of Tailscale has another use here. Nothing changed.\nTo see it: tailscale serve status\nTo take a free port, leave out --url: %s", port, s.again(flagValue{"url", ""}))
		}
		s.serve = s.use(c, port) == free
		return nil
	}
	if err != nil {
		return say(`Your phone needs an https address for this server. %v
Nothing changed. There are two ways:
1. Tailscale: put it on this server and on your iPhone, and sign in on both. https://tailscale.com/download
   Then: %s
2. Your own address: let your proxy send it to http://127.0.0.1:%s.
   Then: %s`, err, s.again(flagValue{"proxy-ip", ""}), s.port, s.again(flagValue{"url", "https://signer.example.com"}))
	}
	if ip := net.ParseIP(s.proxyIP); ip.String() != "127.0.0.1" {
		return say("--proxy-ip is for your own proxy. Add its address with --url, or leave out --proxy-ip. Nothing changed.")
	}
	s.tail = t
	c, err := s.serveStatus(ctx)
	if err != nil {
		return err
	}
	ports := []int{443, 8443, 10000}
	// A port that we have already can be another one, from a command of the person.
	for p := range c.TCP {
		if s.use(c, p) == ours && (s.tailPort == 0 || p < s.tailPort) {
			s.tailPort = p
		}
	}
	for _, p := range ports {
		if s.tailPort == 0 && s.use(c, p) == free {
			s.tailPort, s.serve = p, true
		}
	}
	if s.tailPort == 0 {
		return say("The ports 443, 8443, and 10000 of Tailscale have other uses here. Nothing changed.\nTo see them: tailscale serve status\nMake one of them free, or give your own address with --url.")
	}
	s.url = "https://" + t.host()
	if s.tailPort != 443 {
		s.url += ":" + strconv.Itoa(s.tailPort)
	}
	if !urlRE.MatchString(s.url) {
		return say("Tailscale gives this server a name that no address can have: %q. Nothing changed.\nGive an address with --url.", s.url)
	}
	return nil
}

// serveAddress opens the port in Tailscale.
func (s *setup) serveAddress(ctx context.Context) error {
	if !s.serve {
		return nil
	}
	// tailscale serve replaces a handler with no warning, and the question can stand for a long time.
	c, err := s.serveStatus(ctx)
	if err != nil {
		return err
	}
	switch s.use(c, s.tailPort) {
	case ours:
		return nil
	case taken:
		return say("Another program took port %d of Tailscale in the meantime. Nothing changed. Run this again: %s", s.tailPort, s.again())
	}
	// The command can print a link and wait until the person allows HTTPS there.
	tctx, cancel := context.WithTimeout(ctx, 10*time.Minute)
	defer cancel()
	out := &lateWriter{to: s.Out}
	out.after(s.ServeQuiet)
	runErr := s.Live(tctx, out, "tailscale", "serve", "--bg", "--https="+strconv.Itoa(s.tailPort), s.target())
	out.stop()
	// Its exit code proves nothing.
	c, err = s.serveStatus(context.WithoutCancel(ctx))
	if err == nil && c.at(s.tail.host(), s.tailPort, s.target()) == ours {
		s.served = true
		return nil
	}
	if ctx.Err() != nil {
		return errStopped
	}
	out.show()
	relay := "The relay is not installed yet."
	if s.installed {
		relay = "The relay did not change."
	}
	text := "Tailscale did not open the address. " + relay + "\nTurn on HTTPS certificates for your tailnet: https://login.tailscale.com/admin/dns\nThen run this again: " + s.again()
	if runErr != nil {
		text += "\nThe command tailscale serve said: " + runErr.Error()
	}
	return say("%s", text)
}

// checkAddress calls the relay through the address of the phone. The health of the relay does not cover the address.
func (s *setup) checkAddress(ctx context.Context) error {
	ip := ""
	if s.tail != nil {
		// A server can have the names of Tailscale off. The phone has them on.
		ip = s.tail.ip()
	}
	if s.served {
		fmt.Fprintln(s.Out, "  Checking the address. A new certificate can take a minute.")
	}
	start := s.Now()
	for {
		status, body, err := s.Get(ctx, s.url+"/v1/requests", ip)
		if ctx.Err() != nil {
			return errStopped
		}
		why, patience := s.judge(status, body, err)
		if why == "" {
			s.ok("Address works")
			return nil
		}
		if s.Now().Sub(start) >= patience {
			text := "The address does not work yet: " + s.url + "\n" + why + "\nThe relay runs. After the repair: " + s.later()
			if err != nil {
				text += "\nWhen the address opens on your phone, but not on this server: " + s.command("pair")
			}
			return say("%s", text)
		}
		if s.Sleep(ctx, 2*time.Second) != nil {
			return errStopped
		}
	}
}

// judge returns "" for the right answer. Else it says what is wrong, and how long to try again.
func (s *setup) judge(status int, body []byte, err error) (string, time.Duration) {
	const short, long = 10 * time.Second, 90 * time.Second
	var dns *net.DNSError
	var cert *tls.CertificateVerificationError
	switch {
	case err != nil && s.tailPort != 0:
		return "Tailscale has no certificate for it, or does not answer. Turn on HTTPS certificates: https://login.tailscale.com/admin/dns\nThe error: " + err.Error(), long
	case errors.As(err, &dns):
		return "This server cannot find the name " + dns.Name + ".", short
	case errors.Is(err, syscall.ECONNREFUSED):
		return "Nothing answers there. Is your proxy on?", short
	case errors.As(err, &cert):
		return "Its certificate is not valid: " + cert.Err.Error(), long
	case err != nil:
		return "The error: " + err.Error(), long
	}
	var r struct{ Error string }
	json.Unmarshal(body, &r)
	switch {
	case status == http.StatusUnauthorized && r.Error == "unauthorized":
		return "", 0
	case status == http.StatusForbidden && r.Error == "source address not allowed":
		return "The relay refuses the calls of your proxy. Its log shows the address: journalctl -u agent-sign\nAdd that address to \"allow_from\" in " + s.Config + ". Then: sudo systemctl restart agent-sign", 0
	case status >= 502 && status <= 504:
		return "The proxy answers, but it does not reach the relay. It must send the calls to port " + s.port + " of this server.", short
	case status >= 300 && status < 400:
		return "The address sends the phone to another one. The proxy must pass each call to the relay.", 0
	}
	return fmt.Sprintf("Another program answers there, with HTTP status %d. The proxy must pass each call to port %s of this server.", status, s.port), short
}
