local pocket = require("steward.pocket_proto")
local proto = require("steward.vault_proto")

local M = {}
local Client = {}
Client.__index = Client
local sequence = 0

local function wallSeconds()
  return os.epoch("utc") / 1000
end

function M.new(opts)
  opts = opts or {}
  assert(opts.id == nil or pocket.isComputerId(opts.id), "invalid vault computer id")
  return setmetatable({
    id = opts.id, rednet = opts.rednet or _G.rednet, timeout = opts.timeout or proto.WAIT_TIMEOUT,
    clock = opts.clock or wallSeconds,
  }, Client)
end

local function matchesKind(kind, reply)
  -- Each of these fields answers one kind only.
  if (reply.recipe ~= nil) ~= (kind == "recipe" and reply.ok) then return false end
  if (reply.inventories ~= nil) ~= (kind == "inventories" and reply.ok) then return false end
  if kind == "recipe" or kind == "inventories" then
    return reply.items == nil and reply.made == nil and reply.stations == nil
  end
  if kind == "craft" then
    return reply.items == nil and (not reply.ok or (reply.made or 0) > 0)
      and (reply.ok or (reply.made or 0) == 0)
  end
  if kind == "deliver" then
    return reply.items == nil and reply.stations == nil and (not reply.ok or reply.made ~= nil)
  end
  if kind == "keep" then
    return reply.items == nil and reply.stations == nil and reply.made == nil
  end
  if kind == "stations" then
    return reply.items == nil and reply.made == nil and (reply.stations ~= nil) == reply.ok
  end
  if reply.made ~= nil then return false end
  local expectsItems = reply.ok and kind ~= "pair"
  return expectsItems == (reply.items ~= nil)
end

local function request(self, kind, fields, timeout)
  if self.id == nil then return nil, "not paired" end
  if not self.rednet then return nil, "no modem" end
  sequence = sequence + 1
  local id = ("%d-%.0f-%d"):format(os.getComputerID(), os.epoch("utc"), sequence)
  fields.v, fields.kind, fields.id = proto.V, kind, id
  local packet, why = proto.validateRequest(fields)
  if not packet then return nil, why end
  local deadline = self.clock() + (timeout or self.timeout)
  if not self.rednet.send(self.id, packet, proto.PROTOCOL) then return nil, "no modem" end

  -- The helper can answer other clients and older requests while this call is waiting.
  while true do
    local remaining = deadline - self.clock()
    if remaining <= 0 then return nil, "timeout" end
    -- rednet's timer uses game ticks. Poll briefly so slow ticks do not extend the wall deadline.
    local sender, msg = self.rednet.receive(proto.PROTOCOL, math.min(remaining, 0.25))
    if self.clock() >= deadline then return nil, "timeout" end
    if sender == self.id and type(msg) == "table" and msg.id == id then
      local reply = proto.validateReply(msg)
      if reply and matchesKind(kind, reply) then return reply end
    end
  end
end

function Client:pair(timeout)
  local reply, why = request(self, "pair", {}, timeout or 60)
  if not reply then return false, why end
  return reply.ok, reply.reason
end

local function readItems(self, kind, fields)
  local reply, why = request(self, kind, fields)
  if not reply then return nil, why end
  if not reply.ok then return nil, reply.reason or "Vault refused" end
  return reply.items
end

function Client:items(query)
  return readItems(self, "items", { query = query })
end

function Client:low()
  return readItems(self, "low", {})
end

function Client:craft(key, count)
  local reply, why = request(self, "craft", { key = key, count = count })
  -- The vault may have queued the craft before the reply was lost.
  if not reply and why == "timeout" then return nil, why end
  if not reply then return 0, why end
  return reply.made or 0, reply.reason
end

-- Moves items to the terminal or a station. Returns { moved, queued, text }, or nil, reason[, known]: known is
-- the list of station names that exist, only when `station` was named and the vault did not know it.
-- A timeout returns nil, "timeout": the delivery may have started.
function Client:deliver(key, count, station)
  local reply, why = request(self, "deliver", { key = key, count = count, station = station })
  if not reply then return nil, why end
  if reply.made == nil then return nil, reply.reason or "Vault refused", station ~= nil and reply.known or nil end
  return { moved = reply.made, queued = reply.queued == true, text = reply.reason }
end

-- Sets (count > 0) or removes (count 0) a station's keep rule. Returns true, or false, why[, known]: known is
-- the list of existing station names when the vault did not know the station. A timeout returns nil, "timeout".
function Client:keep(station, key, count)
  local reply, why = request(self, "keep", { station = station, key = key, count = count })
  if not reply then
    if why == "timeout" then return nil, why end
    return false, why
  end
  return reply.ok, reply.reason, reply.known
end

function Client:stations()
  local reply, why = request(self, "stations", {})
  if not reply then return nil, why end
  if not reply.ok then return nil, reply.reason or "Vault refused" end
  return reply.stations
end

-- Recipe math for a key: { output_count, ingredients, can_make, missing }, or nil, reason.
function Client:recipe(key, count)
  local reply, why = request(self, "recipe", { key = key, count = count })
  if not reply then return nil, why end
  if not reply.ok then return nil, reply.reason or "Vault refused" end
  return reply.recipe
end

-- Non-storage inventories on the vault's network: { list, truncated }, or nil, reason.
function Client:inventories(filter)
  local reply, why = request(self, "inventories", { filter = filter })
  if not reply then return nil, why end
  if not reply.ok then return nil, reply.reason or "Vault refused" end
  return reply.inventories
end

return M
