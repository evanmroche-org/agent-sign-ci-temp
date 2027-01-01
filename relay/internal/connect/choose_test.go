package connect

import (
	"bytes"
	"os"
	"strings"
	"testing"
)

func TestChoose(t *testing.T) {
	for _, setup := range []bool{false, true} {
		w := newWorld(t)
		if setup {
			w = inSetup(t)
		}
		w.agents("claude", "codex", "pi", "opencode")
		write(t, w.path(".codex/config.toml"), "model = \"x\"\n")
		// Claude Code yes, Codex no, OpenCode yes, Pi no.
		code, out := w.run(options{noTest: true}, "choose", "y", "n", "", "n")
		if code != 0 {
			t.Errorf("%d\n%s", code, out)
		}
		has(t, out, "Connect all? [Y/n/choose] Connect Claude Code? [Y/n]", "Connect Codex? [Y/n]", "Codex        1.2.3  Left out", "Claude Code  1.2.3  Connected")
		if got := read(t, w.path(".codex/config.toml")); got != "model = \"x\"\n" {
			t.Errorf("Codex was left out: %q", got)
		}
		read(t, w.path(".agents/skills/agent-sign/SKILL.md")) // OpenCode needs it

		// The choice stays, with no new question about the agents.
		code, out = w.run(options{status: true})
		has(t, out, "Left out", "To change your choice: agent-sign connect --choose")
		if code != 0 {
			t.Errorf("status: %d\n%s", code, out)
		}
		_, out = w.run(options{noTest: true}, "n", "n")
		hasNot(t, out, "Connect all?", "Connect?")
		w.run(yes)
		if got := read(t, w.path(".codex/config.toml")); strings.Contains(got, sockName) {
			t.Error("--yes connected an agent that the user left out")
		}

		// A new agent gets a question of its own.
		w.agents("amp")
		_, out = w.run(options{noTest: true}, "y")
		has(t, out, "Connect? [Y/n]", "Amp")
		read(t, w.path(".config/agents/skills/agent-sign/SKILL.md"))
	}
}

func TestChooseAgain(t *testing.T) {
	w := newWorld(t)
	w.agents("claude", "codex", "pi", "opencode")
	write(t, w.path(".claude/settings.json"), `{"model":"x","sandbox":{"enabled":true}}`)
	before := w.files()
	w.run(options{yes: true, allow: true})
	read(t, w.path(".codex/rules/agent-sign.rules"))
	// Enter keeps what is there. Claude Code, Codex, and Pi go. OpenCode still needs the file that it shares with Pi.
	code, out := w.run(options{pick: true, noTest: true}, "n", "n", "", "n")
	if code != 0 {
		t.Errorf("%d\n%s", code, out)
	}
	now := w.files()
	for _, f := range []string{".claude/settings.json", ".claude/rules", ".codex", ".codex/rules/agent-sign.rules"} {
		if now[f] != before[f] {
			t.Errorf("%s stays: %q", f, now[f])
		}
	}
	read(t, w.path(".agents/skills/agent-sign/SKILL.md"))
	// A left-out agent stays out with Enter, and a yes brings it back.
	_, out = w.run(options{pick: true, noTest: true}, "y", "", "", "")
	has(t, out, "Connect Codex? [y/N]", "Connect OpenCode? [Y/n]", "Claude Code  1.2.3")
	has(t, read(t, w.path(".claude/settings.json")), sockName)
	missing(t, w.path(".codex/config.toml"))
	w.run(options{undo: true})
	w.same("undo", before)
}

func TestAgentsFlag(t *testing.T) {
	w := newWorld(t)
	w.agents("claude", "codex")
	before := w.files()
	if code, out := w.run(options{only: []string{"pi"}}); code != 1 || !strings.Contains(out, "There is no pi here. Nothing changed.") {
		t.Errorf("%d %s", code, out)
	}
	w.same("a missing agent", before)
	if code, out := w.run(options{only: []string{"codex"}, noTest: true}); code != 0 {
		t.Errorf("%d %s", code, out)
	}
	read(t, w.path(".codex/config.toml"))
	missing(t, w.path(".claude/settings.json"))
	if got, err := ParseAgents("claude, codex,claude"); err != nil || strings.Join(got, " ") != "claude codex" {
		t.Error(got, err)
	}
	var out bytes.Buffer
	for _, args := range [][]string{{"--agents", "vim"}, {"--agents", ""}, {"--choose", "--yes"}, {"--choose", "--agents", "pi"}} {
		if code := Run(args, os.Stdin, &out, &out); code != 2 {
			t.Errorf("%v: %d", args, code)
		}
	}
	has(t, out.String(), `--agents does not know "vim". It takes: claude,codex,`)
}

func TestChooseNone(t *testing.T) {
	w := inSetup(t)
	w.agents("claude", "codex")
	before := w.files()
	for _, answers := range [][]string{{"n"}, {"choose", "n", "n"}} {
		if code, out := w.run(options{}, answers...); code != Declined || !strings.HasSuffix(out, "Nothing changed.\n") {
			t.Errorf("%v: %d %s", answers, code, out)
		}
		w.same("no agent", before)
	}
}
