-- tree_farm.plant: planting after a chop. Spec: "Planting".
--
-- run(rig, record, size) -> "ok" | "no_saplings" | "plant_failed", cell, reason
--   Start: turtle at home facing the planting spot. Ordinary results leave it at home facing the spot (the plane
--   or the sapling cell), the recorded path empty. Cells are named "S" (1x1) and "A" "B" "C" "D" (2x2, as in the
--   spec: A nearest, B beside it, C behind A, D behind B; with plane = "left" the rig mirrors the turns).
--   1x1: one sapling placed in front. 2x2: the spec's five steps, four moves: forward into A and C; turn right,
--   place D; back into A; face the plane, place C; turn right, place B; back into home; face the plane,
--   place A. The turtle never walks through a planted cell: C is entered only while it is free.
--   Rules, for every cell:
--   - inspect before placing; a sapling of the species already stands there (nothing is placed twice), a
--     foreign block (stone, chest, a log, another species) is never dug: plant_failed for that cell
--   - nothing is assumed from what stands: Shaka may place, remove or lose saplings by hand. A sapling of the
--     species at A or C blocks the walk (saplings are solid), so the turtle picks that one up (dig, the item
--     comes back into the inventory) and replants it in the same run, at its own place in the order. So the
--     walk always happens (4 moves) and every cell is inspected and planted when missing; "ok" means all
--     four stood or were planted in this run
--   - every place() result is checked; a diagnosed failure pauses at its observation point, with the path saved
--   - no saplings at all and nothing to pick up: "no_saplings" before anything moves; running out in the
--     middle fails that cell with the reason "no_saplings"
--   - a move that fails goes home along the recorded path and returns plant_failed for the cell not reached
--   - start: refuses ("plant_failed", "chop_unfinished") while a chop is mid-way (chop.mode neither nil nor
--     "done"), touching nothing. The turtle need not be at home (a crash or abort mid-plant): it walks home
--     along the recorded path first; not at home after that: "plant_failed", cell, "not_home"
-- Planting resets the chop's move budget at home. The normal route uses four moves for 2x2.
-- Refused placements may add diagnosis moves, still bounded by the rig.
local inventory = require("tree_farm.inventory")
local util = require("turtle_lib.util")

local M = {}

-- "air" | "ours" | "foreign", name for the cell in front
local function look(rig, set)
  local found, info = rig.turtle.inspect()
  if not found or rig:isEmptySpot(info) then
    return "air" -- grass or a snow layer in the cell: a sapling is placed over it (seen in game)
  end
  local name = type(info) == "table" and info.name or nil
  if name and set[name] then
    return "ours", name
  end
  return "foreign", name
end

local function selectSapling(rig, set, preferred)
  local turtle = rig.turtle
  local item = preferred and turtle.getItemDetail(preferred)
  if item and set[item.name] then
    turtle.select(preferred)
    return preferred
  end
  local scan = inventory.scan(rig.turtle)
  for slot = 1, scan.size do
    local s = scan.slots[slot]
    if s and set[s.name] then
      rig.turtle.select(slot)
      return slot
    end
  end
end

local function heldSaplings(rig, record)
  return inventory.saplings(inventory.scan(rig.turtle), record)
end

-- Block names saplings stand on when the soil has no `minecraft:dirt` tag to read (inspect without tag data).
local SOIL_NAMES = { ["minecraft:dirt"] = true, ["minecraft:grass_block"] = true, ["minecraft:podzol"] = true,
  ["minecraft:coarse_dirt"] = true, ["minecraft:rooted_dirt"] = true, ["minecraft:moss_block"] = true,
  ["minecraft:mud"] = true, ["minecraft:farmland"] = true, ["minecraft:mycelium"] = true }

local function goodSoil(info)
  if type(info) ~= "table" then
    return false
  end
  if type(info.tags) == "table" and next(info.tags) ~= nil then
    return info.tags["minecraft:dirt"] == true or info.name == "minecraft:farmland"
  end
  return SOIL_NAMES[info.name] == true
end

-- Record a vantage point from which the failure can be checked without moving. A completed chop
-- first goes home to deliver its products, then returns to diagnose from the same route.
local function diagnose(rig, cell, code, name, refusal)
  rig.state.plantDiag = { cell = cell, code = code, name = name,
    pose = rig:chop().mode ~= "done" and rig.pose:get() or nil }
  if code == "spot_blocked" then
    rig.state.plantDiag.refusal = refusal or false
    rig.retrySaplingSlot = rig.turtle.getSelectedSlot()
  end
  rig.saveState()
  return name or "blocked", code
end

local function soilBelow(rig)
  local found, info = rig.turtle.inspectDown()
  if not found or type(info) ~= "table" then
    return "minecraft:air"
  end
  if not goodSoil(info) then
    return info.name
  end
end

-- Stepping in clears deep snow and gives inspectDown a view of the soil. Stay inside a bad
-- spot so a change of soil can be detected directly; for an obstructed placement, stay beside it.
local function afterRefusedPlace(rig, set, cell, refusal)
  local ok, stepWhy = rig:step("forward")
  local name
  if ok then
    name = soilBelow(rig)
    if name and rig:chop().mode ~= "done" then
      return diagnose(rig, cell, "bad_soil", name)
    end
    local back, backWhy = rig:step("back")
    if not back then
      return backWhy or "stuck"
    end
    if not name and selectSapling(rig, set, rig.turtle.getSelectedSlot()) then
      local placed
      placed, refusal = rig.turtle.place()
      if placed then
        return nil
      end
    end
  elseif stepWhy == "low_fuel" or stepWhy == "cap_reached" or stepWhy == "unknown_pose" or stepWhy == "pending_recovery"
    or stepWhy == "save_failed" then
    return stepWhy
  end
  return diagnose(rig, cell, name and "bad_soil" or "spot_blocked", name, refusal)
end

-- An unchanged diagnosis has no checkpoint and never walks. A placement that succeeded before a reboot
-- is also visible here; a Lost recovery that returned home re-enters the normal planting route.
local function retryDiagnosis(rig, set, diag)
  local pose = rig.pose:get()
  if not (pose and diag.pose and util.samePose(pose, diag.pose)) then
    return
  end
  if diag.code == "bad_soil" then
    local name = soilBelow(rig)
    if name then
      if diag.name ~= name then
        diag.name = name
        rig.saveState()
      end
      return diag.code, diag.cell, name
    end
  else
    local kind, name = look(rig, set)
    if kind == "foreign" then
      return "plant_failed", diag.cell, name or "blocked"
    end
    if kind == "air" then
      local previous = rig.turtle.getSelectedSlot()
      rig.retrySaplingSlot = selectSapling(rig, set, rig.retrySaplingSlot or previous)
      if not rig.retrySaplingSlot then
        return "no_saplings"
      end
      local ok, refusal = rig.turtle.place()
      local why, code
      if not ok then
        if (refusal or false) == diag.refusal then
          why, code = "blocked", diag.code
        else
          why, code = afterRefusedPlace(rig, set, diag.cell, refusal)
        end
      end
      rig.turtle.select(previous)
      if why then
        return code or "plant_failed", diag.cell, why
      end
    end
  end
end

-- Plants the cell in front. Returns nil, or the reason it failed (and a status code for the diagnosed causes).
local function plantFront(rig, set, cell)
  local state, name = look(rig, set)
  if state == "ours" then
    return nil
  elseif state == "foreign" then
    return name or "blocked"
  end
  if not selectSapling(rig, set) then
    return "no_saplings"
  end
  local ok, refusal = rig.turtle.place()
  if not ok then
    return afterRefusedPlace(rig, set, cell, refusal)
  end
end

local function plant1(rig, set)
  rig:turnTo("front")
  local why, code = plantFront(rig, set, "S")
  if why == "no_saplings" then
    return why
  elseif why then
    return code or "plant_failed", "S", why
  end
  return "ok"
end

local function plant2(rig, record, set)
  local first -- { cell, reason, code } of the first failure
  local function note(cell, reason, code)
    if reason and not first then
      first = { cell, reason, code }
    end
  end
  -- plants the cell in front unless an earlier cell failed (the prefix rule in the header)
  local function put(cell)
    if not first then
      note(cell, plantFront(rig, set, cell))
      local diag = rig.state.plantDiag
      return diag and diag.pose
    end
  end
  -- A move; false, status triple when it fails (the turtle is sent home first).
  local function move(op, cell)
    local ok, why = rig:step(op)
    if ok then
      return true
    end
    local home, homeWhy = rig:goHome()
    rig:turnTo("front")
    return false, "plant_failed", cell, home and why or homeWhy
  end

  -- our own sapling in front blocks the walk: pick it up (it is replanted later in the run)
  local function pickUp()
    local scan = inventory.scan(rig.turtle)
    local room = scan.free > 0
    for slot = 1, scan.size do
      local sl = scan.slots[slot]
      if sl and set[sl.name] and rig.turtle.getItemSpace(slot) > 0 then
        room = true
      end
    end
    if not room then
      return "inventory_full"
    end
    if not rig:dig("front") then
      return rig.digError
    end
  end

  rig:turnTo("front")
  local state, name = look(rig, set)
  if state == "foreign" then
    return "plant_failed", "A", name or "blocked"
  elseif state == "ours" then
    local why = pickUp()
    if why then
      return "plant_failed", "A", why
    end
  elseif heldSaplings(rig, record) == 0 then
    return "no_saplings"
  end
  local ok, status, cell, why = move("forward", "A")
  if not ok then
    return status, cell, why
  end
  -- at A facing C
  state, name = look(rig, set)
  if state == "ours" then
    local reason = pickUp()
    if reason then
      note("C", reason)
      state = "stay"
    else
      state = "air"
    end
  end
  if state == "air" then
    ok, status, cell, why = move("forward", "C")
    if not ok then
      return status, cell, why
    end
    rig:turnTo("right")
    if put("D") then
      return first[3], first[1], first[2]
    end
    rig:turnTo("back")
    ok, status, cell, why = move("forward", "A")
    if not ok then
      return status, cell, why
    end
    rig:turnTo("front")
    if put("C") then
      return first[3], first[1], first[2]
    end
  elseif state == "foreign" then
    note("C", name or "blocked") -- C cannot be entered, so D cannot be reached either
  end
  rig:turnTo("right")
  if put("B") then
    return first[3], first[1], first[2]
  end
  rig:turnTo("back")
  ok, status, cell, why = move("forward", "A")
  if not ok then
    return status, cell, why
  end
  rig:turnTo("front")
  put("A")
  if first then
    return first[3] or "plant_failed", first[1], first[2]
  end
  return "ok"
end

function M.run(rig, record, size)
  if size ~= 1 and size ~= 2 then
    error("plant.run: size must be 1 or 2, got " .. tostring(size), 2)
  end
  local set = inventory.saplingSet(record)
  local chop = rig:chop()
  if chop.mode ~= nil and chop.mode ~= "done" then
    return "plant_failed", "chop_unfinished"
  end
  local first = size == 1 and "S" or "A"
  local diag = rig.state.plantDiag
  local needsSaplings
  if diag then
    local code, cell, why = retryDiagnosis(rig, set, diag)
    needsSaplings = code == "no_saplings"
    if code and not needsSaplings then
      return code, cell, why
    end
    rig.state.plantDiag = nil
    rig.retrySaplingSlot = nil
    rig.saveState()
  end
  if not rig:settleHome() then
    local ok, why = rig:goHome()
    if not ok then
      return "plant_failed", first, why
    end
    if not rig:settleHome() then
      return "plant_failed", first, "not_home"
    end
  end
  if needsSaplings then
    -- Inventory changed while parked. Poll the collector from home on the next step.
    return "no_saplings"
  end
  chop.moves, chop.tripMoves, chop.trip = 0, 0, nil
  local previous = rig.turtle.getSelectedSlot()
  local status, cell, why
  if size == 1 then
    status, cell, why = plant1(rig, set)
  else
    status, cell, why = plant2(rig, record, set)
  end
  rig.turtle.select(previous)
  rig:settleHome()
  chop.trip = nil
  return status, cell, why
end

return M
