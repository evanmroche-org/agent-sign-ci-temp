// Package connect finds the coding agents of a user, connects them to the relay on this server,
// proves it with a signed test commit, and can undo all of it.
package connect

import (
	"cmp"
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"io/fs"
	"maps"
	"os"
	"os/signal"
	"os/user"
	"path/filepath"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"time"
	"unicode"
)

const defaultSock = "/run/agent-sign/agent.sock"

// InSetup is the environment variable that agent-sign setup sets when it starts connect.
const InSetup = "AGENT_SIGN_IN_SETUP"

const usage = `usage: agent-sign connect [--choose | --agents LIST | --yes] [--no-test] [--allow-outside-sandbox]
       agent-sign connect --status
       agent-sign connect --undo

Connects the coding agents of this user to the relay. Run it as that user, without sudo.
  --status                 show what is connected, and change nothing
  --undo                   take back what connect changed
  --choose                 ask for each agent. A no also takes back what connect changed for it.
  --agents LIST            connect only these, such as claude,codex, and ask nothing about the others
  --yes                    do not ask. It replaces no other signing key and opens no sandbox.
  --no-test                make no signed test commit
  --allow-outside-sandbox  let git commit -S run outside the sandbox of the agents.
                           A git hook then runs outside the sandbox too.
`

type options struct {
	status, undo, yes, noTest, allow bool
	pick                             bool     // --choose
	only                             []string // --agents
}

type app struct {
	options
	env         map[string]string
	home, user  string
	uid, gid    int // gid is the group agent-sign, or -1
	sock        string
	stdin       *os.File
	out, err    io.Writer
	interactive bool
	ink         bool
	proc        string   // /proc
	binDirs     []string // folders for all users
	gitSetup    []string // where agent-sign-git-setup can be
	config      string   // the settings of the relay
	inSetup     bool     // agent-sign setup started this, and asked the user already
	versionWait time.Duration
	loginWait   time.Duration
	statePath   string
	state       *state
	shellPlan   plan
}

// Run is "agent-sign connect". It returns the exit status: 0 when all is well, 1 when something is
// not connected or failed, 2 for wrong arguments, 130 when Ctrl-C stopped the test commit.
func Run(args []string, stdin *os.File, stdout, stderr io.Writer) int {
	var o options
	fl := flag.NewFlagSet("connect", flag.ContinueOnError)
	fl.SetOutput(io.Discard)
	fl.BoolVar(&o.status, "status", false, "")
	fl.BoolVar(&o.undo, "undo", false, "")
	fl.BoolVar(&o.yes, "yes", false, "")
	fl.BoolVar(&o.noTest, "no-test", false, "")
	fl.BoolVar(&o.pick, "choose", false, "")
	fl.Func("agents", "", func(v string) (err error) { o.only, err = ParseAgents(v); return })
	fl.BoolVar(&o.allow, "allow-outside-sandbox", false, "")
	if err := fl.Parse(args); errors.Is(err, flag.ErrHelp) {
		fmt.Fprint(stdout, usage)
		return 0
	} else if err != nil || fl.NArg() > 0 || o.status && o.undo || o.pick && (o.yes || o.only != nil) {
		if err != nil {
			fmt.Fprintln(stderr, clean(err.Error(), 200))
		}
		fmt.Fprint(stderr, usage)
		return 2
	}
	a := &app{options: o, env: map[string]string{}, uid: os.Geteuid(), stdin: stdin, out: stdout, err: stderr,
		interactive: isTerminal(stdin), proc: "/proc", versionWait: 5 * time.Second, loginWait: 5 * time.Second,
		config:  "/etc/agent-sign/config.json",
		binDirs: []string{"/usr/local/bin", "/home/linuxbrew/.linuxbrew/bin"}}
	for _, kv := range os.Environ() {
		if k, v, ok := strings.Cut(kv, "="); ok {
			a.env[k] = v
		}
	}
	if exe, err := os.Executable(); err == nil {
		a.gitSetup = append(a.gitSetup, filepath.Join(filepath.Dir(exe), "agent-sign-git-setup"))
	}
	a.gitSetup = append(a.gitSetup, "/usr/local/bin/agent-sign-git-setup")
	if f, ok := stdout.(*os.File); ok {
		a.ink = isTerminal(f) && a.env["NO_COLOR"] == "" && a.env["TERM"] != "dumb"
	}
	a.gid = -1
	if g, err := user.LookupGroup("agent-sign"); err == nil {
		a.gid, _ = strconv.Atoi(g.Gid)
	}
	if runtime.GOOS != "linux" {
		return a.fail("agent-sign connect works on Linux only.")
	}
	return a.run()
}

func (a *app) run() int {
	if a.uid == 0 && a.env["SUDO_USER"] != "" && a.env["SUDO_USER"] != "root" {
		return a.fail("Run this without sudo, as the user of your agents: agent-sign connect")
	}
	if u, err := user.LookupId(strconv.Itoa(a.uid)); err == nil {
		a.user = u.Username
		a.home = u.HomeDir
	}
	a.home = cmp.Or(a.env["HOME"], a.home)
	if !filepath.IsAbs(a.home) {
		return a.fail("HOME is not set. Log in as the user of your agents, then run: agent-sign connect")
	}
	a.home = filepath.Clean(a.home)
	a.env["HOME"] = a.home
	if a.inSetup = a.env[InSetup] != ""; a.inSetup {
		a.readLogin()
	}
	a.sock = cmp.Or(a.env["AGENT_SIGN_SOCK"], defaultSock)
	// The path goes into files of four languages. A plain one needs no quotes in any of them.
	if !filepath.IsAbs(a.sock) || strings.ContainsFunc(a.sock, func(r rune) bool {
		return !unicode.IsPrint(r) || strings.ContainsRune("'\"\\$`", r)
	}) {
		return a.fail("AGENT_SIGN_SOCK must be a full path with no quotes.")
	}
	a.statePath = a.in(".local/state/agent-sign/connect.json")
	var err error
	if a.state, err = loadState(a.statePath); err != nil {
		return a.fail("Cannot read " + a.short(a.statePath) + ": " + reason(err) + ". Move this file away, then try again.")
	}
	if a.undo {
		return a.runUndo()
	}
	return a.runConnect()
}

func (a *app) runConnect() int {
	relay := a.checkRelay()
	list := a.findAgents()
	git := a.checkGit(relay)
	a.shellPlan = a.shellEnv()
	if a.inSetup && !a.status {
		if !relay.ready {
			a.say(relay.fix)
			return 1
		}
	} else if ready := a.show(relay, git, list); a.status {
		old := a.showOld(relay)
		if len(a.taken(list)) < len(list) {
			a.say("")
			a.say("To change your choice: agent-sign connect --choose")
		}
		if ready && !old {
			return 0
		}
		return 1
	}
	if !relay.ready {
		a.say("")
		a.say("Nothing changed.")
		return 1
	}

	more := !a.shellPlan.done && a.shellPlan.problem == "" || (!git.ours || git.stale) && !git.missing
	if name := a.missingAgent(list); name != "" {
		return a.fail("There is no " + name + " here. Nothing changed.")
	}
	if !a.interactive && !a.yes && a.only == nil && !a.inSetup && (a.pick || more || len(a.newOnes(list)) > 0) {
		return a.fail("There is no terminal to ask you. To connect without a question: agent-sign connect --yes")
	}
	if !a.choose(list, more) {
		a.say("Nothing changed.")
		if a.inSetup {
			return Declined
		}
		return 1
	}
	changed, failed := a.disconnect(list)
	chosen := a.taken(list)
	plans := a.plans(chosen)
	write := func(p plan) {
		if p.done || p.problem != "" {
			return
		}
		if err := a.apply(p); err != nil {
			fmt.Fprintf(a.err, "Cannot change %s: %s.\n", a.short(p.Path), strings.TrimSuffix(reason(err), "."))
			failed = true
			return
		}
		changed = true
	}
	keepsSock := false
	// The line for the shell counts too: zsh reads it before ~/.zshrc, and an agent that starts there only without a socket
	// would not start.
	sets := func(p plan) bool { return p.setsSock() || p.Path == a.shellPlan.Path }
	if other := a.otherSock(); other != "" && slices.ContainsFunc(plans, func(p plan) bool { return sets(p) && !p.done && p.problem == "" }) {
		keepsSock = !a.askOther("Your login uses another SSH agent: " + clean(other, 100) + ". Your coding agents use it too.")
		if keepsSock {
			a.say("")
			a.say("Your SSH agent stays. Git can sign with Agent Sign only where " + sockName + " is " + a.sock + ".")
		}
	}
	for _, p := range plans {
		if keepsSock && sets(p) {
			continue
		}
		if p.other != "" && !a.askOther("Claude Code uses another "+sockName+": "+p.other+".") {
			continue
		}
		write(p)
	}
	if done, err := a.connectGit(git); err != nil {
		fmt.Fprintln(a.err, "Cannot set up git: "+err.Error())
		failed = true
	} else {
		changed = changed || done
	}
	for _, p := range a.sandboxPlans(chosen) {
		write(p)
	}
	if err := a.state.save(a.statePath); err != nil {
		fmt.Fprintf(a.err, "Cannot change %s: %s.\n", a.short(a.statePath), reason(err))
		failed = true
	}

	if git = a.checkGit(relay); changed || a.inSetup {
		a.shellPlan = a.shellEnv()
		if !a.inSetup {
			a.say("")
		}
		a.show(relay, git, list)
	}
	a.showOld(relay)
	if a.inSetup {
		defer a.sayBlocked(chosen)
	}
	if !git.ours || git.stale {
		a.say("")
		a.say("There is no test commit, because git does not sign with Agent Sign.")
		if git.other != "" {
			a.say("To change git: agent-sign-git-setup")
		}
		return 1
	}
	if a.interactive && !a.noTest {
		if code := a.runTest(); code != 0 {
			return code
		}
	}
	if a.inSetup {
		// agent-sign setup ends with its own next step.
	} else if a.env[sockName] != a.sock {
		a.say("")
		a.say("Next: log in again, then start your agents from that login.")
	} else if changed {
		a.say("")
		a.say("Next: start your agents again, so that they read the new settings.")
	}
	if failed {
		return 1
	}
	return 0
}

// otherSock returns the socket of another SSH agent that the login of the user has. An agent that ssh
// forwards does not count: it is there only for this login.
func (a *app) otherSock() string {
	s := a.env[sockName]
	forwarded := a.env["SSH_CONNECTION"] != "" && (strings.HasPrefix(s, "/tmp/ssh-") || strings.HasPrefix(s, a.in(".ssh/agent/")))
	if s == a.sock || forwarded {
		return ""
	}
	return s
}

// setsSock says that the plan gives an agent a socket of its own.
func (p plan) setsSock() bool { return p.Kind == kindEnv || p.Kind == kindCodex }

// plans lists the changes for the shell and the agents. Agents can share a file.
func (a *app) plans(list []found) []plan {
	out := []plan{a.shellPlan}
	for _, f := range list {
		for _, p := range f.plans(a) {
			if !slices.ContainsFunc(out, func(o plan) bool { return o.Path == p.Path && o.Kind == p.Kind }) {
				out = append(out, p)
			}
		}
	}
	return out
}

// connectGit reports whether it changed the git config.
func (a *app) connectGit(g gitState) (changed bool, err error) {
	if g.missing || g.other != "" && !a.askOther("Git signs with "+g.other+" now.") {
		return false, nil
	}
	// A second setup takes the keys of a device that was paired since then.
	if !g.ours {
		a.state.Git = true
		_, err := os.Lstat(a.in(".gitconfig"))
		a.state.GitFile = a.state.GitFile || errors.Is(err, fs.ErrNotExist)
		if err := a.state.save(a.statePath); err != nil {
			return false, errors.New(reason(err))
		}
	}
	if err := a.setupGit(); err != nil {
		// The setup can stop after it wrote some settings. When they cannot go back now, --undo tries it again.
		if !g.ours && a.setupGit("--undo") == nil {
			a.state.Git, a.state.GitFile = false, false
			a.state.save(a.statePath)
		}
		return false, err
	}
	return !g.ours || g.stale, nil
}

// askOther asks before connect replaces a setting that works with something else. --yes is no
// answer to this.
func (a *app) askOther(what string) bool {
	if a.yes || !a.interactive {
		return false
	}
	a.say("")
	a.say(what)
	return a.ask("Use Agent Sign in its place?", false)
}

// blocked says that the sandbox of the agent stops git commit -S, with no question to the user.
// Codex asks before it runs the command outside its sandbox, but not with approval_policy "never".
func (a *app) blocked(f found) bool {
	switch f.bin {
	case "claude":
		p, on := a.claudeSandbox()
		return on && !p.done
	case "codex":
		p, on := a.codexSandbox()
		return on && !p.done && a.codexNever()
	}
	return false
}

const allowSandbox = "To allow it: agent-sign connect --allow-outside-sandbox"

// sayBlocked is the last line in agent-sign setup, when there is something to say.
func (a *app) sayBlocked(list []found) {
	var names []string
	for _, f := range list {
		if a.blocked(f) {
			names = append(names, f.name)
		}
	}
	if len(names) == 0 {
		return
	}
	a.say("")
	if len(names) == 1 {
		a.say("The sandbox of " + names[0] + " blocks git commit -S. " + allowSandbox)
	} else {
		a.say("The sandboxes of " + strings.Join(names, " and ") + " block git commit -S. " + allowSandbox)
	}
}

// sandboxPlans returns the exemptions that the user agreed to.
func (a *app) sandboxPlans(list []found) []plan {
	var out []plan
	for _, f := range list {
		var p plan
		var on bool
		why := ""
		switch f.bin {
		case "claude":
			p, on = a.claudeSandbox()
			why = "The sandbox of Claude Code blocks the relay."
		case "codex":
			p, on = a.codexSandbox()
			why = "The sandbox of Codex blocks the relay. Codex asks you before each git commit -S."
			if a.codexNever() {
				why = "The sandbox of Codex blocks the relay, and your settings let Codex ask you nothing."
			}
		}
		if !on || p.done {
			continue
		}
		if p.problem != "" {
			if a.allow {
				fmt.Fprintln(a.err, "Cannot open the sandbox of "+f.name+": "+p.problem)
			}
			continue
		}
		if !a.allow {
			if a.yes || a.inSetup || !a.interactive || slices.Contains(a.state.Refused, f.bin) {
				continue
			}
			a.say("")
			a.say(why)
			a.say("You can let git commit -S run outside it. A git hook then runs outside the sandbox too.")
			if !a.ask("Let git commit -S run outside the sandbox?", false) {
				// One no is enough. The flag still opens it.
				a.state.Refused = append(a.state.Refused, f.bin)
				if err := a.state.save(a.statePath); err == nil {
					a.say("To allow it later: agent-sign connect --allow-outside-sandbox")
				}
				continue
			}
		}
		out = append(out, p)
	}
	return out
}

// runTest returns the exit status.
func (a *app) runTest() int {
	a.say("")
	again := " To try again: agent-sign connect"
	if a.inSetup {
		again = "" // This login has no access yet. setup ends with the command that works.
	}
	a.say(a.paint(bold, "Approve the test commit on your phone") + ". It waits 60 seconds.")
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM, syscall.SIGHUP)
	defer stop()
	err := a.testCommit(ctx)
	switch {
	case err == nil:
		a.say(a.paint(green, "Approved.") + " Your agents can ask now.")
		return 0
	case errors.Is(err, errStopped):
		a.say("The test stopped." + again)
		return 130 // as a shell says it. agent-sign setup then stops too.
	case errors.Is(err, errNoApproval):
		a.say(a.paint(yellow, "No approval.") + " The request was denied, or nobody answered." + again)
	default:
		a.say(a.paint(yellow, "The test failed.") + " Git says: " + err.Error())
	}
	return 1
}

func (a *app) runUndo() int {
	if len(a.state.Entries) == 0 && !a.state.Git {
		a.say("Nothing to undo.")
		return 0
	}
	code := 0
	var rows [][2]string
	if a.state.Git {
		if err := a.setupGit("--undo"); err != nil {
			rows = append(rows, [2]string{"git", err.Error()})
			code = 1
		} else {
			rows = append(rows, [2]string{"git", undone})
			a.state.Git = false
			if a.state.GitFile {
				a.removeGitFile()
				a.state.GitFile = false
			}
		}
	}
	var left []entry
	// The last change goes first, because two changes can be in one file.
	for _, e := range slices.Backward(a.state.Entries) {
		result, done := a.revert(e)
		if !done {
			left = append([]entry{e}, left...)
			code = 1
		}
		if result != gone {
			rows = append(rows, [2]string{a.short(e.Path), result})
		}
	}
	a.state.Entries, a.state.LeftOut = left, nil
	if err := a.state.save(a.statePath); err != nil {
		fmt.Fprintf(a.err, "Cannot change %s: %s.\n", a.short(a.statePath), reason(err))
		code = 1
	}
	width := 0
	for _, r := range rows {
		width = max(width, len([]rune(r[0])))
	}
	for _, r := range rows {
		a.say(pad(r[0], width) + "  " + r[1])
	}
	a.say("")
	if code != 0 {
		a.say("Some changes are still there. Repair them, then run: agent-sign connect --undo")
	} else {
		a.say("Next: log in again, then start your agents from that login.")
	}
	return code
}

const (
	bold   = "1"
	green  = "32"
	yellow = "33"

	connected    = "Connected"
	notConnected = "Not connected"
	attention    = "Needs attention"
	leftOut      = "Left out"
)

type row struct{ name, version, state, why string }

// show prints the state of each part. It returns true when everything is connected.
func (a *app) show(relay relayState, git gitState, list []found) bool {
	server := []row{{name: "Relay", state: "Ready"}}
	if !relay.ready {
		server[0].state, server[0].why = attention, relay.fix
	}
	g := row{name: "Git", state: connected}
	switch {
	case git.missing:
		g.state, g.why = attention, "install git"
	case git.other != "":
		g.state, g.why = attention, "it signs with "+git.other
	case !git.ours:
		g.state = notConnected
	case git.stale:
		g.state, g.why = attention, "Git uses an old key. Run: agent-sign connect"
	}
	server = append(server, g, a.planRow(row{name: "Shell"}, []plan{a.shellPlan}))

	var rows []row
	old := a.oldProcesses()
	for _, f := range list {
		if a.isLeftOut(f) {
			rows = append(rows, row{name: f.name, version: f.version, state: leftOut})
			continue
		}
		rows = append(rows, a.agentRow(f, relay, git, g.state, old))
	}
	if len(list) == 0 {
		for _, ag := range agents {
			rows = append(rows, row{name: ag.name, state: "Not installed"})
		}
	}
	a.table("Server", server)
	a.say("")
	a.table("Agents", rows)
	for _, r := range append(server, rows...) {
		if r.state != connected && r.state != "Ready" && r.state != leftOut {
			return false
		}
	}
	return true
}

func (a *app) planRow(r row, plans []plan) row {
	r.state = connected
	for _, p := range plans {
		switch {
		case p.problem != "":
			r.state, r.why = attention, p.problem
			return r
		case p.other != "":
			r.state, r.why = attention, "it uses another "+sockName+": "+p.other
			return r
		case !p.done:
			r.state = notConnected
		}
	}
	return r
}

func (a *app) agentRow(f found, relay relayState, git gitState, gitRow string, old []oldProcess) row {
	plans := f.plans(a)
	if f.shell {
		plans = append(plans, a.shellPlan)
	}
	r := a.planRow(row{name: f.name, version: f.version}, plans)
	if r.state != connected {
		return r
	}
	switch env := a.env[sockName]; {
	case !relay.ready:
		r.state, r.why = attention, "the relay is not ready"
	case gitRow != connected:
		r.state = gitRow
		if git.stale {
			r.why = "git uses an old key"
		} else if gitRow == attention {
			r.why = "git does not sign with Agent Sign"
		}
	case f.shell && env != "" && env != a.sock:
		r.state, r.why = attention, "this login has another "+sockName+". Before you start it: export "+sockName+"="+a.sock
	case slices.ContainsFunc(old, func(o oldProcess) bool { return o.name == f.name }):
		r.state, r.why = attention, "start it again from a new login"
	case a.blocked(f):
		r.state, r.why = attention, "its sandbox blocks git commit -S"
		if !a.inSetup { // there, it is the last line
			r.why += ". " + allowSandbox
		}
	}
	return r
}

func (a *app) table(title string, rows []row) {
	a.say(a.paint(bold, title))
	name, version := 0, 0
	for _, r := range rows {
		name, version = max(name, len(r.name)), max(version, len(r.version))
	}
	for _, r := range rows {
		line := "  " + pad(r.name, name) + "  "
		if version > 0 {
			line += pad(r.version, version) + "  "
		}
		switch r.state {
		case attention:
			line += a.paint(yellow, r.state) + ": " + r.why
		case connected, "Ready":
			line += a.paint(green, r.state)
		default:
			line += r.state
		}
		a.say(line)
	}
}

// showOld names the programs that must start again. It returns true when there are some.
func (a *app) showOld(relay relayState) bool {
	old := a.oldProcesses()
	if relay.noAccess || len(old) == 0 {
		return false
	}
	a.say("")
	a.say("These started before this user got access, and cannot reach the relay:")
	for _, o := range old {
		who := fmt.Sprintf("%s (pid %d", o.name, o.pid)
		if o.more > 0 {
			who += fmt.Sprintf(" and %d more", o.more)
		}
		a.say("  " + who + "): " + o.next())
	}
	return true
}

func (a *app) say(s string) { fmt.Fprintln(a.out, s) }

func (a *app) fail(s string) int {
	fmt.Fprintln(a.err, s)
	return 1
}

func (a *app) paint(code, s string) string {
	if !a.ink {
		return s
	}
	return "\x1b[" + code + "m" + s + "\x1b[0m"
}

func pad(s string, width int) string {
	return s + strings.Repeat(" ", max(0, width-len([]rune(s))))
}

// ask asks one question. Enter gives def. Anything that is no clear answer, and the end of the
// input, is a no.
func (a *app) ask(question string, def bool) bool {
	hint := " [y/N] "
	if def {
		hint = " [Y/n] "
	}
	fmt.Fprint(a.out, question+hint)
	line, ok := a.readLine()
	if !ok {
		a.say("")
		return false
	}
	switch strings.ToLower(strings.TrimSpace(line)) {
	case "":
		return def
	case "y", "yes":
		return true
	}
	return false
}

// readLine reads one byte at a time, so that the next program gets the rest of the input.
func (a *app) readLine() (string, bool) {
	var line []byte
	b := make([]byte, 1)
	for len(line) < 1024 {
		n, err := a.stdin.Read(b)
		if n == 1 && b[0] == '\n' {
			return string(line), true
		}
		if n == 1 {
			line = append(line, b[0])
		} else if err != nil {
			return "", false
		}
	}
	return "", false
}

// in returns a path in the home folder.
func (a *app) in(path string) string { return filepath.Join(a.home, path) }

// short shows a path as the user knows it.
func (a *app) short(path string) string {
	if rest, ok := strings.CutPrefix(path, a.home+"/"); ok {
		path = "~/" + rest
	}
	return clean(path, 200)
}

// environ returns the environment for a child, without the variables in drop.
func (a *app) environ(drop ...string) []string {
	var out []string
	for _, k := range slices.Sorted(maps.Keys(a.env)) {
		if !slices.Contains(drop, k) {
			out = append(out, k+"="+a.env[k])
		}
	}
	return out
}
