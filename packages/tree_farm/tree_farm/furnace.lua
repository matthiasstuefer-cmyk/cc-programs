-- tree_farm.furnace: the optional charcoal furnace beside the turtle's home cell (spec 2026-12-10-tree-farm-furnace).
-- This file holds the detection (find, wake), the service that moves items between the delivery chest and the
-- furnace, the turtle's refuel from chest charcoal (fetchCharcoal), and the board numbers (status).
--
-- Where the furnace stands: left or right of the home cell, seen with the turtle at home facing front (peripheral
-- side names are physical, the rig's mirror does not apply). A 1x1 farm looks left then right; a 2x2 farm looks only
-- on the side away from the plane (plane "right" -> "left", plane "left" -> "right"): the plane side is the
-- plane's free space.
--
-- A turtle with a tool equipped sees nothing on left and right after a load until its first turn (seen in game).
-- `wake` makes that one turn pair, once per program start.
local status = require("tree_farm.status")
local abort = require("tree_farm.abort")

local M = {}

M.STACK = 64
M.CHARCOAL = "minecraft:charcoal"
-- Fuel one charcoal gives the turtle (turtle.refuel). Measured on the probe server, CC:Tweaked 1.120.2, 2026-12-11.
M.CHARCOAL_FUEL = 80
-- Furnace slots the service touches (an Iron Furnaces block has more: never go above OUTPUT).
local INPUT, FUEL, OUTPUT = 1, 2, 3

-- Block types the service may use (slot layout 1 input, 2 fuel, 3 output). Blast furnaces and smokers cannot smelt
-- logs and are never accepted; chests and hoppers are not furnaces. ironfurnaces:iron_furnace (Iron Furnaces) has
-- size() 19 but the same first three slots (probe 2026-12-11, mod version inferred from the probe pack jar name
-- ironfurnaces-neoforge-1.21.1-4.3.2, not read from the probe log); its other tiers
-- are untested and not accepted.
M.ACCEPT = { ["minecraft:furnace"] = true, ["ironfurnaces:iron_furnace"] = true }

-- Home cell with a known, settled pose (a pending entry means the recorded pose is the one from before the action
-- and the real position is undecided). Facing is not checked here: "bottom" does not depend on it.
local function atHome(rig)
  local pose = rig and rig.pose
  if not (pose and pose.known and pose:known()) or (pose.data and pose.data.pending) then
    return false
  end
  local c = rig:cell()
  return c ~= nil and pose:get() ~= nil and c.f == 0 and c.r == 0 and c.y == 0
end

-- Home cell, facing front, pose known and not in the middle of a journaled move or turn.
local function atHomeFacingFront(rig)
  return atHome(rig) and rig.pose:get().f == 0
end

M.atHomeFacingFront = atHomeFacingFront

local function accepted(peripheral, side)
  local kinds = {}
  for kind in pairs(M.ACCEPT) do
    kinds[#kinds + 1] = kind
  end
  table.sort(kinds) -- a fixed probe order, whatever the table's hash order
  for _, kind in ipairs(kinds) do
    if peripheral.hasType(side, kind) == true then
      return true
    end
  end
  return false
end

-- Whether a furnace the service accepts stands on that side of the turtle (any facing; used by the recovery's
-- landmark check so a furnace beside the chest is never taken for the collector).
function M.isFurnace(peripheral, side)
  return type(peripheral) == "table" and type(peripheral.hasType) == "function" and accepted(peripheral, side)
end

-- Sides worth looking at for this farm, in order.
local function candidates(env)
  local size = env.rig.size or env.cfg.size or 1
  if size == 2 then
    return { env.cfg.plane == "left" and "right" or "left" }
  end
  return { "left", "right" }
end

-- "left" | "right" | nil. nil without any peripheral call unless the turtle is at home facing front.
function M.find(env)
  local peripheral = env.peripheral
  if type(peripheral) ~= "table" or type(peripheral.hasType) ~= "function" or not atHomeFacingFront(env.rig) then
    return nil
  end
  for _, side in ipairs(candidates(env)) do
    if accepted(peripheral, side) then
      return side
    end
  end
  return nil
end

-- Whether the turtle has an equipped upgrade (tool turtles hide left and right until their first turn): true, false,
-- or nil when the API is missing (cannot tell).
local function hasUpgrade(turtle)
  if type(turtle.getEquippedLeft) ~= "function" or type(turtle.getEquippedRight) ~= "function" then
    return nil
  end
  return turtle.getEquippedLeft() ~= nil or turtle.getEquippedRight() ~= nil
end

-- Charcoal mode, nothing found, a turtle with an upgrade on a side (or one that cannot tell): one turn pair (right,
-- then back to front, journaled by the rig), once per program start (env.furnaceWoke, runtime only, never saved),
-- then looks again. A turtle with no upgrade sees its sides from the start, so there is nothing to wake. Logs mode
-- does nothing at all. Returns find's answer (side | nil); a failed turn returns false, reason and leaves the flag
-- unset: the pose then is pending or off front, and find refuses to scan until the rig has settled it.
function M.wake(env)
  if env.cfg.deliver ~= "charcoal" then
    return nil
  end
  local side = M.find(env)
  if side or env.furnaceWoke or not atHomeFacingFront(env.rig) or hasUpgrade(env.turtle) == false then
    return side
  end
  local ok, why = env.rig:turnTo("right")
  if not ok then
    return false, why
  end
  ok, why = env.rig:turnTo("front")
  if not ok then
    return false, why
  end
  env.furnaceWoke = true
  return M.find(env)
end

-- A peripheral call through abort.call: ok, result. The abort sentinels pass straight through; every other error is
-- the real API refusing (bad slot, vanished inventory) and comes back as ok = false.
local function guard(fn, ...)
  return abort.call(fn, ...)
end

-- One transfer: the real API returns 0 for a full or refusing destination and raises for a bad slot or a vanished
-- inventory; either way nothing moved as far as the farm is concerned. Returns the moved count.
local function try(inv, method, ...)
  local ok, n = guard(inv[method], ...)
  if ok and type(n) == "number" and n > 0 then
    return n
  end
  return 0
end

local function listOf(inv)
  local ok, list = guard(inv.list)
  if ok and type(list) == "table" then
    return list
  end
  return nil
end

local function wrap(peripheral, side)
  if type(peripheral) ~= "table" or type(peripheral.wrap) ~= "function" then
    return nil
  end
  local ok, inv = guard(peripheral.wrap, side)
  if ok and type(inv) == "table" and type(inv.list) == "function" and type(inv.pushItems) == "function"
      and type(inv.pullItems) == "function" then
    return inv
  end
  return nil
end

local function setNotice(env, code, on)
  if status.notice(env.state, code, on and {} or nil) then
    env.saveState()
  end
end

-- Chest slots holding any key of the set `names`, in slot order, as { slot, count, name } entries.
local function slotsOf(list, names)
  local out, sum = {}, 0
  for slot = 1, (table.maxn and table.maxn(list)) or #list do
    local s = list[slot]
    if s and names[s.name] then
      out[#out + 1] = { slot = slot, count = s.count, name = s.name }
      sum = sum + s.count
    end
  end
  return out, sum
end

-- Pushes from a chest slot into the furnace, but only when the slot still holds the item the pass planned with: a
-- player can swap the stack between list() and the push, and pushItems works on the live slot. The re-read is a
-- separate peripheral call, so a swap in the few ticks between the read and the push can still get through
-- (unfixable without an atomic call; the worst case is one wrong stack in the furnace, never lost).
-- Returns the moved count.
local function pushPlanned(chest, side, entry, count, to)
  local list = listOf(chest)
  local live = list and list[entry.slot]
  if not live or live.name ~= entry.name then
    return 0
  end
  return try(chest, "pushItems", side, entry.slot, math.min(count, live.count), to)
end

-- Whether the chest can take charcoal: a free slot or a charcoal stack below 64, read fresh (the pass's own moves
-- changed the chest since its first list). Needs the chest size and list; a call that fails counts as room: no
-- blocked notice on a guess.
local function chestHasRoom(chest)
  local ok, size = guard(chest.size)
  local list = ok and type(size) == "number" and listOf(chest)
  if not list then
    return true
  end
  for i = 1, size do
    local s = list[i]
    if not s or (s.name == M.CHARCOAL and s.count < M.STACK) then
      return true
    end
  end
  return false
end

-- One service pass (turtle at home facing front; the caller only asks while the furnace is busy). All moves go
-- chest <-> furnace, so a crash anywhere leaves every item in one of the two. Order:
--   1. fuel slot first, when it holds nothing and the furnace has or will get input: one charcoal from the chest, else
--      (the bootstrap, nothing but logs anywhere) one species log. Doing this before the input fill is what reserves
--      that log. Charcoal still sitting in the output is not pushed from there: it comes into the chest in step 3
--      and the next pass fuels. A lone log is never burned as fuel with nothing to smelt.
--      Recovery: input holds logs (2 or more), no fuel, no charcoal and no species log in the chest (a player or
--      the turtle's own refuel took the chest's charcoal): one log is pulled back from the input into the chest and
--      pushed to the fuel slot in the same pass; a crash between the two leaves it in the chest, and the next pass
--      pushes it as the ordinary bootstrap.
--   2. species logs from the chest into the input, up to a stack.
--   3. finished charcoal from the output into the chest (counted, saved); a full chest leaves it in the output and
--      sets the furnace_blocked notice (owned by this service alone, set or cleared from each pass's own result; the
--      delivery's delivery_full is a separate notice).
-- Only species logs (env.record.logs) and minecraft:charcoal are ever moved, charcoal never into the input slot.
-- Foreign items (anything else) in the input or output slot are never touched and do not make the furnace busy.
-- charcoalMade counts acknowledged pulls: a crash right after the physical pull, before the save, undercounts it.
-- Returns busy: species logs in the input, charcoal in the output, or species logs waiting with room in the input.
-- env.furnace is { busy, logs, blocked, pulled } for status (pulled: runtime guard of the recovery pull).
function M.service(env)
  if not atHomeFacingFront(env.rig) then
    return false
  end
  local tried = env.furnace and env.furnace.pulled or false -- the recovery pull happened, fuel slot unchanged since
  local function gone()
    env.furnace = { busy = false, logs = 0, blocked = false, pulled = false }
    setNotice(env, "furnace_blocked", false)
    setNotice(env, "furnace_full", false)
    setNotice(env, "no_furnace", true)
    return false
  end
  local side = M.find(env)
  if not side then
    return gone()
  end
  setNotice(env, "no_furnace", false)
  local chest = wrap(env.peripheral, "bottom")
  local oven = wrap(env.peripheral, side)
  local chestList = chest and listOf(chest)
  local ovenList = oven and listOf(oven)
  if not (chestList and ovenList) then
    if chest and chestList and not M.find(env) then
      return gone() -- removed between the probe and the wrap
    end
    env.furnace = { busy = false, logs = 0, blocked = false, pulled = tried }
    setNotice(env, "furnace_blocked", false)
    return false
  end
  local logs = env.record and env.record.logs or {}
  local input, fuel, output = ovenList[INPUT], ovenList[FUEL], ovenList[OUTPUT]
  local inputName = input and logs[input.name] and input.name or nil
  local inputCount = inputName and input.count or 0
  local logSlots, chestLogs = slotsOf(chestList, logs)
  local coalSlots = slotsOf(chestList, { [M.CHARCOAL] = true })
  local outCharcoal = output and output.name == M.CHARCOAL and output.count or 0
  local foreignInput = input ~= nil and inputName == nil

  if fuel ~= nil then
    tried = false
  end

  -- 1. fuel
  if fuel == nil and not foreignInput and (inputCount > 0 or chestLogs > 0) then
    local coal = coalSlots[1]
    if coal then
      if pushPlanned(chest, side, coal, 1, FUEL) > 0 then
        tried = false
      end
    elseif outCharcoal == 0 and (inputCount > 0 or chestLogs >= 2) and logSlots[1] then
      -- the bootstrap: a log as fuel (reserved before the input is filled)
      local first = logSlots[1]
      if pushPlanned(chest, side, first, 1, FUEL) > 0 then
        tried = false
        first.count = first.count - 1
        chestLogs = chestLogs - 1
      end
    elseif outCharcoal == 0 and inputCount >= 2 and chestLogs == 0 and not tried then
      -- recovery: the chest ran dry of fuel and logs while a batch sits in the input
      -- The guard latches only when the log came out and the fuel push then failed (it is back in the chest): a
      -- refused fuel slot would shuttle the log in and out every pass. A full chest (pull 0) never latches, and a
      -- successful push resets it, so a later starvation recovers again.
      if try(chest, "pullItems", side, INPUT, 1) > 0 then
        inputCount = inputCount - 1
        local now = listOf(chest)
        local back = now and slotsOf(now, logs)[1]
        tried = not (back and pushPlanned(chest, side, back, 1, FUEL) > 0)
      end
    end
  end

  -- 2. logs into the input
  if not foreignInput then
    for _, entry in ipairs(logSlots) do
      local room = M.STACK - inputCount
      if room <= 0 then
        break
      end
      if entry.count > 0 and (inputName == nil or inputName == entry.name) then
        local moved = pushPlanned(chest, side, entry, math.min(room, entry.count), INPUT)
        if moved > 0 then
          inputName = entry.name
          inputCount = inputCount + moved
          entry.count = entry.count - moved
          chestLogs = chestLogs - moved
        end
      end
    end
  end

  -- 3. output back into the chest
  local blocked = false
  if outCharcoal > 0 then
    local moved = try(chest, "pullItems", side, OUTPUT, outCharcoal)
    if moved > 0 then
      outCharcoal = outCharcoal - moved
      env.state.counters = env.state.counters or {}
      env.state.counters.charcoalMade = (env.state.counters.charcoalMade or 0) + moved
      env.saveState()
    end
    -- blocked only when the chest really has no room for it (a zero for any other reason is no notice)
    blocked = outCharcoal > 0 and not chestHasRoom(chest)
  end
  setNotice(env, "furnace_blocked", blocked) -- stateless: set or cleared from this pass alone

  setNotice(env, "furnace_full", inputCount >= M.STACK and chestLogs > 0)
  local busy = inputCount > 0 or outCharcoal > 0
    or (chestLogs > 0 and inputCount < M.STACK and not foreignInput)
  env.furnace = { busy = busy, logs = inputCount, blocked = blocked, pulled = tried }
  return busy
end

-- Turtle fuel from the delivery chest ------------------------------------------------------------------------------

-- A turtle slot holding nothing, or nil. The fetch receives into this slot, so what arrived is known by position.
-- Abort sentinels pass through; a slot number past the fake's size ends the search.
local function freeTurtleSlot(turtle)
  for slot = 1, 16 do
    local ok, n = guard(turtle.getItemCount, slot)
    if not ok then
      return nil
    end
    if n == 0 then
      return slot
    end
  end
  return nil
end

local function isCharcoal(name)
  return name == M.CHARCOAL
end

-- The stack to fetch from, { slot, count }, among the items `accepts` (a name test): the first with at least
-- `wanted`, else the first one.
local function fuelStack(list, wanted, accepts)
  local first
  for slot = 1, (table.maxn and table.maxn(list)) or #list do
    local s = list[slot]
    if s and accepts(s.name) then
      if s.count >= wanted then
        return { slot = slot, count = s.count }
      end
      first = first or { slot = slot, count = s.count }
    end
  end
  return first
end

-- The first free chest slot after slot 1 (nil when none or the size is unreadable).
local function freeChestSlot(chest, list)
  local ok, size = guard(chest.size)
  if not (ok and type(size) == "number") then
    return nil
  end
  for slot = 2, size do
    if list[slot] == nil then
      return slot
    end
  end
  return nil
end

-- Fetches up to `wanted` charcoal from the delivery chest below, burns it in the turtle and returns the count burned
-- (0 when nothing was fetched). Called by cycle.refuelTo only, when the tank is below target in charcoal mode, so
-- the chest is opened once per refuel and never per poll. The real turtle.suckDown takes from the chest's first
-- non-empty slot, so the charcoal is moved to slot 1 first (inside the chest, pushItems onto itself):
--   slot 1 holds charcoal: nothing moves. Slot 1 empty: the charcoal moves there. Slot 1 holds something else: it
--   moves to a free slot, the charcoal moves to slot 1, and the item goes back to slot 1 afterwards. No free slot to
--   swap through: 0, the chest untouched, and the caller burns logs.
-- Only one stack is fetched per call (the first stack holding `wanted`, else the first charcoal stack; up to `wanted`);
-- the caller covers the rest with logs. Only at home with a settled pose, else 0 and no peripheral call.
-- What arrived is checked by name before it is burned (suckDown can take another item when slot 1 is empty or
-- changed under us): anything else goes straight back. The turtle needs a free slot, which is selected for the
-- fetch (the previous selection is restored). Charcoal the turtle still holds when the chest has no room goes back
-- with the next delivery (inventory.deliver drops everything but saplings and kept logs). A crash in the middle
-- leaves every item in the chest, the turtle or the tank; a charcoal stack in the turtle is delivered the same way.
function M.fetchCharcoal(env, wanted)
  return M.fetchFuel(env, wanted, isCharcoal)
end

-- The same fetch for any fuel `accepts` (a function of the item name): the charcoal fetch above, and the refuel
-- command, which fetches species logs from the chest when the tank is still short. Everything said above about
-- charcoal holds for the accepted items.
function M.fetchFuel(env, wanted, accepts)
  local turtle = env.turtle
  if type(wanted) ~= "number" or wanted < 1 or not atHome(env.rig) then
    return 0
  end
  local chest = wrap(env.peripheral, "bottom")
  local list = chest and listOf(chest)
  local coal = list and (list[1] and accepts(list[1].name) and { slot = 1, count = list[1].count }
    or fuelStack(list, wanted, accepts)) -- fuel already in slot 1 is the stack, nothing moves
  if not coal then
    return 0
  end
  local into = freeTurtleSlot(turtle)
  if not into then
    return 0
  end
  local first = list[1]
  local free, displaced = nil, 0 -- displaced: what slot 1 held before and now waits in `free`
  if first and not accepts(first.name) then
    free = freeChestSlot(chest, list)
    if not free or try(chest, "pushItems", "bottom", 1, first.count, free) ~= first.count then
      -- no room to swap through, or the push did not take it all: whatever moved stays one slot over, nothing lost
      return 0
    end
    displaced = first.count
  end
  local want = math.min(wanted, coal.count, M.STACK)
  if coal.slot ~= 1 and try(chest, "pushItems", "bottom", coal.slot, want, 1) == 0 then
    if displaced > 0 then
      try(chest, "pushItems", "bottom", free, displaced, 1)
    end
    return 0
  end
  -- slot 1 is charcoal now
  local previous = turtle.getSelectedSlot()
  turtle.select(into)
  turtle.suckDown(want)
  local d = turtle.getItemCount(into) > 0 and turtle.getItemDetail(into) or nil
  local got = d and accepts(d.name) and d.count or 0
  -- put slot 1's original item back first, so the leftovers below find slot 1 taken
  if displaced > 0 then
    try(chest, "pushItems", "bottom", free, displaced, 1)
  end
  local burned = 0
  if got > 0 then
    turtle.refuel(got)
    burned = got - turtle.getItemCount(into)
  end
  -- leftover charcoal or a wrong item that arrived goes back into the chest, but never onto the ground: with the
  -- chest gone it stays in the turtle (the next delivery returns it)
  if turtle.getItemCount(into) > 0 and wrap(env.peripheral, "bottom") then
    turtle.dropDown()
  end
  turtle.select(previous)
  return burned
end

-- The board numbers { logs, charcoal } in charcoal mode. `logs` is the input the last service pass saw (Task 4
-- keeps it in env.furnace.logs); `charcoal` is the total pulled so far.
function M.status(env)
  local counters = env.state and env.state.counters or {}
  local info = env.furnace or {}
  return { logs = info.logs or 0, charcoal = counters.charcoalMade or 0 }
end

return M
