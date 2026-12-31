package setup

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/evanmroche/agent-sign/relay/internal/server"
)

const (
	host      = "build-vm.example.ts.net"
	link      = "agentsign://pair?v=1&name=build-vm&url=https%3A%2F%2Fbuild-vm.example.ts.net&key=KEY&code=SECRET"
	oursJSON  = `{"TCP":{"443":{"HTTPS":true}},"Web":{"build-vm.example.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:7443"}}}}}`
	otherJSON = `{"TCP":{"443":{"HTTPS":true}},"Web":{"build-vm.example.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:3000"}}}}}`
	passwd    = "agent:x:1001:1002::/home/agent:/bin/bash\n"
)

// screen is safe for the writes of more than one goroutine.
type screen struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (s *screen) Write(p []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.Write(p)
}

func (s *screen) String() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.String()
}

// fake is a server with Tailscale, a bundle, and no relay. Its fields change that.
type fake struct {
	*World
	t        *testing.T
	screen   screen
	cancel   context.CancelFunc
	ctx      context.Context
	now      time.Time
	state    string // of Tailscale
	noTail   bool
	lacks    string // a program that is not there
	dnsName  string // of this server in Tailscale
	getIPs   []string
	serve    string // the serve status
	serveRun func(w io.Writer) error
	groups   string
	busy     map[string]bool
	relay    bool // it answers
	devices  []server.DeviceInfo
	codes    int
	onSleep  func(n int)
	sleeps   int
	install  func(w io.Writer) error
	get      func(n int) (int, string, error)
	gets     int
	connect  error
	ran      []string // every command that changes something
	env      []string
}

func newFake(t *testing.T) *fake {
	dir := t.TempDir()
	f := &fake{t: t, state: "Running", dnsName: host + ".", serve: "{}", groups: "agent", busy: map[string]bool{}, now: time.Unix(1_800_000_000, 0)}
	f.ctx, f.cancel = context.WithCancel(context.Background())
	t.Cleanup(f.cancel)
	for _, n := range []string{"install.sh", "SHA256SUMS"} {
		if err := os.WriteFile(filepath.Join(dir, n), nil, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	f.serveRun = func(io.Writer) error { f.serve = oursJSON; return nil }
	f.install = func(io.Writer) error { return nil }
	f.get = func(int) (int, string, error) { return 401, `{"error":"unauthorized","protocol":1}`, nil }
	f.onSleep = func(int) {
		f.devices = append(f.devices, server.DeviceInfo{Device: "iPhone", TransportFP: "new", Paired: 9})
	}
	env := map[string]string{"SUDO_USER": "agent", "SUDO_COMMAND": "x", "TERM": "xterm", "NO_COLOR": "1"}
	f.World = &World{
		Version: "1.2.0", Config: filepath.Join(dir, "config.json"), Program: "/usr/local/bin/agent-sign", Bundle: dir, Path: "/usr/local/bin:/usr/bin",
		In: strings.NewReader("\n"), Out: &f.screen, Err: &f.screen, InTerminal: true, OutTerminal: true,
		Size: func() (int, int) { return 100, 50 }, GOOS: "linux", ServeQuiet: time.Hour,
		Getenv:   func(k string) string { return env[k] },
		Hostname: func() (string, error) { return "Build_VM.example.com", nil },
		Has:      func(p string) bool { return p != f.lacks && (p != "tailscale" || !f.noTail) },
		Busy:     func(a string) bool { return f.busy[a] },
		Now:      func() time.Time { return f.now },
		Output:   f.output,
		Live: func(_ context.Context, w io.Writer, name string, args ...string) error {
			f.ran = append(f.ran, name+" "+strings.Join(args, " "))
			return f.serveRun(w)
		},
		Install: func(script string, args []string, w io.Writer) error {
			f.ran = append(f.ran, filepath.Base(script)+" "+strings.Join(args, " "))
			err := f.install(w)
			f.relay = f.relay || err == nil
			return err
		},
		RunAs: func(u account, groups []uint32, env []string, name string, args ...string) error {
			f.ran = append(f.ran, fmt.Sprintf("as %s %d:%d %v: %s %s", u.name, u.uid, u.gid, groups, name, strings.Join(args, " ")))
			f.env = env
			return f.connect
		},
		Get: func(_ context.Context, _, ip string) (int, []byte, error) {
			f.gets++
			f.getIPs = append(f.getIPs, ip)
			status, body, err := f.get(f.gets)
			return status, []byte(body), err
		},
		Sleep: func(ctx context.Context, d time.Duration) error {
			f.now = f.now.Add(d)
			if f.codes > 0 {
				f.sleeps++
				f.onSleep(f.sleeps)
			}
			return ctx.Err()
		},
		Ask: func(line string) (server.ControlReply, error) {
			if !f.relay {
				return server.ControlReply{}, errors.New("cannot reach the daemon")
			}
			if line == "pair" {
				f.codes++
				return server.ControlReply{OK: true, Link: link, RK: "0123456789abcdef"}, nil
			}
			list := slices.Clone(f.devices)
			return server.ControlReply{OK: true, Devices: &list}, nil
		},
	}
	return f
}

func (f *fake) output(_ context.Context, name string, args ...string) ([]byte, error) {
	switch cmd := name + " " + strings.Join(args, " "); {
	case strings.HasPrefix(cmd, "tailscale status"):
		return []byte(`{"BackendState":"` + f.state + `","Self":{"DNSName":"` + f.dnsName + `","TailscaleIPs":["100.64.0.1"]}}`), nil
	case cmd == "tailscale serve status --json":
		return []byte(f.serve), nil
	case cmd == "getent passwd -- agent":
		return []byte(passwd), nil
	case cmd == "getent passwd -- root":
		return []byte("root:x:0:0:root:/root:/bin/bash\n"), nil
	case strings.HasPrefix(cmd, "getent"):
		return nil, errors.New("exit status 2")
	case strings.HasPrefix(cmd, "id -nG"):
		return []byte(f.groups + "\n"), nil
	case strings.HasPrefix(cmd, "id -G"):
		return []byte("1002 990\n"), nil
	case strings.HasPrefix(cmd, "usermod"):
		f.ran = append(f.ran, cmd)
		return nil, nil
	}
	f.t.Errorf("unexpected command %s %v", name, args)
	return nil, errors.New("unexpected")
}

func (f *fake) config(url string) {
	f.t.Helper()
	b, _ := json.Marshal(map[string]any{"name": "old-name", "url": url, "listen": "0.0.0.0:7443", "allow_from": []string{"127.0.0.1"}})
	if err := os.WriteFile(f.Config, b, 0o600); err != nil {
		f.t.Fatal(err)
	}
}

func (f *fake) noBundle() {
	f.t.Helper()
	if err := os.Remove(filepath.Join(f.Bundle, "install.sh")); err != nil {
		f.t.Fatal(err)
	}
}

// run checks the exit code and the commands that changed something, and returns the screen.
func (f *fake) run(code int, ran []string, args ...string) string {
	f.t.Helper()
	if got := Run(f.ctx, f.World, args); got != code {
		f.t.Errorf("exit code %d, want %d", got, code)
	}
	if !slices.Equal(f.ran, ran) {
		f.t.Errorf("commands:\n%s\nwant:\n%s", strings.Join(f.ran, "\n"), strings.Join(ran, "\n"))
	}
	if f.t.Failed() {
		f.t.Log(f.screen.String())
	}
	return f.screen.String()
}

func (f *fake) has(texts ...string) {
	f.t.Helper()
	for _, x := range texts {
		if !strings.Contains(f.screen.String(), x) {
			f.t.Errorf("no %q in:\n%s", x, f.screen.String())
		}
	}
}

func (f *fake) hasNot(texts ...string) {
	f.t.Helper()
	for _, x := range texts {
		if strings.Contains(f.screen.String(), x) {
			f.t.Errorf("%q in:\n%s", x, f.screen.String())
		}
	}
}

const (
	cmdServe   = "tailscale serve --bg --https=443 http://127.0.0.1:7443"
	cmdInstall = "install.sh build-vm https://build-vm.example.ts.net 127.0.0.1 agent"
	cmdConnect = "as agent 1001:1002 [1002 990]: /usr/local/bin/agent-sign connect"
)

func TestFirstRun(t *testing.T) {
	f := newFake(t)
	f.install = func(w io.Writer) error {
		io.WriteString(w, "agent-sign: OK\nwaiting for 2 pending requests\n")
		return nil
	}
	f.serveRun = func(w io.Writer) error {
		io.WriteString(w, "Available within your tailnet\n")
		f.serve = oursJSON
		return nil
	}
	f.run(0, []string{cmdServe, cmdInstall, cmdConnect})
	f.has("Agent Sign 1.2.0\n  Server   build-vm\n  Address  https://build-vm.example.ts.net  (Tailscale)\n  User     agent\n  Agents   you choose after the pairing\nInstall? [Y/n]",
		"Waiting for 2 pending", "✓ Relay runs\n", "✓ Address works\n", link, "needs Tailscale too", "█", "Waiting for your phone", "✓ Paired with iPhone\n",
		"Next: log in again as agent, start your agent there")
	f.hasNot("agent-sign: OK", "Available within", "\x1b[1m", "\x1b[32m", "Make this window")
	if n := strings.Count(f.screen.String(), "[Y/n]"); n != 1 {
		t.Errorf("%d questions, want 1", n)
	}
	if !slices.Equal(f.getIPs, []string{"100.64.0.1"}) {
		t.Errorf("the check called %q, and not the address of Tailscale", f.getIPs)
	}
	if env := strings.Join(f.env, " "); !strings.Contains(env, "AGENT_SIGN_IN_SETUP=1") || !strings.Contains(env, "HOME=/home/agent USER=agent") || strings.Contains(env, "SUDO") || !strings.Contains(env, "TERM=xterm") {
		t.Errorf("environment: %s", env)
	}
	for _, c := range f.ran {
		if strings.Contains(c, "SECRET") {
			t.Errorf("the link is in the arguments: %s", c)
		}
	}
}

func TestSecondRun(t *testing.T) {
	f := newFake(t)
	f.config("https://" + host)
	f.serve, f.relay, f.groups = oursJSON, true, "agent agent-sign"
	f.devices = []server.DeviceInfo{{Device: "iPh\x1b[2Jone"}}
	f.run(0, []string{"install.sh old-name https://build-vm.example.ts.net 127.0.0.1 agent", cmdConnect + " --yes"}, "--yes")
	f.has("✓ Paired with iPh[2Jone", "sudo agent-sign pair", "Next: log in again as agent")
	f.hasNot("[Y/n]", "\x1b")
	if f.codes != 0 {
		t.Error("it made a code for a relay that has a device")
	}

	// With no bundle and nothing to change, there is no question. connect changes files and does not ask, so it needs one.
	for _, connects := range []bool{false, true} {
		f = newFake(t)
		f.noBundle()
		f.config("https://" + host)
		f.serve, f.relay, f.groups = oursJSON, true, "agent-sign"
		f.devices = []server.DeviceInfo{{Device: "iPhone"}}
		if connects {
			f.run(0, []string{cmdConnect})
			f.has("Agents   you choose after the pairing", "Continue? [Y/n]")
		} else {
			f.run(0, nil, "--no-connect")
			f.hasNot("[Y/n]", "you choose")
		}
	}

	// Another user gets access.
	f = newFake(t)
	f.noBundle()
	f.config("https://" + host)
	f.serve, f.relay = oursJSON, true
	f.run(0, []string{"usermod -aG agent-sign agent", cmdConnect})
	f.has("Continue? [Y/n]")
}

func TestAgentsFlag(t *testing.T) {
	f := newFake(t)
	f.run(0, []string{cmdServe, cmdInstall, cmdConnect + " --agents claude,pi"}, "--agents", "claude,pi")
	f.has("Agents   claude,pi")
	f = newFake(t)
	f.run(2, nil, "--agents", "vim")
	// The person wants no agent connected. That is no problem.
	f = newFake(t)
	f.connect = exec.Command("sh", "-c", "exit 4").Run()
	f.run(0, []string{cmdServe, cmdInstall, cmdConnect})
	f.has("Agents   not connected", "Next: sudo -iu agent agent-sign connect")
}

func TestStopsBeforeAnyChange(t *testing.T) {
	for name, c := range map[string]struct {
		change func(f *fake)
		args   []string
		code   int
		want   []string
	}{
		"not root": {func(f *fake) { f.UID = 1000; f.config("https://" + host); f.noBundle() }, nil, 1, []string{"as root: sudo agent-sign setup\n"}},
		"not root, no relay": {func(f *fake) { f.UID = 1000; f.noBundle() }, []string{"--user", "agent"}, 1,
			[]string{"as root: " + getCommand + " -s -- --user agent\n"}},
		"port 0":     {nil, []string{"--url", "https://a.example:0"}, 1, []string{"1 to 65535, not 0"}},
		"port 65536": {nil, []string{"--url", "https://a.example:65536"}, 1, []string{"1 to 65535, not 65536"}},
		"no ssh-add": {func(f *fake) { f.lacks = "ssh-add" }, nil, 1,
			[]string{"Missing here: ssh-add. Nothing", "apt-get install git openssh-client\n", "dnf install git openssh-clients\n"}},
		"no git":        {func(f *fake) { f.lacks = "git" }, nil, 1, []string{"Missing here: git."}},
		"no ssh-keygen": {func(f *fake) { f.lacks = "ssh-keygen" }, nil, 1, []string{"Missing here: ssh-keygen."}},
		"proxy, no url": {nil, []string{"--proxy-ip", "10.0.0.2"}, 1, []string{"--proxy-ip is for your own proxy", "Nothing changed."}},
		"MagicDNS off":  {func(f *fake) { f.dnsName = "" }, nil, 1, []string{"Turn on MagicDNS", "Nothing changed."}},
		"no SHA256SUMS": {func(f *fake) { os.Remove(filepath.Join(f.Bundle, "SHA256SUMS")) }, nil, 1, []string{"no relay on this server", getCommand}},
		"own name, used port": {func(f *fake) { f.serve = otherJSON }, []string{"--url", "https://" + host, "--name", "x"}, 1,
			[]string{"Port 443 of Tailscale has another use", "leave out --url: " + getCommand + " -s -- --name x\n"}},
		"a Mac":         {func(f *fake) { f.GOOS = "darwin" }, nil, 1, []string{"Linux"}},
		"unknown flag":  {nil, []string{"--nope"}, 2, []string{"nope"}},
		"extra word":    {nil, []string{"x"}, 2, []string{`"x"`}},
		"bad name":      {nil, []string{"--name", "A b"}, 1, []string{"--name"}},
		"url with path": {nil, []string{"--url", "https://a.example/x"}, 1, []string{"--url", "no path"}},
		"http url":      {nil, []string{"--url", "http://a.example"}, 1, []string{"--url"}},
		"bad proxy":     {nil, []string{"--proxy-ip", "x"}, 1, []string{"--proxy-ip"}},
		"no Tailscale": {func(f *fake) { f.noTail = true }, nil, 1,
			[]string{"not installed", "1. Tailscale", "2. Your own", "| sudo sh -s -- --url https://signer.example.com"}},
		"logged out":            {func(f *fake) { f.state = "NeedsLogin" }, nil, 1, []string{"NeedsLogin", "sudo tailscale up", "--url"}},
		"no user":               {nil, []string{"--user", "nobody2"}, 1, []string{`no user "nobody2"`}},
		"no terminal":           {func(f *fake) { f.InTerminal = false }, nil, 1, []string{"--yes", "Address  https://"}},
		"user, no terminal":     {func(f *fake) { f.InTerminal = false; f.Getenv = func(string) string { return "" } }, []string{"--yes"}, 1, []string{"--user agent"}},
		"root, no terminal":     {func(f *fake) { f.InTerminal = false; f.Getenv = func(string) string { return "root" } }, []string{"--yes"}, 1, []string{"--user agent"}},
		"answer no":             {func(f *fake) { f.In = strings.NewReader("what\nn\n") }, nil, 1, []string{"Nothing changed."}},
		"end of input":          {func(f *fake) { f.In = strings.NewReader("") }, nil, 130, []string{"Stopped. Nothing changed."}},
		"port of the relay":     {func(f *fake) { f.busy["0.0.0.0:7443"] = true }, nil, 1, []string{"port 7443", "ss -ltnp"}},
		"every port is taken":   {func(f *fake) { f.serve = otherJSON; f.busy["100.64.0.1:8443"], f.busy["100.64.0.1:10000"] = true, true }, nil, 1, []string{"443, 8443, and 10000"}},
		"no relay, no bundle":   {(*fake).noBundle, nil, 1, []string{"no relay on this server", getCommand}},
		"relay off, no bundle":  {func(f *fake) { f.noBundle(); f.config("https://" + host) }, nil, 1, []string{"systemctl start agent-sign"}},
		"config, other url":     {func(f *fake) { f.config("https://a.example") }, []string{"--url", "https://b.example"}, 1, []string{"https://a.example", `"url" to "https://b.example"`, "config.json"}},
		"config, other name":    {func(f *fake) { f.config("https://a.example") }, []string{"--name", "x"}, 1, []string{`"name" to "x"`}},
		"config, other proxy":   {func(f *fake) { f.config("https://a.example") }, []string{"--proxy-ip", "10.0.0.2"}, 1, []string{"allow_from"}},
		"config does not parse": {func(f *fake) { os.WriteFile(f.Config, []byte("{"), 0o600) }, nil, 1, []string{"config.json", "Correct the file"}},
	} {
		t.Run(name, func(t *testing.T) {
			f := newFake(t)
			if c.change != nil {
				c.change(f)
			}
			f.run(c.code, nil, c.args...)
			f.has(c.want...)
		})
	}
}

func TestAsksForTheUser(t *testing.T) {
	f := newFake(t)
	f.Getenv = func(string) string { return "" }
	f.In = strings.NewReader("agent\ny\n")
	f.run(0, []string{cmdServe, cmdInstall, cmdConnect})
	f.has("Which user runs your coding agents?")

	f = newFake(t)
	f.run(0, []string{cmdServe, strings.Replace(cmdInstall, "agent", "root", 1), strings.Replace(cmdConnect, "agent 1001:1002", "root 0:0", 1)}, "--user", "root")
}

func TestPortOfTailscale(t *testing.T) {
	const web = `"Web":{"` + host + `:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:7443"}}}}`
	for name, c := range map[string]struct {
		serve string
		busy  string
		port  int
		opens bool
	}{
		"empty":                {"{}", "", 443, true},
		"ours":                 {oursJSON, "", 443, false},
		"ours, with localhost": {strings.Replace(oursJSON, "127.0.0.1:7443", "localhost:7443/", 1), "", 443, false},
		"ours on another port": {strings.ReplaceAll(strings.Replace(oursJSON, `"443"`, `"9443"`, 1), "net:443", "net:9443"), "", 9443, false},
		"another handler":      {otherJSON, "", 8443, true},
		"a TCP forward":        {`{"TCP":{"443":{"TCPForward":"127.0.0.1:22"}}}`, "", 8443, true},
		"only a path":          {strings.Replace(oursJSON, `"/"`, `"/x"`, 1), "", 8443, true},
		"Funnel on ours":       {`{"TCP":{"443":{"HTTPS":true}},` + web + `,"AllowFunnel":{"` + host + `:443":true}}`, "", 8443, true},
		"in the foreground":    {`{"Foreground":{"id":` + oursJSON + `}}`, "", 8443, true},
		"Caddy on the address": {"{}", "100.64.0.1:443", 8443, true},
	} {
		t.Run(name, func(t *testing.T) {
			f := newFake(t)
			f.serve = c.serve
			f.busy[c.busy] = true
			s := &setup{World: f.World, url: "", proxyIP: "127.0.0.1", port: "7443"}
			if err := s.findAddress(context.Background()); err != nil {
				t.Fatal(err)
			}
			if s.tailPort != c.port || s.serve != c.opens {
				t.Errorf("port %d, opens it: %v. Want %d, %v", s.tailPort, s.serve, c.port, c.opens)
			}
			want := "https://" + host
			if c.port != 443 {
				want += fmt.Sprintf(":%d", c.port)
			}
			if s.url != want {
				t.Errorf("url %s, want %s", s.url, want)
			}
		})
	}
}

func TestTailscaleServeThatDoesNothing(t *testing.T) {
	// HTTPS is off in the tailnet: the command prints a link and ends with 0.
	f := newFake(t)
	f.serveRun = func(w io.Writer) error { io.WriteString(w, "To enable, visit: https://login.example\n"); return nil }
	f.run(1, []string{cmdServe})
	f.has("https://login.example", "Tailscale did not open the address", "admin/dns")

	// Someone takes the port while the question stands. Setup must not replace that handler.
	f = newFake(t)
	f.In = readerFunc(func(p []byte) (int, error) { f.serve = otherJSON; p[0] = '\n'; return 1, nil })
	f.run(1, nil)
	f.has("in the meantime")

	// The command waits for the person, so its text must come at once.
	f = newFake(t)
	f.ServeQuiet = 0
	f.serveRun = func(w io.Writer) error {
		io.WriteString(w, "visit https://login.example\n")
		for i := 0; !strings.Contains(f.screen.String(), "login.example"); i++ {
			if i == 500 {
				t.Error("the text of tailscale serve did not come while it waits")
				break
			}
			time.Sleep(10 * time.Millisecond)
		}
		f.cancel()
		return errors.New("killed")
	}
	f.run(130, []string{cmdServe})
	f.has("Stopped. Nothing changed.")
}

type readerFunc func([]byte) (int, error)

func (r readerFunc) Read(p []byte) (int, error) { return r(p) }

func TestInstallFails(t *testing.T) {
	f := newFake(t)
	f.install = func(w io.Writer) error {
		io.WriteString(w, "first line\nthe new relay does not answer.\n")
		return errors.New("exit status 1")
	}
	f.run(1, []string{cmdServe, cmdInstall})
	f.has("first line\nthe new relay does not answer.", "tailscale serve --https=443 off")
	f.hasNot("✓")
}

func TestAddressCheck(t *testing.T) {
	refused := fmt.Errorf("dial: %w", syscall.ECONNREFUSED)
	for name, c := range map[string]struct {
		status int
		body   string
		err    error
		tries  int
		want   string
	}{
		"allow_from": {403, `{"error":"source address not allowed"}`, nil, 1, "allow_from"},
		"redirect":   {301, "", nil, 1, "another one"},
		"502":        {502, "", nil, 6, "does not reach the relay"},
		"other":      {200, "<html>", nil, 6, "status 200"},
		"other 401":  {401, "login", nil, 6, "status 401"},
		"no name":    {0, "", fmt.Errorf("get: %w", &net.DNSError{Name: "a.example"}), 6, "cannot find the name a.example"},
		"refused":    {0, "", refused, 6, "proxy on"},
		"timeout":    {0, "", errors.New("timeout"), 46, "timeout"},
	} {
		t.Run(name, func(t *testing.T) {
			f := newFake(t)
			f.get = func(int) (int, string, error) { return c.status, c.body, c.err }
			f.run(1, []string{"install.sh build-vm https://a.example 10.0.0.2 agent"}, "--url", "https://a.example/", "--proxy-ip", "10.0.0.2")
			f.has("does not work yet: https://a.example", c.want, "The relay runs. After the repair: sudo agent-sign setup --proxy-ip 10.0.0.2 --url https://a.example/\n")
			if f.gets != c.tries {
				t.Errorf("%d tries, want %d", f.gets, c.tries)
			}
			if f.codes != 0 {
				t.Error("it showed a code for an address that does not work")
			}
		})
	}
	// A new certificate takes some time.
	f := newFake(t)
	f.get = func(n int) (int, string, error) {
		if n < 10 {
			return 0, "", errors.New("tls: internal error")
		}
		return 401, `{"error":"unauthorized","protocol":1}`, nil
	}
	f.run(0, []string{cmdServe, cmdInstall, cmdConnect})
}

func TestCodeExpires(t *testing.T) {
	f := newFake(t)
	f.In = strings.NewReader("\n\n")
	pairs := f.onSleep
	f.onSleep = func(n int) {
		if f.codes == 2 {
			pairs(n)
		}
	}
	f.run(0, []string{cmdServe, cmdInstall, cmdConnect})
	f.has("The code does not work any more.", "New code? [Y/n]", "✓ Paired with iPhone")
	if f.sleeps < 599 || f.sleeps > 602 {
		t.Errorf("the first code ended after %d seconds", f.sleeps)
	}

	f = newFake(t)
	f.In = strings.NewReader("\nn\n")
	f.onSleep = func(int) {}
	f.run(1, []string{cmdServe, cmdInstall})
	f.has("no phone is paired yet")
}

func TestStopWhileWaiting(t *testing.T) {
	f := newFake(t)
	f.onSleep = func(n int) {
		if n == 3 {
			f.cancel()
		}
	}
	f.run(130, []string{cmdServe, cmdInstall})
	f.has("Stopped. The relay runs. To go on: sudo agent-sign setup")
}

func TestStopInTheInstall(t *testing.T) {
	f := newFake(t)
	f.install = func(io.Writer) error { f.cancel(); return nil }
	f.run(130, []string{cmdServe, cmdInstall})
	f.has("✓ Relay runs", "Stopped. The relay runs.")
}

func TestRelayStartsAgainWhileWaiting(t *testing.T) {
	f := newFake(t)
	pairs := f.onSleep
	f.onSleep = func(n int) {
		f.relay = n != 3
		if n == 6 {
			pairs(n)
		}
	}
	f.run(0, []string{cmdServe, cmdInstall, cmdConnect})
	f.has("here is a new code", "✓ Paired")
	if f.codes != 2 {
		t.Errorf("%d codes, want 2", f.codes)
	}
}

func TestRelayGoesAwayWhileWaiting(t *testing.T) {
	f := newFake(t)
	f.onSleep = func(int) { f.relay = false }
	f.run(1, []string{cmdServe, cmdInstall})
	f.has("the relay does not answer any more", "journalctl -u agent-sign")
	if f.sleeps < 30 || f.sleeps > 33 {
		t.Errorf("it gave up after %d seconds, want about 30", f.sleeps)
	}
}

func TestStopInConnect(t *testing.T) {
	f := newFake(t)
	f.connect = exec.Command("sh", "-c", "exit 130").Run()
	f.run(130, []string{cmdServe, cmdInstall, cmdConnect})
	f.has("Stopped. The relay runs. To go on: sudo agent-sign setup\n")
	f.hasNot("Next:")
}

func TestOwnNameOfTailscale(t *testing.T) {
	url := "https://" + host + ":8443"
	install := "install.sh build-vm " + url + " 127.0.0.1 agent"
	serve := strings.Replace(cmdServe, "443", "8443", 1)
	at8443 := strings.NewReplacer(`"443"`, `"8443"`, "net:443", "net:8443").Replace(oursJSON)
	f := newFake(t)
	f.serveRun = func(io.Writer) error { f.serve = at8443; return nil }
	f.run(0, []string{serve, install, cmdConnect}, "--url", url)

	// Another program there can be the proxy of the person, so only the check decides.
	f = newFake(t)
	f.busy["100.64.0.1:8443"] = true
	f.run(0, []string{install, cmdConnect}, "--url", url)

	// The handler can be a chain that leads to the relay.
	f = newFake(t)
	f.config("https://" + host)
	f.serve, f.relay = otherJSON, true
	f.run(0, []string{"install.sh old-name https://" + host + " 127.0.0.1 agent", cmdConnect})
}

func TestTextWhenTailscaleFails(t *testing.T) {
	for _, installed := range []bool{false, true} {
		f := newFake(t)
		want := "The relay is not installed yet."
		if installed {
			f.config("https://" + host)
			f.relay = true
			want = "The relay did not change."
		}
		f.serveRun = func(io.Writer) error { return nil }
		f.run(1, []string{cmdServe})
		f.has(want)
	}
}

func TestLoginPath(t *testing.T) {
	f := newFake(t)
	s := &setup{World: f.World, user: account{name: "agent", home: "/home/agent", shell: "/bin/bash"}}
	if want := "PATH=/home/agent/.local/bin:/usr/local/bin:/usr/bin:/bin:/usr/local/sbin:/usr/sbin:/sbin"; !slices.Contains(s.loginEnv(), want) {
		t.Errorf("no %s in %q", want, s.loginEnv())
	}
}

func TestWarnsAboutASmallWindow(t *testing.T) {
	const warning = "Make this window at least "
	f := newFake(t)
	f.Size = func() (int, int) { return 80, 24 }
	pairs := f.onSleep
	f.onSleep = func(n int) {
		f.Size = func() (int, int) { return 100, 60 }
		if n == 2 {
			pairs(n)
		}
	}
	text := f.run(0, []string{cmdServe, cmdInstall, cmdConnect})
	if strings.Count(text, warning) != 1 || strings.Index(text, warning) > strings.Index(text, "Install?") {
		t.Errorf("no warning, or not once before the question:\n%s", text)
	}
	f.has("This window is too small")

	// The real link has the size that the warning counted with.
	real := "agentsign://pair?v=1&name=build-vm&url=https%3A%2F%2Fbuild-vm.example.ts.net&key=" + strings.Repeat("A", 43) + "&code=" + strings.Repeat("B", 22)
	if got := sampleLink("build-vm", "https://"+host, ""); len(got) != len(real) {
		t.Errorf("a sample of %d characters, want %d", len(got), len(real))
	}

	// No code comes.
	f = newFake(t)
	f.Size = func() (int, int) { return 80, 24 }
	f.run(0, []string{cmdServe, cmdInstall}, "--no-pair")
	f.hasNot(warning)
}

func TestSmallWindow(t *testing.T) {
	f := newFake(t)
	pairs, rows := f.onSleep, 24
	f.Size = func() (int, int) { return 80, rows }
	f.onSleep = func(n int) {
		if n == 2 {
			f.hasNot("█")
			rows = 60
		}
		if n == 4 {
			pairs(n)
		}
	}
	f.run(0, []string{cmdServe, cmdInstall, cmdConnect})
	f.has("too small", link, "█")
}

func TestNoPhoneAndNoAgents(t *testing.T) {
	// The output can go to a log.
	f := newFake(t)
	f.InTerminal, f.OutTerminal = false, false
	f.run(0, []string{cmdServe, cmdInstall}, "--yes")
	f.has("not paired", "Agents   not connected", "Next: sudo agent-sign setup --yes\n")
	f.hasNot("you choose", "all that it finds")
	f.hasNot("SECRET", "\x1b")

	f = newFake(t)
	f.run(0, []string{cmdServe, cmdInstall}, "--no-pair")
	f.has("Next: sudo agent-sign setup\n")

	f = newFake(t)
	f.run(0, []string{cmdServe, cmdInstall}, "--no-connect")
	f.has("Paired with iPhone", "Next: sudo -iu agent agent-sign connect")

	f = newFake(t)
	f.connect = errors.New("exit status 1")
	f.run(1, []string{cmdServe, cmdInstall, cmdConnect})
	f.has("need attention", "Next: sudo -iu agent agent-sign connect")
}

func TestPairCommand(t *testing.T) {
	// The device was there before, and pairs again.
	f := newFake(t)
	f.relay = true
	f.devices = []server.DeviceInfo{{Device: "old", TransportFP: "new", Paired: 8}}
	if code := Pair(f.ctx, f.World); code != 0 {
		t.Errorf("exit code %d", code)
	}
	f.has("✓ Paired with iPhone", "Relay ID (rk): 0123456789abcdef")
	f.hasNot("Paired with old")

	// With no terminal it ends at once, with the link in the first line.
	f = newFake(t)
	f.relay, f.OutTerminal = true, false
	if code := Pair(f.ctx, f.World); code != 0 || f.sleeps != 0 {
		t.Errorf("exit code %d after %d seconds", code, f.sleeps)
	}
	if !strings.HasPrefix(f.screen.String(), link+"\nThe link works once, for 10 minutes.\nRelay ID (rk): 0123456789abcdef\n\x1b[38;5;16;48;5;231m") {
		t.Errorf("output:\n%s", f.screen.String())
	}

	// With no input terminal it cannot ask for a new code.
	f = newFake(t)
	f.relay, f.InTerminal, f.onSleep = true, false, func(int) {}
	if code := Pair(f.ctx, f.World); code != 1 {
		t.Errorf("exit code %d, want 1", code)
	}
	f.has("no phone came. For a new code: sudo agent-sign pair\n", "see: journalctl -u agent-sign\n")
	f.hasNot("[Y/n]")

	// On a Mac the relay belongs to the user.
	f = newFake(t)
	f.GOOS, f.relay, f.InTerminal, f.onSleep = "darwin", true, false, func(int) {}
	Pair(f.ctx, f.World)
	f.has("For a new code: agent-sign pair\n", "see: ~/Library/Logs/agent-sign.log\n")
	f.hasNot("sudo", "journalctl")

	f = newFake(t)
	if code := Pair(f.ctx, f.World); code != 1 {
		t.Errorf("exit code %d with no relay", code)
	}
	f.has("agent-sign: cannot reach the daemon")
}

func TestRelayName(t *testing.T) {
	for in, want := range map[string]string{
		"build-vm": "build-vm", "Build_VM.example.com": "build-vm", "-ä-": "server", "": "server",
		strings.Repeat("a", 31) + "-b": strings.Repeat("a", 31),
	} {
		if got := relayName(in); got != want || !nameRE.MatchString(got) {
			t.Errorf("relayName(%q) = %q, want %q", in, got, want)
		}
	}
}
