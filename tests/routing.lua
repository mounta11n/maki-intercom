-- Standalone test for peer routing in plugin/intercom.lua.
-- Needs only Lua 5.4+ (no maki): run `lua tests/routing.lua` from the repo root.
-- Stubs maki.fs (in-memory files), maki.net (recording connects) and
-- maki.session, then loads the registry + tool handler sections and drives
-- the intercom tool the way the agent would.

local src_path = "plugin/intercom.lua"
local src = assert(io.open(src_path, "r")):read("a")

local function section(a, b)
  local s = assert(src:find(a), "section start missing: " .. a)
  local e = assert(src:find(b, s), "section end missing: " .. b)
  return src:sub(s, e - 1)
end

local code = table.concat({
  section("%-%- ─── helpers", "%-%- ─── box formatting"),
  section("%-%- ─── box formatting", "%-%- ─── incoming handler"),
  section("%-%- ─── protocol", "%-%- ─── incoming handler"),
  section("%-%- ─── peer registry", "%-%- ─── listener"),
  section("%-%- ─── tool", "%-%- ─── /intercom command"),
  section("%-%- ─── announcements", "%-%- ─── start"),
}, "\n")

local files = {}          -- path -> content
local connected = {}      -- socket paths the handler connected to
local sent = {}           -- JSON objects handed to send_json, via fake conn
local home_session = { id = "own-1", cwd = "/work/ownproj", model = "m-own",
                       title = "New session", updated_at = 1700000000 }

local function basename_of(path)
  return path:match("([^/]+)$") or path
end

local function fake_conn(path)
  return {
    write = function(_, data)
      table.insert(sent, data)
      return nil
    end,
    close = function() end,
  }
end

local stubs = {
  uv = {
    cwd = function() return home_session.cwd end,
    os_homedir = function() return "/home/test" end,
    gettimeofday = function() return 1700000000, 0 end,
  },
  fs = {
    basename = function(p) return basename_of(p) end,
    dirname = function(p) return p:match("^(.*)/[^/]+$") end,
    joinpath = function(...) return table.concat({...}, "/") end,
    mkdir = function() return true end,
    rm = function() return true end,
    dir = function(path, _)
      local out = {}
      for p in pairs(files) do
        local d, name = p:match("^(.*)/([^/]+)$")
        if d == path then table.insert(out, { name, "file" }) end
      end
      table.sort(out, function(a, b) return a[1] < b[1] end)
      return out
    end,
    read = function(p) return files[p] end,
    write = function(p, content)
      files[p] = content
      return true
    end,
  },
  net = {
    connect_unix = function(path, _)
      table.insert(connected, path)
      -- Only seeded primary sockets exist; legacy and unknown paths are dead.
      if path:find("/s%-peer%-") or path:find("/s%-Chy") then
        return fake_conn(path)
      end
      return nil, "no such socket"
    end,
  },
  session = {
    current = function() return home_session.id end,
    read = function(opts)
      if opts and opts.session and opts.session ~= home_session.id then
        return nil, "unknown"
      end
      return { id = home_session.id, cwd = home_session.cwd,
               model = home_session.model, title = home_session.title,
               updated_at = home_session.updated_at }
    end,
    prompt = function() return "started" end,
    notify = function() return true end,
  },
  json = {
    encode = function(obj)
      local parts = {}
      for k, v in pairs(obj) do
        if type(v) == "string" then
          table.insert(parts, string.format("%q:%q", k, v))
        elseif type(v) == "number" then
          table.insert(parts, string.format("%q:%s", k, tostring(v)))
        elseif type(v) == "boolean" then
          table.insert(parts, string.format("%q:%s", k, tostring(v)))
        end
      end
      return "{" .. table.concat(parts, ",") .. "}"
    end,
    decode = function(s)
      local t = {}
      for k, v in s:gmatch('"(%w+)":%s*"([^"]*)"') do t[k] = v end
      for k, v in s:gmatch('"(%w+)":%s*(-?%d+)') do t[k] = tonumber(v) end
      return t
    end,
  },
  ui = {
    display_width = function(s) return #s end,
    truncate_text = function(s, w) return { head = s:sub(1, w), tail = "" } end,
    buf = function()
      return { line = function() end }
    end,
  },
  log = setmetatable({}, { __index = function() return function() end end }),
  api = {},
  async = {
    spawn = function() end,
    run = function() end,
    sleep = function() end,
  },
}

local registered = {}
stubs.api.register_tool = function(spec) registered.tool = spec end
stubs.api.register_command = function(spec) registered.command = spec end
stubs.api.register_prompt_hint = function() end
stubs.api.create_autocmd = function(events, opts)
  registered.autocmd = { events = events, callback = opts.callback }
end

local chunk_env = {
  maki = stubs,
  string = string, math = math, table = table,
  ipairs = ipairs, pairs = pairs, tostring = tostring, select = select,
  type = type,
  os = os, pcall = pcall, error = error, assert = assert, print = print,
  SOCKET_DIR = "/home/test/.local/state/maki/intercom",
  SOCKET_DIR_NAME = "intercom",
  PEERS_DIR_NAME = "peers",
  MAX_BOX_WIDTH = 70, MIN_BOX_INNER = 16, MAX_MESSAGE_BYTES = 1024 * 1024,
  PEER_TTL_SECONDS = 30, HEARTBEAT_SECONDS = 10,
  DEFAULT_SESSION_TITLE = "New session",
  counter = 0, registry = {},
  _G = nil,
}
chunk_env._G = chunk_env

assert(load(code, "routing", "t", chunk_env))()

local function seed_peer(id, name, cwd, model, updated_at, ts)
  local dir = "/home/test/.local/state/maki/intercom/peers"
  local payload = string.format(
    '{"id":%q,"name":%q,"cwd":%q,"model":%q,"updated_at":%d,"ts":%d}',
    id, name, cwd, model, updated_at, ts)
  files[dir .. "/" .. id .. ".json"] = payload
end

local now = os.time()
seed_peer("peer-old", "before-rename", "/work/ownproj", "m-old", 1699990000, now - 3600)
seed_peer("peer-new", "xxx", "/work/ownproj", "m-new", 1700000000, now)
seed_peer("peer-a", "dup", "/work/a", "m-a", 1699980000, now)
seed_peer("peer-b", "dup", "/work/b", "m-b", 1699970000, now)
seed_peer("peer-dead", "ghost", "/work/ghost", "m-g", 1699960000, now - 3600)

local failures = 0
local function check(name, cond, detail)
  if cond then
    print("== " .. name .. ": OK")
  else
    failures = failures + 1
    print("== " .. name .. ": FAIL " .. tostring(detail or ""))
  end
end

local handler = registered.tool.handler

connected, sent = {}, {}
local res = handler({ to = "xxx", content = "hello xxx" })
check("renamed name resolves", res and not res.is_error
  and #connected == 1
  and connected[1] == "/home/test/.local/state/maki/intercom/s-peer-new.sock",
  res and res.llm_output)

connected = {}
res = handler({ to = "never-existed", content = "hello old" })
check("old name no longer resolves", res.is_error
  and res.llm_output:find("no live session named 'never-existed'", 1, true) ~= nil
  and #connected == 1
  and connected[1]:find("never%-existed%.sock") ~= nil, res.llm_output)

connected = {}
res = handler({ to = "peer-new", content = "hello by id" })
check("session id resolves directly", res and not res.is_error
  and connected[1]:find("s%-peer%-new%.sock") ~= nil, res and res.llm_output)

connected = {}
res = handler({ to = "dup", content = "hello dup" })
check("ambiguous name lists candidates", res.is_error
  and res.llm_output:find("matches 2 live sessions", 1, true) ~= nil
  and res.llm_output:find("m-a", 1, true) ~= nil
  and res.llm_output:find("m-b", 1, true) ~= nil
  and res.llm_output:find("/work/a", 1, true) ~= nil
  and res.llm_output:find("peer-a", 1, true) ~= nil
  and #connected == 0, res.llm_output)

connected = {}
res = handler({ to = "ghost", content = "hello ghost" })
check("stale announcement is ignored", res.is_error
  and res.llm_output:find("no live session named 'ghost'", 1, true) ~= nil
  and #connected == 1
  and connected[1]:find("ghost%.sock") ~= nil, res.llm_output)

connected = {}
res = handler({ to = "ChyMh6YM4b5YzVA5WJmLw", content = "hello by raw id" })
check("raw session id resolves without announcement", res and not res.is_error
  and connected[1] == "/home/test/.local/state/maki/intercom/s-ChyMh6YM4b5YzVA5WJmLw.sock",
  res and res.llm_output)

-- The sender side announces under its current name and follows title changes.
-- This runs last on purpose: once own-1 announces as "ownproj", that name
-- resolves again (it is our own announcement), which is not what the
-- "old name no longer resolves" check above measures.
registered.autocmd.callback({ data = { session_id = "own-1" } })
check("announcement follows basename before rename",
  files["/home/test/.local/state/maki/intercom/peers/own-1.json"]
    :find('"name":"ownproj"', 1, true) ~= nil)
home_session.title = "renamed by user"
registered.autocmd.callback({ data = { session_id = "own-1" } })
check("announcement follows rename",
  files["/home/test/.local/state/maki/intercom/peers/own-1.json"]
    :find('"name":"renamed by user"', 1, true) ~= nil)

if failures > 0 then
  error(("%d routing test(s) failed"):format(failures))
end
print("all routing tests passed")
