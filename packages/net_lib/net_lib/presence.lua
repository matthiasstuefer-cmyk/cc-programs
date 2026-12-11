-- net_lib.presence: the announcer. One per program; it holds this machine's status, broadcasts it on
-- change (at most one per MIN_GAP), answers a watcher's hello after a random delay, and says bye on stop.
-- A move to code "crashed" and the bye ignore the gap: the crash is sent at once when a modem is open.
-- A failed crash attempt stays pending (no timer) and is retried, without waiting, on each later event
-- passed to handle, on flush and on stop. Stop sends a pending crash, or a crash status updated inside
-- the gap, before the bye.
--
--   local p = presence.new({ program = "tree_farm" })     -- reads label, device, version once; no timer
--   p:set({ state = "busy", code = "working", text = "Chopping" })
--   parallel.waitForAny(mainLoop, function() p:run() end) -- or feed events to p:handle(...)
--
-- Two layers: the program layer (p:set) wins field by field over the board layer (p:fromBoard). The
-- status sent is the effective one; state defaults to "ok". With no modem: set only compares and stores,
-- handle returns after a type check; no timer, no packet, no file access. Modems open lazily on the first
-- run / handle, never in new. Network input never raises out of handle; bad messages count in p.dropped.
-- opts.modems controls which modems are opened at startup and on attachment: "all" (default) or
-- "wireless" (isWireless() returns true). Invalid selections raise in new.
-- env (optional, for tests): rednet, peripheral, epoch (ms), clock (s), startTimer, cancelTimer,
-- pullEvent, sleep, random, label (function), device (function), readFile (function path -> string | nil).
-- CC Lua 5.1.
local environment = require("net_lib.env")
local message = require("net_lib.message")
local modem = require("net_lib.modem")

local M = {}

M.MIN_GAP = 2
M.HELLO_JITTER = 1.5
M.HELLO_GAP = 5
M.INSTALL_DAT = "/.install.dat"

local EPSILON = 0.05 -- timer granularity: a timer may fire a tick early on the clock
local PROGRAM_FIELDS = { state = true, code = true, text = true, notices = true, values = true }
local COMPARED = { "state", "code", "text", "label", "notices", "values", "commands" }

local function deepCopy(v)
  if type(v) ~= "table" then return v end
  local out = {}
  for k, x in pairs(v) do out[k] = deepCopy(x) end
  return out
end

local function deepEqual(a, b)
  if type(a) ~= type(b) then return false end
  if type(a) ~= "table" then return a == b end
  for k, v in pairs(a) do
    if not deepEqual(v, b[k]) then return false end
  end
  for k in pairs(b) do
    if a[k] == nil then return false end
  end
  return true
end

local Presence = {}
Presence.__index = Presence

-- opts: program (required), modems, env.
function M.new(opts)
  opts = opts or {}
  local program = opts.program
  if not message.isName(program) then
    error("net_lib.presence.new: program must be a code-pattern name, got " .. tostring(program), 2)
  end
  local modems = modem.checkSelection(opts.modems)
  local env = environment.new(opts.env)

  local self = setmetatable({
    program = program, env = env, modems = modems,
    prog = {}, board = {}, commands = nil,
    seq = 0, sent = 0, dropped = 0,
    started = false, openSides = {}, stopped = false,
    force = false, crashPending = false, code = nil, lastSent = nil, lastSendAt = nil,
    sendTimer = nil, sendDue = nil, helloTimer = nil, helloDue = nil, helloAt = nil,
  }, Presence)

  self.boot = env.epoch()
  self.since = self.boot
  self.key = "ok\0"
  self.label = env.label()
  if type(self.label) ~= "string" then self.label = nil end
  local device = env.device()
  self.device = message.DEVICES[device] and device or "computer"
  self.version = nil
  local text = env.readFile(M.INSTALL_DAT)
  if type(text) == "string" then
    local ok, dat = pcall(textutils.unserialise, text)
    if ok and type(dat) == "table" and type(dat.packages) == "table" then
      local entry = dat.packages[program]
      if type(entry) == "table" and type(entry.version) == "string" then
        self.version = message.clean(entry.version, message.MAX_NAME)
      end
    end
  end
  return self
end

-- Effective status as it would be built now (seq is the number of the last status sent).
function Presence:status()
  local function pick(field)
    local v = self.prog[field]
    if v == nil then v = self.board[field] end
    return v
  end
  return {
    program = self.program, version = self.version, label = self.label, device = self.device,
    boot = self.boot, seq = self.seq, since = self.since,
    state = pick("state") or "ok", code = pick("code"), text = pick("text"),
    notices = deepCopy(pick("notices")), values = deepCopy(pick("values")),
    commands = deepCopy(self.commands),
  }
end

-- since moves only when state or code changes.
function Presence:touch()
  local st = self:status()
  local key = st.state .. "\0" .. (st.code or "")
  if key ~= self.key then
    local wasCrashed = self.code == "crashed"
    self.key = key
    self.code = st.code
    self.since = self.env.epoch()
    -- armed only when the code changes into "crashed"; a state change while crashed keeps the gap
    if st.code ~= "crashed" then
      self.crashPending = false
    elseif not wasCrashed then
      self.crashPending = true
    end
  end
end

function Presence:changed()
  if not self.lastSent then return true end
  local st = self:status()
  for _, f in ipairs(COMPARED) do
    if not deepEqual(st[f], self.lastSent[f]) then return true end
  end
  return false
end

function Presence:cancelSendTimer()
  if self.sendTimer then self.env.cancelTimer(self.sendTimer) end
  self.sendTimer, self.sendDue = nil, nil
end

function Presence:cancelHelloTimer()
  if self.helloTimer then self.env.cancelTimer(self.helloTimer) end
  self.helloTimer, self.helloDue = nil, nil
end

-- Broadcasts now. A failed broadcast leaves the status pending without a timer.
function Presence:send()
  self:cancelSendTimer()
  local st = self:status()
  st.seq = self.seq + 1
  local msg = message.build("status", st)
  local ok = pcall(self.env.rednet.broadcast, msg, message.PROTOCOL)
  if not ok then return false end
  self.seq = st.seq
  self.sent = self.sent + 1
  self.lastSendAt = self.env.clock()
  self.lastSent = st
  self.force = false
  if st.code == "crashed" then self.crashPending = false end
  return true
end

-- Sends when something changed (or a hello asked), respecting MIN_GAP with one timer at most.
function Presence:trySend()
  if self.stopped or next(self.openSides) == nil then return end
  local now
  if self.sendDue then
    now = self.env.clock()
    if environment.timerOverdue(self.sendDue, now) then self:cancelSendTimer() end
  end
  if self.crashPending then
    self:send()
    return
  end
  if not self.force and not self:changed() then return end
  if self.lastSendAt then
    local due = self.lastSendAt + M.MIN_GAP
    local wait = due - (now or self.env.clock())
    if wait > EPSILON then
      if not self.sendTimer then
        self.sendTimer = self.env.startTimer(wait)
        self.sendDue = due
      end
      return
    end
  end
  self:send()
end

-- Patch: state, code, text, notices, values; false clears a field. Raises on a bad patch.
function Presence:set(patch)
  if type(patch) ~= "table" then error("net_lib.presence: set needs a table", 2) end
  local staged = {}
  for k, v in pairs(patch) do
    if not PROGRAM_FIELDS[k] then error("net_lib.presence: cannot set " .. tostring(k), 2) end
    if v == false then
      staged[k] = false
    elseif k == "state" then
      if not message.STATES[v] then error("net_lib.presence: bad state " .. tostring(v), 2) end
      staged[k] = v
    elseif k == "code" then
      if not message.isName(v) then
        error("net_lib.presence: bad code " .. tostring(v), 2)
      end
      staged[k] = v
    elseif k == "text" then
      if not message.isText(v) then error("net_lib.presence: text must be a string", 2) end
      staged[k] = message.clean(v, message.MAX_TEXT)
    else
      local normalize = k == "notices" and message.normalizeNotices or message.normalizeValues
      local list, reason = normalize(v, true)
      if not list then error("net_lib.presence: " .. reason, 2) end
      staged[k] = list
    end
  end
  for k, v in pairs(staged) do
    if v == false then self.prog[k] = nil else self.prog[k] = v end
  end
  self:touch()
  self:trySend()
end

-- The command names this machine accepts (net_lib.command): its own layer, kept across reset.
-- A list of at most 8 names; raises on anything else. Sends when the list changed.
function Presence:setCommands(list)
  local names, reason = message.checkCommands(list)
  if not names then error("net_lib.presence: " .. reason, 2) end
  self.commands = names
  self:trySend()
end

-- Clears the program layer (boot and seq stay; so do the commands).
function Presence:reset()
  self.prog = {}
  self:touch()
  self:trySend()
end

local function boardValues(rows)
  local out = {}
  if type(rows) ~= "table" then return out end
  for _, r in ipairs(rows) do
    if #out >= 3 then break end
    if type(r) == "table" then
      local label, value = r.label, r.value
      if label == nil and value == nil then label, value = r[1], r[2] end
      local entry = message.normalizeValue(label, value)
      if entry then out[#out + 1] = entry end
    end
  end
  return out
end

-- Replaces the board layer from a ui_lib board model (state, action, title, rows, pages, notices).
function Presence:fromBoard(model)
  local layer = {}
  if type(model) == "table" then
    if message.STATES[model.state] then layer.state = model.state end
    local notices = message.normalizeNotices(model.notices)
    layer.notices = notices
    local text = model.action
    if not (message.isText(text) and tostring(text) ~= "") then
      text = notices[#notices] and notices[#notices].heading
    end
    if not (message.isText(text) and tostring(text) ~= "") then text = model.title end
    if message.isText(text) and tostring(text) ~= "" then layer.text = message.clean(text, message.MAX_TEXT) end
    local rows = model.rows
    if rows == nil and type(model.pages) == "table" and type(model.pages[1]) == "table" then
      rows = model.pages[1].rows
    end
    layer.values = boardValues(rows)
  end
  self.board = layer
  self:touch()
  self:trySend()
end

-- Only a modem attaching, or a tracked open modem detaching, changes anything; skip the scan otherwise.
function Presence:onPeripheral(ev, side)
  if ev == "peripheral" then
    if not modem.isModem(self.env, side) then return end
  elseif not self.openSides[side] then
    return
  end
  self:updateModems(ev == "peripheral")
end

function Presence:updateModems(open)
  if open then modem.openAll(self.env, self.modems) end
  local previous = self.openSides
  self.openSides = modem.openSides(self.env)
  if next(self.openSides) == nil then
    self:cancelSendTimer()
    self:cancelHelloTimer()
  elseif modem.hasNewSide(previous, self.openSides) then
    self.force = true
    self:trySend()
  end
end

function Presence:start()
  if self.started or self.stopped then return end
  self.started = true
  self:updateModems(true)
end

-- Finish a final status when the host is about to leave its event loop. Keep the normal send gap.
function Presence:flush()
  self:start()
  if self.crashPending then
    self:trySend()
    return
  end
  if self.sendDue then
    local wait = self.sendDue - self.env.clock()
    if wait > EPSILON then self.env.sleep(wait) end
    self:trySend()
  end
end

function Presence:onHello()
  if next(self.openSides) == nil then return end
  local now = self.env.clock()
  if self.helloDue then
    if not environment.timerOverdue(self.helloDue, now) then return end
    self:cancelHelloTimer()
  end
  if self.helloAt and now - self.helloAt < M.HELLO_GAP then return end
  local delay = self.env.random() * M.HELLO_JITTER
  self.helloTimer = self.env.startTimer(delay)
  self.helloDue = now + delay
end

function Presence:onMessage(sender, msg, protocol)
  if protocol ~= message.PROTOCOL then return end
  local ok, copy = pcall(message.validate, msg)
  if not ok or not copy then
    self.dropped = self.dropped + 1
    return
  end
  if copy.kind == "hello" then self:onHello() end
end

function Presence:onTimer(id)
  if id == nil then return end
  if id == self.sendTimer then
    self.sendTimer, self.sendDue = nil, nil
    self:trySend()
  elseif id == self.helloTimer then
    self.helloTimer, self.helloDue = nil, nil
    self.helloAt = self.env.clock()
    self.force = true
    self:trySend()
  end
end

-- One event. Never raises on network input.
function Presence:handle(ev, a, b, c)
  if self.stopped then return end
  self:start()
  if ev == "rednet_message" then
    self:onMessage(a, b, c)
  elseif ev == "timer" then
    self:onTimer(a)
  elseif ev == "peripheral" or ev == "peripheral_detach" then
    self:onPeripheral(ev, a)
  end
  if self.sendDue and environment.timerOverdue(self.sendDue, self.env.clock()) then
    self:trySend()
  elseif self.crashPending then
    self:trySend()
  end
end

function Presence:run()
  self:start()
  while not self.stopped do
    self:handle(self.env.pullEvent())
  end
end

-- One bye if a modem is open; idempotent. A crash still pending gets one send attempt first.
function Presence:stop()
  if self.stopped then return end
  self.stopped = true
  -- a crash still to go out: never sent, or its text changed inside the gap
  local crashOut = self.crashPending or (self.code == "crashed" and (self.sendTimer ~= nil or self:changed()))
  self:cancelSendTimer()
  self:cancelHelloTimer()
  if next(self.openSides) ~= nil then
    if crashOut then self:send() end
    pcall(self.env.rednet.broadcast, message.build("bye", { boot = self.boot }), message.PROTOCOL)
  end
end

return M
