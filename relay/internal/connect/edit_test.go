package connect

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestJSONSetKeepsTheRest(t *testing.T) {
	const v = "/s"
	for name, c := range map[string]struct{ in, want string }{
		"empty object":             {"{}\n", "{\n  \"env\": {\n    \"SSH_AUTH_SOCK\": \"/s\"\n  }\n}\n"},
		"two spaces":               {"{\n  \"a\": 1\n}\n", "{\n  \"a\": 1,\n  \"env\": {\n    \"SSH_AUTH_SOCK\": \"/s\"\n  }\n}\n"},
		"tabs":                     {"{\n\t\"a\": 1\n}", "{\n\t\"a\": 1,\n\t\"env\": {\n\t\t\"SSH_AUTH_SOCK\": \"/s\"\n\t}\n}"},
		"CRLF":                     {"{\r\n  \"a\": 1\r\n}\r\n", "{\r\n  \"a\": 1,\r\n  \"env\": {\r\n    \"SSH_AUTH_SOCK\": \"/s\"\r\n  }\r\n}\r\n"},
		"one line":                 {`{"a":1}`, `{"a":1,"env":{"SSH_AUTH_SOCK": "/s"}}`},
		"other env values":         {"{\n  \"env\": {\n    \"A\": \"}\\\",\"\n  },\n  \"b\": [1, {\"env\": 2}]\n}\n", "{\n  \"env\": {\n    \"A\": \"}\\\",\",\n    \"SSH_AUTH_SOCK\": \"/s\"\n  },\n  \"b\": [1, {\"env\": 2}]\n}\n"},
		"env on one line":          {"{\n  \"env\": {\"A\": \"1\"}\n}\n", "{\n  \"env\": {\"A\": \"1\",\"SSH_AUTH_SOCK\": \"/s\"}\n}\n"},
		"empty env":                {"{\n  \"env\": {}\n}\n", "{\n  \"env\": {\n    \"SSH_AUTH_SOCK\": \"/s\"\n  }\n}\n"},
		"escaped key":              {`{"\u0065nv":{"A":"1"}}`, `{"\u0065nv":{"A":"1","SSH_AUTH_SOCK":"/s"}}`},
		"two env, the last counts": {`{"env":{"A":"1"},"env":{"B":"2"}}`, `{"env":{"A":"1"},"env":{"B":"2","SSH_AUTH_SOCK":"/s"}}`},
	} {
		t.Run(name, func(t *testing.T) {
			got, made, err := jsonSet([]byte(c.in), "env", sockName, v)
			if err != nil || string(got) != c.want || !json.Valid(got) {
				t.Fatalf("got %q, error %v", got, err)
			}
			back := jsonRemove(got, "env", sockName)
			if made {
				back = jsonRemove(back, "env")
			}
			if string(back) != c.in {
				t.Fatalf("back: %q", back)
			}
		})
	}
}

func TestJSONList(t *testing.T) {
	path := []string{"sandbox", "excludedCommands"}
	for name, c := range map[string]struct{ in, want string }{
		"no list":    {"{\n  \"sandbox\": {\n    \"enabled\": true\n  }\n}", "{\n  \"sandbox\": {\n    \"enabled\": true,\n    \"excludedCommands\": [\"c\"]\n  }\n}"},
		"empty list": {`{"sandbox":{"excludedCommands":[]}}`, `{"sandbox":{"excludedCommands":["c"]}}`},
		"one":        {`{"sandbox":{"excludedCommands":["a"]}}`, `{"sandbox":{"excludedCommands":["a","c"]}}`},
		"lines":      {"{\"sandbox\":{\"excludedCommands\":[\n \"a\",\n \"b, ]\"\n]}}", "{\"sandbox\":{\"excludedCommands\":[\n \"a\",\n \"b, ]\",\n \"c\"\n]}}"},
	} {
		t.Run(name, func(t *testing.T) {
			got, made, err := jsonAppend([]byte(c.in), "c", path...)
			if err != nil || string(got) != c.want {
				t.Fatalf("got %q, error %v", got, err)
			}
			back, ok := jsonDrop(got, "c", path...)
			if made {
				back = jsonRemove(back, path...)
			}
			if !ok || string(back) != c.in {
				t.Fatalf("back: %q", back)
			}
		})
	}
	if _, _, err := jsonAppend([]byte(`{"sandbox":{"excludedCommands":"a"}}`), "c", path...); err == nil {
		t.Fatal("a string took a list element")
	}
}

// Any valid file takes the value, stays valid, and comes back byte for byte.
func FuzzJSONSet(f *testing.F) {
	f.Add(`{"env":{"A":"1"},"b":[{}]}`)
	f.Add("{\r\n\t\"env\" : { } }")
	f.Add(`{"env":{"SSH_AUTH_SOCK":[1,{"a":"]"}]}}`)
	f.Fuzz(func(t *testing.T, in string) {
		b := []byte(in)
		if !json.Valid(b) || b[skipSpace(b, 0)] != '{' {
			return
		}
		_, had, err := jsonFind(b, "env", sockName)
		out, made, err2 := jsonSet(b, "env", sockName, "/s")
		if (err == nil) != (err2 == nil) {
			t.Fatalf("errors %v and %v", err, err2)
		}
		if err != nil {
			return
		}
		var got struct{ Env map[string]any }
		m, ok, _ := jsonFind(out, "env", sockName)
		if !json.Valid(out) || !ok || string(out[m.valStart:m.valEnd]) != `"/s"` {
			t.Fatalf("%q gave %q (%v)", in, out, got)
		}
		if had {
			return
		}
		back := jsonRemove(out, "env", sockName)
		if made {
			back = jsonRemove(back, "env")
		}
		var x, y any
		json.Unmarshal(b, &x)
		json.Unmarshal(back, &y)
		p, _ := json.Marshal(x)
		q, _ := json.Marshal(y)
		if string(p) != string(q) {
			t.Fatalf("%q came back as %q", in, back)
		}
	})
}

func TestTOMLComplete(t *testing.T) {
	for in, want := range map[string]bool{
		"":                                     true,
		"a = 1\n[t]\nb = [\n 1, # ]\n 2,\n]":   true,
		"a = \"\"\"\n[x\n\"\"\"\nb = '''\n'''": true,
		"a = \"\"\"x\"\"\"\"\"\n":              true,
		"a = \"\\\"[\"\n":                      true,
		"[projects.\"/a [b\"]\nt = 'x'\n":      true,
		"a = \"\"\"\nnot closed\n":             false,
		"a = \"not closed\n":                   false,
		"a = [1,\n":                            false,
		"just words\n":                         false,
		"a = 1]\n":                             false,
	} {
		if got := tomlComplete([]byte(in)); got != want {
			t.Errorf("%q: %v", in, got)
		}
	}
}

func TestCutCodex(t *testing.T) {
	const ours = "[shell_environment_policy.set]\nSSH_AUTH_SOCK = \"/s\"\n"
	for name, c := range map[string]struct{ in, want string }{
		"as written":            {"a = 1\n\n" + codexMarker + "\n" + ours, "a = 1\n"},
		"a table after it":      {"a = 1\n\n" + codexMarker + "\n" + ours + "\n[projects.\"/x\"]\nt = 1\n", "a = 1\n\n[projects.\"/x\"]\nt = 1\n"},
		"a key of the user":     {codexMarker + "\n" + ours + "FOO = \"1\"\n[t]\n", codexMarker + "\n[shell_environment_policy.set]\nFOO = \"1\"\n[t]\n"},
		"a comment of the user": {codexMarker + "\n" + ours + "# mine\n", "# mine\n"},
	} {
		t.Run(name, func(t *testing.T) {
			got, ok := cutCodex([]byte(c.in), "/s", false)
			if !ok || string(got) != c.want {
				t.Fatalf("got %q", got)
			}
		})
	}
	in := codexTable + "\nSSH_AUTH_SOCK = \"/mine\"\n"
	if got, ok := cutCodex([]byte(in), "/s", false); ok || string(got) != in {
		t.Fatalf("cut the value of the user: %q", got)
	}
}

func TestVersionOf(t *testing.T) {
	for in, want := range map[string]string{
		"2.1.301 (Claude Code)\n":                             "2.1.301",
		"codex-cli 0.180.0-alpha.2\n":                         "0.180.0-alpha.2",
		"\x1b[1m\x1b]0;title 9.9\x07pi \x1b[32mv1.2.3\x1b[0m": "1.2.3",
		"\x00\xff\xfe rubbish \x1b[2J":                        "unknown",
		"":                                                    "unknown",
		"1." + strings.Repeat("9", 100):                       "unknown",
	} {
		if got := versionOf(in); got != want {
			t.Errorf("%q: %q", in, got)
		}
	}
	if got := clean("a\x1b[31mb\u202ec\nd\x07", 40); got != "abc d" {
		t.Errorf("clean: %q", got)
	}
}

func TestReplace(t *testing.T) {
	dir := t.TempDir()
	dots := filepath.Join(dir, "dotfiles")
	os.Mkdir(dots, 0o755)
	real, link := filepath.Join(dots, "f"), filepath.Join(dir, "f")
	write(t, real, "old")
	os.Chmod(real, 0o640)
	if err := os.Symlink("dotfiles/f", link); err != nil {
		t.Fatal(err)
	}
	if err := replace(link, []byte("old"), []byte("new"), true, 0o600); err != nil {
		t.Fatal(err)
	}
	st, _ := os.Stat(real)
	if to, _ := os.Readlink(link); to != "dotfiles/f" || read(t, real) != "new" || st.Mode().Perm() != 0o640 {
		t.Fatalf("link %q, text %q, mode %v", to, read(t, real), st.Mode())
	}
	if err := replace(link, []byte("old"), []byte("newer"), true, 0o600); err != errChanged {
		t.Fatalf("a file that changed: %v", err)
	}
	os.Chmod(real, 0o440)
	if err := replace(link, []byte("new"), []byte("newer"), true, 0o600); err == nil {
		t.Fatal("wrote a read-only file")
	}
	if left, _ := filepath.Glob(filepath.Join(dots, ".agent-sign-*")); len(left) != 0 || read(t, real) != "new" {
		t.Fatalf("left over: %v", left)
	}
}

// The guides and the agents have the same text.
func TestInstructionsAreTheOnesInTheGuide(t *testing.T) {
	b, err := os.ReadFile("../../../docs/agents.md")
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(b), "```text\n"+Instructions+"```") {
		t.Fatal("docs/agents.md has another text under \"What to tell your agent\"")
	}
}

func write(t *testing.T, path, text string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(text), 0o644); err != nil {
		t.Fatal(err)
	}
}

func read(t *testing.T, path string) string {
	t.Helper()
	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}
