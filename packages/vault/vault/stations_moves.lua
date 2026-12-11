-- vault stations: the inventory moves. Reading a station's contents, pushing items from storage into a
-- station and pulling a station's stack back into storage. Every peripheral call is under pcall; the amounts
-- reported are what pushItems returned, never what was asked. None of this updates the storage index: the
-- caller rescans afterwards.
local storage = require("cc_storage_terminal.storage_index")
local store = require("vault.stations_store")

local M = {}

local touchedSet = {}

-- Bounds (spec "Constraints"): one push visits at most this many source slots; a pull gives up after this
-- many chests in a row that moved nothing.
M.MAX_PUSH_SLOTS = 32
M.MAX_PULL_ZEROS = 3

-- A peripheral-call budget is an optional table { left = n } the tick passes in: every list, size,
-- pushItems and pullItems call counts one, and a call that would go over it is not made (the move stops
-- with the reason "budget" and carries on next tick).
-- Two more fields serve the pulls of one tick: `dead` (storage chests that answered 0 to a pull, skipped by
-- the later pulls of the tick) and `dirty` (a pull moved something, so the index is stale from then on).
function M.newBudget(calls)
  return { left = calls, dead = {}, dirty = false }
end

-- After a rescan within the same budget: the index is fresh again and the chests' earlier answers (dead)
-- are about the old one, so both are dropped. The calls left stay.
function M.rescanned(budget)
  budget.dirty = false
  budget.dead = {}
end

local function spendCall(budget)
  if budget == nil then
    return true
  end
  if budget.left <= 0 then
    return false
  end
  budget.left = budget.left - 1
  return true
end

local function touch(name)
  touchedSet[name] = true
end

-- Names of every inventory a push or pull read from or wrote to since clearTouched (a copy). Setup
-- detection uses it to ignore vault's own moves; plain reads are not recorded (they change nothing).
function M.touched()
  local out = {}
  for name in pairs(touchedSet) do
    out[name] = true
  end
  return out
end

function M.clearTouched()
  touchedSet = {}
end

local function wrap(name)
  local ok, handle = pcall(peripheral.wrap, name)
  if ok and type(handle) == "table" then
    return handle
  end
  return nil
end

-- list() of one inventory (slot -> { name, count, nbt }), nil when it is missing or the call fails. With
-- wantSize also its size() (nil when that call fails): one more call, so only when asked for. With a
-- budget, nil too when it has no call left (the size is simply not asked for then).
function M.read(name, wantSize, budget)
  local handle = wrap(name)
  if not handle or type(handle.list) ~= "function" then
    return nil
  end
  if not spendCall(budget) then
    return nil
  end
  local ok, list = pcall(handle.list)
  if not ok or type(list) ~= "table" then
    return nil
  end
  local size
  if wantSize and type(handle.size) == "function" and spendCall(budget) then
    local sizeOk, value = pcall(handle.size)
    if sizeOk and type(value) == "number" then
      size = value
    end
  end
  return list, size
end

-- One parallel round, a job per name: { [name] = list | false }. With a budget, one call per name is
-- spent up front; the names beyond the budget are not read and are absent from the result (nil, not false).
function M.readMany(names, budget)
  local out, jobs = {}, {}
  for _, name in ipairs(names) do
    if not spendCall(budget) then
      break
    end
    jobs[#jobs + 1] = function()
      out[name] = M.read(name) or false
    end
  end
  if #jobs > 0 then
    parallel.waitForAll(unpack(jobs))
  end
  return out
end

-- { [plainKey] = count } over the plain stacks of a list() result (stacks with nbt are skipped).
function M.have(list)
  local out = {}
  for _, item in pairs(list or {}) do
    if item.nbt == nil or item.nbt == "" then
      local key = storage.plainKey(item.name)
      out[key] = (out[key] or 0) + item.count
    end
  end
  return out
end

-- Both moves work from the last scan, which can be stale (a hopper emptied a slot, a player took some):
-- the same exposure as vault's own take. A call that moves less than asked is simply counted; a chest
-- that raises (unloaded after the scan) is skipped, like storage.deposit does.

-- The one reading of a move that answered 0. A 0 is ambiguous: the source slot was emptied meanwhile (a
-- hopper, a machine or a player took the items), or the target had no room. Every caller that gets a 0 from
-- pushItems asks this before it concludes anything (push for its storage source slots, pull for the
-- station's slot, so imports, Import now and evacuation too). It reads the source again (one list() call,
-- counted against the budget) and answers:
--   "still"   the slot still holds the same item (name and nbt): the 0 was the target's, it had no room
--   "gone"    the slot is empty or holds another item: nothing was refused, nothing may be marked full
--   "unknown" the source could not be read: the 0 is taken as it came (the target's)
--   "budget"  no call left to ask: conclude nothing, the move carries on next tick
-- The second result is the fresh list() ("still" and "gone" only).
function M.recheckSource(handle, slot, item, budget)
  if type(handle) ~= "table" or type(handle.list) ~= "function" then
    return "unknown"
  end
  if not spendCall(budget) then
    return "budget"
  end
  local ok, list = pcall(handle.list)
  if not ok or type(list) ~= "table" then
    return "unknown"
  end
  local now = list[slot]
  if now ~= nil and now.name == item.name and (now.nbt or "") == (item.nbt or "") and (now.count or 0) > 0 then
    return "still", list
  end
  return "gone", list
end

local function holds(slots, slot, itemName)
  local item = slots[slot]
  return item ~= nil and item.name == itemName and (item.nbt == nil or item.nbt == "") and item.count > 0
end

-- Moves up to `amount` of the plain key from the storage chests (index.names order, slot order, never the
-- station itself) into the station. Returns moved, reason:
--   "key"    the key is not a plain key (store.isPlainKey: a non-string, "@", a bare id, a variant key or
--            an over-long key); nothing moved
--   "amount" the amount is not a number of at least 1 (NaN included); nothing moved
--   "full"   a call moved 0 and, after a fresh list(), the slot still holds the item (station full)
--   "error"  nothing moved and a chest raised (a chest that raises is skipped, the others still serve)
--   nil      otherwise (including "storage ran out": moved is just smaller than asked)
--   "slots"  MAX_PUSH_SLOTS source slots were visited and more is wanted (moved is what fit; not full)
--   "budget" the call budget ran out (moved is what was done so far)
-- A 0 is read through recheckSource: a source slot that was emptied meanwhile refreshes that chest's slots
-- in the index and goes on; only a slot that still holds the item makes it "full".
function M.push(index, stationName, key, amount, budget)
  if not store.isPlainKey(key) then
    return 0, "key"
  end
  local itemName = storage.parseKey(key)
  if type(amount) ~= "number" or amount ~= amount or amount < 1 then
    return 0, "amount"
  end
  local left, moved, raised, visited = math.floor(amount), 0, false, 0
  for _, chestName in ipairs(index.names) do
    local chest = index.chests[chestName]
    if chestName ~= stationName and chest then
      local slots = {}
      for slot, item in pairs(chest.slots) do
        if holds(chest.slots, slot, itemName) then
          slots[#slots + 1] = slot
        end
      end
      table.sort(slots)
      for _, slot in ipairs(slots) do
        if left <= 0 then
          return moved
        end
        if holds(chest.slots, slot, itemName) then
          if visited >= M.MAX_PUSH_SLOTS then
            return moved, "slots"
          end
          if not spendCall(budget) then
            return moved, "budget"
          end
          visited = visited + 1
          local want = math.min(left, chest.slots[slot].count)
          touch(chestName)
          touch(stationName)
          local ok, got = pcall(chest.handle.pushItems, stationName, slot, want)
          if not ok or type(got) ~= "number" then
            raised = true
            break
          end
          got = math.min(math.max(got, 0), want)
          if got > 0 then
            moved = moved + got
            left = left - got
            chest.slots[slot].count = chest.slots[slot].count - got
            if chest.slots[slot].count <= 0 then
              chest.slots[slot] = nil
            end
          else
            local verdict, list = M.recheckSource(chest.handle, slot, { name = itemName }, budget)
            if verdict == "budget" then
              return moved, "budget"
            end
            if verdict == "unknown" then
              raised = true
              break
            end
            -- The fresh list replaces the chest's slots in the index (the later slots of this loop use it).
            local slotsNow = {}
            for at, held in pairs(list) do
              slotsNow[at] = { name = held.name, count = held.count, nbt = held.nbt }
            end
            chest.slots = slotsNow
            if verdict == "still" then
              return moved, "full"
            end
          end
        end
      end
    end
  end
  if moved == 0 and raised then
    return 0, "error"
  end
  return moved
end

-- True when the storage chest could take the item (a partial stack of it or a free slot): the same rule as
-- chestsByRoom's first two classes, asked of it through a two-chest probe index so the rule is not copied
-- here. A chest with neither sorts after the probe's roomy dummy chest.
local function hasRoom(chest, itemName, nbt)
  local probe = { names = { "chest", "dummy" }, chests = { chest = chest, dummy = { slots = {}, size = 1 } } }
  return storage.chestsByRoom(probe, itemName, nbt)[1] == "chest"
end

-- True when the chest holds a partial stack of the item (the first class of chestsByRoom): asked through a
-- probe index whose other chest has no room, so the rule is not copied here.
local function hasPartial(chest, itemName, nbt)
  local probe = { names = { "other", "chest" }, chests = { other = { slots = {}, size = 0 }, chest = { slots = chest.slots, size = 0 } } }
  return storage.chestsByRoom(probe, itemName, nbt)[1] == "chest"
end

-- Within one tick (see newBudget) a storage chest that answered 0 is not asked again, except for an item it
-- holds a partial stack of (the 0 may have meant "no free slot"), unless it answered 0 for that very item.
local function skipDead(budget, index, chestName, item)
  local dead = budget and budget.dead
  if not dead or not dead[chestName] then
    return false
  end
  local kind = item.name .. "\0" .. (item.nbt or "")
  if dead[chestName][kind] then
    return true
  end
  if dead[chestName].any and not hasPartial(index.chests[chestName], item.name, item.nbt) then
    return true
  end
  return false
end

local function markDead(budget, chestName, item)
  local dead = budget and budget.dead
  if not dead then
    return
  end
  dead[chestName] = dead[chestName] or {}
  dead[chestName].any = true
  dead[chestName][item.name .. "\0" .. (item.nbt or "")] = true
end

-- Moves up to `amount` (at most item.count) of the station's slot into storage chests, never into the
-- station itself. Chests in chestsByRoom order, but those with neither a partial stack nor a free slot only
-- when no other chest is left (a stale index). Gives up after MAX_PULL_ZEROS chests in a row that moved
-- nothing. Returns moved, reason:
--   "missing"      the station cannot be wrapped; nothing moved
--   "error"        a chest raised (a raising chest is skipped); moved is what the others took
--   "amount"       the amount is not a number of at least 1 (NaN included); nothing moved
--   "budget"       the call budget ran out before it was done (moved is what was done so far)
--   "storage full" less moved than asked and the station's slot still holds the item (recheckSource said
--                  "still" after the last 0, or "unknown"): the chests asked had no room. Best effort: a
--                  chest that refused for another reason looks the same
--   nil            everything moved, or the slot was emptied meanwhile (a hopper or a player took the rest)
-- Every 0 is read through recheckSource before anything is concluded: "gone" ends the pull with nil and
-- marks nothing; only "still" (or "unknown") counts the chest as having no room for the item.
-- A third result, `fresh`, says whether the index was still as the last rescan left it when the pull began
-- (with a budget: no pull of this tick had moved anything yet). Only then is "storage full" a fact; after
-- earlier moves of the tick the index can name chests that are full by now, so the caller retries next tick.
-- With a budget, chests that had no room are remembered in budget.dead and not asked again this tick (see
-- skipDead: a chest keeps receiving the items it holds a partial stack of).
function M.pull(index, stationName, slot, item, amount, budget)
  local station = wrap(stationName)
  if not station or type(station.pushItems) ~= "function" then
    return 0, "missing"
  end
  if type(amount) ~= "number" or amount ~= amount or amount < 1 then
    return 0, "amount"
  end
  local left = math.min(math.floor(amount), item.count or math.huge)
  local expected, moved, raised, zeros = left, 0, false, 0
  if left < 1 then
    return 0, "amount"
  end
  touch(stationName)
  local fresh = not (budget and budget.dirty)
  local roomy, rest = {}, {}
  for _, chestName in ipairs(storage.chestsByRoom(index, item.name, item.nbt)) do
    if chestName ~= stationName and not skipDead(budget, index, chestName, item) then
      if hasRoom(index.chests[chestName], item.name, item.nbt) then
        roomy[#roomy + 1] = chestName
      else
        rest[#rest + 1] = chestName
      end
    end
  end
  -- confirmed: the last answer was a 0 that recheckSource already read as the chest's (no need to ask again)
  local confirmed = false
  for _, chestName in ipairs(#roomy > 0 and roomy or rest) do
    if left <= 0 or zeros >= M.MAX_PULL_ZEROS then
      break
    end
    if not spendCall(budget) then
      return moved, "budget", fresh
    end
    touch(chestName)
    local ok, got = pcall(station.pushItems, chestName, slot, left)
    if not ok or type(got) ~= "number" then
      raised = true
      zeros = zeros + 1
      confirmed = false
      markDead(budget, chestName, item)
    elseif got > 0 then
      got = math.min(got, left)
      moved = moved + got
      left = left - got
      zeros = 0
      confirmed = false
      if budget then budget.dirty = true end
    else
      local verdict = M.recheckSource(station, slot, item, budget)
      if verdict == "budget" then
        return moved, "budget", fresh
      elseif verdict == "gone" then
        return moved, nil, fresh -- the slot was emptied meanwhile: nothing refused, nothing marked
      end
      zeros = zeros + 1
      confirmed = true
      markDead(budget, chestName, item)
    end
  end
  if moved < expected then
    if raised then
      return moved, "error", fresh
    end
    if not confirmed then
      -- No 0 was read yet (no chest was left to ask, or the last chest took only part): the slot may have
      -- been emptied since the caller's list(); then there is nothing left to move and storage is not full.
      local verdict = M.recheckSource(station, slot, item, budget)
      if verdict == "budget" then
        return moved, "budget", fresh
      elseif verdict == "gone" then
        return moved, nil, fresh
      end
    end
    return moved, "storage full", fresh
  end
  return moved, nil, fresh
end

return M
