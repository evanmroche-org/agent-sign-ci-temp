// Package setup is the first setup of a relay on a Linux server: agent-sign setup. It finds the address, the name,
// and the user, asks one question, installs, pairs a phone, and starts agent-sign connect. It also has the
// screen of agent-sign pair.
package setup

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io/fs"
	"net"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/evanmroche/agent-sign/relay/internal/connect"
	"github.com/evanmroche/agent-sign/relay/internal/qrterm"
	"github.com/evanmroche/agent-sign/relay/internal/server"
)

const (
	getCommand  = "curl -fsSL https://github.com/evanmroche/agent-sign/releases/latest/download/get.sh | sudo sh"
	group       = "agent-sign"
	defaultPort = "7443"
)

var (
	// The rules of install.sh, the relay, and the app.
	nameRE = regexp.MustCompile(`^[a-z0-9-]{1,32}$`)
	urlRE  = regexp.MustCompile(`^https://([A-Za-z0-9._-]+|\[[0-9a-fA-F:.]+\])(:[0-9]{1,5})?/?$`)
)

// errStopped means that the person pressed Ctrl-C.
var errStopped = errors.New("stopped")

// errAttention means that connect ended with a problem. It printed the problem itself.
var errAttention = errors.New("the agents need attention")

// message is an error for a person: whole sentences, printed as they are.
type message string

func (m message) Error() string { return string(m) }

func say(format string, args ...any) error { return message(fmt.Sprintf(format, args...)) }

type options struct {
	url, proxyIP, name, user string
	yes, noPair, noConnect   bool
	agents                   string
}

// account is one user of the server.
type account struct {
	name, home, shell string
	uid, gid          uint32
}

// setup is one run. The first part is what look finds, and the second part is what the run did.
type setup struct {
	*World
	opt   options
	given []flagValue // the flags of this run, as the person gave them

	name, url, proxyIP string
	localURL           string // of the config
	port               string // of the relay
	user               account
	installed          bool // there is a config
	runs               bool // the relay answers
	hasDevice          bool // a device is paired already
	bundle             bool // install.sh is beside this program
	addUser            bool // the user is not in the group yet
	tail               *tailscale
	tailPort           int  // the address is this port of Tailscale
	serve              bool // Tailscale must get a new handler for it

	served, relayReady, connected bool
	declined                      bool // the person wants no agent connected
	paired                        string
}

// Run is agent-sign setup. It returns the exit code.
func Run(ctx context.Context, w *World, args []string) int {
	s := &setup{World: w}
	s.bundle = s.has("install.sh") && s.has("SHA256SUMS")
	// Only root can read the config, but everybody can see that it is there.
	_, err := os.Stat(w.Config)
	s.installed = err == nil
	fl := flag.NewFlagSet("setup", flag.ContinueOnError)
	fl.SetOutput(w.Err)
	fl.StringVar(&s.opt.url, "url", "", "the https address that the phone opens (default: the Tailscale address of this server)")
	fl.StringVar(&s.opt.proxyIP, "proxy-ip", "", "the address from which your proxy calls the relay (default 127.0.0.1)")
	fl.StringVar(&s.opt.name, "name", "", "the name of this server in the app (default: its host name)")
	fl.StringVar(&s.opt.user, "user", "", "the user that runs your agents (default: the user who called sudo)")
	fl.BoolVar(&s.opt.yes, "yes", false, "install with no question")
	fl.BoolVar(&s.opt.noPair, "no-pair", false, "do not pair a phone")
	fl.Func("agents", "connect only these agents, such as claude,codex (default: ask)", func(v string) error {
		_, err := connect.ParseAgents(v)
		s.opt.agents = v
		return err
	})
	fl.BoolVar(&s.opt.noConnect, "no-connect", false, "do not connect the agents")
	switch err := fl.Parse(args); {
	case errors.Is(err, flag.ErrHelp):
		return 0
	case err != nil:
		return 2
	case fl.NArg() > 0:
		fmt.Fprintf(w.Err, "agent-sign setup does not know %q. To see its options: %s\n", fl.Arg(0), s.again(flagValue{"help", "true"}))
		return 2
	}
	fl.Visit(func(f *flag.Flag) { s.given = append(s.given, flagValue{f.Name, f.Value.String()}) })
	err = s.run(ctx)
	switch {
	case err == nil:
		return 0
	case errors.Is(err, errStopped):
		fmt.Fprintf(w.Err, "\nStopped. %s\n", s.leftover())
		return 130
	}
	if !errors.Is(err, errAttention) {
		fmt.Fprintln(w.Err, err)
	}
	return 1
}

// leftover says what stays after a run that ended early.
func (s *setup) leftover() string {
	switch {
	case s.relayReady:
		return "The relay runs. To go on: " + s.later()
	case s.served:
		return s.handlerStays()
	}
	return "Nothing changed."
}

func (s *setup) handlerStays() string {
	return fmt.Sprintf("Tailscale still sends %s to port %s. To end that: sudo tailscale serve --https=%d off", s.url, s.port, s.tailPort)
}

func (s *setup) run(ctx context.Context) error {
	if err := s.look(ctx); err != nil {
		if ctx.Err() != nil {
			return errStopped
		}
		return err
	}
	s.showPlan()
	if err := s.confirm(ctx); err != nil {
		return err
	}
	steps := []func(context.Context) error{s.serveAddress, s.install, s.checkAddress, s.pairPhone, s.connect}
	for _, step := range steps {
		if err := step(ctx); err != nil {
			return err
		}
		if ctx.Err() != nil {
			return errStopped
		}
	}
	return s.end()
}

// look finds everything that the plan needs. It changes nothing.
func (s *setup) look(ctx context.Context) error {
	if s.GOOS != "linux" {
		return say("agent-sign setup is for a Linux server. On a Mac, use install.sh.")
	}
	if s.UID != 0 {
		return say("%s", "Run this as root: "+s.again())
	}
	if err := s.checkFlags(); err != nil {
		return err
	}
	c, err := server.LoadConfig(s.Config)
	switch {
	case errors.Is(err, fs.ErrNotExist):
		if !s.bundle {
			return say("%s", "There is no relay on this server yet. Install it with:\n  "+s.again())
		}
		err = s.newRelay()
	case err != nil:
		return say("The settings of the relay have a problem. Nothing changed.\n%v\nCorrect the file. Then run this again: %s", err, s.again())
	default:
		err = s.existingRelay(c)
	}
	if err != nil {
		return err
	}
	// agent-sign connect needs them.
	if err := s.checkTools(); err != nil {
		return err
	}
	if r, err := s.Ask("devices"); err == nil {
		s.runs, s.hasDevice = true, r.Devices != nil && len(*r.Devices) > 0
	}
	if !s.runs && !s.bundle {
		return say("The relay does not answer. Nothing changed.\nStart it: sudo systemctl start agent-sign\nTo see its log: journalctl -u agent-sign")
	}
	if listen := s.listen(c); !s.runs && s.Busy(listen) {
		return say("Another program uses port %s, and the relay needs it. Nothing changed.\nStop that program. To find it: sudo ss -ltnp 'sport = :%[1]s'", s.port)
	}
	// Before the address: a wrong user is quick to correct.
	if err := s.findUser(ctx); err != nil {
		return err
	}
	return s.findAddress(ctx)
}

func (s *setup) checkTools() error {
	var missing []string
	for _, p := range []string{"git", "ssh-add", "ssh-keygen"} {
		if !s.Has(p) {
			missing = append(missing, p)
		}
	}
	if missing == nil {
		return nil
	}
	return say("Missing here: %s. Nothing changed. Install with one of these:\n  sudo apt-get install git openssh-client\n  sudo dnf install git openssh-clients\nThen run this again: %s",
		strings.Join(missing, ", "), s.again())
}

func (s *setup) has(name string) bool {
	_, err := os.Stat(filepath.Join(s.Bundle, name))
	return err == nil
}

func (s *setup) checkFlags() error {
	if s.opt.name != "" && !nameRE.MatchString(s.opt.name) {
		return say("--name must be 1 to 32 of a-z, 0-9, and -, not %q.", s.opt.name)
	}
	if s.opt.url != "" && !urlRE.MatchString(s.opt.url) {
		return say("--url must be https://<host> or https://<host>:<port>, with no path, not %q.", s.opt.url)
	}
	if _, port := hostOf(s.opt.url); s.opt.url != "" && (port < 1 || port > 65535) {
		return say("The port of --url must be 1 to 65535, not %d.", port)
	}
	s.opt.url = strings.TrimSuffix(s.opt.url, "/")
	if s.opt.proxyIP != "" && net.ParseIP(s.opt.proxyIP) == nil {
		return say("--proxy-ip must be one IP address, not %q.", s.opt.proxyIP)
	}
	return nil
}

func (s *setup) newRelay() error {
	s.name, s.url, s.proxyIP, s.port = s.opt.name, s.opt.url, s.opt.proxyIP, defaultPort
	if s.name == "" {
		h, err := s.Hostname()
		if err != nil {
			return say("Cannot read the host name: %v. Give a name with --name.", err)
		}
		s.name = relayName(h)
	}
	if s.proxyIP == "" {
		s.proxyIP = "127.0.0.1"
	}
	return nil
}

// existingRelay takes the values of the config. install.sh never changes them, so a flag that differs is an error.
func (s *setup) existingRelay(c server.Config) error {
	s.name, s.url, s.proxyIP, s.localURL = c.Name, strings.TrimSuffix(c.URL, "/"), "127.0.0.1", c.LocalURL
	if len(c.AllowFrom) > 0 {
		s.proxyIP = c.AllowFrom[0]
	}
	_, port, err := net.SplitHostPort(c.Listen)
	if err != nil {
		return say("%s: listen has no port. Correct the file. Nothing changed.", s.Config)
	}
	s.port = port
	differs := func(flag, key, has, want string) error {
		return say("This server has a relay with the %s %s. Nothing changed.\nTo keep it, leave out %s. To change it, set \"%s\" to %q in %s.\nThen: sudo systemctl restart agent-sign",
			key, has, flag, key, want, s.Config)
	}
	switch {
	case s.opt.name != "" && s.opt.name != s.name:
		return differs("--name", "name", s.name, s.opt.name)
	case s.opt.url != "" && s.opt.url != s.url:
		return differs("--url", "url", s.url, s.opt.url)
	case s.opt.proxyIP != "" && !slices.ContainsFunc(c.AllowFrom, func(a string) bool { return net.ParseIP(a).Equal(net.ParseIP(s.opt.proxyIP)) }):
		return say("This server has a relay that does not accept calls from %s. Nothing changed.\nAdd the address to \"allow_from\" in %s. Then: sudo systemctl restart agent-sign", s.opt.proxyIP, s.Config)
	}
	return nil
}

func (s *setup) listen(c server.Config) string {
	if s.installed {
		return c.Listen
	}
	return "0.0.0.0:" + defaultPort
}

// target is where a proxy on this server finds the relay.
func (s *setup) target() string { return "http://127.0.0.1:" + s.port }

// relayName makes a host name fit the rule of the app.
func relayName(host string) string {
	host, _, _ = strings.Cut(strings.ToLower(host), ".")
	name := strings.Map(func(r rune) rune {
		if r >= 'a' && r <= 'z' || r >= '0' && r <= '9' {
			return r
		}
		return '-'
	}, host)
	name = strings.Trim(name, "-")
	name = strings.TrimRight(name[:min(len(name), 32)], "-")
	if name == "" {
		return "server"
	}
	return name
}

func (s *setup) findUser(ctx context.Context) error {
	name := s.opt.user
	if name == "" {
		// Agents as root are possible, but nobody should get that by accident.
		if name = s.Getenv("SUDO_USER"); name == "root" {
			name = ""
		}
	}
	if name == "" {
		if !s.InTerminal {
			return say("%s", "Which user runs your coding agents? Nothing changed.\nName the user: "+s.again(flagValue{"user", "agent"}))
		}
		var err error
		if name, err = s.ask(ctx, "Which user runs your coding agents? "); err != nil {
			return err
		}
	}
	a, err := s.account(ctx, name)
	if err != nil {
		return err
	}
	s.user = a
	groups, err := s.Output(ctx, "id", "-nG", "--", a.name)
	if err != nil {
		return say("Cannot read the groups of %s: %v", a.name, err)
	}
	s.addUser = !slices.Contains(strings.Fields(string(groups)), group)
	return nil
}

// account asks getent, because this program has no cgo and would see only /etc/passwd.
func (s *setup) account(ctx context.Context, name string) (account, error) {
	missing := say("There is no user %q on this server. Nothing changed.\nName the user that runs your agents: --user <name>", name)
	if name == "" {
		return account{}, missing
	}
	out, err := s.Output(ctx, "getent", "passwd", "--", name)
	f := strings.Split(strings.TrimSpace(string(out)), ":")
	if err != nil || len(f) != 7 {
		return account{}, missing
	}
	uid, err1 := strconv.ParseUint(f[2], 10, 32)
	gid, err2 := strconv.ParseUint(f[3], 10, 32)
	if err1 != nil || err2 != nil {
		return account{}, missing
	}
	return account{name: f[0], uid: uint32(uid), gid: uint32(gid), home: f[5], shell: f[6]}, nil
}

func (s *setup) showPlan() {
	from := "  (Tailscale)"
	if s.tailPort == 0 {
		from = "  (your proxy)"
	}
	fmt.Fprintf(s.Out, "%s\n  Server   %s\n  Address  %s%s\n  User     %s\n", s.bold("Agent Sign "+s.Version), s.name, s.url, from, s.user.name)
	if s.connects() {
		agents := "you choose after the pairing"
		switch {
		case s.opt.agents != "":
			agents = s.opt.agents
		case s.opt.yes:
			agents = "all that it finds"
		}
		fmt.Fprintf(s.Out, "  Agents   %s\n", agents)
	}
}

// pairs says that this run shows a code. The output can go to a log, and the link is a secret.
func (s *setup) pairs() bool { return !s.hasDevice && !s.opt.noPair && s.OutTerminal }

// connects says that this run starts connect. With no device there is no key, and git needs one.
func (s *setup) connects() bool { return !s.opt.noConnect && (s.hasDevice || s.pairs()) }

// warnSmall comes before the question, when the person has time to change the window.
func (s *setup) warnSmall() {
	if !s.pairs() {
		return
	}
	code, err := qrterm.New(sampleLink(s.name, s.url, s.localURL))
	if err != nil {
		return
	}
	if columns, rows := needs(code); !s.fits(columns, rows) {
		fmt.Fprintln(s.Out, s.yellow(fmt.Sprintf("Make this window at least %d columns and %d rows, so that the code fits.", columns, rows)))
	}
}

// sampleLink is as long as the link that the relay makes, so its code has the same size.
func sampleLink(name, address, local string) string {
	link := "agentsign://pair?v=1&name=" + url.QueryEscape(name) + "&url=" + url.QueryEscape(address) +
		"&key=" + strings.Repeat("k", 43) + "&code=" + strings.Repeat("c", 22)
	if local != "" {
		link += "&local=" + url.QueryEscape(local)
	}
	return link
}

// confirm asks the one question, which is also for connect. With nothing to change, there is nothing to ask.
func (s *setup) confirm(ctx context.Context) error {
	question := "Install?"
	switch {
	case !s.bundle && !s.serve && !s.addUser && !s.connects():
		return nil
	case !s.bundle:
		question = "Continue?"
	case s.installed:
		question = "Update?"
	}
	if s.opt.yes {
		return nil
	}
	if !s.InTerminal {
		return say("%s", "There is no terminal for the question. Nothing changed.\nTo go on with no question, add --yes: "+s.again(flagValue{"yes", "true"}))
	}
	s.warnSmall()
	yes, err := s.yes(ctx, question)
	if err == nil && !yes {
		err = say("Nothing changed.")
	}
	return err
}

func (s *setup) install(ctx context.Context) error {
	if !s.bundle {
		if s.addUser {
			if out, err := s.Output(ctx, "usermod", "-aG", group, s.user.name); err != nil {
				return say("Cannot add %s to the group %s.\n%s%v", s.user.name, group, out, err)
			}
		}
		s.relayReady = true
		s.ok("Relay runs")
		return nil
	}
	log := &installLog{out: s.Out}
	// install.sh must not end halfway, so a Ctrl-C waits for it.
	quiet := context.AfterFunc(ctx, func() { fmt.Fprintln(s.Err, "\nStopping after the install. This can take some seconds.") })
	defer quiet()
	if err := s.Install(filepath.Join(s.Bundle, "install.sh"), []string{s.name, s.url, s.proxyIP, s.user.name}, log); err != nil {
		text := fmt.Sprintf("%s\nThe install stopped: %v.", strings.TrimSpace(log.all.String()), err)
		if s.served {
			text += "\n" + s.handlerStays()
		}
		return say("%s", text)
	}
	s.relayReady = true
	s.ok("Relay runs")
	return nil
}

func (s *setup) pairPhone(ctx context.Context) error {
	r, err := s.Ask("devices")
	if err != nil {
		return say("The relay does not answer: %v\nTo see its log: journalctl -u agent-sign", err)
	}
	if s.hasDevice = r.Devices != nil && len(*r.Devices) > 0; s.hasDevice {
		var names []string
		for _, d := range *r.Devices {
			names = append(names, clean(d.Device))
		}
		s.paired = strings.Join(names, ", ")
		s.ok("Paired with " + s.paired)
		fmt.Fprintln(s.Out, "  To pair one more device: "+s.command("pair"))
		return nil
	}
	if !s.pairs() {
		return nil
	}
	name, err := s.pair(ctx, false, s.later())
	s.paired = name
	return err
}

func (s *setup) connect(ctx context.Context) error {
	if s.opt.noConnect || s.paired == "" {
		return nil
	}
	out, err := s.Output(ctx, "id", "-G", "--", s.user.name)
	if err != nil {
		return say("Cannot read the groups of %s: %v", s.user.name, err)
	}
	var groups []uint32
	for _, g := range strings.Fields(string(out)) {
		n, err := strconv.ParseUint(g, 10, 32)
		if err != nil {
			return say("Cannot read the groups of %s: %v", s.user.name, err)
		}
		groups = append(groups, uint32(n))
	}
	args := []string{"connect"}
	if s.opt.yes {
		args = append(args, "--yes")
	}
	if s.opt.agents != "" {
		args = append(args, "--agents", s.opt.agents)
	}
	fmt.Fprintln(s.Out)
	// connect has a terminal of its own, so a Ctrl-C there comes back only as its exit code.
	err = s.RunAs(s.user, groups, s.loginEnv(), s.Program, args...)
	var e interface{ ExitCode() int }
	if errors.As(err, &e) && e.ExitCode() == 130 {
		return errStopped
	}
	s.declined = errors.As(err, &e) && e.ExitCode() == connect.Declined
	s.connected = err == nil
	return nil
}

// loginEnv is the environment of a new login. Nothing of root or of sudo goes to the user.
func (s *setup) loginEnv() []string {
	u := s.user
	env := []string{connect.InSetup + "=1", "HOME=" + u.home, "USER=" + u.name, "LOGNAME=" + u.name, "SHELL=" + u.shell,
		"PATH=" + filepath.Join(u.home, ".local/bin") + ":/usr/local/bin:/usr/bin:/bin:/usr/local/sbin:/usr/sbin:/sbin"}
	for _, k := range []string{"TERM", "COLORTERM", "LANG", "LC_ALL", "LC_CTYPE", "NO_COLOR"} {
		if v := s.Getenv(k); v != "" {
			env = append(env, k+"="+v)
		}
	}
	return env
}

func (s *setup) end() error {
	command := "sudo -iu " + quote(s.user.name) + strings.TrimPrefix(s.command("connect"), "sudo")
	phone, agents := s.paired, "connected for "+s.user.name
	// Running agents have neither the group nor the new settings.
	next := "log in again as " + s.user.name + ", start your agent there, and ask it for a signed commit."
	switch {
	case s.opt.noConnect || s.declined || s.paired == "":
		agents, next = "not connected", command
	case !s.connected:
		agents, next = "need attention", command
	}
	if s.paired == "" {
		phone, next = "not paired", s.later(flagValue{"no-pair", ""})
	}
	fmt.Fprintf(s.Out, "\n  Relay    runs\n  Address  %s\n  Phone    %s\n  Agents   %s\n%s %s\n", s.url, phone, agents, s.bold("Next:"), next)
	if s.paired != "" && !s.connected && !s.declined && !s.opt.noConnect {
		return errAttention
	}
	return nil
}

// hostOf returns the host and the port of an https address.
func hostOf(address string) (host string, port int) {
	u, err := url.Parse(address)
	if err != nil {
		return "", 0
	}
	if u.Port() == "" {
		return u.Hostname(), 443
	}
	port, _ = strconv.Atoi(u.Port())
	return u.Hostname(), port
}

const pairLife = 10 * time.Minute
