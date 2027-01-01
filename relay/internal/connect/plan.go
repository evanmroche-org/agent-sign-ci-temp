package connect

import (
	"bytes"
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"syscall"
	"time"
)

// A plan is one change of one file. To make a plan changes nothing.
type plan struct {
	entry
	old, text []byte
	exists    bool
	perm      fs.FileMode
	done      bool   // the file is right already
	problem   string // the file must stay as it is, and what to do
	other     string // the value that the plan replaces. The user must agree.
}

const again = ", then run: agent-sign connect"

// start reads the file. ok is false when the plan ends here.
func (a *app) start(path, kind, text string) (p plan, before *entry, ok bool) {
	p = plan{entry: entry{Path: path, Kind: kind, Text: text}, perm: 0o644}
	var err error
	if p.old, p.exists, err = readFile(path); err != nil {
		p.problem = "cannot read " + a.short(path) + ": " + reason(err)
		return p, nil, false
	}
	p.Created = !p.exists
	p.Empty = p.exists && len(bytes.TrimSpace(p.old)) == 0
	return p, a.state.find(path, kind), true
}

// finish checks that the file can take the change.
func (a *app) finish(p plan, by string) plan {
	if err := writable(p.Path); err != nil {
		p.problem = a.short(p.Path) + " is " + reason(err) + ". Add this yourself: " + by
	}
	return p
}

func reason(err error) string {
	var pe *fs.PathError
	if errors.As(err, &pe) {
		err = pe.Err
	}
	return clean(err.Error(), 200)
}

// jsonFile reads a settings file of Claude Code. An empty file counts as an empty object.
func (a *app) jsonFile(path, kind, text string) (p plan, src []byte, before *entry, ok bool) {
	p, before, ok = a.start(path, kind, text)
	p.perm = 0o600
	if !ok {
		return
	}
	src = p.old
	if len(bytes.TrimSpace(src)) == 0 {
		src = []byte("{}\n")
	}
	if bytes.HasPrefix(src, []byte(bom)) {
		p.problem = a.short(path) + " starts with a byte order mark (BOM). Save it as UTF-8 without BOM" + again
		return p, src, before, false
	}
	if !json.Valid(src) || src[skipSpace(src, 0)] != '{' {
		p.problem = a.short(path) + " is not valid JSON. Repair it" + again
		ok = false
	}
	return
}

func (a *app) claudeDir() string { return a.dirFrom("CLAUDE_CONFIG_DIR", ".claude") }
func (a *app) codexDir() string  { return a.dirFrom("CODEX_HOME", ".codex") }

// dirFrom returns the folder that the variable names, else the one in the home folder.
func (a *app) dirFrom(name, def string) string {
	if d := a.env[name]; filepath.IsAbs(d) {
		return filepath.Clean(d)
	}
	return a.in(def)
}

func (a *app) claudeEnv() plan {
	p, src, before, ok := a.jsonFile(filepath.Join(a.claudeDir(), "settings.json"), kindEnv, a.sock)
	if !ok {
		return p
	}
	m, there, err := jsonFind(src, "env", sockName)
	if err != nil {
		p.problem = `"env" in ` + a.short(p.Path) + " is not an object. Repair it" + again
		return p
	}
	if there {
		raw := string(src[m.valStart:m.valEnd])
		var v string
		json.Unmarshal([]byte(raw), &v)
		switch {
		case v == a.sock:
			p.done = true
			return p
		case before != nil && v == before.Text:
			p.Old = before.Old
		default:
			p.Old = &raw
			p.other = cmp.Or(clean(v, 100), clean(raw, 100))
		}
	}
	p.text, p.MadeParent, err = jsonSet(src, "env", sockName, a.sock)
	if err != nil || !json.Valid(p.text) {
		p.problem = "cannot change " + a.short(p.Path)
		return p
	}
	return a.finish(p, `"env": {"`+sockName+`": "`+a.sock+`"}`)
}

const claudeCommand = "git commit -S *"

// claudeSandbox plans the exemption. on says that the sandbox is on.
func (a *app) claudeSandbox() (p plan, on bool) {
	p, src, _, ok := a.jsonFile(filepath.Join(a.claudeDir(), "settings.json"), kindExclude, claudeCommand)
	if !ok {
		return p, false
	}
	m, there, err := jsonFind(src, "sandbox", "enabled")
	if err != nil || !there || string(src[m.valStart:m.valEnd]) != "true" {
		return p, false
	}
	for _, c := range jsonStrings(src, "sandbox", "excludedCommands") {
		if c == claudeCommand || c == "git commit *" || c == "git *" {
			p.done = true
			return p, true
		}
	}
	p.text, p.MadeParent, err = jsonAppend(src, claudeCommand, "sandbox", "excludedCommands")
	if err != nil || !json.Valid(p.text) {
		p.problem = "excludedCommands in " + a.short(p.Path) + " is not a list. Repair it" + again
		return p, true
	}
	return a.finish(p, `"excludedCommands": ["`+claudeCommand+`"]`), true
}

func (a *app) claudeRule() plan {
	return a.ownFile(filepath.Join(a.claudeDir(), "rules/agent-sign.md"), rule)
}

// ownFile plans a file that only connect writes. A file that the user changed stays.
func (a *app) ownFile(path, text string) plan {
	p, before, ok := a.start(path, kindFile, text)
	if !ok {
		return p
	}
	if p.exists && !p.Empty && (before == nil || string(p.old) != before.Text || before.Text == text) {
		p.done = true
		return p
	}
	p.text = []byte(text)
	return a.finish(p, "the text from docs/agents.md")
}

// codexEnv adds a table to config.toml. A second header of the same table, or a table after the
// inline form, makes the whole file invalid. So any mention of it stops the change.
func (a *app) codexEnv() plan {
	line := sockName + ` = "` + a.sock + `"`
	p, _, ok := a.start(filepath.Join(a.codexDir(), "config.toml"), kindCodex, a.sock)
	p.perm = 0o600
	if !ok {
		return p
	}
	active := withoutComments(p.old)
	if strings.Contains(active, "shell_environment_policy") {
		if codexHasSock(p.old, a.sock) {
			p.done = true
		} else {
			p.problem = "add " + line + " to shell_environment_policy.set in " + a.short(p.Path)
		}
		return p
	}
	if !tomlComplete(p.old) {
		p.problem = a.short(p.Path) + " is not valid TOML. Repair it" + again
		return p
	}
	nl := newline(p.old)
	p.text, p.NoEOL = appendText(p.old, codexMarker+nl+codexTable+nl+line+nl)
	return a.finish(p, codexTable+" "+line)
}

const (
	blockStart = "<!-- agent-sign connect: start -->"
	blockEnd   = "<!-- agent-sign connect: end -->"
)

// codexText adds the instructions to the file that Codex reads. AGENTS.override.md hides AGENTS.md.
func (a *app) codexText() plan {
	path := filepath.Join(a.codexDir(), "AGENTS.override.md")
	if b, _, err := readFile(path); err != nil || len(bytes.TrimSpace(b)) == 0 {
		path = filepath.Join(a.codexDir(), "AGENTS.md")
	}
	return a.lines(path, blockStart+"\n"+rule+blockEnd+"\n", func(cur string) bool {
		first, _, _ := strings.Cut(Instructions, "\n")
		return strings.Contains(cur, blockStart) || strings.Contains(cur, first)
	}, nil)
}

// lines plans text at the end of a file of the user. has says that the file has it already. at can
// name an earlier place for the text.
func (a *app) lines(path, text string, has func(cur string) bool, at func(cur []byte) int) plan {
	p, before, ok := a.start(path, kindText, text)
	if !ok {
		return p
	}
	if nl := newline(p.old); nl != "\n" {
		p.Text = strings.ReplaceAll(text, "\n", nl)
	}
	base := p.old
	if before != nil && before.Text != p.Text {
		// An older version of our own text goes away first.
		base, _ = cutText(p.old, before.Text, before.NoEOL)
	}
	if has(string(base)) {
		p.done = true
		return p
	}
	if at == nil {
		p.text, p.NoEOL = appendText(base, p.Text)
	} else if i := at(base); i == len(base) {
		p.text, p.NoEOL = appendText(base, p.Text)
	} else {
		// The empty line before it makes this the reverse of cutText.
		p.text, p.NoEOL = []byte(string(base[:i])+newline(base)+p.Text+string(base[i:])), false
	}
	return a.finish(p, strings.TrimSpace(strings.SplitN(text, "\n", 2)[0]))
}

const sockName = "SSH_AUTH_SOCK"

var setsSock = regexp.MustCompile(`(?:^|[\s;])` + sockName + `=[^\s;]`)

// shellEnv plans the line that gives a login shell SSH_AUTH_SOCK. The line keeps a value that is
// there, so that a forwarded agent works as before.
func (a *app) shellEnv() plan {
	shell := a.shell()
	posix := `[ -n "${` + sockName + `-}" ] || export ` + sockName + "='" + a.sock + "' # agent-sign connect\n"
	path := ""
	switch shell {
	case "fish":
		path = filepath.Join(a.dirFrom("XDG_CONFIG_HOME", ".config"), "fish/conf.d/agent-sign.fish")
		return a.ownFile(path, "# Added by agent-sign connect\ntest -n \"$"+sockName+"\"; or set -gx "+sockName+" '"+a.sock+"'\n")
	case "zsh":
		dir, ok := a.zshDir()
		if !ok {
			return plan{problem: "~/.zshenv sets ZDOTDIR. Set ZDOTDIR in this shell" + again}
		}
		path = filepath.Join(dir, ".zprofile")
	case "bash", "sh", "dash", "ksh", "nologin", "false":
		path = a.in(".profile")
		if shell == "bash" {
			// bash reads only the first one.
			for _, n := range []string{".bash_login", ".bash_profile"} {
				if _, err := os.Lstat(a.in(n)); err == nil {
					path = a.in(n)
				}
			}
		}
	default:
		if a.env[sockName] == a.sock {
			return plan{done: true}
		}
		return plan{problem: "set " + sockName + "=" + a.sock + " in the startup file of " + clean(shell, 40)}
	}
	other := false
	p := a.lines(path, posix, func(cur string) bool {
		for line := range strings.Lines(withoutComments([]byte(cur))) {
			if !strings.Contains(line, sockName) {
				continue
			}
			if strings.Contains(line, a.sock) {
				return true
			}
			other = other || setsSock.MatchString(line)
		}
		return false
	}, func(cur []byte) int { return a.beforeEnd(shell, cur) })
	if p.done || p.problem != "" {
		return p
	}
	if other {
		p.problem = a.short(path) + " sets another " + sockName + ". Change it to " + a.sock
	} else if !a.parses(shell, p.text) {
		p.problem = a.short(path) + " has a syntax error. Repair it" + again
	}
	return p
}

var (
	// endsShell matches a line that can end the startup file: exec with a program, exit, return.
	// exec with only a redirection goes on.
	endsShell = regexp.MustCompile(`(?:^|&&|\|\||;|\)|\{|!|\bthen\b|\belse\b|\bdo\b)\s*(?:\w+=\S*\s+)*(?:exec\s+[^\s<>&{0-9]|(?:exit|return|logout)\b)`)
	function  = regexp.MustCompile(`^\s*(?:function\s|[\w:.-]+\s*\(\s*\))`)
)

// beforeEnd returns the place for a line that must run: the end of the text, or before the first
// command that can end the file earlier. Such a command can be in an "if". Then the place is before
// the "if": the text up to there is complete for the shell.
func (a *app) beforeEnd(shell string, text []byte) int {
	lines := strings.SplitAfter(string(text), "\n")
	starts := make([]int, len(lines))
	for i := 1; i < len(lines); i++ {
		starts[i] = starts[i-1] + len(lines[i-1])
	}
	known := map[int]bool{0: true}
	complete := func(i int) bool {
		if _, ok := known[i]; !ok {
			known[i] = !strings.HasSuffix(strings.TrimRight(lines[i-1], "\r\n"), "\\") && a.parses(shell, text[:starts[i]])
		}
		return known[i]
	}
	for i, line := range lines {
		if line = strings.TrimSpace(line); strings.HasPrefix(line, "#") || !endsShell.MatchString(line) {
			continue
		}
		for !complete(i) {
			i--
		}
		if !function.MatchString(lines[i]) {
			return starts[i]
		}
	}
	return len(text)
}

// parses lets the shell read the text without running it.
func (a *app) parses(shell string, text []byte) bool {
	args := []string{"-n"}
	switch shell {
	case "zsh":
		args = []string{"-f", "-n"}
	case "bash":
	default:
		shell = "sh"
	}
	bin := lookIn(append(filepath.SplitList(a.env["PATH"]), "/bin", "/usr/bin"), shell)
	if bin == "" {
		return true
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, bin, args...)
	cmd.Env = append(a.environ("BASH_ENV", "ENV"), "LC_ALL=C")
	cmd.Stdin = bytes.NewReader(text)
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	cmd.WaitDelay = time.Second
	out, err := cmd.CombinedOutput()
	// bash only warns about a here-document that does not end. It would swallow our line.
	return err == nil && !bytes.Contains(out, []byte("here-document"))
}

// shell returns the name of the login shell.
func (a *app) shell() string {
	if s := a.env["SHELL"]; s != "" {
		return filepath.Base(s)
	}
	b, _ := os.ReadFile("/etc/passwd")
	for line := range strings.Lines(string(b)) {
		if f := strings.Split(strings.TrimSpace(line), ":"); len(f) == 7 && f[0] == a.user && f[6] != "" {
			return filepath.Base(f[6])
		}
	}
	return "sh"
}

var zdotdir = regexp.MustCompile(`(?m)^[ \t]*(?:export[ \t]+)?ZDOTDIR=["']?([^"'\s;#]+)`)

// zshDir returns the folder with .zprofile. ok is false when only zsh itself can tell.
func (a *app) zshDir() (dir string, ok bool) {
	if d := a.env["ZDOTDIR"]; filepath.IsAbs(d) {
		return d, true
	}
	b, _, _ := readFile(a.in(".zshenv"))
	m := zdotdir.FindSubmatch(b)
	if m == nil {
		return a.home, !strings.Contains(withoutComments(b), "ZDOTDIR=")
	}
	known := true
	d := os.Expand(string(m[1]), func(name string) string {
		switch {
		case name == "HOME":
			return a.home
		case name == "XDG_CONFIG_HOME" && a.env[name] != "":
			return a.env[name]
		}
		known = false
		return ""
	})
	if rest, tilde := strings.CutPrefix(d, "~/"); tilde {
		d = a.in(rest)
	}
	return d, known && filepath.IsAbs(d)
}

const codexRules = "# Added by agent-sign connect. A git hook then runs outside the sandbox too.\n" +
	`prefix_rule(pattern = ["git", "commit", "-S"], decision = "allow")` + "\n"

var (
	codexRule = regexp.MustCompile(`prefix_rule\(\s*pattern\s*=\s*\[\s*"git"\s*,\s*"commit"\s*,\s*"-S"\s*,?\s*\]`)
)

// codexSandbox plans the exemption. on is false when Codex has no sandbox.
func (a *app) codexSandbox() (p plan, on bool) {
	if a.codexSetting("sandbox_mode") == "danger-full-access" {
		return p, false
	}
	files, _ := filepath.Glob(filepath.Join(globQuote(a.codexDir()), "rules/*.rules"))
	for _, f := range files {
		if b, _, _ := readFile(f); codexRule.MatchString(withoutComments(b)) {
			return plan{done: true}, true
		}
	}
	if p = a.ownFile(a.codexRules(), codexRules); p.done {
		// The user changed the file, and our rule is not in it.
		p.done, p.problem = false, a.short(p.Path)+" has no rule for git commit -S. Remove this file"+again+" --allow-outside-sandbox"
	}
	return p, true
}

func (a *app) codexRules() string { return filepath.Join(a.codexDir(), "rules/agent-sign.rules") }

// codexNever says that Codex asks the user nothing.
func (a *app) codexNever() bool { return a.codexSetting("approval_policy") == "never" }

// codexSetting returns a setting from config.toml, first from the profile that is on.
func (a *app) codexSetting(name string) string {
	b, _, _ := readFile(filepath.Join(a.codexDir(), "config.toml"))
	top, profiles := "", map[string]string{}
	profile := ""
	for _, k := range tomlKeys(b) {
		switch v := strings.Trim(k.value, `"'`); {
		case k.path == name:
			top = v
		case k.path == "profile":
			profile = v
		case strings.HasPrefix(k.path, "profiles."):
			profiles[k.path] = v
		}
	}
	return cmp.Or(profiles["profiles."+profile+"."+name], top)
}

func globQuote(s string) string {
	return strings.NewReplacer(`\`, `\\`, `*`, `\*`, `?`, `\?`, `[`, `\[`).Replace(s)
}

// apply writes the plan. It records the change first, so that a stop between the two loses nothing.
func (a *app) apply(p plan) error {
	if p.done || p.problem != "" {
		return nil
	}
	path, err := target(p.Path)
	if err != nil {
		return err
	}
	if p.Dirs, err = makeDirs(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	before := append([]entry(nil), a.state.Entries...)
	a.state.put(p.entry)
	if err := a.state.save(a.statePath); err != nil {
		a.state.Entries = before
		return err
	}
	if err := replace(p.Path, p.old, p.text, p.exists, p.perm); err != nil {
		a.state.Entries = before
		return errors.Join(err, a.state.save(a.statePath))
	}
	return nil
}

// The results of an undo of one file.
const (
	undone  = "Put back"
	removed = "Removed"
	gone    = "" // our text is not there
	differs = "Changed after connect. It stays."
)

// revert takes one change back. It touches only what is still ours. done is false when it must be
// tried again.
func (a *app) revert(e entry) (result string, done bool) {
	cur, exists, err := readFile(e.Path)
	if err != nil {
		return "Cannot read it: " + reason(err), false
	}
	if !exists {
		removeDirs(e.Dirs)
		return gone, true
	}
	out, result := cur, gone
	switch e.Kind {
	case kindFile:
		if string(cur) != e.Text {
			return differs, true
		}
		out, result = nil, undone
	case kindText:
		var ok bool
		if out, ok = cutText(cur, e.Text, e.NoEOL); ok {
			result = undone
		} else if strings.Contains(string(cur), "agent-sign connect") {
			return differs, true
		}
	case kindCodex:
		var ok bool
		if out, ok = cutCodex(cur, e.Text, e.NoEOL); ok {
			result = undone
		} else if strings.Contains(withoutComments(cur), sockName) {
			return differs, true
		}
	case kindEnv, kindExclude:
		if len(bytes.TrimSpace(cur)) == 0 {
			break
		}
		if !json.Valid(cur) || cur[skipSpace(cur, 0)] != '{' {
			return "It is not valid JSON. Repair it, then run: agent-sign connect --undo", false
		}
		if out, result = revertJSON(cur, e); result == differs {
			return differs, true
		}
	default:
		return "This program does not know the change " + clean(e.Kind, 40), false
	}
	empty := len(bytes.TrimSpace(out)) == 0 || e.Kind == kindEnv && string(bytes.TrimSpace(out)) == "{}"
	if result == gone && !(empty && e.Created) {
		return gone, true
	}
	if err := writable(e.Path); err != nil {
		return "It is " + reason(err) + ". Nothing changed.", false
	}
	switch {
	case empty && e.Created:
		path, err := target(e.Path)
		if err == nil {
			err = os.Remove(path)
		}
		if err != nil {
			return "Cannot remove it: " + reason(err), false
		}
		removeDirs(e.Dirs)
		return removed, true
	case empty && e.Empty:
		out = nil
	}
	if err := replace(e.Path, cur, out, true, 0o600); err != nil {
		return "Cannot change it: " + reason(err), false
	}
	return result, true
}

func revertJSON(cur []byte, e entry) (out []byte, result string) {
	if e.Kind == kindExclude {
		out, ok := jsonDrop(cur, e.Text, "sandbox", "excludedCommands")
		if !ok {
			return cur, gone
		}
		if m, ok, _ := jsonFind(out, "sandbox", "excludedCommands"); ok && e.MadeParent && len(elements(out, m.valStart)) == 0 {
			out = jsonRemove(out, "sandbox", "excludedCommands")
		}
		return out, undone
	}
	m, ok, err := jsonFind(cur, "env", sockName)
	if err != nil || !ok {
		return cur, gone
	}
	var v string
	json.Unmarshal(cur[m.valStart:m.valEnd], &v)
	if v != e.Text {
		return cur, differs
	}
	if e.Old != nil {
		return splice(cur, m.valStart, m.valEnd, *e.Old), undone
	}
	out = jsonRemove(cur, "env", sockName)
	if m, ok, _ := jsonFind(out, "env"); ok && e.MadeParent && len(members(out, m.valStart)) == 0 {
		out = jsonRemove(out, "env")
	}
	return out, undone
}

// removeDirs removes the folders that connect made, when they are empty.
func removeDirs(dirs []string) {
	for i := len(dirs) - 1; i >= 0; i-- {
		os.Remove(dirs[i])
	}
}
