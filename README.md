<p align="center">
  <img alt="" src="docs/brand/tile.svg" width="88">
</p>

<h1 align="center">Agent Sign</h1>

<p align="center">
  Your coding agent asks before it logs in with SSH or signs a Git commit.<br>
  You approve on your iPhone or your Mac. The keys never leave your device.
</p>

<p align="center">
  <a href="https://apps.apple.com/app/id6853362989"><img alt="Download on the App Store" src="docs/images/app-store.svg" height="44"></a>
</p>

<p align="center">
  <a href="#start">Start</a> ·
  <a href="docs/agents.md">Claude Code and Codex</a> ·
  <a href="SECURITY.md">Security</a> ·
  <a href="docs/operations.md">Guide</a>
</p>

<p align="center">
  <img alt="A MacBook and an iPhone show the same request: sign a Git commit, with Deny and Approve" src="docs/images/hero.png" width="800">
</p>

## What you see

<p align="center">
  <img alt="An iPhone shows an SSH login to a host that it does not know, with a warning" src="docs/images/unknown-host-iphone.png" width="300">
</p>

- **Git commits and tags.** You see the message, the author, and the changed files. Your device checks that this is
  exactly what it signs.
- **SSH logins.** You see the user and the key of the host. Your device warns you when it does not know that key.
- **SSH access for a chosen time.** You allow new logins for 15 minutes, 1 hour, 4 hours, or 8 hours, with one
  approval.
- **Reported details.** Your device cannot check this text. It comes from the server, so it stands apart.

You approve with Face ID, Touch ID, or a YubiKey. On a Mac, a key can also accept your login password, if you choose
that. No answer means no signature.

## How it works

<p align="center">
  <picture>
    <source media="(max-width: 600px) and (prefers-color-scheme: dark)" srcset="docs/images/flow-narrow-dark.png">
    <source media="(max-width: 600px)" srcset="docs/images/flow-narrow-light.png">
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/flow-dark.png">
    <img alt="The agent asks the relay with the ssh-agent protocol. The relay asks your iPhone over HTTPS. After you approve, the iPhone sends an ECDSA P-256 signature to the relay. The relay checks it and passes it on to the agent." src="docs/images/flow-light.png" width="832">
  </picture>
</p>

1. **The agent asks.** The relay is a Go program that speaks the `ssh-agent` protocol on a Unix socket. `ssh` and
   `git commit -S` find it through `SSH_AUTH_SOCK`, and send a `SIGN_REQUEST`. The relay reads the user of the caller
   from the kernel.
2. **The relay passes it on.** Your device gets the request over HTTPS. The relay signs each answer with its Ed25519
   key, which your device pinned when you paired. Your device signs each call with a key of its own, and a nonce stops
   a replay.
3. **Your device checks the bytes.**
   - **SSH:** it verifies the `session-bind@openssh.com` signature of the host key, and reads the user from the login
     data.
   - **Git:** it hashes the commit with SHA-512, and compares the result with the hash that it is asked to sign. It walks
     the Git tree objects to list the changed files.
4. **You approve, and the key signs.** On the iPhone, it is a P-256 key in the Secure Enclave. Each signature needs Face
   ID, and a new Face ID enrolment ends the key. A Mac uses its own Secure Enclave, or a YubiKey.
5. **The signature goes back the same way.** Your device sends it to the relay. The relay verifies it, and returns it to
   the agent on the socket. The agent never gets the key. After a denial, or 60 seconds with no answer, it gets `SSH_AGENT_FAILURE`.

The relay has no key that can sign a login or a commit. You host it, and there is no Agent Sign account.
[The design](docs/design.md) has the full protocol.

## One approval, or one for each login

You choose. A busy agent can run `ssh` many times in an hour. Approve each login, or allow access once for a chosen
time.

<p align="center">
  <picture>
    <source media="(max-width: 600px) and (prefers-color-scheme: dark)" srcset="docs/images/questions-narrow-dark.png">
    <source media="(max-width: 600px)" srcset="docs/images/questions-narrow-light.png">
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/questions-dark.png">
    <img alt="An example hour with 40 ssh commands: 40 questions when you approve each login, 1 question when you allow access for 1 hour" src="docs/images/questions-light.png" width="720">
  </picture>
</p>

This is an example hour. Each dot is one `ssh` command, and an orange dot asks you.
[SSH access for a chosen time](contrib/README.md) needs a setup on the relay machine and on the other server.

## Start

**Only want to look?** Install the [iPhone app](https://apps.apple.com/app/id6853362989) and tap **Try the demo**. It
needs no server.

For real requests, you need a Linux server with systemd, an iPhone with Face ID and iOS 17 or later, and
[Tailscale](https://tailscale.com) on both. Another https proxy works too. The relay also runs
[on a Mac](relay/README.md#macos).

1. **On the iPhone,** open the app and tap **Make keys**.

2. **On the server,** install the tools, and give the relay an https address. The last command prints it. When HTTPS
   certificates are off in your tailnet, it shows a page. Turn them on there.

   ```sh
   sudo apt install git curl openssh-client qrencode
   sudo tailscale serve --bg --https=443 http://127.0.0.1:7443
   ```

3. **Install the relay.** Put your address in the `install.sh` line. `build-vm` is a name for the relay. Replace
   `agent` with the user that runs your agent. The user must exist. For an ARM server, replace `amd64` with `arm64` in
   each line.

   ```sh
   curl -fLO https://github.com/evanmroche/agent-sign/releases/download/v1.1.0/agent-sign-1.1.0-linux-amd64.tar.gz
   curl -fLO https://github.com/evanmroche/agent-sign/releases/download/v1.1.0/SHA256SUMS
   sha256sum --ignore-missing -c SHA256SUMS
   tar -xzf agent-sign-1.1.0-linux-amd64.tar.gz
   cd agent-sign-1.1.0-linux-amd64
   sudo ./install.sh build-vm https://build-vm.example.ts.net 127.0.0.1 agent
   sudo agent-sign health
   ```

   The last command prints `ok`.

4. **Pair.** This prints a link and a code. In the app, tap **Scan the code**.

   ```sh
   sudo agent-sign pair
   ```

5. **Connect your agent, and approve a test commit.** Keep the app open. Start with a new login as the user
   that runs your agent, here `agent`:

   ```sh
   sudo -iu agent
   echo 'export SSH_AUTH_SOCK=/run/agent-sign/agent.sock' >> ~/.profile
   . ~/.profile
   agent-sign-git-setup
   cd "$(mktemp -d)" && git init -q && git -c user.name=Test -c user.email=test@example.com commit --allow-empty -S -m "Test"
   ```

   `bash` does not read `~/.profile` when `~/.bash_profile` or `~/.bash_login` exists, and `zsh` reads `~/.zprofile`. Put
   the `export` line there in that case.

6. **Start your agent again from a new login.** [Claude Code and Codex](docs/agents.md) has the settings of each one. Then
   [install your public keys](docs/operations.md#where-each-key-is-trusted) on your servers and on GitHub.

**Keep the iPhone app open while your agent works.** Notifications for new requests need version 1.1 of the app or later.
On 2026-12-31, the App Store has version 1.0.

The Mac app needs macOS 14 or later. It is a [download](docs/operations.md#agent-sign-desk) too. You can also
[build every part from source](docs/operations.md#first-install), and
[check where a download comes from](docs/operations.md#check-a-download).

## Before you trust it

Agent Sign guards only its own keys. An agent that can read another SSH key or a token can use it with no question, so
remove those first. One approved login can run any command that its user can run. Read
[what Agent Sign does not protect](SECURITY.md#what-it-does-not-protect), and keep a second way in to each server.

Agent Sign is a personal project. It runs daily for one person, on one iPhone and one Mac. Read the code and
[the state of the reviews](SECURITY.md#reviews) before you give it real access. Answers to issues can take some time.

## Speed

Agent Sign adds about 20 milliseconds to a signed commit, before your network and the time that you take to read.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/commit-time-dark.png">
    <img alt="Median time of a commit: 10 ms unsigned, 21 ms with ssh-agent, 42 ms with Agent Sign" src="docs/images/commit-time-light.png" width="440">
  </picture>
</p>

Medians of 540 commits. A test phone on the same machine approved at once. Measure it with `e2e/run.sh measure`.

## More

| Read | For |
|---|---|
| [Guide](docs/operations.md) | Install, update, backup, lost devices, troubleshooting |
| [iPhone and Mac apps](app/README.md) | Each screen and setting, and how to build the apps |
| [Claude Code and Codex](docs/agents.md) | The settings of each agent |
| [Relay](relay/README.md) | Commands, config, banners, macOS |
| [SSH access for a chosen time](contrib/README.md) | Install it on your servers, and end open sessions when the time is over |
| [Design](docs/design.md) | How the parts talk to each other, and what each one checks |
| [Help](docs/support.md) · [Privacy](docs/privacy.md) | For the iPhone app |
| [Contribute](CONTRIBUTING.md) · [Changelog](CHANGELOG.md) | Issues and pull requests are welcome |

[MIT license](LICENSE)
