-- maki-intercom: agent-to-agent messaging between maki sessions.
-- Every session listens on <state-dir>/intercom/s-<session-id>.sock and
-- announces itself in <state-dir>/intercom/peers/<session-id>.json with its
-- current display name: the session title (what /rename sets) when it differs
-- from maki's "New session" default, else the basename of its working
-- directory. Senders resolve the target name against the live announcements,
-- so a renamed session is reachable under its new name only.
-- Incoming messages are injected as framed boxes so the agent and the user
-- can tell them apart from typed input.
--
-- The socket path is user-private: other local users can neither create the
-- directory nor connect to the sockets inside it.

local SOCKET_DIR_NAME = "intercom"
local PEERS_DIR_NAME = "peers"
local FALLBACK_SOCKET_DIR = "/tmp/maki-intercom"
local MAX_BOX_WIDTH = 70   -- total terminal cells, borders included
local MIN_BOX_INNER = 16   -- keep tiny messages from collapsing
local MAX_MESSAGE_BYTES = 1024 * 1024
local PEER_TTL_SECONDS = 30     -- an announcement older than this is stale
local HEARTBEAT_SECONDS = 10    -- announcement refresh cadence
local DEFAULT_SESSION_TITLE = "New session"

local registry = {} -- task_id → { to, sent_at, status, content_preview }
local counter = 0

-- ─── helpers ──────────────────────────────────────────────────────────────

local function short_id()
  counter = counter + 1
  local sec, usec = maki.uv.gettimeofday()
  return string.format("%x%03x", sec % 0xffffff, (usec + counter) % 0x1000)
end

local function cwd_basename()
  local cwd = maki.uv.cwd()
  return maki.fs.basename(cwd) or "unknown"
end

local function socket_dir()
  local home = maki.uv.os_homedir()
  if home and home ~= "" then
    return maki.fs.joinpath(home, ".local", "state", "maki", SOCKET_DIR_NAME)
  end
  return FALLBACK_SOCKET_DIR
end

local SOCKET_DIR = socket_dir()

local function socket_path(session_id)
  return SOCKET_DIR .. "/s-" .. session_id .. ".sock"
end

-- Pre-registry builds bound <basename>.sock and sent {from, to, ...} without
-- ids. Keep binding that path (same handler, same protocol) so an un-updated
-- sender in another pane still reaches this session, and accept the legacy
-- frames it sends: unknown fields are ignored by the receiver either way.
local function legacy_socket_path()
  return SOCKET_DIR .. "/" .. cwd_basename() .. ".sock"
end

local function peer_path(session_id)
  return SOCKET_DIR .. "/" .. PEERS_DIR_NAME .. "/" .. session_id .. ".json"
end

local function current_name()
  -- The display name follows the title: /rename changes it at once, and the
  -- auto-generated title yields the same rule. A session still carrying the
  -- default title keeps the working-directory basename, as before.
  local snap = maki.session.read()
  local title = snap and snap.title or nil
  if title and title ~= "" and title ~= DEFAULT_SESSION_TITLE then
    return title
  end
  return cwd_basename()
end

local function stable_id()
  local sid = maki.session.current()
  if not sid then
    -- A headless sender has no current session; fall back to the cwd so its
    -- messages still carry a sender label.
    return "cwd-" .. cwd_basename()
  end
  return tostring(sid)
end

-- ─── box formatting ───────────────────────────────────────────────────────
-- Widths are terminal cells, not bytes: maki.ui.display_width counts emojis,
-- umlauts and wide CJK the way the renderer draws them. Long lines wrap
-- instead of being cut, because the box itself is what the other agent reads.

local function split_lines(text)
  text = (text or ""):gsub("\r\n", "\n"):gsub("\r", "\n"):gsub("\t", "    ")
  local lines = {}
  local pos = 1
  while true do
    local nl = text:find("\n", pos, true)
    if not nl then
      table.insert(lines, text:sub(pos))
      break
    end
    table.insert(lines, text:sub(pos, nl - 1))
    pos = nl + 1
  end
  -- A trailing newline is a terminator, not a blank line.
  if #lines > 0 and lines[#lines] == "" then
    table.remove(lines)
  end
  if #lines == 0 then lines[1] = "" end
  return lines
end

local function split_head(line, max_width)
  local head = maki.ui.truncate_text(line, max_width).head
  if head == line then return line, nil end
  -- Prefer the last space so words stay whole; fall back to a hard break.
  local cut
  for i = #head, 1, -1 do
    if head:sub(i, i) == " " then cut = i break end
  end
  if cut and cut - 1 >= math.floor(max_width / 2) then
    local rest = head:sub(cut + 1) .. line:sub(#head + 1)
    return head:sub(1, cut - 1), rest
  end
  return head, line:sub(#head + 1)
end

local function wrap_line(line, max_width)
  local out = {}
  local rest = line
  while true do
    if maki.ui.display_width(rest) <= max_width then
      table.insert(out, rest)
      return out
    end
    local head, tail = split_head(rest, max_width)
    table.insert(out, (head:gsub("%s+$", "")))
    rest = (tail or ""):gsub("^%s+", "")
    if rest == "" then return out end
  end
end

local function make_box(label, content)
  local inner_max = MAX_BOX_WIDTH - 4
  label = tostring(label or "?")
  if maki.ui.display_width(label) > inner_max - 2 then
    label = maki.ui.truncate_text(label, inner_max - 3).head .. "…"
  end

  local lines = {}
  local widest = 0
  for _, raw in ipairs(split_lines(content)) do
    for _, line in ipairs(wrap_line(raw, inner_max)) do
      table.insert(lines, line)
      local w = maki.ui.display_width(line)
      if w > widest then widest = w end
    end
  end

  local inner = math.max(widest, maki.ui.display_width(label) + 1, MIN_BOX_INNER)
  inner = math.min(inner, inner_max)
  local total = inner + 4

  local top_prefix = "┌─ " .. label .. " "
  local top = top_prefix
    .. string.rep("─", math.max(0, total - maki.ui.display_width(top_prefix) - 1))
    .. "┐"

  local body = {}
  for _, line in ipairs(lines) do
    local pad = inner - maki.ui.display_width(line)
    if pad < 0 then pad = 0 end
    table.insert(body, "│ " .. line .. string.rep(" ", pad) .. " │")
  end

  local bottom = "└" .. string.rep("─", total - 2) .. "┘"
  return top .. "\n" .. table.concat(body, "\n") .. "\n" .. bottom
end

-- ─── protocol ─────────────────────────────────────────────────────────────
-- One JSON object per line, UTF-8. The receiver reads until the first
-- newline, caps the frame at 1 MiB and rejects anything but an object.

local function send_json(conn, obj)
  local data, err = maki.json.encode(obj)
  if not data then return err end
  local ok, werr = conn:write(data .. "\n")
  return werr
end

local function recv_json(conn)
  local buf = ""
  while true do
    local chunk, err = conn:read()
    if err then return nil, err end
    if not chunk then
      if buf == "" then return nil, "empty" end
      break
    end
    buf = buf .. chunk
    if #buf > MAX_MESSAGE_BYTES then return nil, "message too large" end
    if buf:find("\n") then break end
  end
  local decoded, derr = maki.json.decode(buf)
  if not decoded then return nil, "json decode: " .. (derr or "?") end
  if type(decoded) ~= "table" then return nil, "message is not an object" end
  return decoded
end

-- ─── incoming handler ─────────────────────────────────────────────────────

local function handle_incoming(conn)
  local msg, err = recv_json(conn)
  conn:close()
  if not msg then
    maki.log.warn("intercom: bad message: " .. (err or "?"))
    return
  end

  local msg_type = tostring(msg.type or "task")
  local from = tostring(msg.from or "?")
  maki.log.info("intercom: received " .. msg_type .. " from " .. from)

  local sid, sid_err = maki.session.current()
  if not sid then
    maki.log.warn("intercom: no live session to inject into: " .. (sid_err or "?"))
    return
  end
  maki.log.info("intercom: current session " .. sid)

  local label_map = {
    task     = "📥 ← " .. from,
    reply    = "📥 ← " .. from,
    question = "💬 ← " .. from,
    status   = "📊 ← " .. from,
  }
  local label = label_map[msg_type] or ("📥 ← " .. from)

  -- Header line with the task id and the sender's session id, so the
  -- receiver can reply by id even when its display name is ambiguous.
  local task_line = ""
  if msg.id then
    task_line = "[" .. msg_type .. " #" .. msg.id .. "]"
  elseif msg.reply_to then
    task_line = "[reply to #" .. msg.reply_to .. "]"
  end
  if msg.from_id then
    if task_line ~= "" then task_line = task_line .. " " end
    task_line = task_line .. "(from " .. msg.from_id .. ")"
  end
  local body = ""
  if task_line ~= "" then body = task_line .. "\n" end
  body = body .. tostring(msg.content or "")

  local boxed = make_box(label, body)

  -- Mark a task as done when its reply or status comes back.
  if (msg_type == "reply" or msg_type == "status") and msg.reply_to then
    local entry = registry[msg.reply_to]
    if entry then
      entry.status = msg_type == "reply" and "done" or "ack"
    end
  end

  -- Inject into the focused session. While that session is busy the prompt
  -- is queued and delivered when the turn reaches it.
  -- maki's user-message renderer strips leading newlines and puts the `you>`
  -- label on the first line. A line with one space survives the strip, so the
  -- box starts on its own line and stays aligned.
  local prompt = " \n" .. boxed .. "\n"
  maki.log.info("intercom: prompting session " .. sid)
  local state, perr = maki.session.prompt(prompt, { session = sid })
  if not state then
    maki.log.warn("intercom: prompt failed (" .. (perr or "?") .. "), falling back to notify")
    local ok, nerr = maki.session.notify(prompt, {
      session = sid,
      wake = true,
      display = label,
    })
    if not ok then
      maki.log.error("intercom: notify failed: " .. (nerr or "?"))
    else
      maki.log.info("intercom: notified " .. msg_type .. " from " .. from)
    end
  else
    maki.log.info("intercom: injected " .. msg_type .. " from " .. from .. " (" .. state .. ")")
  end
end

-- ─── peer registry ────────────────────────────────────────────────────────
-- Each session writes peers/<session-id>.json on start, on every title or
-- cwd change, and on a heartbeat. A peer whose announcement is older than
-- PEER_TTL_SECONDS is dead (its process is gone or froze), and its socket
-- file does not prove otherwise, so resolution only trusts fresh entries.

local session_id = stable_id()
local session_name = current_name()

-- At plugin load no session is focused yet, so current() is nil and the id
-- falls back to a cwd label. Resolve the real id before binding the socket:
-- the socket name, the announcement file and the title-change filter must
-- all use it, or a rename is ignored and the snapshot reads empty.
local function ensure_session_id()
  if session_id:sub(1, 4) ~= "cwd-" then return true end
  local sid = maki.session.current()
  if not sid then return false end
  session_id = tostring(sid)
  session_name = current_name()
  return true
end

local function own_snapshot()
  local snap = maki.session.read({ session = session_id })
    or maki.session.read()
  local cwd = snap and snap.cwd or maki.uv.cwd()
  local model = snap and snap.model or nil
  return {
    id = session_id,
    name = session_name,
    cwd = cwd,
    model = model,
    updated_at = snap and snap.updated_at or nil,
    ts = os.time(),
  }
end

local function announce()
  maki.fs.mkdir(SOCKET_DIR .. "/" .. PEERS_DIR_NAME, { parents = true })
  local data, derr = maki.json.encode(own_snapshot())
  if not data then
    maki.log.warn("intercom: cannot encode announcement: " .. (derr or "?"))
    return
  end
  local ok, werr = maki.fs.write(peer_path(session_id), data)
  if not ok then
    maki.log.warn("intercom: cannot write announcement: " .. (werr or "?"))
  end
end

local function list_peers()
  local dir = SOCKET_DIR .. "/" .. PEERS_DIR_NAME
  maki.fs.mkdir(dir, { parents = true })
  -- maki.fs.dir lists {name, type} pairs, not bare names.
  local files = maki.fs.dir(dir, { pattern = "*.json" })
  local peers, now = {}, os.time()
  for _, entry in ipairs(files or {}) do
    local f = type(entry) == "table" and entry[1] or entry
    local raw = f and maki.fs.read(dir .. "/" .. f) or nil
    if raw then
      local decoded = maki.json.decode(raw)
      if type(decoded) == "table" and type(decoded.id) == "string"
        and type(decoded.name) == "string"
        and type(decoded.ts) == "number"
        and now - decoded.ts <= PEER_TTL_SECONDS then
        table.insert(peers, decoded)
      end
    end
  end
  return peers
end

-- Resolve a user-supplied target to one live peer. Returns the peer table,
-- or nil plus an error string listing every candidate when the name is
-- unknown or ambiguous: the caller must not guess which session the user
-- meant, so it surfaces the choice (model, cwd, dates) instead.
local function resolve_peer(to)
  local target = to
  if target:sub(1, 1) == "/" then
    target = maki.fs.basename(target) or target
  end
  local peers = list_peers()
  for _, p in ipairs(peers) do
    if p.id == target then
      return p
    end
  end
  local matches = {}
  for _, p in ipairs(peers) do
    if p.name == target then
      table.insert(matches, p)
    end
  end
  if #matches == 1 then
    return matches[1]
  end
  -- No fresh announcement: a pre-registry peer (or a frozen one) may still
  -- answer on its legacy <basename>.sock. Probe it directly; the shape
  -- checks keep a plain unknown name on the error path below, and a dead
  -- socket fails at connect with an honest error instead of a wrong guess.
  if #matches == 0 then
    local id_shaped = target:match("^s%-[%w%-]+$") ~= nil
      or target:match("^session%-[%w%-]+$") ~= nil
      or (#target >= 20 and target:match("^[%w%-]+$") ~= nil)
    if id_shaped then
      return { id = target, name = target, legacy_id = true }
    end
    return { id = "legacy-" .. target, name = target, legacy_name = target }
  end
  local lines = {}
  if #matches == 0 then
    table.insert(lines, "error: no live session named '" .. target .. "'.")
  else
    table.insert(lines, "error: '" .. target .. "' matches " .. #matches ..
      " live sessions. Ask the user (the `question` tool) which one, then " ..
      "send again with to = that session's id:")
  end
  if #peers == 0 then
    table.insert(lines, "No maki session is currently announcing itself " ..
      "on intercom (is maki running with the intercom plugin?).")
  else
    table.insert(lines, #matches == 0 and "Live sessions:" or "Candidates:")
    for _, p in ipairs(peers) do
      table.insert(lines, string.format(
        "  - %s (id %s, model %s, cwd %s, updated %s)",
        p.name, p.id, tostring(p.model or "?"), tostring(p.cwd or "?"),
        p.updated_at and os.date("%Y-%m-%d %H:%M", p.updated_at) or "?"))
    end
  end
  return nil, table.concat(lines, "\n")
end

-- ─── listener ─────────────────────────────────────────────────────────────

local function start_listener()
  maki.fs.mkdir(SOCKET_DIR, { parents = true })

  -- Wait briefly for a focused session so the socket is bound under the real
  -- session id; a headless sender without one keeps the cwd fallback.
  for _ = 1, 40 do
    if ensure_session_id() then break end
    maki.async.sleep(250)
  end

  local path = socket_path(session_id)

  -- A reload leaves the old socket file behind; remove it before binding.
  maki.fs.rm(path, { force = true })

  local listener, err = maki.net.listen_unix(path)
  if not listener then
    maki.log.error("intercom: listen failed: " .. (err or "?"))
    return
  end

  -- Legacy alias for pre-registry senders; best effort, a same-basename
  -- session may already own it, in which case the primary socket still works.
  local legacy_path = legacy_socket_path()
  local legacy_listener = nil
  if legacy_path ~= path then
    maki.fs.rm(legacy_path, { force = true })
    legacy_listener = maki.net.listen_unix(legacy_path)
    if not legacy_listener then
      maki.log.warn("intercom: legacy socket " .. legacy_path ..
        " unavailable, primary socket still listening")
    end
  end

  announce()
  maki.log.info("intercom: listening on " .. path .. " as '" ..
    session_name .. "' (" .. session_id .. ")" ..
    (legacy_listener and ", legacy " .. legacy_path or ""))

  -- One accept loop per listener: accept() blocks with no timeout, so the
  -- legacy alias needs its own task (same handler, same protocol).
  if legacy_listener then
    maki.async.spawn(function()
      while true do
        local conn, aerr = legacy_listener:accept()
        if not conn then
          if aerr then
            maki.log.warn("intercom: legacy accept failed: " .. aerr)
            maki.async.sleep(250)
          else
            break
          end
        else
          maki.async.run(function()
            local ok, herr = pcall(handle_incoming, conn)
            if not ok then
              maki.log.error("intercom: handler failed: " .. tostring(herr))
            end
          end)
        end
      end
    end)
  end

  while true do
    local conn, aerr = listener:accept()
    if not conn then
      if aerr then
        -- A failed accept must not kill the listener: log it and retry.
        maki.log.warn("intercom: accept failed: " .. aerr)
        maki.async.sleep(250)
      else
        maki.log.info("intercom: listener closed")
        break
      end
    else
      maki.async.run(function()
        local ok, herr = pcall(handle_incoming, conn)
        if not ok then
          maki.log.error("intercom: handler failed: " .. tostring(herr))
        end
      end)
    end
  end
end

-- ─── tool ─────────────────────────────────────────────────────────────────

maki.api.register_tool({
  name = "intercom",
  permission = "run",
  description = [[Send a message to another maki agent session via Unix socket.

Use this to coordinate with a worker or orchestrator in another project.
The target is the other session's current display name: its title (what
`/rename` sets, or the auto-generated title), else its working-directory
basename, e.g. "agent-gateway". Only the current name resolves: after a
rename, the old name no longer works, but a session id (shown as
`(from <id>)` in a received box header) always works. If the name matches
several live sessions, the tool errors and lists them (model, cwd, dates,
id): ask the user which one with the `question` tool, then resend with
to set to that id.

Message types:
- "task": assign work to another session (default)
- "reply": respond to a received task (set reply_to = task id)
- "question": ask the other side something
- "status": brief progress update

If you received a boxed message (┌─ 📥 ← ...), it came from another agent.
Reply using intercom with type="reply" and the task id as reply_to.
Keep progress notes short — the user watches both panes visually.]],

  schema = {
    type = "object",
    properties = {
      to = {
        type = "string",
        description = "Target: the session's current display name (its title, what /rename sets, else its directory basename, e.g. 'agent-gateway'), a full path, or a session id.",
        required = true,
      },
      content = {
        type = "string",
        description = "Message body (markdown ok).",
        required = true,
      },
      type = {
        type = "string",
        enum = { "task", "reply", "question", "status" },
        description = "Message type. Default: task.",
      },
      reply_to = {
        type = "string",
        description = "Task id to reply to (for type=reply/status).",
      },
    },
    required = { "to", "content" },
  },

  header = function(input)
    local buf = maki.ui.buf()
    buf:line("→ " .. (input.to or "?") .. " [" .. (input.type or "task") .. "]")
    return buf
  end,

  handler = function(input)
    -- Refresh our own display name before sending, so `from` is never the
    -- previous title between heartbeats.
    local fresh = current_name()
    if fresh ~= session_name then
      session_name = fresh
      announce()
    end
    local peer, rerr = resolve_peer(input.to)
    if not peer then
      return { llm_output = rerr, is_error = true }
    end
    local target = peer.name
    local path = peer.legacy_name
      and (SOCKET_DIR .. "/" .. peer.legacy_name .. ".sock")
      or socket_path(peer.id)
    local msg_type = input.type or "task"

    local conn, err = maki.net.connect_unix(path, { timeout = 10 })
    if not conn and peer.legacy_name then
      -- No legacy socket either: report the honest "no live session" error
      -- with the current announcements, instead of a connect failure.
      local lines = { "error: no live session named '" .. target .. "'." }
      local peers = list_peers()
      if #peers == 0 then
        table.insert(lines, "No maki session is currently announcing itself " ..
          "on intercom (is maki running with the intercom plugin?).")
      else
        table.insert(lines, "Live sessions:")
        for _, p in ipairs(peers) do
          table.insert(lines, string.format(
            "  - %s (id %s, model %s, cwd %s, updated %s)",
            p.name, p.id, tostring(p.model or "?"), tostring(p.cwd or "?"),
            p.updated_at and os.date("%Y-%m-%d %H:%M", p.updated_at) or "?"))
        end
      end
      return { llm_output = table.concat(lines, "\n"), is_error = true }
    end
    if not conn then
      return {
        llm_output = "error: cannot reach '" .. target .. "' (" .. peer.id ..
          "): " .. (err or "?") ..
          "\nIs maki running there with the intercom plugin?",
        is_error = true,
      }
    end

    local msg = {
      from = session_name,
      from_id = session_id,
      to = target,
      to_id = peer.id,
      type = msg_type,
      content = input.content,
      ts = os.time(),
    }

    if msg_type == "task" then
      msg.id = short_id()
      registry[msg.id] = {
        to = target,
        sent_at = os.time(),
        status = "sent",
        content_preview = (input.content or ""):sub(1, 80),
      }
    elseif input.reply_to then
      msg.reply_to = input.reply_to
    end

    local serr = send_json(conn, msg)
    conn:close()
    if serr then
      return { llm_output = "error: send failed: " .. serr, is_error = true }
    end

    local task_id = msg.id or input.reply_to or "?"
    local response = "✓ " .. msg_type .. " #" .. task_id .. " → " .. target

    local label = "📤 → " .. target
    local box_body = ""
    if msg.id then
      box_body = "[" .. msg_type .. " #" .. msg.id .. "]"
    elseif msg.reply_to then
      box_body = "[reply to #" .. msg.reply_to .. "]"
    end
    if box_body ~= "" then box_body = box_body .. "\n" end
    box_body = box_body .. input.content

    local buf = maki.ui.buf()
    for line in make_box(label, box_body):gmatch("([^\n]*)\n?") do
      if line ~= "" then buf:line(line) end
    end

    return {
      llm_output = response,
      body = buf,
    }
  end,
})

-- ─── /intercom command ────────────────────────────────────────────────────

maki.api.register_command({
  name = "/intercom",
  description = "Show intercom status: socket, peers, open tasks",
  nargs = "?",
  handler = function(_opts)
    local lines = {
      "intercom: " .. session_name .. " (" .. session_id .. ")",
      "  socket: " .. socket_path(session_id),
      "",
    }

    local peers = list_peers()
    if #peers > 0 then
      table.insert(lines, "  peers:")
      for _, p in ipairs(peers) do
        local marker = p.id == session_id and " ←" or ""
        table.insert(lines, string.format(
          "    %s (id %s, model %s, cwd %s, updated %s)%s",
          p.name, p.id, tostring(p.model or "?"), tostring(p.cwd or "?"),
          p.updated_at and os.date("%Y-%m-%d %H:%M", p.updated_at) or "?",
          marker))
      end
      table.insert(lines, "")
    end

    local open, sent = {}, 0
    for id, entry in pairs(registry) do
      if entry.status == "sent" then
        table.insert(open, { id = id, entry = entry })
      end
      sent = sent + 1
    end

    if #open > 0 then
      table.insert(lines, "  open tasks:")
      for _, t in ipairs(open) do
        table.insert(lines,
          "    #" .. t.id .. " → " .. t.entry.to ..
          "  (sent " .. tostring(os.time() - t.entry.sent_at) .. "s ago)")
        table.insert(lines, "      " .. t.entry.content_preview)
      end
    else
      table.insert(lines, "  no open tasks")
    end

    if sent > #open then
      table.insert(lines, "  " .. (sent - #open) .. " completed total")
    end

    maki.ui.flash(table.concat(lines, " | "))
    for _, l in ipairs(lines) do
      maki.log.info("intercom: " .. l)
    end
  end,
})

-- ─── prompt hint ──────────────────────────────────────────────────────────

maki.api.register_prompt_hint({
  slot = "tool_usage",
  content = [[## Intercom (agent-to-agent IPC)

Messages wrapped in ASCII boxes (┌─ 📥 ← ...) are from another maki session, NOT from the user.
Handle them as agent-to-agent communication:
- Reply using the `intercom` tool with type="reply" and the task id as reply_to. To answer
  the sender, `to` may be its display name (the label in the box header) or the
  session id shown as `(from <id>)` in the header line.
- Questions back to the sender: use intercom type="question".
- You MAY produce brief normal text for progress notes — the user watches both panes.
- Default to communicating with your orchestrator; talk to the user only when explicitly asked.
- When you finish a task, send type="reply" with your result/summary so the orchestrator can review.

Sessions are addressed by their current display name: the session title
(what `/rename` sets, or the auto-generated title), else the working
directory basename. Only the current name resolves: after a rename, the
old name no longer works. On ambiguity the tool errors and lists the
candidates (model, cwd, dates, id); ask the user which one via `question`,
then resend with `to` set to that session's id.]],
})

-- ─── announcements ────────────────────────────────────────────────────────
-- Keep this session's announcement fresh and follow title/cwd changes, so
-- resolution always sees the current name. Any renamed title becomes
-- routable at once; the previous name stops resolving at the same moment.

maki.api.create_autocmd({ "SessionTitleChanged", "SessionCwdChanged" }, {
  callback = function(ev)
    local sid = ev.data and ev.data.session_id or nil
    if sid and sid ~= session_id then return end
    session_name = current_name()
    announce()
    maki.log.info("intercom: now '" .. session_name .. "'")
  end,
})

maki.async.spawn(function()
  while true do
    maki.async.sleep(HEARTBEAT_SECONDS * 1000)
    session_name = current_name()
    announce()
  end
end)

-- ─── start ────────────────────────────────────────────────────────────────

maki.async.spawn(function()
  start_listener()
end)
