package setup

import (
	"path/filepath"
	"regexp"
	"slices"
	"strings"
)

// flagValue is one flag of setup. In a change, the value "" takes the flag away.
type flagValue struct{ name, value string }

// again is the command that starts this setup once more, with the flags of this run and these changes.
func (s *setup) again(changes ...flagValue) string {
	if s.installed && !s.bundle {
		return s.later(changes...)
	}
	if f := s.flags(changes); f != "" {
		return getCommand + " -s --" + f
	}
	return getCommand
}

// later is the same for a server that has the relay by then.
func (s *setup) later(changes ...flagValue) string { return s.command("setup") + s.flags(changes) }

// flags has a space before each flag.
func (s *setup) flags(changes []flagValue) string {
	all := slices.Clone(s.given)
	for _, c := range changes {
		all = slices.DeleteFunc(all, func(f flagValue) bool { return f.name == c.name })
		all = append(all, c)
	}
	var b strings.Builder
	for _, f := range all {
		onOff := slices.Contains([]string{"yes", "no-pair", "no-connect", "help"}, f.name)
		switch {
		case f.value == "" || onOff && f.value == "false":
			// Taken away, or the default.
		case onOff:
			b.WriteString(" --" + f.name)
		default:
			b.WriteString(" --" + f.name + " " + quote(f.value))
		}
	}
	return b.String()
}

// command is how the person starts agent-sign with this subcommand.
func (w *World) command(sub string) string {
	program := filepath.Base(w.Program)
	if w.GOOS == "darwin" {
		return program + " " + sub // the relay is a program of the user there
	}
	// The secure_path of sudo can lack /usr/local/bin, as on RHEL. sudo gave that path to this program too.
	if !slices.Contains(filepath.SplitList(w.Path), filepath.Dir(w.Program)) {
		program = w.Program
	}
	return "sudo " + program + " " + sub
}

// log is where the person finds the log of the relay.
func (w *World) log() string {
	if w.GOOS == "darwin" {
		return "~/Library/Logs/agent-sign.log"
	}
	return "journalctl -u agent-sign"
}

var plainRE = regexp.MustCompile(`^[A-Za-z0-9._:/@%+-]+$`)

// quote makes one word for a shell.
func quote(s string) string {
	if plainRE.MatchString(s) {
		return s
	}
	return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'"
}
