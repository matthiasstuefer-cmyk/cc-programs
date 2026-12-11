-- Request handling for the crafting turtle side of the storage crafter (cc_storage_terminal mod).
-- Use it with: local crafter = require("storage_crafter.crafter_turtle")
-- It answers the requests defined in storage_crafter.crafter_protocol; the turtle API is passed in so tests can fake it.
local protocol = require("storage_crafter.crafter_protocol")

local M = {}

local OUTPUT_SLOT = 16
local GRID_SLOTS = { 1, 2, 3, 5, 6, 7, 9, 10, 11 }

local function itemKey(item)
  return item.name .. "\0" .. (item.nbt or "")
end

-- Returns { [slot] = { name, count, nbt? } } for every occupied slot 1..16.
function M.readSlots(turtleApi)
  local slots = {}
  for slot = 1, 16 do
    local item = turtleApi.getItemDetail(slot)
    if item then
      slots[slot] = { name = item.name, count = item.count, nbt = item.nbt }
    end
  end
  return slots
end

-- Smallest count and the keys of the occupied grid cells.
local function gridState(slots)
  local least, keys = nil, {}
  for _, slot in ipairs(GRID_SLOTS) do
    local item = slots[slot]
    if item then
      keys[slot] = itemKey(item)
      if least == nil or item.count < least then least = item.count end
    end
  end
  return least or 0, keys
end

local function craftReply(turtleApi, times)
  local valid, reason = turtleApi.craft(0)
  if not valid then
    return { type = "crafted", ok = false, crafted = 0, err = reason or "not a recipe", slots = M.readSlots(turtleApi) }
  end
  if turtleApi.getItemCount(OUTPUT_SLOT) > 0 then
    return { type = "crafted", ok = false, crafted = 0, err = "output slot busy", slots = M.readSlots(turtleApi) }
  end

  turtleApi.select(OUTPUT_SLOT)
  local before = M.readSlots(turtleApi)
  local beforeLeast, beforeKeys = gridState(before)
  local ok, err = turtleApi.craft(times)
  local after = M.readSlots(turtleApi)

  -- A cell that is now empty or holds another item counts as 0 left.
  local afterLeast
  for slot, key in pairs(beforeKeys) do
    local item = after[slot]
    local left = (item and itemKey(item) == key) and item.count or 0
    if afterLeast == nil or left < afterLeast then afterLeast = left end
  end
  local crafted = ok and (beforeLeast - (afterLeast or 0)) or 0

  local reply = { type = "crafted", ok = ok and true or false, crafted = crafted, err = err, slots = after }
  if after[OUTPUT_SLOT] then
    local detail = turtleApi.getItemDetail(OUTPUT_SLOT, true)
    reply.outputMaxCount = detail and detail.maxCount
  end
  return reply
end

-- Returns the reply for a request, or nil when it is not a valid request.
-- A request id already in `cache` is answered from it without acting again. `cache` may be nil.
function M.handle(turtleApi, msg, cache)
  if not protocol.isRequest(msg) then return nil end
  local cached = cache and cache.get(msg.id)
  if cached then return cached end

  local reply
  if msg.type == "hello" then
    reply = { type = "hello_ok", label = os.getComputerLabel() or "", slots = M.readSlots(turtleApi) }
  elseif msg.type == "inspect" then
    reply = { type = "inventory", slots = M.readSlots(turtleApi) }
  else
    reply = craftReply(turtleApi, msg.times)
  end
  reply.v = protocol.VERSION
  reply.id = msg.id
  if cache then cache.put(msg.id, reply) end
  return reply
end

-- Set of computer ids allowed to send requests: config.allow when non-empty, else every computer on the wired network.
function M.allowedSenders(peripheralApi, config)
  local set = {}
  if config and config.denyAll then return set end
  if config and type(config.allow) == "table" and #config.allow > 0 then
    for _, id in ipairs(config.allow) do set[id] = true end
    return set
  end
  for _, computer in ipairs({ peripheralApi.find("computer") }) do
    set[computer.getID()] = true
  end
  return set
end

-- Reads the turtle's config { allow = { computerId, ... } } from `path`, writing the default file on the
-- first run. Never raises: a file that cannot be written or read, or is not a table, gives the default
-- (empty allow list = every computer on the wired network). A non-empty allow list fails closed: entries
-- that are not numbers are skipped with a warning, and a list with no valid id (or not a plain list) allows
-- no computer at all (config.denyAll) and prints an error. `say` prints the messages. `fsApi` defaults to fs.
function M.loadConfig(path, say, fsApi)
  fsApi = fsApi or fs
  local default = { allow = {} }
  if not fsApi.exists(path) then
    local file = fsApi.open(path, "w")
    if file then
      file.write(textutils.serialize(default))
      file.close()
    else
      say("Cannot write " .. path .. ", using the defaults.")
    end
    return default
  end
  local file = fsApi.open(path, "r")
  if not file then
    say("Cannot read " .. path .. ", allowing every computer on the network.")
    return default
  end
  local parsed = textutils.unserialize(file.readAll())
  file.close()
  if type(parsed) ~= "table" or type(parsed.allow) ~= "table" then
    say("Ignoring unreadable " .. path .. ", allowing every computer on the network.")
    return default
  end
  -- Fail closed: a non-empty list that holds no usable id denies every computer (config.denyAll).
  local count, sequence = 0, true
  for key in pairs(parsed.allow) do
    count = count + 1
    if type(key) ~= "number" or key < 1 or key ~= math.floor(key) then sequence = false end
  end
  if count == 0 then return default end
  local config = { allow = {} }
  local bad = {}
  if sequence then
    for index = 1, count do
      local id = parsed.allow[index]
      if id == nil then sequence = false break end
      if type(id) == "number" then
        config.allow[#config.allow + 1] = id
      else
        bad[#bad + 1] = tostring(id)
      end
    end
  end
  if not sequence then
    say("Error: allow in " .. path .. " is not a plain list of computer ids; no computer is allowed.")
    config.allow, config.denyAll = {}, true
  elseif #config.allow == 0 then
    say("Error: allow in " .. path .. " has no valid computer id (bad: " .. table.concat(bad, ", ")
      .. "); no computer is allowed.")
    config.denyAll = true
  elseif #bad > 0 then
    say("Warning: skipped allow entries that are not computer ids in " .. path .. ": " .. table.concat(bad, ", "))
  end
  return config
end

-- Hosts the crafter protocol as "<label>#<computerId>" so two turtles with one label do not clash.
-- A failing rednet.host only prints a warning (the turtle answers without it). Returns the host name.
function M.host(rednetApi, protocolName, label, computerId, say)
  local name = tostring(label) .. "#" .. tostring(computerId)
  local ok, err = pcall(rednetApi.host, protocolName, name)
  if not ok then say("rednet.host failed (" .. tostring(err) .. "); continuing without a host name.") end
  return name
end

-- Tells the operator once per sender id that its messages are being dropped. `seen` is a table the
-- caller keeps; `say` prints. At most MAX_SEEN_SENDERS ids are remembered, so a noisy network cannot
-- grow it without bound. Returns true when it printed.
M.MAX_SEEN_SENDERS = 64
M.CONFIG_PATH = "/.storage_crafter.dat" -- the allow list's file: the one home of the path
function M.noteDropped(seen, sender, say)
  if seen[sender] then return false end
  seen.count = (seen.count or 0) + 1
  if seen.count > M.MAX_SEEN_SENDERS then return false end
  seen[sender] = true
  say("Ignoring computer " .. tostring(sender) .. ": not in the allow list (" .. M.CONFIG_PATH
    .. "). Is its wired modem switched on?")
  return true
end

return M
