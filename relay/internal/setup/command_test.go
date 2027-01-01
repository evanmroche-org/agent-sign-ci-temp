package setup

import (
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"testing"
)

// paste runs a printed command in a shell, with stand-ins for curl and sudo. It returns the arguments that sudo got.
func paste(t *testing.T, command string) []string {
	t.Helper()
	dir := t.TempDir()
	for name, script := range map[string]string{"curl": "", "sudo": `printf '%s\n' "$@" >"$OUT"`} {
		if err := os.WriteFile(filepath.Join(dir, name), []byte("#!/bin/sh\n"+script+"\n"), 0o700); err != nil {
			t.Fatal(err)
		}
	}
	c := exec.Command("sh", "-c", command)
	c.Dir = dir
	c.Env = []string{"PATH=" + dir + ":/usr/bin:/bin", "OUT=" + filepath.Join(dir, "out")}
	if out, err := c.CombinedOutput(); err != nil {
		t.Fatalf("%s: %v\n%s", command, err, out)
	}
	b, err := os.ReadFile(filepath.Join(dir, "out"))
	if err != nil {
		t.Fatalf("%s did not start sudo", command)
	}
	return strings.Split(strings.TrimSuffix(string(b), "\n"), "\n")
}

var commandRE = regexp.MustCompile(`(?m)(curl -fsSL .*|sudo (?:/usr/local/bin/)?agent-sign .*|sudo -iu .*)$`)

// TestPrintedCommands pastes each command that setup prints.
func TestPrintedCommands(t *testing.T) {
	get, later := []string{"sh", "-s", "--"}, []string{"agent-sign", "setup"}
	const odd = `it's $HOME; "x" *`
	installed := func(f *fake) { f.noBundle(); f.config("https://" + host); f.relay = true }
	stop := func(f *fake) { f.onSleep = func(int) { f.cancel() } }
	for name, c := range map[string]struct {
		change func(f *fake)
		args   []string
		want   [][]string
	}{
		"no terminal": {func(f *fake) { f.InTerminal = false }, []string{"--name", "x", "--no-pair", "--user=agent"},
			[][]string{slices.Concat(get, []string{"--name", "x", "--no-pair", "--user", "agent", "--yes"})}},
		"no terminal, installed": {func(f *fake) { installed(f); f.InTerminal = false }, []string{"--user", "agent"},
			[][]string{slices.Concat(later, []string{"--user", "agent", "--yes"})}},
		"no user": {func(f *fake) { f.InTerminal = false; f.Getenv = func(string) string { return "" } }, []string{"--yes", "--name", "x"},
			[][]string{slices.Concat(get, []string{"--name", "x", "--yes", "--user", "agent"})}},
		"no flags": {func(f *fake) { f.lacks = "git" }, nil, [][]string{{"sh"}}},
		"quotes":   {func(f *fake) { f.lacks = "git" }, []string{"--user", odd}, [][]string{slices.Concat(get, []string{"--user", odd})}},
		"a user with the name true": {func(f *fake) { f.lacks = "git" }, []string{"--user", "true", "--yes=false"},
			[][]string{slices.Concat(get, []string{"--user", "true"})}},
		"brackets": {func(f *fake) { f.lacks = "git" }, []string{"--url", "https://[fd00::1]:8443"},
			[][]string{slices.Concat(get, []string{"--url", "https://[fd00::1]:8443"})}},
		"two ways": {func(f *fake) { f.noTail = true }, []string{"--proxy-ip", "10.0.0.2", "--name", "x"},
			[][]string{slices.Concat(get, []string{"--name", "x"}),
				slices.Concat(get, []string{"--name", "x", "--proxy-ip", "10.0.0.2", "--url", "https://signer.example.com"})}},
		"unknown word": {nil, []string{"x"}, [][]string{slices.Concat(get, []string{"--help"})}},
		"stopped":      {stop, []string{"--user", "agent"}, [][]string{slices.Concat(later, []string{"--user", "agent"})}},
		"secure_path": {func(f *fake) { stop(f); f.Path = "/sbin:/bin:/usr/sbin:/usr/bin" }, nil,
			[][]string{{"/usr/local/bin/agent-sign", "setup"}}},
		"not connected": {nil, []string{"--no-connect"}, [][]string{{"-iu", "agent", "agent-sign", "connect"}}},
		"not connected, secure_path": {func(f *fake) { f.Path = "/usr/bin" }, []string{"--no-connect"},
			[][]string{{"-iu", "agent", "/usr/local/bin/agent-sign", "connect"}}},
		"not paired": {nil, []string{"--no-pair", "--user", "agent"}, [][]string{slices.Concat(later, []string{"--user", "agent"})}},
	} {
		t.Run(name, func(t *testing.T) {
			f := newFake(t)
			if c.change != nil {
				c.change(f)
			}
			Run(f.ctx, f.World, c.args)
			var got [][]string
			for _, m := range commandRE.FindAllString(f.screen.String(), -1) {
				got = append(got, paste(t, m))
			}
			if !slices.EqualFunc(got, c.want, slices.Equal) {
				t.Errorf("sudo got\n%q\nwant\n%q\nin:\n%s", got, c.want, f.screen.String())
			}
		})
	}
}
