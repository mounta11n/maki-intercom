# intercom — portable (non-maki) endpoints

The main plugin (`plugin/intercom.lua`) connects **maki** sessions to each
other. This directory adds a small, dependency-free **Python 3** daemon that
speaks the *exact same wire protocol*, so a maki session and a non-maki agent
(picoclaw, crush, Claude Code, OpenCode, …) can talk to each other on the same
machine — and, with the built-in TCP bridge, across machines.

It was validated with Claude Code as a worker and PicoClaw as a remote sender.

## Why a separate daemon?

The Lua plugin hard-codes one thing that is specific to maki: how an *incoming*
message reaches the agent (`maki.session.prompt`). Everything else — the socket
path convention, the one-JSON-object-per-line framing, the message schema, the
ASCII box — is plain and portable. `intercom.py` keeps that wire format
byte-compatible and replaces only the injection step with a pluggable seam.

## Wire compatibility

- Same socket directory: `~/.local/state/maki/intercom/<name>.sock`
  (override with `INTERCOM_DIR`).
- Same message schema: `{from, to, type, content, ts, id?, reply_to?}`,
  `type` in `{task, reply, question, status}`.
- Same framed box on receipt (same `┌─ 📥 ← …` rendering).

A real maki session with the plugin loaded can therefore `intercom(...)` a
message straight into a Python endpoint, and vice-versa.

## Install

`intercom.py` is a single file using only the Python standard library (3.6+).

```sh
cp intercom.py ~/.local/bin/intercom
chmod +x ~/.local/bin/intercom
```

## Usage

`<name>` defaults to the basename of the current working directory, exactly
like the plugin (so two agents in different project dirs can address each other
by project name).

### 1. An endpoint receives messages

Choose how an incoming message should reach your agent (`--inject`):

| mode | where the message goes | good for |
|------|------------------------|----------|
| `file` | appended to an inbox file (default) | an agent that polls a file |
| `cmd`  | a shell command, message on **stdin** + fields in `$INTERCOM_*` | Claude Code, any CLI |
| `tmux` | `tmux send-keys` into a named session | interactive TUIs (crush, …) |

```sh
# Claude Code as a worker: answer with `claude -p`, reply over intercom.
intercom listen --me claude-worker --inject cmd --inject-target ./claude-worker.sh

# A file-inbox endpoint (e.g. PicoClaw polls inbox-pico.log on a heartbeat).
intercom listen --me pico --inject file --inbox /tmp/inbox-pico.log

# A tmux TUI worker.
intercom listen --me crush --inject tmux --inject-target crush
```

### 2. Send a message

```sh
intercom send --me pico --to claude-worker --type task \
  --content "Run the test suite and report the failing test names."
```

Reply to a task:

```sh
intercom send --me claude-worker --to pico --type reply --reply-to a31f02 \
  --content "Two failures: test_login_refresh, test_retry_budget."
```

### 3. Cross-host: the TCP bridge

Unix sockets are same-machine. To reach an endpoint on another host, expose it
over TCP and send with `--tcp`:

```sh
# on the host that runs the worker:
intercom bridge --listen 0.0.0.0:19730 --to ~/.local/state/maki/intercom/claude-worker.sock

# from any other host:
intercom send --me pico --to claude-worker --type task \
  --content "hello" --tcp 192.168.1.53:19730
```

The bridge forwards one JSON message per connection verbatim in both
directions. The trust boundary is your network: like the local sockets, there
is no authentication — bind the bridge to a loopback or a trusted LAN interface.

## The `cmd` injection seam

With `--inject cmd`, the framed message arrives on stdin and every field is
exported so the handler can reply with the right task id without parsing the
box:

```
INTERCOM_FROM, INTERCOM_TO, INTERCOM_TYPE, INTERCOM_ID, INTERCOM_REPLY_TO, INTERCOM_CONTENT
```

See `examples/claude-worker.sh` for a complete worker.

## Picking it up from PicoClaw / crush

These harnesses have no persistent in-process prompt queue like maki, so the
simplest reliable receive path is the **file inbox**: run `intercom listen
--inject file` for the agent, and have the agent (or a cron/heartbeat tick)
drain the inbox file. The box text is already formatted for the agent to read.

## Differences from the Lua plugin (by design)

- No in-memory task registry across the CLI boundary (each `send` is a fresh
  process). Task tracking is the caller's job, or use `status` to list peers.
- `--tcp` and `bridge` are additions; the plugin stays Unix-socket only.
- Box wrapping is a simpler cell-width aware wrap (no terminal reflow).

## License

MIT (same as the parent project).
