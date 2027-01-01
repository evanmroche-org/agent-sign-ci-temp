package connect

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"errors"
	"fmt"
	"io/fs"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
	sshagent "golang.org/x/crypto/ssh/agent"
)

// TestMain lets the test binary run as "agent-sign connect", so that a test can use the real Run.
// It never uses the socket of a real relay.
func TestMain(m *testing.M) {
	if os.Getenv("AGENT_SIGN_CONNECT_AS_MAIN") == "1" {
		if os.Getenv("AGENT_SIGN_SOCK") == "" {
			panic("AGENT_SIGN_SOCK is not set")
		}
		os.Exit(Run(os.Args[1:], os.Stdin, os.Stdout, os.Stderr))
	}
	code := m.Run()
	if gitProgram.dir != "" {
		os.RemoveAll(gitProgram.dir)
	}
	os.Exit(code)
}

// phone stands in for the relay with a paired phone.
type phone struct {
	sshagent.Agent
	deny bool
	hang chan struct{} // closed when a request came. The phone then gives no answer.
	mu   sync.Mutex
	asks int
}

func (p *phone) Sign(key ssh.PublicKey, data []byte) (*ssh.Signature, error) {
	return p.SignWithFlags(key, data, 0)
}

func (p *phone) SignWithFlags(key ssh.PublicKey, data []byte, _ sshagent.SignatureFlags) (*ssh.Signature, error) {
	p.mu.Lock()
	p.asks++
	hang := p.hang
	p.mu.Unlock()
	if hang != nil {
		close(hang)
		select {}
	}
	if p.deny {
		return nil, errors.New("denied")
	}
	return p.Agent.Sign(key, data)
}

func (p *phone) Extension(string, []byte) ([]byte, error) { return nil, nil }

func startPhone(t *testing.T, comment string) (*phone, string) {
	t.Helper()
	dir, err := os.MkdirTemp("/tmp", "sesc") // a socket path has a limit
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(dir) })
	p := &phone{Agent: sshagent.NewKeyring()}
	if comment != "" {
		k, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
		if err != nil {
			t.Fatal(err)
		}
		if err := p.Add(sshagent.AddedKey{PrivateKey: k, Comment: comment}); err != nil {
			t.Fatal(err)
		}
	}
	sock := filepath.Join(dir, "agent.sock")
	l, err := net.Listen("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { l.Close() })
	go func() {
		for {
			c, err := l.Accept()
			if err != nil {
				return
			}
			go func() {
				defer c.Close()
				sshagent.ServeAgent(p, c)
			}()
		}
	}()
	return p, sock
}

// gitProgram is agent-sign-git, built once.
var gitProgram struct {
	sync.Once
	dir string
	err error
}

func buildGitProgram(t *testing.T) string {
	t.Helper()
	gitProgram.Do(func() {
		if gitProgram.dir, gitProgram.err = os.MkdirTemp("", "agent-sign-git-"); gitProgram.err != nil {
			return
		}
		out, err := exec.Command("go", "build", "-o", gitProgram.dir+"/agent-sign-git", "../../cmd/agent-sign-git").CombinedOutput()
		if err != nil {
			gitProgram.err = fmt.Errorf("%v: %s", err, out)
		}
	})
	if gitProgram.err != nil {
		t.Fatal(gitProgram.err)
	}
	return gitProgram.dir + "/agent-sign-git"
}

type world struct {
	t     *testing.T
	home  string
	bin   string
	phone *phone
	env   map[string]string
	setup string
}

// newWorld is a user with a home folder that has a space, a relay, and no agents.
func newWorld(t *testing.T) *world {
	t.Helper()
	if runtime.GOOS != "linux" {
		t.Skip("Linux only")
	}
	root := t.TempDir()
	w := &world{t: t, home: filepath.Join(root, "my home"), bin: filepath.Join(root, "bin")}
	for _, d := range []string{w.home, w.bin} {
		if err := os.Mkdir(d, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	p, sock := startPhone(t, "iphone-agent-sign-git")
	w.phone = p
	w.setup, _ = filepath.Abs("../../deploy/agent-sign-git-setup")
	w.env = map[string]string{
		"HOME": w.home, "PATH": w.bin + ":/usr/bin:/bin", "SHELL": "/bin/bash", "AGENT_SIGN_SOCK": sock, "SSH_AUTH_SOCK": sock,
		"GIT_CONFIG_NOSYSTEM": "1", "AGENT_SIGN_GIT": "/bin/true", "TMPDIR": root,
	}
	// The name of the program counts, not what it does.
	w.env["AGENT_SIGN_GIT"] = filepath.Join(root, "agent-sign-git")
	w.script(w.env["AGENT_SIGN_GIT"], "exit 1")
	return w
}

func (w *world) script(path, body string) {
	w.t.Helper()
	write(w.t, path, "#!/bin/sh\n"+body+"\n")
	if err := os.Chmod(path, 0o755); err != nil {
		w.t.Fatal(err)
	}
}

func (w *world) agents(names ...string) {
	for _, n := range names {
		w.script(filepath.Join(w.bin, n), "echo "+n+" 1.2.3")
	}
}

func (w *world) path(rel string) string { return filepath.Join(w.home, rel) }

func (w *world) app(o options, out, errOut *bytes.Buffer) *app {
	env := map[string]string{}
	for k, v := range w.env {
		env[k] = v
	}
	return &app{options: o, env: env, uid: os.Geteuid(), gid: -1, out: out, err: errOut,
		proc: w.t.TempDir(), gitSetup: []string{w.setup}, versionWait: 20 * time.Second, loginWait: 20 * time.Second,
		config: w.path("no-relay.json")}
}

// run runs connect. With answers, it has a terminal, and each string answers one question.
func (w *world) run(o options, answers ...string) (int, string) {
	w.t.Helper()
	var out, errOut bytes.Buffer
	a := w.app(o, &out, &errOut)
	if len(answers) > 0 {
		r, wr, err := os.Pipe()
		if err != nil {
			w.t.Fatal(err)
		}
		defer r.Close()
		wr.WriteString(strings.Join(answers, "\n") + "\n")
		wr.Close()
		a.stdin, a.interactive = r, true
	}
	code := a.run()
	return code, out.String() + errOut.String()
}

// files returns the content, the mode, and the link target of everything in the home folder.
func (w *world) files() map[string]string {
	w.t.Helper()
	out := map[string]string{}
	err := filepath.WalkDir(w.home, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		rel, _ := filepath.Rel(w.home, p)
		st, err := d.Info()
		if err != nil {
			return err
		}
		out[rel] = st.Mode().String() + " "
		switch {
		case st.Mode()&fs.ModeSymlink != 0:
			to, _ := os.Readlink(p)
			out[rel] += to
		case st.Mode().IsRegular():
			out[rel] += read(w.t, p)
		}
		return nil
	})
	if err != nil {
		w.t.Fatal(err)
	}
	return out
}

func (w *world) same(what string, before map[string]string) {
	w.t.Helper()
	now := w.files()
	for k, v := range before {
		if now[k] != v {
			w.t.Errorf("%s: %s was %q, is %q", what, k, v, now[k])
		}
	}
	for k, v := range now {
		if _, ok := before[k]; !ok {
			w.t.Errorf("%s: new %s: %q", what, k, v)
		}
	}
}

func has(t *testing.T, out string, want ...string) {
	t.Helper()
	for _, s := range want {
		if !strings.Contains(out, s) {
			t.Errorf("no %q in:\n%s", s, out)
		}
	}
}

func hasNot(t *testing.T, out string, no ...string) {
	t.Helper()
	for _, s := range no {
		if strings.Contains(out, s) {
			t.Errorf("%q in:\n%s", s, out)
		}
	}
}

var yes = options{yes: true}

func TestConnectAllAndUndo(t *testing.T) {
	w := newWorld(t)
	for _, ag := range agents {
		w.agents(ag.bin)
	}
	// A home folder as people have it, with one file in each hard form.
	write(t, w.path("dotfiles/claude.json"), "{\r\n\t\"model\": \"opus\",\r\n\t\"env\": {\r\n\t\t\"A\": \"b\"\r\n\t}\r\n}")
	os.Mkdir(w.path(".claude"), 0o700)
	if err := os.Symlink("../dotfiles/claude.json", w.path(".claude/settings.json")); err != nil {
		t.Fatal(err)
	}
	write(t, w.path(".codex/config.toml"), "# mine\nmodel = \"x\"\n\n[projects.\"/a b\"]\ntrust_level = \"trusted\"")
	write(t, w.path(".codex/AGENTS.md"), "Be short.")
	write(t, w.path(".bash_profile"), "[ -f ~/.bashrc ] && . ~/.bashrc")
	write(t, w.path(".profile"), "# not read by bash\n")
	write(t, w.path(".gitconfig"), "[user]\n\tname = T\n")
	before := w.files()

	code, out := w.run(options{status: true})
	if code != 1 {
		t.Errorf("status before: %d", code)
	}
	has(t, out, "Claude Code         1.2.3  Not connected")
	w.same("status", before)

	if code, out = w.run(yes); code != 0 {
		t.Fatalf("connect: %d\n%s", code, out)
	}
	sock := w.env["AGENT_SIGN_SOCK"]
	for _, ag := range agents {
		has(t, out, fmt.Sprintf("  %-18s  1.2.3  Connected\n", ag.name))
	}
	has(t, read(t, w.path("dotfiles/claude.json")), "\"A\": \"b\",\r\n\t\t\"SSH_AUTH_SOCK\": \""+sock+"\"\r\n\t}")
	has(t, read(t, w.path(".codex/config.toml")), "trust_level = \"trusted\"\n\n"+codexMarker+"\n"+codexTable+"\nSSH_AUTH_SOCK = \""+sock+"\"\n")
	has(t, read(t, w.path(".codex/AGENTS.md")), "Be short.\n\n"+blockStart+"\n", Instructions)
	has(t, read(t, w.path(".gemini/config/rules/agent-sign.md")), "---\ntrigger: always_on\n", Instructions)
	for _, f := range []string{".claude/rules/agent-sign.md", ".agents/skills/agent-sign/SKILL.md", ".config/agents/skills/agent-sign/SKILL.md", ".copilot/instructions/agent-sign.instructions.md"} {
		has(t, read(t, w.path(f)), Instructions)
	}
	if got := read(t, w.path(".profile")); got != "# not read by bash\n" {
		t.Errorf(".profile: %q", got)
	}
	if st, _ := os.Stat(w.path(".local/state/agent-sign/connect.json")); st == nil || st.Mode().Perm() != 0o600 {
		t.Errorf("connect.json: %v", st)
	}
	if _, err := os.Stat(w.path(".codex/rules")); err == nil {
		t.Error("the sandbox of Codex is open, and nobody agreed")
	}
	if w.phone.asks != 0 {
		t.Error("a test commit with no terminal")
	}

	after := w.files()
	if code, out = w.run(yes); code != 0 {
		t.Errorf("second run: %d\n%s", code, out)
	}
	w.same("second run", after)
	if code, _ = w.run(options{status: true}); code != 0 {
		t.Errorf("status after: %d", code)
	}

	if code, out = w.run(options{undo: true}); code != 0 {
		t.Errorf("undo: %d\n%s", code, out)
	}
	delete(before, ".gitconfig") // git leaves empty sections
	now := w.files()
	for _, k := range []string{".gitconfig", ".local", ".local/state"} { // agent-sign-git-setup makes the folders
		delete(now, k)
		delete(before, k)
	}
	for k := range now {
		if now[k] != before[k] {
			t.Errorf("undo: %s was %q, is %q", k, before[k], now[k])
		}
	}
	if len(now) != len(before) {
		t.Errorf("undo: %d files before, %d after", len(before), len(now))
	}
	has(t, read(t, w.path(".gitconfig")), "name = T")
	hasNot(t, read(t, w.path(".gitconfig")), "agent-sign")
	if _, out = w.run(options{undo: true}); out != "Nothing to undo.\n" {
		t.Errorf("second undo: %q", out)
	}
}

// Each settings.json that stays as it is says why, and a missing or empty one comes back.
func TestClaudeSettings(t *testing.T) {
	for name, c := range map[string]struct {
		text, attention string
		mode            fs.FileMode
	}{
		"empty":        {text: ""},
		"spaces":       {text: "{ }"},
		"invalid":      {text: "{\"env\": {},}", attention: "~/.claude/settings.json is not valid JSON"},
		"a comment":    {text: "// mine\n{}", attention: "is not valid JSON"},
		"a list":       {text: "[]", attention: "is not valid JSON"},
		"env a string": {text: `{"env":"x"}`, attention: `"env" in ~/.claude/settings.json is not an object`},
		"read-only":    {text: "{}", mode: 0o444, attention: "~/.claude/settings.json is read-only. Add this yourself"},
	} {
		t.Run(name, func(t *testing.T) {
			w := newWorld(t)
			w.agents("claude")
			f := w.path(".claude/settings.json")
			write(t, f, c.text)
			if c.mode != 0 {
				os.Chmod(f, c.mode)
			}
			_, out := w.run(yes)
			if c.attention != "" {
				has(t, out, "Needs attention: ", c.attention)
				if got := read(t, f); got != c.text {
					t.Errorf("changed to %q", got)
				}
				return
			}
			has(t, out, "Claude Code  1.2.3  Connected")
			w.run(options{undo: true})
			if got := read(t, f); strings.TrimSpace(got) != strings.ReplaceAll(c.text, " ", "") {
				t.Errorf("undo: %q", got)
			}
		})
	}
}

func TestAnotherSocketInTheSettings(t *testing.T) {
	const text = "{\n  \"env\": {\"SSH_AUTH_SOCK\": \"/run/user/1000/keyring\"}\n}\n"
	w := newWorld(t)
	w.agents("claude")
	f := w.path(".claude/settings.json")
	write(t, f, text)
	_, out := w.run(yes)
	has(t, out, "Needs attention: it uses another SSH_AUTH_SOCK: /run/user/1000/keyring")
	if got := read(t, f); got != text {
		t.Fatalf("--yes replaced it: %q", got)
	}
	// Enter is a no.
	_, out = w.run(options{noTest: true}, "", "")
	has(t, out, "Claude Code uses another SSH_AUTH_SOCK: /run/user/1000/keyring.", "Use Agent Sign in its place? [y/N]")
	if got := read(t, f); got != text {
		t.Fatalf("no answer replaced it: %q", got)
	}
	if code, out := w.run(options{noTest: true}, "y", "y"); code != 0 {
		t.Fatalf("%d\n%s", code, out)
	}
	has(t, read(t, f), w.env["AGENT_SIGN_SOCK"])
	w.run(options{undo: true})
	if got := read(t, f); got != text {
		t.Fatalf("undo: %q", got)
	}
}

func TestEditsBetweenConnectAndUndo(t *testing.T) {
	w := newWorld(t)
	w.agents("claude", "codex", "pi")
	w.run(yes)
	sock := w.env["AGENT_SIGN_SOCK"]
	edit := func(rel, old, new string) {
		t.Helper()
		s := read(t, w.path(rel))
		if !strings.Contains(s, old) {
			t.Fatalf("no %q in %s: %s", old, rel, s)
		}
		write(t, w.path(rel), strings.Replace(s, old, new, 1))
	}
	edit(".claude/settings.json", `"`+sock+`"`, `"`+sock+`", "MINE": "1"`)
	edit(".codex/config.toml", sock+"\"\n", sock+"\"\nMINE = \"1\"\n")
	edit(".codex/AGENTS.md", blockEnd+"\n", blockEnd+"\nMine.\n")
	edit(".profile", "[ -n", "MINE=1\n[ -n")
	edit(".agents/skills/agent-sign/SKILL.md", "# Agent Sign", "# Mine")
	edit(".claude/rules/agent-sign.md", "# Agent Sign", "# Mine")

	if _, out := w.run(yes); strings.Contains(out, "Not connected") {
		t.Errorf("a second run fights the edits:\n%s", out)
	}
	code, out := w.run(options{undo: true})
	if code != 0 {
		t.Errorf("undo: %d", code)
	}
	has(t, out, "SKILL.md  "+differs)
	for rel, want := range map[string]string{
		".codex/config.toml": codexMarker + "\n" + codexTable + "\nMINE = \"1\"\n",
		".codex/AGENTS.md":   "Mine.\n",
		".profile":           "MINE=1\n",
	} {
		if got := read(t, w.path(rel)); got != want {
			t.Errorf("%s: %q", rel, got)
		}
	}
	got := read(t, w.path(".claude/settings.json"))
	has(t, got, `"MINE": "1"`)
	hasNot(t, got, sockName)
	has(t, read(t, w.path(".agents/skills/agent-sign/SKILL.md")), "# Mine")
}

func TestUndoKeepsAnotherValueAndTriesAgain(t *testing.T) {
	w := newWorld(t)
	w.agents("claude", "codex")
	w.run(yes)
	settings, config := w.path(".claude/settings.json"), w.path(".codex/config.toml")
	mine := strings.Replace(read(t, settings), w.env["AGENT_SIGN_SOCK"], "/mine", 1)
	write(t, settings, mine)
	os.Chmod(config, 0o400)
	code, out := w.run(options{undo: true})
	if code != 1 || read(t, settings) != mine {
		t.Errorf("undo: %d, settings %q", code, read(t, settings))
	}
	has(t, out, "~/.claude/settings.json        "+differs, "~/.profile                     Removed", "It is read-only", "Some changes are still there")
	os.Chmod(config, 0o600)
	if code, out = w.run(options{undo: true}); code != 0 {
		t.Errorf("second undo: %d\n%s", code, out)
	}
	if _, err := os.Stat(config); !errors.Is(err, fs.ErrNotExist) {
		t.Error("config.toml is still there")
	}
}

func TestCodexConfig(t *testing.T) {
	for name, c := range map[string]struct {
		text, attention string
	}{
		"in a comment": {text: "# shell_environment_policy.set = {}\n"},
		"dotted":       {"shell_environment_policy.set = { A = \"1\" }\n", "add SSH_AUTH_SOCK = "},
		"inline":       {"shell_environment_policy = { inherit = \"all\" }\n", "add SSH_AUTH_SOCK = "},
		"table":        {"[shell_environment_policy]\ninherit = \"all\"\n", "to shell_environment_policy.set in ~/.codex/config.toml"},
		"no TOML":      {"a = \"\"\"\nopen\n", "~/.codex/config.toml is not valid TOML"},
	} {
		t.Run(name, func(t *testing.T) {
			w := newWorld(t)
			w.agents("codex")
			f := w.path(".codex/config.toml")
			write(t, f, c.text)
			_, out := w.run(yes)
			if c.attention == "" {
				has(t, out, "Codex  1.2.3  Connected")
				w.run(options{undo: true})
			} else {
				has(t, out, "Needs attention: ", c.attention)
			}
			if got := read(t, f); got != c.text {
				t.Errorf("%q", got)
			}
		})
	}
	w := newWorld(t)
	w.agents("codex")
	write(t, w.path(".codex/config.toml"), "shell_environment_policy.set = { SSH_AUTH_SOCK = \""+w.env["AGENT_SIGN_SOCK"]+"\" }\n")
	write(t, w.path(".codex/AGENTS.override.md"), "Mine.\n")
	_, out := w.run(yes)
	has(t, out, "Codex  1.2.3  Connected")
	has(t, read(t, w.path(".codex/AGENTS.override.md")), "Mine.\n\n"+blockStart)
}

func TestShells(t *testing.T) {
	w := newWorld(t)
	sock := w.env["AGENT_SIGN_SOCK"]
	for name, c := range map[string]struct {
		shell string
		env   string // NAME=value
		have  map[string]string
		file  string
		why   string
	}{
		"bash, no file":     {shell: "bash", file: ".profile"},
		"bash, login":       {shell: "bash", have: map[string]string{".bash_login": "", ".profile": ""}, file: ".bash_login"},
		"bash, profile":     {shell: "bash", have: map[string]string{".bash_login": "", ".bash_profile": ""}, file: ".bash_profile"},
		"zsh":               {shell: "zsh", file: ".zprofile"},
		"zsh, ZDOTDIR":      {shell: "zsh", env: "ZDOTDIR=HOME/z", file: "z/.zprofile"},
		"zsh, .zshenv":      {shell: "zsh", have: map[string]string{".zshenv": "export ZDOTDIR=\"$HOME/.config/zsh\"\n"}, file: ".config/zsh/.zprofile"},
		"zsh, hard .zshenv": {shell: "zsh", have: map[string]string{".zshenv": "ZDOTDIR=$(pwd)\n"}, why: "ZDOTDIR"},
		"fish":              {shell: "fish", file: ".config/fish/conf.d/agent-sign.fish"},
		"another shell":     {shell: "nu", why: "in the startup file of nu"},
		"own line":          {shell: "bash", have: map[string]string{".profile": "export SSH_AUTH_SOCK=" + sock + "\n"}},
		"another socket":    {shell: "bash", have: map[string]string{".profile": "export SSH_AUTH_SOCK=/x\n"}, why: "sets another SSH_AUTH_SOCK"},
		"syntax error":      {shell: "bash", have: map[string]string{".profile": "if true; then\n"}, why: "has a syntax error"},
		"open here-doc":     {shell: "bash", have: map[string]string{".profile": "cat <<X\nx\n"}, why: "has a syntax error"},
	} {
		t.Run(name, func(t *testing.T) {
			w := newWorld(t)
			w.env["AGENT_SIGN_SOCK"], w.env["SHELL"], w.env[sockName] = sock, "/bin/"+c.shell, ""
			if k, v, ok := strings.Cut(c.env, "="); ok {
				w.env[k] = strings.Replace(v, "HOME", w.home, 1)
			}
			for f, text := range c.have {
				write(t, w.path(f), text)
			}
			_, out := w.run(yes)
			for f, text := range c.have {
				if f != c.file && read(t, w.path(f)) != text {
					t.Errorf("changed %s", f)
				}
			}
			if c.why != "" {
				has(t, out, "Shell  Needs attention: ", c.why)
				return
			}
			has(t, out, "Shell  Connected")
			if c.file == "" {
				return
			}
			text := read(t, w.path(c.file))
			has(t, text, sock)
			bin, err := exec.LookPath(c.shell)
			if err != nil || c.env != "" {
				return
			}
			// The line works, and it keeps a forwarded agent.
			for set, want := range map[string]string{"": sock, "/forwarded": "/forwarded"} {
				cmd := exec.Command(bin, "-l", "-c", `printf %s "$SSH_AUTH_SOCK"`)
				cmd.Env = []string{"HOME=" + w.home, "PATH=/usr/bin:/bin", sockName + "=" + set}
				got, err := cmd.Output()
				if err != nil || !strings.HasSuffix(string(got), want) {
					t.Errorf("with %q: %q, %v", set, got, err)
				}
			}
		})
	}
}

func TestVersions(t *testing.T) {
	w := newWorld(t)
	w.script(filepath.Join(w.bin, "claude"), "sleep 60 & sleep 60")
	w.script(filepath.Join(w.bin, "codex"), `printf '\033]0;x\007\033[31mcodex\033[0m 3.4.5\n'`)
	w.script(filepath.Join(w.bin, "pi"), `printf '\033[2J\377\000 boo'; exit 3`)
	w.script(w.path(".nvm/versions/node/v9.1.0/bin/opencode"), "echo 1.0.0")
	w.script(w.path(".nvm/versions/node/v22.1.0/bin/opencode"), "echo 2.0.0")
	w.script(w.path(".local/bin/amp"), "[ ! -t 0 ] && echo 7.0.0 >&2")
	var out, errOut bytes.Buffer
	a := w.app(options{status: true}, &out, &errOut)
	a.versionWait = 3 * time.Second
	start := time.Now()
	a.run()
	if d := time.Since(start); d > 15*time.Second {
		t.Errorf("it took %v", d)
	}
	has(t, out.String(), "Claude Code  unknown  Not", "Codex        3.4.5    Not", "OpenCode     2.0.0    Not", "Pi           unknown  Not", "Amp          7.0.0    Not")
	hasNot(t, out.String(), "\x1b", "\x00", "boo", "Not installed")
}

func TestNoAgent(t *testing.T) {
	w := newWorld(t)
	code, out := w.run(options{noTest: true}, "y")
	if code != 0 {
		t.Errorf("exit %d", code)
	}
	has(t, out, "Codex               Not installed", "No coding agent was found.", "Git    Connected")
	for _, d := range []string{".claude", ".codex", ".agents", ".gemini"} {
		if _, err := os.Stat(w.path(d)); err == nil {
			t.Errorf("made %s", d)
		}
	}
}

func TestQuestions(t *testing.T) {
	w := newWorld(t)
	w.agents("claude", "codex")
	write(t, w.path(".claude/settings.json"), `{"sandbox":{"enabled":true}}`)
	before := w.files()
	code, out := w.run(options{})
	if code != 1 {
		t.Errorf("no terminal: %d", code)
	}
	has(t, out, "agent-sign connect --yes")
	w.same("no terminal", before)
	code, out = w.run(options{}, "n")
	if code != 1 {
		t.Errorf("no: %d", code)
	}
	has(t, out, "Connect all? [Y/n/choose]", "Nothing changed.")
	w.same("no", before)

	// Enter connects, and opens no sandbox.
	_, out = w.run(options{noTest: true}, "", "", "")
	has(t, out, "A git hook then runs outside the sandbox too.", "Let git commit -S run outside the sandbox? [y/N]", "Needs attention: its sandbox blocks git commit -S")
	hasNot(t, read(t, w.path(".claude/settings.json")), "excludedCommands")
	rules := w.path(".codex/rules/agent-sign.rules")
	if _, err := os.Stat(rules); err == nil {
		t.Error("enter opened the sandbox of Codex")
	}
	if code, out = w.run(options{yes: true, allow: true}); code != 0 {
		t.Errorf("allowed: %d\n%s", code, out)
	}
	if code, out = w.run(options{status: true}); code != 0 {
		t.Errorf("status when allowed: %d\n%s", code, out)
	}
	has(t, read(t, w.path(".claude/settings.json")), `"excludedCommands":["git commit -S *"]`)
	has(t, read(t, rules), `prefix_rule(pattern = ["git", "commit", "-S"], decision = "allow")`)
	w.run(options{undo: true})
	if got := read(t, w.path(".claude/settings.json")); got != `{"sandbox":{"enabled":true}}` {
		t.Errorf("undo: %q", got)
	}
	if _, err := os.Stat(rules); err == nil {
		t.Error("the rule of Codex is still there")
	}
}

func TestAnotherSigningKey(t *testing.T) {
	const config = "[user]\n\tsigningkey = 0xDEADBEEF\n[commit]\n\tgpgsign = true\n"
	w := newWorld(t)
	write(t, w.path(".gitconfig"), config)
	code, out := w.run(yes)
	if code != 1 || read(t, w.path(".gitconfig")) != config {
		t.Errorf("--yes: %d, %q", code, read(t, w.path(".gitconfig")))
	}
	has(t, out, "Git    Needs attention: it signs with the key 0xDEADBEEF", "agent-sign-git-setup")
	if code, out = w.run(options{noTest: true}, "y", "y"); code != 0 {
		t.Errorf("%d\n%s", code, out)
	}
	has(t, out, "Git signs with the key 0xDEADBEEF now.", "Use Agent Sign in its place? [y/N]", "Git    Connected")
	w.run(options{undo: true})
	has(t, read(t, w.path(".gitconfig")), "signingkey = 0xDEADBEEF")
}

// Git can sign with no key in the config. --yes must keep that too.
func TestAnotherSignerWithNoKey(t *testing.T) {
	for config, name := range map[string]string{
		"[gpg]\n\tformat = ssh\n[gpg \"ssh\"]\n\tdefaultKeyCommand = my-key\n[commit]\n\tgpgsign = true\n": "my-key",
		"[gpg]\n\tformat = x509\n[gpg \"x509\"]\n\tprogram = gitsign\n":                                    "x509",
		"[gpg]\n\tformat = openpgp\n":                      "openpgp",
		"[gpg]\n\tprogram = gpg2\n":                        "gpg2",
		"[tag]\n\tgpgsign = true\n":                        "your GPG key",
		"[gpg]\n\tformat = ssh\n[tag]\n\tgpgsign = true\n": "your SSH key",
	} {
		w := newWorld(t)
		write(t, w.path(".gitconfig"), config)
		if code, out := w.run(yes); code != 1 || read(t, w.path(".gitconfig")) != config {
			t.Errorf("%s: %d, %q\n%s", name, code, read(t, w.path(".gitconfig")), out)
		} else {
			has(t, out, "Git    Needs attention: it signs with "+name)
		}
	}
}

// A work folder can have a key of its own. The check outside of a repo does not see it.
func TestAnotherKeyInSomeFolders(t *testing.T) {
	for _, path := range []string{"~/work.cfg", "work.cfg"} {
		w := newWorld(t)
		config := "[includeIf \"gitdir:~/work/\"]\n\tpath = " + path + "\n"
		write(t, w.path(".gitconfig"), config)
		write(t, w.path("work.cfg"), "[user]\n\temail = me@example.com\n")
		if code, out := w.run(options{status: true}); code != 1 || strings.Contains(out, "some folders") {
			t.Errorf("an include with no key: %d\n%s", code, out)
		}
		write(t, w.path("work.cfg"), "[user]\n\tsigningkey = 0xWORK\n")
		code, out := w.run(yes)
		if code != 1 || read(t, w.path(".gitconfig")) != config {
			t.Errorf("--yes: %d, %q", code, read(t, w.path(".gitconfig")))
		}
		has(t, out, "it signs with another key in some folders (~/work.cfg)")
	}
}

// Claude Code and Codex use the SSH agent of the login. It can hold the keys of the user.
func TestAnotherAgentInTheLogin(t *testing.T) {
	w := newWorld(t)
	w.agents("claude", "codex")
	w.env[sockName] = "/run/user/1000/keyring/ssh"
	w.run(yes)
	missing(t, w.path(".claude/settings.json"))
	missing(t, w.path(".codex/config.toml"))
	missing(t, w.path(".profile"))
	_, out := w.run(options{noTest: true}, "y", "y")
	has(t, out, "Your login uses another SSH agent: /run/user/1000/keyring/ssh.", "Use Agent Sign in its place? [y/N]")
	read(t, w.path(".claude/settings.json"))
	read(t, w.path(".codex/config.toml"))
	// It asks no more.
	_, out = w.run(options{noTest: true}, "", "", "")
	hasNot(t, out, "another SSH agent:")
}

// A login that starts an agent of its own only without a socket. After a "no", and with no question, that agent still starts.
func TestTheAgentOfTheLoginStays(t *testing.T) {
	zsh, _ := exec.LookPath("zsh")
	for _, agent := range []string{"claude", "pi"} {
		for name, run := range map[string]func(w *world) string{
			"no":    func(w *world) string { _, out := w.run(options{noTest: true}, "y", "n"); return out },
			"--yes": func(w *world) string { _, out := w.run(yes); return out },
		} {
			t.Run(agent+" "+name, func(t *testing.T) {
				w := newWorld(t)
				w.agents(agent)
				w.env["SHELL"], w.env[sockName] = "/bin/zsh", "/mine/agent.sock"
				write(t, w.path(".zshrc"), "[ -n \"$SSH_AUTH_SOCK\" ] || export SSH_AUTH_SOCK=/mine/agent.sock\n")
				out := run(w)
				missing(t, w.path(".zprofile"))
				has(t, out, "Your SSH agent stays.")
				if name == "no" {
					has(t, out, "Use Agent Sign in its place? [y/N]")
				}
				if zsh == "" {
					return
				}
				cmd := exec.Command(zsh, "-ilc", `printf %s "$SSH_AUTH_SOCK"`)
				cmd.Env = []string{"HOME=" + w.home, "PATH=/usr/bin:/bin"}
				if got, err := cmd.Output(); err != nil || !strings.HasSuffix(string(got), "/mine/agent.sock") {
					t.Errorf("the next login has %q, %v", got, err)
				}
			})
		}
	}
}

// An included file wins over the settings of the setup, so the setup stops after it wrote them. They go back at once.
func TestAGitSetupThatStopsChangesNothing(t *testing.T) {
	w := newWorld(t)
	config := "[user]\n\tname = Test\n[include]\n\tpath = ~/own.cfg\n"
	write(t, w.path(".gitconfig"), config)
	write(t, w.path("own.cfg"), "[user]\n\tsigningkey = 0xMINE\n")
	_, out := w.run(options{noTest: true}, "y", "y", "y")
	has(t, out, "Cannot set up git: ")
	cmd := exec.Command("git", "config", "--global", "--list")
	cmd.Env = []string{"HOME=" + w.home, "PATH=" + os.Getenv("PATH")}
	got, err := cmd.Output()
	if err != nil || strings.Contains(string(got), "gpg.") || strings.Contains(string(got), "signingkey") {
		t.Errorf("git has %q, %v", got, err)
	}
	w.run(options{undo: true})
	if got := read(t, w.path(".gitconfig")); strings.Contains(got, "gpg") {
		t.Errorf("after the undo: %q", got)
	}
}

// Undo leaves a git setup that was there before connect.
func TestUndoKeepsAnEarlierGitSetup(t *testing.T) {
	w := newWorld(t)
	cmd := exec.Command(w.setup)
	for k, v := range w.env {
		cmd.Env = append(cmd.Env, k+"="+v)
	}
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("%v: %s", err, out)
	}
	before := read(t, w.path(".gitconfig"))
	w.run(yes)
	w.run(options{undo: true})
	if got := read(t, w.path(".gitconfig")); got != before {
		t.Errorf("%q", got)
	}
}

func TestRelayStates(t *testing.T) {
	_, noKey := startPhone(t, "")
	_, otherKey := startPhone(t, "something")
	dead := filepath.Join(filepath.Dir(noKey), "dead.sock")
	l, err := net.ListenUnix("unix", &net.UnixAddr{Name: dead, Net: "unix"})
	if err != nil {
		t.Fatal(err)
	}
	l.SetUnlinkOnClose(false)
	l.Close()
	closed := t.TempDir()
	os.Chmod(closed, 0)
	t.Cleanup(func() { os.Chmod(closed, 0o700) })
	for name, c := range map[string]struct{ sock, want string }{
		"no relay":       {"/nonexistent/agent.sock", "No relay runs here."},
		"stopped":        {dead, "The relay does not run."},
		"no device":      {noKey, "No device is paired."},
		"no git key":     {otherKey, "No paired device has a git key."},
		"no access":      {closed + "/agent.sock", "This user has no access. Run: sudo usermod -aG agent-sign"},
		"no socket":      {"/dev/null", "is not a socket"},
		"quotes in path": {"/a'b", "must be a full path"},
	} {
		t.Run(name, func(t *testing.T) {
			if name == "no access" && os.Geteuid() == 0 {
				t.Skip("root has access to everything")
			}
			w := newWorld(t)
			w.agents("claude")
			w.env["AGENT_SIGN_SOCK"] = c.sock
			before := w.files()
			code, out := w.run(yes)
			if code != 1 {
				t.Errorf("exit %d", code)
			}
			has(t, out, c.want)
			w.same("connect", before)
		})
	}
}

func TestOldProcesses(t *testing.T) {
	w := newWorld(t)
	w.agents("claude", "pi")
	var out, errOut bytes.Buffer
	a := w.app(yes, &out, &errOut)
	a.uid, a.gid = 1000, 986
	if os.Geteuid() != 1000 {
		a.uid = max(os.Geteuid(), 1) // root needs no group
	}
	proc := func(pid int, uid int, groups string, args ...string) {
		dir := filepath.Join(a.proc, fmt.Sprint(pid))
		write(t, dir+"/status", fmt.Sprintf("Name:\tx\nUid:\t%d\t%d\t%d\t%d\nGid:\t5\t5\t5\t5\nGroups:\t%s \n", uid, uid, uid, uid, groups))
		write(t, dir+"/cmdline", strings.Join(args, "\x00")+"\x00")
	}
	proc(10, a.uid, "4 5", "/usr/lib/systemd/systemd", "--user")
	proc(11, a.uid, "4 5", "tmux: server")
	proc(12, a.uid, "4 5", "/x/.t3/t3", "serve")
	proc(13, a.uid, "4 5", "/x/claude/versions/2.1.3", "--print")
	proc(14, a.uid, "4 5", "claude")
	proc(15, a.uid, "4 986", "pi")
	proc(16, a.uid+1, "4 5", "codex")
	proc(17, a.uid, "4 5", "vim", "claude")
	proc(18, a.uid, "4 5")
	a.run()
	has(t, out.String(), "Claude Code  1.2.3  Needs attention: start it again from a new login", "Pi           1.2.3  Connected",
		"  systemd of this user (pid 10): Restart the server.", "  tmux (pid 11): Close its sessions", "  T3 Code (pid 12): Start it", "  Claude Code (pid 13 and 1 more): Start it")
	hasNot(t, out.String(), "Codex", "vim", "(pid 18")
}

func TestForwardedAgentInThisLogin(t *testing.T) {
	w := newWorld(t)
	w.agents("claude", "pi")
	w.env[sockName], w.env["SSH_CONNECTION"] = "/tmp/ssh-x/agent.1", "10.0.0.9 1 10.0.0.1 22"
	_, out := w.run(yes)
	has(t, out, "Claude Code  1.2.3  Connected", "Pi           1.2.3  Needs attention: this login has another SSH_AUTH_SOCK", "Next: log in again")
}

// The real Run, the real agent-sign-git-setup and agent-sign-git, and a phone that approves or denies.
func TestCommit(t *testing.T) {
	for _, tool := range []string{"git", "ssh-add", "ssh-keygen"} {
		if _, err := exec.LookPath(tool); err != nil {
			t.Skip("no " + tool)
		}
	}
	program := buildGitProgram(t)
	for name, c := range map[string]struct {
		deny bool
		code int
		want string
	}{
		"approved": {code: 0, want: "Approved. Your agents can ask now."},
		"denied":   {deny: true, code: 1, want: "No approval."},
	} {
		t.Run(name, func(t *testing.T) {
			w := newWorld(t)
			w.env["AGENT_SIGN_GIT"] = program
			w.env["GIT_DIR"] = "/nonexistent" // a hook of git can start connect
			w.phone.deny = c.deny
			code, out := w.run(options{}, "y")
			if code != c.code || w.phone.asks != 1 {
				t.Errorf("exit %d, %d requests", code, w.phone.asks)
			}
			has(t, out, "Approve the test commit on your phone", c.want)
			if left, _ := filepath.Glob(filepath.Join(w.env["TMPDIR"], "agent-sign-test-*")); len(left) != 0 {
				t.Errorf("left %v", left)
			}
		})
	}
}

// Ctrl-C ends the test at each point, and leaves no folder.
func TestCommitStopped(t *testing.T) {
	w := newWorld(t)
	w.env["AGENT_SIGN_GIT"] = buildGitProgram(t)
	if code, out := w.run(yes); code != 0 {
		t.Fatalf("%d\n%s", code, out)
	}
	t.Setenv("TMPDIR", w.env["TMPDIR"])
	a := w.app(options{}, &bytes.Buffer{}, &bytes.Buffer{})
	a.home, a.sock = w.home, w.env["AGENT_SIGN_SOCK"]
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if err := a.testCommit(ctx); err != errStopped {
		t.Errorf("before git: %v", err)
	}
	asked := make(chan struct{})
	w.phone.mu.Lock()
	w.phone.hang = asked
	w.phone.mu.Unlock()
	ctx, cancel = context.WithCancel(context.Background())
	defer cancel()
	go func() {
		<-asked
		cancel()
	}()
	if err := a.testCommit(ctx); err != errStopped {
		t.Errorf("while it waits: %v", err)
	}
	if left, _ := filepath.Glob(filepath.Join(w.env["TMPDIR"], "agent-sign-test-*")); len(left) != 0 {
		t.Errorf("left %v", left)
	}
}

func TestRun(t *testing.T) {
	w := newWorld(t)
	w.agents("claude")
	run := func(args ...string) (int, string) {
		cmd := exec.Command(os.Args[0], args...)
		cmd.Env = []string{"AGENT_SIGN_CONNECT_AS_MAIN=1", "GORACE=atexit_sleep_ms=0"}
		for k, v := range w.env {
			cmd.Env = append(cmd.Env, k+"="+v)
		}
		out, _ := cmd.CombinedOutput()
		return cmd.ProcessState.ExitCode(), string(out)
	}
	for _, args := range [][]string{{"--nope"}, {"x"}, {"--status", "--undo"}} {
		if code, out := run(args...); code != 2 || !strings.Contains(out, "usage:") {
			t.Errorf("%v: %d %s", args, code, out)
		}
	}
	if code, out := run("--help"); code != 0 || !strings.Contains(out, "--allow-outside-sandbox") {
		t.Errorf("--help: %d %s", code, out)
	}
	code, out := run("--status")
	if code != 1 {
		t.Errorf("--status: %d", code)
	}
	has(t, out, "Relay  Ready", "Claude Code")
	hasNot(t, out, "\x1b")
	if os.Geteuid() == 0 {
		w.env["SUDO_USER"] = "agent"
		if code, out := run("--status"); code != 1 || !strings.Contains(out, "without sudo") {
			t.Errorf("sudo: %d %s", code, out)
		}
	}
}

func TestAgentsAreDifferent(t *testing.T) {
	var bins []string
	for _, ag := range agents {
		if slices.Contains(bins, ag.bin) {
			t.Errorf("two agents with the program %s", ag.bin)
		}
		bins = append(bins, ag.bin)
	}
}
