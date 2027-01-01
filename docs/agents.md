# Use Agent Sign with Claude Code and Codex

Connect Claude Code or the Codex CLI to the relay, so that its `ssh` and `git commit -S` ask on your iPhone or your Mac.
Agent Sign is not a product of Anthropic or OpenAI.

## Connect

[The one command](operations.md#install-with-one-command) connects your agents at its end. To do it later, or for another
user, run this as the user that runs the agent. Do not use `sudo`:

```sh
agent-sign connect
```

Then start your agent again from a new login. A relay on a Mac has
[other steps](../relay/README.md#agents-only-or-everything).

| Command | What it does |
|---|---|
| `agent-sign connect` | Shows the agents that it finds, connects the ones that you choose, and asks for a test commit |
| `agent-sign connect --choose` | Asks for each agent. A no also takes back what it changed for that agent. |
| `agent-sign connect --agents claude,codex` | Connects only these agents, and does not ask about the others |
| `agent-sign connect --status` | Shows the state of each agent, and changes nothing |
| `agent-sign connect --undo` | Takes back its own changes. Your later changes stay. |

It writes these settings, and only for an agent that you have:

| Agent | What it writes |
|---|---|
| Claude Code | `SSH_AUTH_SOCK` in `~/.claude/settings.json`, and the file `~/.claude/rules/agent-sign.md` |
| Codex | A marked part at the end of `~/.codex/config.toml` and of `~/.codex/AGENTS.md` |
| Grok Build, Cursor, OpenCode, Pi, Amp, GitHub Copilot CLI, Antigravity | One file with the text of [What to tell your agent](#what-to-tell-your-agent) |
| Your shell | One line in its startup file. It sets `SSH_AUTH_SOCK` only when it is empty, so a forwarded agent still works. |
| Git | The settings of `agent-sign-git-setup`. It asks first when you already sign with another key. |

The settings of git and of your shell count for all agents. So an agent that you leave out can still ask your device.
Its own files stay as they were.

When your login already uses another SSH agent, it asks before your login and your agents get this one.
After a "no", and with `--yes`, your SSH agent stays.

A request waits for 60 seconds. For many logins to one server, use
[SSH access for a chosen time](../contrib/README.md).

## By hand

1. As the user of the agent, set `SSH_AUTH_SOCK` to `/run/agent-sign/agent.sock` and run `agent-sign-git-setup`.
2. Log in again as that user. This command lists the paired keys, and sends no request:

   ```sh
   ssh-add -l
   ```

3. Start your agent again from that login.

## Before you change a sandbox

Both agents have a sandbox that can block the socket of the relay. The settings below let `git commit -S` and `ssh` run
outside it. `agent-sign connect` writes only the one for `git commit -S`, and only after a clear yes. **They open a way out of the sandbox.** A git hook, or an option such as `ProxyCommand` of `ssh`, also after
the host name, can start any program there, before Agent Sign asks you. The same is true when you approve one such command.
Agent Sign guards the keys, not the sandbox. When you need a strict sandbox, do not use these settings. Then signing and
`ssh` do not work inside it. In Claude Code, use the Manual permission mode too: other modes, or a saved allow
rule, can let a command out of the sandbox with no question.

## Claude Code

By default, the sandbox is off, and commands get the environment of Claude Code. Then you need no other setting. If a
service or an app starts Claude Code, put this into `~/.claude/settings.json`:

```json
{ "env": { "SSH_AUTH_SOCK": "/run/agent-sign/agent.sock" } }
```

If you use `/sandbox`, it blocks the socket. Let only these commands run outside it. `server` is your server:

```json
{ "sandbox": { "excludedCommands": ["git commit -S *", "ssh server *"] } }
```

A command with `cd`, `$(...)`, or a heredoc can stay in the sandbox. Do not use `allowAllUnixSockets` for this. It opens
every socket, also the one of Docker.

## Codex

Codex passes `SSH_AUTH_SOCK` to its commands by default. But its default sandbox blocks the socket and the network, and
keeps `.git` read-only. When Codex asks to run `ssh` or `git commit -S` outside the sandbox, approve that one command.

To skip this question, put rules into `~/.codex/rules/default.rules`, and start Codex again:

```python
prefix_rule(pattern = ["git", "commit", "-S"], decision = "allow")
prefix_rule(pattern = ["ssh", "server"], decision = "allow")
```

## What to tell your agent

Put this into `CLAUDE.md` or `AGENTS.md`:

```text
- Sign commits with `git commit -S -m "<message>"`. Run it as a command of its own, with no `cd` or `&&`.
- `ssh` and `git commit -S` wait up to 60 seconds for a person to approve. Wait until the command ends.
- A denial is an answer. After a denial or no answer, stop and tell me. Do not try again in a loop.
- Do not turn signing off. Do not change SSH_AUTH_SOCK or the git signing settings.
```

## If nothing appears

First run `agent-sign connect --status`. It names the problem.

| You see | Do this |
|---|---|
| `ssh-add -l` works in your shell, but not in the agent | The sandbox blocks the socket. Use the settings above. |
| `SSH_AUTH_SOCK is not set` | Log in again, and start the agent from that login. |
| `Permission denied` for the socket | Log in again, so that the group `agent-sign` counts. An old `tmux` server keeps the old groups. |

[Troubleshooting](operations.md#no-notification-or-no-card) has more, for example when the iPhone stays quiet.
