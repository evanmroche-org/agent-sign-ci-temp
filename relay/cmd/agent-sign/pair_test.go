package main

import (
	"bufio"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// The pairing link is a secret. Every user can read the arguments of a program in /proc.
func TestPairGivesTheLinkToQrencodeOnStdin(t *testing.T) {
	dir, err := os.MkdirTemp("/tmp", "as")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(dir)
	stub := "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"$OUT/args\"\n/usr/bin/env > \"$OUT/env\"\n/bin/cat > \"$OUT/stdin\"\n"
	if err := os.WriteFile(filepath.Join(dir, "qrencode"), []byte(stub), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("OUT", dir)
	t.Setenv("PATH", dir)

	sock := filepath.Join(dir, "s")
	l, err := net.Listen("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	const link = "agentsign://pair?v=1&code=SECRET"
	go func() {
		c, err := l.Accept()
		if err != nil {
			return
		}
		defer c.Close()
		bufio.NewReader(c).ReadString('\n')
		c.Write([]byte(`{"ok":true,"link":"` + link + `","rk":"x"}` + "\n"))
	}()
	if err := control(sock, "pair"); err != nil {
		t.Fatal(err)
	}
	read := func(name string) string {
		b, err := os.ReadFile(filepath.Join(dir, name))
		if err != nil {
			t.Fatal(err)
		}
		return string(b)
	}
	if got := read("args"); got != "-t\nansiutf8\n" {
		t.Errorf("arguments: %q", got)
	}
	if strings.Contains(read("env"), "SECRET") {
		t.Error("the link is in the environment")
	}
	if got := read("stdin"); got != link {
		t.Errorf("input: %q", got)
	}
}
