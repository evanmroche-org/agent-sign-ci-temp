package connect

import (
	"cmp"
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
)

// An agent is a coding agent that connect knows.
type agent struct {
	name, bin string
	// shell says that the agent takes SSH_AUTH_SOCK only from the shell that starts it.
	shell bool
	plans func(*app) []plan
}

var agents = []agent{
	{"Claude Code", "claude", false, func(a *app) []plan { return []plan{a.claudeEnv(), a.claudeRule()} }},
	{"Codex", "codex", false, func(a *app) []plan { return []plan{a.codexEnv(), a.codexText()} }},
	{"Grok Build", "grok", true, sharedSkill},
	{"Cursor", "cursor-agent", true, sharedSkill},
	{"OpenCode", "opencode", true, sharedSkill},
	{"Pi", "pi", true, sharedSkill},
	{"Amp", "amp", true, func(a *app) []plan {
		return []plan{a.ownFile(a.in(".config/agents/skills/agent-sign/SKILL.md"), skill)}
	}},
	{"GitHub Copilot CLI", "copilot", true, func(a *app) []plan {
		return []plan{a.ownFile(a.in(".copilot/instructions/agent-sign.instructions.md"), "---\napplyTo: \"**\"\n---\n\n"+rule)}
	}},
	// Antigravity drops a rule that has no trigger, with no message.
	{"Antigravity", "agy", true, func(a *app) []plan {
		return []plan{a.ownFile(a.in(".gemini/config/rules/agent-sign.md"), "---\ntrigger: always_on\ndescription: \""+about+"\"\n---\n\n"+rule)}
	}},
}

func sharedSkill(a *app) []plan {
	return []plan{a.ownFile(a.in(".agents/skills/agent-sign/SKILL.md"), skill)}
}

// Instructions is the block "What to tell your agent" of docs/agents.md. A test compares the two.
const Instructions = "- Sign commits with `git commit -S -m \"<message>\"`. Run it as a command of its own, with no `cd` or `&&`.\n" +
	"- `ssh` and `git commit -S` wait up to 60 seconds for a person to approve. Wait until the command ends.\n" +
	"- A denial is an answer. After a denial or no answer, stop and tell me. Do not try again in a loop.\n" +
	"- Do not turn signing off. Do not change SSH_AUTH_SOCK or the git signing settings.\n"

const (
	about = "How to sign git commits and use ssh through Agent Sign. Read it before git commit or ssh."
	rule  = "# Agent Sign\n\n" + Instructions
	skill = "---\nname: agent-sign\ndescription: " + about + "\n---\n\n" + rule
)

// A found agent is installed here.
type found struct {
	agent
	path, version string
}

// findAgents looks for each agent, and asks all of them for their version at the same time.
func (a *app) findAgents() []found {
	dirs := a.searchDirs()
	var out []found
	for _, ag := range agents {
		if p := lookIn(dirs, ag.bin); p != "" {
			out = append(out, found{agent: ag, path: p})
		}
	}
	var wg sync.WaitGroup
	for i := range out {
		wg.Go(func() { out[i].version = a.version(out[i].path) })
	}
	wg.Wait()
	return out
}

func lookIn(dirs []string, bin string) string {
	for _, d := range dirs {
		p := filepath.Join(d, bin)
		if st, err := os.Stat(p); err == nil && st.Mode().IsRegular() && st.Mode()&0o111 != 0 {
			return p
		}
	}
	return ""
}

func (a *app) searchDirs() []string {
	var dirs []string
	for _, d := range filepath.SplitList(a.env["PATH"]) {
		if filepath.IsAbs(d) {
			dirs = append(dirs, d)
		}
	}
	for _, d := range []string{".local/bin", ".opencode/bin", ".npm-global/bin", ".bun/bin", ".cargo/bin"} {
		dirs = append(dirs, a.in(d))
	}
	dirs = append(dirs, a.binDirs...)
	nvm := cmp.Or(a.env["NVM_DIR"], a.in(".nvm"))
	dirs = append(dirs, newestFirst(filepath.Join(nvm, "versions/node"), "bin")...)
	for _, fnm := range []string{cmp.Or(a.env["FNM_DIR"], a.in(".local/share/fnm")), a.in(".fnm")} {
		dirs = append(dirs, newestFirst(filepath.Join(fnm, "node-versions"), "installation/bin")...)
	}
	return dirs
}

// newestFirst returns dir/<version>/sub for each version of Node, the newest one first.
func newestFirst(dir, sub string) []string {
	list, _ := os.ReadDir(dir)
	numbers := func(e os.DirEntry) []int {
		var n []int
		for _, p := range strings.Split(strings.TrimPrefix(e.Name(), "v"), ".") {
			v, _ := strconv.Atoi(p)
			n = append(n, v)
		}
		return n
	}
	slices.SortFunc(list, func(x, y os.DirEntry) int { return slices.Compare(numbers(y), numbers(x)) })
	var out []string
	for _, e := range list {
		out = append(out, filepath.Join(dir, e.Name(), sub))
	}
	return out
}

// limited keeps the first bytes of an output and drops the rest: max, or 64 KB.
type limited struct {
	b   []byte
	max int
}

func (l *limited) Write(p []byte) (int, error) {
	l.b = append(l.b, p[:min(len(p), cmp.Or(l.max, 64<<10)-len(l.b))]...)
	return len(p), nil
}

// version runs "<bin> --version" with no terminal and a time limit.
func (a *app) version(bin string) string {
	ctx, cancel := context.WithTimeout(context.Background(), a.versionWait)
	defer cancel()
	cmd := exec.CommandContext(ctx, bin, "--version")
	cmd.Dir = "/"
	// An agent from npm needs the node beside it.
	cmd.Env = append(a.environ(), "PATH="+filepath.Dir(bin)+":"+a.env["PATH"], "NO_COLOR=1", "DISABLE_AUTOUPDATER=1")
	var stdout, stderr limited
	cmd.Stdout, cmd.Stderr = &stdout, &stderr
	// A session of its own: no terminal, and one kill ends its children too.
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	cmd.Cancel = func() error { return syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL) }
	cmd.WaitDelay = time.Second
	cmd.Run()
	if v := versionOf(string(stdout.b)); v != "unknown" {
		return v
	}
	return versionOf(string(stderr.b))
}
