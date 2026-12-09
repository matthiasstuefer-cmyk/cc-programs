-- Rednet message layer between the storage computer and a crafting turtle (cc_storage_terminal mod).
-- Use it with: local protocol = require("storage_crafter.crafter_protocol")
-- Requests are tables { v = 1, id = "<computerId>-<epochMs>-<n>", type = "hello" | "inspect" | "craft", times = n (craft only) }.
-- Replies echo the request id and answer with hello_ok, inventory or crafted. Retries reuse the id so the
-- receiver can answer from its reply cache; the epoch keeps a restarted sender's ids away from the cached ones.
local M = {}

M.PROTOCOL = "storage_crafter.v1"
M.VERSION = 1
M.TIMEOUT = 5 -- seconds to wait for one attempt
M.RETRIES = 3 -- resends after the first attempt
M.CACHE_SIZE = 16
M.MAX_TIMES = 64

local MAX_ID = 64
local MAX_SLOT = 16
local TYPES = { hello = true, inspect = true, craft = true }
local REPLY_TYPES = { hello = "hello_ok", inspect = "inventory", craft = "crafted" }

local function isInt(n)
  return type(n) == "number" and n == math.floor(n)
end

-- Returns a function giving "<computerId>-<epochMs>-1", "<computerId>-<epochMs>-2", ... The epoch is read
-- once here (or passed in by tests), so two runs of the same computer never produce the same id.
function M.newIdSource(computerId, epochMs)
  epochMs = epochMs or os.epoch("utc")
  local prefix = tostring(computerId) .. "-" .. string.format("%d", math.floor(epochMs)) .. "-"
  local n = 0
  return function()
    n = n + 1
    return prefix .. n
  end
end

-- Sends `message` to `targetId` and waits for the reply with the same id from that computer.
-- A reply must also carry the type that answers the request (hello_ok, inventory, crafted).
-- `options` may set { timeout = seconds per attempt, attempts = number of sends }; the defaults are
-- TIMEOUT and 1 + RETRIES. Returns the reply, or nil, "timeout" once every attempt went unanswered.
function M.call(net, targetId, message, nextId, options)
  options = options or {}
  local timeout = options.timeout or M.TIMEOUT
  local attempts = options.attempts or (1 + M.RETRIES)
  message.v = M.VERSION
  message.id = nextId()
  for _ = 1, attempts do
    net.send(targetId, message, M.PROTOCOL)
    local deadline = os.clock() + timeout
    while true do
      local remaining = deadline - os.clock()
      if remaining <= 0 then break end
      local sender, reply = net.receive(M.PROTOCOL, remaining)
      if sender == nil then break end
      if sender == targetId and type(reply) == "table" and reply.id == message.id
        and reply.type == REPLY_TYPES[message.type] then
        return reply
      end
    end
  end
  return nil, "timeout"
end

function M.isRequest(msg)
  if type(msg) ~= "table" or msg.v ~= M.VERSION then return false end
  if type(msg.id) ~= "string" or #msg.id < 1 or #msg.id > MAX_ID then return false end
  if type(msg.type) ~= "string" or not TYPES[msg.type] then return false end
  if msg.type == "craft" then
    return isInt(msg.times) and msg.times >= 1 and msg.times <= M.MAX_TIMES
  end
  return true
end

function M.isSlots(slots)
  if type(slots) ~= "table" then return false end
  for slot, item in pairs(slots) do
    if not isInt(slot) or slot < 1 or slot > MAX_SLOT then return false end
    if type(item) ~= "table" or type(item.name) ~= "string" then return false end
    if not isInt(item.count) or item.count < 1 then return false end
    if item.nbt ~= nil and type(item.nbt) ~= "string" then return false end
  end
  return true
end

-- Remembers the last `size` replies by request id, evicting the oldest.
function M.newReplyCache(size)
  local replies, order = {}, {}
  local cache = {}
  function cache.get(id)
    return replies[id]
  end
  function cache.put(id, reply)
    if replies[id] == nil then order[#order + 1] = id end
    replies[id] = reply
    while #order > size do
      replies[table.remove(order, 1)] = nil
    end
  end
  return cache
end

return M
