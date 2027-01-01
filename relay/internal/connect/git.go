package connect

import (
	"bytes"
	"context"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"time"
)

// gitState is what git does for "git commit -S" of this user.
type gitState struct {
	missing bool   // no git here
	ours    bool   // it signs through Agent Sign
	stale   bool   // ours, but the relay does not list the key now
	other   string // it signs with something else
}

// noRepo are the variables that point git at another repo.
var noRepo = []string{"GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY", "GIT_COMMON_DIR", "GIT_NAMESPACE", "GIT_PREFIX", "GIT_TEMPLATE_DIR"}

func (a *app) gitPath() string {
	return lookIn(append(filepath.SplitList(a.env["PATH"]), "/usr/bin", "/usr/local/bin"), "git")
}

// git runs git in dir and returns its two outputs.
func (a *app) git(ctx context.Context, dir string, env []string, args ...string) (stdout, stderr string, err error) {
	cmd := exec.CommandContext(ctx, a.gitPath(), args...)
	cmd.Dir = dir
	cmd.Env = append(append(a.environ(noRepo...), "GIT_TERMINAL_PROMPT=0"), env...)
	var o, e limited
	cmd.Stdout, cmd.Stderr = &o, &e
	// A session of its own: Ctrl-C reaches git only through ctx, and then ends its children too.
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	cmd.Cancel = func() error { return syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL) }
	cmd.WaitDelay = time.Second
	err = cmd.Run()
	return string(o.b), string(e.b), err
}

// gitConfig returns the value that counts outside a repo, with the included files.
func (a *app) gitConfig(args ...string) string {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	out, _, err := a.git(ctx, "/", nil, append([]string{"config"}, args...)...)
	if err != nil {
		return ""
	}
	return strings.TrimSpace(out)
}

// checkGit knows the values of agent-sign-git-setup.
func (a *app) checkGit(relay relayState) gitState {
	if a.gitPath() == "" {
		return gitState{missing: true}
	}
	key, prog, format := a.gitConfig("--get", "user.signingkey"), a.gitConfig("--get", "gpg.ssh.program"), a.gitConfig("--get", "gpg.format")
	ourKey := key == a.in(".local/state/agent-sign/git-setup.pub") || strings.HasPrefix(key, "key::") && strings.HasSuffix(key, " iphone-agent-sign-git")
	ourProg := filepath.Base(prog) == "agent-sign-git"
	switch {
	case ourKey && ourProg && format == "ssh":
		return gitState{ours: true, stale: relay.ready && !slices.Contains(relay.keys, a.publicKey(key))}
	case key != "" && !ourKey:
		return gitState{other: "the key " + clean(key, 60)}
	case prog != "" && !ourProg:
		return gitState{other: clean(prog, 60)}
	case format != "" && format != "ssh":
		return gitState{other: clean(format, 60)}
	}
	// Signing works with no key in the config too: git can ask a program for it.
	for _, k := range []string{"gpg.ssh.defaultKeyCommand", "gpg.program", "gpg.openpgp.program", "gpg.x509.program"} {
		if v := a.gitConfig("--get", k); v != "" && !ourKey {
			return gitState{other: clean(v, 60)}
		}
	}
	for _, k := range []string{"commit.gpgsign", "tag.gpgsign"} {
		if key == "" && a.gitConfig("--type=bool", "--get", k) == "true" {
			if format == "ssh" {
				return gitState{other: "your SSH key"}
			}
			return gitState{other: "your GPG key"}
		}
	}
	if path := a.signsInSomeFolders(); path != "" {
		return gitState{other: "another key in some folders (" + a.short(path) + ")"}
	}
	return gitState{}
}

// signsInSomeFolders returns a file of an includeIf that has settings for signing. They count only in
// some repos, so the other checks do not see them. Our settings could break them there.
func (a *app) signsInSomeFolders() string {
	// For each include: "file:<config>", NUL, "<name>\n<path>", NUL.
	parts := strings.Split(a.gitConfig("-z", "--show-origin", "--get-regexp", `^includeif\..*\.path$`), "\x00")
	for i := 0; i+1 < len(parts); i += 2 {
		from := strings.TrimPrefix(parts[i], "file:")
		_, path, _ := strings.Cut(parts[i+1], "\n")
		if rest, ok := strings.CutPrefix(path, "~/"); ok {
			path = a.in(rest)
		} else if !filepath.IsAbs(path) {
			path = filepath.Join(filepath.Dir(from), path)
		}
		if a.gitConfig("--file", path, "--includes", "--get-regexp", `^(user\.signingkey|gpg\..*|commit\.gpgsign|tag\.gpgsign)$`) != "" {
			return path
		}
	}
	return ""
}

// publicKey returns the base64 part of the signing key: from its file, or from the setting itself.
func (a *app) publicKey(setting string) string {
	line, inline := strings.CutPrefix(setting, "key::")
	if !inline {
		b, _, _ := readFile(setting)
		line = string(b)
	}
	if f := strings.Fields(line); len(f) > 1 {
		return f[1]
	}
	return ""
}

// removeGitFile removes the ~/.gitconfig that connect made, when no setting is left in it. Git
// leaves the names of empty sections.
func (a *app) removeGitFile() {
	path := a.in(".gitconfig")
	b, exists, err := readFile(path)
	if err != nil || !exists {
		return
	}
	for line := range strings.Lines(string(b)) {
		if line = strings.TrimSpace(line); line != "" && !(line[0] == '[' && line[len(line)-1] == ']') {
			return
		}
	}
	os.Remove(path)
}

// setupGit runs agent-sign-git-setup. It saves the old settings itself.
func (a *app) setupGit(args ...string) error {
	script := ""
	for _, p := range a.gitSetup {
		if st, err := os.Stat(p); err == nil && st.Mode().IsRegular() {
			script = p
			break
		}
	}
	if script == "" {
		return errors.New("agent-sign-git-setup is missing. Install the relay again")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, script, args...)
	cmd.Dir = "/"
	cmd.Env = append(a.environ(noRepo...), "AGENT_SIGN_SOCK="+a.sock)
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	var out limited
	cmd.Stdout, cmd.Stderr = &out, &out
	cmd.WaitDelay = time.Second
	if err := cmd.Run(); err != nil {
		return errors.New(clean(string(out.b)+" "+err.Error(), 300))
	}
	return nil
}

var (
	errNoApproval = errors.New("no approval")
	errStopped    = errors.New("stopped")
)

// testCommit makes one signed commit in a repo that goes away again.
func (a *app) testCommit(ctx context.Context) error {
	dir, err := os.MkdirTemp("", "agent-sign-test-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(dir)
	ctx, cancel := context.WithTimeout(ctx, 100*time.Second)
	defer cancel()
	if _, e, err := a.git(ctx, dir, nil, "init", "-q", "--template="); ctx.Err() == context.Canceled {
		return errStopped
	} else if err != nil {
		return errors.New(lastLine(e, err))
	}
	_, e, err := a.git(ctx, dir, []string{sockName + "=" + a.sock},
		"-c", "user.name=Agent Sign", "-c", "user.email=agent@example.com", "-c", "core.hooksPath=/dev/null",
		"commit", "-q", "--allow-empty", "-S", "-m", "Test from Agent Sign")
	switch {
	case ctx.Err() == context.Canceled:
		return errStopped
	case err != nil && (strings.Contains(e, "refused operation") || strings.Contains(e, "not approved") || ctx.Err() != nil):
		return errNoApproval
	case err != nil:
		return errors.New(lastLine(e, err))
	}
	commit, _, err := a.git(ctx, dir, nil, "cat-file", "commit", "HEAD")
	if err != nil || !bytes.Contains([]byte(commit), []byte("\ngpgsig")) {
		return errors.New("git made a commit with no signature")
	}
	return nil
}

// lastLine returns the message of our own program, else the last line, else err.
func lastLine(out string, err error) string {
	last := ""
	for line := range strings.Lines(out) {
		line = strings.TrimPrefix(clean(line, 300), "error: ")
		if strings.HasPrefix(line, "agent-sign-git:") {
			return line
		}
		if line != "" {
			last = line
		}
	}
	if last == "" {
		return err.Error()
	}
	return last
}
