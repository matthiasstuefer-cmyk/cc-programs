-- tree_farm.saplings: leaf cutting (the sapling reserve rule) for the column and follow families (1x1) and for
-- the plane family (2x2), plus the collector top-up (both sizes).
-- Spec: "Leaf cutting (column and follow, 1x1)", "Leaf cutting in the plane family", "Collector top-up".
--
-- Reserve rule: leaves are cut only while the species' saplings in the inventory at chop start are below
-- cfg.saplingMin (needsLeaves, decided once per chop by the routine and kept in state.chop.leaves); a sweep
-- ends as soon as the live sapling count reaches cfg.saplingFull, a cap is hit or the inventory has no free
-- slot. The routine calls cutLeaves at each level of the descent in the top `leafBand` levels.
--
-- State used in state.chop: leafMoves, leafDigs (counted per tree, saved with the rig's moves), top (the
-- highest cleared trunk level, for the one dig above it).
local inventory = require("tree_farm.inventory")
local status = require("tree_farm.status")
local abort = require("tree_farm.abort")

local M = {}

M.LEAF_MOVES = 40 -- spec: per tree; also the extra moves in species.worstMoves for a column family
M.LEAF_DIGS = 60 -- spec: per tree
M.PLANE_LEAF_DIGS = 80 -- spec: per tree, plane family (digs only, no extra moves)
M.MAX_SUCKS = 54 -- spec: top-up bound, the size of a double chest

local ARMS = { "front", "right", "back", "left" }
local ARM_FACING = { front = 0, right = 1, back = 2, left = 3 }
local MAX_BACK_TRIES = 3

local function number(cfg, key)
  local v = type(cfg) == "table" and cfg[key]
  if type(v) ~= "number" then
    error("saplings: cfg." .. key .. " missing or not a number", 3)
  end
  return v
end

function M.plantingNeed(size)
  return size * size
end

local function reserve(cfg, size)
  return math.max(M.plantingNeed(size), number(cfg, "saplingKeep"))
end

-- True when an inventory stands directly behind the turtle (at home: the collector). hasType first; a missing
-- peripheral API counts as none (the leaf sweep then stays the only sapling source).
function M.collectorBehind(rig)
  return inventory.hasInventoryAt(rig.peripheral, "back") == true
end

-- True while the species' saplings in the scan are below cfg.saplingMin (size 2: cfg.saplingMin2x2). With a
-- collector behind the turtle (rig given) never: the saplings then come from the collector top-up only, the leaves
-- are cut only when they are in the way (Shaka, 2026-12-10).
function M.needsLeaves(scan, record, cfg, size, rig)
  if rig and M.collectorBehind(rig) then
    return false
  end
  local key = size == 2 and "saplingMin2x2" or "saplingMin"
  return inventory.saplings(scan, record) < number(cfg, key)
end

local function leafAt(rig, dir)
  local inspect = dir == "up" and "inspectUp" or "inspect"
  local found, info = rig.turtle[inspect]()
  return found and rig:isLeaf(info)
end

-- Live counters over the slots. Item names are cached per (slot, count) inside one sweep arm, so a dig costs
-- getItemCount calls plus a getItemDetail only for a slot whose count changed.
local function newMeter(rig)
  local turtle, record = rig.turtle, rig.record
  local size = inventory.scan(turtle).size
  local sap = {}
  for _, name in ipairs(record.saplings) do
    sap[name] = true
  end
  local cache = {}
  local meter = {}

  function meter.reset()
    cache = {}
  end

  function meter.saplings()
    local n = 0
    for slot = 1, size do
      local count = turtle.getItemCount(slot)
      if count > 0 then
        local e = cache[slot]
        if not e or e.count ~= count then
          local d = turtle.getItemDetail(slot)
          e = { count = count, name = d and d.name }
          cache[slot] = e
        end
        if sap[e.name] then
          n = n + count
        end
      else
        cache[slot] = nil
      end
    end
    return n
  end

  function meter.hasRoom()
    for slot = 1, size do
      if turtle.getItemCount(slot) == 0 then
        return true
      end
    end
    return false
  end

  return meter
end

-- Digs the leaf in dir ("front" | "up") when there is one, the caps allow it and a slot is free.
-- Returns true when it dug.
local function digLeaf(rig, chop, meter, dir, cap)
  if chop.leafDigs >= (cap or M.LEAF_DIGS) or not meter.hasRoom() or not leafAt(rig, dir) then
    return false
  end
  if rig:safeDig(dir) ~= "dug" then
    return false
  end
  chop.leafDigs = chop.leafDigs + 1
  return true
end

-- One arm: the turtle faces the arm direction on the trunk column. Digs the leaf ahead, steps in, digs the
-- leaf ahead and the two side leaves, steps back. Returns true, or false, reason when the turtle could not
-- get back to the column.
local function arm(rig, chop, meter, side, full)
  local facing = ARM_FACING[side]
  rig:turnTo(side)
  meter.reset()
  if chop.leafMoves + 2 > M.LEAF_MOVES or not digLeaf(rig, chop, meter, "front") then
    return true
  end
  if not rig:step("forward") then
    return true -- cap, fuel or a blocked cell: stay on the column
  end
  chop.leafMoves = chop.leafMoves + 1
  if not full() then
    digLeaf(rig, chop, meter, "front")
  end
  rig:face((facing + 3) % 4)
  if not full() then
    digLeaf(rig, chop, meter, "front")
  end
  rig:face((facing + 1) % 4)
  if not full() then
    digLeaf(rig, chop, meter, "front")
  end
  rig:face(facing)
  for _ = 1, MAX_BACK_TRIES do
    if rig:step("back") then
      chop.leafMoves = chop.leafMoves + 1
      return true
    end
  end
  return false, "off_column"
end

-- The leaf sweep at the turtle's current level on the trunk column: the leaf above the top log (on the top
-- level) and the four arms. mode is "column" or "follow" (the same sweep). The turtle is left on the column
-- facing the tree. Returns nil, or false, reason when it could not get back to the column (the caller goes
-- home along the recorded path).
function M.cutLeaves(rig, state, mode)
  if mode ~= "column" and mode ~= "follow" then
    error("saplings.cutLeaves: unknown mode " .. tostring(mode), 2)
  end
  local chop = state.chop
  chop.leafMoves = chop.leafMoves or 0
  chop.leafDigs = chop.leafDigs or 0
  local saplingFull = number(rig.cfg, "saplingFull")
  local meter = newMeter(rig)
  local function full()
    return meter.saplings() >= saplingFull
  end
  local result, reason
  if not full() then
    local cell = rig:cell()
    if chop.top ~= nil and cell and cell.y == chop.top then
      digLeaf(rig, chop, meter, "up")
    end
    for _, side in ipairs(ARMS) do
      if full() then
        break
      end
      local ok, why = arm(rig, chop, meter, side, full)
      if not ok then
        result, reason = false, why
        break
      end
    end
  end
  if result == nil then
    rig:turnTo("front")
  end
  return result, reason
end

-- Plane family: digs the leaves on the given logical sides of the cell the turtle stands in (the outward
-- faces of a ring cell), no moves. Stops at saplingFull, at the 80-dig cap or when no slot is free. Turns only
-- to look; the facing afterwards is the last side. Returns true, or false, reason when a turn failed (pose).
function M.cutOutward(rig, state, sides)
  local chop = state.chop
  chop.leafDigs = chop.leafDigs or 0
  local saplingFull = number(rig.cfg, "saplingFull")
  local meter = newMeter(rig)
  for _, side in ipairs(sides) do
    if chop.leafDigs >= M.PLANE_LEAF_DIGS or meter.saplings() >= saplingFull or not meter.hasRoom() then
      break
    end
    local ok, why = rig:turnTo(side)
    if not ok then
      return false, why
    end
    meter.reset()
    digLeaf(rig, chop, meter, "front", M.PLANE_LEAF_DIGS)
  end
  return true
end

-- The physical side changes when a top-up turns. A wrapped inventory follows its side name.
function M.collectorStacks(api, side)
  local chest = api and api.wrap(side)
  local list = chest and type(chest.list) == "function" and chest.list()
  return type(list) == "table" and list or nil
end

-- Check after selecting the slot and after turning: a removed collector would make drop spill.
local function dropToCollector(rig, slot, count)
  local turtle = rig.turtle
  turtle.select(slot)
  if inventory.hasInventoryAt(rig.peripheral, "front") == true then
    turtle.drop(count)
    if inventory.hasInventoryAt(rig.peripheral, "front") == false and status.notice(rig.state, "saplings_spilled", {}) then
      rig.saveState()
    end
  end
end

-- Keep the earliest slots of our species up to the reserve, and return other saplings too.
local function surplus(rig, record, keep, send)
  local left = 0
  local scan = inventory.scan(rig.turtle)
  local ours = inventory.saplingSet(record)
  for slot = 1, scan.size do
    local item = scan.slots[slot]
    if item and (ours[item.name] or inventory.isSapling(item)) then
      local count = item.count
      if ours[item.name] then
        local reserve = math.min(keep, count)
        keep, count = keep - reserve, count - reserve
      end
      if send and count > 0 then
        dropToCollector(rig, slot, count)
        count = count - (item.count - rig.turtle.getItemCount(slot))
      end
      left = left + count
    end
  end
  return left
end

-- At home facing the tree. Returns the new count, an optional reason it could not top up, and the
-- remaining surplus when a return was attempted. An empty collector poll reads one inventory list.
function M.topUp(rig, record, cfg, hasCollector)
  local turtle = rig.turtle
  local need = M.plantingNeed(rig.size)
  local full = math.max(need, number(cfg, "saplingFull"))
  local isSap = inventory.saplingSet(record)
  local function held()
    return inventory.saplings(inventory.scan(turtle), record)
  end
  local have = held()
  local wanted = math.max(need, number(cfg, rig.size == 2 and "saplingMin2x2" or "saplingMin"))
  if have >= wanted then
    return have
  end
  local api = rig.peripheral
  if hasCollector == nil then
    hasCollector = inventory.hasInventoryAt(api, "back")
  end
  if hasCollector == false then
    return have, "no_collector"
  end
  local function hasSapling(side)
    for _, stack in pairs(M.collectorStacks(api, side) or {}) do
      if type(stack) == "table" and isSap[stack.name] then
        return true
      end
    end
    return false
  end
  if not hasSapling("back") then
    return have
  end
  if not inventory.chestBelow(turtle, api) then
    return have, "no_chest"
  end
  local wrapped = api.wrap("back")
  local slots = wrapped and type(wrapped.size) == "function" and wrapped.size()
  if type(slots) ~= "number" then
    return have
  end
  local size = inventory.scan(turtle).size
  local limit = math.min(slots, M.MAX_SUCKS)
  local left
  local turned = M.facingCollector(rig, function()
    for _ = 1, limit do
      if have >= full or not hasSapling("front") then
        break
      end
      local before = {}
      for slot = 1, size do
        before[slot] = turtle.getItemCount(slot)
      end
      if not turtle.suck() then
        break
      end
      local tookAny, stop = false, false
      for slot = 1, size do
        local took = turtle.getItemCount(slot) - before[slot]
        if took > 0 then
          tookAny = true
          local detail = turtle.getItemDetail(slot, true)
          if detail and isSap[detail.name] then
            have = have + took
          elseif detail and not inventory.isSapling(detail) then
            turtle.select(slot)
            if not inventory.chestBelow(turtle, api) or not turtle.dropDown(took) then
              stop = true
            end
          end
        end
      end
      if stop or not tookAny then
        break
      end
    end
    left = surplus(rig, record, reserve(cfg, rig.size), true)
  end)
  if not turned then
    return have
  end
  return held(), nil, left
end

-- Turns the turtle around (the collector is in front then), runs body protected, and restores facing and slot. Errors
-- are rethrown after the cleanup (the cleanup is protected too, so it cannot mask them); the test world's power-loss
-- sentinel and a ctrl+T are rethrown at once, cleaning nothing up: a real power loss cleans nothing up, the crash
-- sweeps must see the real mid-turn state, and a terminated program must stop at once. Returns false when the
-- turtle could not turn (pose), else true.
function M.facingCollector(rig, body)
  local turtle = rig.turtle
  local pose = rig.pose:get()
  if not pose then
    return false
  end
  local original = pose.f
  local previous = turtle.getSelectedSlot()
  if not rig:turnTo("back") then
    return false
  end
  local ok, err = abort.call(body) -- the abort sentinels leave here at once, cleaning nothing up
  local cleaned, cleanErr = abort.call(function()
    turtle.select(previous)
    rig:face(original)
  end)
  if not cleaned and ok then
    error(cleanErr, 0) -- the body succeeded: a failed cleanup is an error, never a quiet "not cleaned"
  end
  if not ok then
    error(err, 0) -- the original error, not the cleanup's
  end
  return true
end

-- At home facing the tree. Returns the amount of surplus still held.
function M.returnSurplus(rig, record, cfg)
  local keep = reserve(cfg, rig.size)
  local left = surplus(rig, record, keep)
  if left > 0 and inventory.hasInventoryAt(rig.peripheral, "back") == true then
    M.facingCollector(rig, function()
      left = surplus(rig, record, keep, true)
    end)
  end
  return left
end

return M
