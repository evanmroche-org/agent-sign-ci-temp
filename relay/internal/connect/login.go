package connect

import (
	"context"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

// loginMark stands before and after the environment, because startup files can print text too.
const loginMark = "agent-sign-login-environment"

// readLogin takes the variables that decide where the agents and their settings are from the login
// shell of the user. agent-sign setup starts connect without them. When the shell gives no answer,
// all stays as it is.
func (a *app) readLogin() {
	shell := a.env["SHELL"]
	if !filepath.IsAbs(shell) {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), a.loginWait)
	defer cancel()
	cmd := exec.CommandContext(ctx, shell, "-ilc", "echo "+loginMark+"; /usr/bin/env -0; echo "+loginMark)
	cmd.Dir = a.home
	cmd.Env = a.environ(InSetup)
	out := limited{max: 1 << 20}
	cmd.Stdout = &out
	// A session of its own: a startup file finds no terminal to ask, and one kill ends its children too.
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	cmd.Cancel = func() error { return syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL) }
	cmd.WaitDelay = time.Second
	cmd.Run() // the marks tell whether it worked
	_, rest, ok := strings.Cut(string(out.b), loginMark+"\n")
	list, _, end := strings.Cut(rest, "\x00"+loginMark)
	if !ok || !end {
		return
	}
	login := map[string]string{}
	for kv := range strings.SplitSeq(list, "\x00") {
		k, v, _ := strings.Cut(kv, "=")
		login[k] = v
	}
	for _, k := range []string{"PATH", "CLAUDE_CONFIG_DIR", "CODEX_HOME", "ZDOTDIR", sockName} {
		if v := login[k]; v != "" {
			a.env[k] = v
		} else if k != "PATH" {
			delete(a.env, k)
		}
	}
}
