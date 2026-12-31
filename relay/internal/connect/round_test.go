package connect

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"strings"
	"syscall"
	"testing"
	"time"

	sshagent "golang.org/x/crypto/ssh/agent"
)

// inSetup is a user as agent-sign setup starts connect: no SSH_AUTH_SOCK, and a short PATH.
func inSetup(t *testing.T) *world {
	w := newWorld(t)
	w.env[InSetup] = "1"
	delete(w.env, sockName)
	return w
}

func missing(t *testing.T, path string) {
	t.Helper()
	if _, err := os.Lstat(path); !errors.Is(err, fs.ErrNotExist) {
		t.Errorf("%s is there: %v", path, err)
	}
}

func TestInSetup(t *testing.T) {
	w := inSetup(t)
	w.env["AGENT_SIGN_GIT"] = buildGitProgram(t)
	w.agents("claude", "codex", "pi")
	write(t, w.path(".claude/settings.json"), `{"sandbox":{"enabled":true}}`)
	const last = "The sandbox of Claude Code blocks git commit -S. To allow it: agent-sign connect --allow-outside-sandbox\n"
	// Each answer is a yes, so a question about the sandbox would open it.
	code, out := w.run(options{}, "y", "y", "y")
	if code != 0 || w.phone.asks != 1 {
		t.Errorf("exit %d, %d requests", code, w.phone.asks)
	}
	has(t, out, "Found: Claude Code, Codex, Pi\nConnect all? [Y/n/choose]")
	hasNot(t, out, "[y/N]", "Not connected", "Next:", "To try again", "outside the sandbox too")
	has(t, out, "Git    Connected", "its sandbox blocks git commit -S\n", "Approved.")
	if strings.Count(out, "Agents\n") != 1 || !strings.HasPrefix(out, "Found: ") || !strings.HasSuffix(out, "\n\n"+last) {
		t.Errorf("one table, and the line at the end:\n%s", out)
	}
	hasNot(t, read(t, w.path(".claude/settings.json")), "excludedCommands")
	missing(t, w.path(".codex/rules"))

	// Once more, with a no from the phone.
	w.phone.deny = true
	if code, out = w.run(options{}, "y"); code != 1 || !strings.HasSuffix(out, last) {
		t.Errorf("denied: %d\n%s", code, out)
	}
	has(t, out, "No approval.", "Agents\n")
	hasNot(t, out, "To try again")

	write(t, w.path(".claude/settings.json"), "{}")
	if code, out = w.run(options{noTest: true}, "y"); code != 0 || strings.Contains(out, "sandbox") {
		t.Errorf("no sandbox: %d\n%s", code, out)
	}
	// A direct run keeps its questions.
	w.run(options{undo: true})
	delete(w.env, InSetup)
	_, out = w.run(options{noTest: true}, "y", "n")
	has(t, out, "Connect all? [Y/n/choose]", "Let git commit -S run outside the sandbox? [y/N]", "Next:")
}

func TestInSetupAsksBeforeItReplaces(t *testing.T) {
	w := inSetup(t)
	w.agents("claude")
	const settings, config = `{"env":{"SSH_AUTH_SOCK":"/mine"}}`, "[user]\n\tsigningkey = 0xDEADBEEF\n"
	write(t, w.path(".claude/settings.json"), settings)
	write(t, w.path(".gitconfig"), config)
	_, out := w.run(options{noTest: true}, "", "", "") // Enter is a no to the last two
	has(t, out, "Claude Code uses another SSH_AUTH_SOCK: /mine.", "Git signs with the key 0xDEADBEEF now.")
	if n := strings.Count(out, "Use Agent Sign in its place? [y/N]"); n != 2 {
		t.Errorf("%d questions", n)
	}
	if read(t, w.path(".claude/settings.json")) != settings || read(t, w.path(".gitconfig")) != config {
		t.Error("Enter replaced a value")
	}
	if code, out := w.run(options{noTest: true}, "y", "y", "y"); code != 0 {
		t.Errorf("%d\n%s", code, out)
	}
	has(t, read(t, w.path(".gitconfig")), "git-setup.pub")
}

func TestInSetupWithNoRelay(t *testing.T) {
	w := inSetup(t)
	_, w.env["AGENT_SIGN_SOCK"] = startPhone(t, "")
	if code, out := w.run(options{}, "y"); code != 1 || out != "No device is paired. Pair one with: sudo agent-sign pair\n" {
		t.Errorf("%d %q", code, out)
	}
}

// setup gives a short PATH. The startup files know where the agents and their settings are.
func TestInSetupReadsTheLoginShell(t *testing.T) {
	w := inSetup(t)
	w.script(w.path("tools/claude"), "echo 1.2.3")
	w.script(w.path("tools/codex"), "echo 1.2.3")
	write(t, w.path(".profile"), "echo Welcome\nPATH=$HOME/tools:$PATH\nexport CLAUDE_CONFIG_DIR=$HOME/c CODEX_HOME=$HOME/x\nif [ -t 0 ]; then echo a terminal >&2; fi\n. ~/.bashrc\n")
	write(t, w.path(".bashrc"), "case $- in *i*) export ZDOTDIR=$HOME/z;; esac\n")
	write(t, w.path(".bash_logout"), "echo bye\n")
	var out, errOut bytes.Buffer
	a := w.app(yes, &out, &errOut)
	if code := a.run(); code != 0 {
		t.Errorf("%d\n%s%s", code, &out, &errOut)
	}
	has(t, out.String(), "Claude Code  1.2.3  Connected", "Codex        1.2.3  Connected")
	hasNot(t, out.String(), "Welcome")
	for _, f := range []string{"c/settings.json", "x/config.toml"} {
		read(t, w.path(f))
	}
	missing(t, w.path(".claude"))
	if a.env["ZDOTDIR"] != w.path("z") {
		t.Errorf("ZDOTDIR %q", a.env["ZDOTDIR"])
	}

	// SSH_AUTH_SOCK of the login counts for the agents that take it from there.
	write(t, w.path(".bashrc"), "export SSH_AUTH_SOCK=/keyring\n")
	w.agents("pi")
	_, text := w.run(yes)
	has(t, text, "Needs attention: this login has another SSH_AUTH_SOCK")

	// A direct run has the environment of its own login.
	delete(w.env, InSetup)
	_, text = w.run(options{status: true})
	hasNot(t, text, "Claude Code")
}

func TestLoginShellThatFails(t *testing.T) {
	for name, body := range map[string]string{
		"hangs":    "sleep 60",
		"exits":    "exit 1",
		"no end":   "echo " + loginMark + "; printf 'PATH=/x\\0'",
		"no shell": "",
	} {
		t.Run(name, func(t *testing.T) {
			w := inSetup(t)
			w.agents("claude")
			w.env["SHELL"] = w.path("bash")
			if body != "" {
				w.script(w.env["SHELL"], body)
			}
			var out, errOut bytes.Buffer
			a := w.app(yes, &out, &errOut)
			a.loginWait = time.Second
			start := time.Now()
			if code := a.run(); code != 0 {
				t.Errorf("%d\n%s%s", code, &out, &errOut)
			}
			if d := time.Since(start); d > 15*time.Second {
				t.Errorf("it took %v", d)
			}
			has(t, out.String(), "Claude Code  1.2.3  Connected")
		})
	}
}

func TestNewKeyAfterASecondPairing(t *testing.T) {
	w := newWorld(t)
	w.agents("claude")
	if code, out := w.run(yes); code != 0 {
		t.Fatalf("%d\n%s", code, out)
	}
	keyFile := w.path(".local/state/agent-sign/git-setup.pub")
	old := read(t, keyFile)
	k, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	w.phone.RemoveAll()
	if err := w.phone.Add(sshagent.AddedKey{PrivateKey: k, Comment: "iphone-agent-sign-git"}); err != nil {
		t.Fatal(err)
	}
	code, out := w.run(options{status: true})
	if code != 1 {
		t.Errorf("status: %d", code)
	}
	has(t, out, "Git    Needs attention: Git uses an old key. Run: agent-sign connect\n", "Needs attention: git uses an old key")
	if code, out = w.run(options{noTest: true}, "y"); code != 0 {
		t.Errorf("repair: %d\n%s", code, out)
	}
	has(t, out, "Connect? [Y/n]", "Git    Connected")
	list, _ := w.phone.List()
	if now := read(t, keyFile); now == old || strings.TrimSpace(now) != list[0].String() {
		t.Errorf("the key file has %q", now)
	}
	if code, _ = w.run(options{status: true}); code != 0 {
		t.Errorf("status after: %d", code)
	}
	os.Remove(keyFile)
	if code, _ = w.run(options{status: true}); code != 1 {
		t.Errorf("status with no key file: %d", code)
	}
}

func TestCodexThatNeverAsks(t *testing.T) {
	const never = "approval_policy = \"never\"\n"
	for text, blocked := range map[string]bool{
		"":    false,
		never: true,
		"approval_policy = 'never' # quiet\nsandbox_mode = \"workspace-write\"\n":               true,
		never + "sandbox_mode = \"danger-full-access\"\n":                                       false,
		never + "[profiles.x]\nsandbox_mode = \"danger-full-access\"\n":                         true,
		never + "profile = \"x\"\n[profiles.x]\nsandbox_mode = \"danger-full-access\"\n":        false,
		"approval_policy = \"on-request\"\n[profiles.x]\napproval_policy = \"never\"\n":         false,
		"approval_policy = \"on-request\"\n":                                                    false,
		"developer_instructions = \"\"\"\napproval_policy = \"never\"\n\"\"\"\nmodel = \"x\"\n": false,
	} {
		w := newWorld(t)
		w.agents("codex")
		write(t, w.path(".codex/config.toml"), text)
		w.run(yes)
		code, out := w.run(options{status: true})
		if want := map[bool]int{true: 1}[blocked]; code != want {
			t.Errorf("%q: %d\n%s", text, code, out)
		}
		if !blocked {
			has(t, out, "Codex  1.2.3  Connected")
			continue
		}
		has(t, out, "Codex  1.2.3  Needs attention: its sandbox blocks git commit -S. To allow it: agent-sign connect --allow-outside-sandbox")
		if code, out = w.run(options{yes: true, allow: true}); code != 0 {
			t.Errorf("allowed: %d\n%s", code, out)
		}
		has(t, out, "Codex  1.2.3  Connected")
		// The user took the rule out of our file.
		write(t, w.path(".codex/rules/agent-sign.rules"), "# mine\n")
		if code, _ = w.run(options{status: true}); code != 1 {
			t.Errorf("no rule: %d", code)
		}
	}
}

func TestInSetupTwoSandboxes(t *testing.T) {
	w := inSetup(t)
	w.agents("claude", "codex")
	write(t, w.path(".claude/settings.json"), `{"sandbox":{"enabled":true}}`)
	write(t, w.path(".codex/config.toml"), "approval_policy = \"never\"\n")
	if _, out := w.run(yes); !strings.HasSuffix(out, "\n\nThe sandboxes of Claude Code and Codex block git commit -S. "+allowSandbox+"\n") {
		t.Error(out)
	}
}

func TestStatusWithOldPrograms(t *testing.T) {
	w := newWorld(t)
	w.run(yes)
	for groups, want := range map[string]int{"4 5": 1, "4 986": 0} {
		var out, errOut bytes.Buffer
		a := w.app(options{status: true}, &out, &errOut)
		a.uid, a.gid = max(os.Geteuid(), 1), 986
		// An agent, so that only the old program decides the result.
		w.agents("claude")
		write(t, a.proc+"/11/status", fmt.Sprintf("Uid:\t%d\t%d\nGid:\t5\t5\nGroups:\t%s \n", a.uid, a.uid, groups))
		write(t, a.proc+"/11/cmdline", "tmux: server\x00")
		w.run(yes)
		if code := a.run(); code != want {
			t.Errorf("%s: %d\n%s", groups, code, &out)
		}
	}
}

func TestStoppedRelayWithSettings(t *testing.T) {
	w := newWorld(t)
	w.env["AGENT_SIGN_SOCK"] = "/nonexistent/agent.sock"
	write(t, w.path("no-relay.json"), "{}")
	_, out := w.run(yes)
	has(t, out, "The relay does not run. Start it: sudo systemctl start agent-sign")
	hasNot(t, out, "Install it")
}

func TestCodexSocketInAnotherTable(t *testing.T) {
	sock := "/run/x.sock"
	line := `SSH_AUTH_SOCK = "` + sock + `"`
	for text, want := range map[string]bool{
		"shell_environment_policy.inherit = \"all\"\n[mcp_servers.a.env]\n" + line + "\n": false,
		"[shell_environment_policy]\n" + line + "\n":                                      false,
		"[shell_environment_policy]\ninherit = \"all\"\n[a]\nset = { " + line + " }\n":    false,
		"[shell_environment_policy.set]\n# " + line + "\nA = \"1\"\n":                     false,
		"[shell_environment_policy.set]\nMY_" + line + "\n":                               false,
		"[ shell_environment_policy . \"set\" ] # x\nA = \"[\"\n" + line + " # mine\n":    true,
		"[shell_environment_policy]\nset = { A = \"1\", " + line + " }\n":                 true,
		"[shell_environment_policy]\nset." + line + "\n":                                  true,
		"shell_environment_policy = { inherit = \"all\", set = { " + line + " } }\n[a]\n": true,
		"shell_environment_policy = { set = { A = \"1\" }, other = { " + line + " } }\n":  false,
		bom + "shell_environment_policy.set.SSH_AUTH_SOCK = '" + sock + "'\n":             true,
	} {
		if got := codexHasSock([]byte(text), sock); got != want {
			t.Errorf("%v for:\n%s", got, text)
		}
	}
	w := newWorld(t)
	w.agents("codex")
	write(t, w.path(".codex/config.toml"), "shell_environment_policy.inherit = \"all\"\n[mcp_servers.a.env]\nSSH_AUTH_SOCK = \""+w.env["AGENT_SIGN_SOCK"]+"\"\n")
	_, out := w.run(yes)
	has(t, out, "Codex  1.2.3  Needs attention: add SSH_AUTH_SOCK = ")
}

func TestByteOrderMark(t *testing.T) {
	w := newWorld(t)
	w.agents("claude", "codex")
	write(t, w.path(".claude/settings.json"), bom+"{}")
	write(t, w.path(".codex/config.toml"), bom+"[a]\nb = 1\n")
	_, out := w.run(yes)
	has(t, out, "~/.claude/settings.json starts with a byte order mark (BOM). Save it as UTF-8 without BOM", "Codex        1.2.3  Connected")
	if got := read(t, w.path(".claude/settings.json")); got != bom+"{}" {
		t.Errorf("%q", got)
	}
}

// The line must run also when the startup file ends early.
func TestStartupFileThatEndsEarly(t *testing.T) {
	const ours = "\n[ -n \"${SSH_AUTH_SOCK-}\" ]"
	for name, c := range map[string]struct{ before, after string }{
		"exec":              {"A=1\n", "exec env\n"},
		"exec first":        {"", "exec env"},
		"exec in braces":    {"A=1\n", "{ exec env; }\n"},
		"exec with a value": {"A=1\n", "B=2 exec env\n"},
		"exit":              {"A=1\n\n", "exit 0\nB=1\n"},
		"after and":         {"A=1\n", "[ -n \"$HOME\" ] && exec env\n"},
		"in an if":          {"A=1\n", "if true; then\n  B=1\n  exec env\nfi\n"},
		"two lines":         {"A=1\n", "true \\\n  && exec env\n"},
		"the first of two":  {"A=1\n", "[ -z \"$HOME\" ] && exit\nexec env\n"},
		"only redirections": {"exec 3>&1\nexec 2>/dev/null\nexec >&3\n# exit\n", ""},
		"in a function":     {"die() {\n  echo \"$1\"\n  exit 1\n}\nbye() { true; exit 1; }\n", ""},
	} {
		t.Run(name, func(t *testing.T) {
			w := newWorld(t)
			f := w.path(".profile")
			write(t, f, c.before+c.after)
			if code, out := w.run(yes); code != 0 {
				t.Fatalf("%d\n%s", code, out)
			}
			got := read(t, f)
			if !strings.HasPrefix(got, c.before+ours) || !strings.HasSuffix(got, "# agent-sign connect\n"+c.after) {
				t.Errorf("%q", got)
			}
			cmd := exec.Command("/bin/bash", "-l", "-c", "env")
			cmd.Env = []string{"HOME=" + w.home, "PATH=/usr/bin:/bin"}
			if out, _ := cmd.CombinedOutput(); name != "exit" && !strings.Contains(string(out), sockName+"="+w.env["AGENT_SIGN_SOCK"]) {
				t.Errorf("a login has no socket: %s", out)
			}
			w.run(yes)
			if again := read(t, f); again != got {
				t.Errorf("second run: %q", again)
			}
			w.run(options{undo: true})
			if got := read(t, f); got != c.before+c.after {
				t.Errorf("undo: %q", got)
			}
		})
	}
}

func TestUndoLeavesNothing(t *testing.T) {
	w := newWorld(t)
	for _, ag := range agents {
		w.agents(ag.bin)
	}
	before := w.files()
	if code, out := w.run(options{yes: true, allow: true}); code != 0 {
		t.Fatalf("%d\n%s", code, out)
	}
	w.run(yes)
	if code, out := w.run(options{undo: true}); code != 0 {
		t.Errorf("%d\n%s", code, out)
	}
	w.same("undo", before)

	// What the user put there stays.
	w.run(yes)
	write(t, w.path(".gitconfig"), read(t, w.path(".gitconfig"))+"[user]\n\tname = T\n")
	write(t, w.path(".local/state/mine"), "x")
	w.run(options{undo: true})
	has(t, read(t, w.path(".gitconfig")), "name = T")
	read(t, w.path(".local/state/mine"))
	missing(t, w.path(".local/state/agent-sign"))
}

// An empty file of the user is not ours to remove.
func TestUndoKeepsTheGitConfigOfTheUser(t *testing.T) {
	w := newWorld(t)
	write(t, w.path(".gitconfig"), "")
	w.run(yes)
	w.run(options{undo: true})
	read(t, w.path(".gitconfig"))
}

func TestYesOnATerminal(t *testing.T) {
	w := newWorld(t)
	w.agents("claude", "codex")
	const settings, config = `{"sandbox":{"enabled":true}}`, "[user]\n\tsigningkey = 0xDEADBEEF\n"
	write(t, w.path(".claude/settings.json"), settings)
	write(t, w.path(".gitconfig"), config)
	code, out := w.run(yes, "y", "y", "y", "y")
	if code != 1 || read(t, w.path(".gitconfig")) != config {
		t.Errorf("%d, %q", code, read(t, w.path(".gitconfig")))
	}
	hasNot(t, out, "[y/N]", "[Y/n]")
	hasNot(t, read(t, w.path(".claude/settings.json")), "excludedCommands")
	missing(t, w.path(".codex/rules"))
}

func TestSudoIsRefused(t *testing.T) {
	w := newWorld(t)
	before := w.files()
	var out, errOut bytes.Buffer
	a := w.app(yes, &out, &errOut)
	a.uid = 0
	a.env["SUDO_USER"] = "agent"
	if code := a.run(); code != 1 || errOut.String() != "Run this without sudo, as the user of your agents: agent-sign connect\n" {
		t.Errorf("%d %q", code, errOut.String())
	}
	w.same("sudo", before)
}

func TestCodexOverrideFile(t *testing.T) {
	for text, file := range map[string]string{"Mine.\n": "AGENTS.override.md", " \n": "AGENTS.md"} {
		w := newWorld(t)
		w.agents("codex")
		write(t, w.path(".codex/AGENTS.override.md"), text)
		write(t, w.path(".codex/AGENTS.md"), "Other.\n")
		before := w.files()
		w.run(yes)
		for _, f := range []string{"AGENTS.override.md", "AGENTS.md"} {
			if got := strings.Contains(read(t, w.path(".codex/"+f)), Instructions); got != (f == file) {
				t.Errorf("%q: our text in %s: %v", text, f, got)
			}
		}
		w.run(options{undo: true})
		w.same("undo", before)
	}
}

func TestUnknownZdotdir(t *testing.T) {
	for _, text := range []string{"ZDOTDIR=$(pwd)\n", "export ZDOTDIR=\"$MY_DIR/zsh\"\n", "ZDOTDIR=zsh\n", "x=1; ZDOTDIR=/x\n"} {
		w := newWorld(t)
		w.env["SHELL"] = "/bin/zsh"
		write(t, w.path(".zshenv"), text)
		code, out := w.run(yes)
		if code != 0 {
			t.Errorf("%q: %d", text, code)
		}
		has(t, out, "Shell  Needs attention: ~/.zshenv sets ZDOTDIR.")
		missing(t, w.path(".zprofile"))
	}
}

// A hook of the user must not run in the test commit.
func TestNoHooksInTheTestCommit(t *testing.T) {
	w := newWorld(t)
	w.env["AGENT_SIGN_GIT"] = buildGitProgram(t)
	for _, h := range []string{"pre-commit", "commit-msg", "post-commit"} {
		w.script(w.path("hooks/"+h), "echo "+h+" >> '"+w.path("ran")+"'")
		w.script(w.path("template/hooks/"+h), "echo template >> '"+w.path("ran")+"'")
	}
	for _, line := range []string{"hooksPath = " + w.path("hooks"), "\n[init]\n\ttemplateDir = " + w.path("template")} {
		write(t, w.path(".gitconfig"), "[core]\n\t"+line+"\n")
		if code, out := w.run(options{}, "y"); code != 0 {
			t.Errorf("%d\n%s", code, out)
		}
		missing(t, w.path("ran"))
		w.run(options{undo: true})
	}
}

// agent-sign setup sees a Ctrl-C in connect only in the exit status.
func TestStoppedTestCommitGives130(t *testing.T) {
	w := inSetup(t)
	w.env["AGENT_SIGN_GIT"] = buildGitProgram(t)
	asked := make(chan struct{})
	w.phone.hang = asked
	// runTest catches the signal before it starts git, so it does not end the tests.
	go func() {
		<-asked
		syscall.Kill(os.Getpid(), syscall.SIGINT)
	}()
	code, out := w.run(options{}, "y")
	if code != 130 {
		t.Errorf("exit %d", code)
	}
	has(t, out, "The test stopped.\n")
}
