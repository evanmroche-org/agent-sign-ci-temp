package main

import (
	"bufio"
	"net"
	"os"
	"path/filepath"
	"testing"
)

// answer is a daemon that gives one answer. It returns its socket and the line that it gets.
func answer(t *testing.T, reply string) (string, <-chan string) {
	t.Helper()
	dir, err := os.MkdirTemp("/tmp", "as") // a short path, for macOS
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(dir) })
	sock := filepath.Join(dir, "s")
	l, err := net.Listen("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { l.Close() })
	got := make(chan string, 1)
	go func() {
		c, err := l.Accept()
		if err != nil {
			return
		}
		defer c.Close()
		line, _ := bufio.NewReader(c).ReadString('\n')
		got <- line
		c.Write([]byte(reply + "\n"))
	}()
	return sock, got
}

func TestAsk(t *testing.T) {
	sock, got := answer(t, `{"ok":true,"link":"agentsign://pair?v=1","rk":"x"}`)
	r, err := ask(sock, "pair")
	if err != nil || r.Link != "agentsign://pair?v=1" || r.RK != "x" {
		t.Errorf("answer %+v, error %v", r, err)
	}
	if line := <-got; line != "pair\n" {
		t.Errorf("the daemon got %q", line)
	}
	sock, _ = answer(t, `{"ok":false,"error":"not allowed"}`)
	if _, err := ask(sock, "pair"); err == nil || err.Error() != "not allowed" {
		t.Errorf("error %v", err)
	}
}
