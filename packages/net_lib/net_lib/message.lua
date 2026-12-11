-- net_lib.message: the rednet status message format. `build` makes a message to send, `validate`
-- checks one received from the network and returns a fresh normalised copy. CC Lua 5.1.
-- Received data is never trusted: size and depth are bounded before any field is read.

local M = {}

M.PROTOCOL = "net_lib.presence"
M.V = 1

M.MAX_ENTRIES = 64 -- table entries counted over the whole message
M.MAX_DEPTH = 2    -- levels of tables below the top one
M.MAX_NOTICES = 4
M.MAX_VALUES = 6
M.MAX_COMMANDS = 8 -- command names in a status (labels travel on the command protocol)
M.MAX_NAME = 32    -- program, code, label, version, heading, value label
M.MAX_TEXT = 64    -- text and string values

local function set(list)
  local s = {}
  for _, v in ipairs(list) do s[v] = true end
  return s
end

M.KINDS = set({ "status", "hello", "bye" })
M.STATES = set({ "ok", "busy", "wait", "error", "off" })
M.CODES = set({ "idle", "working", "need_items", "need_fuel", "inventory_full",
  "need_peripheral", "blocked", "crashed", "stopped" })
M.ROLES = set({ "good", "bad", "active", "focus", "hint", "text" })
M.DEVICES = set({ "turtle", "pocket", "computer" })

local NAME_PATTERN = "^[%a_][%w_]*$"

-- Marks a cut-off display string; the same marker as ui_lib's clipped cells (net_lib does not depend on ui_lib).
M.CLIP = "~"

-- Control bytes (below 32 and 127) become "?"; a string over max bytes is cut to max bytes, the last one M.CLIP.
function M.clean(s, max)
  s = tostring(s):gsub("[%c\127]", "?")
  if max and #s > max then s = s:sub(1, max - 1) .. M.CLIP end
  return s
end

function M.finite(n)
  return type(n) == "number" and n == n and n ~= math.huge and n ~= -math.huge
end

function M.isName(s)
  return type(s) == "string" and #s <= M.MAX_NAME and s:find(NAME_PATTERN) ~= nil
end

-- Sending ----------------------------------------------------------------

function M.isText(s)
  return type(s) == "string" or type(s) == "number"
end

local function sendString(s, max)
  if not M.isText(s) then return nil end
  return M.clean(s, max)
end

local function normalizeNotice(heading, role)
  heading = sendString(heading, M.MAX_NAME)
  if heading == nil then return nil end
  if not M.ROLES[role] then role = "text" end
  return { heading = heading, role = role }
end

-- Keep the newest notices. Strict local patches validate the whole list before discarding old entries.
function M.normalizeNotices(list, strict)
  local out = {}
  if type(list) ~= "table" then
    if strict then return nil, "notices must be a list" end
    return out
  end
  local first = math.max(1, #list - M.MAX_NOTICES + 1)
  for i = strict and 1 or first, #list do
    local n = list[i]
    local notice = type(n) == "table" and normalizeNotice(n.heading, n.role)
    if strict and not notice then return nil, "notices[" .. i .. "] needs a heading" end
    if notice and i >= first then
      out[#out + 1] = notice
    end
  end
  return out
end

function M.normalizeValue(label, value)
  label = sendString(label, M.MAX_NAME)
  if label == nil then return nil, "needs a label" end
  if type(value) == "string" then
    value = M.clean(value, M.MAX_TEXT)
  elseif not M.finite(value) then
    return nil, "needs a finite number or a string"
  end
  return { label = label, value = value }
end

-- Strict patches validate and keep all local values. Only the wire copy is capped.
function M.normalizeValues(list, strict)
  local out = {}
  if type(list) ~= "table" then
    if strict then return nil, "values must be a list" end
    return out
  end
  for i = 1, #list do
    if not strict and #out >= M.MAX_VALUES then break end
    local e = list[i]
    local entry, reason
    if type(e) == "table" then entry, reason = M.normalizeValue(e.label, e.value) end
    if entry then
      out[#out + 1] = entry
    elseif strict then
      return nil, "values[" .. i .. "] " .. (reason or "needs a label")
    end
  end
  return out
end

-- A strict command-name list for sending: a list of at most MAX_COMMANDS names. Returns a copy, or nil, reason.
function M.checkCommands(list)
  if type(list) ~= "table" then return nil, "commands must be a list" end
  local n = M.arrayLength(list)
  if not n or n > M.MAX_COMMANDS then return nil, "commands must be a list of at most " .. M.MAX_COMMANDS end
  local out = {}
  for i = 1, n do
    if not M.isName(list[i]) then return nil, "commands[" .. i .. "] is not a name" end
    out[i] = list[i]
  end
  return out
end

-- kind: "status" | "hello" | "bye". Copies only known fields. Raises on a bad kind, state, program or
-- code (a program bug; a name over 32 bytes raises, a cut name would be another identifier). Display strings are
-- cleaned and, when over their limit, cut with M.CLIP as the last byte. Caps notices (newest kept) and values (first kept).
function M.build(kind, fields)
  if not M.KINDS[kind] then error("net_lib.message.build: bad kind " .. tostring(kind), 2) end
  fields = fields or {}
  local m = { v = M.V, kind = kind }
  if kind == "hello" then return m end
  if M.finite(fields.boot) then m.boot = fields.boot end
  if kind == "bye" then return m end

  if not M.STATES[fields.state] then
    error("net_lib.message.build: bad state " .. tostring(fields.state), 2)
  end
  m.state = fields.state
  local program = sendString(fields.program, M.MAX_NAME)
  if not M.isName(program) then
    error("net_lib.message.build: bad program " .. tostring(fields.program), 2)
  end
  m.program = program
  if fields.code ~= nil then
    local code = sendString(fields.code, M.MAX_NAME)
    if not M.isName(code) then
      error("net_lib.message.build: bad code " .. tostring(fields.code), 2)
    end
    m.code = code
  end
  if M.finite(fields.seq) then m.seq = fields.seq end
  if M.finite(fields.since) then m.since = fields.since end
  m.version = sendString(fields.version, M.MAX_NAME)
  m.label = sendString(fields.label, M.MAX_NAME)
  m.text = sendString(fields.text, M.MAX_TEXT)
  if M.DEVICES[fields.device] then m.device = fields.device end
  if fields.notices ~= nil then m.notices = M.normalizeNotices(fields.notices) end
  if fields.values ~= nil then m.values = M.normalizeValues(fields.values) end
  if fields.commands ~= nil then
    local names, reason = M.checkCommands(fields.commands)
    if not names then error("net_lib.message.build: " .. reason, 2) end
    m.commands = names
  end
  return m
end

-- Receiving --------------------------------------------------------------

-- Walks tables counting entries; stops the moment a bound is passed, so a huge or cyclic table costs at
-- most maxEntries + 1 steps. Keys must be strings or positive integers.
local function walk(t, level, state)
  for k, v in pairs(t) do
    state.count = state.count + 1
    if state.count > state.maxEntries then return "too many entries" end
    local kt = type(k)
    if kt ~= "string" and not (kt == "number" and k >= 1 and k == math.floor(k) and k < 2 ^ 31) then
      return "bad key"
    end
    if type(v) == "table" then
      if level + 1 > state.maxDepth then return "too deep" end
      local reason = walk(v, level + 1, state)
      if reason then return reason end
    end
  end
end

-- nil when the table is within the bounds, else the reason. Shared with the command protocol.
function M.checkBounds(t, maxEntries, maxDepth)
  return walk(t, 0, { count = 0, maxEntries = maxEntries, maxDepth = maxDepth })
end

-- An array table: keys exactly 1..n. Returns n, or nil.
function M.arrayLength(t)
  local n = #t
  local count = 0
  for _ in pairs(t) do count = count + 1 end
  if count ~= n then return nil end
  return n
end

local function optString(src, field, max, out, pattern)
  local s = src[field]
  if s == nil then return true end
  if type(s) ~= "string" or #s > max then return false end
  if pattern and not s:find(pattern) then return false end
  out[field] = M.clean(s, max)
  return true
end

local function validateNotices(list)
  if type(list) ~= "table" then return nil, "bad notices" end
  local n = M.arrayLength(list)
  if not n or n > M.MAX_NOTICES then return nil, "bad notices" end
  local out = {}
  for i = 1, n do
    local e = list[i]
    if type(e) ~= "table" or type(e.heading) ~= "string" or #e.heading > M.MAX_NAME then
      return nil, "bad notice"
    end
    out[i] = normalizeNotice(e.heading, e.role)
  end
  return out
end

local function validateValues(list)
  if type(list) ~= "table" then return nil, "bad values" end
  local n = M.arrayLength(list)
  if not n or n > M.MAX_VALUES then return nil, "bad values" end
  local out = {}
  for i = 1, n do
    local e = list[i]
    if type(e) ~= "table" or type(e.label) ~= "string" or #e.label > M.MAX_NAME then
      return nil, "bad value"
    end
    local value = e.value
    if type(value) == "string" and #value > M.MAX_TEXT then return nil, "bad value" end
    out[i] = M.normalizeValue(e.label, value)
    if not out[i] then return nil, "bad value" end
  end
  return out
end

-- Returns a fresh normalised copy, or nil, reason; nil, "newer", true for a higher protocol version.
function M.validate(msg)
  if type(msg) ~= "table" then return nil, "not a table" end
  -- A newer version may use bigger or deeper messages: answer "newer" before the v1 bounds apply
  -- (a plain field read, no walk).
  local v = msg.v
  if M.finite(v) and v > M.V then return nil, "newer", true end
  local bound = M.checkBounds(msg, M.MAX_ENTRIES, M.MAX_DEPTH)
  if bound then return nil, bound end

  if not M.finite(v) then return nil, "bad v" end
  if v ~= M.V then return nil, "bad v" end
  local kind = msg.kind
  if type(kind) ~= "string" or not M.KINDS[kind] then return nil, "bad kind" end

  local out = { v = M.V, kind = kind }
  if kind == "hello" then return out end

  if msg.boot ~= nil then
    if not M.finite(msg.boot) then return nil, "bad boot" end
    out.boot = msg.boot
  end
  if kind == "bye" then return out end

  if not M.finite(msg.boot) then return nil, "bad boot" end
  if not M.finite(msg.seq) or msg.seq < 0 or msg.seq ~= math.floor(msg.seq) then return nil, "bad seq" end
  out.seq = msg.seq
  if type(msg.state) ~= "string" or not M.STATES[msg.state] then return nil, "bad state" end
  out.state = msg.state
  if not M.isName(msg.program) then return nil, "bad program" end
  out.program = msg.program

  if msg.code ~= nil then
    if not M.isName(msg.code) then return nil, "bad code" end
    out.code = msg.code
  end
  if msg.since ~= nil then
    if not M.finite(msg.since) then return nil, "bad since" end
    out.since = msg.since
  end
  if not optString(msg, "label", M.MAX_NAME, out) then return nil, "bad label" end
  if not optString(msg, "version", M.MAX_NAME, out) then return nil, "bad version" end
  if not optString(msg, "text", M.MAX_TEXT, out) then return nil, "bad text" end
  if type(msg.device) == "string" and M.DEVICES[msg.device] then out.device = msg.device end

  if msg.notices ~= nil then
    local notices, reason = validateNotices(msg.notices)
    if not notices then return nil, reason end
    out.notices = notices
  end
  if msg.values ~= nil then
    local values, reason = validateValues(msg.values)
    if not values then return nil, reason end
    out.values = values
  end
  -- Optional and lenient: a bad list never costs the whole status. Names that fail are skipped, extras cut.
  if type(msg.commands) == "table" then
    local commands = {}
    for i = 1, #msg.commands do
      local name = msg.commands[i]
      if #commands >= M.MAX_COMMANDS then break end
      if M.isName(name) then commands[#commands + 1] = name end
    end
    out.commands = commands
  end
  return out
end

return M
