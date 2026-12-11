-- route.v1 rednet protocol: message validation, ack/retry, dedup and pairing.
-- Library only: starts no timers, loops or traffic. Everything happens inside a
-- call a program makes (send, request, accept, ack).
--
-- Message: { v = 1, id = "<sender>-<counter>", type = "...", ... }
-- Ack:     { type = "ack", re = "<request id>", ok = bool, data = { ... } }
--          data.err (string) marks a refusal; ok is false then.
-- Dropped by design: `request` ignores every received message that is not the
-- matching ack (the client is a simple blocking API; nothing is queued).
-- Dedup memory (last 64 ids per paired sender; one global LRU of 32 for
-- unpaired pair/status) and the pending queue live in RAM;
-- pairing and the id counter are persisted through turtle_lib.state.
-- Pending queue: messages that arrive while `request` waits for its ack (done,
-- failed, progress, ask, ...) are kept, at most 16, oldest dropped first, and
-- handed out by ep:receive before it reads the network again. Stale acks are
-- not queued.

local state = require("turtle_lib.state")

local M = {}

M.PROTOCOL = "route.v1"

M.MAX_ID = 64
M.MAX_STRING = 256
-- Deep enough for a job with nested repeat/if steps and conditions (lib_put, lib_get).
M.MAX_DEPTH = 16
-- Most tables and values one message may hold (bounds work and memory per message).
M.MAX_NODES = 2000
M.DEDUP_WINDOW = 64
M.CODE_TTL_MS = 120000
M.MAX_WRONG_CODES = 5
M.MAX_WRONG_TOTAL = 15
M.GUEST_WINDOW = 32
M.PENDING_MAX = 16
M.COUNTER_BLOCK = 100

local TYPE_LIST = {
  "pair", "unpair", "status", "run", "abort", "home",
  "rec_start", "rec_move", "rec_action", "rec_undo", "rec_mark_place",
  "rec_end_pattern", "rec_observe", "rec_mark_start", "rec_wrap_repeat",
  "rec_wrap_if", "rec_wait", "rec_bp_start", "rec_bp_end", "rec_stop",
  "lib_get", "lib_put", "log_get", "inv_get", "answer", "recover_drive", "recover_rezero",
  "ack", "progress", "done", "failed", "ask",
}

M.TYPES = {}
for _, name in ipairs(TYPE_LIST) do
  M.TYPES[name] = true
end

-- seen: tables on the current path (cycles), plus seen.nodes: tables and values so far.
local function checkValue(value, depth, seen)
  seen.nodes = seen.nodes + 1
  if seen.nodes > M.MAX_NODES then
    return false, "too many values"
  end
  local kind = type(value)
  if kind == "string" then
    if #value > M.MAX_STRING then
      return false, "string too long"
    end
    return true
  elseif kind == "number" or kind == "boolean" then
    return true
  elseif kind == "table" then
    if depth > M.MAX_DEPTH then
      return false, "nested too deep"
    end
    if seen[value] then
      return false, "cyclic table"
    end
    seen[value] = true
    for key, inner in pairs(value) do
      local keyKind = type(key)
      if keyKind == "string" then
        if #key > M.MAX_STRING then
          return false, "key too long"
        end
      elseif keyKind ~= "number" then
        return false, "bad key type"
      end
      local ok, err = checkValue(inner, depth + 1, seen)
      if not ok then
        return false, err
      end
    end
    seen[value] = nil
    return true
  end
  return false, "unsupported value type " .. kind
end

function M.validate(msg)
  if type(msg) ~= "table" then
    return nil, "not a table"
  end
  if msg.v ~= 1 then
    return nil, "unsupported version"
  end
  if type(msg.id) ~= "string" or msg.id == "" or #msg.id > M.MAX_ID then
    return nil, "bad id"
  end
  if type(msg.type) ~= "string" or not M.TYPES[msg.type] then
    return nil, "unknown type"
  end
  local ok, err = checkValue(msg, 1, { nodes = 0 })
  if not ok then
    return nil, err
  end
  return true
end

local function copyShallow(t)
  local out = {}
  for k, v in pairs(t or {}) do
    out[k] = v
  end
  return out
end

local function migrate(data)
  data = type(data) == "table" and data or {}
  data.v = 1
  data.reserved = tonumber(data.reserved) or 0
  data.trusted = type(data.trusted) == "table" and data.trusted or {}
  return data
end

local function defaultNow()
  if os.epoch then
    return os.epoch("utc")
  end
  return os.clock() * 1000
end

-- Compares without stopping at the first differing digit.
local function sameCode(a, b)
  if type(a) ~= "string" or type(b) ~= "string" or #a ~= #b then
    return false
  end
  local diff = 0
  for i = 1, #a do
    if a:byte(i) ~= b:byte(i) then
      diff = diff + 1
    end
  end
  return diff == 0
end

local Endpoint = {}
Endpoint.__index = Endpoint

function M.endpoint(opts)
  opts = opts or {}
  assert(opts.rednet, "route_proto.endpoint needs opts.rednet")
  assert(opts.selfId ~= nil, "route_proto.endpoint needs opts.selfId")

  local path = opts.pairingPath or "state/route/pairing.dat"
  local data = migrate(state.load(path, { v = 1 }))
  local now = opts.now or defaultNow

  local ep = setmetatable({
    rednet = opts.rednet,
    selfId = opts.selfId,
    label = opts.label,
    isTurtle = opts.isTurtle and true or false,
    path = path,
    now = now,
    data = data,
    -- Resume after the reserved block so an id is never reused after a reboot.
    counter = data.reserved,
    seen = {},
    guest = { order = {}, byId = {} },
    pending = {},
    pairing = nil,
  }, Endpoint)
  return ep
end

function Endpoint:_save()
  local ok, err = state.save(self.path, self.data)
  if not ok then
    error("route_proto: cannot save " .. self.path .. ": " .. tostring(err))
  end
end

function Endpoint:_nextCounter()
  self.counter = self.counter + 1
  if self.counter > self.data.reserved then
    self.data.reserved = self.counter + M.COUNTER_BLOCK - 1
    self:_save()
  end
  return self.counter
end

function Endpoint:host()
  if self.label and self.rednet.host then
    self.rednet.host(M.PROTOCOL, self.label)
  end
end

function Endpoint:_build(msgType, body)
  local msg = copyShallow(body)
  msg.v = 1
  msg.id = tostring(self.selfId) .. "-" .. self:_nextCounter()
  msg.type = msgType
  local ok, err = M.validate(msg)
  if not ok then
    return nil, err
  end
  return msg
end

function Endpoint:_transmit(to, msg)
  return self.rednet.send(to, msg, M.PROTOCOL) ~= false
end

-- Fire and forget. Returns the message id, or nil, err when the message is invalid.
function Endpoint:send(to, msgType, body)
  local msg, err = self:_build(msgType, body)
  if not msg then
    return nil, err
  end
  if not self:_transmit(to, msg) then
    return nil, "no modem"
  end
  return msg.id, msg
end

-- Sends and waits for the matching ack, resending the same id each retry.
-- Blocks only inside this call. Returns the ack message, or nil, "timeout".
function Endpoint:request(to, msgType, body, opts)
  opts = opts or {}
  local timeout = opts.timeout or 2
  local retries = opts.retries or 5
  local msg, err = self:_build(msgType, body)
  if not msg then
    return nil, err
  end
  for _ = 1, retries + 1 do
    if not self:_transmit(to, msg) then
      return nil, "no modem"
    end
    local deadline = self.now() + timeout * 1000
    while true do
      local remaining = (deadline - self.now()) / 1000
      if remaining <= 0 then
        break
      end
      local from, reply = self.rednet.receive(M.PROTOCOL, remaining)
      if not from then
        break
      end
      if M.validate(reply) then
        if from == to and reply.type == "ack" and reply.re == msg.id then
          return reply
        elseif reply.type ~= "ack" then
          self:_enqueue(from, reply)
        end
      end
    end
  end
  return nil, "timeout"
end

function Endpoint:_enqueue(from, msg)
  self.pending[#self.pending + 1] = { from = from, msg = msg }
  while #self.pending > M.PENDING_MAX do
    table.remove(self.pending, 1)
  end
end

-- True when messages that arrived during a request wait in the pending queue.
function Endpoint:hasPending()
  return #self.pending > 0
end

-- Next message: the pending queue first, then the network. Returns from, msg
-- (unvalidated for network messages; run it through accept).
function Endpoint:receive(timeout)
  local item = table.remove(self.pending, 1)
  if item then
    return item.from, item.msg
  end
  local from, msg = self.rednet.receive(M.PROTOCOL, timeout)
  return from, msg
end

local function remember(bucket, key, cap)
  bucket.byId[key] = {}
  bucket.order[#bucket.order + 1] = key
  while #bucket.order > cap do
    bucket.byId[table.remove(bucket.order, 1)] = nil
  end
  return bucket.byId[key]
end

local function guestKey(sender, id)
  return tostring(sender) .. "|" .. id
end

-- Paired senders get their own window; unpaired ones share one small LRU, so
-- memory stays bounded even when sender ids are spoofed.
function Endpoint:_remember(sender, id)
  if self:isPaired(sender) then
    local entry = self.seen[sender]
    if not entry then
      entry = { order = {}, byId = {} }
      self.seen[sender] = entry
    end
    return remember(entry, id, M.DEDUP_WINDOW)
  end
  return remember(self.guest, guestKey(sender, id), M.GUEST_WINDOW)
end

function Endpoint:_lookup(sender, id)
  local known = self.guest.byId[guestKey(sender, id)]
  if known then
    return known
  end
  local entry = self.seen[sender]
  return entry and entry.byId[id]
end

function Endpoint:isPaired(id)
  return self.data.trusted[id] == true
end

-- Ids of the paired computers, sorted.
function Endpoint:pairedIds()
  local out = {}
  for id, on in pairs(self.data.trusted) do
    if on == true then
      out[#out + 1] = id
    end
  end
  table.sort(out, function(a, b)
    return tostring(a) < tostring(b)
  end)
  return out
end

function Endpoint:trust(id)
  if self.data.trusted[id] ~= true then
    self.data.trusted[id] = true
    self:_save()
  end
end

function Endpoint:unpair(id)
  if self.data.trusted[id] == nil then
    return false
  end
  self.data.trusted[id] = nil
  self.seen[id] = nil
  self:_save()
  return true
end

local seeded = false

local function newCode(previous)
  local code
  repeat
    code = string.format("%04d", math.random(0, 9999))
  until code ~= previous
  return code
end

-- Returns the 4-digit code to show on the turtle screen, valid for 120 s.
function Endpoint:startPairing()
  if not seeded and os.epoch then
    math.randomseed(os.epoch("utc") % 2147483647)
    seeded = true
  end
  local previous = self.pairing and self.pairing.code
  self.pairing = { code = newCode(previous), expires = self.now() + M.CODE_TTL_MS, wrong = 0, total = 0 }
  return self.pairing.code
end

-- Current code, or nil when none was started, it was used, or it expired.
function Endpoint:pairingCode()
  local p = self.pairing
  if not p then
    return nil
  end
  if self.now() >= p.expires then
    self.pairing = nil
    return nil
  end
  return p.code
end

function Endpoint:_handlePair(sender, msg)
  local p = self.pairing
  if p and self.now() >= p.expires then
    self.pairing = nil
    p = nil
  end
  if not p then
    self:ack(sender, msg, { err = "not pairing" })
    return
  end
  if sameCode(p.code, msg.code) then
    self.pairing = nil
    self:trust(sender)
    self:ack(sender, msg, { paired = true, label = self.label })
    return
  end
  p.wrong = p.wrong + 1
  p.total = p.total + 1
  if p.total >= M.MAX_WRONG_TOTAL then
    -- Session closed until startPairing is called again.
    self.pairing = nil
  elseif p.wrong >= M.MAX_WRONG_CODES then
    -- New code, but the original expiry and the running total stay.
    p.code = newCode(p.code)
    p.wrong = 0
  end
  self:ack(sender, msg, { err = "wrong code" })
end

-- Validates and filters an incoming message. Returns the message for the caller
-- to handle, or nil, reason. Repeats of a handled id are not returned; the
-- cached ack is re-sent instead. pair and status from unpaired senders are
-- answered here (reason "handled").
function Endpoint:accept(senderId, msg)
  local ok, err = M.validate(msg)
  if not ok then
    return nil, "invalid: " .. tostring(err)
  end

  local known = self:_lookup(senderId, msg.id)
  if known then
    if known.ack then
      self:_transmit(senderId, known.ack)
    end
    return nil, "duplicate"
  end

  local paired = self:isPaired(senderId)
  if not paired then
    if msg.type == "pair" then
      self:_remember(senderId, msg.id)
      self:_handlePair(senderId, msg)
      return nil, "handled"
    elseif msg.type == "status" then
      self:_remember(senderId, msg.id)
      self:ack(senderId, msg, { paired = false, label = self.label })
      return nil, "handled"
    end
    return nil, "unpaired"
  end
  if msg.type == "pair" then
    self:_remember(senderId, msg.id)
    self:ack(senderId, msg, { paired = true, label = self.label })
    return nil, "handled"
  end

  self:_remember(senderId, msg.id)
  return msg
end

function Endpoint:ack(to, msg, data)
  local body = { re = msg.id, ok = not (data and data.err), data = data }
  local id, ackMsg = self:send(to, "ack", body)
  if not id then
    return nil, ackMsg
  end
  local known = self:_lookup(to, msg.id)
  if known then
    known.ack = ackMsg
  end
  return id
end

return M
