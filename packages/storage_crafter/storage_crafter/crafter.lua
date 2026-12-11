-- Storage-side crafter library (cc_storage_terminal mod): finds crafting turtles on the wired network
-- and moves items between storage chests, the terminal's deposit slots and a turtle's slots.
-- Use it with: local crafter = require("storage_crafter.crafter")
-- A crafter record is { name, id, label, online, busy, slots }. Item moves go through the chests' own
-- pushItems/pullItems; the turtle itself is only asked to hello and inspect over rednet.
local protocol = require("storage_crafter.crafter_protocol")
local recipes = require("storage_crafter.recipes")
local storage = require("cc_storage_terminal.storage_index")

local M = {}

M.nextId = protocol.newIdSource
-- Discovery runs in the worker on every peripheral event: one short attempt per turtle, so a silent
-- one costs a second, not the full retry policy.
M.DISCOVER_CALL = { timeout = 1, attempts = 1 }

-- A chest transfer to a turtle that has been detached raises "Target '<name>' does not exist".
-- Only the turtle's own name counts: another peripheral's missing target is a different problem.
function M.isGoneError(err, crafter)
  if type(err) ~= "string" or not crafter or type(crafter.name) ~= "string" then return false end
  return string.find(err, "Target '" .. crafter.name .. "' does not exist", 1, true) ~= nil
end

-- "Crafter <name> gone" for a detached turtle's error, else tostring(err).
function M.describeError(crafter, err)
  if M.isGoneError(err, crafter) then return "Crafter " .. tostring(crafter and crafter.name) .. " gone" end
  return tostring(err)
end

local function sortedSlots(slots)
  local list = {}
  for slot in pairs(slots) do list[#list + 1] = slot end
  table.sort(list)
  return list
end

-- Sends `message` to the crafter. Returns the reply, or nil, err. Slots in any reply refresh
-- crafter.slots; a timeout marks the crafter offline. `options` is passed to protocol.call.
function M.request(crafter, net, nextId, message, options)
  local reply, err = protocol.call(net, crafter.id, message, nextId, options)
  if reply == nil then
    crafter.online = false
    return nil, err
  end
  crafter.online = true
  if type(reply.slots) == "table" and protocol.isSlots(reply.slots) then
    crafter.slots = reply.slots
  end
  return reply
end

-- Returns the answering crafting turtles, sorted by peripheral name. `configNames` (non-empty) limits the search.
function M.discover(peripheralApi, net, nextId, configNames)
  local names = {}
  if type(configNames) == "table" and #configNames > 0 then
    for _, name in ipairs(configNames) do names[#names + 1] = name end
  else
    for _, name in ipairs(peripheralApi.getNames()) do
      if peripheralApi.getType(name) == "turtle" then names[#names + 1] = name end
    end
  end
  table.sort(names)

  local found, seenIds = {}, {}
  for _, name in ipairs(names) do
    local ok, id = pcall(peripheralApi.call, name, "getID")
    -- One computer can sit on the network under two names; the first name (sorted) wins.
    if ok and type(id) == "number" and not seenIds[id] then
      local crafter = { name = name, id = id, label = "", online = true, busy = false, slots = {} }
      local reply = M.request(crafter, net, nextId, { type = "hello" }, M.DISCOVER_CALL)
      if reply and reply.type == "hello_ok" then
        crafter.label = type(reply.label) == "string" and reply.label or ""
        found[#found + 1] = crafter
        seenIds[id] = true
      end
    end
  end
  return found
end

-- Folds a fresh discover() result into `list` in place, so records other code holds (a running job's
-- crafter) stay the same tables with their busy flag and slots. A known record (matched by wired name,
-- else by computer id) only refreshes name, id, label and online; a record not found is removed unless
-- it is busy, in which case it goes offline. New records are appended. Returns the appended ones.
function M.merge(list, found)
  local used, added = {}, {}
  for _, fresh in ipairs(found) do
    local match
    for _, known in ipairs(list) do
      if not used[known] and known.name == fresh.name then match = known; break end
    end
    if not match then
      for _, known in ipairs(list) do
        if not used[known] and known.id == fresh.id then match = known; break end
      end
    end
    if match then
      used[match] = true
      match.name, match.id, match.label, match.online = fresh.name, fresh.id, fresh.label, true
    else
      list[#list + 1] = fresh
      used[fresh] = true
      added[#added + 1] = fresh
    end
  end
  for position = #list, 1, -1 do
    local known = list[position]
    if not used[known] then
      if known.busy then
        known.online = false
      else
        table.remove(list, position)
      end
    end
  end
  return added
end

local function matches(item, nbt)
  if nbt == nil then return true end
  if nbt == "" then return item.nbt == nil or item.nbt == "" end
  return item.nbt == nbt
end

-- A transfer job for the parallel run: an error inside it is handed to `onError` instead of ending the whole
-- run, so the other jobs finish and what they moved is counted. The caller raises the first error afterwards.
local function guarded(job, onError)
  return function()
    local ok, err = pcall(job)
    if not ok then
      if err == "Terminated" then error(err, 0) end
      onError(err)
    end
  end
end

-- Plans where each load comes from: loads is a list of { key, amount, slot }. Returns, per load, a list of
-- { chest, slot, n } pushes (chests in index order, ascending slots, as one toTurtle call would walk them).
-- Loads that draw the same item share its stacks without over-drawing: the planned amounts are taken off
-- a copy of the index counts, so they never sum to more than the index holds. Two loads can therefore
-- push from the same source slot in the same round (e.g. the three planks cells of a pickaxe from one
-- stack); that is safe because each push is capped by its own planned amount, and it is what keeps a
-- recipe at one round instead of one round per cell. Distinct loads always have distinct turtle slots.
local function planLoads(index, loads)
  local left = {}
  local plans = {}
  for position, load in ipairs(loads) do
    local id, nbt = storage.parseKey(load.key)
    local plan, need = {}, load.amount
    for _, chestName in ipairs(index.names) do
      local chest = index.chests[chestName]
      left[chestName] = left[chestName] or {}
      for _, slot in ipairs(sortedSlots(chest.slots)) do
        if need <= 0 then break end
        local item = chest.slots[slot]
        if item.name == id and matches(item, nbt) then
          local have = left[chestName][slot]
          if have == nil then have = item.count end
          local n = math.min(need, have)
          if n > 0 then
            plan[#plan + 1] = { chest = chestName, slot = slot, n = n }
            left[chestName][slot] = have - n
            need = need - n
          end
        end
      end
    end
    plans[position] = plan
  end
  return plans
end

-- Pushes several loads into the turtle in parallel: loads is a list of { key, amount, slot }, one per
-- distinct turtle slot. The pushes of one load run one after another (they fill the same slot); the loads
-- run side by side, so a recipe costs about one server tick instead of one per cell. Returns the number
-- moved per load; the index slot counts are lowered. A load that comes up short (the index was stale)
-- is simply reported short; the caller rescans and asks again. A load whose push raises (a detached
-- turtle or chest) does not stop the others: the first error is the second result, and the caller
-- raises it after recording what moved.
function M.toTurtleMany(index, loads, turtleName)
  local plans = planLoads(index, loads)
  local moved, calls, firstError = {}, {}, nil
  for position, load in ipairs(loads) do
    moved[position] = 0
    calls[#calls + 1] = guarded(function()
      for _, step in ipairs(plans[position]) do
        local chest = index.chests[step.chest]
        local n = chest.handle.pushItems(turtleName, step.slot, step.n, load.slot)
        if type(n) == "number" and n > 0 then
          moved[position] = moved[position] + n
          local item = chest.slots[step.slot]
          if item then
            item.count = item.count - n
            storage.noteRemoved(index, item, n)
            if item.count <= 0 then chest.slots[step.slot] = nil end
          end
        end
      end
    end, function(err) firstError = firstError or err end)
  end
  storage.runAll(calls)
  return moved, firstError
end

-- Pushes up to `amount` of `key` into one turtle slot. Returns how many moved; the index slot counts are lowered.
function M.toTurtle(index, key, amount, turtleName, turtleSlot)
  return M.toTurtleMany(index, { { key = key, amount = amount, slot = turtleSlot } }, turtleName)[1]
end

-- Pulls a turtle slot back into storage (all of it when `count` is nil). The slot lists of the index are
-- stale afterwards; when `item` is given the per-variant totals (storage.count) include what came back, so
-- a count taken right after a craft already sees its output.
-- `item` ({ name, nbt }, optional) is what the slot holds: the chests are then tried in
-- storage.chestsByRoom order (a partial stack of it, then free slots, then the rest) so a full chest costs
-- no pull; without it they are tried in index order.
function M.fromTurtle(index, turtleName, turtleSlot, count, item)
  local moved = 0
  local order = index.names
  local known = type(item) == "table" and type(item.name) == "string"
  if known then
    order = storage.chestsByRoom(index, item.name, item.nbt)
  end
  for _, chestName in ipairs(order) do
    if count and moved >= count then break end
    local chest = index.chests[chestName]
    local n = chest.handle.pullItems(turtleName, turtleSlot, count and (count - moved) or nil)
    if type(n) == "number" and n > 0 then
      moved = moved + n
      if known then storage.noteAdded(index, item, n) end
    end
  end
  return moved
end

-- Pulls several turtle slots back into storage in parallel: slots is a list of { slot, count[, item] }. Each pull
-- is capped by its slot's count, so a slot that fits the first chest costs one call. Returns the number
-- moved per entry. The slots are distinct turtle slots, so no two pulls touch the same source.
function M.fromTurtleMany(index, turtleName, slots)
  local moved, calls, firstError = {}, {}, nil
  for position, entry in ipairs(slots) do
    moved[position] = 0
    calls[#calls + 1] = guarded(function()
      moved[position] = M.fromTurtle(index, turtleName, entry.slot, entry.count, entry.item)
    end, function(err) firstError = firstError or err end)
  end
  storage.runAll(calls)
  return moved, firstError
end

-- The { slot, count, item } list of a crafter's known slots, ascending; item is { name, nbt } as the
-- crafter last reported it (fromTurtleMany uses it to pick chests with room).
function M.slotList(slots)
  local list = {}
  for _, slot in ipairs(sortedSlots(slots or {})) do
    local held = slots[slot]
    list[#list + 1] = {
      slot = slot, count = math.max(1, tonumber(held.count) or 1), item = { name = held.name, nbt = held.nbt },
    }
  end
  return list
end

-- Moves everything out of the turtle, then inspects it and fails with "turtle not empty" when anything
-- is left. Fails with "no net" (moving nothing) when `net` or `nextId` is missing.
function M.emptyTurtle(index, crafter, net, nextId)
  if net == nil or nextId == nil then return false, "no net" end
  local _, pullError = M.fromTurtleMany(index, crafter.name, M.slotList(crafter.slots))
  local reply, err = M.request(crafter, net, nextId, { type = "inspect" })
  if not reply then return false, err end
  if pullError then error(pullError, 0) end -- after the inspect, so crafter.slots shows what is left
  if next(crafter.slots) ~= nil then
    -- A slot held more than the last reply said (counts are capped per pull): one more round with the fresh counts.
    _, pullError = M.fromTurtleMany(index, crafter.name, M.slotList(crafter.slots))
    reply, err = M.request(crafter, net, nextId, { type = "inspect" })
    if not reply then return false, err end
    if pullError then error(pullError, 0) end
  end
  if next(crafter.slots) ~= nil then return false, "turtle not empty" end
  return true
end

-- First empty slot by chest order and ascending slot, as chestName, slot; nil when storage is full.
function M.freeSlot(index)
  local found = M.freeSlots(index, 1)[1]
  if not found then return nil end
  return found.chest, found.slot
end

local BRIDGE_TRIES = 3

-- Up to `n` distinct free storage slots by chest order and ascending slot, as a list of { chest, slot }.
function M.freeSlots(index, n)
  local found = {}
  for _, chestName in ipairs(index.names) do
    local chest = index.chests[chestName]
    for slot = 1, chest.size or 0 do
      if #found >= n then return found end
      if chest.slots[slot] == nil then found[#found + 1] = { chest = chestName, slot = slot } end
    end
  end
  return found
end

-- One try of the bridge through the free storage slot `slot` of `chestName`. Returns n, why, retry:
--   1                 moved;
--   0, nil            the deposit slot is empty (the pull into a slot that is still free moved nothing);
--   0, "turtle"       the item reached storage but the turtle cell would not take it (it stays in storage);
--   0, "storage", true  the chest slot was occupied after all (the index was stale): it is recorded in the
--                     index and the caller may try the next free slot.
local function bridgeVia(index, terminalName, depositSlot, turtleName, cell, chestName, slot)
  local chest = index.chests[chestName]
  local pullOk, pulled = pcall(chest.handle.pullItems, terminalName, depositSlot, 1, slot)
  if not pullOk then pulled = 0 end -- a slot the chest no longer has
  if type(pulled) == "number" and pulled >= 1 then
    local pushed = chest.handle.pushItems(turtleName, slot, 1, recipes.cellSlot(cell))
    if type(pushed) ~= "number" or pushed < 1 then
      local listed = chest.handle.list()[slot]
      if listed then
        chest.slots[slot] = { name = listed.name, count = listed.count, nbt = listed.nbt }
        storage.noteAdded(index, listed, listed.count)
      end
      return 0, "turtle"
    end
    return 1
  end
  local ok, listed = pcall(chest.handle.list)
  local occupied = ok and type(listed) == "table" and listed[slot]
  if not occupied then return 0 end
  chest.slots[slot] = { name = occupied.name, count = occupied.count, nbt = occupied.nbt }
  storage.noteAdded(index, occupied, occupied.count)
  return 0, "storage", true
end

-- Moves one item from a terminal deposit slot into a turtle crafting cell, going through a free
-- storage slot. Returns 1 when it moved; otherwise 0 and a reason:
--   nil       the deposit slot is empty (the pull into a slot that is still free moved nothing);
--   "storage" no free slot took the item (storage full, or every slot tried had been filled since the scan);
--   "turtle"  the item reached storage but the turtle cell would not take it (it stays in storage).
-- A pull that moved nothing is told apart by re-reading the chest slot: still free means the deposit
-- slot was empty, occupied means the index was stale; that slot is recorded and the next free one is
-- tried. (Callers that hold the terminal's list() skip empty slots up front: see bridgeDepositMany.)
function M.bridgeDeposit(index, terminalName, depositSlot, turtleName, cell)
  for _ = 1, BRIDGE_TRIES do
    local chestName, slot = M.freeSlot(index)
    if not chestName then return 0, "storage" end
    local n, why, retry = bridgeVia(index, terminalName, depositSlot, turtleName, cell, chestName, slot)
    if not retry then return n, why end
  end
  return 0, "storage"
end

-- Bridges several deposit slots side by side: cells is a list of { slot, cell } (deposit slot, turtle
-- cell), one per distinct cell. Each cell gets its own free storage slot picked up front from the
-- index, so the pull-then-push chains run in parallel (about two server ticks for any number of cells).
-- A cell whose reserved slot turned out occupied (stale index), or that found no reserved slot, is
-- retried afterwards through M.bridgeDeposit. Returns, per cell, n and why as M.bridgeDeposit does, and
-- as the third result the first error a chain raised (a detached turtle), after the others finished.
function M.bridgeDepositMany(index, terminalName, turtleName, cells)
  local results, calls, firstError = {}, {}, nil
  local reserved = M.freeSlots(index, #cells)
  for position, entry in ipairs(cells) do
    results[position] = { 0 }
    local target = reserved[position]
    if target then
      calls[#calls + 1] = guarded(function()
        local n, why, retry = bridgeVia(index, terminalName, entry.slot, turtleName, entry.cell, target.chest, target.slot)
        results[position] = { n, why, retry }
      end, function(err) firstError = firstError or err end)
    else
      results[position] = { 0, "storage", true }
    end
  end
  storage.runAll(calls)
  if firstError then return results, firstError end
  for position, entry in ipairs(cells) do
    if results[position][3] then
      local n, why = M.bridgeDeposit(index, terminalName, entry.slot, turtleName, entry.cell)
      results[position] = { n, why }
    end
  end
  return results
end

return M
