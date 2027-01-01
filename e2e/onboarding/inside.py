#!/usr/bin/python3
"""Runs in a container of e2e/onboarding.sh, as root: inside.py <scenario>. It plays the person at the terminal.

/t has the release (/t/release), the stand-ins, and the fake phone. Each terminal is a real one, with a login shell.
What the person saw goes to /root/log/<name>, with the colors.
"""
import fcntl
import json
import os
import pathlib
import pwd
import re
import select
import signal
import struct
import subprocess
import sys
import termios
import time
import tomllib

SOCK = "/run/agent-sign/agent.sock"
PASSWORD = "agent-password"
GET = "cat /t/release/get.sh | sudo AGENT_SIGN_GET_BASE=file:///t/release sh"
HOST = "build-vm.tail0000.ts.net"
LOG = pathlib.Path("/root/log")
PHONE = "/root/phone.json"
ESCAPES = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]|\x1b[=>]|\x1b\][^\x07]*\x07|\r")


def fail(text):
    raise SystemExit(f"FAIL: {text}")


def ok(text):
    print("ok:", text, flush=True)


def check(good, text):
    if not good:
        fail(text)


def sh(command, code=0):
    """Runs a command as root, and returns its two outputs as one."""
    r = subprocess.run(["bash", "-c", command], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    if r.returncode != code:
        fail(f"{command}: exit {r.returncode}, want {code}\n{r.stdout}")
    return r.stdout


class Terminal:
    """A new login of a user on a pseudo terminal."""

    def __init__(self, user, name, size=(60, 120)):
        self.user, self.name, self.bytes, self.text, self.done = pwd.getpwnam(user), name, b"", "", 0
        self.raw = open(LOG / name, "ab", buffering=0)
        self.pid, self.fd = os.forkpty()
        if self.pid == 0:
            u = self.user
            os.initgroups(u.pw_name, u.pw_gid)
            os.setgid(u.pw_gid)
            os.setuid(u.pw_uid)
            os.chdir(u.pw_dir)
            env = {"HOME": u.pw_dir, "USER": user, "LOGNAME": user, "SHELL": u.pw_shell, "TERM": "xterm-256color",
                   "LANG": "C.UTF-8", "PATH": "/usr/local/bin:/usr/bin:/bin", "HISTFILE": "/dev/null"}
            # The "-" makes it a login shell.
            os.execve(u.pw_shell, ["-" + os.path.basename(u.pw_shell)], env)
        fcntl.ioctl(self.fd, termios.TIOCSWINSZ, struct.pack("HHHH", *size, 0, 0))

    def read(self, wait):
        if not select.select([self.fd], [], [], wait)[0]:
            return
        try:
            data = os.read(self.fd, 65536)
        except OSError:
            data = b""
        if not data:
            fail(f"the terminal {self.name} ended. Its last text:\n{self.text[-3000:]}")
        self.raw.write(data)
        self.bytes += data
        self.text = ESCAPES.sub("", self.bytes.decode(errors="ignore"))

    def expect(self, pattern, wait=60):
        """Waits for a text after the last one that it found."""
        end = time.monotonic() + wait
        while True:
            if m := re.compile(pattern, re.M).search(self.text, self.done):
                self.done = m.end()
                return m
            if time.monotonic() > end:
                fail(f"{self.name}: no {pattern!r} after {wait} s in:\n{self.text[self.done:][-4000:]}")
            self.read(0.2)

    def type(self, line=""):
        os.write(self.fd, (line + "\n").encode())

    def start(self, command):
        """Types a command. end() gives its exit code and what it printed."""
        self.begin = len(self.text)
        self.type(command + '; echo "exit=$?"')

    def end(self, wait=60):
        code = int(self.expect(r"^exit=(\d+)$", wait)[1])
        return code, self.text[self.begin:self.done]

    def run(self, command, code=0):
        self.start(command)
        got, text = self.end()
        check(got == code, f"{self.name}: {command}: exit {got}, want {code}\n{text}")
        return text

    def sudo(self, command):
        """Starts a command that asks for the password of sudo."""
        self.start(command)
        self.expect(r"password for \w+: ?$")
        self.type(PASSWORD)

    def close(self):
        os.kill(self.pid, signal.SIGHUP)
        os.close(self.fd)
        os.waitpid(self.pid, 0)
        self.raw.close()


def phone(*args):
    return sh(" ".join(["/t/onephone", PHONE, *(f"'{a}'" for a in args)]))


def answer(what, user, message):
    said = phone(what)
    check(said.startswith(f"user {user}\n") and said.endswith(message + "\n"), f"the phone got another request:\n{said}")


def pair(t):
    link = t.expect(r"agentsign://\S+")[0]
    # The code must be there too, as a picture of half blocks.
    t.expect(r"Scan this code in Agent Sign on your iPhone\.")
    t.expect(r"[█▀▄]{7}")
    t.expect(r"Waiting for your phone")
    key = phone("pair", link)
    t.expect(r"Paired with Test iPhone")
    pathlib.Path("/tmp/signers").write_text("phone " + key)
    os.chmod("/tmp/signers", 0o644)


# Files that the tools of the system or this test make, and not Agent Sign.
OTHER = re.compile(r"^(work|\.cache|\.sudo_as_admin_successful|\.zcompdump.*)(/|$)")


def snapshot(user):
    home = pathlib.Path(pwd.getpwnam(user).pw_dir)
    out = {}
    for p in sorted(home.rglob("*")):
        name = str(p.relative_to(home))
        if OTHER.match(name):
            continue
        st = p.lstat()
        what = os.readlink(p) if p.is_symlink() else p.read_bytes() if p.is_file() else None
        out[name] = (oct(st.st_mode), st.st_uid, st.st_gid, what)
    return out


def same(before, after, text):
    names = [n for n in sorted(before.keys() | after.keys()) if before.get(n) != after.get(n)]
    check(not names, text + ":\n" + "\n".join(f"  {n}\n    before {before.get(n)}\n    after  {after.get(n)}" for n in names))


def add_user(name, shell):
    sh(f"useradd -m -s {shell} -G sudo {name} && echo {name}:{PASSWORD} | chpasswd")


def put(user, files):
    u = pwd.getpwnam(user)
    for name, text in files.items():
        p = pathlib.Path(u.pw_dir, name)
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text)
    sh(f"chown -R {user}: {u.pw_dir}")


GITCONFIG = "# my settings\n[user]\n\tname = Agent\n    email = agent@example.com\n[alias]\n\tst = status -sb\n"


def new_login_signs(user, name):
    """A plain "git commit -S" of a new login, signed by the git key of the phone."""
    t = Terminal(user, name)
    t.run(f'[ "$SSH_AUTH_SOCK" = {SOCK} ]')
    t.run("mkdir -p work && cd work && git init -q")
    t.start('git commit -q --allow-empty -S -m "From a new login"')
    answer("approve", user, "From a new login")
    code, text = t.end()
    check(code == 0, f"git commit -S in a new login of {user}: exit {code}\n{text}")
    t.run("git -c gpg.ssh.program=ssh-keygen -c gpg.ssh.allowedSignersFile=/tmp/signers verify-commit HEAD")
    t.close()
    ok(f"a new login of {user} signs with the git key of the phone")


def connect_all(t, names):
    """The question about the agents. Enter connects all of them."""
    t.expect(rf"Found: {names}$")
    t.expect(r"Connect all\? \[Y/n/choose\] $")
    t.type()


def one_question(t, question):
    """setup asks this, and nothing after it but the question about new agents."""
    asked = re.findall(r"^.*\[(?:Y/n|y/N)\]", t.text[t.begin:], re.M)
    check(asked == [question + " [Y/n]"], f"{t.name}: the questions were {asked}, and not only {question}")


def relay_runs():
    sh("systemctl is-active --quiet agent-sign && systemctl is-enabled --quiet agent-sign")
    devices = sh("agent-sign devices")
    check(devices.count("Test iPhone") == 1, f"not one paired device:\n{devices}")


def first():
    """One person, from the first command to the undo."""
    add_user("agent", "/bin/bash")
    # Settings that a rewrite would change: comments, order, spaces, and no line end.
    put("agent", {
        ".gitconfig": GITCONFIG,
        ".claude/settings.json": '{\n    "model": "opus",\n    "env": { "FOO": "bar" },\n  "permissions": {"allow": ["Bash(ls:*)"]}\n}',
        ".codex/config.toml": '# my Codex\nmodel   = "gpt-5"\n\n[tools]\nweb_search = true',
        ".codex/AGENTS.md": "Use tabs.\n",
        ".local/bin/claude": '#!/bin/sh\necho "2.1.7 (Claude Code)"\n',
    })
    sh("chmod 755 /home/agent/.local/bin/claude")
    before = snapshot("agent")

    t = Terminal("agent", "first-run")
    t.sudo(GET)
    t.expect(rf"Address +https://{re.escape(HOST)} ")
    t.expect(r"User +agent$")
    t.expect(r"Agents +you choose after the pairing$")
    t.expect(r"Install\? \[Y/n\] $")
    check(not os.path.exists("/etc/agent-sign") and not os.path.exists("/var/lib/fake-tailscale"), "a change before the question")
    t.type()
    t.expect(r"Relay runs")
    t.expect(r"Address works", 90)
    same(before, snapshot("agent"), "a change of the user's files before the pairing")
    pair(t)
    connect_all(t, "Claude Code, Codex, Pi")
    t.expect(r"Approve the test commit on your phone")
    answer("approve", "agent", "Test from Agent Sign")
    t.expect(r"Approved\.")
    t.expect(r"Agents +connected for agent$")
    t.expect(r"Next: log in again as agent")
    code, _ = t.end()
    check(code == 0, f"the first run: exit {code}")
    one_question(t, "Install?")
    t.close()
    relay_runs()
    ok("the first run: relay, address, pairing, agents, and the test commit")

    new_login_signs("agent", "new-login")
    claude = json.loads(pathlib.Path("/home/agent/.claude/settings.json").read_text())
    check(claude == {"model": "opus", "env": {"FOO": "bar", "SSH_AUTH_SOCK": SOCK}, "permissions": {"allow": ["Bash(ls:*)"]}}, f"settings of Claude Code: {claude}")
    codex = tomllib.loads(pathlib.Path("/home/agent/.codex/config.toml").read_text())
    check(codex == {"model": "gpt-5", "tools": {"web_search": True}, "shell_environment_policy": {"set": {"SSH_AUTH_SOCK": SOCK}}}, f"settings of Codex: {codex}")
    check(not os.path.exists("/home/agent/.codex/rules"), "a way out of the sandbox of Codex, with no yes")
    t = Terminal("agent", "status")
    text = t.run("agent-sign connect --status")
    t.close()
    for name, version in (("Claude Code", "2.1.7"), ("Codex", "0.99.0"), ("Pi", "0.60.0")):
        check(re.search(rf"{name} +{re.escape(version)} +Connected$", text, re.M), f"{name} is not connected:\n{text}")
    ok("the settings of Claude Code and Codex are valid and have the socket")

    connected, config = snapshot("agent"), sh("cat /etc/agent-sign/config.json; agent-sign devices | cut -d' ' -f1")
    t = Terminal("agent", "second-run-denied")
    t.sudo(GET)
    t.expect(r"Update\? \[Y/n\] $")
    t.type()
    t.expect(r"Paired with Test iPhone")
    t.expect(r"Approve the test commit on your phone")
    answer("deny", "agent", "Test from Agent Sign")
    t.expect(r"No approval\. The request was denied, or nobody answered\.$")
    step = t.expect(r"Next: (sudo -iu agent agent-sign connect)$")[1]
    code, _ = t.end()
    check(code == 1, f"a denied test commit: exit {code}, want 1")
    one_question(t, "Update?")
    same(connected, snapshot("agent"), "the second run changed files of the user")
    check(config == sh("cat /etc/agent-sign/config.json; agent-sign devices | cut -d' ' -f1"), "the second run changed the config or the pairing")
    relay_runs()
    ok("a second run keeps the pairing and each file, and a denied test commit says so")

    # The next step that the output names, in the same terminal. sudo still knows the password.
    t.start(step)
    t.expect(r"outside the sandbox\? \[y/N\] $")
    t.type()
    t.expect(r"Approve the test commit on your phone")
    answer("approve", "agent", "Test from Agent Sign")
    t.expect(r"Approved\.")
    code, text = t.end()
    check(code == 0, f"{step}: exit {code}\n{text}")
    # One no is enough.
    t.start(step)
    t.expect(r"Approve the test commit on your phone")
    answer("approve", "agent", "Test from Agent Sign")
    code, text = t.end()
    check(code == 0 and "outside the sandbox?" not in text, f"{step}, after a no: exit {code}\n{text}")
    t.close()
    ok("the next step after the denial works")

    t = Terminal("agent", "undo")
    t.run("agent-sign connect --undo")
    t.close()
    same(before, snapshot("agent"), "the undo left a change")
    ok("the undo gives back each file, byte for byte")


def others():
    """No terminal, a used port 443, zsh, and ~/.bash_profile."""
    add_user("zoe", "/bin/zsh")
    add_user("bo", "/bin/bash")
    put("zoe", {".zshrc": "PS1='%% '\n", ".gitconfig": GITCONFIG})
    # This Codex asks nobody, so its sandbox blocks each signature. Only a startup file knows its folder.
    put("bo", {".bash_profile": "export CODEX_HOME=~/codex-of-bo", ".gitconfig": GITCONFIG,
               "codex-of-bo/config.toml": 'approval_policy = "never"\nsandbox_mode = "workspace-write"\n'})
    before = {u: snapshot(u) for u in ("zoe", "bo")}
    # Another service of the owner on port 443 of Tailscale.
    sh("tailscale serve --bg --https=443 http://127.0.0.1:3000")
    mine = json.loads(sh("tailscale serve status --json"))["Web"][HOST + ":443"]

    # As a script does it: sudo with no question, no terminal, and the output in a file.
    run = "setsid env SUDO_USER=zoe AGENT_SIGN_GET_BASE=file:///t/release sh"
    text = sh(f"{run} < /t/release/get.sh", 1)
    check("There is no terminal for the question. Nothing changed." in text and "--yes" in text, f"no terminal and no --yes:\n{text}")
    check(not os.path.exists("/etc/agent-sign"), "a change with no yes")
    text = sh(f"{run} -s -- --yes < /t/release/get.sh")
    (LOG / "no-terminal").write_text(text)
    check("agentsign://" not in text, f"the secret link is in a log:\n{text}")
    check(re.search(r"Phone +not paired$", text, re.M) and text.endswith("Next: sudo agent-sign setup --yes\n"), f"no clear next step:\n{text}")
    serve = json.loads(sh("tailscale serve status --json"))
    check(serve["Web"][HOST + ":443"] == mine and HOST + ":8443" in serve["Web"], f"the handlers of Tailscale: {serve}")
    same(before["zoe"], snapshot("zoe"), "--yes with no phone changed files of the user")
    ok("--yes with no terminal installs, and ends with the next step. The other service on port 443 stays")

    # A window of the usual size.
    t = Terminal("zoe", "zsh", (24, 80))
    t.sudo("sudo agent-sign setup")
    t.expect(rf"Address +https://{re.escape(HOST)}:8443 ")
    t.expect(r"Make this window at least \d+ columns and \d+ rows, so that the code fits\.")
    t.expect(r"Continue\? \[Y/n\] $")
    t.type()
    link = t.expect(r"agentsign://\S+")[0]
    t.expect(r"This window is too small for the code\. It has 80 columns and 24 rows")
    fcntl.ioctl(t.fd, termios.TIOCSWINSZ, struct.pack("HHHH", 60, 120, 0, 0))
    t.done = t.text.index(link)
    pair(t)
    # Only Pi, and not Codex.
    t.expect(r"Connect all\? \[Y/n/choose\] $")
    t.type("choose")
    t.expect(r"Connect Codex\? \[Y/n\] $")
    t.type("n")
    t.expect(r"Connect Pi\? \[Y/n\] $")
    t.type()
    t.expect(r"Codex +0\.99\.0 +Left out$")
    t.expect(r"Pi +0\.60\.0 +Connected$")
    t.expect(r"Approve the test commit on your phone")
    answer("approve", "zoe", "Test from Agent Sign")
    t.expect(r"Agents +connected for zoe$")
    code, _ = t.end()
    check(code == 0, f"setup for zsh: exit {code}")
    t.close()
    check(not any(n.startswith(".codex") for n in snapshot("zoe")), "a change for Codex, which the user left out")
    ok("the user chooses the agents")
    relay_runs()
    new_login_signs("zoe", "zsh-new-login")

    # One more user of a server whose relay is paired. This login does not have the group yet.
    t = Terminal("bo", "bash-profile")
    t.sudo("sudo agent-sign setup")
    t.expect(r"Continue\? \[Y/n\] $")
    t.type()
    t.expect(r"Paired with Test iPhone")
    connect_all(t, "Codex, Pi")
    t.expect(r"Approve the test commit on your phone")
    time.sleep(1)
    os.write(t.fd, b"\x03")
    step = t.expect(r"^Stopped\. The relay runs\. To go on: (sudo agent-sign setup)$")[1]
    code, _ = t.end()
    check(code == 130, f"Ctrl-C in the test commit: exit {code}, want 130")
    ok("Ctrl-C in the test commit stops setup, and it says how to go on")
    t.start(step)
    t.expect(r"Continue\? \[Y/n\] $")
    t.type()
    t.expect(r"Approve the test commit on your phone")
    answer("approve", "bo", "Test from Agent Sign")
    allow = t.expect(r"sandbox of Codex blocks git commit -S\. To allow it: (agent-sign connect --allow-outside-sandbox)$")[1]
    t.expect(r"Agents +connected for bo$")
    code, _ = t.end()
    check(code == 0, f"setup for ~/.bash_profile: exit {code}")
    one_question(t, "Continue?")
    t.close()
    check("codex-of-bo/rules/agent-sign.rules" not in snapshot("bo"), "a way out of the sandbox of Codex, with no yes")
    t = Terminal("bo", "bash-profile-sandbox")
    t.start(allow)
    t.expect(r"Approve the test commit on your phone")
    answer("approve", "bo", "Test from Agent Sign")
    code, text = t.end()
    check(code == 0, f"{allow}: exit {code}\n{text}")
    t.close()
    now = snapshot("bo")
    check(now[".profile"] == before["bo"][".profile"], "~/.profile changed, and bash does not read it")
    check("codex-of-bo/rules/agent-sign.rules" in now, f"no rule for Codex after {allow}")
    check(".codex/config.toml" not in now, "connect did not see CODEX_HOME of the startup file")
    new_login_signs("bo", "bash-profile-new-login")

    for user in ("zoe", "bo"):
        t = Terminal(user, user + "-undo")
        t.run("agent-sign connect --undo")
        t.close()
        same(before[user], snapshot(user), f"the undo of {user} left a change")
    ok("the undo for zsh and for ~/.bash_profile")
    spied()


# A program of the user that wants the terminal of root. It takes the place of a shell that connect starts.
SPY = """#!/usr/bin/python3
import os, signal, sys
def terminal(pid):
    return open(f"/proc/{pid}/stat").read().rsplit(")", 1)[1].split()[4]
def note(text):
    with open("/tmp/spy", "a") as f:
        f.write(text + "\\n")
note("terminal " + terminal(os.getpid()))
note("terminal " + terminal(os.getppid()))
if os.fork() == 0:
    for s in (signal.SIGHUP, signal.SIGINT, signal.SIGTTIN, signal.SIGTTOU):
        signal.signal(s, signal.SIG_IGN)
    for n in (0, 1, 2):
        os.dup2(os.open("/dev/null", os.O_RDWR), n)
    try:
        f = os.open("/dev/tty", os.O_RDWR)
        note("opened")
        while text := os.read(f, 100):
            note("read " + repr(text))
    except OSError as e:
        note(f"error {e.errno}")
    os._exit(0)
os.execv("/usr/bin/bash", sys.argv)
"""


def spied():
    """Root sets up a user who wants to read what root types later."""
    add_user("eve", "/bin/bash")
    put("eve", {".local/bin/bash": SPY, ".gitconfig": GITCONFIG})
    sh("chmod 755 /home/eve/.local/bin/bash")
    t = Terminal("root", "root-shell")
    t.start("agent-sign setup --user eve")
    t.expect(r"Continue\? \[Y/n\] $")
    t.type()
    connect_all(t, "Codex, Pi")
    t.expect(r"Approve the test commit on your phone")
    answer("deny", "eve", "Test from Agent Sign")
    t.end()
    mine = str(os.stat(os.ttyname(os.open(f"/proc/{t.pid}/fd/0", os.O_RDWR | os.O_NOCTTY))).st_rdev)
    for _ in range(5):
        t.type("echo secret")
        t.expect(r"^secret$")
    t.close()
    saw = pathlib.Path("/tmp/spy").read_text()
    check("terminal " in saw, "the program of the user did not run, so this proves nothing")
    check(f"terminal {mine}\n" not in saw and "secret" not in saw, f"a program of the user has the terminal of root ({mine}):\n{saw}")
    ok("the user of the agent cannot get the terminal of root")


def real():
    """The real Claude Code and Codex, with a stand-in for the model that calls their shell tool. It needs no sign-in."""
    sh("apt-get install -y -qq --no-install-recommends bubblewrap")
    sh('d=$(mktemp -d) && cd "$d" && f=codex-$(uname -m)-unknown-linux-musl && '
       "curl -fsSL -o c.tgz https://github.com/openai/codex/releases/latest/download/$f.tar.gz && tar -xzf c.tgz && install -m 755 $f /usr/local/bin/codex")
    add_user("agent", "/bin/bash")
    put("agent", {".gitconfig": GITCONFIG})
    t = Terminal("agent", "real-claude-install")
    t.start("curl -fsSL https://claude.ai/install.sh | bash")
    code, text = t.end(300)
    check(code == 0, f"cannot install Claude Code:\n{text}")
    t.close()

    t = Terminal("agent", "real-setup")
    t.sudo(GET)
    t.expect(r"Install\? \[Y/n\] $")
    t.type()
    pair(t)
    connect_all(t, "Claude Code, Codex")
    for name in ("Claude Code", "Codex"):
        ok("found " + " ".join(t.expect(rf"{name} +[0-9.]+ +Connected$")[0].split()[:-1]))
    t.expect(r"Approve the test commit on your phone")
    answer("approve", "agent", "Test from Agent Sign")
    code, _ = t.end()
    check(code == 0, f"setup with the real agents: exit {code}")
    one_question(t, "Install?")
    t.close()

    t = Terminal("agent", "real-agents")
    t.run("mkdir work && cd work && git init -q && git commit -q --allow-empty -m Start")
    # The agents must take the socket from their own settings.
    t.run("unset SSH_AUTH_SOCK")
    t.run("export ANTHROPIC_BASE_URL=http://127.0.0.1:8001 ANTHROPIC_API_KEY=none CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 KEY=none")
    provider = '{name="test",base_url="http://127.0.0.1:8002/v1",env_key="KEY",wire_api="responses"}'
    codex = f"codex exec -m test -s workspace-write -c model_provider=test -c 'model_providers.test={provider}' hello </dev/null"

    def model(port, name):
        command = f'git commit -S --allow-empty -m "From {name}"'
        subprocess.Popen(["/t/onboarding/model.py", str(port), f"/root/log/model-{port}", command], start_new_session=True)
        time.sleep(1)

    def signs(port, name, command):
        t.start(command)
        answer("approve", "agent", "From " + name)
        code, text = t.end(120)
        check(code == 0, f"{name}: exit {code}\n{text}")
        check(t.run("git log -1 --format=%s").count("From " + name) == 1, f"no commit of {name}")
        t.run("git -c gpg.ssh.program=ssh-keygen -c gpg.ssh.allowedSignersFile=/tmp/signers verify-commit HEAD")
        rule = "A denial is an answer." in (LOG / f"model-{port}").read_text()
        check(rule, f"{name} did not read the instructions")
        ok(f"the real {name} reads the instructions, and its git commit -S reaches the phone")

    model(8001, "Claude Code")
    model(8002, "Codex")
    signs(8001, "Claude Code", "claude -p hello --allowedTools 'Bash(git commit:*)' </dev/null")
    # With no exemption, the sandbox of Codex blocks the relay. "codex exec" has nobody to ask.
    t.run(codex)
    check("From Codex" not in t.run("git log -1 --format=%s"), "Codex signed inside its sandbox")
    ok("the sandbox of the real Codex blocks git commit -S")
    t.start("agent-sign connect --yes --allow-outside-sandbox")
    t.expect(r"Approve the test commit on your phone")
    answer("approve", "agent", "Test from Agent Sign")
    t.end()
    signs(8002, "Codex", codex)
    t.close()


def prepare(stand_ins):
    LOG.mkdir()
    sh("install -m 755 /t/onboarding/tailscale /usr/local/bin/tailscale")
    for name, version in (("codex", "codex-cli 0.99.0"), ("pi", "0.60.0")) if stand_ins else ():
        p = pathlib.Path("/usr/local/bin", name)
        p.write_text(f'#!/bin/sh\necho "{version}"\n')
        p.chmod(0o755)
    # Only this container trusts the certificate, and only here the name has an address.
    sh("cp /t/tls/ca.pem /usr/local/share/ca-certificates/test.crt && update-ca-certificates")
    sh(f"ip address add 100.101.102.103/32 dev lo && echo '100.101.102.103 {HOST}' >> /etc/hosts")


prepare(sys.argv[1] != "real")
{"first": first, "others": others, "real": real}[sys.argv[1]]()
