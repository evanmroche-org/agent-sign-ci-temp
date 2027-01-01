package setup

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"sync"
	"syscall"
	"time"

	"golang.org/x/sys/unix"

	"github.com/evanmroche/agent-sign/relay/internal/server"
)

// World is everything outside of this package. Tests replace it.
type World struct {
	Version string // as people read it
	Config  string // the config of the relay
	Program string // the installed agent-sign
	Bundle  string // the folder of this program, which can hold install.sh
	Path    string // the PATH that this program got

	In                      io.Reader
	Out, Err                io.Writer
	InTerminal, OutTerminal bool
	Size                    func() (columns, rows int)

	GOOS     string
	UID      int
	Getenv   func(string) string
	Hostname func() (string, error)
	Has      func(program string) bool
	// Output runs a program and returns what it prints. An error has its error text.
	Output func(ctx context.Context, name string, args ...string) ([]byte, error)
	// Live runs a program that prints to w.
	Live func(ctx context.Context, w io.Writer, name string, args ...string) error
	// Install runs install.sh. Ctrl-C does not stop it halfway.
	Install func(script string, args []string, w io.Writer) error
	// RunAs runs a program as a user, on a terminal of its own.
	RunAs func(u account, groups []uint32, env []string, name string, args ...string) error
	// Busy says that a program listens on the address.
	Busy func(address string) bool
	// Ask sends one line to the control socket of the relay.
	Ask func(line string) (server.ControlReply, error)
	// Get calls an https address. ip replaces the address of its name, when it is not empty.
	Get   func(ctx context.Context, url, ip string) (status int, body []byte, err error)
	Now   func() time.Time
	Sleep func(ctx context.Context, d time.Duration) error
	// ServeQuiet is how long tailscale serve may take before its output comes on the screen.
	ServeQuiet time.Duration
}

// System is the real world. ask sends one line to the control socket.
func System(version, config string, ask func(line string) (server.ControlReply, error)) *World {
	w := &World{
		Version: version, Config: config, Program: "/usr/local/bin/agent-sign", Path: os.Getenv("PATH"),
		In: os.Stdin, Out: os.Stdout, Err: os.Stderr,
		InTerminal: isTerminal(os.Stdin), OutTerminal: isTerminal(os.Stdout),
		Size: func() (int, int) {
			ws, err := unix.IoctlGetWinsize(int(os.Stdout.Fd()), unix.TIOCGWINSZ)
			if err != nil {
				return 0, 0
			}
			return int(ws.Col), int(ws.Row)
		},
		GOOS: runtime.GOOS, UID: os.Geteuid(), Getenv: os.Getenv, Hostname: os.Hostname,
		Has:    func(p string) bool { _, err := exec.LookPath(p); return err == nil },
		Output: output, Live: live, Install: install, RunAs: runAs, Busy: busy, Ask: ask, Get: get,
		Now: time.Now, Sleep: sleep, ServeQuiet: 2 * time.Second,
	}
	if exe, err := os.Executable(); err == nil {
		w.Bundle = filepath.Dir(exe)
	}
	return w
}

func isTerminal(f *os.File) bool {
	_, err := unix.IoctlGetWinsize(int(f.Fd()), unix.TIOCGWINSZ)
	return err == nil
}

func output(ctx context.Context, name string, args ...string) ([]byte, error) {
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	out, err := exec.CommandContext(ctx, name, args...).Output()
	var e *exec.ExitError
	if errors.As(err, &e) && len(bytes.TrimSpace(e.Stderr)) > 0 {
		err = fmt.Errorf("%s: %s", name, bytes.TrimSpace(e.Stderr))
	}
	return out, err
}

func live(ctx context.Context, w io.Writer, name string, args ...string) error {
	c := exec.CommandContext(ctx, name, args...)
	c.Stdout, c.Stderr = w, w
	return c.Run()
}

func install(script string, args []string, w io.Writer) error {
	c := exec.Command(script, args...)
	c.Stdout, c.Stderr = w, w
	// A group of its own, so the Ctrl-C of the terminal does not reach it.
	c.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	return c.Run()
}

// runAs keeps the terminal of root away from the user. Any program that the user started there could stay, and
// then read what root types next. So the user gets a terminal of its own, which runuser makes and ends.
func runAs(u account, groups []uint32, env []string, name string, args ...string) error {
	c := exec.Command(name, args...)
	if isTerminal(os.Stdin) {
		// runuser sets the groups itself. env -i, because runuser hands on the environment of root.
		c = exec.Command("runuser", slices.Concat([]string{"--pty", "-u", u.name, "--", "env", "-i"}, env, []string{name}, args)...)
	} else {
		c.SysProcAttr = &syscall.SysProcAttr{Setsid: true, Credential: &syscall.Credential{Uid: u.uid, Gid: u.gid, Groups: groups}}
	}
	c.Stdin, c.Stdout, c.Stderr, c.Env = os.Stdin, os.Stdout, os.Stderr, env
	if !isTerminal(os.Stdin) {
		// The output can still be the terminal of root, and a program can read from it. A pipe cannot do that.
		c.Stdin, c.Stdout, c.Stderr = nil, struct{ io.Writer }{os.Stdout}, struct{ io.Writer }{os.Stderr}
	}
	c.WaitDelay = 2 * time.Second
	c.Dir = "/"
	if st, err := os.Stat(u.home); err == nil && st.IsDir() {
		c.Dir = u.home
	}
	return runFor(c, connectLimit)
}

// runFor ends the program after the limit. A program of the user can stop itself, and runuser then waits for ever and
// takes no Ctrl-C.
func runFor(c *exec.Cmd, most time.Duration) error {
	fd := int(os.Stdin.Fd())
	mode, noMode := unix.IoctlGetTermios(fd, getTermios)
	if err := c.Start(); err != nil {
		return err
	}
	limit := time.AfterFunc(most, func() { c.Process.Kill() })
	defer limit.Stop()
	err := c.Wait()
	if noMode == nil {
		// runuser cannot put the terminal back after a kill.
		unix.IoctlSetTermios(fd, setTermios, mode)
	}
	return err
}

// connectLimit is long enough to read, to answer, and to approve.
const connectLimit = 10 * time.Minute

func busy(address string) bool {
	l, err := net.Listen("tcp", address)
	if err == nil {
		l.Close()
	}
	return errors.Is(err, syscall.EADDRINUSE)
}

func get(ctx context.Context, url, ip string) (int, []byte, error) {
	t := http.DefaultTransport.(*http.Transport).Clone()
	t.DisableKeepAlives = true
	if ip != "" {
		t.Proxy = nil
		t.DialContext = func(ctx context.Context, network, addr string) (net.Conn, error) {
			_, port, err := net.SplitHostPort(addr)
			if err != nil {
				return nil, err
			}
			return (&net.Dialer{}).DialContext(ctx, network, net.JoinHostPort(ip, port))
		}
	}
	// The first call waits until the certificate is there. A short limit would start the order again.
	t.TLSHandshakeTimeout = time.Minute
	c := http.Client{Transport: t, Timeout: time.Minute,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return 0, nil, err
	}
	r, err := c.Do(req)
	if err != nil {
		return 0, nil, err
	}
	defer r.Body.Close()
	body, err := io.ReadAll(io.LimitReader(r.Body, 4096))
	return r.StatusCode, body, err
}

func sleep(ctx context.Context, d time.Duration) error {
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-time.After(d):
		return nil
	}
}

func (w *World) ink(code, text string) string {
	if !w.OutTerminal || w.Getenv("NO_COLOR") != "" {
		return text
	}
	return "\x1b[" + code + "m" + text + "\x1b[0m"
}

func (w *World) bold(text string) string   { return w.ink("1", text) }
func (w *World) yellow(text string) string { return w.ink("33", text) }
func (w *World) ok(text string)            { fmt.Fprintln(w.Out, w.ink("32", "✓")+" "+text) }

// ask reads one line. It takes nothing after the line, because the next program reads the same terminal.
func (w *World) ask(ctx context.Context, question string) (string, error) {
	fmt.Fprint(w.Out, question)
	type answer struct {
		line string
		err  error
	}
	got := make(chan answer, 1)
	go func() {
		var line []byte
		for b := make([]byte, 1); ; {
			n, err := w.In.Read(b)
			if n == 1 && b[0] == '\n' {
				got <- answer{line: string(line)}
				return
			}
			line = append(line, b[:n]...)
			if err != nil {
				got <- answer{err: err}
				return
			}
		}
	}()
	select {
	case <-ctx.Done():
		return "", errStopped
	case a := <-got:
		if a.err != nil {
			return "", errStopped
		}
		return strings.TrimSpace(a.line), nil
	}
}

// yes asks a question whose default is yes.
func (w *World) yes(ctx context.Context, question string) (bool, error) {
	for {
		a, err := w.ask(ctx, w.bold(question)+" [Y/n] ")
		if err != nil {
			return false, err
		}
		switch strings.ToLower(a) {
		case "", "y", "yes":
			return true, nil
		case "n", "no":
			return false, nil
		}
	}
}

// installLog keeps the output of install.sh, and shows only that it waits for requests: that can take 2 minutes.
type installLog struct {
	out  io.Writer
	all  bytes.Buffer
	line int // where the line that is not complete starts
}

func (l *installLog) Write(p []byte) (int, error) {
	l.all.Write(p)
	for {
		line, _, whole := bytes.Cut(l.all.Bytes()[l.line:], []byte("\n"))
		if !whole {
			return len(p), nil
		}
		l.line += len(line) + 1
		if text, ok := bytes.CutPrefix(line, []byte("waiting for ")); ok {
			fmt.Fprintf(l.out, "  Waiting for %s\n", text)
		}
	}
}

// lateWriter keeps what it gets for a short time. A command that ends quickly then shows nothing.
type lateWriter struct {
	mu    sync.Mutex
	to    io.Writer
	kept  bytes.Buffer
	live  bool
	timer *time.Timer
}

func (l *lateWriter) after(d time.Duration) { l.timer = time.AfterFunc(d, l.show) }
func (l *lateWriter) stop()                 { l.timer.Stop() }

func (l *lateWriter) show() {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.live = true
	l.kept.WriteTo(l.to)
}

func (l *lateWriter) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.live {
		return l.to.Write(p)
	}
	return l.kept.Write(p)
}
