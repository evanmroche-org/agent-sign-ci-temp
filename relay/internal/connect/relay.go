package connect

import (
	"encoding/base64"
	"errors"
	"io/fs"
	"os"
	"os/user"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/evanmroche/agent-sign/relay/internal/agentclient"
	"github.com/evanmroche/agent-sign/relay/internal/sshwire"
)

// gitKeys are the comments of the git keys, as agent-sign-git-setup knows them.
var gitKeys = []string{"iphone-agent-sign-git", "mac-se-mac-git", "yubikey-yk-git"}

// relayState says whether this process can ask the relay for a git signature. fix is one line.
type relayState struct {
	ready    bool
	noAccess bool // the socket is there, but not for this login
	fix      string
	keys     []string // the public keys that it lists, in base64
}

const startRelay = "The relay does not run. Start it: sudo systemctl start agent-sign"

// checkRelay asks the relay for its list of keys. This sends no request to a device.
func (a *app) checkRelay() relayState {
	st, err := os.Stat(a.sock)
	switch {
	case errors.Is(err, fs.ErrPermission):
		return a.noAccess()
	case err != nil:
		// Without access to the folder, the relay is there too.
		if _, err := os.Stat(a.config); err == nil || errors.Is(err, fs.ErrPermission) {
			return relayState{fix: startRelay}
		}
		return relayState{fix: "No relay runs here. Install it with: sudo agent-sign setup"}
	case st.Mode()&fs.ModeSocket == 0:
		return relayState{fix: clean(a.sock, 200) + " is not a socket. Look at AGENT_SIGN_SOCK."}
	}
	reply, err := agentclient.RoundTrip(a.sock, []byte{11}, 5*time.Second) // SSH_AGENTC_REQUEST_IDENTITIES
	switch {
	case errors.Is(err, fs.ErrPermission):
		return a.noAccess()
	case errors.Is(err, syscall.ECONNREFUSED):
		return relayState{fix: startRelay}
	case err != nil:
		return relayState{fix: "The relay does not answer. Look at: sudo journalctl -u agent-sign"}
	}
	r := sshwire.NewReader(reply)
	kind, n := r.Byte(), r.Uint32()
	found := false
	var keys []string
	for i := uint32(0); i < n && r.Err() == nil; i++ {
		keys = append(keys, base64.StdEncoding.EncodeToString(r.String()))
		found = slices.Contains(gitKeys, string(r.String())) || found
	}
	switch {
	case kind != 12 || r.Done() != nil: // SSH_AGENT_IDENTITIES_ANSWER
		return relayState{fix: "The program at " + clean(a.sock, 200) + " is not the relay."}
	case n == 0:
		return relayState{fix: "No device is paired. Pair one with: sudo agent-sign pair"}
	case !found:
		return relayState{fix: "No paired device has a git key. Pair one with: sudo agent-sign pair"}
	}
	return relayState{ready: true, keys: keys}
}

// noAccess tells a login from before the group apart from a user who is not in the group.
func (a *app) noAccess() relayState {
	r := relayState{noAccess: true}
	if a.inGroup() {
		r.fix = "This login is older than your access. Log in again, then run: agent-sign connect"
	} else {
		r.fix = "This user has no access. Run: sudo usermod -aG agent-sign " + clean(a.user, 64) + ", then log in again."
	}
	return r
}

func (a *app) inGroup() bool {
	u, err := user.LookupId(strconv.Itoa(a.uid))
	if err != nil || a.gid < 0 {
		return false
	}
	ids, _ := u.GroupIds()
	return slices.Contains(ids, strconv.Itoa(a.gid))
}

// An oldProcess started before its user got the group. It keeps its old groups until it ends.
type oldProcess struct {
	name string
	pid  int
	more int
}

func (o oldProcess) next() string {
	switch o.name {
	case nameTmux:
		return "Close its sessions, then start it from a new login."
	case nameServices:
		return "Restart the server. Its services need it too."
	}
	return "Start it again from a new login."
}

const (
	nameTmux     = "tmux"
	nameServices = "systemd of this user"
)

// oldProcesses lists the programs of this user that cannot open the socket, one for each name.
func (a *app) oldProcesses() []oldProcess {
	if a.uid == 0 || a.gid < 0 {
		return nil
	}
	var out []oldProcess
	dirs, _ := filepath.Glob(filepath.Join(a.proc, "[0-9]*"))
	for _, dir := range dirs {
		pid, err := strconv.Atoi(filepath.Base(dir))
		if err != nil {
			continue
		}
		status, err := os.ReadFile(filepath.Join(dir, "status"))
		if err != nil || !a.lacksGroup(string(status)) {
			continue
		}
		cmdline, _ := os.ReadFile(filepath.Join(dir, "cmdline"))
		name := processName(strings.Split(strings.TrimRight(string(cmdline), "\x00"), "\x00"))
		if name == "" || slices.ContainsFunc(agents, func(ag agent) bool { return ag.name == name && a.isLeftOut(found{agent: ag}) }) {
			continue
		}
		if i := slices.IndexFunc(out, func(o oldProcess) bool { return o.name == name }); i >= 0 {
			out[i].pid = min(out[i].pid, pid)
			out[i].more++
			continue
		}
		out = append(out, oldProcess{name: name, pid: pid})
	}
	slices.SortFunc(out, func(x, y oldProcess) int { return x.pid - y.pid })
	return out
}

func (a *app) lacksGroup(status string) bool {
	mine, gid := false, strconv.Itoa(a.gid)
	groups := false
	for line := range strings.Lines(status) {
		key, value, _ := strings.Cut(line, ":")
		f := strings.Fields(value)
		switch key {
		case "Uid":
			mine = len(f) > 1 && f[1] == strconv.Itoa(a.uid)
		case "Gid":
			if len(f) > 1 && f[1] == gid {
				return false
			}
		case "Groups":
			groups = true
			if slices.Contains(f, gid) {
				return false
			}
		}
	}
	return mine && groups
}

// processName returns the name to show for a program that matters here, else "".
func processName(args []string) string {
	first := args[0]
	base := filepath.Base(first)
	if strings.HasPrefix(base, "tmux") { // a server can show itself as "tmux: server"
		return nameTmux
	}
	if base == "systemd" && slices.Contains(args, "--user") {
		return nameServices
	}
	if strings.Contains(first, "/claude/versions/") {
		return "Claude Code"
	}
	if (base == "node" || base == "bun" || base == "deno") && len(args) > 1 {
		base = strings.TrimSuffix(filepath.Base(args[1]), ".js")
	}
	if low := strings.ToLower(base); low == "t3" || strings.HasPrefix(low, "t3-code") || strings.HasPrefix(low, "t3code") {
		return "T3 Code"
	}
	for _, ag := range agents {
		if ag.bin == base {
			return ag.name
		}
	}
	return ""
}
