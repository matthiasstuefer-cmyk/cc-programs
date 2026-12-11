-- net_lib.command: the second rednet protocol, next to presence. A paired computer sends a machine a
-- named command (pause, resume, restart ...) and gets a reply. Presence only lists the command names;
-- labels and confirm flags come from `describe`.
--
-- Server (the machine):
--   local cmd = command.new({ presence = p, trustFile = "/.net_lib_trust.dat",
--     handlers = { pause = { label = "Pause", confirm = false, available = fn?, run = function(args, sender) return true, "Paused" end } } })
--   parallel.waitForAny(mainLoop, function() cmd:run() end)    -- or feed cmd:handle(ev, ...) from a loop
--   cmd:pending() -> { id, expires } | nil   -- a pair request waiting for the player
--   cmd:decide(true | false)                 -- Allow / Deny; cmd:unpairAll(); cmd:refreshCommands()
-- Client (the controlling computer, blocking):
--   local c = command.client()
--   c:pair(id) -> ok, reason      c:send(id, name, args) -> ok, text | nil, "No answer from #N"
--   c:describe(id) -> { { name, label, confirm? } } | nil, reason      c:unpair(id) -> true | false, reason
--
-- Packets (protocol "net_lib.command", tables with v = 1 and kind; `id` is the sender's request id, `re` echoes it):
--   in:  command {id, name, args?}  pair {id}  unpair {id}  describe {id}
--   out: reply {re, ok, text?}  pair_reply {re, ok, reason?}  describe_reply {re, commands}  unpair_reply {re, ok, reason?}
-- Server order of checks: shape (bounded, dropped silently) -> rate (4 per sender per second, excess
-- dropped; an unpair from a trusted sender is exempt) -> describe / pair / unpair -> trust (trust file or extraTrust(id)) else "not paired" -> handler
-- (pcall; an error replies "failed"). The rednet sender id is used only to compare against the trust list
-- and to address the reply; every field is validated like net_lib.message. Pairing: one pending request,
-- 60 s to decide, then "timeout"; a second request while one waits gets "busy"; a full trust list "full".
-- A "net_lib_pair" event is queued when a request arrives and when it ends, so UIs can redraw.
-- env (optional, for tests): as net_lib.presence plus queueEvent. CC Lua 5.1.
local environment = require("net_lib.env")
local message = require("net_lib.message")
local trust = require("net_lib.trust")

local M = {}

M.PROTOCOL = "net_lib.command"
M.V = 1
M.MAX_ENTRIES = 48
M.MAX_DEPTH = 2
M.MAX_ARGS = 4
M.RATE_COUNT = 4     -- packets per sender ...
M.RATE_WINDOW = 1    -- ... per this many seconds
M.MAX_SENDERS = 64   -- senders tracked by the rate limiter
M.PAIR_TIMEOUT = 60
M.REPLY_TIMEOUT = 5
M.PAIR_WAIT = 65
M.SLICE = 0.5        -- longest single client timer
M.TRUST_FILE = "/.net_lib_trust.dat"

local REQUESTS = { command = true, pair = true, unpair = true, describe = true }
local RESPONSES = { reply = true, pair_reply = true, describe_reply = true, unpair_reply = true }

-- Shape -------------------------------------------------------------------

local function isId(n)
  return message.finite(n) and n == math.floor(n) and n >= 0 and n < 2 ^ 31
end

-- A clean copy of an args list (strings up to MAX_TEXT bytes, finite numbers), or nil, reason.
local function validArgs(args)
  if type(args) ~= "table" then return nil, "bad args" end
  local n = message.arrayLength(args)
  if not n or n > M.MAX_ARGS then return nil, "bad args" end
  local out = {}
  for i = 1, n do
    local a = args[i]
    if type(a) == "string" and #a <= message.MAX_TEXT then
      out[i] = message.clean(a, message.MAX_TEXT)
    elseif message.finite(a) then
      out[i] = a
    else
      return nil, "bad args"
    end
  end
  return out
end

local function optText(msg, field, max, out)
  local s = msg[field]
  if s == nil then return true end
  if type(s) ~= "string" or #s > max then return false end
  out[field] = message.clean(s, max)
  return true
end

-- Requests (server side). Returns a fresh copy or nil, reason.
local function validateRequest(msg)
  if type(msg) ~= "table" then return nil, "not a table" end
  if message.checkBounds(msg, M.MAX_ENTRIES, M.MAX_DEPTH) then return nil, "too big" end
  if msg.v ~= M.V then return nil, "bad v" end
  local kind = msg.kind
  if type(kind) ~= "string" or not REQUESTS[kind] then return nil, "bad kind" end
  if not isId(msg.id) then return nil, "bad id" end
  local out = { v = M.V, kind = kind, id = msg.id }
  if kind == "command" then
    if not message.isName(msg.name) then return nil, "bad name" end
    out.name = msg.name
    out.args = {}
    if msg.args ~= nil then
      local args, reason = validArgs(msg.args)
      if not args then return nil, reason end
      out.args = args
    end
  end
  return out
end

-- Responses (client side).
local function validateCommands(list)
  local out = {}
  if type(list) ~= "table" then return out end
  for i = 1, #list do
    local e = list[i]
    if #out >= message.MAX_COMMANDS then break end
    if type(e) == "table" and message.isName(e.name) and type(e.label) == "string" and #e.label <= message.MAX_NAME
      and (e.confirm == nil or type(e.confirm) == "boolean") then
      local entry = { name = e.name, label = message.clean(e.label, message.MAX_NAME) }
      if e.confirm then entry.confirm = true end
      out[#out + 1] = entry
    end
  end
  return out
end

local function validateResponse(msg)
  if type(msg) ~= "table" then return nil, "not a table" end
  if message.checkBounds(msg, M.MAX_ENTRIES, M.MAX_DEPTH) then return nil, "too big" end
  if msg.v ~= M.V then return nil, "bad v" end
  local kind = msg.kind
  if type(kind) ~= "string" or not RESPONSES[kind] then return nil, "bad kind" end
  if not isId(msg.re) then return nil, "bad re" end
  local out = { v = M.V, kind = kind, re = msg.re }
  if kind == "describe_reply" then
    out.commands = validateCommands(msg.commands)
    return out
  end
  if type(msg.ok) ~= "boolean" then return nil, "bad ok" end
  out.ok = msg.ok
  if not optText(msg, "text", message.MAX_TEXT, out) then return nil, "bad text" end
  if not optText(msg, "reason", message.MAX_NAME, out) then return nil, "bad reason" end
  return out
end

-- Server -----------------------------------------------------------------------

local Command = {}
Command.__index = Command

-- Handler names by their optional numeric `order` (default: last), ties by name.
local function sortedNames(handlers)
  local names = {}
  for name in pairs(handlers) do names[#names + 1] = name end
  local function order(name)
    local o = handlers[name].order
    return type(o) == "number" and o == o and o or math.huge
  end
  table.sort(names, function(a, b)
    local oa, ob = order(a), order(b)
    if oa ~= ob then return oa < ob end
    return a < b
  end)
  return names
end

-- opts: handlers (required; each may carry a numeric `order`, lower first, default last), presence, trustFile, extraTrust,
-- onUnpair (fn(sender), called after an `unpair` packet removed the sender from the trust file: a program whose
-- extraTrust keeps trusting the sender elsewhere drops it there too), env.
function M.new(opts)
  opts = opts or {}
  local handlers = opts.handlers
  if type(handlers) ~= "table" then error("net_lib.command.new: handlers must be a table", 2) end
  local count = 0
  for name, h in pairs(handlers) do
    count = count + 1
    if not message.isName(name) then error("net_lib.command.new: bad command name " .. tostring(name), 2) end
    if type(h) ~= "table" or type(h.run) ~= "function" or type(h.label) ~= "string" then
      error("net_lib.command.new: handler " .. name .. " needs a label and run", 2)
    end
    if h.available ~= nil and type(h.available) ~= "function" then
      error("net_lib.command.new: handler " .. name .. " available must be a function", 2)
    end
  end
  if count > message.MAX_COMMANDS then
    error("net_lib.command.new: at most " .. message.MAX_COMMANDS .. " commands", 2)
  end
  if opts.extraTrust ~= nil and type(opts.extraTrust) ~= "function" then
    error("net_lib.command.new: extraTrust must be a function", 2)
  end
  if opts.onUnpair ~= nil and type(opts.onUnpair) ~= "function" then
    error("net_lib.command.new: onUnpair must be a function", 2)
  end
  local env = environment.new(opts.env)
  local self = setmetatable({
    env = env, presence = opts.presence, handlers = handlers, extraTrust = opts.extraTrust, onUnpair = opts.onUnpair,
    trust = trust.load(opts.trustFile or M.TRUST_FILE), names = sortedNames(handlers),
    rate = {}, rateCount = 0, pend = nil, pairTimer = nil, dropped = 0, stopped = false,
  }, Command)
  self:refreshCommands()
  return self
end

local function available(h)
  if h.available == nil then return true end
  local ok, result = pcall(h.available)
  return ok and result and true or false
end

-- The handlers offered right now, in name order.
function Command:offered()
  local out = {}
  for _, name in ipairs(self.names) do
    if available(self.handlers[name]) then out[#out + 1] = name end
  end
  return out
end

-- Tells presence which commands exist right now (handlers with an `available` function that says no are left out).
function Command:refreshCommands()
  if self.presence then pcall(self.presence.setCommands, self.presence, self:offered()) end
end

function Command:send(to, pkt)
  return pcall(self.env.rednet.send, to, pkt, M.PROTOCOL)
end

function Command:notifyPair()
  if self.env.queueEvent then pcall(self.env.queueEvent, "net_lib_pair") end
end

-- At most RATE_COUNT packets per sender in any RATE_WINDOW seconds.
function Command:allow(sender)
  local now = self.env.clock()
  local list = self.rate[sender]
  if not list then
    if self.rateCount >= M.MAX_SENDERS and not self:trusted(sender) then
      for id, l in pairs(self.rate) do
        if now - l[#l] >= M.RATE_WINDOW then
          self.rate[id] = nil
          self.rateCount = self.rateCount - 1
        end
      end
      if self.rateCount >= M.MAX_SENDERS then return false end
    end
    list = {}
    self.rate[sender] = list
    self.rateCount = self.rateCount + 1
  end
  while #list > 0 and now - list[1] >= M.RATE_WINDOW do table.remove(list, 1) end
  if #list >= M.RATE_COUNT then return false end
  list[#list + 1] = now
  return true
end

function Command:trusted(sender)
  if self.trust:has(sender) then return true end
  if self.extraTrust then
    local ok, result = pcall(self.extraTrust, sender)
    return ok and result == true
  end
  return false
end

function Command:endPending(reply)
  local pend = self.pend
  if not pend then return end
  self.pend = nil
  if self.pairTimer then self.env.cancelTimer(self.pairTimer) end
  self.pairTimer = nil
  reply.v, reply.kind, reply.re = M.V, "pair_reply", pend.req
  self:send(pend.id, reply)
  self:notifyPair()
end

local EPSILON = 0.05 -- a timer may fire a tick early on the wall clock

function Command:expire()
  if not self.pend then return end
  local left = self.pend.expires - self.env.clock()
  if left <= EPSILON then
    self:endPending({ ok = false, reason = "timeout" })
  elseif not self.pairTimer then
    -- The timer fired early: wait out the rest instead of hanging on an idle machine.
    self.pairTimer = self.env.startTimer(left)
  end
end

-- { id, expires } of the pair request waiting for a decision, or nil.
function Command:pending()
  self:expire()
  if not self.pend then return nil end
  return { id = self.pend.id, expires = self.pend.expires }
end

-- Allow (true) or deny the waiting pair request. Returns true when there was one and it was decided.
function Command:decide(allow)
  self:expire()
  if not self.pend then return false end
  if allow then
    local ok, reason = self.trust:add(self.pend.id)
    if ok then
      self:endPending({ ok = true })
    else
      self:endPending({ ok = false, reason = reason == "full" and "full" or "failed" })
    end
  else
    self:endPending({ ok = false, reason = "denied" })
  end
  return true
end

-- Forgets every paired computer (the extraTrust ids stay).
function Command:unpairAll()
  return self.trust:clear()
end

function Command:onPair(sender, pkt)
  if self:trusted(sender) then
    self:send(sender, { v = M.V, kind = "pair_reply", re = pkt.id, ok = true })
    return
  end
  local reason
  if self.pend then
    reason = "busy"
  elseif #self.trust:list() >= trust.MAX_IDS then
    reason = "full"
  elseif self.trust.locked then
    reason = "failed"
  end
  if reason then
    self:send(sender, { v = M.V, kind = "pair_reply", re = pkt.id, ok = false, reason = reason })
    return
  end
  self.pend = { id = sender, req = pkt.id, expires = self.env.clock() + M.PAIR_TIMEOUT }
  self.pairTimer = self.env.startTimer(M.PAIR_TIMEOUT)
  self:notifyPair()
end

function Command:onDescribe(sender, pkt)
  local commands = {}
  for _, name in ipairs(self:offered()) do
    local h = self.handlers[name]
    local entry = { name = name, label = message.clean(h.label, message.MAX_NAME) }
    if h.confirm then entry.confirm = true end
    commands[#commands + 1] = entry
  end
  self:send(sender, { v = M.V, kind = "describe_reply", re = pkt.id, commands = commands })
end

function Command:onCommand(sender, pkt)
  local function reply(ok, text)
    local r = { v = M.V, kind = "reply", re = pkt.id, ok = ok }
    if message.isText(text) then r.text = message.clean(text, message.MAX_TEXT) end
    self:send(sender, r)
  end
  if not self:trusted(sender) then return reply(false, "not paired") end
  local h = self.handlers[pkt.name]
  if not h then return reply(false, "unknown command") end
  if not available(h) then return reply(false, "unavailable") end
  local ran, ok, text = pcall(h.run, pkt.args, sender)
  if not ran then return reply(false, "failed") end
  reply(ok and true or false, text)
  self:refreshCommands()
end

-- Removes the sender from the trust file, then answers { ok, reason? }: ok = true once the sender is no longer
-- trusted at all (also when it never was), else the reason ("locked", "cannot save", "still trusted").
function Command:answerUnpair(sender, pkt)
  local removed, why = self.trust:remove(sender)
  if self.onUnpair then pcall(self.onUnpair, sender) end
  local reply = { v = M.V, kind = "unpair_reply", re = pkt.id, ok = true }
  if not removed then
    reply.ok, reply.reason = false, why == "locked" and "locked" or "cannot save"
  elseif self:trusted(sender) then
    reply.ok, reply.reason = false, "still trusted"
  end
  self:send(sender, reply)
end

function Command:onMessage(sender, msg, protocol)
  if protocol ~= M.PROTOCOL then return end
  if not isId(sender) then return end
  local ok, pkt = pcall(validateRequest, msg)
  if not ok or not pkt then
    self.dropped = self.dropped + 1
    return
  end
  -- A trusted sender's unpair skips the rate limit, so a burst cannot make it fail. It is bounded: the first one
  -- removes the sender, and a sender that is not trusted any more is rate limited again.
  if pkt.kind == "unpair" and self:trusted(sender) then return self:answerUnpair(sender, pkt) end
  if not self:allow(sender) then return end
  if pkt.kind == "describe" then
    self:onDescribe(sender, pkt)
  elseif pkt.kind == "pair" then
    self:onPair(sender, pkt)
  elseif pkt.kind == "unpair" then
    self:answerUnpair(sender, pkt)
  else
    self:onCommand(sender, pkt)
  end
end

-- One event. Never raises on network input.
function Command:handle(ev, a, b, c)
  if self.stopped then return end
  self:expire()
  if ev == "rednet_message" then
    self:onMessage(a, b, c)
  elseif ev == "timer" and a ~= nil and a == self.pairTimer then
    self.pairTimer = nil
    self:expire()
  end
end

function Command:run()
  while not self.stopped do
    self:handle(self.env.pullEvent())
  end
end

-- Ends run and any waiting pair request (the requester hears "timeout").
function Command:stop()
  if self.stopped then return end
  self:endPending({ ok = false, reason = "timeout" })
  self.stopped = true
end

-- Client -----------------------------------------------------------------------

local Client = {}
Client.__index = Client

function M.client(opts)
  opts = opts or {}
  local env = environment.new(opts.env)
  return setmetatable({ env = env, n = env.epoch() % 2 ^ 24 }, Client)
end

local function checkTarget(id)
  if not isId(id) then error("net_lib.command: bad computer id " .. tostring(id), 3) end
end

-- Sends a packet and waits for the matching response. Returns the validated response, or nil, reason.
function Client:request(id, kind, fields, expect, timeout)
  self.n = self.n + 1
  local rid = self.n % 2 ^ 30
  local pkt = { v = M.V, kind = kind, id = rid }
  for k, v in pairs(fields or {}) do pkt[k] = v end
  local sent, result = pcall(self.env.rednet.send, id, pkt, M.PROTOCOL)
  if not sent or result == false then return nil, "No modem" end
  -- Wait in short slices against the wall-clock deadline: timers run on game ticks, so a slow server
  -- would otherwise stretch the wait.
  local deadline = self.env.clock() + timeout
  while true do
    local remaining = deadline - self.env.clock()
    if remaining <= 0 then return nil, "No answer from #" .. id end
    local timer = self.env.startTimer(math.min(remaining, M.SLICE))
    while true do
      local ev, a, b, c = self.env.pullEvent()
      if ev == "timer" and a == timer then break end
      if ev == "rednet_message" and a == id and c == M.PROTOCOL then
        local ok, copy = pcall(validateResponse, b)
        if ok and copy and copy.kind == expect and copy.re == rid then
          self.env.cancelTimer(timer)
          return copy
        end
      end
    end
  end
end

-- Asks computer `id` to trust this one; waits up to `timeout` seconds (default 65) for the player there.
-- Returns true, or false, reason ("denied", "busy", "full", "timeout", "No answer from #N", ...).
function Client:pair(id, timeout)
  checkTarget(id)
  local r, reason = self:request(id, "pair", nil, "pair_reply", timeout or M.PAIR_WAIT)
  if not r then return false, reason end
  if r.ok then return true end
  return false, r.reason or "refused"
end

-- Returns ok, text from the machine, or nil, "No answer from #N".
function Client:send(id, name, args)
  checkTarget(id)
  if not message.isName(name) then error("net_lib.command: bad command name " .. tostring(name), 2) end
  local fields = { name = name }
  if args ~= nil then
    local clean, reason = validArgs(args)
    if not clean then error("net_lib.command: " .. reason, 2) end
    fields.args = clean
  end
  local r, reason = self:request(id, "command", fields, "reply", M.REPLY_TIMEOUT)
  if not r then return nil, reason end
  return r.ok, r.text
end

-- The machine's commands { { name, label, confirm? } }, or nil, reason. Needs no pairing.
function Client:describe(id)
  checkTarget(id)
  local r, reason = self:request(id, "describe", nil, "describe_reply", M.REPLY_TIMEOUT)
  if not r then return nil, reason end
  return r.commands
end

-- Tells the machine to forget this computer and waits for its answer. Returns true only when the machine
-- confirmed it; else false, reason ("No answer from #N" also for a machine on a net_lib from before the
-- answer existed: it may or may not have removed this computer).
function Client:unpair(id)
  checkTarget(id)
  local r, reason = self:request(id, "unpair", nil, "unpair_reply", M.REPLY_TIMEOUT)
  if not r then return false, reason end
  if r.ok then return true end
  return false, r.reason or "refused"
end

return M
