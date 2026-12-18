# maki-intercom

Agent-to-agent messaging between [maki](https://github.com/tontinton/maki) sessions on the same machine.

Every maki session listens on a Unix socket named after its project directory. The plugin adds an `intercom` tool, a `/intercom` status command and a prompt hint that teaches agents how to handle incoming messages. Messages arrive as framed boxes, so the agent — and you — can tell them apart from typed input:

```
┌─ 📥 ← agent-gateway ──────────────────────────────────────┐
│ [task #a31f02]                                            │
│ Please run the migration and report the row count.        │
└───────────────────────────────────────────────────────────┘
```

## Demo

[![maki-intercom demo](demo.gif)](https://asciinema.org/a/1275031)

Two `maki-fork` sessions in separate directories take a task each — a read-only audit over ssh and
a web research question — and report back with `type=status` and `type=reply`. Every message shows
up as a framed box in the sender's and the receiver's pane. The [recording](https://asciinema.org/a/1275031)
is two minutes; the GIF above is cut from it.

## Requirements

- maki 0.7.4 or newer
- Linux or macOS (Unix domain sockets)

## Install

Add the package to `~/.config/maki/init.lua`:

```lua
maki.pack.add({
  "https://github.com/mounta11n/maki-intercom",
})
```

Restart maki and approve the permissions it asks for. The entry file lives in `plugin/intercom.lua`; there is nothing else to wire up.

## Usage

The `intercom` tool takes four fields:

| Field       | Type   | Description                                                        |
|-------------|--------|--------------------------------------------------------------------|
| `to`        | string | Target session's current display name, or its session id (see below) |
| `content`   | string | Message body; markdown is fine                                     |
| `type`      | string | `task` (default), `reply`, `question` or `status`                  |
| `reply_to`  | string | Task id for a `reply` or `status`                                  |

The target name is the other session's current display name: its title (what `/rename` sets, or the auto-generated title), else the basename of its working directory. Only the current name resolves: after a rename, the old name no longer works. A session id (shown as `(from <id>)` in a received box header) always works, and a full path is reduced to its basename. If several live sessions share a name, the send errors and lists them (model, cwd, dates, id); ask the user which one via the `question` tool, then resend with `to` set to that id.

Message types:

- **task** — assign work; the sender gets a task id and can track the answer.
- **reply** — answer a task and close it (`reply_to` = task id).
- **question** — ask something without assigning work.
- **status** — short progress note, also closes the task as acknowledged.

`/intercom` prints the session's socket, the live peers it can address (name, id, model, cwd, update date) and the open tasks it sent.

### Example

Session `agent-gateway` asks session `companion`:

```lua
intercom({
  to = "companion",
  type = "task",
  content = "Run the test suite and send me the failing test names.",
})
```

The companion sees a boxed task and replies:

```lua
intercom({
  to = "agent-gateway",
  type = "reply",
  reply_to = "a31f02",
  content = "Two failures: test_login_refresh, test_retry_budget.",
})
```

After `/rename xxx` in the companion session, `to = "xxx"` reaches it and `to = "companion"` no longer does. Addressing by session id works the same way, e.g. `to = "ChyMgDBB7YR6hD5NUr1md"` (« envoi avec intercom à ChyMgDBB7YR6hD5NUr1md ») — the id printed by `/intercom` or shown as `(from <id>)` in a received box header. An id with no fresh announcement is tried directly on its `s-<id>.sock`.

Backward compatibility: a pre-registry build binds only `<basename>.sock`. Updated sessions keep binding that path as a legacy alias (same handler, same JSON protocol) so an un-updated pane still reaches them, and updated senders fall back to `<basename>.sock` when a name matches no announcement but its legacy socket answers. Remove the alias once every pane runs a registry build.

## How it works

- Each session binds `~/.local/state/maki/intercom/s-<session-id>.sock` at plugin load, plus `<basename>.sock` as a legacy alias for pre-registry senders. If the home directory is unavailable, it falls back to `/tmp/maki-intercom`.
- Each session announces itself in `~/.local/state/maki/intercom/peers/<session-id>.json` (id, current display name, cwd, model, update date), refreshed on title/cwd changes and by a heartbeat. Senders resolve the target name against the fresh announcements (younger than 30s); a stale announcement is ignored even if its socket file lingers.
- The protocol is one JSON object per line, capped at 1 MiB. The receiver accepts only objects.
- An incoming message is rendered as a box and injected with `maki.session.prompt` into the focused session. While that session is busy, maki queues the prompt and delivers it when the turn reaches it; the queue survives a running tool call.
- maki strips leading newlines from a user prompt and puts its `you>` label on the first line. The injected text therefore starts with a single space line, so the box begins on its own line and the top border stays aligned with the body.
- If the prompt call fails, the plugin falls back to `maki.session.notify(..., { wake = true })` so the message is not lost.
- The listener logs accept errors and retries instead of dying. A connection is handled in its own task, and a handler error cannot take the listener down.
- Box widths are measured in terminal cells (`maki.ui.display_width`), so emojis, umlauts and CJK stay aligned. Long lines wrap instead of being truncated — the box is also what the receiving agent reads.

## Permissions

| Permission      | Why                                                          |
|-----------------|--------------------------------------------------------------|
| `fs_read`       | Find the home directory for the socket folder                |
| `fs_write`      | Create the folder and remove a stale socket file             |
| `run`           | Bind and connect Unix sockets (`maki.net`)                   |
| `agent`         | Start a turn in the receiving session                         |
| `session_write` | Inject the message as a prompt                                |

No network permission is requested. The plugin never opens a TCP connection.

## Security

The sockets live in a directory under your home, so another local user can neither pre-create the directory nor replace a socket. Only processes running as you can connect, and that is the trust boundary: treat incoming messages like any other prompt from another agent, not like a signed instruction.

The protocol has no authentication or encryption. It is a local IPC convenience, not a transport for untrusted hosts.

## Limitations

- Display names need not be unique: two sessions under the same name make a name-targeted send fail with a candidate list (then address by session id). Primary sockets are per session id, so same-directory sessions no longer overwrite each other; rename one of them to address it by name. The legacy `<basename>.sock` alias is first-come-first-served between same-basename sessions, exactly as before.
- A session started before the registry existed, or whose announcement is stale, is reachable only through the legacy `<basename>.sock` path (updated senders try it as a fallback); it is invisible to name resolution until it restarts on a registry build.
- The task registry is in memory per process. A restart forgets sent tasks; the message history stays in the session transcript.
- Unix only. Windows named pipes are not implemented.

## Related

- [maki-peer](https://github.com/lu-zero/maki-peer) — local peer discovery and observation messaging across Maki, OpenCode, Grok, Vibe and Claude Code. Reach for it when you need one spool across harnesses, broadcast or spawning peers. maki-intercom stays maki-native and focuses on addressed, framed conversations.

## Development

The box renderer and the peer routing have standalone tests that need only a Lua 5.4+ interpreter:

```sh
lua tests/box.lua
lua tests/routing.lua
```

It extracts the box section from `plugin/intercom.lua`, stubs the two `maki.ui` width helpers and checks that every line of every box has the same display width.

Repository layout:

```
plugin/intercom.lua   entry file: tool, command, prompt hint, listener
plugin.toml           manifest and permission request
tests/box.lua         standalone box renderer test
```

## Credits

The implementation was written mostly by **DeepSeek Flash** (`deepseek/deepseek-flash`)
running inside maki. Yazan Agha-Schrader had the idea — inspired by Pi's intercom —
and reviewed and tested the result.

## License

MIT
