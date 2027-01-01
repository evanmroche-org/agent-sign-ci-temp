package connect

import (
	"bytes"
	"regexp"
	"strings"
)

// newline returns the line end that the text uses.
func newline(b []byte) string {
	if i := bytes.IndexByte(b, '\n'); i > 0 && b[i-1] == '\r' {
		return "\r\n"
	}
	return "\n"
}

// appendText adds text after an empty line at the end of old. noEOL says that old did not end with
// a line end.
func appendText(old []byte, text string) (out []byte, noEOL bool) {
	if len(old) == 0 {
		return []byte(text), false
	}
	nl := newline(old)
	noEOL = old[len(old)-1] != '\n'
	s := string(old)
	if noEOL {
		s += nl
	}
	return []byte(s + nl + text), noEOL
}

// cutText is the reverse of appendText. It finds text where the user moved it, too.
func cutText(cur []byte, text string, noEOL bool) (out []byte, found bool) {
	s := string(cur)
	i := strings.LastIndex(s, text)
	if i < 0 || i > 0 && s[i-1] != '\n' {
		return cur, false
	}
	return joinCut(s[:i], s[i+len(text):], noEOL), true
}

// joinCut joins the text before and after a cut, and removes the empty line before it.
func joinCut(before, after string, noEOL bool) []byte {
	trim := func(s string) string { return strings.TrimSuffix(strings.TrimSuffix(s, "\n"), "\r") }
	if t := trim(before); t != before && (t == "" || t[len(t)-1] == '\n') {
		before = t
	}
	if after == "" && noEOL {
		before = trim(before)
	}
	return []byte(before + after)
}

const (
	codexTable  = "[shell_environment_policy.set]"
	codexMarker = "# Added by agent-sign connect"
)

// withoutComments drops the lines that hold only a comment.
func withoutComments(b []byte) string {
	var out strings.Builder
	for line := range strings.Lines(string(b)) {
		if !strings.HasPrefix(strings.TrimSpace(line), "#") {
			out.WriteString(line)
		}
	}
	return out.String()
}

const bom = "\ufeff"

type tomlKey struct{ path, value string }

// tomlKeys returns each key with its table in front, without quotes and spaces, and its value as it
// is in the file. It ends at the first string that has no end.
func tomlKeys(b []byte) []tomlKey {
	var out []tomlKey
	name := strings.NewReplacer(" ", "", "\t", "", `"`, "", "'", "")
	s := strings.TrimPrefix(string(b), bom) + "\n"
	table, line, eq, depth := "", "", -1, 0
	for i := 0; i < len(s); i++ {
		switch c := s[i]; c {
		case '#':
			for s[i+1] != '\n' {
				i++
			}
			continue
		case '"', '\'':
			n := tomlString(s[i:])
			if n < 0 {
				return out
			}
			line += s[i : i+n]
			i += n - 1
			continue
		case '[', '{':
			depth++
		case ']', '}':
			depth--
		case '=':
			if eq < 0 {
				eq = len(line)
			}
		case '\n':
			if depth > 0 {
				break // the value goes on
			}
			if t := strings.TrimSpace(line); strings.HasPrefix(t, "[") {
				table = name.Replace(strings.Trim(t, "[]")) + "."
			} else if eq >= 0 {
				out = append(out, tomlKey{table + name.Replace(line[:eq]), strings.TrimSpace(line[eq+1:])})
			}
			line, eq, depth = "", -1, 0
			continue
		}
		line += s[i : i+1]
	}
	return out
}

// codexHasSock says that the policy for the shell environment sets SSH_AUTH_SOCK to sock. The same
// name in another table, for example of an MCP server, does not count.
func codexHasSock(b []byte, sock string) bool {
	const policy = "shell_environment_policy"
	inSet := regexp.MustCompile(`\bset["']?\s*(?:\.\s*|=\s*\{[^}]*)` + tomlSock(sock).String())
	for _, k := range tomlKeys(b) {
		switch k.path {
		case policy + ".set." + sockName:
			if strings.Trim(k.value, `"'`) == sock {
				return true
			}
		case policy + ".set":
			if tomlSock(sock).MatchString(k.value) {
				return true
			}
		case policy:
			if inSet.MatchString(k.value) {
				return true
			}
		}
	}
	return false
}

// tomlComplete is a small check that text can go to the end of a TOML file: each string and each
// bracket is closed, and each line is a table or a key with a value.
func tomlComplete(b []byte) bool {
	s := strings.TrimPrefix(string(b), bom)
	depth := 0
	first := byte(0) // the first character of the line
	hasEq := false
	lineOK := func() bool {
		ok := first == 0 || first == '[' || hasEq
		first, hasEq = 0, false
		return ok
	}
	for i := 0; i < len(s); {
		c := s[i]
		if first == 0 && c != ' ' && c != '\t' && c != '\r' && c != '\n' && c != '#' {
			first = c
		}
		switch c {
		case '\n':
			if depth == 0 && !lineOK() {
				return false
			}
		case '#':
			for i < len(s) && s[i] != '\n' {
				i++
			}
			continue
		case '=':
			hasEq = true
		case '[', '{':
			depth++
		case ']', '}':
			if depth--; depth < 0 {
				return false
			}
		case '"', '\'':
			n := tomlString(s[i:])
			if n < 0 {
				return false
			}
			i += n
			continue
		}
		i++
	}
	return depth == 0 && lineOK()
}

// tomlString returns the length of the string at the start of s, or -1 when it does not end.
func tomlString(s string) int {
	q := s[:1]
	if long := strings.Repeat(q, 3); strings.HasPrefix(s, long) {
		for i := 3; i < len(s); i++ {
			if q == `"` && s[i] == '\\' {
				i++
			} else if strings.HasPrefix(s[i:], long) {
				i += 3
				for n := 0; n < 2 && i < len(s) && s[i] == q[0]; n++ { // up to two quotes before the end
					i++
				}
				return i
			}
		}
		return -1
	}
	for i := 1; i < len(s) && s[i] != '\n'; i++ {
		if q == `"` && s[i] == '\\' {
			i++
		} else if s[i] == q[0] {
			return i + 1
		}
	}
	return -1
}

// tomlSock matches a line, or a part of an inline table, that sets SSH_AUTH_SOCK to sock.
func tomlSock(sock string) *regexp.Regexp {
	return regexp.MustCompile(`SSH_AUTH_SOCK["']?\s*=\s*["']` + regexp.QuoteMeta(sock) + `["']`)
}

// cutCodex removes our value from config.toml. Codex and the user can add lines after ours, so it
// removes the table only when nothing else is in it.
func cutCodex(cur []byte, sock string, noEOL bool) (out []byte, found bool) {
	lines := strings.SplitAfter(string(cur), "\n")
	table := -1
	for i, l := range lines {
		if strings.TrimSpace(l) == codexTable {
			table = i
		}
	}
	if table < 0 {
		return cur, false
	}
	key, end, more := -1, len(lines), false
	ours := tomlSock(sock)
	for i := table + 1; i < len(lines); i++ {
		t := strings.TrimSpace(lines[i])
		if strings.HasPrefix(t, "[") {
			end = i
			break
		}
		switch {
		case key < 0 && !strings.HasPrefix(t, "#") && ours.MatchString(t):
			key = i
		case t != "" && !strings.HasPrefix(t, "#"):
			more = true
		}
	}
	if key < 0 {
		return cur, false
	}
	if more {
		return []byte(strings.Join(lines[:key], "") + strings.Join(lines[key+1:], "")), true
	}
	from := table
	if from > 0 && strings.TrimSpace(lines[from-1]) == codexMarker {
		from--
	}
	rest := strings.Join(lines[table+1:key], "") + strings.Join(lines[key+1:end], "") + strings.Join(lines[end:], "")
	return joinCut(strings.Join(lines[:from], ""), rest, noEOL), true
}

var (
	escapes = regexp.MustCompile("\x1b\\][^\x07\x1b]*(?:\x07|\x1b\\\\)?|\x1b\\[[0-?]*[ -/]*[@-~]|\x1b[ -/]*[0-~]")
	number  = regexp.MustCompile(`[0-9]+(?:\.[0-9]+)+(?:[-+][0-9A-Za-z.]+)?`)
)

// clean makes text from another program or a file safe to print: one line, no escape codes, at
// most max characters.
func clean(s string, max int) string {
	s = escapes.ReplaceAllString(strings.ToValidUTF8(s, ""), "")
	s = strings.Map(func(r rune) rune {
		switch {
		case r == '\n' || r == '\t' || r == '\r':
			return ' '
		case r < 0x20, r >= 0x7f && r < 0xa0, r >= 0x200b && r <= 0x200f, r >= 0x2028 && r <= 0x202e, r >= 0x2060 && r <= 0x206f, r == 0xfeff:
			return -1
		}
		return r
	}, s)
	r := []rune(strings.Join(strings.Fields(s), " "))
	if len(r) > max {
		r = append(r[:max-3], '.', '.', '.')
	}
	return string(r)
}

// versionOf finds the version in the output of "--version".
func versionOf(out string) string {
	if v := number.FindString(clean(out, 4096)); v != "" && len(v) <= 40 {
		return v
	}
	return "unknown"
}
